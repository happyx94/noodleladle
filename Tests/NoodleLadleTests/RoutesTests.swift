import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

final class RoutesTests: XCTestCase {
    let base = URL(string: "http://comfy.test/prefix/")!
    static let stats = #"{"system": {"comfyui_version": "0.3.40"}, "devices": []}"#
    static let queue = #"{"queue_running": [], "queue_pending": []}"#

    /// A server that answers `routes` (path to status and body) and 404s everything else.
    func client(_ routes: [String: (Int, String)]) throws -> ComfyUIClient {
        StubProtocol.reset { r in
            guard let hit = routes[r.url.path] else { return (404, Data()) }
            return (hit.0, json(hit.1))
        }
        return try ComfyUIClient(baseURL: base, session: StubProtocol.session())
    }

    var seen: [String] { StubProtocol.requests.map { "\($0.method) \($0.url.path)" } }

    func testCurrentServerUsesAPIPrefix() async throws {
        let c = try client(["/prefix/api/queue": (200, Self.queue)])
        _ = try await c.queue()
        XCTAssertEqual(seen, ["GET /prefix/api/queue"])
    }

    func testOldServerFallsBackOnceAndStays() async throws {
        let c = try client([
            "/prefix/system_stats": (200, Self.stats), "/prefix/queue": (200, Self.queue),
            "/prefix/prompt": (200, #"{"prompt_id": "p1", "number": 1}"#), "/prefix/view": (200, "PNG"),
        ])
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let q = try await c.queuePrompt(w)
        XCTAssertEqual(q.promptID, "p1")
        XCTAssertEqual(
            seen, ["POST /prefix/api/prompt", "GET /prefix/api/system_stats", "GET /prefix/system_stats", "POST /prefix/prompt"])
        let requests = StubProtocol.requests
        XCTAssertFalse(requests[0].body.isEmpty)
        XCTAssertEqual(requests[3].body, requests[0].body)
        XCTAssertEqual(requests[3].headers["Content-Type"], "application/json")

        StubProtocol.state.withLock { $0.requests = [] }
        _ = try await c.queue()
        let data = try await c.view(FileRef(filename: "a.png"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "PNG")
        XCTAssertEqual(seen, ["GET /prefix/queue", "GET /prefix/view"])
        XCTAssertEqual(c.viewURL(FileRef(filename: "a.png")).path, "/prefix/view")
    }

    /// A real 404 on a current server (a missing file) costs one check, then no more.
    func testRealNotFoundChecksOnce() async throws {
        let c = try client(["/prefix/api/system_stats": (200, Self.stats)])
        for _ in 0..<2 {
            do {
                _ = try await c.view(FileRef(filename: "gone.png"))
                XCTFail("expected a 404")
            } catch let e as ComfyHTTPError {
                XCTAssertEqual(e.statusCode, 404)
            }
        }
        XCTAssertEqual(seen, ["GET /prefix/api/view", "GET /prefix/api/system_stats", "GET /prefix/api/view"])
    }

    func testSuccessSettlesWithoutCheck() async throws {
        let c = try client(["/prefix/api/system_stats": (200, Self.stats)])
        _ = try await c.systemStats()
        do {
            _ = try await c.models(in: "nope")
            XCTFail("expected a 404")
        } catch is ComfyHTTPError {}
        XCTAssertEqual(seen, ["GET /prefix/api/system_stats", "GET /prefix/api/models/nope"])
    }

    /// An unclear check (a proxy asking for auth, a login page) doesn't switch paths and is tried again later.
    func testUnclearCheckStaysOpen() async throws {
        let c = try client(["/prefix/api/system_stats": (401, ""), "/prefix/system_stats": (200, "<html>login</html>")])
        for _ in 0..<2 {
            do {
                _ = try await c.queue()
                XCTFail("expected an error")
            } catch is ComfyHTTPError {}
        }
        XCTAssertEqual(
            seen, ["GET /prefix/api/queue", "GET /prefix/api/system_stats", "GET /prefix/api/queue", "GET /prefix/api/system_stats"])

        let c2 = try client(["/prefix/system_stats": (200, "<html>login</html>")])
        do {
            _ = try await c2.queue()
            XCTFail("expected an error")
        } catch is ComfyHTTPError {}
        XCTAssertEqual(seen, ["GET /prefix/api/queue", "GET /prefix/api/system_stats", "GET /prefix/system_stats"])
    }

    /// Calls that start together on an old server all end up on the old paths, even the ones whose 404 came
    /// back after another call had already found out.
    func testConcurrentFirstCallsOnOldServer() async throws {
        let c = try client(["/prefix/system_stats": (200, Self.stats), "/prefix/queue": (200, Self.queue)])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await c.queue() } }
            try await group.waitForAll()
        }
        _ = try await c.queue()
        XCTAssertEqual(seen.last, "GET /prefix/queue")
    }

    /// The jobs API only exists under `/api`, so it never falls back.
    func testJobsNeverFallBack() async throws {
        let c = try client(["/prefix/system_stats": (200, Self.stats)])
        do {
            _ = try await c.jobs()
            XCTFail("expected JobsUnsupported")
        } catch is JobsUnsupported {}
        XCTAssertEqual(seen, ["GET /prefix/api/jobs"])
    }

    func testStrippingAPI() {
        let b = URL(string: "http://h.test/my%20comfy/")!
        XCTAssertEqual(
            ComfyUIClient.strippingAPI(URL(string: "http://h.test/my%20comfy/api/history/a%2Fb?x=1"), base: b)?.absoluteString,
            "http://h.test/my%20comfy/history/a%2Fb?x=1")
        XCTAssertNil(ComfyUIClient.strippingAPI(URL(string: "http://h.test/my%20comfy/history"), base: b))
        XCTAssertNil(ComfyUIClient.strippingAPI(URL(string: "http://h.test/my%20comfy/apix/history"), base: b))
    }
}
