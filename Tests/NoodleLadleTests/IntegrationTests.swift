import Foundation
import XCTest

@testable import NoodleLadle

/// Runs against a real server when COMFYUI_URL is set; CI starts a CPU-only ComfyUI for it.
/// COMFYUI_EXPECT_SOCKET=1 also requires that progress came over the websocket rather than history polling.
final class IntegrationTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    private func client() throws -> ComfyUIClient {
        guard let value = env["COMFYUI_URL"], !value.isEmpty, let url = URL(string: value) else {
            if env["COMFYUI_REQUIRED"] == "1" { XCTFail("COMFYUI_URL must be set in CI") }
            throw XCTSkip("COMFYUI_URL not set")
        }
        return ComfyUIClient(baseURL: url)
    }

    private func workflow(_ image: String) throws -> Workflow {
        try Workflow(
            json: """
                {"1": {"class_type": "LoadImage", "inputs": {"image": "\(image)"}},
                 "2": {"class_type": "ImageInvert", "inputs": {"image": ["1", 0]}},
                 "3": {"class_type": "SaveImage", "inputs": {"images": ["2", 0], "filename_prefix": "noodleladle_it"}}}
                """)
    }

    func testUploadRunAndDownload() async throws {
        let comfy = try client()
        let stats = try await comfy.systemStats()
        XCTAssertNotNil(stats.comfyuiVersion)
        let saveImage = try await comfy.objectInfo(nodeClass: "SaveImage")
        XCTAssertNotNil(saveImage)

        let uploaded = try await comfy.uploadImage(TinyPNG.solid(width: 8, height: 8, rgb: (255, 0, 0)), filename: "noodleladle-red.png", overwrite: true)
        XCTAssertEqual(uploaded.type, "input")

        let events = Locked<[ComfyEvent]>([])
        let result = try await comfy.run(try workflow(uploaded.inputPath).setting("filename_prefix", to: "noodleladle_it_\(UUID().uuidString.prefix(8))", on: "3")) { e in
            events.withLock { $0.append(e) }
        }
        XCTAssertTrue(result.succeeded, "\(result)")
        let seen = events.withLock { $0 }
        if env["COMFYUI_EXPECT_SOCKET"] == "1" {
            XCTAssertTrue(seen.contains { if case .executed(_, "3", _) = $0 { return true } else { return false } }, "\(seen)")
            XCTAssertTrue(seen.contains { if case .executionSuccess = $0 { return true } else { return false } }, "\(seen)")
        }
        print("run saw \(seen.count) socket events")

        let out = try XCTUnwrap(result.files("images").first?.file)
        let png = try await comfy.view(out)
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("noodleladle-it-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: dest) }
        let size = try await comfy.download(out, to: dest)
        XCTAssertEqual(Int(size), png.count)

        let recent = try await comfy.history(maxItems: 5)
        XCTAssertTrue(recent.contains { $0.promptID == result.promptID })
        _ = try await comfy.queue()
    }

    func testEventsStream() async throws {
        let comfy = try client()
        guard env["COMFYUI_EXPECT_SOCKET"] == "1" else { throw XCTSkip("websocket not expected on this platform") }
        let uploaded = try await comfy.uploadImage(TinyPNG.solid(width: 4, height: 4, rgb: (0, 255, 0)), filename: "noodleladle-green.png", overwrite: true)
        // A fresh prefix so the server doesn't reuse a cached result.
        let w = try workflow(uploaded.inputPath).setting("filename_prefix", to: "noodleladle_ev_\(UUID().uuidString.prefix(8))", on: "3")

        let finished = try await withThrowingTaskGroup(of: Bool.self) { group in
            let stream = comfy.events()
            group.addTask {
                var queued = false
                for try await e in stream {
                    if case .status = e, !queued {
                        queued = true
                        try await comfy.queuePrompt(w)
                    }
                    if case .executionSuccess = e { return true }
                }
                return false
            }
            group.addTask {
                try await Task.sleep(for: .seconds(120))
                return false
            }
            let first = try await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(finished)
    }

    func testBadWorkflowIsRejected() async throws {
        let comfy = try client()
        let bad = try Workflow(json: #"{"1": {"class_type": "SaveImage", "inputs": {"filename_prefix": "x"}}}"#)
        do {
            try await comfy.queuePrompt(bad)
            XCTFail("expected rejection")
        } catch let e as PromptRejected {
            XCTAssertEqual(e.statusCode, 400)
            XCTAssertNotNil(e.nodeErrors["1"], e.body)
        }
    }
}

/// Writes small uncompressed PNGs so the tests need no image library.
enum TinyPNG {
    static func solid(width: Int, height: Int, rgb: (UInt8, UInt8, UInt8)) -> Data {
        var raw = [UInt8]()
        for _ in 0..<height {
            raw.append(0)
            for _ in 0..<width { raw += [rgb.0, rgb.1, rgb.2] }
        }
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png += chunk("IHDR", be(UInt32(width)) + be(UInt32(height)) + [8, 2, 0, 0, 0])
        png += chunk("IDAT", zlibStored(raw))
        png += chunk("IEND", [])
        return png
    }

    static func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }

    static func chunk(_ type: String, _ data: [UInt8]) -> Data {
        let body = Array(type.utf8) + data
        return Data(be(UInt32(data.count)) + body + be(crc32(body)))
    }

    static func zlibStored(_ data: [UInt8]) -> [UInt8] {
        precondition(data.count < 65535)
        let len = UInt16(data.count)
        var out: [UInt8] = [0x78, 0x01, 1, UInt8(len & 0xFF), UInt8(len >> 8), UInt8(~len & 0xFF), UInt8(~len >> 8)]
        out += data
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return out + be(b << 16 | a)
    }

    static func crc32(_ data: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data {
            c ^= UInt32(byte)
            for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        }
        return ~c
    }
}
