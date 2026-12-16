import Foundation
import XCTest
@testable import PanKit

enum PanKitTestIsolationViolation: Error, Equatable {
    case forbiddenPath(label: String, resolvedPath: String, forbiddenRoot: String)
    case standardUserDefaults(label: String)
}

enum PanKitTestIsolationGuard {
    static func realHomeDirectories() -> [String] {
        var homes: [String] = []
        func appendUnique(_ raw: String) {
            let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
            if !resolved.isEmpty && !homes.contains(resolved) {
                homes.append(resolved)
            }
        }
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            appendUnique(String(cString: dir))
        }
        appendUnique(NSHomeDirectory())
        return homes
    }

    private static func isSameOrChild(_ candidate: String, of root: String) -> Bool {
        if candidate == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(prefix)
    }

    private static func resolvePath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    @discardableResult
    static func assertIsolatedURL(_ url: URL, label: String = "pan path") throws -> String {
        let resolved = resolvePath(url)
        let tempRoot = resolvePath(FileManager.default.temporaryDirectory)
        if isSameOrChild(resolved, of: tempRoot) {
            return resolved
        }

        let forbiddenSubtrees = [
            "Library/Application Support",
            "Library/Preferences",
            "Library/Containers",
            "Library/Group Containers",
            "Library/Caches",
            "Documents",
            "VideoDownloader",
            "PanDL",
            ".config/VideoDownloader",
            ".config/LinkDownloader",
            ".config/PanDL",
        ]
        for home in realHomeDirectories() {
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            if resolved == home {
                throw PanKitTestIsolationViolation.forbiddenPath(label: label, resolvedPath: resolved, forbiddenRoot: home)
            }
            for rel in forbiddenSubtrees {
                let forbidden = resolvePath(homeURL.appendingPathComponent(rel))
                if isSameOrChild(resolved, of: forbidden) {
                    throw PanKitTestIsolationViolation.forbiddenPath(
                        label: label,
                        resolvedPath: resolved,
                        forbiddenRoot: forbidden
                    )
                }
            }
        }
        return resolved
    }

    static func assertIsolatedConfiguration(_ config: LivePanEngineConfiguration) throws {
        try assertIsolatedURL(URL(fileURLWithPath: config.dataDir), label: "LivePanEngineConfiguration.dataDir")
        try assertIsolatedURL(URL(fileURLWithPath: config.downloadDir), label: "LivePanEngineConfiguration.downloadDir")
    }

    static func assertIsolatedUserDefaults(_ defaults: UserDefaults, label: String = "UserDefaults") throws {
        if defaults === UserDefaults.standard {
            throw PanKitTestIsolationViolation.standardUserDefaults(label: label)
        }
    }
}

final class PanKitTestIsolationGuardTests: XCTestCase {
    func testGuardFiresOnRealPanDataDirsAndStandardUserDefaults() throws {
        let realHome = URL(fileURLWithPath: try XCTUnwrap(PanKitTestIsolationGuard.realHomeDirectories().first))
        let badConfig = LivePanEngineConfiguration(
            dataDir: realHome.appendingPathComponent("Library/Application Support/VideoDownloader/pan").path,
            downloadDir: realHome.appendingPathComponent("Documents/链接解析下载器").path,
            appVersion: "test",
            keyHex: String(repeating: "a", count: 64)
        )
        XCTAssertThrowsError(try PanKitTestIsolationGuard.assertIsolatedConfiguration(badConfig)) { err in
            guard case PanKitTestIsolationViolation.forbiddenPath = err else {
                return XCTFail("Expected forbiddenPath, got \(err)")
            }
        }

        for bad in [
            realHome.appendingPathComponent("Library/Application Support/PanDL"),
            realHome.appendingPathComponent("Library/Preferences/io.github.linkdownloader.mac.plist"),
            realHome.appendingPathComponent(".config/PanDL"),
        ] {
            XCTAssertThrowsError(try PanKitTestIsolationGuard.assertIsolatedURL(bad))
        }

        XCTAssertThrowsError(try PanKitTestIsolationGuard.assertIsolatedUserDefaults(.standard))
    }

    func testGuardAllowsTemporaryDirectoryConfiguration() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-pankit-iso-\(UUID().uuidString)", isDirectory: true)
        let okConfig = LivePanEngineConfiguration(
            dataDir: tempRoot.appendingPathComponent("pan", isDirectory: true).path,
            downloadDir: tempRoot.appendingPathComponent("downloads", isDirectory: true).path,
            appVersion: "test",
            keyHex: String(repeating: "a", count: 64)
        )
        try PanKitTestIsolationGuard.assertIsolatedConfiguration(okConfig)
    }
}
