import Foundation
import XCTest

@testable import NoodleLadle

/// User data files and settings against a real server when COMFYUI_URL is set.
final class UserDataIntegrationTests: XCTestCase {
    private func client() throws -> ComfyUIClient {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["COMFYUI_URL"], !value.isEmpty, let url = URL(string: value) else {
            if env["COMFYUI_REQUIRED"] == "1" { XCTFail("COMFYUI_URL must be set in CI") }
            throw XCTSkip("COMFYUI_URL not set")
        }
        return try ComfyUIClient(baseURL: url)
    }

    /// Write, refuse to overwrite, read, list, move and delete, in a fresh folder under workflows/ so the web
    /// app's sidebar would list them. Empty folders can't be removed through the API.
    func testUserDataFiles() async throws {
        let c = try client()
        let dir = "workflows/noodleladle-it-\(UUID().uuidString.prefix(8).lowercased())"
        let name = "\(dir)/my flow ü.json"
        let b = "\(dir)/sub/b.json"
        let renamed = "\(dir)/renamed/c.json"
        let body = Data(#"{"nodes": [], "links": []}"#.utf8)

        do {
            _ = try await c.userFiles(in: dir, recursive: true)
            XCTFail("missing folder listed")
        } catch is UserFileNotFound {}

        let f = try await c.writeUserFile(name, data: body)
        XCTAssertEqual(f.path, name)
        XCTAssertEqual(f.size, Int64(body.count))
        XCTAssertNotNil(f.modified)
        do {
            try await c.writeUserFile(name, data: Data("{}".utf8))
            XCTFail("second write without overwrite")
        } catch is UserFileExists {}
        let read = try await c.readUserFile(name)
        XCTAssertEqual(read, body)

        try await c.writeUserFile(b, data: Data("{}".utf8))
        let over = try await c.writeUserFile(b, data: Data("[]".utf8), overwrite: true)
        XCTAssertEqual(over.size, 2)
        let readB = try await c.readUserFile(b)
        XCTAssertEqual(readB, Data("[]".utf8))

        let top = try await c.userFiles(in: dir)
        XCTAssertEqual(top.map(\.path), [name])
        let all = try await c.userFiles(in: dir, recursive: true)
        XCTAssertEqual(all.map(\.path).sorted(), [name, b].sorted())

        let moved = try await c.moveUserFile(top[0].path, to: renamed)
        XCTAssertEqual(moved.path, renamed)
        XCTAssertEqual(moved.size, Int64(body.count))
        do {
            try await c.moveUserFile(b, to: renamed)
            XCTFail("move onto an existing file without overwrite")
        } catch is UserFileExists {}
        do {
            _ = try await c.readUserFile(name)
            XCTFail("read after move")
        } catch is UserFileNotFound {}
        let readMoved = try await c.readUserFile(renamed)
        XCTAssertEqual(readMoved, body)

        try await c.deleteUserFile(renamed)
        try await c.deleteUserFile(b)
        do {
            try await c.deleteUserFile(b)
            XCTFail("second delete")
        } catch is UserFileNotFound {}
        let left = try await c.userFiles(in: dir, recursive: true)
        XCTAssertTrue(left.isEmpty)

        do {
            _ = try await c.readUserFile("../comfy.settings.json")
            XCTFail("path outside the user folder")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 403)
        }
        // A name longer than the file system allows: ComfyUI's message is only in the reason phrase, which
        // Foundation doesn't expose.
        do {
            try await c.writeUserFile("\(dir)/\(String(repeating: "n", count: 300)).json", data: Data("{}".utf8))
            XCTFail("over-long name accepted")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 400)
            XCTAssertEqual(e.message, "HTTP 400")
        }
    }

    func testSettings() async throws {
        let c = try client()
        let id = "Noodleladle.Test.\(UUID().uuidString.prefix(8))"
        let unset = try await c.setting(id)
        XCTAssertNil(unset)
        try await c.setSetting(id, to: ["n": 3])
        let v = try await c.setting(id)
        XCTAssertEqual(v, ["n": 3])
        try await c.setSettings(["\(id).b": "x"])
        let all = try await c.settings()
        XCTAssertEqual(all["\(id).b"], "x")
        XCTAssertNotNil(all[id])
    }
}
