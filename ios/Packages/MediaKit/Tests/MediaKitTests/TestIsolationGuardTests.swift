import Foundation
import XCTest
@testable import MediaKit

enum MediaKitTestIsolationViolation: Error, Equatable {
    case forbiddenPath(label: String, resolvedPath: String, forbiddenRoot: String)
    case standardUserDefaults(label: String)
}

enum MediaKitTestIsolationGuard {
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
    static func assertIsolatedURL(_ url: URL, label: String = "media path") throws -> String {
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
            ".config/VideoDownloader",
            ".config/LinkDownloader",
        ]
        for home in realHomeDirectories() {
            let homeURL = URL(fileURLWithPath: home, isDirectory: true)
            if resolved == home {
                throw MediaKitTestIsolationViolation.forbiddenPath(label: label, resolvedPath: resolved, forbiddenRoot: home)
            }
            for rel in forbiddenSubtrees {
                let forbidden = resolvePath(homeURL.appendingPathComponent(rel))
                if isSameOrChild(resolved, of: forbidden) {
                    throw MediaKitTestIsolationViolation.forbiddenPath(
                        label: label,
                        resolvedPath: resolved,
                        forbiddenRoot: forbidden
                    )
                }
            }
        }
        return resolved
    }

    static func assertIsolatedUserDefaults(_ defaults: UserDefaults, label: String = "UserDefaults") throws {
        if defaults === UserDefaults.standard {
            throw MediaKitTestIsolationViolation.standardUserDefaults(label: label)
        }
    }
}

final class MediaKitTestIsolationGuardTests: XCTestCase {
    func testGuardFiresOnRealUserPathsAndStandardUserDefaults() throws {
        let realHome = URL(fileURLWithPath: try XCTUnwrap(MediaKitTestIsolationGuard.realHomeDirectories().first))
        for bad in [
            realHome.appendingPathComponent("Library/Application Support/VideoDownloader"),
            realHome.appendingPathComponent("Library/Preferences/io.github.linkdownloader.mac.plist"),
            realHome.appendingPathComponent("Library/Containers/io.github.linkdownloader.mac/Data"),
            realHome.appendingPathComponent(".config/VideoDownloader"),
        ] {
            XCTAssertThrowsError(try MediaKitTestIsolationGuard.assertIsolatedURL(bad)) { err in
                guard case MediaKitTestIsolationViolation.forbiddenPath = err else {
                    return XCTFail("Expected forbiddenPath for \(bad.path), got \(err)")
                }
            }
        }

        XCTAssertThrowsError(try MediaKitTestIsolationGuard.assertIsolatedUserDefaults(.standard)) { err in
            XCTAssertEqual(err as? MediaKitTestIsolationViolation, .standardUserDefaults(label: "UserDefaults"))
        }
    }

    func testGuardAllowsTemporaryDirectoryPaths() throws {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ld-mediakit-iso-\(UUID().uuidString)", isDirectory: true)
        _ = try MediaKitTestIsolationGuard.assertIsolatedURL(workDir)
    }
}
