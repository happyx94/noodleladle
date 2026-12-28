import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

/// Follows real redirects against scripts/redirect_test_server.py. Skipped unless REDIRECT_TEST_SERVER is set to the
/// redirecting server's root, for example `http://127.0.0.1:8091`. CI sets REDIRECT_TEST_REQUIRED so a missing
/// server fails instead of skipping.
final class RedirectTests: XCTestCase {
    private func server() throws -> String {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["REDIRECT_TEST_SERVER"], !value.isEmpty else {
            if env["REDIRECT_TEST_REQUIRED"] == "1" { XCTFail("REDIRECT_TEST_SERVER must be set in CI") }
            throw XCTSkip("REDIRECT_TEST_SERVER not set")
        }
        return value
    }

    private func echoed(_ path: String) async throws -> [String: JSONValue] {
        let c = try ComfyUIClient(
            baseURL: URL(string: try server() + path)!,
            headers: ["Authorization": "Bearer t", "X-Api-Key": "k", "Cookie": "c=1", "X-Trace": "1"])
        return try await c.systemStats().raw
    }

    func testCrossOriginRedirectDropsCredentials() async throws {
        for path in ["/cross", "/cross-host"] {
            let h = try await echoed(path)
            XCTAssertEqual(h["x-served-by"], "b", path)
            XCTAssertNil(h["authorization"], path)
            XCTAssertNil(h["x-api-key"], path)
            XCTAssertNil(h["cookie"], path)
            // Every header passed to the client counts as sensitive, so this one is dropped too.
            XCTAssertNil(h["x-trace"], path)
        }
    }

    func testSameOriginRedirectKeepsCredentials() async throws {
        let h = try await echoed("/same")
        XCTAssertEqual(h["x-served-by"], "a")
        XCTAssertEqual(h["authorization"], "Bearer t")
        XCTAssertEqual(h["x-api-key"], "k")
        XCTAssertEqual(h["x-trace"], "1")
    }

    func testRelativeRedirectBehindPathPrefix() async throws {
        // A relative Location resolves against the request URL, not the server root (Linux and Android used to
        // send this to /system_stats2).
        let h = try await echoed("/sub")
        let path = try XCTUnwrap(h["x-path"]?.stringValue)
        XCTAssertTrue(path.hasPrefix("/sub/") && path.hasSuffix("/system_stats2"), path)
        XCTAssertEqual(h["x-api-key"], "k")
    }
}
