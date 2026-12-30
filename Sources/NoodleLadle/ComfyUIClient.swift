import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Client for one ComfyUI server.
///
/// ```swift
/// let comfy = ComfyUIClient(baseURL: URL(string: "http://127.0.0.1:8188")!)
/// let workflow = try Workflow(json: Data(contentsOf: workflowFile))
///     .setting("text", to: "a lighthouse at dusk", on: "6")
/// let result = try await comfy.run(workflow) { event in print(event) }
/// for out in result.files("images") {
///     try await comfy.view(out.file).write(to: URL(fileURLWithPath: out.file.filename))
/// }
/// ```
///
/// The client is `Sendable` and every call is `async`. Cancelling the calling task cancels the request.
public final class ComfyUIClient: Sendable {
    /// Server root, for example `http://127.0.0.1:8188`.
    public let baseURL: URL
    /// Websocket client id. Prompts queued by this client carry it, so the server sends their progress to this
    /// client's ``events()`` socket.
    public let clientID: String
    /// Extra headers sent with every request, including the websocket upgrade.
    public let headers: [String: String]
    public let session: URLSession
    private let ownsSession: Bool
    /// Whether the server honors `prompt_id` on `/interrupt`, once known.
    private let targeted = Locked<Bool?>(nil)
    /// Which paths the server answers on, once known.
    private let routes = Locked<Routes>(.unknown)
    /// Whether the server has the jobs cancel call (ComfyUI 0.26.0+), once known.
    let jobsCancel = Locked<Bool?>(nil)

    enum Routes: Sendable {
        case unknown
        /// Under `/api`, as every tagged ComfyUI release does.
        case api
        /// Only the old unprefixed paths (servers from before mid 2024, or a proxy that only forwards those).
        case legacy
    }

    /// - Parameters:
    ///   - baseURL: server root. A path prefix such as `https://example.com/comfy` works for servers behind a
    ///     reverse proxy. It must be `http` or `https`, without a query or fragment. A password in it is replaced
    ///     with `REDACTED` in the URLs inside the `URLError`s this client throws (and in their messages, unless it's
    ///     shorter than 4 characters). A user name is left as is.
    ///   - headers: headers your proxy needs, such as `Authorization`. Sent with every request.
    ///   - clientID: websocket client id; a new lowercase UUID by default.
    ///   - session: session to use. By default the client makes its own with a
    ///     ``CredentialStrippingRedirectDelegate`` that drops `headers` on cross-origin redirects. A session you pass
    ///     is used as is.
    /// - Throws: ``InvalidBaseURL`` if `baseURL` isn't a plain `http` or `https` URL.
    public init(
        baseURL: URL, headers: [String: String] = [:], clientID: String = UUID().uuidString.lowercased(),
        session: URLSession? = nil
    ) throws {
        let c = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)
        guard ["http", "https"].contains(c?.scheme?.lowercased() ?? ""), c?.host?.isEmpty == false else {
            throw InvalidBaseURL(url: baseURL, reason: "not an http or https URL")
        }
        guard c?.query == nil, c?.fragment == nil else {
            throw InvalidBaseURL(url: baseURL, reason: "must not have a query or fragment")
        }
        self.baseURL = baseURL
        self.headers = headers
        self.clientID = clientID
        if let session {
            self.session = session
            ownsSession = false
        } else {
            let delegate = CredentialStrippingRedirectDelegate(sensitiveHeaders: Array(headers.keys))
            // Ephemeral: no shared URL cache or cookie jar, so a re-uploaded file never comes back stale from /view.
            self.session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            ownsSession = true
        }
    }

    deinit {
        if ownsSession { session.finishTasksAndInvalidate() }
    }

    // MARK: Prompts and queue

    /// Queue a workflow. Returns as soon as the server accepted it; use ``run(_:promptID:front:extraData:pollInterval:isolation:onEvent:)``
    /// to also wait for the result.
    ///
    /// - Parameters:
    ///   - workflow: the API-format workflow to queue.
    ///   - promptID: id to use instead of a server-made one. Recent servers require a lowercase UUID.
    ///   - front: put it at the front of the queue.
    ///   - extraData: extra fields for `extra_data`, for example `extra_pnginfo`.
    ///   - partialExecutionTargets: only run these output nodes (supported by recent servers).
    /// - Throws: ``PromptRejected`` if the server refused the workflow.
    @discardableResult
    public func queuePrompt(
        _ workflow: Workflow, promptID: String? = nil, front: Bool = false, extraData: [String: JSONValue]? = nil,
        partialExecutionTargets: [String]? = nil
    ) async throws -> QueuedPrompt {
        try await queuePrompt(workflow, promptID, front, extraData, partialExecutionTargets, socketClientID: clientID)
    }

    private func queuePrompt(
        _ workflow: Workflow, _ promptID: String?, _ front: Bool, _ extraData: [String: JSONValue]?,
        _ targets: [String]?, socketClientID: String
    ) async throws -> QueuedPrompt {
        var body: [String: JSONValue] = ["prompt": workflow.json, "client_id": .string(socketClientID)]
        if let promptID { body["prompt_id"] = .string(promptID) }
        if front { body["front"] = true }
        if let extraData { body["extra_data"] = .object(extraData) }
        if let targets { body["partial_execution_targets"] = .array(targets.map(JSONValue.string)) }
        let data = try await exchange(try post(["prompt"], .object(body)), onError: Self.promptError)
        guard let o = try Self.parse(data)?.objectValue else { throw UnexpectedResponse(message: "unexpected /prompt response") }
        guard let id = o["prompt_id"].str else { throw UnexpectedResponse(message: "/prompt response has no prompt_id") }
        return QueuedPrompt(promptID: id, number: o["number"]?.doubleValue ?? 0, nodeErrors: o["node_errors"].obj ?? [:])
    }

    /// Running and pending items.
    public func queue() async throws -> QueueState {
        let o = try Self.parse(await exchange(get(["queue"])))?.objectValue ?? [:]
        return QueueState(running: QueueItem.list(o["queue_running"].arr), pending: QueueItem.list(o["queue_pending"].arr))
    }

    /// Remove pending prompts from the queue. Running prompts are not touched; see ``interrupt(promptID:)``.
    public func deleteFromQueue(_ promptIDs: [String]) async throws {
        _ = try await exchange(try post(["queue"], ["delete": .array(promptIDs.map(JSONValue.string))]))
    }

    /// Remove every pending prompt.
    public func clearQueue() async throws {
        _ = try await exchange(try post(["queue"], ["clear": true]))
    }

    /// Stop the running prompt. With `promptID`, only stops it if that prompt is the one running (supported by
    /// recent servers; older ones stop whatever runs).
    public func interrupt(promptID: String? = nil) async throws {
        _ = try await exchange(try post(["interrupt"], .object(promptID.map { ["prompt_id": .string($0)] } ?? [:])))
    }

    /// Stop a prompt whether it's waiting in the queue or running, on any server version. Returns whether there
    /// was anything to cancel right then: a finished or unknown id gives false, not an error.
    ///
    /// On ComfyUI 0.26.0 and newer it uses the jobs API's cancel call, which checks and acts on the server in one
    /// step, so it can't stop another prompt that started in the meantime. On older servers it takes the prompt
    /// off the queue and, if `/api/queue` lists it as running, interrupts it by id. Servers older than 0.3.57
    /// ignore the id on `/api/interrupt` and stop whatever runs, so there is a small window where a prompt that
    /// just started could be hit. A 404 or 405 from the jobs cancel call for a UUID prompt id switches this client
    /// to the older calls for good.
    ///
    /// On servers that check the id (0.26.0 and newer, or 0.3.57 and newer on the older calls), a running prompt
    /// is waited on: the call returns once the server no longer lists it as running, resending the cancel
    /// meanwhile (ComfyUI lists a prompt as running a moment before it can be interrupted). That wait is capped at
    /// about 5s and ends early if the calling task is cancelled. A node that doesn't check for interrupts keeps
    /// the prompt running, so the call then takes the full 5s. Older servers get a single interrupt and no wait.
    ///
    /// True means the server took the cancel; the prompt's history shows it as interrupted when it was already
    /// running. An error doesn't mean nothing was cancelled: a later step may have failed after an earlier one
    /// went through.
    /// - Throws: ``InvalidJobID`` for an empty id, or the error of the first request that failed.
    @discardableResult
    public func cancelPrompt(_ promptID: String) async throws -> Bool {
        guard !promptID.isEmpty else { throw InvalidJobID(ids: [""]) }
        if jobsCancel.withLock({ $0 }) != false {
            do {
                let ok = try await cancelJob(promptID)
                jobsCancel.withLock { $0 = true }
                if ok {
                    await stopRunning(promptID, ContinuousClock.now + .seconds(Self.cleanupTimeout)) {
                        _ = try await self.cancelJob(promptID, timeout: $0)
                    }
                }
                return ok
            } catch is JobsUnsupported {
                // Only a UUID is sure to fit the route; any other id (ComfyUI takes any prompt id) can miss it on a
                // server that has the call.
                if Self.isJobID(promptID) { jobsCancel.withLock { $0 = false } }
            }
        }
        let q = try await queue()
        let pending = q.pending.contains { $0.promptID == promptID }
        var running = q.running.contains { $0.promptID == promptID }
        if pending {
            try await deleteFromQueue([promptID])
            // It may have started between the snapshot and the delete.
            running = try await queue().running.contains { $0.promptID == promptID }
        }
        guard running else { return pending }
        try await interrupt(promptID: promptID)
        // Resending only makes sense where the server checks the id; elsewhere a resend could hit the next prompt.
        let deadline = ContinuousClock.now + .seconds(Self.cleanupTimeout)
        if await targetedInterrupt(deadline) {
            await stopRunning(promptID, deadline) { t in
                _ = try await self.exchange(try self.post(["interrupt"], ["prompt_id": .string(promptID)], timeout: t))
            }
        }
        return true
    }

    /// Cancel several prompts, pending or running, on any server version. Returns the ids that had something to
    /// cancel, in the order given. Finished and unknown ids are left out, not errors. Repeated ids count once.
    ///
    /// Each id goes through ``cancelPrompt(_:)``, so every cancel is checked on the server for that id alone (on
    /// ComfyUI 0.26.0 and newer) and a running prompt is waited on the same way. ComfyUI's batch call
    /// (`POST /api/jobs/cancel`, see ``cancelJobs(_:)``) only answers whether any of the ids was cancelled, which is
    /// why this doesn't use it: if you don't need to know which ones, `cancelJobs` is a single request.
    ///
    /// The order is picked from one `/api/queue` snapshot: pending prompts first, in the order they would run, then
    /// ids the snapshot didn't list, then a running one last, so stopping one doesn't hand the worker to another
    /// prompt from the list. If the queue moves after the snapshot, a listed prompt can still start; it's then
    /// cancelled as running.
    ///
    /// It stops at the first failed request.
    /// - Throws: ``InvalidJobID`` for an empty id (before any request), the error from the queue snapshot as is, or
    ///   ``CancelPromptsFailed`` with the ids cancelled before the failure. If the calling task is cancelled
    ///   partway, that's a ``CancelPromptsFailed`` whose ``CancelPromptsFailed/underlying`` is a
    ///   `CancellationError`.
    public func cancelPrompts(_ promptIDs: [String]) async throws -> [String] {
        guard !promptIDs.contains("") else { throw InvalidJobID(ids: [""]) }
        var seen = Set<String>()
        let ids = promptIDs.filter { seen.insert($0).inserted }
        guard !ids.isEmpty else { return [] }
        let q = try await queue()
        var cancelled = Set<String>()
        for id in Self.cancelOrder(q, ids) {
            do {
                if try await cancelPrompt(id) { cancelled.insert(id) }
            } catch {
                throw CancelPromptsFailed(cancelled: ids.filter(cancelled.contains), promptID: id, underlying: error)
            }
        }
        return ids.filter(cancelled.contains)
    }

    /// The order ``cancelPrompts(_:)`` works in: pending in run order, then ids the snapshot doesn't list, then
    /// running ones.
    static func cancelOrder(_ q: QueueState, _ ids: [String]) -> [String] {
        let wanted = Set(ids)
        // ComfyUI sends the pending list in heap order, not run order; the lowest number runs first.
        let pending = q.pending.enumerated()
            .filter { wanted.contains($0.element.promptID) }
            .sorted { ($0.element.number, $0.offset) < ($1.element.number, $1.offset) }
        var placed = Set<String>()
        var out: [String] = []
        for (_, item) in pending where placed.insert(item.promptID).inserted { out.append(item.promptID) }
        let runningIDs = Set(q.running.map(\.promptID))
        let rest = ids.filter { !placed.contains($0) }
        return out + rest.filter { !runningIDs.contains($0) } + rest.filter(runningIDs.contains)
    }

    // MARK: History and outputs

    /// Recent history. `offset` skips that many of the newest entries.
    public func history(maxItems: Int? = nil, offset: Int? = nil) async throws -> [HistoryEntry] {
        let q = get(["history"], ["max_items": maxItems.map(String.init), "offset": offset.map(String.init)])
        return HistoryEntry.list(try Self.parse(await exchange(q))?.objectValue ?? [:])
    }

    /// History for one prompt, or nil if the server has none (still queued, running, or unknown).
    public func history(promptID: String) async throws -> HistoryEntry? {
        guard let o = try Self.parse(await exchange(get(["history", promptID])))?.objectValue else { return nil }
        return HistoryEntry.list(o).first { $0.promptID == promptID }
    }

    public func deleteHistory(_ promptIDs: [String]) async throws {
        _ = try await exchange(try post(["history"], ["delete": .array(promptIDs.map(JSONValue.string))]))
    }

    public func clearHistory() async throws {
        _ = try await exchange(try post(["history"], ["clear": true]))
    }

    /// Download a file into memory. Use ``download(_:to:)`` for large files such as videos.
    public func view(_ file: FileRef) async throws -> Data {
        try await exchange(request(viewURL(file)))
    }

    /// Download a file to `destination`, replacing it. Returns the number of bytes written.
    @discardableResult
    public func download(_ file: FileRef, to destination: URL) async throws -> Int64 {
        let r = request(viewURL(file))
        do {
            let size = try await session.download(r, to: destination).1
            if Self.strippingAPI(r.url, base: baseURL) != nil { routes.withLock { if $0 == .unknown { $0 = .api } } }
            return size
        } catch let e as ComfyHTTPError where e.statusCode == 404 {
            guard let legacy = await legacyRequest(r) else { throw e }
            return try await session.download(legacy, to: destination).1
        }
    }

    /// The `/api/view` URL for a file, or `/view` once the client has found an old server, for handing to an image
    /// loader. It doesn't carry ``headers``.
    public func viewURL(_ file: FileRef) -> URL {
        api(["view"], ["filename": file.filename, "subfolder": file.subfolder, "type": file.type])
    }

    // MARK: Uploads

    /// Upload an image for a `LoadImage` node. Returns the name the server stored it under, which can differ from
    /// `filename` when a file with that name exists and `overwrite` is false.
    public func uploadImage(
        _ data: Data, filename: String, subfolder: String = "", type: String = FileRef.input, overwrite: Bool = false
    ) async throws -> FileRef {
        var form = Multipart()
        form.file("image", filename: filename, mimeType: Self.mimeType(filename), data: data)
        form.field("type", type)
        form.field("subfolder", subfolder)
        form.field("overwrite", overwrite ? "true" : "false")
        return try await uploaded(form, ["upload", "image"])
    }

    /// Upload a mask and apply it to the alpha channel of `original`, an image already on the server. If that image
    /// doesn't exist the server still answers 200 but writes nothing.
    public func uploadMask(
        _ data: Data, filename: String, original: FileRef, subfolder: String = "", type: String = FileRef.input,
        overwrite: Bool = false
    ) async throws -> FileRef {
        let ref: JSONValue = [
            "filename": .string(original.filename), "subfolder": .string(original.subfolder), "type": .string(original.type),
        ]
        var form = Multipart()
        form.file("image", filename: filename, mimeType: "image/png", data: data)
        form.field("original_ref", ref.jsonString())
        form.field("type", type)
        form.field("subfolder", subfolder)
        form.field("overwrite", overwrite ? "true" : "false")
        return try await uploaded(form, ["upload", "mask"])
    }

    private func uploaded(_ form: Multipart, _ path: [String]) async throws -> FileRef {
        var r = request(api(path), method: "POST")
        r.setValue("multipart/form-data; boundary=\(form.boundary)", forHTTPHeaderField: "Content-Type")
        r.httpBody = form.finish()
        guard let ref = FileRef(try Self.parse(await exchange(r))?.objectValue) else {
            throw UnexpectedResponse(message: "unexpected upload response")
        }
        return ref
    }

    // MARK: Server info

    /// Every node class the server knows, with inputs and outputs. Large on servers with many custom nodes.
    public func objectInfo() async throws -> [String: JSONValue] {
        try Self.parse(await exchange(get(["object_info"])))?.objectValue ?? [:]
    }

    /// One node class, or nil if the server doesn't have it.
    public func objectInfo(nodeClass: String) async throws -> JSONValue? {
        try Self.parse(await exchange(get(["object_info", nodeClass])))?[nodeClass]
    }

    public func systemStats() async throws -> SystemStats {
        SystemStats(raw: try Self.parse(await exchange(get(["system_stats"])))?.objectValue ?? [:])
    }

    /// Model folder names, such as `checkpoints` and `loras`.
    public func modelFolders() async throws -> [String] {
        try Self.parse(await exchange(get(["models"]))).strings
    }

    /// Model file names in one folder.
    public func models(in folder: String) async throws -> [String] {
        try Self.parse(await exchange(get(["models", folder]))).strings
    }

    /// The `__metadata__` block of a `.safetensors` model file, such as the training details stored in a LoRA.
    /// `filename` may include a subfolder, like `sdxl/style.safetensors`. Values are normally strings; any other value
    /// comes back as its JSON text (`42`, `null`). The server answers 404, thrown as ``ComfyHTTPError``, for a missing
    /// file, a name that doesn't end in `.safetensors`, or a file without metadata.
    public func modelMetadata(in folder: String, filename: String) async throws -> [String: String] {
        let body = try await exchange(get(["view_metadata", folder], ["filename": filename]))
        guard let object = try Self.parse(body)?.objectValue else {
            throw UnexpectedResponse(message: "/view_metadata response is not a JSON object")
        }
        return object.mapValues { $0.stringValue ?? $0.jsonString() }
    }

    public func embeddings() async throws -> [String] {
        try Self.parse(await exchange(get(["embeddings"]))).strings
    }

    /// Ask the server to unload models and/or free cached memory once it's idle.
    public func free(unloadModels: Bool = true, freeMemory: Bool = true) async throws {
        _ = try await exchange(try post(["free"], ["unload_models": .bool(unloadModels), "free_memory": .bool(freeMemory)]))
    }

    // MARK: Websocket

    /// Websocket events for this ``clientID``. The socket opens when iteration starts and closes when the stream is
    /// dropped or the iterating task is cancelled. The stream ends normally if the server closes the socket and
    /// throws if the connection breaks.
    ///
    /// The server keeps one socket per client id: a second socket with the same id silently replaces the first,
    /// which then gets no more events. Iterate this once per client. ``run(_:promptID:front:extraData:pollInterval:isolation:onEvent:)``
    /// uses its own client id, so it doesn't interfere.
    ///
    /// The server sends prompt events to the socket whose client id queued the prompt, so prompts queued with
    /// ``queuePrompt(_:promptID:front:extraData:partialExecutionTargets:)`` on this client show up here.
    public func events() -> AsyncThrowingStream<ComfyEvent, any Error> {
        events(socketClientID: clientID)
    }

    func events(socketClientID: String) -> AsyncThrowingStream<ComfyEvent, any Error> {
        let request = request(socketURL(socketClientID))
        let session = session
        return AsyncThrowingStream { continuation in
            let runner = SocketRunner(
                session: session, request: request, pingInterval: Self.pingInterval, continuation: continuation)
            continuation.onTermination = { _ in runner.close() }
            runner.start()
        }
    }

    func socketURL(_ socketClientID: String) -> URL {
        var c = URLComponents(url: url(["ws"], ["clientId": socketClientID]), resolvingAgainstBaseURL: true)!
        c.scheme = c.scheme?.lowercased() == "https" ? "wss" : "ws"
        return c.url!
    }

    // MARK: Run

    /// Queue `workflow`, wait for it to finish and return its history entry.
    ///
    /// Progress comes from a websocket opened for this call only. If the socket can't connect or drops, this polls
    /// `/history` every `pollInterval` instead. It also checks history now and then while following the socket, so
    /// a silent socket can't stall it.
    ///
    /// If the call ends early (cancelled, `onEvent` threw, network error) the prompt is removed from the queue, or
    /// interrupted if it's already running, best effort. That cleanup can delay the throw by a few seconds, and by
    /// at most about 10 if the server stops answering. Single
    /// failed history or queue checks (a timeout, a 5xx from a proxy) are retried before the run gives up.
    ///
    /// If the queue request failed or was cancelled before its answer came back, the server may still have the
    /// prompt. Cleanup then checks for it at about 0.3s and again at about 0.6s or later, removing or interrupting
    /// it each time. A prompt that shows up in the queue after the last check (a request stuck in a slow proxy, say)
    /// can still run; check ``queue()`` or ``history(promptID:)`` with the prompt id if that matters.
    ///
    /// - Parameters:
    ///   - workflow: the API-format workflow to run.
    ///   - promptID: id for the prompt; a new lowercase UUID by default.
    ///   - front: put it at the front of the queue.
    ///   - extraData: extra fields for `extra_data`, for example `extra_pnginfo`.
    ///   - pollInterval: how often to check `/history` when there is no websocket.
    ///   - isolation: the actor `onEvent` runs on. Leave the default.
    ///   - onEvent: called for websocket events that belong to this prompt, plus queue status and progress text
    ///     that carry no prompt id. It runs on the caller's actor, so a main-actor caller can update UI from it.
    /// - Throws: ``PromptRejected``, ``ExecutionFailed``, ``ExecutionInterrupted``, ``PromptLost``, or
    ///   `CancellationError`.
    public func run(
        _ workflow: Workflow, promptID: String = UUID().uuidString.lowercased(), front: Bool = false,
        extraData: [String: JSONValue]? = nil, pollInterval: Duration = .seconds(1),
        isolation: isolated (any Actor)? = #isolation,
        onEvent: (ComfyEvent) async throws -> Void = { _ in }
    ) async throws -> HistoryEntry {
        let queue = EventQueue()
        let socketID = UUID().uuidString.lowercased()
        let stream = events(socketClientID: socketID)
        // A socket that fails to connect or drops just ends the queue; the run then polls history.
        let pump = Task {
            do { for try await e in stream { await queue.push(e) } } catch {}
            await queue.finish()
        }
        defer { pump.cancel() }

        return try await withTaskCancellationHandler {
            var early: [ComfyEvent] = []
            let connected = await awaitRegistered(queue, &early)
            if !connected { pump.cancel() }
            try Task.checkCancellation()
            var queued = false
            do {
                // The socket's id has to go out with the prompt so its events reach that socket.
                _ = try await queuePrompt(workflow, promptID, front, extraData, nil, socketClientID: socketID)
                queued = true
                for e in early { try await onEvent(e) }
                if connected { try await followSocket(queue, promptID, pollInterval, isolation: isolation, onEvent) }
                pump.cancel()
                return try await awaitHistory(promptID, pollInterval)
            } catch {
                let finished = error is ExecutionFailed || error is ExecutionInterrupted || error is PromptRejected
                    || error is PromptLost
                if finished { throw error }
                // Without the answer, the prompt may still be on its way to the queue. A 4xx means the server (or a
                // proxy in front of it) turned the request away, so there is nothing to wait for.
                var unsure = !queued
                if let e = error as? ComfyHTTPError, (400..<500).contains(e.statusCode) { unsure = false }
                await cleanUp(promptID, queueUnsure: unsure)
                // Cancelled requests surface as URLError(.cancelled) on some platforms; report the cancellation.
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            Task { await queue.interrupt() }
        }
    }

    /// Waits for the server's first status message. The server registers the socket under its client id before
    /// sending it, so prompts queued after this reach the socket.
    private func awaitRegistered(_ queue: EventQueue, _ early: inout [ComfyEvent]) async -> Bool {
        let deadline = ContinuousClock.now + Self.connectTimeout
        while true {
            let left = deadline - ContinuousClock.now
            if left <= .zero || Task.isCancelled { return false }
            switch await queue.next(timeout: left) {
            case .ended, .timedOut: return false
            case .event(.connected): continue
            case .event(let e):
                early.append(e)
                if case .status = e { return true }
            }
        }
    }

    /// Returns when the prompt finished, when history shows it done, or when the socket ended without saying (the
    /// caller then polls).
    private func followSocket(
        _ queue: EventQueue, _ id: String, _ pollInterval: Duration, isolation: isolated (any Actor)?,
        _ onEvent: (ComfyEvent) async throws -> Void
    ) async throws {
        let check = max(Self.socketHistoryCheck, pollInterval)
        var missing = 0
        while true {
            let next = await queue.next(timeout: check)
            try Task.checkCancellation()
            switch next {
            case .ended:
                return
            case .timedOut:
                // Quiet for a while: make sure the prompt didn't finish without us hearing, or vanish from the queue
                // (a cleared queue sends no event for it).
                if let h = try await retrying({ try await self.history(promptID: id) }) {
                    if h.completed || h.statusText != nil { return }
                    missing = 0
                } else if try await isQueued(id) {
                    missing = 0
                } else {
                    missing += 1
                    if missing >= 2, try await retrying({ try await self.history(promptID: id) }) == nil {
                        throw PromptLost(promptID: id)
                    }
                }
            case .event(let e):
                if case .connected = e { continue }
                if let pid = e.promptID, pid != id { continue }
                try await onEvent(e)
                switch e {
                case .executionSuccess: return
                case .executing(let pid, let node, _) where node == nil && pid == id: return
                case .executionError(var failure):
                    failure.promptID = id
                    throw failure
                case .executionInterrupted(_, let node): throw ExecutionInterrupted(promptID: id, nodeID: node)
                default: break
                }
            }
        }
    }

    /// Polls until the history entry is complete. The server writes history just after it reports success.
    private func awaitHistory(_ id: String, _ pollInterval: Duration) async throws -> HistoryEntry {
        var wait = Duration.milliseconds(50)
        var missing = 0
        var polls = 0
        while true {
            let h = try await retrying { try await self.history(promptID: id) }
            if let h, h.completed || h.statusText != nil {
                if h.statusText == "error" { throw Self.failure(id, h) }
                return h
            }
            // Every few polls, check the prompt is still queued. Gone from both queue and history means lost.
            if h == nil {
                polls += 1
                if polls % 5 == 0 {
                    missing = try await isQueued(id) ? 0 : missing + 1
                    if missing >= 3, try await retrying({ try await self.history(promptID: id) }) == nil {
                        throw PromptLost(promptID: id)
                    }
                }
            }
            try await Task.sleep(for: wait)
            wait = min(wait * 2, pollInterval)
        }
    }

    private func isQueued(_ id: String) async throws -> Bool {
        let q = try await retrying { try await self.queue() }
        return (q.running + q.pending).contains { $0.promptID == id }
    }

    /// Retries transport errors and 5xx answers a few times, so one bad response doesn't end a long run.
    private func retrying<T>(_ call: @Sendable () async throws -> T) async throws -> T {
        var wait = Duration.milliseconds(500)
        for _ in 0..<Self.transientRetries {
            do {
                return try await call()
            } catch let e as URLError where e.code != .cancelled {
            } catch let e as ComfyHTTPError where e.statusCode >= 500 {}
            try await Task.sleep(for: wait)
            wait *= 2
        }
        return try await call()
    }

    /// Best effort: cancel the prompt. On servers with the jobs cancel call (ComfyUI 0.26.0+) that's one call the
    /// server checks itself, resent while the prompt is still listed as running. Otherwise take the prompt off the
    /// queue, and interrupt it only if it's the one running. Older servers
    /// ignore `prompt_id` on `/interrupt` and stop whatever runs, so a blind interrupt could hit someone else's job.
    /// When the queue request may still be landing on the server, it waits a moment first and checks once more
    /// afterwards. On servers that honor `prompt_id` it resends the interrupt while the prompt is still listed as
    /// running; older servers get a single interrupt. Runs outside the caller's task so a cancelled caller still
    /// gets it done.
    private func cleanUp(_ id: String, queueUnsure: Bool) async {
        await Task {
            let deadline = ContinuousClock.now + Self.cleanupBudget
            let rounds = queueUnsure ? 2 : 1
            if queueUnsure { try? await Task.sleep(for: Self.cleanupSettle) }
            for round in 0..<rounds {
                if round > 0 { try? await Task.sleep(for: Self.cleanupSettle) }
                if ContinuousClock.now >= deadline { return }
                if self.jobsCancel.withLock({ $0 }) != false {
                    do {
                        let ok = try await self.cancelJob(id, timeout: Self.timeLeft(deadline))
                        self.jobsCancel.withLock { $0 = true }
                        if ok {
                            let stop = min(ContinuousClock.now + .seconds(Self.cleanupTimeout), deadline)
                            await self.stopRunning(id, stop) { _ = try await self.cancelJob(id, timeout: $0) }
                        }
                        continue
                    } catch is JobsUnsupported {
                        if Self.isJobID(id) { self.jobsCancel.withLock { $0 = false } }
                    } catch {
                        // A timeout or a 5xx from a proxy: fall back to the older calls for this round.
                    }
                }
                _ = try? await self.exchange(
                    try self.post(["queue"], ["delete": [.string(id)]], timeout: Self.timeLeft(deadline)))
                guard await self.isRunning(id, timeout: Self.timeLeft(deadline)) == true else { continue }
                if await self.targetedInterrupt(deadline) {
                    await self.interruptUntilStopped(id, deadline)
                } else {
                    _ = try? await self.exchange(
                        try self.post(["interrupt"], ["prompt_id": .string(id)], timeout: Self.timeLeft(deadline)))
                }
            }
        }.value
    }

    /// Whether `/queue` lists the prompt as running, or nil if the check failed.
    private func isRunning(_ id: String, timeout: TimeInterval) async -> Bool? {
        guard let data = try? await exchange(request(api(["queue"]), timeout: timeout)),
            let o = (try? JSONValue.parse(data))?.objectValue
        else { return nil }
        return QueueItem.list(o["queue_running"].arr).contains { $0.promptID == id }
    }

    /// Interrupts the prompt and resends the interrupt while `/queue` still lists it as running, for about
    /// `cleanupTimeout` in total. The server lists a prompt as running a moment before its executor picks it up,
    /// and an interrupt that lands in that gap is dropped. Only for servers that honor `prompt_id`.
    private func interruptUntilStopped(_ id: String, _ cleanupDeadline: ContinuousClock.Instant) async {
        let deadline = min(ContinuousClock.now + .seconds(Self.cleanupTimeout), cleanupDeadline)
        while true {
            _ = try? await exchange(try post(["interrupt"], ["prompt_id": .string(id)], timeout: Self.timeLeft(deadline)))
            if ContinuousClock.now + Self.interruptRetry >= deadline { return }
            try? await Task.sleep(for: Self.interruptRetry)
            guard await isRunning(id, timeout: Self.timeLeft(deadline)) == true else { return }
        }
    }

    /// Waits while `/queue` lists the prompt as running, calling `again` (with the request time left) every
    /// `interruptRetry`, until `deadline` or the task is cancelled. Errors end the wait quietly; the cancel itself
    /// already went out. `again` must only act on this prompt.
    private func stopRunning(
        _ id: String, _ deadline: ContinuousClock.Instant, again: @Sendable (TimeInterval) async throws -> Void
    ) async {
        guard await isRunning(id, timeout: Self.timeLeft(deadline)) == true else { return }
        while true {
            if ContinuousClock.now + Self.interruptRetry >= deadline { return }
            try? await Task.sleep(for: Self.interruptRetry)
            if Task.isCancelled { return }
            guard await isRunning(id, timeout: Self.timeLeft(deadline)) == true else { return }
            try? await again(Self.timeLeft(deadline))
        }
    }

    /// Seconds left until `deadline`, capped at `cleanupTimeout`, with a short floor so a request still gets a
    /// chance.
    private static func timeLeft(_ deadline: ContinuousClock.Instant) -> TimeInterval {
        let c = (deadline - ContinuousClock.now).components
        return min(cleanupTimeout, max(0.5, Double(c.seconds) + Double(c.attoseconds) / 1e18))
    }

    /// Whether the server honors `prompt_id` on `/interrupt`, from its version in `/system_stats`. An unknown or
    /// unreadable version counts as no. A successful answer is cached. Two cleanups at once may both ask, which
    /// is harmless.
    private func targetedInterrupt(_ deadline: ContinuousClock.Instant) async -> Bool {
        if let known = targeted.withLock({ $0 }) { return known }
        guard let data = try? await exchange(request(api(["system_stats"]), timeout: Self.timeLeft(deadline))),
            let o = (try? JSONValue.parse(data))?.objectValue
        else { return false }
        let yes = Self.versionAtLeast(SystemStats(raw: o).comfyuiVersion, Self.targetedMinVersion)
        targeted.withLock { $0 = yes }
        return yes
    }

    /// First ComfyUI release whose `/interrupt` only stops the prompt named by `prompt_id`.
    static let targetedMinVersion = (0, 3, 57)

    /// Compares a `major.minor.patch` version, with an optional leading `v` and a trailing suffix such as `-rc1`.
    static func versionAtLeast(_ version: String?, _ min: (Int, Int, Int)) -> Bool {
        guard var v = version?.trimmingCharacters(in: .whitespaces) else { return false }
        if v.hasPrefix("v") { v.removeFirst() }
        let parts = v.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        var got = [0, 0, 0]
        for (i, p) in parts.enumerated() {
            let digits = p.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, let n = Int(digits) else { return false }
            got[i] = n
        }
        let want = [min.0, min.1, min.2]
        for i in 0..<3 where got[i] != want[i] { return got[i] > want[i] }
        return true
    }

    private static func failure(_ id: String, _ h: HistoryEntry) -> any Error {
        for m in h.messages {
            if m.event == "execution_error" { return ComfyEvent.failure(promptID: id, m.data) }
            if m.event == "execution_interrupted" { return ExecutionInterrupted(promptID: id, nodeID: m.data["node_id"].str) }
        }
        return ExecutionFailed(promptID: id, nodeID: nil, nodeType: nil, exceptionType: nil, exceptionMessage: nil, traceback: [])
    }

    // MARK: Plumbing

    static let connectTimeout = Duration.seconds(10)
    static let cleanupTimeout: TimeInterval = 5
    static let cleanupSettle = Duration.milliseconds(300)
    static let cleanupBudget = Duration.seconds(10)
    static let interruptRetry = Duration.milliseconds(500)
    static let socketHistoryCheck = Duration.seconds(10)
    static let pingInterval = Duration.seconds(20)
    static let maxErrorBody = 4000
    static let transientRetries = 3

    func url(_ segments: [String], _ query: KeyValuePairs<String, String?> = [:]) -> URL {
        var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)!
        var path = c.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        for s in segments { path += "/" + Self.encodeSegment(s) }
        c.percentEncodedPath = path
        let items = query.compactMap { k, v in v.map { "\(Self.encodeQuery(k))=\(Self.encodeQuery($0))" } }
        c.percentEncodedQuery = items.isEmpty ? nil : items.joined(separator: "&")
        return c.url!
    }

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func encodeSegment(_ s: String) -> String {
        // "." and ".." would be read as dot segments and climb out of a proxy prefix.
        if s == "." || s == ".." { return String(repeating: "%2E", count: s.count) }
        return s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    static func encodeQuery(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    func request(_ url: URL, method: String = "GET", timeout: TimeInterval? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        if let timeout { r.timeoutInterval = timeout }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    /// URL of a core route. ComfyUI has served every route under `/api` since before its first tagged release
    /// (v0.0.1, August 2024), and v0.50.0 deprecates the unprefixed copies, so the prefix is used unless the server
    /// turned out to only know the old paths.
    func api(_ segments: [String], _ query: KeyValuePairs<String, String?> = [:]) -> URL {
        routes.withLock { $0 } == .legacy ? url(segments, query) : url(["api"] + segments, query)
    }

    /// GET request for a core route.
    func get(_ segments: [String], _ query: KeyValuePairs<String, String?> = [:]) -> URLRequest {
        request(api(segments, query))
    }

    /// POST request with a JSON body for a core route.
    func post(_ segments: [String], _ json: JSONValue, timeout: TimeInterval? = nil) throws -> URLRequest {
        var r = request(api(segments), method: "POST", timeout: timeout)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try json.jsonData()
        return r
    }

    /// Runs a call and returns the body; non-2xx responses throw. A 404 from an `/api` path, while the client
    /// doesn't know yet which paths the server uses, makes it check (see ``legacyRequest(_:)``) and send the call
    /// again without the prefix on an old server. `fallback` is false for routes that only exist under `/api`.
    func exchange(
        _ request: URLRequest, onError: (Int, Data) -> any Error = ComfyUIClient.httpError, fallback: Bool = true
    ) async throws -> Data {
        let (data, response) = try await session.fetch(request)
        if (200..<300).contains(response.statusCode) {
            if fallback, Self.strippingAPI(request.url, base: baseURL) != nil {
                routes.withLock { if $0 == .unknown { $0 = .api } }
            }
            return data
        }
        if fallback, response.statusCode == 404, let legacy = await legacyRequest(request) {
            let (data, response) = try await session.fetch(legacy)
            guard (200..<300).contains(response.statusCode) else { throw onError(response.statusCode, data) }
            return data
        }
        throw onError(response.statusCode, data)
    }

    /// The request without the `/api` prefix if it has one and the server only answers the old paths: already
    /// known, or found now because it answers `/system_stats` but not `/api/system_stats`. A clear answer either
    /// way is cached; anything else (an error, a 401 from a proxy, a login page) leaves the question open for the
    /// next 404.
    func legacyRequest(_ request: URLRequest) async -> URLRequest? {
        guard let stripped = Self.strippingAPI(request.url, base: baseURL) else { return nil }
        var r = request
        r.url = stripped
        switch routes.withLock({ $0 }) {
        case .api: return nil
        case .legacy: return r  // another call found out while this one was out
        case .unknown: break
        }
        // Keep within the caller's own time limit, such as a cleanup budget.
        let timeout = min(request.timeoutInterval, 30)
        func probe(_ segments: [String]) async -> Int? {
            guard let answer = try? await session.fetch(self.request(url(segments), timeout: timeout)) else { return nil }
            let (data, response) = answer
            // A 200 that isn't the stats object, such as a proxy login page, says nothing.
            if (200..<300).contains(response.statusCode), (try? JSONValue.parse(data))?.objectValue == nil { return nil }
            return response.statusCode
        }
        let prefixed = await probe(["api", "system_stats"])
        if let code = prefixed, (200..<300).contains(code) {
            routes.withLock { if $0 == .unknown { $0 = .api } }
            return nil
        }
        guard prefixed == 404, let code = await probe(["system_stats"]), (200..<300).contains(code) else { return nil }
        let legacy = routes.withLock { r -> Bool in
            if r == .unknown { r = .legacy }
            return r == .legacy
        }
        return legacy ? r : nil
    }

    /// `url` with the `/api` segment right after the base path removed, or nil if it doesn't have one.
    static func strippingAPI(_ url: URL?, base: URL) -> URL? {
        guard let url, var c = URLComponents(url: url, resolvingAgainstBaseURL: true),
            let b = URLComponents(url: base, resolvingAgainstBaseURL: true)
        else { return nil }
        var root = b.percentEncodedPath
        while root.hasSuffix("/") { root.removeLast() }
        let path = c.percentEncodedPath
        guard path.hasPrefix(root + "/api/") else { return nil }
        c.percentEncodedPath = root + path.dropFirst(root.count + 4)
        return c.url
    }

    static func parse(_ data: Data) throws -> JSONValue? {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return nil }
        do {
            return try JSONValue.parse(data)
        } catch {
            throw UnexpectedResponse(message: "server sent invalid JSON")
        }
    }

    static func clip(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        return text.count <= maxErrorBody ? text : String(text.prefix(maxErrorBody)) + "..."
    }

    static func httpError(_ code: Int, _ data: Data) -> any Error {
        let o = (try? JSONValue.parse(data))?.objectValue
        let msg = o?["error"]?["message"]?.stringValue ?? o?["error"]?.stringValue
        return ComfyHTTPError(statusCode: code, message: "HTTP \(code)" + (msg.map { ": \($0)" } ?? ""), body: clip(data))
    }

    static func promptError(_ code: Int, _ data: Data) -> any Error {
        guard let o = (try? JSONValue.parse(data))?.objectValue, let err = o["error"],
            err.objectValue != nil || err.stringValue != nil
        else { return httpError(code, data) }
        return PromptRejected(
            statusCode: code, errorType: err["type"]?.stringValue,
            message: err["message"]?.stringValue ?? err.stringValue ?? "HTTP \(code)", details: err["details"]?.stringValue,
            nodeErrors: o["node_errors"].obj ?? [:], body: clip(data))
    }

    static func mimeType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return "application/octet-stream"
        }
    }
}

/// A `multipart/form-data` body.
struct Multipart {
    let boundary = "noodleladle-" + UUID().uuidString.lowercased()
    private var body = Data()

    mutating func field(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.quote(name))\"\r\n\r\n\(value)\r\n".utf8))
    }

    mutating func file(_ name: String, filename: String, mimeType: String, data: Data) {
        body.append(
            Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.quote(name))\"; filename=\"\(Self.quote(filename))\"\r\nContent-Type: \(mimeType)\r\n\r\n"
                    .utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    func finish() -> Data {
        body + Data("--\(boundary)--\r\n".utf8)
    }

    /// Quotes and line breaks would end the header value early.
    static func quote(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
    }
}
