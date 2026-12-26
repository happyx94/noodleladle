import Foundation

/// A message from the ComfyUI websocket. Events about a prompt carry its ``promptID``; ``status(queueRemaining:sid:)``
/// and ``connected`` don't belong to any prompt.
///
/// New cases may be added in minor releases. Keep a `default` branch when you `switch` over these.
public enum ComfyEvent: Sendable, Equatable {
    /// The socket is open. Sent once, before anything from the server.
    case connected
    /// Queue status. `sid` is set on the first status after connecting.
    case status(queueRemaining: Int?, sid: String?)
    case executionStart(promptID: String?)
    /// These nodes were skipped because their cached output was reused.
    case executionCached(promptID: String?, nodes: [String])
    /// A node started running. A nil `node` from older servers means the prompt is done.
    case executing(promptID: String?, node: String?, displayNode: String?)
    /// Step progress inside a node, such as sampler steps.
    case progress(promptID: String?, node: String?, value: Int, max: Int)
    /// A node finished and produced `output`, for example `{"images": [...]}`.
    case executed(promptID: String?, node: String, output: [String: JSONValue])
    case executionSuccess(promptID: String?)
    case executionError(ExecutionFailed)
    case executionInterrupted(promptID: String?, nodeID: String?)
    /// A live preview image while a sampler runs. `mimeType` is `image/jpeg` or `image/png`.
    case preview(mimeType: String, data: Data, promptID: String?, nodeID: String?)
    /// Progress text a node sent, for example from a downloader node.
    case text(nodeID: String, text: String)
    /// Anything this library doesn't model yet. Binary messages show up with type `binary:<n>`.
    case unknown(type: String, data: JSONValue?, promptID: String?)

    /// The prompt this event is about, when the server said.
    public var promptID: String? {
        switch self {
        case .connected, .status, .text: return nil
        case .executionStart(let p), .executionCached(let p, _), .executing(let p, _, _), .progress(let p, _, _, _),
            .executed(let p, _, _), .executionSuccess(let p), .executionInterrupted(let p, _), .preview(_, _, let p, _),
            .unknown(_, _, let p):
            return p
        case .executionError(let e): return e.promptID.isEmpty ? nil : e.promptID
        }
    }

    /// Files in an ``executed(promptID:node:output:)`` event's output. Empty for other events.
    public var files: [FileRef] {
        guard case .executed(_, _, let output) = self else { return [] }
        return output.keys.sorted().flatMap { key in (output[key]?.arrayValue ?? []).compactMap { FileRef($0.objectValue) } }
    }

    /// Parse a text websocket message. Returns nil if it isn't a `{"type": ..., "data": ...}` object.
    public static func parse(text: String) -> ComfyEvent? {
        guard let msg = try? JSONValue.parse(text), let type = msg["type"]?.stringValue else { return nil }
        let data = msg["data"]?.objectValue ?? [:]
        let pid = data["prompt_id"].str
        switch type {
        case "status":
            return .status(queueRemaining: data["status"]?["exec_info"]?["queue_remaining"]?.intValue, sid: data["sid"].str)
        case "execution_start": return .executionStart(promptID: pid)
        case "execution_cached": return .executionCached(promptID: pid, nodes: data["nodes"].strings)
        case "executing": return .executing(promptID: pid, node: data["node"].str, displayNode: data["display_node"].str)
        case "progress":
            return .progress(promptID: pid, node: data["node"].str, value: data["value"].int ?? 0, max: data["max"].int ?? 0)
        case "executed":
            guard let node = data["node"].str else { return .unknown(type: type, data: msg["data"], promptID: pid) }
            return .executed(promptID: pid, node: node, output: data["output"].obj ?? [:])
        case "execution_success": return .executionSuccess(promptID: pid)
        case "execution_error":
            return .executionError(failure(promptID: pid ?? "", data))
        case "execution_interrupted": return .executionInterrupted(promptID: pid, nodeID: data["node_id"].str)
        default: return .unknown(type: type, data: msg["data"], promptID: pid)
        }
    }

    /// Parse a binary websocket message.
    public static func parse(binary bytes: Data) -> ComfyEvent {
        var r = Reader(Array(bytes))
        guard let kind = r.u32() else { return .unknown(type: "binary", data: nil, promptID: nil) }
        let bad = ComfyEvent.unknown(type: "binary:\(kind)", data: nil, promptID: nil)
        switch kind {
        case 1:
            guard let imageType = r.u32() else { return bad }
            return .preview(mimeType: imageType == 2 ? "image/png" : "image/jpeg", data: r.rest(), promptID: nil, nodeID: nil)
        case 3:
            guard let node = r.string() else { return bad }
            return .text(nodeID: node, text: String(decoding: r.rest(), as: UTF8.self))
        case 4:
            guard let metaText = r.string(), let meta = try? JSONValue.parse(metaText), meta.objectValue != nil else {
                return bad
            }
            return .preview(
                mimeType: meta["image_type"]?.stringValue ?? "image/png", data: r.rest(),
                promptID: meta["prompt_id"]?.stringValue, nodeID: meta["node_id"]?.stringValue)
        default:
            return bad
        }
    }

    static func failure(promptID: String, _ data: [String: JSONValue]) -> ExecutionFailed {
        ExecutionFailed(
            promptID: promptID, nodeID: data["node_id"].str, nodeType: data["node_type"].str,
            exceptionType: data["exception_type"].str, exceptionMessage: data["exception_message"].str,
            traceback: data["traceback"].strings)
    }

    /// Big-endian reader for binary frames.
    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        init(_ bytes: [UInt8]) { self.bytes = bytes }

        mutating func u32() -> UInt32? {
            guard bytes.count - pos >= 4 else { return nil }
            defer { pos += 4 }
            return bytes[pos..<pos + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func string() -> String? {
            guard let len = u32(), Int(len) <= bytes.count - pos else { return nil }
            defer { pos += Int(len) }
            return String(decoding: bytes[pos..<pos + Int(len)], as: UTF8.self)
        }

        func rest() -> Data { Data(bytes[pos...]) }
    }
}
