import AVKit
import CoreKit
import PanKit
import SwiftUI
import UIKit
import XCTest
@testable import LinkDownloader

@MainActor private final class ScrollProbe: NSObject {
    var stamps: [Double] = []
    var scroll: UIScrollView?
    var driver: CADisplayLink?

    @objc func step() {
        stamps.append(CACurrentMediaTime())
        scroll?.contentOffset.y += 44
        if stamps.count >= 121 { driver?.invalidate() }
    }

    func run(_ list: UIScrollView) async throws {
        scroll = list
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.preferredFramesPerSecond = 60
        driver = link
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        for _ in 0..<200 {
            if stamps.count >= 121 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let gaps = zip(stamps.dropFirst(), stamps).map { Int((($0 - $1) * 1000).rounded()) }
        print("PERF scroll_y \(list.contentOffset.y) interval_ms \(gaps)")
        XCTAssertEqual(stamps.count, 121)
    }
}

final class PerfHostTests: XCTestCase {
    @MainActor private func player(_ vc: UIViewController) -> AVPlayerViewController? {
        if let av = vc as? AVPlayerViewController { return av }
        for child in vc.children {
            if let av = player(child) { return av }
        }
        return nil
    }

    @MainActor func testPlayer() async throws {
        guard LinkDownloaderApp.isUITestIsolated else { throw XCTSkip("Requires mute argument") }
        let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "silent", withExtension: "mp4"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for _ in 0..<3 {
            let window = UIWindow(windowScene: scene)
            let start = CACurrentMediaTime()
            let target = MediaPlayerTarget(title: "Fixture", source: .localFile(clip))
            let host = UIHostingController(rootView: MediaPlayerSheet(target: target))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { player(host)?.player?.pause(); window.isHidden = true; window.rootViewController = nil }
            for _ in 0..<500 {
                if player(host)?.isReadyForDisplay == true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let av = try XCTUnwrap(player(host))
            XCTAssertTrue(av.player?.isMuted == true)
            XCTAssertTrue(av.isReadyForDisplay)
            print("PERF player_ready_ms \((CACurrentMediaTime()-start)*1000)")
        }
    }

    @MainActor private func collection(_ view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.contentSize.height > 12000 { return list }
        for sub in view.subviews {
            if let list = collection(sub) { return list }
        }
        return nil
    }

    @MainActor func testScale() async throws {
        let root = try XCTUnwrap(LinkDownloaderApp.resolveUITestDataDirectory())
        guard root.path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/")
            else { XCTFail("non-temporary storage"); return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try GRDBDownloadStore(databaseURL: root.appendingPathComponent("test.sqlite"))
        let wall = { CACurrentMediaTime() }
        let cpu = { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
        print("PERF host start")
        var records: [DownloadTaskRecord] = []
        for n in [1000, 10000] {
            for i in records.count..<n {
                let record = DownloadTaskRecord(id: "\(i)", title: "Fixture \(i)", platform: "Local",
                    optionLabel: "720p", status: i == 0 ? .running : .done,
                    downloadedBytes: 1, totalBytes: 10000)
                records.append(record)
                try await db.upsertTask(record)
            }
            print("PERF n \(n)")
            for _ in 0..<3 {
                let recoveryStart = wall()
                let reset = try await db.resetInterruptedTasksToPaused()
                print("PERF GRDB_reset_ms \((wall()-recoveryStart)*1000) changed \(reset.count)")
                let start = wall()
                let all = try await db.fetchAllTasks()
                print("PERF GRDB_fetch_ms \((wall()-start)*1000) rows \(all.count)")
                XCTAssertEqual(all.count, n)
            }
            let queue = FakeDownloadQueue(initialTasks: records)
            let progress = LiveProgressStore()
            let vm = TasksViewModel(downloadQueue: queue, progressStore: progress)
            for _ in 0..<4 {
                let start = wall(), beginCPU = cpu()
                await vm.reload()
                print("PERF reload_wall_ms \((wall()-start)*1000) main_ms \(cpu()-beginCPU)")
            }
            XCTAssertEqual(vm.rows.count, n)
            let lookup = Dictionary(uniqueKeysWithValues: vm.rows.map { ($0.id, $0) })
            var baseline: [Double] = [], control: [Double] = [], counts: [Double] = []
            for i in 1...30 {
                let event = TaskProgress(taskID: "video:0", fractionCompleted: Double(i)/10000,
                    downloadedBytes: Int64(i), totalBytes: 10000, speedBytesPerSecond: 2048, stageLabel: "下载中")
                progress.updateSync(event)
                let before = cpu()
                _ = vm.activeCount
                counts.append(cpu()-before)
                let t = cpu()
                await vm.applyDirtyProgress()
                baseline.append(cpu()-t)
                progress.updateSync(event)
                let a = cpu()
                let delta = await progress.consumeDirtySnapshot()
                for (id, change) in delta { lookup[id]?.apply(progress: change) }
                control.append(cpu()-a)
            }
            print("PERF activeCount_main_ms \(counts)")
            print("PERF applyDirty_main_ms \(baseline)")
            print("PERF lookupOnly_main_ms \(control)")
            let start = wall()
            vm.startProgressTicker()
            for i in 0..<220 {
                progress.updateSync(TaskProgress(taskID: "video:0", fractionCompleted: Double(i)/10000,
                    downloadedBytes: Int64(i), totalBytes: 10000, speedBytesPerSecond: 2048, stageLabel: "下载中"))
                try await Task.sleep(for: .milliseconds(10))
            }
            vm.stopProgressTicker()
            print("PERF supplied 220 ticks \(vm.progressTickCount) seconds \(wall()-start)")
            let batch = (0..<n).map {
                PanTask(id: String($0), provider: .quark, name: "Fixture", status: .running,
                        downloadedBytes: 1, totalBytes: 10000)
            }
            let engine = FakePanEngine(initialTasks: batch)
            let net = TasksViewModel(panEngine: engine)
            await net.reload()
            net.startObserving()
            try await Task.sleep(for: .milliseconds(200))
            let pauseStart = wall(), pauseCPU = cpu()
            try await engine.pauseAll()
            for _ in 0..<500 {
                if net.rows.last?.isPaused == true { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            print("PERF pan_pause_wall_ms \((wall()-pauseStart)*1000) main_ms \(cpu()-pauseCPU)")
            XCTAssertEqual(net.rows.filter(\.isPaused).count, n)
            net.stopObserving()
            let updated = try await engine.listTasks()
            let indexedStart = cpu()
            let index = Dictionary(uniqueKeysWithValues: net.rows.map { ($0.rawTaskID, $0) })
            for task in batch { index[task.id]?.update(from: task) }
            print("PERF indexed_reverse_main_ms \(cpu()-indexedStart) rows \(updated.count)")
            let p = CoreServices.emptyPreview
            let services = CoreServices(paths: .temporary(root: root), pythonRuntime: p.pythonRuntime,
                parseService: p.parseService, downloadQueue: queue, progressStore: progress,
                backgroundTransfer: p.backgroundTransfer, netGuard: p.netGuard, library: p.library,
                hostServices: p.hostServices, authService: p.authService, coreUpdateService: p.coreUpdateService,
                helpService: p.helpService, preferencesStore: p.preferencesStore)
            let env = AppEnvironment(core: services, onboardingDefaults: try XCTUnwrap(
                UserDefaults(suiteName: UUID().uuidString)), suppressOnboarding: true)
            let router = AppRouter(torrentCachesDirectory: root)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            let presentation = wall()
            window.rootViewController = UIHostingController(rootView:
                NavigationStack { TasksView(showsMenuButton: false) }.environment(env).environment(router))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            for _ in 0..<250 {
                if collection(window) != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let list = try XCTUnwrap(collection(window))
            print("PERF list_layout_ms \((wall()-presentation)*1000) height \(list.contentSize.height)")
            try await Task.sleep(for: .milliseconds(600))
            try await ScrollProbe().run(list)
        }
    }
}
