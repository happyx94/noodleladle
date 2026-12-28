import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

/// A tiny queue for the stub server: pending and running prompts, with or without the jobs cancel call.
final class FakeQueue: @unchecked Sendable {
    struct State {
        var pending: [String] = []
        var running: String?
        var jobsCancel = false
        var jobsStatus: Int?
        var version = "0.50.0"
        /// The next n interrupts (or jobs cancels of a running prompt) do nothing, like a server that hasn't handed
        /// the prompt to its executor yet.
        var dropInterrupts = 0
        /// A queue delete finds the prompt already started: it moves to running instead.
        var startOnDelete = false
    }

    let state: Locked<State>

    init(_ s: State) { state = Locked(s) }

    func handle(_ r: StubProtocol.Recorded) -> (status: Int, body: Data) {
        let p = path(r)
        return state.withLock { s -> (Int, Data) in
            switch (r.method, p) {
            case ("GET", "/c/api/queue"):
                func item(_ id: String) -> String { "[1, \"\(id)\", {}, {}, []]" }
                let running = s.running.map { [item($0)] } ?? []
                return (200, json("{\"queue_running\": [\(running.joined(separator: ","))], \"queue_pending\": [\(s.pending.map(item).joined(separator: ","))]}"))
            case ("POST", "/c/api/queue"):
                let ids = (try? JSONValue.parse(r.body))?["delete"]?.arrayValue?.compactMap(\.stringValue) ?? []
                for id in ids where s.pending.contains(id) {
                    s.pending.removeAll { $0 == id }
                    if s.startOnDelete { s.running = id }
                }
                return (200, Data())
            case ("POST", "/c/api/interrupt"):
                let id = (try? JSONValue.parse(r.body))?["prompt_id"]?.stringValue
                if s.dropInterrupts > 0 {
                    s.dropInterrupts -= 1
                } else if s.running != nil, id == nil || id == s.running {
                    s.running = nil
                }
                return (200, Data())
            case ("GET", "/c/api/system_stats"):
                return (200, json("{\"system\": {\"comfyui_version\": \"\(s.version)\"}, \"devices\": []}"))
            case ("POST", _) where p.hasPrefix("/c/api/jobs/") && p.hasSuffix("/cancel"):
                guard s.jobsCancel else { return (404, json("404: Not Found")) }
                if let status = s.jobsStatus { return (status, json("upstream hiccup")) }
                let id = String(p.dropFirst("/c/api/jobs/".count).dropLast("/cancel".count))
                var cancelled = false
                if s.pending.contains(id) {
                    s.pending.removeAll { $0 == id }
                    cancelled = true
                } else if s.running == id {
                    cancelled = true
                    if s.dropInterrupts > 0 { s.dropInterrupts -= 1 } else { s.running = nil }
                }
                return (200, json("{\"cancelled\": \(cancelled)}"))
            default:
                return (404, json("404: Not Found"))
            }
        }
    }
}

final class CancelTests: XCTestCase {
    func client(_ s: FakeQueue.State) throws -> (ComfyUIClient, FakeQueue) {
        let fake = FakeQueue(s)
        StubProtocol.reset { fake.handle($0) }
        return (try ComfyUIClient(baseURL: URL(string: "http://comfy.test/c")!, session: StubProtocol.session()), fake)
    }

    func count(_ method: String, _ prefix: String) -> Int {
        StubProtocol.requests.filter { $0.method == method && path($0).hasPrefix(prefix) }.count
    }

    var jobsCancels: Int { count("POST", "/c/api/jobs/") }
    var deletes: Int { count("POST", "/c/api/queue") }
    var interrupts: Int { count("POST", "/c/api/interrupt") }

    // MARK: jobs API (ComfyUI 0.26.0+)

    func testJobsPending() async throws {
        let (c, fake) = try client(.init(pending: ["a", "b"], jobsCancel: true))
        let ok = try await c.cancelPrompt("b")
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.state.withLock { $0.pending }, ["a"])
        XCTAssertEqual(jobsCancels, 1)
        XCTAssertEqual(deletes, 0)
        XCTAssertEqual(interrupts, 0)
        XCTAssertEqual(path(try XCTUnwrap(StubProtocol.requests.first)), "/c/api/jobs/b/cancel")
    }

    func testJobsRunningResentUntilStopped() async throws {
        let (c, fake) = try client(.init(running: "a", jobsCancel: true, dropInterrupts: 1))
        let ok = try await c.cancelPrompt("a")
        XCTAssertTrue(ok)
        XCTAssertNil(fake.state.withLock { $0.running }, "still running after cancelPrompt returned")
        XCTAssertEqual(jobsCancels, 2)
        XCTAssertEqual(deletes + interrupts, 0)
    }

    func testJobsUnknown() async throws {
        let (c, fake) = try client(.init(running: "other", jobsCancel: true))
        let ok = try await c.cancelPrompt("gone")
        XCTAssertFalse(ok)
        XCTAssertEqual(fake.state.withLock { $0.running }, "other")
        XCTAssertEqual(jobsCancels, 1)
        XCTAssertEqual(deletes + interrupts, 0)
    }

    func testJobsServerErrorIsThrown() async throws {
        let (c, _) = try client(.init(running: "a", jobsCancel: true, jobsStatus: 500))
        do {
            try await c.cancelPrompt("a")
            XCTFail("want an error")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 500)
        }
        XCTAssertEqual(deletes + interrupts, 0, "a 500 is not a reason to fall back")
        XCTAssertNil(c.jobsCancel.withLock { $0 })
    }

    func testEmptyID() async throws {
        let (c, _) = try client(.init())
        do {
            try await c.cancelPrompt("")
            XCTFail("want an error")
        } catch is InvalidJobID {}
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    // MARK: older servers

    func testOldPendingAndCachesTheAnswer() async throws {
        let (a, b) = ("0a0a0a0a-0000-4000-8000-00000000000a", "0b0b0b0b-0000-4000-8000-00000000000b")
        let (c, fake) = try client(.init(pending: [a, b], running: "r"))
        var ok = try await c.cancelPrompt(b)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.state.withLock { $0.pending }, [a])
        XCTAssertEqual(fake.state.withLock { $0.running }, "r")
        XCTAssertEqual(deletes, 1)
        XCTAssertEqual(interrupts, 0)
        XCTAssertEqual(c.jobsCancel.withLock { $0 }, false)
        ok = try await c.cancelPrompt(a)
        XCTAssertTrue(ok)
        XCTAssertEqual(jobsCancels, 1, "the 404 is remembered")
    }

    /// An id that isn't a UUID may simply not fit the route, so its 404 says nothing about the server.
    func testOldNonUUIDNotRemembered() async throws {
        let (c, _) = try client(.init(pending: ["a"]))
        let ok = try await c.cancelPrompt("a")
        XCTAssertTrue(ok)
        XCTAssertNil(c.jobsCancel.withLock { $0 })
    }

    func testOldRunningTargetedResent() async throws {
        let (c, fake) = try client(.init(running: "a", dropInterrupts: 1))
        let ok = try await c.cancelPrompt("a")
        XCTAssertTrue(ok)
        XCTAssertNil(fake.state.withLock { $0.running })
        XCTAssertEqual(interrupts, 2)
        XCTAssertEqual(deletes, 0)
    }

    func testOldRunningUntargetedOnce() async throws {
        let (c, _) = try client(.init(running: "a", version: "0.3.10", dropInterrupts: 1))
        let ok = try await c.cancelPrompt("a")
        XCTAssertTrue(ok)
        XCTAssertEqual(interrupts, 1, "a resend could stop the next prompt on a server that ignores prompt_id")
    }

    func testOldStartedBeforeDelete() async throws {
        let (c, fake) = try client(.init(pending: ["a"], startOnDelete: true))
        let ok = try await c.cancelPrompt("a")
        XCTAssertTrue(ok)
        XCTAssertNil(fake.state.withLock { $0.running })
        XCTAssertEqual(deletes, 1)
        XCTAssertEqual(interrupts, 1)
    }

    func testOldUnknown() async throws {
        let (c, fake) = try client(.init(running: "other"))
        let ok = try await c.cancelPrompt("gone")
        XCTAssertFalse(ok)
        XCTAssertEqual(fake.state.withLock { $0.running }, "other")
        XCTAssertEqual(deletes + interrupts, 0)
    }

    // MARK: several at once

    func testCancelPromptsJobsAPI() async throws {
        let (c, fake) = try client(.init(pending: ["a", "b", "c"], running: "r", jobsCancel: true))
        let got = try await c.cancelPrompts(["r", "c", "gone", "a", "c"])
        XCTAssertEqual(got, ["r", "c", "a"])
        XCTAssertEqual(fake.state.withLock { $0.pending }, ["b"])
        XCTAssertNil(fake.state.withLock { $0.running })
        // Pending first in run order, then the unlisted id, the running one last; c only once.
        let sent = StubProtocol.requests.map(path).filter { $0.hasPrefix("/c/api/jobs/") }
        XCTAssertEqual(sent, ["/c/api/jobs/a/cancel", "/c/api/jobs/c/cancel", "/c/api/jobs/gone/cancel", "/c/api/jobs/r/cancel"])
        XCTAssertEqual(deletes + interrupts, 0)
    }

    func testCancelPromptsOldServer() async throws {
        let (a, b, r) = (
            "0a0a0a0a-0000-4000-8000-00000000000a", "0b0b0b0b-0000-4000-8000-00000000000b",
            "0c0c0c0c-0000-4000-8000-00000000000c"
        )
        let (c, fake) = try client(.init(pending: [a, b], running: r))
        let got = try await c.cancelPrompts([r, b, UUID().uuidString.lowercased()])
        XCTAssertEqual(got, [r, b])
        XCTAssertEqual(fake.state.withLock { $0.pending }, [a])
        XCTAssertNil(fake.state.withLock { $0.running })
        XCTAssertEqual(jobsCancels, 1, "the first 404 is remembered")
        XCTAssertEqual(c.jobsCancel.withLock { $0 }, false)
        XCTAssertEqual(deletes, 1, "only the pending prompt gets a queue delete")
        // The pending prompt goes before the running one is interrupted.
        let steps = StubProtocol.requests.filter { $0.method == "POST" && ["/c/api/queue", "/c/api/interrupt"].contains(path($0)) }
        XCTAssertGreaterThanOrEqual(steps.count, 2)
        XCTAssertEqual(steps.first.map(path), "/c/api/queue")
        XCTAssertEqual(steps.first.flatMap { try? JSONValue.parse($0.body) }?["delete"]?.arrayValue?.first?.stringValue, b)
        XCTAssertEqual(steps.dropFirst().first.map(path), "/c/api/interrupt")
        XCTAssertEqual(steps.dropFirst().first.flatMap { try? JSONValue.parse($0.body) }?["prompt_id"]?.stringValue, r)
    }

    func testCancelPromptsStopsAtFirstError() async throws {
        let (c, _) = try client(.init(pending: ["a", "b"], jobsCancel: true, jobsStatus: 500))
        do {
            _ = try await c.cancelPrompts(["b", "a"])
            XCTFail("want an error")
        } catch let e as CancelPromptsFailed {
            XCTAssertEqual(e.promptID, "a")
            XCTAssertEqual(e.cancelled, [])
            XCTAssertEqual((e.underlying as? ComfyHTTPError)?.statusCode, 500)
        }
        XCTAssertEqual(jobsCancels, 1)
    }

    func testCancelPromptsKeepsWhatWasDone() async throws {
        let fake = FakeQueue(.init(pending: ["a"], jobsCancel: true))
        StubProtocol.reset { r in
            let out = fake.handle(r)
            // After the first jobs cancel answers, the server starts failing.
            if path(r).hasPrefix("/c/api/jobs/") { fake.state.withLock { $0.jobsStatus = 500 } }
            return out
        }
        let c = try ComfyUIClient(baseURL: URL(string: "http://comfy.test/c")!, session: StubProtocol.session())
        do {
            _ = try await c.cancelPrompts(["zzz", "a"])
            XCTFail("want an error")
        } catch let e as CancelPromptsFailed {
            XCTAssertEqual(e.cancelled, ["a"])
            XCTAssertEqual(e.promptID, "zzz")
        }
    }

    func testCancelPromptsNoIDsAndEmptyID() async throws {
        let (c, _) = try client(.init())
        let none = try await c.cancelPrompts([])
        XCTAssertEqual(none, [])
        do {
            _ = try await c.cancelPrompts(["a", ""])
            XCTFail("want an error")
        } catch is InvalidJobID {}
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testCancelOrder() {
        func item(_ n: Double, _ id: String) -> QueueItem { QueueItem(number: n, promptID: id, raw: []) }
        // Heap order, as ComfyUI sends it.
        let q = QueueState(
            running: [item(1, "r")], pending: [item(2, "p2"), item(5, "p5"), item(-1, "front"), item(3, "p3")])
        XCTAssertEqual(
            ComfyUIClient.cancelOrder(q, ["r", "p5", "x", "front", "p3"]), ["front", "p3", "p5", "x", "r"])
        // An id listed twice in the queue, or both pending and running, still comes out once.
        let q2 = QueueState(
            running: [item(1, "both")], pending: [item(4, "twice"), item(2, "both"), item(3, "twice")])
        XCTAssertEqual(ComfyUIClient.cancelOrder(q2, ["twice", "both"]), ["both", "twice"])
    }
}
