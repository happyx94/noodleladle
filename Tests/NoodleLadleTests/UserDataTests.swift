import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

final class UserDataTests: XCTestCase {
    let base = URL(string: "http://comfy.test/comfy")!

    func client(_ handler: @escaping StubProtocol.Handler) throws -> ComfyUIClient {
        StubProtocol.reset(handler)
        return try ComfyUIClient(baseURL: base, session: StubProtocol.session())
    }

    func escaped(_ r: StubProtocol.Recorded) -> String {
        let c = URLComponents(url: r.url, resolvingAgainstBaseURL: false)
        return (c?.percentEncodedPath ?? "") + (c?.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    /// Requests other than the /system_stats checks a 404 sets off.
    var calls: [StubProtocol.Recorded] { StubProtocol.requests.filter { !$0.url.path.hasSuffix("/system_stats") } }

    func testListedPathsIncludeTheFolder() async throws {
        let c = try client { _ in
            (200, json("""
                [{"path": "a.json", "size": 3, "modified": 1700000000123},
                 {"path": "sub/b.json", "size": 2, "modified": 1700000000000.5, "created": 1600000000000}]
                """))
        }
        let files = try await c.userFiles(in: "workflows/", recursive: true)
        XCTAssertEqual(files.map(\.path), ["workflows/a.json", "workflows/sub/b.json"])
        XCTAssertEqual(files[0].size, 3)
        XCTAssertEqual(files[0].modified?.timeIntervalSince1970 ?? 0, 1_700_000_000.123, accuracy: 0.001)
        XCTAssertNil(files[0].created)
        XCTAssertNotNil(files[1].created)
        let r = try XCTUnwrap(calls.last)
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(escaped(r), "/comfy/api/userdata?dir=workflows%2F&full_info=true&recurse=true")
    }

    func testListRejectsOddAnswers() async throws {
        var c = try client { _ in (200, json("null")) }
        do {
            _ = try await c.userFiles(in: "x")
            XCTFail("want an error")
        } catch is UnexpectedResponse {}
        c = try client { _ in (200, json(#"[{"size": 1}]"#)) }
        do {
            _ = try await c.userFiles(in: "x")
            XCTFail("want an error")
        } catch is UnexpectedResponse {}
    }

    func testMissingFolderIsNotFound() async throws {
        let c = try client { r in
            r.url.path.hasSuffix("/system_stats") ? (200, json("{}")) : (404, json("Requested path not found"))
        }
        do {
            _ = try await c.userFiles(in: "workflows")
            XCTFail("want an error")
        } catch let e as UserFileNotFound {
            XCTAssertEqual(e.response.message, "HTTP 404: Requested path not found")
        }
    }

    func testWriteRefusesOverwriteByDefault() async throws {
        let c = try client { r in
            r.url.query?.contains("overwrite=false") == true
                ? (409, json("File already exists"))
                : (200, json(#"{"path": "workflows/my flow.json", "size": 2, "modified": 1}"#))
        }
        do {
            try await c.writeUserFile("workflows/my flow.json", data: json("{}"))
            XCTFail("want an error")
        } catch let e as UserFileExists {
            XCTAssertEqual(e.response.statusCode, 409)
            XCTAssertEqual(e.response.message, "HTTP 409: File already exists")
        }
        let f = try await c.writeUserFile("workflows/my flow.json", data: json("{}"), overwrite: true)
        XCTAssertEqual(f.path, "workflows/my flow.json")
        let rs = calls
        XCTAssertEqual(escaped(rs[0]), "/comfy/api/userdata/workflows%2Fmy%20flow.json?full_info=true&overwrite=false")
        XCTAssertEqual(escaped(rs[1]), "/comfy/api/userdata/workflows%2Fmy%20flow.json?full_info=true")
        XCTAssertEqual(rs[1].method, "POST")
        XCTAssertEqual(rs[1].headers["Content-Type"], "application/octet-stream")
        XCTAssertEqual(rs[1].body, json("{}"))
    }

    func testMoveAndDelete() async throws {
        let c = try client { r in
            switch r.method {
            case "DELETE": return (404, Data())
            case "GET": return (200, json("{}"))
            default: return (200, json(#"{"path": "b/c.json", "size": 1}"#))
            }
        }
        let f = try await c.moveUserFile("a.json", to: "b/c.json")
        XCTAssertEqual(f.path, "b/c.json")
        do {
            try await c.deleteUserFile("a.json")
            XCTFail("want an error")
        } catch let e as UserFileNotFound {
            XCTAssertEqual(e.response.message, "HTTP 404")
        }
        let rs = calls
        XCTAssertEqual(escaped(rs[0]), "/comfy/api/userdata/a.json/move/b%2Fc.json?full_info=true&overwrite=false")
        XCTAssertEqual(rs[0].method, "POST")
        XCTAssertTrue(rs[0].body.isEmpty)
        XCTAssertEqual(rs[1].method, "DELETE")
        XCTAssertEqual(escaped(rs[1]), "/comfy/api/userdata/a.json")
    }

    func testBadPathsAndIDsAreCaughtBeforeSending() async throws {
        let c = try client { _ in (200, json("{}")) }
        for p in ["", "/etc/passwd", ".", ".."] {
            do { _ = try await c.readUserFile(p); XCTFail(p) } catch is InvalidUserPath {}
            do { try await c.deleteUserFile(p); XCTFail(p) } catch is InvalidUserPath {}
            do { try await c.writeUserFile(p, data: Data()); XCTFail(p) } catch is InvalidUserPath {}
            do { try await c.moveUserFile("a", to: p); XCTFail(p) } catch is InvalidUserPath {}
            do { _ = try await c.userFiles(in: p); XCTFail(p) } catch is InvalidUserPath {}
        }
        do { _ = try await c.setting(""); XCTFail() } catch is InvalidSettingID {}
        do { try await c.setSetting("", to: 1); XCTFail() } catch is InvalidSettingID {}
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testErrorMessages() {
        func msg(_ e: any Error) -> String { (e as? ComfyHTTPError)?.message ?? "\(e)" }
        XCTAssertEqual(msg(ComfyUIClient.userError(500, json(#"{"error": "boom"}"#))), "HTTP 500: boom")
        XCTAssertEqual(msg(ComfyUIClient.userError(502, json(#"{"x": 1}"#))), "HTTP 502")
        XCTAssertEqual(msg(ComfyUIClient.userError(400, Data(String(repeating: "x", count: 300).utf8))), "HTTP 400")
        XCTAssertEqual(msg(ComfyUIClient.userError(403, json("Invalid directory"))), "HTTP 403: Invalid directory")
    }

    func testCleanPath() {
        XCTAssertEqual(ComfyUIClient.cleanPath("workflows/"), "workflows")
        XCTAssertEqual(ComfyUIClient.cleanPath("./a//b/."), "a/b")
        XCTAssertEqual(ComfyUIClient.cleanPath("."), "")
        XCTAssertEqual(ComfyUIClient.cleanPath("a/../b"), "b")
        XCTAssertEqual(ComfyUIClient.cleanPath("../a"), "../a")
    }

    func testSettings() async throws {
        let c = try client { r in
            switch (r.method, r.url.path) {
            case ("GET", "/comfy/api/settings"): return (200, json(#"{"Comfy.ColorPalette": "dark"}"#))
            case ("GET", "/comfy/api/settings/Unset"): return (200, json("null"))
            case ("GET", _): return (200, json(#"{"n": 3}"#))
            default: return (200, Data())
            }
        }
        let all = try await c.settings()
        XCTAssertEqual(all["Comfy.ColorPalette"], "dark")
        let unset = try await c.setting("Unset")
        XCTAssertNil(unset)
        let v = try await c.setting("A.B")
        XCTAssertEqual(v, ["n": 3])
        try await c.setSetting("A.B", to: [1, 2])
        try await c.setSettings(["X": true])
        let rs = StubProtocol.requests
        XCTAssertEqual(escaped(rs[3]), "/comfy/api/settings/A.B")
        XCTAssertEqual(try JSONValue.parse(rs[3].body), [1, 2])
        XCTAssertEqual(escaped(rs[4]), "/comfy/api/settings")
        XCTAssertEqual(try JSONValue.parse(rs[4].body), ["X": true])
    }
}
