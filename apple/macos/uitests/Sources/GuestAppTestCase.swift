import AppKit
import XCTest

/// XCTest's launch() terminates a running instance, and activate() can relaunch one.
/// Start a child directly and use XCTest only as a proxy for its UI.
class GuestAppTestCase: XCTestCase {
    private let bundleID = "io.github.linkdownloader.mac"
    private let url = URL(fileURLWithPath: "/Applications/链接解析下载器.app")
    private var child: Process?
    private(set) var data: TempAppData!
    private(set) var app: XCUIApplication!

    private func requireStopped() throws {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
            throw XCTSkip("LinkDownloader is already running")
        }
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        try CookieLoginGuard.requireGuest()
        try requireStopped()
        guard Bundle(url: url)?.bundleIdentifier == bundleID,
              url.resolvingSymlinksInPath().path == url.path else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        app = XCUIApplication(url: url)
        data = try TempAppData()
        data.configure(app)
    }

    func launchOwnedApp() throws {
        try requireStopped()
        guard app.state == .notRunning else { throw XCTSkip("Cannot confirm LinkDownloader is stopped") }
        let process = Process()
        process.executableURL = url.appendingPathComponent("Contents/MacOS/LinkDownloader")
        // Avoid injecting the runner's XCTest libraries into the external app.
        let environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("XCTest")
        }
        process.environment = environment.merging(app.launchEnvironment) { _, value in value }
        try process.run()
        child = process
        let registered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !process.isRunning || NSRunningApplication.runningApplications(
                withBundleIdentifier: self.bundleID
            ).contains { $0.processIdentifier == process.processIdentifier }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [registered], timeout: 30), .completed)
        XCTAssertTrue(activateOwnedApp())
    }

    func activateOwnedApp() -> Bool {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard let child, child.isRunning, instances.count == 1, let instance = instances.first,
              instance.processIdentifier == child.processIdentifier, instance.bundleURL?.path == url.path else {
            XCTFail("Cannot identify the test's LinkDownloader process")
            return false
        }
        if !instance.isActive {
            _ = instance.activate()
            guard app.wait(for: .runningForeground, timeout: 10) else {
                XCTFail("Test child did not become active")
                return false
            }
        }
        return true
    }

    override func tearDownWithError() throws {
        if let child, child.isRunning {
            child.terminate()
            let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !child.isRunning
            }, object: nil)
            guard XCTWaiter.wait(for: [stopped], timeout: 10) == .completed else {
                XCTFail("Test child still running, preserving its data")
                return
            }
        }
        data?.remove()
    }
}
