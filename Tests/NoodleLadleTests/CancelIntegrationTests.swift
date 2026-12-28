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
        XCTAssertFalse(gate.requests.contains("POST /api/interrupt"), "cleanup sent an interrupt for a pending prompt")
        XCTAssertTrue(gate.requests.contains("POST /api/jobs/\(id)/cancel"), "cleanup didn't use the jobs cancel call: \(gate.requests)")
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

    /// The answer was lost and the prompt reaches the server only after cleanup's first look (a request stuck in a
    /// slow proxy). Cleanup's second look must still catch it. A blocker keeps the server busy so the late prompt
    /// waits in the queue, which makes the outcome exact: removed, never run, no interrupt sent.
    func testPromptLandsAfterFirstCleanupCheck() async throws { try await promptLandsLate(oldCalls: false) }

    /// The same on the path older servers take, where each pass is a queue delete and a queue check.
    func testPromptLandsAfterFirstCleanupCheckOldCalls() async throws { try await promptLandsLate(oldCalls: true) }

    private func promptLandsLate(oldCalls: Bool) async throws {
        let base = try await client()
        try await settle(base)
        let blocker = try await base.queuePrompt(try sleep(120)).promptID
        try await waitUntil("the blocker to start") { try await base.queue().running.contains { $0.promptID == blocker } }
        let id = UUID().uuidString.lowercased()
        let gate = PromptGate(loseAnswer: true, forwardDelay: 0.45)
        defer { gate.close() }
        let c = try ComfyUIClient(baseURL: base.baseURL, session: gate.session())
        if oldCalls { c.jobsCancel.withLock { $0 = false } }
        do {
            _ = try await c.run(try sleep(60), promptID: id, pollInterval: .milliseconds(200))
            XCTFail("expected the transport error")
        } catch let e as URLError {
            XCTAssertEqual(e.code, .networkConnectionLost)
        }
        // The server must have taken the prompt between cleanup's two passes, or this didn't test the second one.
        // Each pass starts with a jobs cancel call (ComfyUI 0.26.0+) or, on older servers, a queue delete.
        let log = gate.requests
        let cancel = "POST /api/jobs/\(id)/cancel"
        let pass = oldCalls ? "POST /api/queue" : cancel
        let other = oldCalls ? cancel : "POST /api/queue"
        let deletes = log.indices.filter { log[$0] == pass }
        XCTAssertFalse(log.contains(other), "cleanup took the wrong path: \(log)")
        let accepted = log.firstIndex(of: "ACCEPTED /prompt")
        XCTAssertEqual(deletes.count, 2, "\(log)")
        if deletes.count == 2, let accepted {
            XCTAssertTrue(deletes[0] < accepted && accepted < deletes[1], "prompt didn't land between the checks: \(log)")
        } else {
            XCTFail("the server never accepted the delayed prompt before run returned: \(log)")
        }
        XCTAssertFalse(log.contains("POST /api/interrupt"), "cleanup sent an interrupt for a pending prompt")
        try await Task.sleep(for: .seconds(1))
        let q = try await base.queue()
        XCTAssertFalse(has(q, id), "prompt left in the queue: \(q)")
        XCTAssertTrue(q.running.contains { $0.promptID == blocker }, "the other prompt was stopped: \(q)")
        let h = try await base.history(promptID: id)
        XCTAssertNil(h, "the late prompt ran though cleanup should have removed it")
        try await settle(base)
    }
}

extension CancelIntegrationTests {
    /// cancelPrompt drops a pending prompt without touching the one in front of it and stops a running one.
    /// Finished and unknown ids give false. It also stops a prompt cancelled the moment the server lists it as
    /// running, when a single interrupt can be dropped.
    func testCancelPrompt() async throws { try await cancelPromptCase(oldCalls: false) }

    /// The same on the path older servers take: a queue delete plus a targeted interrupt.
    func testCancelPromptOldCalls() async throws { try await cancelPromptCase(oldCalls: true) }

    private func cancelPromptCase(oldCalls: Bool) async throws {
        let c = try await client()
        try await settle(c)
        if oldCalls { c.jobsCancel.withLock { $0 = false } }
        let blocker = try await c.queuePrompt(try sleep(120)).promptID
        let waiting = try await c.queuePrompt(try sleep(1)).promptID
        try await waitUntil("the blocker to be listed as running") { try await c.queue().running.contains { $0.promptID == blocker } }

        var ok = try await c.cancelPrompt(waiting)
        XCTAssertTrue(ok, "pending prompt")
        try await Task.sleep(for: .seconds(2))
        var q = try await c.queue()
        XCTAssertFalse((q.running + q.pending).contains { $0.promptID == waiting }, "\(q)")
        XCTAssertTrue(q.running.contains { $0.promptID == blocker }, "cancelling the pending prompt stopped the running one: \(q)")

        ok = try await c.cancelPrompt(blocker)
        XCTAssertTrue(ok, "running prompt")
        q = try await c.queue()
        XCTAssertFalse(q.running.contains { $0.promptID == blocker }, "still running after cancelPrompt returned: \(q)")
        try await waitUntil("an interrupted history entry") {
            guard let h = try await c.history(promptID: blocker) else { return false }
            return h.messages.contains { $0.event == "execution_interrupted" }
        }
        XCTAssertEqual(c.jobsCancel.withLock { $0 }, !oldCalls)

        ok = try await c.cancelPrompt(blocker)
        XCTAssertFalse(ok, "finished prompt")
        ok = try await c.cancelPrompt(UUID().uuidString.lowercased())
        XCTAssertFalse(ok, "unknown prompt")
        let h = try await c.history(promptID: waiting)
        XCTAssertNil(h, "the cancelled pending prompt ran anyway")

        // Right as it starts.
        let fresh = try await c.queuePrompt(try sleep(60)).promptID
        let deadline = ContinuousClock.now + .seconds(30)
        while !(try await c.queue().running.contains(where: { $0.promptID == fresh })) {
            guard ContinuousClock.now < deadline else { return XCTFail("the fresh prompt never started") }
            try await Task.sleep(for: .milliseconds(10))
        }
        ok = try await c.cancelPrompt(fresh)
        XCTAssertTrue(ok, "prompt cancelled right as it starts")
        q = try await c.queue()
        XCTAssertFalse(q.running.contains { $0.promptID == fresh }, "still running after cancelPrompt returned: \(q)")
        try await waitUntil("an interrupted history entry for the fresh prompt") {
            guard let h = try await c.history(promptID: fresh) else { return false }
            return h.messages.contains { $0.event == "execution_interrupted" }
        }
    }
}

extension CancelIntegrationTests {
    /// cancelPrompts takes several pending prompts off the queue and stops the running one, leaving a prompt that
    /// wasn't listed alone. It returns exactly the ids it cancelled, in the order given.
    func testCancelPrompts() async throws { try await cancelPromptsCase(oldCalls: false) }

    /// The same on the path older servers take.
    func testCancelPromptsOldCalls() async throws { try await cancelPromptsCase(oldCalls: true) }

    private func cancelPromptsCase(oldCalls: Bool) async throws {
        let c = try await client()
        try await settle(c)
        if oldCalls { c.jobsCancel.withLock { $0 = false } }
        let blocker = try await c.queuePrompt(try sleep(120)).promptID
        var waiting: [String] = []
        for _ in 0..<3 { waiting.append(try await c.queuePrompt(try sleep(1)).promptID) }
        try await waitUntil("the blocker to be listed as running") { try await c.queue().running.contains { $0.promptID == blocker } }

        let unknown = UUID().uuidString.lowercased()
        let got = try await c.cancelPrompts([blocker, waiting[2], unknown, waiting[0]])
        XCTAssertEqual(got, [blocker, waiting[2], waiting[0]])
        let q = try await c.queue()
        for id in [blocker, waiting[0], waiting[2]] {
            XCTAssertFalse(has(q, id), "\(id) still queued or running: \(q)")
        }
        try await waitUntil("an interrupted history entry") {
            guard let h = try await c.history(promptID: blocker) else { return false }
            return h.messages.contains { $0.event == "execution_interrupted" }
        }
        // The one left out runs to the end.
        try await waitUntil("the unlisted prompt to finish") {
            guard let h = try await c.history(promptID: waiting[1]) else { return false }
            return h.messages.contains { $0.event == "execution_success" }
        }
        for id in [waiting[0], waiting[2]] {
            let h = try await c.history(promptID: id)
            XCTAssertNil(h, "cancelled pending prompt \(id) ran anyway")
        }
        XCTAssertEqual(c.jobsCancel.withLock { $0 }, !oldCalls)
        let again = try await c.cancelPrompts([blocker, unknown])
        XCTAssertEqual(again, [], "finished and unknown prompts")
    }
}

/// Passes requests through to the real server and records them. For POST /prompt it notes when the server
/// accepted the prompt, can hold the answer back for `answerDelay` seconds, or with `loseAnswer` hands the client
/// a dropped connection instead. With `forwardDelay` as well, the client gets the dropped connection at once and the
/// prompt only goes to the server after that delay. A cancelled client doesn't cancel the forwarded prompt request, since on a real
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
    let forwardDelay: Double
    private var sessions: [URLSession] = []

    init(answerDelay: Double = 0, loseAnswer: Bool = false, forwardDelay: Double = 0) {
        self.answerDelay = answerDelay
        self.loseAnswer = loseAnswer
        self.forwardDelay = forwardDelay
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

final class GateProtocol: URLProtocol {
    static let current = Locked<PromptGate?>(nil)
    private static let inner = URLSession(configuration: .ephemeral)
    private enum Inflight { case idle, running(URLSessionDataTask), delivering, stopped }
    private let inflight = Locked<Inflight>(.idle)
    #if canImport(Darwin)
        /// Darwin wants client callbacks on the thread that called startLoading, which runs a run loop.
        private var clientLoop: Unchecked<(loop: CFRunLoop, modes: CFArray)>?
    #endif

    /// Runs `body` where client callbacks belong: on Darwin, the run loop of the thread that called startLoading.
    /// swift-corelibs-foundation has no such rule, so on Linux it runs right away.
    private func onClientThread(_ body: @escaping @Sendable () -> Void) {
        #if canImport(Darwin)
            if let c = clientLoop?.value {
                CFRunLoopPerformBlock(c.loop, c.modes, body)
                CFRunLoopWakeUp(c.loop)
                return
            }
        #endif
        body()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard request.url?.scheme == "http" || request.url?.scheme == "https" else { return false }
        return request.value(forHTTPHeaderField: "Upgrade") == nil
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var isPrompt: Bool { request.httpMethod == "POST" && request.url?.path.hasSuffix("/prompt") == true }

    override func startLoading() {
        #if canImport(Darwin)
            let loop: CFRunLoop = CFRunLoopGetCurrent()
            let mode: CFRunLoopMode = CFRunLoopCopyCurrentMode(loop) ?? CFRunLoopMode.defaultMode
            // The default mode as well as the current one, as Apple's CustomHTTPProtocol sample does, so a thread
            // that later spins in another mode still delivers.
            let modes: [CFString] = mode == CFRunLoopMode.defaultMode ? [mode.rawValue] : [CFRunLoopMode.defaultMode.rawValue, mode.rawValue]
            clientLoop = Unchecked((loop: loop, modes: modes as CFArray))
        #endif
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
        if prompt, let gate, gate.loseAnswer, gate.forwardDelay > 0 {
            // The client hears about a dropped connection now; the prompt itself arrives later.
            DispatchQueue.global().async {
                me.value.onClientThread {
                    let p = me.value
                    let go = p.inflight.withLock { s -> Bool in
                        if case .stopped = s { return false }
                        s = .delivering
                        return true
                    }
                    if go { p.client?.urlProtocol(p, didFailWithError: URLError(.networkConnectionLost)) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + gate.forwardDelay) {
                Self.inner.dataTask(with: forwarded) { _, _, error in
                    if error == nil {
                        gate.markAccepted()
                        gate.record("ACCEPTED /prompt")
                    }
                }.resume()
            }
            return
        }
        DispatchQueue.global().async {
            let t = Self.inner.dataTask(with: forwarded) { data, response, error in
                let deliver: @Sendable () -> Void = {
                    // corelibs crashes on callbacks for a task it already dropped. Marking the task as delivering
                    // keeps stopLoading from cancelling under us. On Linux a stop that races the callbacks below can
                    // still slip in, but the window is small; on Darwin both run on the client thread.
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
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay) { me.value.onClientThread(deliver) }
                } else {
                    me.value.onClientThread(deliver)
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

// URLProtocol is marked not Sendable on Android, so claiming it there only earns a warning.
#if !os(Android)
    extension GateProtocol: @unchecked Sendable {}
#endif
