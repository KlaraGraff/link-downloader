import AppKit
import XCTest

/// XCTest launch() terminates an existing instance. Only use activate() for
/// initial startup after refusal checks. Never use the proxy for cleanup.
class GuestAppTestCase: XCTestCase {
    private let bundleID = "io.github.linkdownloader.mac"
    private let url = URL(fileURLWithPath: "/Applications/链接解析下载器.app")
    private var child: NSRunningApplication?
    private var launchProof: FixtureLaunch?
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
        try FixtureLaunch.prepare(in: data.dataDir)
        try requireStopped()
        guard app.state == .notRunning else { throw XCTSkip("Cannot confirm LinkDownloader is stopped") }
        // A direct Process inherits the runner sandbox and breaks Chrome. A sandboxed
        // NSWorkspace launch loses APPDATA. XCTest can pass the isolated environment
        // without terminating another instance when asked to activate a stopped URL.
        let started = Date()
        app.activate()
        // Read the launch evidence before looking up the application. The
        // registered instance may already have been replaced by this point.
        let directory = data.dataDir
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FixtureLaunch.read(in: directory) != nil
        }, object: nil)
        guard XCTWaiter.wait(for: [ready], timeout: 15) == .completed,
              let proof = FixtureLaunch.read(in: directory) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard instances.count == 1, let instance = instances.first, matchesTarget(instance),
              let launch = instance.launchDate, launch >= started,
              proof.provesOwnership(of: instance.processIdentifier, current: FixtureLaunch.read(in: directory)) else {
            throw CocoaError(.executableLoad)
        }
        launchProof = proof
        child = instance
        XCTAssertTrue(activateOwnedApp())
    }

    private func matchesTarget(_ instance: NSRunningApplication) -> Bool {
        !instance.isTerminated && instance.bundleIdentifier == bundleID &&
            instance.bundleURL?.path == url.path &&
            instance.executableURL?.path == url.appendingPathComponent("Contents/MacOS/LinkDownloader").path
    }

    private func stillOwned(_ instance: NSRunningApplication) -> Bool {
        guard let launchProof, matchesTarget(instance) else { return false }
        return launchProof.provesOwnership(of: instance.processIdentifier, current: FixtureLaunch.read(in: data.dataDir))
    }

    private func ownedInstance() -> NSRunningApplication? {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard let child, stillOwned(child), instances.count == 1, let instance = instances.first,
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
        if let child, stillOwned(child) {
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
    func testReplacementBeforeFirstLookupCannotBeClaimed() {
        // A left its fixture files, but B is the first registered app we see.
        let writer = FixtureLaunch(pid: 123, token: Data([1]))
        let replacement: pid_t = 456
        var claims = 0
        var keys = 0
        var terminations = 0
        func simulateFirstLookup(_ current: FixtureLaunch?) {
            var child: pid_t?
            defer { if child != nil { terminations += 1 } }
            guard writer.provesOwnership(of: replacement, current: current) else { return }
            child = replacement
            claims += 1
            keys += 1
        }
        simulateFirstLookup(nil) // A exited, only the stale files remain.
        simulateFirstLookup(writer) // The lock still belongs to A, never B.
        simulateFirstLookup(FixtureLaunch(pid: replacement, token: Data([2])))
        XCTAssertEqual(claims, 0)
        XCTAssertEqual(keys, 0)
        XCTAssertEqual(terminations, 0)
        XCTAssertFalse(writer.provesOwnership(of: writer.pid, current: FixtureLaunch(pid: writer.pid, token: Data([2]))))
        XCTAssertTrue(writer.provesOwnership(of: writer.pid, current: writer))
    }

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
