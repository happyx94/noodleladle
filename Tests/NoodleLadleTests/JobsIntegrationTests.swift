import Foundation
import XCTest

@testable import NoodleLadle

/// The jobs API against a real server (ComfyUI 0.26.0 or newer for the cancel calls). Needs the NoodleLadleSleep
/// node from testdata/comfyui and skips without COMFYUI_URL like ``IntegrationTests``.
final class JobsIntegrationTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func client(sleepNode: Bool = true) async throws -> ComfyUIClient {
        guard let value = env["COMFYUI_URL"], !value.isEmpty, let url = URL(string: value) else {
            if env["COMFYUI_REQUIRED"] == "1" { XCTFail("COMFYUI_URL must be set in CI") }
            throw XCTSkip("COMFYUI_URL not set")
        }
        let c = try ComfyUIClient(baseURL: url)
        if sleepNode, try await c.objectInfo(nodeClass: "NoodleLadleSleep") == nil {
            XCTFail("server has no NoodleLadleSleep node (copy testdata/comfyui into custom_nodes)")
            throw XCTSkip("no sleep node")
        }
        return c
    }

    private static let seed = Locked(Int(Date().timeIntervalSince1970) % (1 << 30) + 7_000_000)

    private func sleep(_ seconds: Double) throws -> Workflow {
        let s = Self.seed.withLock { n -> Int in
            n += 1
            return n
        }
        return try Workflow(json: #"{"1": {"class_type": "NoodleLadleSleep", "inputs": {"seconds": \#(seconds), "seed": \#(s)}}}"#)
    }

    private func invert(_ image: String, prefix: String) throws -> Workflow {
        try Workflow(
            json: """
                {"1": {"class_type": "LoadImage", "inputs": {"image": "\(image)"}},
                 "2": {"class_type": "ImageInvert", "inputs": {"image": ["1", 0]}},
                 "3": {"class_type": "SaveImage", "inputs": {"images": ["2", 0], "filename_prefix": "\(prefix)"}}}
                """)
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

    private func status(_ c: ComfyUIClient, _ id: String) async throws -> JobStatus? { try await c.job(id)?.status }

    private func settle(_ c: ComfyUIClient) async throws {
        try await waitUntil("an idle queue") {
            try? await c.clearQueue()
            let q = try await c.queue()
            for item in q.running { try? await c.interrupt(promptID: item.promptID) }
            return q.running.isEmpty && q.pending.isEmpty
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        if let c = try? await client(sleepNode: false) { try? await settle(c) }
    }

    override func tearDown() async throws {
        if let c = try? await client(sleepNode: false) {
            do { try await settle(c) } catch { XCTFail("queue didn't settle: \(error)") }
        }
        try await super.tearDown()
    }

    private static func ids(_ p: JobPage) -> [String] { p.jobs.map(\.id) }

    private static func newID() -> String { UUID().uuidString.lowercased() }

    /// A job shows up as in_progress, then completed with its outputs. A job behind it shows up as pending.
    func testJobsLifecycle() async throws {
        let c = try await client()
        let ref = try await c.uploadImage(TinyPNG.solid(width: 8, height: 8, rgb: (0, 0, 255)), filename: "noodleladle-blue.png", overwrite: true)

        // The sleep job holds the queue long enough to see the second one wait behind it.
        let sleeper = try await c.queuePrompt(try sleep(12)).promptID
        try await waitUntil("the sleep job to run") { try await status(c, sleeper) == .inProgress }

        let wf = "noodleladle-it-" + Self.newID()
        let saver = try await c.queuePrompt(
            try invert(ref.inputPath, prefix: "noodleladle_jobs_\(Self.newID().prefix(8))"),
            extraData: ["extra_pnginfo": ["workflow": ["id": .string(wf)]]]
        ).promptID
        let queued = try await XCTUnwrapAsync(try await c.job(saver))
        XCTAssertEqual(queued.status, .pending)
        XCTAssertEqual(queued.workflowID, wf)
        XCTAssertNotNil(queued.created)

        let pending = Self.ids(try await c.jobs(JobsQuery(status: [.pending])))
        XCTAssertTrue(pending.contains(saver), "\(pending)")
        XCTAssertFalse(pending.contains(sleeper), "\(pending)")
        let running = Self.ids(try await c.jobs(JobsQuery(status: [.inProgress])))
        XCTAssertTrue(running.contains(sleeper), "\(running)")
        XCTAssertFalse(running.contains(saver), "\(running)")

        try await waitUntil("the saver job to complete", timeout: .seconds(120)) { try await status(c, saver) == .completed }
        let j = try await XCTUnwrapAsync(try await c.job(saver))
        XCTAssertGreaterThanOrEqual(j.outputsCount, 1)
        XCTAssertNotNil(j.previewOutput)
        XCTAssertNotNil(j.executionStatus)
        XCTAssertNotNil(j.workflow)
        XCTAssertNil(j.failure)
        let created = try XCTUnwrap(j.created)
        let started = try XCTUnwrap(j.started)
        let ended = try XCTUnwrap(j.ended)
        XCTAssertLessThanOrEqual(created, started)
        XCTAssertLessThanOrEqual(started, ended)
        let files = j.files()
        XCTAssertEqual(files.count, 1, "\(files)")
        XCTAssertEqual(files.first?.nodeID, "3")
        XCTAssertEqual(files.first?.kind, "images")
        let png = try await c.view(try XCTUnwrap(files.first?.file))
        XCTAssertFalse(png.isEmpty)

        // Newest first by default; the sleep job was created just before the saver.
        var page = try await c.jobs(JobsQuery(status: [.completed], limit: 1))
        XCTAssertEqual(Self.ids(page), [saver])
        XCTAssertTrue(page.hasMore)
        XCTAssertGreaterThanOrEqual(page.total, 2)
        XCTAssertEqual(page.limit, 1)
        page = try await c.jobs(JobsQuery(status: [.completed], limit: 1, offset: 1))
        XCTAssertEqual(Self.ids(page), [sleeper])
        XCTAssertEqual(page.offset, 1)
        let byWF = try await c.jobs(JobsQuery(workflowID: wf))
        XCTAssertEqual(byWF.total, 1)
        XCTAssertEqual(Self.ids(byWF), [saver])

        do {
            _ = try await c.jobs(JobsQuery(status: ["nope"]))
            XCTFail("expected a 400")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 400)
        }
    }

    /// cancelJob interrupts a running job, which then reads as cancelled. A cancel after that is a no-op.
    func testJobCancelRunning() async throws {
        let c = try await client()
        let id = Self.newID()
        try await c.queuePrompt(try sleep(120), promptID: id)
        try await waitUntil("the job to run") { try await status(c, id) == .inProgress }
        let first = try await c.cancelJob(id)
        XCTAssertTrue(first, "a running job should be cancellable")
        // An interrupt sent the moment a prompt is listed as running can be lost, so keep sending it.
        try await waitUntil("a cancelled job") {
            if try await status(c, id) == .cancelled { return true }
            try await c.cancelJob(id)
            try await Task.sleep(for: .milliseconds(500))
            return try await status(c, id) == .cancelled
        }
        let j = try await XCTUnwrapAsync(try await c.job(id))
        XCTAssertNil(j.failure)
        XCTAssertNotNil(j.ended)
        let cancelled = Self.ids(try await c.jobs(JobsQuery(status: [.cancelled])))
        XCTAssertTrue(cancelled.contains(id), "\(cancelled)")
        let again = try await c.cancelJob(id)
        XCTAssertFalse(again)
    }

    /// cancelJobs drops a pending job and stops a running one; finished and unknown ids are no-ops.
    func testJobCancelBatch() async throws {
        let c = try await client()
        let done = Self.newID()
        _ = try await c.run(try sleep(0), promptID: done)
        var ok = try await c.cancelJobs([done, Self.newID()])
        XCTAssertFalse(ok)

        let running = Self.newID()
        try await c.queuePrompt(try sleep(120), promptID: running)
        try await waitUntil("the first job to run") { try await status(c, running) == .inProgress }
        let pending = Self.newID()
        try await c.queuePrompt(try sleep(120), promptID: pending)
        ok = try await c.cancelJobs([pending, done])
        XCTAssertTrue(ok)
        // A dequeued job never ran, so it has no history and the server forgets it.
        let gone = try await c.job(pending)
        XCTAssertNil(gone)
        let stillRunning = try await status(c, running)
        XCTAssertEqual(stillRunning, .inProgress, "the batch hit the running job")

        try await waitUntil("a cancelled job") {
            try await c.cancelJobs([running])
            try await Task.sleep(for: .milliseconds(500))
            return try await status(c, running) == .cancelled
        }

        do {
            try await c.cancelJobs([done, "NOT-A-UUID"])
            XCTFail("expected InvalidJobID")
        } catch is InvalidJobID {}
    }

    func testJobNotFound() async throws {
        let c = try await client(sleepNode: false)
        let id = Self.newID()
        let j = try await c.job(id)
        XCTAssertNil(j)
        let ok = try await c.cancelJob(id)
        XCTAssertFalse(ok)
    }
}
