#!/bin/bash
# Run inside a logged-in Tart guest with Swift installed. Simulate the Dock quit
# or loginwindow's logout reason without sending a system-wide logout event.
set -euo pipefail
case "${1:-logout}" in
    logout|dock) ;;
    *) echo "usage: $0 logout|dock"; exit 2 ;;
esac
if ! model=$(/usr/sbin/sysctl -n hw.model) ||
   ! vmm=$(/usr/sbin/sysctl -n kern.hv_vmm_present) ||
   [[ $model != VirtualMac* || $vmm != 1 ]]; then
    echo "Refusing to run outside a virtual Mac" >&2
    exit 2
fi

# Keep the child handle and the PID-addressed Apple event in the same process.
exec /usr/bin/swift - "${1:-logout}" <<'SWIFT'
import AppKit
import Carbon

enum Failure: Error {
    case alreadyRunning, invalidBundle, startup, quitTimeout, settings, crashReport
}

func checkQuit(_ mode: String) throws {
    let id = "io.github.linkdownloader.mac"
    guard NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else {
        throw Failure.alreadyRunning
    }
    let app = URL(fileURLWithPath: "/Applications/链接解析下载器.app")
    guard app.resolvingSymlinksInPath().path == app.path,
          Bundle(url: app)?.bundleIdentifier == id else { throw Failure.invalidBundle }

    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("ld-logout-" + UUID().uuidString)
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    let data = root.appendingPathComponent("appdata/VideoDownloader")
    let downloads = root.appendingPathComponent("downloads")
    try files.createDirectory(at: data, withIntermediateDirectories: true)
    try files.createDirectory(at: downloads, withIntermediateDirectories: false)
    let config = data.appendingPathComponent("config.json")
    let settings: [String: Any] = ["tour_shown": true, "download_dir": downloads.path]
    try JSONSerialization.data(withJSONObject: settings).write(to: config)

    let child = Process()
    child.executableURL = app.appendingPathComponent("Contents/MacOS/LinkDownloader")
    var environment = ProcessInfo.processInfo.environment
    environment["APPDATA"] = root.appendingPathComponent("appdata").path
    child.environment = environment
    child.standardOutput = FileHandle.nullDevice
    child.standardError = FileHandle.nullDevice
    let start = Date()
    try child.run()
    defer { if child.isRunning { child.terminate() } }

    let log = data.appendingPathComponent("logs/app.log")
    for _ in 0..<60 {
        if !child.isRunning || files.fileExists(atPath: log.path) { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    guard child.isRunning, files.fileExists(atPath: log.path) else { throw Failure.startup }
    Thread.sleep(forTimeInterval: 4)
    try files.removeItem(at: config)

    let pid = child.processIdentifier
    guard child.isRunning, let running = NSRunningApplication(processIdentifier: pid),
          running.bundleIdentifier == id, running.bundleURL?.path == app.path else { throw Failure.startup }
    let event = NSAppleEventDescriptor(
        eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
        targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    if mode == "logout" {
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(kAELogOut)), forKeyword: AEKeyword(kAEQuitReason))
    }
    guard child.isRunning, !running.isTerminated, running.processIdentifier == child.processIdentifier,
          running.bundleIdentifier == id, running.bundleURL?.path == app.path,
          running.executableURL?.path == child.executableURL?.path else { throw Failure.startup }
    _ = try event.sendEvent(options: .noReply, timeout: 15)
    for _ in 0..<30 {
        if !child.isRunning { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    guard !child.isRunning else { throw Failure.quitTimeout }
    guard let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any],
          let geometry = saved["window_geometry"] as? String, !geometry.isEmpty else { throw Failure.settings }

    Thread.sleep(forTimeInterval: 3)
    let reports = files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    if files.fileExists(atPath: reports.path) {
        guard let entries = files.enumerator(at: reports, includingPropertiesForKeys: [.contentModificationDateKey])
        else { throw Failure.crashReport }
        for case let file as URL in entries where file.lastPathComponent.hasPrefix("LinkDownloader") {
            if let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date >= start { throw Failure.crashReport }
        }
    }
    print("PASS \(mode) quit")
}

do {
    try checkQuit(CommandLine.arguments[1])
} catch Failure.alreadyRunning {
    print("Refusing to run because LinkDownloader is already running")
    exit(2)
} catch {
    print("FAIL: \(error)")
    exit(1)
}
SWIFT
