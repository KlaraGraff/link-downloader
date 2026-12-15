import CoreKit
import Foundation
import MediaKit
import PanKit
import UIKit
import XCTest
@testable import LinkDownloader

/// Controllable `PanEngine` test double for Parity Group B tests (#27 global captcha & #42 metered guard).
private actor GroupBTestPanEngine: PanEngine {
    private var continuations: [UUID: AsyncStream<PanEngineEvent>.Continuation] = [:]
    var pendingCaptchaList: [PanCaptchaChallenge] = []
    var submittedCaptchas: [(id: String, code: String)] = []
    var refreshedCaptchaIDs: [String] = []
    var cancelledCaptchaIDs: [String] = []
    var tasks: [PanTask] = []
    var pauseAllCallCount = 0
    var resumeAllCallCount = 0

    init(tasks: [PanTask] = []) {
        self.tasks = tasks
    }

    func start() async throws {}
    func stop() async {}
    func ping() async throws -> String { "group-b" }
    func cancelRequest(_ requestID: Int64) async {}

    func events() async -> AsyncStream<PanEngineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    func emit(_ event: PanEngineEvent) {
        for cont in continuations.values {
            cont.yield(event)
        }
    }

    func setPendingCaptchas(_ list: [PanCaptchaChallenge]) {
        pendingCaptchaList = list
    }

    func detect(text: String) async -> PanDetectResult? { nil }
    func detectAll(text: String) async -> [PanLink] { [] }
    func openShare(link: PanLink, password: String?) async throws -> PanOpenShareResult {
        PanOpenShareResult(sessionID: "", provider: link.provider, title: link.url, entries: [])
    }
    func listShare(url: String, code: String?) async throws -> [PanShareEntry] { [] }
    func listDir(sessionID: String, dirID: String) async throws -> [PanShareEntry] { [] }
    func listTree(sessionID: String, ids: [String]) async throws -> [PanShareEntry] { [] }
    func addShareTasks(sessionID: String, entries: [PanShareEntry], saveDir: String) async throws -> PanAddTasksResult {
        PanAddTasksResult()
    }
    func closeShare(sessionID: String) async {}
    func downloadNote(sessionID: String) async throws -> String { "" }
    func stageNote(sessionID: String, sizes: [Int64], folders: Int) async throws -> PanStageNote { PanStageNote() }
    func accounts() async throws -> [PanAccount] { [] }
    func startQRLogin(provider: PanProvider) async throws -> PanQRLogin {
        PanQRLogin(id: "qr", imageDataURI: "", hint: "")
    }
    func pollQRLogin(provider: PanProvider, qrID: String) async throws -> PanQRPollResult {
        PanQRPollResult(status: .waiting)
    }
    func loginWithToken(provider: PanProvider, token: String) async throws -> PanAccount {
        PanAccount(provider: provider)
    }
    func refreshAccount(provider: PanProvider, force: Bool) async throws -> PanAccount {
        PanAccount(provider: provider)
    }
    func logout(provider: PanProvider) async throws {}

    func pendingCaptchas() async throws -> [PanCaptchaChallenge] { pendingCaptchaList }

    func submitCaptcha(id: String, code: String) async throws {
        submittedCaptchas.append((id, code))
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func cancelCaptcha(id: String) async throws {
        cancelledCaptchaIDs.append(id)
        pendingCaptchaList.removeAll { $0.id == id }
    }

    func refreshCaptcha(id: String) async throws {
        refreshedCaptchaIDs.append(id)
        if let idx = pendingCaptchaList.firstIndex(where: { $0.id == id }) {
            let old = pendingCaptchaList[idx]
            pendingCaptchaList[idx] = PanCaptchaChallenge(
                id: old.id,
                provider: old.provider,
                imageDataURI: "data:image/png;base64,refreshed",
                prompt: old.prompt
            )
        }
    }

    func listTasks() async throws -> [PanTask] { tasks }
    func pause(taskID: String) async throws {}
    func resume(taskID: String) async throws {}
    func pauseMany(taskIDs: [String]) async throws {}
    func resumeMany(taskIDs: [String]) async throws {}
    func removeMany(taskIDs: [String], deleteFile: Bool) async throws {}

    func pauseAll() async throws {
        pauseAllCallCount += 1
        tasks = tasks.map { task in
            guard task.isActive else { return task }
            return PanTask(
                id: task.id,
                provider: task.provider,
                name: task.name,
                status: .paused,
                downloadedBytes: task.downloadedBytes,
                totalBytes: task.totalBytes
            )
        }
    }

    func resumeAll() async throws {
        resumeAllCallCount += 1
        tasks = tasks.map { task in
            guard task.status == .paused else { return task }
            return PanTask(
                id: task.id,
                provider: task.provider,
                name: task.name,
                status: .running,
                downloadedBytes: task.downloadedBytes,
                totalBytes: task.totalBytes
            )
        }
    }

    func clearCompleted() async throws {}
    func retryFailed() async throws -> Int { 0 }
    func getSettings() async throws -> PanEngineSettings { PanEngineSettings() }
    func saveSettings(_ settings: PanEngineSettings) async throws -> PanEngineSettings { settings }

    func tgStatus() async throws -> TelegramStatus { TelegramStatus() }
    func tgConfig(proxy: String) async throws {}
    func tgSetAPI(apiID: Int, apiHash: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgDetect(text: String) async -> [TelegramLink] { [] }
    func tgLoginQR() async throws -> TelegramLoginState { TelegramLoginState(stage: "qr") }
    func tgLoginState() async throws -> TelegramLoginState { TelegramLoginState(stage: "idle") }
    func tgSendCode(phone: String) async throws -> TelegramLoginState { TelegramLoginState(stage: "code") }
    func tgResendCode() async throws -> TelegramLoginState { TelegramLoginState(stage: "code") }
    func tgSignIn(code: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgPassword(_ password: String) async throws -> TelegramStatus { TelegramStatus() }
    func tgCancelLogin() async {}
    func tgLogout() async throws {}
    func tgDialogs() async throws -> [TelegramDialog] { [] }
    func tgOpen(url: String) async throws -> TelegramOpenResult {
        TelegramOpenResult(sessionID: "", url: url, title: "")
    }
    func tgScan(sessionID: String, kind: TelegramMediaKind, limit: Int) async throws -> TelegramScanResult {
        TelegramScanResult(items: [], loaded: 0, total: 0, done: true)
    }
    func tgThumbs(sessionID: String, ids: [String]) async throws -> [String: String] { [:] }
    func tgDownload(sessionID: String, ids: [String], saveDir: String) async throws -> PanAddTasksResult {
        PanAddTasksResult()
    }
    func tgClose(sessionID: String) async {}
}

@MainActor
final class ParityGroupBTests: XCTestCase {

    // MARK: - #27 Global Baidu Captcha Sheet

    func testGlobalCaptchaLifecycleViaAppEnvironmentAndEventRelay() async throws {
        let pan = GroupBTestPanEngine()
        let challenge1 = PanCaptchaChallenge(
            id: "baidu-cap-1",
            provider: .baidu,
            imageDataURI: "data:image/png;base64,initial",
            prompt: "请输入百度网盘验证码"
        )
        let challenge2 = PanCaptchaChallenge(
            id: "baidu-cap-2",
            provider: .baidu,
            imageDataURI: "data:image/png;base64,second",
            prompt: "请再次输入验证码"
        )

        let env = AppEnvironment(
            core: .emptyPreview,
            panEngine: pan,
            media: .preview,
            initiallyReady: true
        )

        let captchaAskedExpectation = expectation(description: "PanEngineSeam relays .captchaAsked")
        let relay = PanEngineSeam.startEventRelay(
            panEngine: pan,
            progressStore: env.core.progressStore,
            onTasksChanged: { _ in },
            onCaptchaAsked: {
                Task { @MainActor in
                    await env.checkPendingCaptchas()
                    captchaAskedExpectation.fulfill()
                }
            }
        )
        defer { relay.cancel() }

        // Give the relay task a brief turn to subscribe to events().
        try? await Task.sleep(nanoseconds: 50_000_000)

        await pan.setPendingCaptchas([challenge1, challenge2])
        await pan.emit(.captchaAsked)
        await fulfillment(of: [captchaAskedExpectation], timeout: 2.0)

        XCTAssertEqual(env.activeCaptcha?.id, "baidu-cap-1")

        // Refresh updates imageDataURI for the active challenge.
        try await env.refreshCaptcha()
        XCTAssertEqual(env.activeCaptcha?.imageDataURI, "data:image/png;base64,refreshed")
        let refreshed = await pan.refreshedCaptchaIDs
        XCTAssertEqual(refreshed, ["baidu-cap-1"])

        // Submit advances automatically to the next queued captcha.
        try await env.submitCaptcha(code: "  XY12 ")
        let submitted = await pan.submittedCaptchas
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.id, "baidu-cap-1")
        XCTAssertEqual(submitted.first?.code, "XY12")
        XCTAssertEqual(env.activeCaptcha?.id, "baidu-cap-2")

        // Cancel clears the remaining captcha and notifies PanEngine.
        try await env.cancelCaptcha()
        XCTAssertNil(env.activeCaptcha)
        let cancelled = await pan.cancelledCaptchaIDs
        XCTAssertEqual(cancelled, ["baidu-cap-2"])
    }
}
