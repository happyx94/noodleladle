import Foundation

/// The server answered with an error status. ``body`` is the start of the response body.
public struct ComfyHTTPError: Error, Sendable, CustomStringConvertible {
    public var statusCode: Int
    public var message: String
    public var body: String

    public var description: String { message }
}

/// `/prompt` refused the workflow, usually because it failed validation (a missing model, a bad input value, an
/// unknown node class). ``nodeErrors`` maps node id to its errors as the server sent them.
public struct PromptRejected: Error, Sendable, CustomStringConvertible {
    public var statusCode: Int
    /// Error type, for example `prompt_outputs_failed_validation` or `invalid_prompt`.
    public var errorType: String?
    public var message: String
    public var details: String?
    public var nodeErrors: [String: JSONValue]
    public var body: String

    public var description: String {
        var s = "prompt rejected: \(message)"
        if let details, !details.isEmpty { s += ": \(details)" }
        if !nodeErrors.isEmpty { s += " (nodes \(nodeErrors.keys.sorted(by: nodeOrder).joined(separator: ", ")))" }
        return s
    }
}

/// A queued prompt failed while it ran.
public struct ExecutionFailed: Error, Sendable, Hashable, CustomStringConvertible {
    public var promptID: String
    public var nodeID: String?
    public var nodeType: String?
    public var exceptionType: String?
    public var exceptionMessage: String?
    public var traceback: [String]

    public var description: String {
        var s = "prompt \(promptID) failed"
        if let nodeID { s += " at node \(nodeID)" }
        if let nodeType { s += " (\(nodeType))" }
        if let m = exceptionMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty { s += ": \(m)" }
        return s
    }
}

/// A queued prompt was interrupted before it finished, by ``ComfyUIClient/interrupt(promptID:)`` or someone else.
public struct ExecutionInterrupted: Error, Sendable, CustomStringConvertible {
    public var promptID: String
    public var nodeID: String?

    public var description: String {
        "prompt \(promptID) was interrupted" + (nodeID.map { " at node \($0)" } ?? "")
    }
}

/// The prompt is neither queued, running nor in history anymore. Someone removed it from the queue, or the server
/// restarted and lost it.
public struct PromptLost: Error, Sendable, CustomStringConvertible {
    public var promptID: String

    public var description: String { "prompt \(promptID) is no longer queued and has no history" }
}

/// The server sent something this library couldn't make sense of.
public struct UnexpectedResponse: Error, Sendable, CustomStringConvertible {
    public var message: String

    public var description: String { message }
}

/// The base URL passed to ``ComfyUIClient/init(baseURL:headers:clientID:session:)`` can't be used.
public struct InvalidBaseURL: Error, Sendable, CustomStringConvertible {
    /// The URL as passed. It's left out of ``description``, since it may hold a password or token.
    public var url: URL
    public var reason: String

    public var description: String { "invalid ComfyUI base URL: \(reason)" }
}

/// The server doesn't have the jobs API, or the part of it that was called. ``ComfyUIClient/jobs(_:)`` and
/// ``ComfyUIClient/job(_:)`` need ComfyUI 0.6.0 or newer; the cancel calls need 0.26.0 or newer.
public struct JobsUnsupported: Error, Sendable, CustomStringConvertible {
    /// What the server sent: 404 or 405.
    public var response: ComfyHTTPError

    public var description: String { "server doesn't support this jobs API call (\(response.message))" }
}

/// Job ids that the call can't use. ``ComfyUIClient/cancelJobs(_:)`` only takes lowercase UUIDs, like the server.
public struct InvalidJobID: Error, Sendable, CustomStringConvertible {
    public var ids: [String]

    public var description: String {
        ids == [""] ? "empty job id" : "job ids must be lowercase UUIDs: " + ids.map { "\"\($0)\"" }.joined(separator: ", ")
    }
}

/// ``ComfyUIClient/cancelPrompts(_:)`` failed partway. As with ``ComfyUIClient/cancelPrompt(_:)``, the failure
/// doesn't prove ``CancelPromptsFailed/promptID`` wasn't cancelled.
public struct CancelPromptsFailed: Error, Sendable, CustomStringConvertible {
    /// The ids cancelled before the failure, in the order they were passed in.
    public var cancelled: [String]
    /// The id the failed request was for.
    public var promptID: String
    /// The error from that request: ``ComfyHTTPError``, a `URLError`, or `CancellationError` if the calling task
    /// was cancelled.
    public var underlying: any Error

    public var description: String { "cancel \(promptID): \(underlying)" }
}

extension ComfyHTTPError: LocalizedError { public var errorDescription: String? { description } }
extension PromptRejected: LocalizedError { public var errorDescription: String? { description } }
extension ExecutionFailed: LocalizedError { public var errorDescription: String? { description } }
extension ExecutionInterrupted: LocalizedError { public var errorDescription: String? { description } }
extension PromptLost: LocalizedError { public var errorDescription: String? { description } }
extension UnexpectedResponse: LocalizedError { public var errorDescription: String? { description } }
extension InvalidBaseURL: LocalizedError { public var errorDescription: String? { description } }
extension JobsUnsupported: LocalizedError { public var errorDescription: String? { description } }
extension InvalidJobID: LocalizedError { public var errorDescription: String? { description } }
extension CancelPromptsFailed: LocalizedError { public var errorDescription: String? { description } }
