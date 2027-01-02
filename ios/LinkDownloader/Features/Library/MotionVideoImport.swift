import CoreKit
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MotionVideoSource: Sendable {
    case photo(PhotosPickerItem)
    case file(URL)
}

struct MotionVideoProblem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// Folders for the copies this page works on. They hold personal photos, so none may outlive its job.
enum MotionVideoFolder {
    private static let prefix = "motion-"
    private static let launch = UUID().uuidString

    static func make(in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = parent.appendingPathComponent("\(prefix)\(launch)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Left behind when iOS or the user closed the app during a job. Folders of this launch are in use.
    static func removeLeftovers(in parent: URL = FileManager.default.temporaryDirectory) async {
        let files = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.lastPathComponent.hasPrefix(prefix) && !url.lastPathComponent.hasPrefix(prefix + launch) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Takes the clip out of one Live Photo or motion photo and saves it like a downloaded video.
/// The original is only read; no download task or history record is made. Nothing here runs on the main thread.
struct MotionVideoExtractor: Sendable {
    let runtime: any PythonRuntime
    let saver: any MediaSaver
    let destination: SaveDestination

    /// Returns the clip's name and where it went.
    func run(_ source: MotionVideoSource) async throws -> (name: String, place: String) {
        let folder = try MotionVideoFolder.make()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip: (url: URL, name: String)
        switch source {
        case .photo(let item): clip = try await picked(item, in: folder)
        case .file(let url):
            let copy = folder.appendingPathComponent("photo")
            try await Self.copy(url, to: copy)
            clip = try await embeddedClip(of: copy, named: url.lastPathComponent, in: folder)
        }
        try Task.checkCancellation()
        let saved = try await saver.saveVideo(fileURL: clip.url, suggestedFilename: clip.name, destination: destination)
        return (clip.name, saved.locationDescription)
    }

    /// The Photos app keeps a Live Photo as two files; a motion photo from Android is one picture with the clip inside.
    private func picked(_ item: PhotosPickerItem, in folder: URL) async throws -> (url: URL, name: String) {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .livePhoto) }),
           let photo = try await item.loadTransferable(type: PHLivePhoto.self),
           let resource = PHAssetResource.assetResources(for: photo).first(where: { $0.type == .pairedVideo }) {
            let url = folder.appendingPathComponent("clip.mov")
            try await PhotoExport.copy(resource, to: url) { _ in }
            return (url, Self.clipName(resource.originalFilename, extension: "mov"))
        }
        guard let picture = try await item.loadTransferable(type: PickedPicture.self) else {
            throw MotionVideoProblem("无法读取这张照片")
        }
        defer { try? FileManager.default.removeItem(at: picture.url.deletingLastPathComponent()) }
        return try await embeddedClip(of: picture.url, named: picture.url.lastPathComponent, in: folder)
    }

    private func embeddedClip(of photo: URL, named name: String, in folder: URL) async throws -> (url: URL, name: String) {
        struct Reply: Decodable, Sendable {
            let ext: String?
            let error: String?
        }
        try Task.checkCancellation()
        // The app may have just been opened: joins a start in progress, returns at once afterwards.
        try await runtime.start()
        let raw = folder.appendingPathComponent("clip")
        let args = try JSONEncoder().encode(["source": photo.path, "destination": raw.path])
        let answer = try await runtime.call(function: PythonBridgeFunction.extractMotionVideo,
                                            argsJSON: String(decoding: args, as: UTF8.self))
        let reply = try JSONDecoder().decode(PythonBridgeEnvelope<Reply>.self, from: Data(answer.utf8))
        guard reply.ok, let ext = reply.data?.ext, ["mov", "mp4"].contains(ext) else {
            throw MotionVideoProblem(reply.data?.error ?? "无法读取动态内容，请重新选择原始照片")
        }
        let url = raw.appendingPathExtension(ext)
        try FileManager.default.moveItem(at: raw, to: url)
        return (url, Self.clipName(name, extension: ext))
    }

    /// A file in iCloud Drive is fetched first. That wait blocks its thread and ends only through the coordinator.
    static func copy(_ source: URL, to target: URL) async throws {
        let coordinator = Coordinator()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    done.resume(with: Result { try copy(source, to: target, with: coordinator.value) })
                }
            }
        } onCancel: {
            coordinator.value.cancel()
        }
    }

    /// `cancel()` may be called from any thread.
    private final class Coordinator: @unchecked Sendable {
        let value = NSFileCoordinator()
    }

    private static func copy(_ source: URL, to target: URL, with coordinator: NSFileCoordinator) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        if let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 512 << 20 {
            throw MotionVideoProblem("单张实况照片不能超过 512 MB")
        }
        var problem: NSError?
        var result: Result<Void, Error> = .success(())
        coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &problem) { url in
            result = Result { try FileManager.default.copyItem(at: url, to: target) }
        }
        if let problem { throw problem }
        try result.get()
    }

    /// `IMG_1.HEIC` and `PXL_1.MP.jpg` become `IMG_1.mov` and `PXL_1.mp4`.
    static func clipName(_ name: String, extension ext: String) -> String {
        var stem = (name as NSString).deletingPathExtension
        if stem.lowercased().hasSuffix(".mp") { stem = String(stem.dropLast(3)) }
        return "\(stem.isEmpty ? "实况视频" : stem).\(ext)"
    }
}

/// The picked picture's own bytes: a converted copy would have lost the clip.
private struct PickedPicture: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let folder = try MotionVideoFolder.make()
            do {
                let url = folder.appendingPathComponent(received.file.lastPathComponent)
                try FileManager.default.copyItem(at: received.file, to: url)
                return PickedPicture(url: url)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
    }
}

@MainActor
@Observable
final class MotionVideoImport {
    struct Row: Identifiable, Equatable {
        let id: Int
        let title: String
        let detail: String
        let isSaved: Bool
    }

    private(set) var rows: [Row] = []
    private(set) var total = 0
    private(set) var isRunning = false
    private(set) var wasStopped = false
    private var work: Task<Void, Never>?

    var savedCount: Int { rows.filter(\.isSaved).count }

    var summary: String {
        if isRunning { return wasStopped ? "正在停止，已保存的视频会保留" : "正在提取第 \(min(rows.count + 1, total)) 项，共 \(total) 项" }
        guard total > 0 else { return "" }
        let left = total - rows.count
        return "已提取 \(savedCount) 段视频" + (left > 0 ? "，剩余 \(left) 项未处理" : "")
    }

    /// One photo at a time, so that only one clip takes space.
    func start(_ sources: [MotionVideoSource], run: @escaping @Sendable (MotionVideoSource) async throws -> (name: String, place: String)) {
        guard !isRunning, !sources.isEmpty else { return }
        rows = []
        total = sources.count
        wasStopped = false
        isRunning = true
        work = Task {
            for (index, source) in sources.enumerated() {
                if Task.isCancelled { break }
                do {
                    let saved = try await run(source)
                    rows.append(Row(id: index, title: saved.name, detail: "已保存到\(saved.place)", isSaved: true))
                } catch {
                    if error is CancellationError || Task.isCancelled { break }
                    rows.append(Row(id: index, title: "第 \(index + 1) 项", detail: error.localizedDescription, isSaved: false))
                }
            }
            isRunning = false
            work = nil
        }
    }

    func stop() {
        guard isRunning else { return }
        wasStopped = true
        work?.cancel()
    }
}

struct MotionVideoSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    @State private var job = MotionVideoImport()
    @State private var picked: [PhotosPickerItem] = []
    @State private var isFileImporterPresented = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
                        Label("从照片选择", systemImage: "photo.on.rectangle")
                    }
                    Button {
                        isFileImporterPresented = true
                    } label: {
                        Label("从文件选择", systemImage: "folder")
                    }
                } footer: {
                    Text("取出实况照片里的视频，另存一份，原照片不变。支持苹果实况照片、安卓动态照片和 LIVP 文件，可以多选。")
                }
                .disabled(job.isRunning)
                .listRowBackground(palette.surface)

                if job.total > 0 {
                    Section {
                        ForEach(job.rows) { row in
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.title).lineLimit(1).truncationMode(.middle)
                                    Text(row.detail).font(.caption).foregroundStyle(palette.textSecondary)
                                }
                            } icon: {
                                Image(systemName: row.isSaved ? "checkmark.circle.fill" : "exclamationmark.circle")
                                    .foregroundStyle(row.isSaved ? palette.ok : palette.error)
                            }
                        }
                        if job.isRunning {
                            Button("停止", role: .destructive) { job.stop() }
                                .disabled(job.wasStopped)
                        }
                    } header: {
                        HStack(spacing: 8) {
                            if job.isRunning { ProgressView().controlSize(.small) }
                            Text(job.summary).textCase(nil)
                        }
                    }
                    .listRowBackground(palette.surface)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(palette.background.ignoresSafeArea())
            .tint(palette.accent)
            .navigationTitle("提取实况视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        job.stop()
                        dismiss()
                    }
                }
            }
            .interactiveDismissDisabled(job.isRunning)
            .fileImporter(isPresented: $isFileImporterPresented, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { start(urls.map(MotionVideoSource.file)) }
            }
            .onChange(of: picked) { _, items in
                guard !items.isEmpty else { return }
                picked = []
                start(items.map(MotionVideoSource.photo))
            }
        }
    }

    private func start(_ sources: [MotionVideoSource]) {
        let core = env.core
        job.start(sources) { source in
            let destination = await core.preferencesStore.load().saveDestination
            return try await MotionVideoExtractor(runtime: core.pythonRuntime, saver: core.mediaSaver, destination: destination)
                .run(source)
        }
    }
}
