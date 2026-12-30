import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A file in the user data folder: `user/default` on the server, or the user's own folder when the server runs
/// with `--multi-user`.
public struct UserFile: Sendable, Hashable {
    /// Relative to the user data folder, with `/` between folders, so it can be passed straight to
    /// ``ComfyUIClient/readUserFile(_:)`` and the other calls.
    public var path: String
    /// Size in bytes.
    public var size: Int64
    /// When the file was last changed.
    public var modified: Date?
    /// The file's ctime as the server reports it: creation time on Windows, the last metadata change on Linux and
    /// macOS.
    public var created: Date?

    public init(path: String, size: Int64 = 0, modified: Date? = nil, created: Date? = nil) {
        self.path = path
        self.size = size
        self.modified = modified
        self.created = created
    }

    init?(raw: JSONValue) {
        guard let o = raw.objectValue, let p = o["path"]?.stringValue, !p.isEmpty else { return nil }
        let size = o["size"]?.doubleValue ?? 0
        self.init(
            path: p, size: size > 0 && size < 9e18 ? Int64(size) : 0, modified: Self.date(o["modified"]),
            created: Self.date(o["created"]))
    }

    private static func date(_ v: JSONValue?) -> Date? {
        guard let ms = v?.doubleValue, ms > 0, ms <= 1e15 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }
}

/// The user data file or folder doesn't exist (HTTP 404). A 404 from a proxy that doesn't forward the user data
/// paths can't be told apart from a missing file, so it ends up here too.
public struct UserFileNotFound: Error, Sendable, CustomStringConvertible {
    /// What the server sent.
    public var response: ComfyHTTPError

    public var description: String { "user data file not found (\(response.message))" }
}

/// The target user data file already exists and `overwrite` wasn't set (HTTP 409).
public struct UserFileExists: Error, Sendable, CustomStringConvertible {
    /// What the server sent.
    public var response: ComfyHTTPError

    public var description: String { "user data file already exists (\(response.message))" }
}

/// A user data path was empty, `.`, `..` or started with `/`. Paths are relative to the user data folder.
public struct InvalidUserPath: Error, Sendable, CustomStringConvertible {
    /// The path that was refused.
    public var path: String

    public var description: String { "invalid user data path \"\(path)\": it must be a relative path inside the user data folder" }
}

/// The setting id was empty.
public struct InvalidSettingID: Error, Sendable, CustomStringConvertible {
    public var description: String { "empty setting id" }
}

extension UserFileNotFound: LocalizedError { public var errorDescription: String? { description } }
extension UserFileExists: LocalizedError { public var errorDescription: String? { description } }
extension InvalidUserPath: LocalizedError { public var errorDescription: String? { description } }
extension InvalidSettingID: LocalizedError { public var errorDescription: String? { description } }

extension ComfyUIClient {
    // MARK: User data and settings

    /// Lists the files in `dir`, a folder inside the user data folder such as `"workflows"`. Each
    /// ``UserFile/path`` includes `dir`, so it can be read back as is. A folder that doesn't exist throws
    /// ``UserFileNotFound``; ComfyUI creates `workflows` when the first workflow is saved.
    ///
    /// - Parameters:
    ///   - dir: The folder to list, relative to the user data folder.
    ///   - recursive: Also list files in subfolders.
    public func userFiles(in dir: String, recursive: Bool = false) async throws -> [UserFile] {
        try Self.checkUserPath(dir)
        let q: KeyValuePairs<String, String?> = ["dir": dir, "full_info": "true", "recurse": recursive ? "true" : nil]
        let data = try await exchange(get(["userdata"], q), onError: Self.userError)
        guard let list = try Self.parse(data)?.arrayValue else {
            throw UnexpectedResponse(message: "/userdata response is not a JSON array")
        }
        let base = Self.cleanPath(dir)
        return try list.map { raw in
            guard var f = UserFile(raw: raw) else { throw UnexpectedResponse(message: "/userdata entry has no path") }
            f.path = Self.cleanPath(base.isEmpty ? f.path : base + "/" + f.path)
            return f
        }
    }

    /// The contents of a user data file, for example `"workflows/portrait.json"` or `"comfy.templates.json"`. A
    /// missing file throws ``UserFileNotFound``. Like ``view(_:)``, any 2xx body comes back as is, so a proxy's
    /// login page would read as the file.
    public func readUserFile(_ path: String) async throws -> Data {
        try Self.checkUserPath(path)
        return try await exchange(get(["userdata", path]), onError: Self.userError)
    }

    /// Saves `data` as a user data file, creating its folders as needed. Workflows the ComfyUI web app lists in
    /// its sidebar live under `workflows/`. An existing file is only replaced with `overwrite`; otherwise the call
    /// throws ``UserFileExists``.
    @discardableResult
    public func writeUserFile(_ path: String, data: Data, overwrite: Bool = false) async throws -> UserFile {
        try Self.checkUserPath(path)
        return try await userFileCall(["userdata", path], body: data, overwrite: overwrite)
    }

    /// Moves or renames a user data file, creating the target's folders as needed. An existing file or folder at
    /// `to` throws ``UserFileExists`` unless `overwrite` is true. With overwrite, if `to` is an existing folder the
    /// server moves the file into it and the returned ``UserFile`` describes the folder. A missing source throws
    /// ``UserFileNotFound``.
    @discardableResult
    public func moveUserFile(_ from: String, to: String, overwrite: Bool = false) async throws -> UserFile {
        try Self.checkUserPath(from)
        try Self.checkUserPath(to)
        return try await userFileCall(["userdata", from, "move", to], body: nil, overwrite: overwrite)
    }

    /// Deletes a user data file. A missing file throws ``UserFileNotFound``.
    public func deleteUserFile(_ path: String) async throws {
        try Self.checkUserPath(path)
        _ = try await exchange(request(api(["userdata", path]), method: "DELETE"), onError: Self.userError)
    }

    /// The user's ComfyUI settings (`comfy.settings.json`), keyed by setting id such as `"Comfy.ColorPalette"`. A
    /// user with no saved settings gets an empty dictionary.
    public func settings() async throws -> [String: JSONValue] {
        guard let o = try Self.parse(await exchange(get(["settings"])))?.objectValue else {
            throw UnexpectedResponse(message: "/settings response is not an object")
        }
        return o
    }

    /// One setting, or nil if it isn't set or is set to null. The API has no call to remove a setting.
    public func setting(_ id: String) async throws -> JSONValue? {
        guard !id.isEmpty else { throw InvalidSettingID() }
        guard let v = try Self.parse(await exchange(get(["settings", id]))), !v.isNull else { return nil }
        return v
    }

    /// Saves one setting. The server reads, changes and writes the whole settings file without a lock, so two saves
    /// at the same time can lose one of the changes.
    public func setSetting(_ id: String, to value: JSONValue) async throws {
        guard !id.isEmpty else { throw InvalidSettingID() }
        _ = try await exchange(try post(["settings", id], value))
    }

    /// Saves several settings at once. Settings not in `values` keep their saved value.
    public func setSettings(_ values: [String: JSONValue]) async throws {
        _ = try await exchange(try post(["settings"], .object(values)))
    }

    private func userFileCall(_ segments: [String], body: Data?, overwrite: Bool) async throws -> UserFile {
        var r = request(api(segments, ["full_info": "true", "overwrite": overwrite ? nil : "false"]), method: "POST")
        if let body {
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            r.httpBody = body
        }
        let data = try await exchange(r, onError: Self.userError)
        guard let v = try Self.parse(data), let f = UserFile(raw: v) else {
            throw UnexpectedResponse(message: "/userdata response has no path")
        }
        return f
    }

    static func checkUserPath(_ p: String) throws {
        if p.isEmpty || p.hasPrefix("/") || p == "." || p == ".." { throw InvalidUserPath(path: p) }
    }

    /// A relative path cleaned like Go's `path.Clean`, with "" for the folder itself.
    static func cleanPath(_ p: String) -> String {
        var parts: [Substring] = []
        for s in p.split(separator: "/", omittingEmptySubsequences: true) {
            if s == "." { continue }
            if s == "..", let last = parts.last, last != ".." {
                parts.removeLast()
            } else {
                parts.append(s)
            }
        }
        return parts.joined(separator: "/")
    }

    /// The user data routes answer errors with plain text such as "File already exists". Foundation doesn't expose
    /// the reason phrase, so a message sent only there (ComfyUI's "Invalid filename") is lost.
    static func userError(_ code: Int, _ data: Data) -> any Error {
        guard var e = httpError(code, data) as? ComfyHTTPError else { return httpError(code, data) }
        if e.message == "HTTP \(code)" {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, text.utf8.count <= 200, (try? JSONValue.parse(data))?.objectValue == nil {
                e.message += ": " + text
            }
        }
        switch code {
        case 404: return UserFileNotFound(response: e)
        case 409: return UserFileExists(response: e)
        default: return e
        }
    }
}
