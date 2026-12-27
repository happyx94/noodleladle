import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

/// Cancel and cleanup checks against a real server, on whichever path the platform has (websocket or history
/// polling). They need the NoodleLadleSleep node from testdata/comfyui in the server's custom_nodes folder, and
/// they skip without COMFYUI_URL like ``IntegrationTests``.
final class CancelIntegrationTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func client() async throws -> ComfyUIClient {
        guard let value = env["COMFYUI_URL"], !value.isEmpty, let url = URL(string: value) else {
            if env["COMFYUI_REQUIRED"] == "1" { XCTFail("COMFYUI_URL must be set in CI") }
            throw XCTSkip("COMFYUI_URL not set")
        }
        let c = try ComfyUIClient(baseURL: url)
        let node = try await c.objectInfo(nodeClass: "NoodleLadleSleep")
        guard node != nil else {
            XCTFail("server has no NoodleLadleSleep node (copy testdata/comfyui into custom_nodes)")
            throw XCTSkip("no sleep node")
        }
        return c
    }

    private static let seed = Locked(Int(Date().timeIntervalSince1970) % (1 << 30))

    /// Each call gets a new seed so the server never serves it from cache.
    private func sleep(_ seconds: Double) throws -> Workflow {
        let s = Self.seed.withLock { n -> Int in
            n += 1
            return n
        }
        return try Workflow(json: #"{"1": {"class_type": "NoodleLadleSleep", "inputs": {"seconds": \#(seconds), "seed": \#(s)}}}"#)
    }

    private struct Timeout: Error {}

    private func waitUntil(
        _ what: String, timeout: Duration = .seconds(30), file: StaticString = #filePath, line: UInt = #line,
        _ cond: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        var last: (any Error)?
        while ContinuousClock.now < deadline {
            do {
                if try await cond() { return }
            } catch { last = error }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("timed out waiting for \(what) (last error: \(String(describing: last)))", file: file, line: line)
        throw Timeout()
    }

    /// Stops whatever is still running or queued so the next test starts on an idle server. It only interrupts
    /// a prompt that is actually running, by id, and repeats on every poll because an interrupt can be dropped
    /// if it lands just as a prompt starts.
    private func settle(_ c: ComfyUIClient) async throws {
        try await waitUntil("an idle queue") {
            try? await c.clearQueue()
            let q = try await c.queue()
            for item in q.running { try? await c.interrupt(promptID: item.promptID) }
            return q.running.isEmpty && q.pending.isEmpty
        }
    }

    /// A failed check can leave a long sleep running, which would hold up the next test.
    override func tearDown() async throws {
        if let c = try? await client() { try? await settle(c) }
        try await super.tearDown()
    }

    private func has(_ q: QueueState, _ id: String) -> Bool { (q.running + q.pending).contains { $0.promptID == id } }

    private func interrupted(_ c: ComfyUIClient, _ id: String) async throws -> Bool {
        guard let h = try await c.history(promptID: id) else { return false }
        return h.messages.contains { $0.event == "execution_interrupted" }
    }

    private func expectCancelled(_ task: Task<HistoryEntry, any Error>, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let h = try await task.value
            XCTFail("expected cancellation, got \(h)", file: file, line: line)
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)", file: file, line: line)
        }
    }

    /// Cancelling run while its prompt runs must stop the prompt on the server, not just return.
    func testCancelInterruptsRunning() async throws {
        let c = try await client()
        try await settle(c)
        let id = UUID().uuidString.lowercased()
        let w = try sleep(120)
        let task = Task { try await c.run(w, promptID: id, pollInterval: .milliseconds(200)) }
        try await waitUntil("the prompt to start") { try await c.queue().running.contains { $0.promptID == id } }
        // Past the gap where the server lists it as running before the node starts.
        try await Task.sleep(for: .seconds(1))
        let cancelledAt = ContinuousClock.now
        task.cancel()
        await expectCancelled(task)
        XCTAssertLessThan(ContinuousClock.now - cancelledAt, .seconds(15), "run took too long to return")
        try await waitUntil("the prompt to leave the queue") { !self.has(try await c.queue(), id) }
        try await waitUntil("an interrupted history entry") { try await self.interrupted(c, id) }
        try await settle(c)
    }

    /// An onEvent error ends run with that error and stops the prompt the same way. Needs the websocket.
    func testOnEventErrorInterrupts() async throws {
        let c = try await client()
        guard env["COMFYUI_EXPECT_SOCKET"] == "1" else { throw XCTSkip("websocket not expected on this platform") }
        try await settle(c)
        struct Stop: Error {}
        let id = UUID().uuidString.lowercased()
        do {
            _ = try await c.run(try sleep(20), promptID: id) { e in
                if case .executing(_, "1", _) = e { throw Stop() }
            }
            XCTFail("expected the onEvent error")
        } catch is Stop {}
        try await waitUntil("an interrupted history entry") { try await self.interrupted(c, id) }
        try await settle(c)
    }

    /// Cancelling run while its prompt waits behind someone else's must drop it from the queue and leave the
    /// other prompt running.
    func testCancelWhilePending() async throws {
        let c = try await client()
        try await settle(c)
        let blocker = try await c.queuePrompt(try sleep(120)).promptID
        try await waitUntil("the blocker to start") { try await c.queue().running.contains { $0.promptID == blocker } }
        let id = UUID().uuidString.lowercased()
        let w = try sleep(60)
        let gate = PromptGate()
        let ours = try ComfyUIClient(baseURL: c.baseURL, session: gate.session())
        defer { gate.close() }
        let task = Task { try await ours.run(w, promptID: id, pollInterval: .milliseconds(200)) }
        defer { task.cancel() }
        try await waitUntil("our prompt to be pending") { try await c.queue().pending.contains { $0.promptID == id } }
        task.cancel()
        await expectCancelled(task)
        try await waitUntil("our prompt to leave the queue") { !self.has(try await c.queue(), id) }
        let q = try await c.queue()
        XCTAssertTrue(q.running.contains { $0.promptID == blocker }, "the other prompt was stopped: \(q)")
        // Some servers stop whatever runs when the id doesn't match, so a pending prompt must not send one.
        XCTAssertFalse(gate.requests.contains("POST /interrupt"), "cleanup sent an interrupt for a pending prompt")
        let h = try await c.history(promptID: id)
        XCTAssertNil(h, "our prompt ran though it was cancelled while pending")
        try await settle(c)
    }

    /// A prompt someone else interrupts ends run with ExecutionInterrupted.
    func testInterruptedElsewhere() async throws {
        let c = try await client()
        try await settle(c)
        let id = UUID().uuidString.lowercased()
        let w = try sleep(120)
        let task = Task { try await c.run(w, promptID: id, pollInterval: .milliseconds(200)) }
        try await waitUntil("the prompt to start") { try await c.queue().running.contains { $0.promptID == id } }
        try await waitUntil("the prompt to stop", timeout: .seconds(30)) {
            try await c.interrupt(promptID: id)
            return !(try await c.queue().running.contains { $0.promptID == id })
        }
        do {
            _ = try await task.value
            XCTFail("expected ExecutionInterrupted")
        } catch let e as ExecutionInterrupted {
            XCTAssertEqual(e.promptID, id)
        }
        try await settle(c)
    }

    /// Cancelling right after the server accepted the prompt, before or just after its answer gets back, must
    /// not leave the prompt queued or let it run on after run returned. The gate holds the answer back for 40 ms
    /// so the early cancels land while the client is still waiting for it.
    func testCancelAroundQueueAnswer() async throws {
        let base = try await client()
        try await settle(base)
        var delays: [Int] = []
        for ms in 0...60 where ms <= 10 || ms % 5 == 0 { delays.append(ms) }
        var reached = 0
        var beforeAnswer = 0
        for ms in delays {
            let gate = PromptGate(answerDelay: 0.04)
            defer { gate.close() }
            let c = try ComfyUIClient(baseURL: base.baseURL, session: gate.session())
            let id = UUID().uuidString.lowercased()
            let w = try sleep(60)
            let task = Task { try await c.run(w, promptID: id, pollInterval: .milliseconds(200)) }
            defer { task.cancel() }
            try await gate.waitForAccepted()
            try await Task.sleep(for: .milliseconds(ms))
            if !gate.answered { beforeAnswer += 1 }
            task.cancel()
            await expectCancelled(task)
            try await Task.sleep(for: .seconds(1))
            let q = try await base.queue()
            XCTAssertFalse(has(q, id), "delay \(ms)ms: prompt left in the queue: \(q)")
            if try await base.history(promptID: id) != nil {
                let stopped = try await interrupted(base, id)
                XCTAssertTrue(stopped, "delay \(ms)ms: prompt finished without being interrupted")
                reached += 1
            }
            try await settle(base)
        }
        print("\(beforeAnswer) of \(delays.count) cancels landed before the answer, \(reached) prompts started")
        XCTAssertGreaterThan(beforeAnswer, 2, "too few cancels landed before the answer came back")
    }

    /// The server accepted the prompt but the answer was lost to a transport error. run must report the error
    /// and still take the prompt off the server.
    func testQueueAnswerLost() async throws {
        let base = try await client()
        try await settle(base)
        let id = UUID().uuidString.lowercased()
        let gate = PromptGate(loseAnswer: true)
        defer { gate.close() }
        let c = try ComfyUIClient(baseURL: base.baseURL, session: gate.session())
        do {
            _ = try await c.run(try sleep(60), promptID: id, pollInterval: .milliseconds(200))
            XCTFail("expected the transport error")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .networkConnectionLost)
        }
        try await Task.sleep(for: .seconds(1))
        let q = try await base.queue()
        XCTAssertFalse(has(q, id), "prompt left in the queue: \(q)")
        if try await base.history(promptID: id) != nil {
            let stopped = try await interrupted(base, id)
            XCTAssertTrue(stopped, "prompt finished without being interrupted")
        }
        try await settle(base)
    }
}

/// Passes requests through to the real server and records them. For POST /prompt it notes when the server
/// accepted the prompt, can hold the answer back for `answerDelay` seconds, or with `loseAnswer` hands the client
/// a dropped connection instead. A cancelled client doesn't cancel the forwarded prompt request, since on a real
/// network it would already be on its way.
final class PromptGate: @unchecked Sendable {
    private struct State {
        var accepted = false
        var answered = false
        var requests: [String] = []
    }
    private let state = Locked(State())
    let answerDelay: Double
    let loseAnswer: Bool
    private var sessions: [URLSession] = []

    init(answerDelay: Double = 0, loseAnswer: Bool = false) {
        self.answerDelay = answerDelay
        self.loseAnswer = loseAnswer
    }

    func session() -> URLSession {
        // One gate at a time through a static, which is fine while a class runs its tests one after another
        // (swift test --parallel would break it).
        GateProtocol.current.withLock { $0 = self }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GateProtocol.self]
        let s = URLSession(configuration: config)
        sessions.append(s)
        return s
    }

    func close() { for s in sessions { s.finishTasksAndInvalidate() } }

    var answered: Bool { state.withLock { $0.answered } }
    var requests: [String] { state.withLock { $0.requests } }

    func record(_ r: String) { state.withLock { $0.requests.append(r) } }
    func markAccepted() { state.withLock { $0.accepted = true } }
    func markAnswered() { state.withLock { $0.answered = true } }

    func waitForAccepted() async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if state.withLock({ $0.accepted }) { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw URLError(.timedOut)
    }
}

final class GateProtocol: URLProtocol, @unchecked Sendable {
    static let current = Locked<PromptGate?>(nil)
    private static let inner = URLSession(configuration: .ephemeral)
    private enum Inflight { case idle, running(URLSessionDataTask), delivering, stopped }
    private let inflight = Locked<Inflight>(.idle)

    override class func canInit(with request: URLRequest) -> Bool {
        guard request.url?.scheme == "http" || request.url?.scheme == "https" else { return false }
        return request.value(forHTTPHeaderField: "Upgrade") == nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var isPrompt: Bool { request.httpMethod == "POST" && request.url?.path.hasSuffix("/prompt") == true }

    override func startLoading() {
        var req = request
        if req.httpBody == nil, let stream = req.httpBodyStream { req.httpBody = StubProtocol.read(stream) }
        let gate = Self.current.withLock { $0 }
        gate?.record("\(req.httpMethod ?? "GET") \(req.url?.path ?? "")")
        let prompt = isPrompt
        let forwarded = req
        // swift-corelibs-foundation runs this on the shared session work queue, and the inner session's calls
        // sync onto that queue, so they go through another queue.
        // URLProtocol isn't Sendable on newer toolchains, so it rides along in a box.
        let me = Unchecked(self)
        DispatchQueue.global().async {
            let t = Self.inner.dataTask(with: forwarded) { data, response, error in
                let deliver: @Sendable () -> Void = {
                    // corelibs crashes on callbacks for a task it already dropped. Marking the task as delivering
                    // keeps stopLoading from cancelling under us; a stop that races the callbacks below can still
                    // slip in, but the window is small.
                    let go = me.value.inflight.withLock { s -> Bool in
                        if case .stopped = s { return false }
                        s = .delivering
                        return true
                    }
                    guard go else { return }
                    let p = me.value
                    if prompt, error == nil { gate?.markAnswered() }
                    if prompt, gate?.loseAnswer == true {
                        p.client?.urlProtocol(p, didFailWithError: URLError(.networkConnectionLost))
                        return
                    }
                    if let error {
                        p.client?.urlProtocol(p, didFailWithError: error)
                        return
                    }
                    if let response { p.client?.urlProtocol(p, didReceive: response, cacheStoragePolicy: .notAllowed) }
                    if let data { p.client?.urlProtocol(p, didLoad: data) }
                    p.client?.urlProtocolDidFinishLoading(p)
                }
                if prompt, error == nil { gate?.markAccepted() }
                if prompt, let delay = gate?.answerDelay, delay > 0 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { deliver() }
                } else {
                    deliver()
                }
            }
            let stopped = me.value.inflight.withLock { s -> Bool in
                if case .stopped = s { return true }
                s = .running(t)
                return false
            }
            if !stopped || prompt { t.resume() }
        }
    }

    override func stopLoading() {
        let prev = inflight.withLock { s -> Inflight in
            defer { s = .stopped }
            return s
        }
        if case .running(let t) = prev, !isPrompt { DispatchQueue.global().async { t.cancel() } }
    }
}

/// Carries a value the compiler can't prove Sendable across a queue hop. Test code only.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
