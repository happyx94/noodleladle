import Foundation

/// A workflow in ComfyUI's API format: a map from node id to `{"class_type": ..., "inputs": {...}}`.
///
/// Get one from ComfyUI with **Workflow > Export (API)**. The regular save format (with `nodes` and `links`
/// arrays) is for the editor and the server won't run it; ``init(json:)`` rejects it with a hint.
///
/// `Workflow` is a value type. The `setting` methods return a changed copy.
public struct Workflow: Sendable, Hashable {
    public private(set) var nodes: [String: JSONValue]

    /// Parse an API-format workflow from JSON text.
    public init(json: Data) throws {
        try self.init(value: JSONValue.parse(json))
    }

    /// Parse an API-format workflow from JSON text.
    public init(json: String) throws {
        try self.init(json: Data(json.utf8))
    }

    /// Wrap an API-format workflow object.
    public init(value: JSONValue) throws {
        guard let o = value.objectValue else { throw WorkflowError.notAnObject }
        if o["nodes"]?.arrayValue != nil, o["links"] != nil { throw WorkflowError.editorFormat }
        for (id, node) in o where node["class_type"]?.stringValue == nil {
            throw WorkflowError.missingClassType(nodeID: id)
        }
        nodes = o
    }

    /// Node ids, numeric ids in number order.
    public var nodeIDs: [String] { nodes.keys.sorted(by: nodeOrder) }

    /// The `class_type` of a node, or nil if there is no such node.
    public func classType(of nodeID: String) -> String? { nodes[nodeID]?["class_type"]?.stringValue }

    /// The title the editor showed for a node (`_meta.title`), if the export kept it.
    public func title(of nodeID: String) -> String? { nodes[nodeID]?["_meta"]?["title"]?.stringValue }

    /// One input value of a node. Links to other nodes show up as `["nodeId", outputIndex]` arrays.
    public func input(_ name: String, of nodeID: String) -> JSONValue? { nodes[nodeID]?["inputs"]?[name] }

    /// Ids of nodes with this `class_type`, for example `KSampler` or `SaveImage`.
    public func nodes(ofClass classType: String) -> [String] { nodeIDs.filter { self.classType(of: $0) == classType } }

    /// Ids of nodes with this editor title.
    public func nodes(titled title: String) -> [String] { nodeIDs.filter { self.title(of: $0) == title } }

    /// Copy with one input set. Throws if the node doesn't exist.
    public func setting(_ name: String, to value: JSONValue, on nodeID: String) throws -> Workflow {
        guard var node = nodes[nodeID]?.objectValue else { throw WorkflowError.noSuchNode(nodeID) }
        var inputs = node["inputs"]?.objectValue ?? [:]
        inputs[name] = value
        node["inputs"] = .object(inputs)
        var copy = self
        copy.nodes[nodeID] = .object(node)
        return copy
    }

    public func setting(_ name: String, to value: String, on nodeID: String) throws -> Workflow {
        try setting(name, to: .string(value), on: nodeID)
    }

    public func setting(_ name: String, to value: Int, on nodeID: String) throws -> Workflow {
        try setting(name, to: .int(Int64(value)), on: nodeID)
    }

    /// For seeds: ComfyUI accepts values up to `UInt64.max`.
    public func setting(_ name: String, to value: UInt64, on nodeID: String) throws -> Workflow {
        try setting(name, to: Int64(exactly: value).map(JSONValue.int) ?? .uint(value), on: nodeID)
    }

    public func setting(_ name: String, to value: Double, on nodeID: String) throws -> Workflow {
        try setting(name, to: .double(value), on: nodeID)
    }

    public func setting(_ name: String, to value: Bool, on nodeID: String) throws -> Workflow {
        try setting(name, to: .bool(value), on: nodeID)
    }

    /// The JSON to send as `prompt`.
    public var json: JSONValue { .object(nodes) }
}

/// Why a workflow couldn't be loaded or changed.
public enum WorkflowError: Error, Sendable, Equatable, CustomStringConvertible {
    case notAnObject
    case editorFormat
    case missingClassType(nodeID: String)
    case noSuchNode(String)

    public var description: String {
        switch self {
        case .notAnObject: return "workflow JSON must be an object"
        case .editorFormat:
            return "This is an editor workflow, not the API format. In ComfyUI use Workflow > Export (API) and load that file."
        case .missingClassType(let id): return "node \(id) has no class_type; is this an API-format workflow?"
        case .noSuchNode(let id): return "no node with id \(id)"
        }
    }
}
