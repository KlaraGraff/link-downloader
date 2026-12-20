import Darwin
import XCTest

enum CookieLoginGuard {
    typealias GuestInfo = (model: String, vmmPresent: Int32)

    static func guestInfo() -> GuestInfo? {
        var model = [CChar](repeating: 0, count: 256)
        var size = model.count
        guard sysctlbyname("hw.model", &model, &size, nil, 0) == 0,
            size > 1, size <= model.count, model.firstIndex(of: 0) == size - 1,
            let name = String(validatingUTF8: model)
        else { return nil }

        var flag: Int32 = 0
        size = MemoryLayout.size(ofValue: flag)
        guard sysctlbyname("kern.hv_vmm_present", &flag, &size, nil, 0) == 0,
            size == MemoryLayout<Int32>.size
        else { return nil }
        return (name, flag)
    }

    static func verifiedHome(
        env: [String: String] = ProcessInfo.processInfo.environment,
        probe: () -> GuestInfo? = guestInfo
    ) throws -> URL {
        guard env["LD_HOST_BROWSER_TESTS"] == "1" else {
            throw XCTSkip("Real browser tests require LD_HOST_BROWSER_TESTS=1")
        }
        guard let account = getpwuid(getuid()), let directory = account.pointee.pw_dir else {
            throw XCTSkip("Cannot verify the account home for browser tests")
        }
        let home = URL(fileURLWithPath: String(cString: directory)).resolvingSymlinksInPath()
        // macOS redirects the sandboxed XCTest runner's home to its own container.
        // The external app and browser must use the account home, never the runner's.
        let runnerHome = home.appendingPathComponent(
            "Library/Containers/io.github.linkdownloader.mac.uitests.xctrunner/Data"
        )
        for key in ["HOME", "CFFIXED_USER_HOME"] {
            if key == "CFFIXED_USER_HOME" && env[key] == nil { continue }
            guard let path = env[key], path.hasPrefix("/") else {
                throw XCTSkip("\(key) must be an absolute path for browser tests")
            }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard resolved.path == home.path || resolved.path == runnerHome.path else {
                throw XCTSkip("\(key) must match the account or XCTest runner home to avoid Keychain prompts")
            }
        }

        try requireGuest(probe: probe)
        return home
    }

    static func requireGuest(probe: () -> GuestInfo? = guestInfo) throws {
        guard let guest = probe(), guest.model.hasPrefix("VirtualMac"), guest.vmmPresent == 1 else {
            throw XCTSkip("UI tests require a disposable virtual Mac")
        }
    }
}

final class CookieLoginGuardTests: XCTestCase {
    func testOptedInHomesRequireVerifiedGuest() throws {
        let account = try XCTUnwrap(getpwuid(getuid()))
        let home = String(cString: account.pointee.pw_dir)
        let runner = home + "/Library/Containers/io.github.linkdownloader.mac.uitests.xctrunner/Data"
        let rejected: [CookieLoginGuard.GuestInfo?] = [
            ("Mac14,2", 0), ("Mac14,2", 1), ("VirtualMac2,1", 0), nil,
        ]
        for path in [home, runner] {
            let env = ["LD_HOST_BROWSER_TESTS": "1", "HOME": path]
            // Both paths must reach the guest check, even when CFFIXED_USER_HOME is absent.
            XCTAssertNoThrow(try CookieLoginGuard.verifiedHome(env: env) { ("VirtualMac2,1", 1) })
            for result in rejected {
                XCTAssertThrowsError(try CookieLoginGuard.verifiedHome(env: env) { result }) {
                    XCTAssertTrue($0 is XCTSkip)
                }
            }
        }
    }
}
