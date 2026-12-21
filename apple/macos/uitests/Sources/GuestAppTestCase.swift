import AppKit
import XCTest

/// XCTest launch() terminates an existing instance. Only use activate() for
/// initial startup after refusal checks. Never use the proxy for cleanup.
class GuestAppTestCase: XCTestCase {
    private let bundleID = "io.github.linkdownloader.mac"
    private let url = URL(fileURLWithPath: "/Applications/链接解析下载器.app")
    private var child: NSRunningApplication?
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
        // A direct Process inherits the runner sandbox and breaks Chrome. A sandboxed
        // NSWorkspace launch loses APPDATA. XCTest can pass the isolated environment
        // without terminating another instance when asked to activate a stopped URL.
        let started = Date()
        app.activate()
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard instances.count == 1, let instance = instances.first, matchesTarget(instance),
              let launch = instance.launchDate, launch >= started else {
            XCTFail("Cannot verify a newly started LinkDownloader")
            throw CocoaError(.executableLoad)
        }
        // Only this launch was given the unique APPDATA. Never claim an instance
        // that appeared during startup unless it wrote to that private fixture.
        let log = data.dataDir.appendingPathComponent("logs/app.log")
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: log.path)
        }, object: nil)
        guard XCTWaiter.wait(for: [ready], timeout: 15) == .completed, matchesTarget(instance) else {
            XCTFail("LinkDownloader did not use the isolated APPDATA")
            throw CocoaError(.fileReadNoSuchFile)
        }
        child = instance
        XCTAssertTrue(activateOwnedApp())
    }

    private func matchesTarget(_ instance: NSRunningApplication) -> Bool {
        !instance.isTerminated && instance.bundleIdentifier == bundleID &&
            instance.bundleURL?.path == url.path &&
            instance.executableURL?.path == url.appendingPathComponent("Contents/MacOS/LinkDownloader").path
    }

    private func ownedInstance() -> NSRunningApplication? {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard let child, matchesTarget(child), instances.count == 1, let instance = instances.first,
              instance == child, instance.processIdentifier == child.processIdentifier else { return nil }
        return child
    }

    func activateOwnedApp(then action: () -> Void = {}) -> Bool {
        let accepted = GuestActivation.perform(activate: {
            guard let instance = self.ownedInstance() else { return false }
            return instance.isActive || instance.activate()
        }, wait: {
            self.app.wait(for: .runningForeground, timeout: 10)
        }, ownsForeground: {
            guard let instance = self.ownedInstance(), instance.isActive,
                  let front = NSWorkspace.shared.frontmostApplication else { return false }
            return front == instance && front.processIdentifier == instance.processIdentifier
        }, action: action)
        if !accepted { XCTFail("The launched LinkDownloader instance is not frontmost") }
        return accepted
    }

    func sendCommandQ() -> Bool {
        activateOwnedApp { self.app.typeKey("q", modifierFlags: .command) }
    }

    override func tearDownWithError() throws {
        if let child, matchesTarget(child) {
            _ = child.forceTerminate()
            let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                child.isTerminated
            }, object: nil)
            guard XCTWaiter.wait(for: [stopped], timeout: 10) == .completed else {
                XCTFail("Test child still running, preserving its data")
                return
            }
        }
        data?.remove()
    }
}

enum GuestActivation {
    static func perform(activate: () -> Bool, wait: () -> Bool, ownsForeground: () -> Bool,
                        action: () -> Void) -> Bool {
        guard activate(), wait(), ownsForeground() else { return false }
        action()
        return true
    }
}

final class GuestActivationTests: XCTestCase {
    func testReplacementDuringWaitDoesNotReceiveCommandQ() {
        let ownedPID = 123
        var foreground = ownedPID
        var keys = 0
        let sent = GuestActivation.perform(activate: { true }, wait: {
            foreground = 456
            return true
        }, ownsForeground: { foreground == ownedPID }, action: { keys += 1 })
        XCTAssertFalse(sent)
        XCTAssertEqual(keys, 0)
    }
}
