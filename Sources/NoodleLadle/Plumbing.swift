import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Holds a URLSession task so a cancellation handler can reach it, even if it fires before the task exists.
final class TaskHandle: @unchecked Sendable {
    private let state = Locked<(task: URLSessionTask?, cancelled: Bool)>((nil, false))

    func set(_ task: URLSessionTask) {
        let cancelled = state.withLock { s -> Bool in
            s.task = task
            return s.cancelled
        }
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task = state.withLock { s -> URLSessionTask? in
            s.cancelled = true
            return s.task
        }
        task?.cancel()
    }
}

extension URLSession {
    /// `data(for:)` built on the completion-handler API, which every Foundation has. Cancelling the Swift task
    /// cancels the request. A password in the request URL is redacted from transport errors.
    func fetch(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handle = TaskHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, HTTPURLResponse), any Error>) in
                let task = dataTask(with: request) { data, response, error in
                    if let error {
                        c.resume(throwing: SecretRedaction.redact(error))
                    } else if let http = response as? HTTPURLResponse {
                        c.resume(returning: (data ?? Data(), http))
                    } else {
                        c.resume(throwing: UnexpectedResponse(message: "not an HTTP response"))
                    }
                }
                handle.set(task)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// Download to `destination`, replacing it. Returns the response and the file size.
    func download(_ request: URLRequest, to destination: URL) async throws -> (HTTPURLResponse, Int64) {
        let handle = TaskHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(HTTPURLResponse, Int64), any Error>) in
                let task = downloadTask(with: request) { location, response, error in
                    if let error { return c.resume(throwing: SecretRedaction.redact(error)) }
                    guard let http = response as? HTTPURLResponse, let location else {
                        return c.resume(throwing: UnexpectedResponse(message: "not an HTTP response"))
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        let body = (try? Data(contentsOf: location)) ?? Data()
                        return c.resume(throwing: ComfyUIClient.httpError(http.statusCode, body))
                    }
                    do {
                        let fm = FileManager.default
                        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                        try fm.moveItem(at: location, to: destination)
                        let size = (try fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
                        c.resume(returning: (http, size))
                    } catch {
                        c.resume(throwing: error)
                    }
                }
                handle.set(task)
                task.resume()
            }
        } onCancel: {
            handle.cancel()
        }
    }
}

/// Single-consumer buffer of socket events with a timed wait.
actor EventQueue {
    enum Next: Sendable {
        case event(ComfyEvent)
        case ended
        case timedOut
    }

    private var buffer: [ComfyEvent] = []
    private var head = 0
    private var finished = false
    private var waiter: (id: Int, continuation: CheckedContinuation<Next, Never>)?
    private var timer: Task<Void, Never>?
    private var nextID = 0

    func push(_ e: ComfyEvent) {
        if let w = waiter {
            waiter = nil
            timer?.cancel()
            timer = nil
            w.continuation.resume(returning: .event(e))
        } else {
            buffer.append(e)
        }
    }

    func finish() {
        finished = true
        wake(.ended)
    }

    /// Wakes a waiting `next` with `.timedOut`, for example when the caller was cancelled.
    func interrupt() { wake(.timedOut) }

    func next(timeout: Duration) async -> Next {
        if head < buffer.count {
            let e = buffer[head]
            head += 1
            if head > 64, head * 2 > buffer.count {
                buffer.removeFirst(head)
                head = 0
            }
            return .event(e)
        }
        if finished { return .ended }
        if Task.isCancelled { return .timedOut }
        nextID += 1
        let id = nextID
        return await withCheckedContinuation { c in
            waiter = (id, c)
            timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: Int) {
        if waiter?.id == id { wake(.timedOut) }
    }

    private func wake(_ value: Next) {
        timer?.cancel()
        timer = nil
        if let w = waiter {
            waiter = nil
            w.continuation.resume(returning: value)
        }
    }
}
