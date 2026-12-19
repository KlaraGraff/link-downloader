@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import XCTest
import os
@testable import MediaKit

final class DanmakuTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanmakuTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - DanmakuLayoutParser Tests

    func testParseLayoutJSONMatchesPythonFormat() throws {
        let json = """
        {
          "canvas": [1920, 1080],
          "base": 46,
          "row_h": 52,
          "scroll_seconds": 8.0,
          "fixed_seconds": 4.0,
          "opacity": 0.82,
          "items": [
            [1.5, 2, 46, 16711680, 184.0, 0, "顶部红字"],
            [0.2, 0, 46, 16777215, 276.0, 0, "前方高能预警"],
            [0.8, 1, 36, 65280, 150.5, 1, "逆向弹幕"],
            [2.0, 3, 46, 255, 200.0, 0, "底部蓝字"],
            [3.0, 0, 46, 16777215, 100.0, 2, "   "]
          ]
        }
        """
        let layout = try DanmakuLayoutParser.parseLayoutJSON(data: Data(json.utf8))

        XCTAssertEqual(layout.canvasWidth, 1920)
        XCTAssertEqual(layout.canvasHeight, 1080)
        XCTAssertEqual(layout.baseFontSize, 46, accuracy: 0.01)
        XCTAssertEqual(layout.rowHeight, 52, accuracy: 0.01)
        XCTAssertEqual(layout.scrollSeconds, 8.0, accuracy: 0.001)
        XCTAssertEqual(layout.fixedSeconds, 4.0, accuracy: 0.001)
        XCTAssertEqual(layout.opacity, 0.82, accuracy: 0.001)

        // Blank item filtered out; remaining 4 sorted by startTime
        XCTAssertEqual(layout.items.count, 4)
        XCTAssertEqual(layout.items[0].text, "前方高能预警")
        XCTAssertEqual(layout.items[0].kind, .scroll)
        XCTAssertEqual(layout.items[0].colorRGB, 0xFFFFFF)

        XCTAssertEqual(layout.items[1].text, "逆向弹幕")
        XCTAssertEqual(layout.items[1].kind, .reverseScroll)
        XCTAssertEqual(layout.items[1].colorRGB, 0x00FF00)

        XCTAssertEqual(layout.items[2].text, "顶部红字")
        XCTAssertEqual(layout.items[2].kind, .top)
        XCTAssertEqual(layout.items[2].redComponent, 1.0, accuracy: 0.01)
        XCTAssertEqual(layout.items[2].greenComponent, 0.0, accuracy: 0.01)
        XCTAssertEqual(layout.items[2].duration(in: layout), 4.0, accuracy: 0.001)

        XCTAssertEqual(layout.items[3].text, "底部蓝字")
        XCTAssertEqual(layout.items[3].kind, .bottom)
        XCTAssertEqual(layout.items[3].blueComponent, 1.0, accuracy: 0.01)
    }

    func testParseLayoutJSONRejectsInvalidPayloads() {
        XCTAssertThrowsError(try DanmakuLayoutParser.parseLayoutJSON(data: Data("not-json".utf8)))
        XCTAssertThrowsError(try DanmakuLayoutParser.parseLayoutJSON(data: Data("{\"canvas\":[1920,1080]}".utf8)))
        XCTAssertThrowsError(try DanmakuLayoutParser.parseLayoutJSON(data: Data("{\"row_h\":52,\"items\":[]}".utf8)))
    }

    func testParseRawBilibiliXMLAndLanePlacement() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <i>
          <d p="0.1,1,25,16777215,1700000000,0,abc,1">滚动弹幕一</d>
          <d p="0.2,1,25,16777215,1700000000,0,abc,2">滚动弹幕二</d>
          <d p="0.5,5,25,16711680,1700000000,0,abc,3">顶部弹幕</d>
          <d p="0.5,4,25,255,1700000000,0,abc,4">底部弹幕</d>
          <d p="0.5,6,25,65280,1700000000,0,abc,5">逆向弹幕</d>
          <d p="0.5,7,25,16777215,1700000000,0,abc,6">高级弹幕应跳过</d>
        </i>
        """
        let layout = try DanmakuLayoutParser.parseXML(
            data: Data(xml.utf8),
            videoWidth: 1280,
            videoHeight: 720
        )

        XCTAssertEqual(layout.canvasWidth, 1920)
        XCTAssertEqual(layout.canvasHeight, 1080)
        XCTAssertEqual(layout.items.count, 5)
        // Two closely timed scroll comments must occupy different lanes to avoid overlap.
        let scrolls = layout.items.filter { $0.kind == .scroll }
        XCTAssertEqual(scrolls.count, 2)
        XCTAssertNotEqual(scrolls[0].row, scrolls[1].row)
        XCTAssertFalse(layout.items.contains { $0.text.contains("高级弹幕") })

        // Portrait video canvas preserves vertical aspect ratio.
        let portraitCanvas = DanmakuLayoutParser.canvasSize(videoWidth: 720, videoHeight: 1280)
        XCTAssertEqual(portraitCanvas.width, 1080)
        XCTAssertEqual(portraitCanvas.height, 1920)
    }

    /// XML written by `app/danmaku_seg.py` (full danmaku from the protobuf segment API, merged with the
    /// legacy XML) parses the same as on desktop: expected rows are `app/danmaku.py layout(xml, 1920, 1080, 75)`.
    func testParseSegmentAPIXMLMatchesPythonLayout() throws {
        let xml = #"<?xml version="1.0" encoding="UTF-8"?><i><chatserver>chat.bilibili.com</chatserver><chatid>44556552012</chatid><mission>0</mission><maxlimit>4</maxlimit><state>0</state><real_name>0</real_name><source>seg.so</source><d p="1.00000,5,25,16711680,0,0,,9,0">a&lt;b &amp; "c"</d><d p="7.71500,1,25,16777215,1797590322,0,81da9c94,2269111106662865152,11">真快啊，又一年了</d><d p="32.26800,1,25,16777215,1797590323,0,c5f8a594,2269111112451272704,11">限定up</d><d p="42.02800,4,25,16777215,1797601216,0,a11aa2d2,2269202484356758016,11">恍然大悟</d></i>"#
        let layout = try DanmakuLayoutParser.parseXML(data: Data(xml.utf8), videoWidth: 1920, videoHeight: 1080)
        let got = layout.items.map { [$0.startTime, Double($0.kind.rawValue), $0.fontSize, Double($0.colorRGB), Double($0.row)] }
        XCTAssertEqual(got, [[1.0, 2, 46, 16711680, 0], [7.715, 0, 46, 16777215, 0],
                             [32.268, 0, 46, 16777215, 0], [42.028, 3, 46, 16777215, 0]])
        XCTAssertEqual(layout.items.map(\.text), ["a<b & \"c\"", "真快啊，又一年了", "限定up", "恍然大悟"])
        for (item, width) in zip(layout.items, [231.8, 368.0, 143.5, 184.0]) {
            XCTAssertEqual(item.estimatedWidth, width, accuracy: 0.05)   // Python rounds to 0.1
        }
    }

    // MARK: - Encoder Planner Tests

    func testEncoderPlanner60And120FPSAndHEVCFallback() {
        // 1080p @ 60 fps -> H.264 1080p 60 fps
        let plans1080p60 = DanmakuEncoderPlanner.buildPlans(
            displayWidth: 1920,
            displayHeight: 1080,
            sourceFPS: 30,
            isHDR: false,
            options: DanmakuRenderOptions(targetFPS: 60),
            hevcSupported: true
        )
        XCTAssertEqual(plans1080p60.first?.codec, .h264)
        XCTAssertEqual(plans1080p60.first?.fps, 60)
        XCTAssertEqual(plans1080p60.first?.width, 1920)
        XCTAssertEqual(plans1080p60.first?.height, 1080)

        // 1080p @ 120 fps -> H.264 1080p 120 fps
        let plans1080p120 = DanmakuEncoderPlanner.buildPlans(
            displayWidth: 1920,
            displayHeight: 1080,
            sourceFPS: 30,
            isHDR: false,
            options: DanmakuRenderOptions(targetFPS: 120),
            hevcSupported: true
        )
        XCTAssertEqual(plans1080p120.first?.codec, .h264)
        XCTAssertEqual(plans1080p120.first?.fps, 120)

        // 4K @ 120 fps with allowHEVCFallback=true -> HEVC 4K 120 fps, fallback H.264 4K 60 fps
        let plans4K120HEVC = DanmakuEncoderPlanner.buildPlans(
            displayWidth: 3840,
            displayHeight: 2160,
            sourceFPS: 30,
            isHDR: false,
            options: DanmakuRenderOptions(targetFPS: 120, allowHEVCFallback: true),
            hevcSupported: true
        )
        XCTAssertEqual(plans4K120HEVC.first?.codec, .hevc)
        XCTAssertEqual(plans4K120HEVC.first?.fps, 120)
        XCTAssertEqual(plans4K120HEVC.first?.width, 3840)
        XCTAssertTrue(plans4K120HEVC.contains { $0.codec == .h264 && $0.fps == 60 })

        // 4K @ 120 fps with allowHEVCFallback=false, preferFPSOverResolution=true -> 1080p 120 fps H.264
        let plans4KPreferFPS = DanmakuEncoderPlanner.buildPlans(
            displayWidth: 3840,
            displayHeight: 2160,
            sourceFPS: 30,
            isHDR: false,
            options: DanmakuRenderOptions(targetFPS: 120, allowHEVCFallback: false, preferFPSOverResolution: true),
            hevcSupported: true
        )
        XCTAssertEqual(plans4KPreferFPS.first?.codec, .h264)
        XCTAssertEqual(plans4KPreferFPS.first?.fps, 120)
        XCTAssertEqual(plans4KPreferFPS.first?.height, 1080)

        // 4K @ 120 fps with allowHEVCFallback=false, preferFPSOverResolution=false -> 4K 60 fps H.264
        let plans4KPreferRes = DanmakuEncoderPlanner.buildPlans(
            displayWidth: 3840,
            displayHeight: 2160,
            sourceFPS: 30,
            isHDR: false,
            options: DanmakuRenderOptions(targetFPS: 120, allowHEVCFallback: false, preferFPSOverResolution: false),
            hevcSupported: true
        )
        XCTAssertEqual(plans4KPreferRes.first?.codec, .h264)
        XCTAssertEqual(plans4KPreferRes.first?.fps, 60)
        XCTAssertEqual(plans4KPreferRes.first?.width, 3840)
    }

    // MARK: - Simulator End-to-End Video Rendering Tests

    func testRenderWithLayout60FPSProducesExpectedFramesDurationAndVisualOverlay() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-black-24fps.mp4")
        let layoutURL = tempDir.appendingPathComponent("danmaku_layout.json")
        let outputURL = tempDir.appendingPathComponent("out-60fps.mp4")

        // 1.5s solid black video + AAC audio at 24 fps so we can verify both frame upsampling and visible pixels.
        try await makeSolidBlackMuxedVideo(at: sourceURL, width: 320, height: 180, fps: 24, durationSeconds: 1.5)
        try writeSampleLayoutJSON(to: layoutURL)

        let progressBox = ProgressRecorder()
        let composer = MetalDanmakuComposer(foregroundMonitor: FakeForegroundMonitor(initiallyInBackground: false))
        let result = try await composer.renderWithLayout(
            videoURL: sourceURL,
            danmakuLayoutJSONURL: layoutURL,
            outputURL: outputURL,
            options: DanmakuRenderOptions(targetFPS: 60, allowHEVCFallback: false),
            onProgress: { p in progressBox.record(p) }
        )

        XCTAssertEqual(result.outputURL, outputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertFalse(result.diagnostics.isEmpty)

        // Verify progress callbacks reached completion monotonically
        let values = progressBox.values
        XCTAssertGreaterThanOrEqual(values.count, 2)
        XCTAssertEqual(values.last ?? 0, 1.0, accuracy: 0.001)
        for pair in zip(values, values.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1, pair.0 - 0.0001)
        }

        // Verify output metadata, audio track preservation, duration, and actual 60 fps frame count
        let muxer = AVFoundationMuxer()
        let info = try await muxer.inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.width, 320)
        XCTAssertEqual(info.height, 180)
        XCTAssertEqual(info.durationSeconds, 1.5, accuracy: 0.15)
        XCTAssertFalse(info.audioCodecFourCC.isEmpty, "Audio track must be preserved passthrough")

        let frameCount = try await countVideoFrames(at: outputURL)
        // 1.5s @ 60 fps = 90 frames (allow small encoder/rounding tolerance)
        XCTAssertGreaterThanOrEqual(frameCount, 84, "Expected ~90 frames for 1.5s @ 60fps, got \(frameCount)")
        XCTAssertLessThanOrEqual(frameCount, 96, "Expected ~90 frames for 1.5s @ 60fps, got \(frameCount)")

        // Verify danmaku text was actually burned onto the video frames (bright pixels over solid black background)
        let brightPixels = try await countBrightPixelsInFrame(at: outputURL, atSeconds: 0.6)
        XCTAssertGreaterThan(brightPixels, 50, "Expected visible burned danmaku pixels on black source frame")
    }

    func testRenderWithLayout120FPSProducesExpectedFrameCount() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-24fps.mp4")
        let layoutURL = tempDir.appendingPathComponent("danmaku_layout_120.json")
        let outputURL = tempDir.appendingPathComponent("out-120fps.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(
            at: sourceURL,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 1.0
        )
        try writeSampleLayoutJSON(to: layoutURL)

        let composer = MetalDanmakuComposer(foregroundMonitor: FakeForegroundMonitor(initiallyInBackground: false))
        let result = try await composer.renderWithLayout(
            videoURL: sourceURL,
            danmakuLayoutJSONURL: layoutURL,
            outputURL: outputURL,
            options: DanmakuRenderOptions(targetFPS: 120, allowHEVCFallback: true),
            onProgress: { _ in }
        )

        XCTAssertEqual(result.outputURL, outputURL)
        let info = try await AVFoundationMuxer().inspectMedia(at: outputURL)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.durationSeconds, 1.0, accuracy: 0.15)

        let frameCount = try await countVideoFrames(at: outputURL)
        // 1.0s @ 120 fps = 120 frames
        XCTAssertGreaterThanOrEqual(frameCount, 110, "Expected ~120 frames for 1.0s @ 120fps, got \(frameCount)")
        XCTAssertLessThanOrEqual(frameCount, 130, "Expected ~120 frames for 1.0s @ 120fps, got \(frameCount)")
    }

    func testRenderDenseDanmakuBarrageUsesBatchedOverlayPath() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-dense.mp4")
        let layoutURL = tempDir.appendingPathComponent("danmaku_dense.json")
        let outputURL = tempDir.appendingPathComponent("out-dense.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(
            at: sourceURL,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 0.8
        )

        // 36 simultaneous comments exceeds directCompositeThreshold (24), exercising batched overlay path.
        var rawItems: [[Any]] = []
        for i in 0..<36 {
            rawItems.append([0.0, i % 4, 42, 0xFFFFFF, 220.0, i % 12, "高能弹幕 #\(i)"])
        }
        let payload: [String: Any] = [
            "canvas": [1920, 1080],
            "base": 46,
            "row_h": 52,
            "scroll_seconds": 8.0,
            "fixed_seconds": 4.0,
            "opacity": 0.82,
            "items": rawItems
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try data.write(to: layoutURL)

        let composer = MetalDanmakuComposer(foregroundMonitor: FakeForegroundMonitor(initiallyInBackground: false))
        let result = try await composer.renderWithLayout(
            videoURL: sourceURL,
            danmakuLayoutJSONURL: layoutURL,
            outputURL: outputURL,
            options: DanmakuRenderOptions(targetFPS: 30),
            onProgress: { _ in }
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        let frameCount = try await countVideoFrames(at: outputURL)
        XCTAssertGreaterThanOrEqual(frameCount, 20)
    }

    func testRenderWithRawXMLConvenienceMethod() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-xml.mp4")
        let xmlURL = tempDir.appendingPathComponent("dm.xml")
        let outputURL = tempDir.appendingPathComponent("out-xml.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(
            at: sourceURL,
            width: 320,
            height: 180,
            fps: 24,
            durationSeconds: 0.8
        )
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <i>
          <d p="0.0,1,25,16777215,1700000000,0,u,1">原生 XML 弹幕测试</d>
          <d p="0.1,5,25,16776960,1700000000,0,u,2">顶部高亮弹幕</d>
        </i>
        """
        try Data(xml.utf8).write(to: xmlURL)

        let composer = MetalDanmakuComposer(foregroundMonitor: FakeForegroundMonitor(initiallyInBackground: false))
        let out = try await composer.render(videoURL: sourceURL, danmakuXMLURL: xmlURL, outputURL: outputURL)
        XCTAssertEqual(out, outputURL)
        let info = try await AVFoundationMuxer().inspectMedia(at: out)
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.durationSeconds, 0.8, accuracy: 0.15)
    }

    // MARK: - Background Entry & Cancellation Safety Tests

    func testStartingWhileInBackgroundFailsImmediatelyWithClearPrompt() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-bg-start.mp4")
        let layoutURL = tempDir.appendingPathComponent("layout-bg-start.json")
        let outputURL = tempDir.appendingPathComponent("out-bg-start.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, width: 160, height: 90, fps: 24, durationSeconds: 0.5)
        try writeSampleLayoutJSON(to: layoutURL)

        let monitor = FakeForegroundMonitor(initiallyInBackground: true)
        let composer = MetalDanmakuComposer(foregroundMonitor: monitor, backgroundPolicy: .failSafely)

        do {
            _ = try await composer.renderWithLayout(
                videoURL: sourceURL,
                danmakuLayoutJSONURL: layoutURL,
                outputURL: outputURL,
                options: DanmakuRenderOptions(targetFPS: 60),
                onProgress: { _ in }
            )
            XCTFail("Expected render to fail when app starts in background")
        } catch let error as MediaKitError {
            guard case .writerFailed(let message) = error else {
                XCTFail("Expected writerFailed with background prompt, got \(error)")
                return
            }
            XCTAssertTrue(message.contains("后台") || message.contains("前台"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
    }

    func testEnteringBackgroundMidRenderFailsSafelyAndCleansUpPartialFile() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-bg-mid.mp4")
        let layoutURL = tempDir.appendingPathComponent("layout-bg-mid.json")
        let outputURL = tempDir.appendingPathComponent("out-bg-mid.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, width: 320, height: 180, fps: 24, durationSeconds: 3.0)
        try writeSampleLayoutJSON(to: layoutURL)

        let monitor = FakeForegroundMonitor(initiallyInBackground: false)
        let composer = MetalDanmakuComposer(foregroundMonitor: monitor, backgroundPolicy: .failSafely)
        let triggered = OSAllocatedUnfairLock<Bool>(initialState: false)

        do {
            _ = try await composer.renderWithLayout(
                videoURL: sourceURL,
                danmakuLayoutJSONURL: layoutURL,
                outputURL: outputURL,
                options: DanmakuRenderOptions(targetFPS: 60),
                onProgress: { progress in
                    if progress >= 0.05 {
                        let shouldFire = triggered.withLock { flag -> Bool in
                            if flag { return false }
                            flag = true
                            return true
                        }
                        if shouldFire {
                            monitor.simulateDidEnterBackground()
                        }
                    }
                }
            )
            XCTFail("Expected render to abort safely when entering background")
        } catch let error as MediaKitError {
            guard case .writerFailed(let message) = error else {
                XCTFail("Expected writerFailed with background message, got \(error)")
                return
            }
            XCTAssertTrue(message.contains("后台"))
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: outputURL.path),
            "Partial output file must be deleted on background safety abort"
        )
    }

    func testPauseUntilForegroundResumesAndCompletesRender() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-bg-pause.mp4")
        let layoutURL = tempDir.appendingPathComponent("layout-bg-pause.json")
        let outputURL = tempDir.appendingPathComponent("out-bg-pause.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, width: 320, height: 180, fps: 24, durationSeconds: 1.0)
        try writeSampleLayoutJSON(to: layoutURL)

        let monitor = FakeForegroundMonitor(initiallyInBackground: false)
        let composer = MetalDanmakuComposer(
            foregroundMonitor: monitor,
            backgroundPolicy: .pauseUntilForeground(timeoutSeconds: 5.0)
        )
        let triggered = OSAllocatedUnfairLock<Bool>(initialState: false)

        let result = try await composer.renderWithLayout(
            videoURL: sourceURL,
            danmakuLayoutJSONURL: layoutURL,
            outputURL: outputURL,
            options: DanmakuRenderOptions(targetFPS: 60),
            onProgress: { progress in
                if progress >= 0.1 {
                    let shouldFire = triggered.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldFire {
                        monitor.simulateDidEnterBackground()
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
                            monitor.simulateWillEnterForeground()
                        }
                    }
                }
            }
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        let frameCount = try await countVideoFrames(at: outputURL)
        XCTAssertGreaterThanOrEqual(frameCount, 54)
    }

    func testCooperativeCancellationAbortsAndCleansUpOutput() async throws {
        let sourceURL = tempDir.appendingPathComponent("src-cancel.mp4")
        let layoutURL = tempDir.appendingPathComponent("layout-cancel.json")
        let outputURL = tempDir.appendingPathComponent("out-cancel.mp4")

        try await SyntheticMediaFactory.makeVideoMP4(at: sourceURL, width: 320, height: 180, fps: 24, durationSeconds: 4.0)
        try writeSampleLayoutJSON(to: layoutURL)

        let composer = MetalDanmakuComposer(foregroundMonitor: FakeForegroundMonitor(initiallyInBackground: false))
        let taskBox = OSAllocatedUnfairLock<Task<DanmakuRenderResult, Error>?>(initialState: nil)

        let task = Task<DanmakuRenderResult, Error> {
            try await composer.renderWithLayout(
                videoURL: sourceURL,
                danmakuLayoutJSONURL: layoutURL,
                outputURL: outputURL,
                options: DanmakuRenderOptions(targetFPS: 60),
                onProgress: { progress in
                    if progress >= 0.05 {
                        taskBox.withLock { $0 }?.cancel()
                    }
                }
            )
        }
        taskBox.withLock { $0 = task }

        do {
            _ = try await task.value
            XCTFail("Expected MediaKitError.cancelled")
        } catch let error as MediaKitError {
            XCTAssertEqual(error, .cancelled)
        } catch is CancellationError {
            // Also acceptable if cancelled before entering runUtilityTask
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
    }

    // MARK: - Test Helpers

    private func writeSampleLayoutJSON(to url: URL) throws {
        let json = """
        {
          "canvas": [1920, 1080],
          "base": 46,
          "row_h": 52,
          "scroll_seconds": 8.0,
          "fixed_seconds": 4.0,
          "opacity": 0.85,
          "items": [
            [0.0, 2, 72, 16777215, 420.0, 1, "顶部居中弹幕测试"],
            [0.0, 0, 56, 16776960, 380.0, 3, "前方高能滚动弹幕测试"],
            [0.1, 1, 48, 65535, 280.0, 5, "逆向弹幕测试"],
            [0.2, 3, 56, 16737894, 300.0, 1, "底部固定弹幕测试"]
          ]
        }
        """
        try Data(json.utf8).write(to: url)
    }

    private func makeSolidBlackMuxedVideo(
        at url: URL,
        width: Int,
        height: Int,
        fps: Int32,
        durationSeconds: Double
    ) async throws {
        let vURL = tempDir.appendingPathComponent("black-v-\(UUID().uuidString).mp4")
        let aURL = tempDir.appendingPathComponent("black-a-\(UUID().uuidString).m4a")
        defer {
            try? FileManager.default.removeItem(at: vURL)
            try? FileManager.default.removeItem(at: aURL)
        }

        let writer = try AVAssetWriter(outputURL: vURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 600_000,
                AVVideoMaxKeyFrameIntervalKey: Int(fps)
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = max(1, Int((durationSeconds * Double(fps)).rounded()))
        let queue = DispatchQueue(label: "test.black.video", qos: .utility)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            final class Cursor: @unchecked Sendable { var index = 0; var done = false }
            let cursor = Cursor()
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !cursor.done {
                    if cursor.index >= totalFrames {
                        cursor.done = true
                        input.markAsFinished()
                        c.resume()
                        return
                    }
                    var pb: CVPixelBuffer?
                    if let pool = adaptor.pixelBufferPool {
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                    }
                    if let pb {
                        CVPixelBufferLockBaseAddress(pb, [])
                        if let base = CVPixelBufferGetBaseAddress(pb) {
                            let bytes = CVPixelBufferGetBytesPerRow(pb) * height
                            memset(base, 0, bytes)
                        }
                        CVPixelBufferUnlockBaseAddress(pb, [])
                        _ = adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(cursor.index), timescale: fps))
                    }
                    cursor.index += 1
                }
            }
        }
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        try await SyntheticMediaFactory.makeAudioM4A(at: aURL, durationSeconds: durationSeconds)
        _ = try await AVFoundationMuxer().merge(
            MuxRequest(videoURL: vURL, audioURL: aURL, outputURL: url),
            onProgress: { _ in }
        )
    }

    private func countVideoFrames(at url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            return 0
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        guard reader.startReading() else { return 0 }
        var count = 0
        while output.copyNextSampleBuffer() != nil {
            count += 1
        }
        return count
    }

    private func countBrightPixelsInFrame(at url: URL, atSeconds seconds: Double) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)

        let cgImage = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let width = cgImage.width
        let height = cgImage.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var bright = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i])
            let g = Int(rgba[i + 1])
            let b = Int(rgba[i + 2])
            if r + g + b > 240 {
                bright += 1
            }
        }
        return bright
    }
}

// MARK: - Test Doubles

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[Double]>(initialState: [])

    func record(_ value: Double) {
        lock.withLock { $0.append(value) }
    }

    var values: [Double] {
        lock.withLock { $0 }
    }
}

private final class FakeForegroundMonitor: DanmakuForegroundMonitor, @unchecked Sendable {
    private struct State {
        var inBackground: Bool
        var observers: [UUID: (bg: @Sendable () -> Void, fg: @Sendable () -> Void)] = [:]
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(initiallyInBackground: Bool) {
        self.lock = OSAllocatedUnfairLock(initialState: State(inBackground: initiallyInBackground))
    }

    func isInBackground() async -> Bool {
        lock.withLock { $0.inBackground }
    }

    func observe(
        onDidEnterBackground: @escaping @Sendable () -> Void,
        onWillEnterForeground: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        let id = UUID()
        lock.withLock { state in
            state.observers[id] = (bg: onDidEnterBackground, fg: onWillEnterForeground)
        }
        return { [weak self] in
            _ = self?.lock.withLock { $0.observers.removeValue(forKey: id) }
        }
    }

    func simulateDidEnterBackground() {
        let callbacks = lock.withLock { state -> [@Sendable () -> Void] in
            state.inBackground = true
            return state.observers.values.map(\.bg)
        }
        callbacks.forEach { $0() }
    }

    func simulateWillEnterForeground() {
        let callbacks = lock.withLock { state -> [@Sendable () -> Void] in
            state.inBackground = false
            return state.observers.values.map(\.fg)
        }
        callbacks.forEach { $0() }
    }
}
