import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

final class JobsTests: XCTestCase {
    let base = URL(string: "http://comfy.test/comfy")!
    static let done = "0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0b"
    static let running = "11111111-2222-4333-8444-555555555555"

    static let doneJSON = """
        {"id": "\(done)", "status": "completed", "priority": 7, "create_time": 1766000000123,
         "execution_start_time": 1766000001000, "execution_end_time": 1766000002500,
         "outputs_count": 1, "previewable_outputs_count": 1,
         "preview_output": {"filename": "x_00001_.png", "subfolder": "", "type": "output", "nodeId": "9", "mediaType": "images"},
         "workflow_id": "wf-1",
         "outputs": {"9": {"images": [{"filename": "x_00001_.png", "subfolder": "", "type": "output"}]}},
         "execution_status": {"status_str": "success", "completed": true, "messages": []},
         "execution_meta": {"9": {"node_id": "9"}},
         "workflow": {"prompt": {"9": {"class_type": "SaveImage"}}, "extra_data": {}},
         "future_field": 1}
        """

    func client(_ handler: @escaping StubProtocol.Handler) throws -> ComfyUIClient {
        StubProtocol.reset(handler)
        return try ComfyUIClient(baseURL: base, session: StubProtocol.session())
    }

    func query(_ r: StubProtocol.Recorded) -> [String: String] {
        let items = URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    }

    func escapedPath(_ r: StubProtocol.Recorded) -> String {
        URLComponents(url: r.url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
    }

    func testJobsList() async throws {
        let c = try client { _ in
            (200, json("""
                {"jobs": [
                  {"id": "\(Self.running)", "status": "in_progress", "priority": 8, "create_time": 1766000003000, "outputs_count": 0},
                  {"id": "\(Self.done)", "status": "failed", "priority": -2, "execution_error": {"node_id": "4", "node_type": "KSampler", "exception_message": "boom", "exception_type": "RuntimeError", "traceback": ["a"]}, "outputs_count": 0},
                  "not a job"
                ], "pagination": {"offset": 2, "limit": 2, "total": 9, "has_more": true}}
                """))
        }
        let page = try await c.jobs(
            JobsQuery(status: [.inProgress, .failed, ""], workflowID: "wf 1", sortBy: .executionDuration, ascending: true, limit: 2, offset: 2))
        let r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(path(r), "/comfy/api/jobs")
        XCTAssertEqual(
            query(r),
            ["status": "in_progress,failed", "workflow_id": "wf 1", "sort_by": "execution_duration", "sort_order": "asc", "limit": "2", "offset": "2"])
        XCTAssertEqual(page.offset, 2)
        XCTAssertEqual(page.limit, 2)
        XCTAssertEqual(page.total, 9)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.jobs.count, 2)

        let run = page.jobs[0]
        XCTAssertEqual(run.id, Self.running)
        XCTAssertEqual(run.status, .inProgress)
        XCTAssertEqual(run.priority, 8)
        XCTAssertEqual(run.created, Date(timeIntervalSince1970: 1_766_000_003))
        XCTAssertNil(run.started)
        XCTAssertNil(run.failure)
        XCTAssertNil(run.outputs)
        XCTAssertEqual(run.files(), [])

        let failed = page.jobs[1]
        XCTAssertEqual(failed.priority, -2)
        let f = try XCTUnwrap(failed.failure)
        XCTAssertEqual(f.promptID, Self.done)
        XCTAssertEqual(f.nodeID, "4")
        XCTAssertEqual(f.nodeType, "KSampler")
        XCTAssertEqual(f.exceptionMessage, "boom")
        XCTAssertEqual(f.traceback, ["a"])

        // Defaults send no query at all.
        _ = try await c.jobs()
        XCTAssertNil(StubProtocol.requests.last?.url.query)
    }

    func testJobsBadResponses() async throws {
        let reply = Locked<(Int, String)>((200, ""))
        let c = try client { _ in reply.withLock { r in (r.0, json(r.1)) } }

        reply.withLock { $0 = (200, #"{"pagination": {}}"#) }
        do {
            _ = try await c.jobs()
            XCTFail("expected an error")
        } catch is UnexpectedResponse {}

        reply.withLock { $0 = (400, #"{"error": "sort_by must be 'created_at' or 'execution_duration'"}"#) }
        do {
            _ = try await c.jobs(JobsQuery(status: ["nope"]))
            XCTFail("expected an error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 400)
            XCTAssertTrue(e.message.contains("sort_by must be"), e.message)
        }

        reply.withLock { $0 = (200, #"{"jobs": [], "pagination": {"offset": 0, "limit": null, "total": 0, "has_more": false}}"#) }
        let page = try await c.jobs()
        XCTAssertEqual(page.jobs, [])
        XCTAssertNil(page.limit)
        XCTAssertFalse(page.hasMore)
    }

    func testJobDetail() async throws {
        let c = try client { r in
            if r.url.path.hasSuffix("/" + Self.done) { return (200, json(Self.doneJSON)) }
            return (404, json(#"{"error": "Job not found"}"#))
        }
        let j = try await XCTUnwrapAsync(try await c.job(Self.done))
        XCTAssertEqual(escapedPath(try XCTUnwrap(StubProtocol.requests.last)), "/comfy/api/jobs/" + Self.done)
        XCTAssertEqual(j.status, .completed)
        XCTAssertEqual(j.outputsCount, 1)
        XCTAssertEqual(j.previewableOutputsCount, 1)
        XCTAssertEqual(j.workflowID, "wf-1")
        let started = try XCTUnwrap(j.started)
        let ended = try XCTUnwrap(j.ended)
        XCTAssertEqual(ended.timeIntervalSince(started), 1.5, accuracy: 0.0001)
        XCTAssertEqual(j.files(), [OutputFile(nodeID: "9", kind: "images", file: FileRef(filename: "x_00001_.png"))])
        XCTAssertEqual(j.previewOutput?["nodeId"], "9")
        XCTAssertEqual(j.executionStatus?["status_str"], "success")
        XCTAssertNotNil(j.executionMeta)
        XCTAssertNotNil(j.workflow?["prompt"]?.objectValue)
        XCTAssertNil(j.failure)
        XCTAssertNotNil(j.raw["future_field"])

        let unknown = try await c.job("a/b")
        XCTAssertNil(unknown)
        XCTAssertEqual(escapedPath(try XCTUnwrap(StubProtocol.requests.last)), "/comfy/api/jobs/a%2Fb")

        let n = StubProtocol.requests.count
        do {
            _ = try await c.job("")
            XCTFail("expected an error")
        } catch is InvalidJobID {}
        XCTAssertEqual(StubProtocol.requests.count, n, "empty id was sent")
    }

    func testCancelJobs() async throws {
        let c = try client { r in
            guard r.method == "POST" else { return (405, Data()) }
            if r.url.path.hasSuffix("/\(Self.running)/cancel") { return (200, json(#"{"cancelled": true}"#)) }
            if r.url.path == "/comfy/api/jobs/cancel" {
                let hit = String(decoding: r.body, as: UTF8.self).contains(Self.running)
                return (200, json(#"{"cancelled": \#(hit)}"#))
            }
            return (200, json(#"{"cancelled": false}"#))
        }
        var ok = try await c.cancelJob(Self.running)
        XCTAssertTrue(ok)
        var r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(path(r), "/comfy/api/jobs/\(Self.running)/cancel")
        XCTAssertEqual(r.headers["Content-Type"], "application/json")
        XCTAssertEqual(try JSONValue.parse(r.body), .object([:]))
        ok = try await c.cancelJob("whatever")
        XCTAssertFalse(ok)

        ok = try await c.cancelJobs([Self.done, Self.running])
        XCTAssertTrue(ok)
        r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(try JSONValue.parse(r.body), ["job_ids": [.string(Self.done), .string(Self.running)]])
        ok = try await c.cancelJobs([Self.done])
        XCTAssertFalse(ok)

        let n = StubProtocol.requests.count
        for bad in [
            Self.done.uppercased(), "{\(Self.done)}", Self.done.replacingOccurrences(of: "-", with: ""), "urn:uuid:\(Self.done)",
            Self.done + " ", "0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0g", "0f1e2d3c_4b5a-4987-8a6b-5c4d3e2f1a0b", "",
            "0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0\u{00E9}",
        ] {
            do {
                try await c.cancelJobs([Self.running, bad])
                XCTFail("\(bad): expected an error")
            } catch let e as InvalidJobID {
                XCTAssertEqual(e.ids, [bad])
            }
        }
        ok = try await c.cancelJobs([])
        XCTAssertFalse(ok)
        XCTAssertEqual(StubProtocol.requests.count, n, "requests sent for invalid or empty batches")
        do {
            try await c.cancelJob("")
            XCTFail("expected an error")
        } catch is InvalidJobID {}
    }

    func testCancelResponseWithoutField() async throws {
        let c = try client { _ in (200, json("{}")) }
        do {
            try await c.cancelJob(Self.running)
            XCTFail("expected an error")
        } catch is UnexpectedResponse {}
    }

    func testJobIDCheck() {
        for _ in 0..<50 {
            let id = UUID().uuidString.lowercased()
            XCTAssertTrue(ComfyUIClient.isJobID(id), id)
        }
        XCTAssertTrue(ComfyUIClient.isJobID("00000000-0000-0000-0000-000000000000"))
        for bad in [
            Self.done.uppercased(), "{\(Self.done)}", Self.done.replacingOccurrences(of: "-", with: ""), "urn:uuid:\(Self.done)",
            Self.done + " ", "0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0g", "", "0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0\u{00E9}",
        ] {
            XCTAssertFalse(ComfyUIClient.isJobID(bad), bad)
        }
    }

    func testJobsUnsupported() async throws {
        // What servers without the routes send: aiohttp's plain 404, or 405 when the path matches a GET-only route.
        let code = Locked(404)
        let c = try client { _ in
            let n = code.withLock { $0 }
            return (n, json(n == 404 ? "404: Not Found" : n == 405 ? "405: Method Not Allowed" : "boom"))
        }
        let calls: [(String, () async throws -> Void)] = [
            ("jobs", { _ = try await c.jobs() }),
            ("job", { _ = try await c.job(Self.done) }),
            ("cancelJob", { try await c.cancelJob(Self.done) }),
            ("cancelJobs", { try await c.cancelJobs([Self.done]) }),
        ]
        for n in [404, 405] {
            code.withLock { $0 = n }
            for (name, call) in calls {
                do {
                    try await call()
                    XCTFail("\(name) on \(n): expected an error")
                } catch let e as JobsUnsupported {
                    XCTAssertEqual(e.response.statusCode, n, name)
                    XCTAssertTrue(e.description.hasPrefix("server doesn't support this jobs API call"), e.description)
                } catch {
                    XCTFail("\(name) on \(n): \(error)")
                }
            }
        }
        // Other errors stay plain HTTP errors.
        code.withLock { $0 = 500 }
        do {
            _ = try await c.job(Self.done)
            XCTFail("expected an error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 500)
        }
    }

    func testProxyNotFound() async throws {
        // A proxy in front of an old server may answer 404 with its own JSON error. Only the jobs API's
        // "Job not found" means an unknown id.
        let c = try client { _ in (404, json(#"{"error": "Not Found"}"#)) }
        for (name, call) in [
            ("jobs", { _ = try await c.jobs() }),
            ("job", { _ = try await c.job(Self.done) }),
            ("cancelJob", { try await c.cancelJob(Self.done) }),
        ] as [(String, () async throws -> Void)] {
            do {
                try await call()
                XCTFail("\(name): expected an error")
            } catch is JobsUnsupported {
            } catch {
                XCTFail("\(name): \(error)")
            }
        }
    }
}

func XCTUnwrapAsync<T>(
    _ value: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line
) async throws -> T {
    let v = try await value()
    return try XCTUnwrap(v, file: file, line: line)
}
