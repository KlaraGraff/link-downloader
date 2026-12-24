import AVKit
import CoreKit
import MediaKit
import Photos
import SwiftUI
import UIKit

/// Target opened in `MediaPlayerSheet` (Photos asset or local file).
struct MediaPlayerTarget: Identifiable, Equatable {
    enum Source: Equatable {
        case photoLibrary(localIdentifier: String)
        case localFile(URL)
    }

    let id = UUID()
    let title: String
    let source: Source
    var history: HistoryItem?

    var positionKey: String {
        // Tasks and History both resolve to this same asset, even after a title change.
        switch source {
        case .photoLibrary(let id): return "photos://\(id)"
        case .localFile(let url):
            let prefix = URL.documentsDirectory.path + "/"
            return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.absoluteString
        }
    }
}

/// Native full-screen media player: videos play edge to edge in `AVPlayerViewController` with configurable controls;
/// photos and loading/error states keep a navigation bar with a close button.
struct MediaPlayerSheet: View {
    let target: MediaPlayerTarget
    /// Fallback to the old controls: the `-LD_SYSTEM_PLAYER YES` launch argument, or the same defaults key.
    private let glassControls = !UserDefaults.standard.bool(forKey: "LD_SYSTEM_PLAYER")

    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var palette

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.scenePhase) private var phase
    @Environment(AppEnvironment.self) private var environment
    @State private var subtitles = SubtitleControls()
    @State private var danmaku = DanmakuControls()
    @State private var resume = PlaybackResume()
    @State private var player: AVPlayer?
    @State private var photoImage: UIImage?
    @State private var isLoading: Bool = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let player {
                // Video gets the whole screen: no navigation bar, no safe-area inset.
                ZStack(alignment: .topLeading) {
                    SystemVideoPlayer(player: player, target: target, controls: danmaku,
                                      lookup: DanmakuFileLookup(paths: environment.core.paths, saver: environment.core.mediaSaver),
                                      options: danmaku.options, glassControls: glassControls)
                        .ignoresSafeArea()
                        .accessibilityIdentifier("mediaPlayer.video")
                        .task {
                            await subtitles.discover(target, directory: environment.core.paths.documentsCategoryDir(.subtitles))
                        }
                        .task(id: subtitles.selection) {
                            await subtitles.display(on: player)
                        }
                    if let cue = subtitles.text, !danmaku.pip {
                        Text(verbatim: cue)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(6)
                            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
                            .accessibilityIdentifier("subtitle.caption")
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.horizontal, 12)
                            .padding(.bottom, verticalSizeClass == .compact ? 72 : 220)
                            .allowsHitTesting(false)
                    }
                    if glassControls {
                        if danmaku.pip {
                            closeButton // the player can still be left while the video is in its window
                        } else {
                            GlassPlayerControls(player: player, danmaku: danmaku, subtitles: subtitles)
                        }
                    } else {
                        if (danmaku.available || !subtitles.tracks.isEmpty) && !danmaku.pip {
                            DanmakuButtons(controls: danmaku, subtitles: subtitles)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                        closeButton
                    }
                    // UI tests read whether comments are on screen; the menu cannot carry that.
                    if LinkDownloaderApp.isUITestIsolated, danmaku.available {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .allowsHitTesting(false)
                            .accessibilityElement()
                            .accessibilityIdentifier("danmaku.state")
                            .accessibilityValue(danmaku.showingItems ? "visible" : "hidden")
                    }
                    if danmaku.pipFailed {
                        Text("Could not start Picture in Picture")
                            .playerHint()
                            .accessibilityIdentifier("mediaPlayer.pictureInPictureFailed")
                            .frame(maxWidth: .infinity)
                            .task {
                                try? await Task.sleep(for: .seconds(4))
                                if !Task.isCancelled { danmaku.pipFailed = false }
                            }
                    } else if let time = resume.hint, !glassControls || !danmaku.pip {
                        ResumeHint(time: time) {
                            Task { await resume.restart(player) }
                        }
                        .frame(maxWidth: .infinity)
                        .task {
                            try? await Task.sleep(for: .seconds(4))
                            if !Task.isCancelled { resume.hint = nil }
                        }
                    }
                }
            } else {
                photoOrStatusStack
            }
        }
        .task(id: target.id) {
            await loadMedia()
        }
        .onChange(of: phase) { _, phase in
            resume.sceneChanged(phase, player: player)
        }
        .onDisappear {
            resume.stop(player)
            player = nil
        }
    }

    private var closeButton: some View {
        Button {
            dismiss()
        } label: {
            Image(systemName: "xmark")
                .font(.body.weight(.semibold))
                .frame(width: 30, height: 30)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .tint(.white)
        .accessibilityLabel("关闭")
        .accessibilityIdentifier("mediaPlayer.close")
        .padding(.leading, 16)
        .padding(.top, 8)
    }

    private var photoOrStatusStack: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let photoImage {
                    Image(uiImage: photoImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("正在加载媒体…")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                } else {
                    ContentUnavailableView {
                        Label("无法打开媒体", systemImage: "film.slash")
                    } description: {
                        Text(errorMessage ?? "该相册项目可能已被删除，或尚未授予相册访问权限。")
                    }
                    .foregroundStyle(.white)
                }
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
        }
    }

    private func loadMedia() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        switch target.source {
        case .localFile(let url):
            let avPlayer = AVPlayer(url: url)
            player = avPlayer
            resume.start(avPlayer, target: target) { [danmaku] in danmaku.pip }

        case .photoLibrary(let localIdentifier):
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if auth == .notDetermined {
                let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                guard granted == .authorized || granted == .limited else {
                    errorMessage = "需要相册读取权限才能播放保存在相册中的视频。"
                    return
                }
            } else if auth == .denied || auth == .restricted {
                errorMessage = "尚未开启相册读取权限，请在系统设置中允许访问「照片」。"
                return
            }

            let asset: PHAsset? = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
            }.value
            guard let asset else {
                errorMessage = "在系统相册中找不到该项目（可能已被删除）。"
                return
            }

            if asset.mediaType == .video {
                let item = await requestPlayerItem(for: asset)
                if Task.isCancelled { return }
                if let item {
                    let avPlayer = AVPlayer(playerItem: item)
                    player = avPlayer
                    resume.start(avPlayer, target: target) { [danmaku] in danmaku.pip }
                } else {
                    errorMessage = "无法从相册加载视频流（可能正在从 iCloud 同步）。"
                }
            } else {
                let image = await requestImage(for: asset)
                if let image {
                    photoImage = image
                } else {
                    errorMessage = "无法从相册读取图片。"
                }
            }
        }
    }

    private func requestPlayerItem(for asset: PHAsset) async -> AVPlayerItem? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
                continuation.resume(returning: playerItem)
            }
        }
    }

    private func requestImage(for asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.isSynchronous = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

/// Choose the control mode once, before AVKit creates its view.
private struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let target: MediaPlayerTarget
    let controls: DanmakuControls
    let lookup: DanmakuFileLookup
    let options: DanmakuOptions
    let glassControls: Bool

    func makeCoordinator() -> DanmakuOverlayView { DanmakuOverlayView(controls: controls) }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: DanmakuOverlayView) {
        coordinator.stop()
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = !glassControls
        controller.player = player
        controller.videoGravity = .resizeAspect
        // The glass player runs its own (`PlayerPictureInPicture`); two must not compete.
        controller.allowsPictureInPicturePlayback = !glassControls
        controller.view.backgroundColor = .black
        context.coordinator.install(on: controller, target: target, lookup: lookup)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.rebuild()
        if controller.player !== player {
            controller.player = player
        }
    }
}
