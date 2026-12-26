import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Runs one websocket and feeds an `AsyncThrowingStream`.
final class SocketRunner: Sendable {
    typealias Continuation = AsyncThrowingStream<ComfyEvent, any Error>.Continuation

    private let task: URLSessionWebSocketTask
    private let continuation: Continuation
    private let state = Locked<(closed: Bool, pingPending: Bool, pinger: Task<Void, Never>?, reader: Task<Void, Never>?)>(
        (false, false, nil, nil))
    private let pingInterval: Duration

    init(session: URLSession, request: URLRequest, pingInterval: Duration, continuation: Continuation) {
        self.task = session.webSocketTask(with: request)
        // Previews can be large; the default 1 MiB limit is too small for big images.
        self.task.maximumMessageSize = 64 << 20
        self.pingInterval = pingInterval
        self.continuation = continuation
    }

    func start() {
        task.resume()
        let reader = Task { [self] in
            do {
                // Ask for previews that say which prompt and node they belong to. The send completes once the
                // socket is open, so that is where `connected` is reported and reading starts.
                try await task.send(.string(#"{"type":"feature_flags","data":{"supports_preview_metadata":true}}"#))
                continuation.yield(.connected)
                startPinging()
                while true {
                    switch try await task.receive() {
                    case .string(let text):
                        if let e = ComfyEvent.parse(text: text) { continuation.yield(e) }
                    case .data(let data):
                        continuation.yield(ComfyEvent.parse(binary: data))
                    @unknown default:
                        break
                    }
                }
            } catch {
                // We closed it, or the server closed it cleanly: end normally.
                if isClosed || task.closeCode != .invalid { finish(nil) } else { fail(error) }
            }
        }
        let alreadyClosed = state.withLock { s -> Bool in
            if !s.closed { s.reader = reader }
            return s.closed
        }
        if alreadyClosed { reader.cancel() }
    }

    func close() {
        let tasks = state.withLock { s -> [Task<Void, Never>] in
            if s.closed { return [] }
            s.closed = true
            return [s.pinger, s.reader].compactMap { $0 }
        }
        tasks.forEach { $0.cancel() }
        task.cancel(with: .normalClosure, reason: nil)
    }

    private var isClosed: Bool { state.withLock { $0.closed } }

    /// Pings keep half-open connections from hanging forever. A ping still unanswered when the next one is due
    /// means the connection is dead.
    private func startPinging() {
        let interval = pingInterval
        let pinger = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                if !self.ping() { return }
            }
        }
        let alreadyClosed = state.withLock { s -> Bool in
            if !s.closed { s.pinger = pinger }
            return s.closed
        }
        if alreadyClosed { pinger.cancel() }
    }

    private func ping() -> Bool {
        let stale = state.withLock { s -> Bool? in
            if s.closed { return nil }
            if s.pingPending { return true }
            s.pingPending = true
            return false
        }
        switch stale {
        case nil: return false
        case true?:
            fail(UnexpectedResponse(message: "websocket ping got no answer"))
            return false
        case false?:
            task.sendPing { [self] error in
                if let error { return fail(error) }
                state.withLock { $0.pingPending = false }
            }
            return true
        }
    }

    private func fail(_ error: any Error) {
        if isClosed { return finish(nil) }
        finish(error)
    }

    private func finish(_ error: (any Error)?) {
        let pinger = state.withLock { s -> Task<Void, Never>? in
            let p = s.pinger
            s.closed = true
            s.pinger = nil
            return p
        }
        pinger?.cancel()
        // The reader ends on its own once the socket is cancelled.
        task.cancel(with: .normalClosure, reason: nil)
        continuation.finish(throwing: error)
    }
}
