import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

final class ClientTests: XCTestCase {
    let base = URL(string: "http://comfy.test/prefix/")!

    func client(_ handler: @escaping StubProtocol.Handler, headers: [String: String] = [:]) throws -> ComfyUIClient {
        StubProtocol.reset(handler)
        return try ComfyUIClient(baseURL: base, headers: headers, session: StubProtocol.session())
    }

    func testURLsKeepPrefixAndEncode() throws {
        let c = try ComfyUIClient(baseURL: base, session: StubProtocol.session())
        let u = c.viewURL(FileRef(filename: "a b+c&d.png", subfolder: "x/y", type: "temp"))
        XCTAssertEqual(u.absoluteString, "http://comfy.test/prefix/api/view?filename=a%20b%2Bc%26d.png&subfolder=x%2Fy&type=temp")
        XCTAssertEqual(c.url(["history", "a/b"]).absoluteString, "http://comfy.test/prefix/history/a%2Fb")
        XCTAssertEqual(c.socketURL("id1").absoluteString, "ws://comfy.test/prefix/ws?clientId=id1")
        XCTAssertEqual(c.url(["models", ".."]).absoluteString, "http://comfy.test/prefix/models/%2E%2E")
        let tls = try ComfyUIClient(baseURL: URL(string: "https://h.test")!, session: StubProtocol.session())
        XCTAssertEqual(tls.socketURL("i").absoluteString, "wss://h.test/ws?clientId=i")
    }

    func testRejectsBadBaseURLs() {
        for bad in ["ftp://h.test", "http://h.test/?a=1", "http://h.test/#x", "file:///tmp"] {
            XCTAssertThrowsError(try ComfyUIClient(baseURL: URL(string: bad)!), bad) { XCTAssertTrue($0 is InvalidBaseURL) }
        }
    }

    func testBaseURLErrorsNeverRepeatTheURL() {
        for bad in ["http://h.test/?token=hunter2", "ftp://u:hunter2@h.test", "http://u:hunter2@h.test/#x", "comfy:hunter2@h.test"] {
            XCTAssertThrowsError(try ComfyUIClient(baseURL: URL(string: bad)!), bad) { error in
                XCTAssertFalse(String(describing: error).contains("hunter2"), "\(bad): \(error)")
                XCTAssertFalse(error.localizedDescription.contains("hunter2"), "\(bad): \(error.localizedDescription)")
            }
        }
    }

    func testQueuePromptSendsClientIDAndHeaders() async throws {
        let c = try client({ _ in (200, json(#"{"prompt_id": "p1", "number": 3, "node_errors": {}}"#)) }, headers: ["X-Token": "t"])
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let q = try await c.queuePrompt(w, promptID: "p1", front: true, extraData: ["k": 1])
        XCTAssertEqual(q.promptID, "p1")
        XCTAssertEqual(q.number, 3)
        let r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(path(r), "/prefix/api/prompt")
        XCTAssertEqual(r.headers["X-Token"], "t")
        let body = try JSONValue.parse(r.body)
        XCTAssertEqual(body["client_id"]?.stringValue, c.clientID)
        XCTAssertEqual(body["prompt_id"], "p1")
        XCTAssertEqual(body["front"], true)
        XCTAssertEqual(body["extra_data"], ["k": 1])
        XCTAssertEqual(body["prompt"]?["1"]?["class_type"], "SaveImage")
    }

    func testRejectedPrompt() async throws {
        let c = try client { _ in
            (400, json(#"{"error": {"type": "prompt_outputs_failed_validation", "message": "Prompt outputs failed validation", "details": ""}, "node_errors": {"1": {"errors": []}}}"#))
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        do {
            try await c.queuePrompt(w)
            XCTFail("expected rejection")
        } catch let e as PromptRejected {
            XCTAssertEqual(e.statusCode, 400)
            XCTAssertEqual(e.errorType, "prompt_outputs_failed_validation")
            XCTAssertEqual(Array(e.nodeErrors.keys), ["1"])
            XCTAssertEqual(e.description, "prompt rejected: Prompt outputs failed validation (nodes 1)")
        }
    }

    func testHTTPErrorMessage() async throws {
        let c = try client { _ in (500, json(#"{"error": "boom"}"#)) }
        do {
            _ = try await c.queue()
            XCTFail("expected error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 500)
            XCTAssertEqual(e.message, "HTTP 500: boom")
        }
    }

    func testQueueAndHistoryParsing() async throws {
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/queue": return (200, json(#"{"queue_running": [[1, "a", {}, {}, []]], "queue_pending": [[2, "b"], ["bad"]]}"#))
            case "/prefix/api/history/zz": return (200, json("{}"))
            default: return (404, Data())
            }
        }
        let q = try await c.queue()
        XCTAssertEqual(q.running.map(\.promptID), ["a"])
        XCTAssertEqual(q.pending.map(\.promptID), ["b"])
        let h = try await c.history(promptID: "zz")
        XCTAssertNil(h)
    }

    func testUploadImageIsMultipart() async throws {
        let c = try client { _ in (200, json(#"{"name": "cat (1).png", "subfolder": "", "type": "input"}"#)) }
        let ref = try await c.uploadImage(Data([1, 2, 3]), filename: "cat.png", overwrite: true)
        XCTAssertEqual(ref, FileRef(filename: "cat (1).png", type: "input"))
        let r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(path(r), "/prefix/api/upload/image")
        let type = try XCTUnwrap(r.headers["Content-Type"])
        XCTAssertTrue(type.hasPrefix("multipart/form-data; boundary="), type)
        let body = String(decoding: r.body, as: UTF8.self)
        XCTAssertTrue(body.contains(#"name="image"; filename="cat.png""#), body)
        XCTAssertTrue(body.contains("Content-Type: image/png"), body)
        XCTAssertTrue(body.contains("name=\"overwrite\"\r\n\r\ntrue\r\n"), body)
    }

    func testDownloadWritesFile() async throws {
        #if !canImport(Darwin)
            // Linux Foundation doesn't hand download tasks a file through a custom URLProtocol. The integration
            // test covers download on Linux against a real server.
            throw XCTSkip("download through URLProtocol needs Darwin")
        #else
            let c = try client { _ in (200, Data(repeating: 7, count: 1000)) }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("noodleladle-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dest) }
            let n = try await c.download(FileRef(filename: "v.mp4"), to: dest)
            XCTAssertEqual(n, 1000)
            XCTAssertEqual(try Data(contentsOf: dest).count, 1000)
        #endif
    }

    // MARK: run, without a socket (the stub refuses websockets, so run polls)

    func testRunPollsHistoryWhenSocketFails() async throws {
        let calls = Locked(0)
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1":
                let n = calls.withLock { n -> Int in
                    n += 1
                    return n
                }
                if n < 3 { return (200, json("{}")) }
                return (200, json(#"{"p1": {"outputs": {}, "status": {"status_str": "success", "completed": true, "messages": []}}}"#))
            case "/prefix/api/queue": return (200, json(#"{"queue_running": [[1, "p1"]], "queue_pending": []}"#))
            default: return (404, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let h = try await c.run(w, promptID: "p1", pollInterval: .milliseconds(50))
        XCTAssertTrue(h.succeeded)
        XCTAssertEqual(calls.withLock { $0 }, 3)
    }

    func testRunReportsFailureFromHistory() async throws {
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1":
                return (200, json(#"{"p1": {"outputs": {}, "status": {"status_str": "error", "completed": false, "messages": [["execution_error", {"node_id": "4", "node_type": "VAEDecode", "exception_message": "oom", "traceback": []}]]}}}"#))
            default: return (404, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        do {
            _ = try await c.run(w, promptID: "p1")
            XCTFail("expected failure")
        } catch let e as ExecutionFailed {
            XCTAssertEqual(e.promptID, "p1")
            XCTAssertEqual(e.nodeID, "4")
            XCTAssertEqual(e.exceptionMessage, "oom")
        }
        XCTAssertFalse(StubProtocol.requests.contains { path($0) == "/prefix/api/interrupt" }, "no cleanup for a finished prompt")
    }

    func testRunNoticesLostPrompt() async throws {
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1": return (200, json("{}"))
            case "/prefix/api/queue": return (200, json(#"{"queue_running": [], "queue_pending": []}"#))
            default: return (404, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        do {
            _ = try await c.run(w, promptID: "p1", pollInterval: .milliseconds(10))
            XCTFail("expected PromptLost")
        } catch let e as PromptLost {
            XCTAssertEqual(e.promptID, "p1")
        }
    }

    func testCancelledRunCleansUp() async throws {
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1": return (200, json("{}"))
            case "/prefix/api/queue": return (200, json(#"{"queue_running": [[1, "p1"]], "queue_pending": []}"#))
            default: return (200, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let task = Task { try await c.run(w, promptID: "p1", pollInterval: .milliseconds(50)) }
        // Wait until the prompt is queued and polling has started.
        // Where the websocket can't fail fast, run waits up to the 10s connect timeout before queueing.
        for _ in 0..<800 where !StubProtocol.requests.contains(where: { path($0) == "/prefix/api/history/p1" }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        let paths = StubProtocol.requests.map(path)
        let delete = StubProtocol.requests.first { path($0) == "/prefix/api/queue" && $0.method == "POST" }
        XCTAssertEqual(try delete.map { try JSONValue.parse($0.body) }, ["delete": ["p1"]], "\(paths)")
        let interrupt = StubProtocol.requests.first { path($0) == "/prefix/api/interrupt" }
        XCTAssertEqual(try interrupt.map { try JSONValue.parse($0.body) }, ["prompt_id": "p1"], "\(paths)")
    }

    func testRunRetriesTransientErrors() async throws {
        let calls = Locked(0)
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1":
                let n = calls.withLock { n -> Int in
                    n += 1
                    return n
                }
                if n == 1 { return (502, Data("bad gateway".utf8)) }
                return (200, json(#"{"p1": {"outputs": {}, "status": {"status_str": "success", "completed": true}}}"#))
            default: return (404, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let h = try await c.run(w, promptID: "p1", pollInterval: .milliseconds(10))
        XCTAssertTrue(h.succeeded)
        XCTAssertFalse(StubProtocol.requests.contains { path($0) == "/prefix/api/interrupt" })
    }

    func testCleanupLeavesOtherRunningPromptsAlone() async throws {
        let c = try client { r in
            switch path(r) {
            case "/prefix/api/prompt": return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case "/prefix/api/history/p1": return (200, json("{}"))
            case "/prefix/api/queue": return (200, json(#"{"queue_running": [[1, "someone-else"]], "queue_pending": [[2, "p1"]]}"#))
            default: return (200, Data())
            }
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        let task = Task { try await c.run(w, promptID: "p1", pollInterval: .milliseconds(50)) }
        // Where the websocket can't fail fast, run waits up to the 10s connect timeout before queueing.
        for _ in 0..<800 where !StubProtocol.requests.contains(where: { path($0) == "/prefix/api/history/p1" }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertTrue(StubProtocol.requests.contains { path($0) == "/prefix/api/queue" && $0.method == "POST" })
        XCTAssertFalse(StubProtocol.requests.contains { path($0) == "/prefix/api/interrupt" }, "must not interrupt another prompt")
    }

    func testRunRejectedPromptIsNotCleanedUp() async throws {
        let c = try client { r in
            path(r) == "/prefix/api/prompt" ? (400, json(#"{"error": {"type": "invalid_prompt", "message": "nope"}, "node_errors": {}}"#)) : (200, Data())
        }
        let w = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
        do {
            _ = try await c.run(w)
            XCTFail("expected rejection")
        } catch is PromptRejected {}
        XCTAssertFalse(StubProtocol.requests.contains { path($0) == "/prefix/api/interrupt" })
    }

    // MARK: cleanup rounds and interrupt retries

    private func plainWorkflow() throws -> Workflow {
        try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {}}}"#)
    }

    /// Starts run, waits until it polls history (so the prompt is queued), cancels it and waits for it to end.
    private func cancelOncePolling(_ c: ComfyUIClient) async throws {
        let w = try plainWorkflow()
        let task = Task { try await c.run(w, promptID: "p1", pollInterval: .milliseconds(50)) }
        // Where the websocket can't fail fast, run waits up to the 10s connect timeout before queueing.
        for _ in 0..<800 where !StubProtocol.requests.contains(where: { path($0) == "/prefix/api/history/p1" }) {
            try await Task.sleep(for: .milliseconds(25))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
    }

    private var interrupts: Int { StubProtocol.requests.filter { path($0) == "/prefix/api/interrupt" }.count }
    private var deletes: Int { StubProtocol.requests.filter { path($0) == "/prefix/api/queue" && $0.method == "POST" }.count }

    /// On a server that honors prompt_id, an interrupt that didn't take is sent again while the prompt still shows
    /// as running, and stops once it's gone.
    func testCleanupResendsInterruptUntilStopped() async throws {
        let sent = Locked(0)
        let c = try client { r in
            switch (r.method, path(r)) {
            case ("POST", "/prefix/api/prompt"): return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case (_, "/prefix/api/history/p1"): return (200, json("{}"))
            case (_, "/prefix/api/system_stats"): return (200, json(#"{"system": {"comfyui_version": "0.50.0"}}"#))
            case ("POST", "/prefix/api/interrupt"):
                sent.withLock { $0 += 1 }
                return (200, Data())
            case ("GET", "/prefix/api/queue"):
                // The first two interrupts are dropped; the third one takes.
                return sent.withLock { $0 } >= 3
                    ? (200, json(#"{"queue_running": [], "queue_pending": []}"#))
                    : (200, json(#"{"queue_running": [[1, "p1"]], "queue_pending": []}"#))
            default: return (200, Data())
            }
        }
        try await cancelOncePolling(c)
        XCTAssertEqual(interrupts, 3)
        XCTAssertEqual(deletes, 1, "the queue answer came back, so one round is enough")
    }

    /// Older servers ignore prompt_id and stop whatever runs, so they get one interrupt and no resends.
    func testCleanupSendsOneInterruptToOlderServers() async throws {
        let c = try client { r in
            switch (r.method, path(r)) {
            case ("POST", "/prefix/api/prompt"): return (200, json(#"{"prompt_id": "p1", "number": 1}"#))
            case (_, "/prefix/api/history/p1"): return (200, json("{}"))
            case (_, "/prefix/api/system_stats"): return (200, json(#"{"system": {"comfyui_version": "0.3.40"}}"#))
            case ("GET", "/prefix/api/queue"): return (200, json(#"{"queue_running": [[1, "p1"]], "queue_pending": []}"#))
            default: return (200, Data())
            }
        }
        try await cancelOncePolling(c)
        XCTAssertEqual(interrupts, 1)
    }

    /// A 5xx from the queue request leaves it open whether the prompt got in, so cleanup waits a moment and makes
    /// two rounds, each sending a delete. The prompt never shows as running, so no interrupt goes out.
    func testCleanupChecksAgainWhenQueueAnswerIsMissing() async throws {
        let c = try client { r in
            switch (r.method, path(r)) {
            case ("POST", "/prefix/api/prompt"): return (502, Data("bad gateway".utf8))
            case ("GET", "/prefix/api/queue"): return (200, json(#"{"queue_running": [], "queue_pending": [[1, "p1"]]}"#))
            default: return (200, Data())
            }
        }
        let start = ContinuousClock.now
        do {
            _ = try await c.run(try plainWorkflow(), promptID: "p1")
            XCTFail("expected the HTTP error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 502)
        }
        XCTAssertEqual(deletes, 2, "\(StubProtocol.requests.map(path))")
        XCTAssertEqual(interrupts, 0, "the prompt was never running")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(600))
    }

    /// A 4xx means the request was turned away, so cleanup makes one quick round instead of waiting.
    func testCleanupMakesOneRoundAfterA4xx() async throws {
        let c = try client { r in
            switch (r.method, path(r)) {
            case ("POST", "/prefix/api/prompt"): return (403, Data("forbidden".utf8))
            case ("GET", "/prefix/api/queue"): return (200, json(#"{"queue_running": [], "queue_pending": []}"#))
            default: return (200, Data())
            }
        }
        let start = ContinuousClock.now
        do {
            _ = try await c.run(try plainWorkflow(), promptID: "p1")
            XCTFail("expected the HTTP error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 403)
        }
        XCTAssertEqual(deletes, 1)
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(300) + ComfyUIClient.connectTimeout)
    }

    func testVersionAtLeast() {
        let min = ComfyUIClient.targetedMinVersion
        XCTAssertTrue(ComfyUIClient.versionAtLeast("0.3.57", min))
        XCTAssertTrue(ComfyUIClient.versionAtLeast("v0.50.0", min))
        XCTAssertTrue(ComfyUIClient.versionAtLeast("0.4", min))
        XCTAssertTrue(ComfyUIClient.versionAtLeast("1.0.0-rc1", min))
        XCTAssertFalse(ComfyUIClient.versionAtLeast("0.3.56", min))
        XCTAssertFalse(ComfyUIClient.versionAtLeast("0.3", min))
        XCTAssertFalse(ComfyUIClient.versionAtLeast("", min))
        XCTAssertFalse(ComfyUIClient.versionAtLeast(nil, min))
        XCTAssertFalse(ComfyUIClient.versionAtLeast("dev", min))
    }
}

final class RedirectDelegateTests: XCTestCase {
    func request(_ url: String) -> URLRequest {
        var r = URLRequest(url: URL(string: url)!)
        r.setValue("Bearer t", forHTTPHeaderField: "Authorization")
        r.setValue("k", forHTTPHeaderField: "x-api-key")
        r.setValue("c=1", forHTTPHeaderField: "Cookie")
        r.setValue("json", forHTTPHeaderField: "Accept")
        return r
    }

    let delegate = CredentialStrippingRedirectDelegate(sensitiveHeaders: ["X-Api-Key", "authorization"])

    func testSensitiveHeadersAreDeduplicated() {
        XCTAssertEqual(delegate.sensitiveHeaders, ["Authorization", "Proxy-Authorization", "Cookie", "X-Api-Key"])
    }

    func testCrossOriginDropsCredentials() {
        let original = URL(string: "https://comfy.example/a")!
        for target in ["https://other.example/b", "https://comfy.example:8443/b", "http://comfy.example/b", "ftp://comfy.example/b"] {
            let r = delegate.redirected(request(target), original: original, previous: nil)
            XCTAssertNil(r.value(forHTTPHeaderField: "Authorization"), target)
            XCTAssertNil(r.value(forHTTPHeaderField: "x-api-key"), target)
            XCTAssertNil(r.value(forHTTPHeaderField: "Cookie"), target)
            XCTAssertEqual(r.value(forHTTPHeaderField: "Accept"), "json", target)
        }
    }

    func testSameOriginKeepsAndRestores() {
        let original = URL(string: "https://Comfy.Example:443/a")!
        var stripped = URLRequest(url: URL(string: "https://comfy.example/b")!)
        stripped.setValue("json", forHTTPHeaderField: "Accept")
        let r = delegate.redirected(stripped, original: original, previous: request("https://comfy.example/a"))
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(r.value(forHTTPHeaderField: "x-api-key"), "k")
    }

    func testHTTPToHTTPSUpgradeKeeps() {
        let r = delegate.redirected(request("https://comfy.example/b"), original: URL(string: "http://comfy.example/a")!, previous: nil)
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        let down = delegate.redirected(request("http://comfy.example/b"), original: URL(string: "https://comfy.example/a")!, previous: nil)
        XCTAssertNil(down.value(forHTTPHeaderField: "Authorization"))
    }

    func testMissingOriginalDrops() {
        let r = delegate.redirected(request("https://comfy.example/b"), original: nil, previous: nil)
        XCTAssertNil(r.value(forHTTPHeaderField: "Authorization"))
    }
}
