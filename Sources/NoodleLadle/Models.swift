import Foundation

/// A file on the server, as ComfyUI names it in history outputs and upload responses.
///
/// `type` is the server folder: ``input``, ``output`` or ``temp``.
public struct FileRef: Sendable, Hashable, CustomStringConvertible {
    public static let input = "input"
    public static let output = "output"
    public static let temp = "temp"

    public var filename: String
    public var subfolder: String
    public var type: String

    public init(filename: String, subfolder: String = "", type: String = FileRef.output) {
        self.filename = filename
        self.subfolder = subfolder
        self.type = type
    }

    /// The value a `LoadImage`-style node expects for this file: `subfolder/filename`, or just the filename when
    /// there is no subfolder.
    public var inputPath: String { subfolder.isEmpty ? filename : "\(subfolder)/\(filename)" }

    public var description: String { "FileRef(\(type)/\(inputPath))" }

    init?(_ o: [String: JSONValue]?) {
        guard let o, let name = o["filename"].str ?? o["name"].str else { return nil }
        self.init(filename: name, subfolder: o["subfolder"].str ?? "", type: o["type"].str ?? FileRef.output)
    }
}

/// One file listed under a node's output in a history entry, such as an image, video or audio file.
public struct OutputFile: Sendable, Hashable {
    /// The node that produced it.
    public var nodeID: String
    /// The output key it was listed under, for example `images`, `gifs`, `video` or `audio`.
    public var kind: String
    public var file: FileRef
}

/// The server's answer to a queued prompt.
public struct QueuedPrompt: Sendable, Hashable {
    public var promptID: String
    /// Queue position number the server gave it.
    public var number: Double
    /// Validation errors for output nodes that were skipped. Usually empty.
    public var nodeErrors: [String: JSONValue]
}

/// One status message recorded in a history entry, for example `execution_start` or `execution_error`.
public struct StatusMessage: Sendable, Hashable {
    public var event: String
    public var data: [String: JSONValue]
}

/// One finished (or failed) prompt from `/history`. ``raw`` has everything the server sent.
public struct HistoryEntry: Sendable, Hashable, CustomStringConvertible {
    public var promptID: String
    public var raw: [String: JSONValue]

    public init(promptID: String, raw: [String: JSONValue]) {
        self.promptID = promptID
        self.raw = raw
    }

    private var status: [String: JSONValue]? { raw["status"].obj }

    /// `success` or `error`, or nil on servers that don't report it.
    public var statusText: String? { status?["status_str"].str }

    /// True once the server marked the prompt complete.
    public var completed: Bool { status?["completed"]?.boolValue ?? false }

    /// True when the prompt finished without an execution error.
    public var succeeded: Bool { completed && statusText != "error" }

    /// Output per node id, as the server sent it.
    public var outputs: [String: [String: JSONValue]] {
        (raw["outputs"].obj ?? [:]).compactMapValues { $0.objectValue }
    }

    /// Status messages the server recorded.
    public var messages: [StatusMessage] {
        (status?["messages"].arr ?? []).compactMap { m in
            guard let a = m.arrayValue, let name = a.first?.stringValue else { return nil }
            return StatusMessage(event: name, data: (a.count > 1 ? a[1].objectValue : nil) ?? [:])
        }
    }

    /// Every file in ``outputs``, sorted by node id. Skips UI-only entries without a filename.
    public func files() -> [OutputFile] {
        outputs.sorted { nodeOrder($0.key, $1.key) }.flatMap { node, out in
            out.sorted { $0.key < $1.key }.flatMap { kind, value in
                (value.arrayValue ?? []).compactMap { item in
                    FileRef(item.objectValue).map { OutputFile(nodeID: node, kind: kind, file: $0) }
                }
            }
        }
    }

    /// Files of one kind, for example `images`.
    public func files(_ kind: String) -> [OutputFile] { files().filter { $0.kind == kind } }

    public var description: String {
        "HistoryEntry(\(promptID), status: \(statusText ?? "nil"), completed: \(completed))"
    }

    static func list(_ map: [String: JSONValue]) -> [HistoryEntry] {
        map.compactMap { id, v in v.objectValue.map { HistoryEntry(promptID: id, raw: $0) } }
    }
}

/// One item in the server queue.
public struct QueueItem: Sendable, Hashable {
    public var number: Double
    public var promptID: String
    /// The full queue tuple as the server sent it: number, prompt id, prompt, extra data, outputs.
    public var raw: [JSONValue]

    static func list(_ a: [JSONValue]?) -> [QueueItem] {
        (a ?? []).compactMap { e in
            guard let t = e.arrayValue, t.count > 1, let id = t[1].stringValue else { return nil }
            return QueueItem(number: t[0].doubleValue ?? 0, promptID: id, raw: t)
        }
    }
}

/// What `/queue` returned.
public struct QueueState: Sendable, Hashable {
    public var running: [QueueItem]
    public var pending: [QueueItem]
}

/// A compute device from `/system_stats`. Sizes are bytes.
public struct Device: Sendable, Hashable {
    public var name: String
    public var type: String
    public var vramTotal: Int64?
    public var vramFree: Int64?
}

/// What `/system_stats` returned. ``raw`` has the full response.
public struct SystemStats: Sendable, Hashable {
    public var raw: [String: JSONValue]

    private var system: [String: JSONValue]? { raw["system"].obj }

    public var comfyuiVersion: String? { system?["comfyui_version"].str }
    public var pythonVersion: String? { system?["python_version"].str }
    public var os: String? { system?["os"].str }

    public var devices: [Device] {
        (raw["devices"].arr ?? []).compactMap { d in
            guard let o = d.objectValue else { return nil }
            return Device(
                name: o["name"].str ?? "", type: o["type"].str ?? "",
                vramTotal: o["vram_total"]?.int64Value, vramFree: o["vram_free"]?.int64Value)
        }
    }
}

/// Orders node ids numerically when both are numbers ("2" before "10"), otherwise as strings.
func nodeOrder(_ a: String, _ b: String) -> Bool {
    switch (Int(a), Int(b)) {
    case let (x?, y?): return x < y
    case (.some, nil): return true
    case (nil, .some): return false
    default: return a < b
    }
}
