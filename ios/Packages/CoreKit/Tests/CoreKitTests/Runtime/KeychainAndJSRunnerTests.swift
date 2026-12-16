import Foundation
import XCTest
@testable import CoreKit

final class KeychainAndJSRunnerTests: XCTestCase {
    // MARK: - KeychainStore / VDS1 AES-256-GCM

    func testKeychainStoreAESGCMRoundTripAndVDS1Format() throws {
        let store = KeychainStore.inMemory()
        let plaintext = Data("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t1893456000\tSID\tabc123\n".utf8)

        let vds1A = try store.protectVDS1(plaintext)
        let vds1B = try store.protectVDS1(plaintext)

        // Must carry VDS1 magic header and unique random 12-byte GCM nonces.
        XCTAssertEqual(vds1A.prefix(4), Data("VDS1".utf8))
        XCTAssertEqual(vds1B.prefix(4), Data("VDS1".utf8))
        XCTAssertNotEqual(vds1A, vds1B)
        XCTAssertEqual(vds1A.count, 4 + 12 + plaintext.count + 16)

        XCTAssertEqual(try store.unprotectVDS1(vds1A), plaintext)
        XCTAssertEqual(try store.unprotectVDS1(vds1B), plaintext)

        // Tampering with ciphertext/tag must fail authentication.
        var tampered = vds1A
        tampered[tampered.count - 1] ^= 0xFF
        XCTAssertThrowsError(try store.unprotectVDS1(tampered)) { err in
            XCTAssertEqual(err as? KeychainStoreError, .invalidCiphertext)
        }

        // Invalid magic header must fail cleanly.
        let badHeader = Data("XXXX".utf8) + vds1A.dropFirst(4)
        XCTAssertThrowsError(try store.unprotectVDS1(badHeader)) { err in
            XCTAssertEqual(err as? KeychainStoreError, .invalidVDS1Format)
        }

        // VDS0 fallback format (development plaintext) decodes cleanly.
        let vds0 = Data("VDS0".utf8) + plaintext
        XCTAssertEqual(try store.unprotectVDS1(vds0), plaintext)
    }

    func testKeychainStoreHexSecretPersistence() throws {
        let store = KeychainStore.inMemory()
        let key1 = try store.loadOrCreateHexSecret(account: StoragePaths.Keychain.panEngineKeyAccount, byteCount: 32)
        let key2 = try store.loadOrCreateHexSecret(account: StoragePaths.Keychain.panEngineKeyAccount, byteCount: 32)
        XCTAssertEqual(key1.count, 64)
        XCTAssertEqual(key1, key2)
    }

    func testKeychainStoreDefaultAndHostServicesUseSystemBackingAndInMemoryIsExplicit() throws {
        // Zero-argument and service-only initializers must resolve to SystemKeychainBacking (never in-memory).
        let defaultStore = KeychainStore()
        XCTAssertTrue(defaultStore.usesSystemKeychainBacking)
        XCTAssertFalse(defaultStore.usesInMemoryBacking)

        let customServiceStore = KeychainStore(service: "io.github.klaragraff.linkdownloader.test-check")
        XCTAssertTrue(customServiceStore.usesSystemKeychainBacking)
        XCTAssertFalse(customServiceStore.usesInMemoryBacking)

        let defaultHostServices = HostServicesImpl()
        XCTAssertTrue(defaultHostServices.usesSystemKeychainBacking)
        XCTAssertFalse(defaultHostServices.usesInMemoryKeychainBacking)

        // In-memory backing is only reachable via explicit factory or explicit backing injection.
        let inMemoryStore = KeychainStore.inMemory()
        XCTAssertTrue(inMemoryStore.usesInMemoryBacking)
        XCTAssertFalse(inMemoryStore.usesSystemKeychainBacking)

        let seededKey = Data(repeating: 0x42, count: 32)
        let seededA = KeychainStore.inMemory(keyData: seededKey)
        let seededB = KeychainStore.inMemory(keyData: seededKey)
        XCTAssertTrue(seededA.usesInMemoryBacking)
        XCTAssertFalse(seededA.usesSystemKeychainBacking)
        let payload = Data("seeded-secret".utf8)
        let sealed = try seededA.protectVDS1(payload)
        XCTAssertEqual(try seededB.unprotectVDS1(sealed), payload)

        let explicitBackingStore = KeychainStore(backing: InMemoryKeychainBacking())
        XCTAssertTrue(explicitBackingStore.usesInMemoryBacking)
        XCTAssertFalse(explicitBackingStore.usesSystemKeychainBacking)

        let isolatedHostServices = HostServicesImpl(keychainStore: .inMemory())
        XCTAssertTrue(isolatedHostServices.usesInMemoryKeychainBacking)
        XCTAssertFalse(isolatedHostServices.usesSystemKeychainBacking)
    }

    // MARK: - JSRunner / android_bridge.v8_script Compatibility

    /// Exact `_V8_HEAD` shim from `android/app/src/main/python/android_bridge.py` lines 1850-1879.
    private static let androidV8Head = """
    var __vd_out = null;
    globalThis.console = {log: function (s) { __vd_out = String(s); }, error: function () {}, warn: function () {},
      info: function () {}, debug: function () {}};
    if (typeof structuredClone === "undefined") globalThis.structuredClone = function (value) {
      const seen = new Map();
      const copy = function (x) {
        if (typeof x === "function" || typeof x === "symbol") throw new Error("DataCloneError");
        if (x === null || typeof x !== "object") return x;
        if (seen.has(x)) return seen.get(x);
        let out;
        const keep = function (o) { seen.set(x, o); return o; };
        if (Array.isArray(x)) { out = keep(new Array(x.length)); for (const k of Object.keys(x)) out[k] = copy(x[k]); return out; }
        if (x instanceof Date) return keep(new Date(x.getTime()));
        if (x instanceof RegExp) return keep(new RegExp(x.source, x.flags));
        if (x instanceof Map) { out = keep(new Map()); x.forEach(function (v, k) { out.set(copy(k), copy(v)); }); return out; }
        if (x instanceof Set) { out = keep(new Set()); x.forEach(function (v) { out.add(copy(v)); }); return out; }
        if (x instanceof ArrayBuffer) return keep(x.slice(0));
        if (ArrayBuffer.isView(x)) return keep(new x.constructor(x.buffer.slice(x.byteOffset, x.byteOffset + x.byteLength)));
        out = keep({});
        for (const k of Object.keys(x)) out[k] = copy(x[k]);
        return out;
      };
      return copy(value);
    };
    """

    func testJSRunnerExecutesRealV8ScriptFragmentWithStructuredClone() async throws {
        let runner = JSRunner(defaultTimeoutSeconds: 30)
        XCTAssertTrue(runner.isAvailable())

        // Mimics yt-dlp-ejs solver invocation wrapped in android_bridge.v8_script(stdin).
        let stdin = """
        const payload = {
          type: "result",
          requests: [{ type: "n", challenges: ["ZdZIqFPQK-Ty8wId"] }],
          meta: new Map([["player", "6a2b8527"]]),
          tags: new Set(["ios", "jsc"])
        };
        const cloned = structuredClone(payload);
        const solved = cloned.requests[0].challenges.map(c => c.split("").reverse().join(""));
        console.log(JSON.stringify({
          type: "result",
          responses: [{ type: "result", data: { [cloned.requests[0].challenges[0]]: solved[0] } }],
          player: cloned.meta.get("player"),
          hasJsc: cloned.tags.has("jsc")
        }));
        """
        let fullScript = Self.androidV8Head + stdin + "\n;__vd_out;"

        let output = try await runner.evaluate(fullScript)
        let data = try XCTUnwrap(output.data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["type"] as? String, "result")
        XCTAssertEqual(json["player"] as? String, "6a2b8527")
        XCTAssertEqual(json["hasJsc"] as? Bool, true)
        let responses = try XCTUnwrap(json["responses"] as? [[String: Any]])
        let responseData = try XCTUnwrap(responses.first?["data"] as? [String: String])
        XCTAssertEqual(responseData["ZdZIqFPQK-Ty8wId"], String("ZdZIqFPQK-Ty8wId".reversed()))
        XCTAssertGreaterThanOrEqual(runner.lastDurationMs, 0)
    }

    func testJSRunnerPropagatesExceptionsAndEmptyResults() async {
        let runner = JSRunner(defaultTimeoutSeconds: 10)

        do {
            _ = try await runner.evaluate("throw new Error('bad challenge');")
            XCTFail("Expected evaluationFailed")
        } catch let err as JSRunnerError {
            if case .evaluationFailed(let message) = err {
                XCTAssertTrue(message.contains("bad challenge"))
            } else {
                XCTFail("Unexpected JSRunnerError: \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await runner.evaluate("var x = 1; null;")
            XCTFail("Expected emptyResult")
        } catch let err as JSRunnerError {
            XCTAssertEqual(err, .emptyResult)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
