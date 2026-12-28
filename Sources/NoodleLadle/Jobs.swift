import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A job's state in the jobs API.
public struct JobStatus: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public static let pending: JobStatus = "pending"
    public static let inProgress: JobStatus = "in_progress"
    public static let completed: JobStatus = "completed"
    public static let failed: JobStatus = "failed"
    /// An interrupted job. Servers older than 0.9.0 report those as failed and reject this value in a filter.
    public static let cancelled: JobStatus = "cancelled"

    public var description: String { rawValue }
}

/// A sort field for ``JobsQuery``.
public struct JobSort: RawRepresentable, Sendable, Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public static let createdAt: JobSort = "created_at"
    /// Jobs without a duration (still queued or running) sort as 0.
    public static let executionDuration: JobSort = "execution_duration"

    public var description: String { rawValue }
}

/// Filters and pages ``ComfyUIClient/jobs(_:)``. The default lists every job, newest first.
public struct JobsQuery: Sendable, Hashable {
    /// Keeps only jobs in these states. Empty means all.
    public var status: [JobStatus]
    /// Keeps only jobs queued with this `extra_data.extra_pnginfo.workflow.id`, which is what the ComfyUI
    /// frontend sends.
    public var workflowID: String?
    public var sortBy: JobSort
    /// Sorts oldest or shortest first. The default is newest or longest first.
    public var ascending: Bool
    /// Caps the page size. Nil, 0 or less means no limit.
    public var limit: Int?
    /// Skips this many jobs. Nil, 0 or less starts at the first.
    public var offset: Int?

    public init(
        status: [JobStatus] = [], workflowID: String? = nil, sortBy: JobSort = .createdAt, ascending: Bool = false,
        limit: Int? = nil, offset: Int? = nil
    ) {
        self.status = status
        self.workflowID = workflowID
        self.sortBy = sortBy
        self.ascending = ascending
        self.limit = limit
        self.offset = offset
    }
}

/// One page of ``ComfyUIClient/jobs(_:)``.
public struct JobPage: Sendable, Hashable {
    public var jobs: [Job]
    /// Echoes the request.
    public var offset: Int
    /// Echoes the request. Nil when there was no limit.
    public var limit: Int?
    /// Counts every job that matched, across pages.
    public var total: Int
    public var hasMore: Bool
}

/// One job from the jobs API: a queued, running or finished prompt. The id is the prompt id. Fields the server
/// left out are nil or 0. ``raw`` has everything the server sent.
public struct Job: Sendable, Hashable, CustomStringConvertible {
    public var id: String
    public var status: JobStatus
    /// The queue number, the same as ``QueueItem/number``. Prompts queued at the front get negative numbers.
    public var priority: Double
    public var created: Date?
    /// Started and ended come from the history messages, so they are only set once the job has finished.
    public var started: Date?
    public var ended: Date?
    /// The `execution_error` message data of a failed job. See ``failure``.
    public var executionError: [String: JSONValue]?
    public var outputsCount: Int
    /// Needs ComfyUI 0.32.0 or newer.
    public var previewableOutputsCount: Int
    /// The output the ComfyUI frontend would show for the job, with `nodeId` and `mediaType` added.
    public var previewOutput: [String: JSONValue]?
    public var workflowID: String?

    /// Output per node id. See ``files()``. Only set by ``ComfyUIClient/job(_:)`` for finished jobs.
    public var outputs: [String: JSONValue]?
    /// The history status object (`status_str`, `completed`, `messages`). Only set by ``ComfyUIClient/job(_:)``.
    public var executionStatus: [String: JSONValue]?
    /// The history meta object. Needs ComfyUI 0.44.0 or newer. Only set by ``ComfyUIClient/job(_:)``.
    public var executionMeta: [String: JSONValue]?
    /// The prompt and its `extra_data`. Only set by ``ComfyUIClient/job(_:)``.
    public var workflow: [String: JSONValue]?

    public var raw: [String: JSONValue]

    public init(raw: [String: JSONValue]) {
        self.raw = raw
        id = raw["id"].str ?? ""
        status = JobStatus(rawValue: raw["status"].str ?? "")
        priority = raw["priority"]?.doubleValue ?? 0
        created = Self.date(raw["create_time"])
        started = Self.date(raw["execution_start_time"])
        ended = Self.date(raw["execution_end_time"])
        executionError = raw["execution_error"].obj
        outputsCount = raw["outputs_count"].int ?? 0
        previewableOutputsCount = raw["previewable_outputs_count"].int ?? 0
        previewOutput = raw["preview_output"].obj
        workflowID = raw["workflow_id"].str
        outputs = raw["outputs"].obj
        executionStatus = raw["execution_status"].obj
        executionMeta = raw["execution_meta"].obj
        workflow = raw["workflow"].obj
    }

    /// Times come as milliseconds since 1970.
    private static func date(_ v: JSONValue?) -> Date? {
        guard let ms = v?.doubleValue, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// The decoded ``executionError``, or nil if the job didn't fail.
    public var failure: ExecutionFailed? { executionError.map { ComfyEvent.failure(promptID: id, $0) } }

    /// The files in ``outputs``, listed the way ``HistoryEntry/files()`` does. Empty for jobs from
    /// ``ComfyUIClient/jobs(_:)``.
    public func files() -> [OutputFile] {
        HistoryEntry(promptID: id, raw: ["outputs": .object(outputs ?? [:])]).files()
    }

    public var description: String { "Job(\(id), status: \(status))" }
}

extension ComfyUIClient {
    // MARK: Jobs

    /// Lists jobs from the queue and history in one list (`GET /api/jobs`, ComfyUI 0.6.0+). Bad filter values
    /// come back as a ``ComfyHTTPError`` with status 400.
    public func jobs(_ query: JobsQuery = JobsQuery()) async throws -> JobPage {
        let status = query.status.map(\.rawValue).filter { !$0.isEmpty }
        let q: KeyValuePairs<String, String?> = [
            "status": status.isEmpty ? nil : status.joined(separator: ","),
            "workflow_id": query.workflowID.flatMap { $0.isEmpty ? nil : $0 },
            "sort_by": query.sortBy == .createdAt || query.sortBy.rawValue.isEmpty ? nil : query.sortBy.rawValue,
            "sort_order": query.ascending ? "asc" : nil,
            "limit": query.limit.flatMap { $0 > 0 ? String($0) : nil },
            "offset": query.offset.flatMap { $0 > 0 ? String($0) : nil },
        ]
        let data = try await exchange(request(url(["api", "jobs"], q)), onError: Self.jobsError, fallback: false)
        guard let o = try Self.parse(data)?.objectValue, let list = o["jobs"].arr else {
            throw UnexpectedResponse(message: "/api/jobs response has no jobs list")
        }
        let p = o["pagination"].obj
        return JobPage(
            jobs: list.compactMap { $0.objectValue.map(Job.init(raw:)) },
            offset: p?["offset"].int ?? 0, limit: p?["limit"].int, total: p?["total"].int ?? 0,
            hasMore: p?["has_more"]?.boolValue ?? false)
    }

    /// One job (`GET /api/jobs/{id}`, ComfyUI 0.6.0+), or nil if the server doesn't know the id. Finished jobs
    /// come with ``Job/outputs``, ``Job/executionStatus``, ``Job/executionMeta`` and ``Job/workflow``.
    public func job(_ id: String) async throws -> Job? {
        guard !id.isEmpty else { throw InvalidJobID(ids: [""]) }
        let data: Data
        do {
            data = try await exchange(request(url(["api", "jobs", id])), onError: Self.jobError, fallback: false)
        } catch let e as ComfyHTTPError where e.statusCode == 404 {
            // jobError only leaves the jobs API's own "Job not found" as a plain 404.
            return nil
        }
        guard let o = try Self.parse(data)?.objectValue else {
            throw UnexpectedResponse(message: "/api/jobs/\(id) response is not an object")
        }
        return Job(raw: o)
    }

    /// Cancels a job whatever its state (`POST /api/jobs/{id}/cancel`, ComfyUI 0.26.0+): a running job is
    /// interrupted and a pending one leaves the queue. Returns whether there was anything to cancel; a finished
    /// or unknown id gives false, not an error.
    @discardableResult
    public func cancelJob(_ id: String) async throws -> Bool {
        guard !id.isEmpty else { throw InvalidJobID(ids: [""]) }
        return try await cancel(["api", "jobs", id, "cancel"], [:])
    }

    /// Cancels several jobs in one call (`POST /api/jobs/cancel`, ComfyUI 0.26.0+). Returns whether any of them
    /// was running or pending.
    ///
    /// The server only takes canonical lowercase UUIDs and refuses the whole batch otherwise, so ids are checked
    /// here first and nothing is sent if one is malformed (``InvalidJobID``). With no ids it returns false
    /// without a request. Ids that aren't UUIDs (older servers took any prompt id) can still go one at a time to
    /// ``cancelJob(_:)``, which doesn't check them.
    @discardableResult
    public func cancelJobs(_ ids: [String]) async throws -> Bool {
        if ids.isEmpty { return false }
        let bad = ids.filter { !Self.isJobID($0) }
        guard bad.isEmpty else { throw InvalidJobID(ids: bad) }
        return try await cancel(["api", "jobs", "cancel"], ["job_ids": .array(ids.map(JSONValue.string))])
    }

    /// ``cancelJob(_:)`` with a request time limit, for cleanup.
    func cancelJob(_ id: String, timeout: TimeInterval) async throws -> Bool {
        try await cancel(["api", "jobs", id, "cancel"], [:], timeout: timeout)
    }

    private func cancel(_ segments: [String], _ body: [String: JSONValue], timeout: TimeInterval? = nil) async throws -> Bool {
        var r = request(url(segments), method: "POST", timeout: timeout)
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONValue.object(body).jsonData()
        let data = try await exchange(r, onError: Self.jobsError, fallback: false)
        guard let value = try Self.parse(data)?.objectValue?["cancelled"] else {
            throw UnexpectedResponse(message: "/\(segments.joined(separator: "/")) response has no cancelled field")
        }
        return value.boolValue ?? false
    }

    /// Matches what ComfyUI's `validate_job_id` accepts: a UUID in canonical lowercase hyphenated form.
    static func isJobID(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 36 else { return false }
        for (i, ch) in b.enumerated() {
            switch i {
            case 8, 13, 18, 23: if ch != UInt8(ascii: "-") { return false }
            default:
                let digit = ch >= UInt8(ascii: "0") && ch <= UInt8(ascii: "9")
                let hex = ch >= UInt8(ascii: "a") && ch <= UInt8(ascii: "f")
                if !digit && !hex { return false }
            }
        }
        return true
    }

    /// Marks answers from servers without the route: 405 when the path matches another route, or 404 from the
    /// static file handler. The jobs API itself never sends either for these calls.
    static func jobsError(_ code: Int, _ data: Data) -> any Error {
        let err = httpError(code, data)
        if code == 404 || code == 405, let http = err as? ComfyHTTPError { return JobsUnsupported(response: http) }
        return err
    }

    /// ``jobsError(_:_:)`` for `GET /api/jobs/{id}`, where the jobs API answers an unknown id with a 404 and
    /// `{"error": "Job not found"}`. Only that 404 stays a plain HTTP error, so a proxy's JSON 404 still reads as
    /// unsupported.
    static func jobError(_ code: Int, _ data: Data) -> any Error {
        if code == 404, (try? JSONValue.parse(data))?["error"]?.stringValue == "Job not found" { return httpError(code, data) }
        return jobsError(code, data)
    }
}
