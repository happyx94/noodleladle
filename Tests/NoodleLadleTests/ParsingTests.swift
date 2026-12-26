import Foundation
import XCTest

@testable import NoodleLadle

final class ParsingTests: XCTestCase {
    func testJSONKeepsLargeIntegers() throws {
        let v = try JSONValue.parse(#"{"seed": 18446744073709551615, "small": -3, "f": 1.5, "b": true, "n": null}"#)
        XCTAssertEqual(v["seed"], .uint(UInt64.max))
        XCTAssertEqual(v["small"], .int(-3))
        XCTAssertEqual(v["f"], .double(1.5))
        XCTAssertEqual(v["b"], .bool(true))
        XCTAssertEqual(v["n"], .null)
        let back = try JSONValue.parse(v.jsonData())
        XCTAssertEqual(back, v)
        XCTAssertTrue(v.jsonString().contains("18446744073709551615"))
    }

    func testBoolsAndNumbersStayApart() throws {
        let v = try JSONValue.parse("[0, 1, true, false]")
        XCTAssertEqual(v, [.int(0), .int(1), .bool(true), .bool(false)])
    }

    func testStatusEvent() {
        let e = ComfyEvent.parse(
            text: #"{"type":"status","data":{"status":{"exec_info":{"queue_remaining":2}},"sid":"abc"}}"#)
        XCTAssertEqual(e, .status(queueRemaining: 2, sid: "abc"))
        XCTAssertNil(e?.promptID)
    }

    func testPromptEvents() {
        XCTAssertEqual(
            ComfyEvent.parse(text: #"{"type":"progress","data":{"prompt_id":"p","node":"3","value":4,"max":20}}"#),
            .progress(promptID: "p", node: "3", value: 4, max: 20))
        XCTAssertEqual(
            ComfyEvent.parse(text: #"{"type":"executing","data":{"prompt_id":"p","node":null}}"#),
            .executing(promptID: "p", node: nil, displayNode: nil))
        let executed = ComfyEvent.parse(
            text: #"{"type":"executed","data":{"prompt_id":"p","node":"9","output":{"images":[{"filename":"a.png","subfolder":"","type":"output"}]}}}"#)
        XCTAssertEqual(executed?.promptID, "p")
        XCTAssertEqual(executed?.files, [FileRef(filename: "a.png")])
        let error = ComfyEvent.parse(
            text: #"{"type":"execution_error","data":{"prompt_id":"p","node_id":"5","node_type":"KSampler","exception_type":"ValueError","exception_message":"bad","traceback":["a","b"]}}"#)
        guard case .executionError(let f)? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(f.nodeID, "5")
        XCTAssertEqual(f.traceback, ["a", "b"])
        XCTAssertEqual(f.description, "prompt p failed at node 5 (KSampler): bad")
    }

    func testUnknownAndJunk() {
        XCTAssertEqual(
            ComfyEvent.parse(text: #"{"type":"crystools.monitor","data":{"cpu":1}}"#),
            .unknown(type: "crystools.monitor", data: ["cpu": 1], promptID: nil))
        XCTAssertNil(ComfyEvent.parse(text: "not json"))
        XCTAssertNil(ComfyEvent.parse(text: #"{"data":{}}"#))
        XCTAssertEqual(
            ComfyEvent.parse(text: #"{"type":"executed","data":{"prompt_id":"p"}}"#),
            .unknown(type: "executed", data: ["prompt_id": "p"], promptID: "p"))
    }

    func testBinaryPreview() {
        var frame = Data([0, 0, 0, 1, 0, 0, 0, 2])
        frame.append(contentsOf: [0x89, 0x50])
        XCTAssertEqual(ComfyEvent.parse(binary: frame), .preview(mimeType: "image/png", data: Data([0x89, 0x50]), promptID: nil, nodeID: nil))

        let meta = Data(#"{"image_type":"image/jpeg","prompt_id":"p","node_id":"3"}"#.utf8)
        var withMeta = Data([0, 0, 0, 4])
        withMeta.append(contentsOf: withUnsafeBytes(of: UInt32(meta.count).bigEndian) { Array($0) })
        withMeta.append(meta)
        withMeta.append(contentsOf: [0xFF, 0xD8])
        XCTAssertEqual(
            ComfyEvent.parse(binary: withMeta),
            .preview(mimeType: "image/jpeg", data: Data([0xFF, 0xD8]), promptID: "p", nodeID: "3"))
    }

    func testBinaryText() {
        var frame = Data([0, 0, 0, 3, 0, 0, 0, 2])
        frame.append(Data("12hello".utf8))
        XCTAssertEqual(ComfyEvent.parse(binary: frame), .text(nodeID: "12", text: "hello"))
    }

    func testTruncatedBinaryFrames() {
        XCTAssertEqual(ComfyEvent.parse(binary: Data([0, 0])), .unknown(type: "binary", data: nil, promptID: nil))
        XCTAssertEqual(ComfyEvent.parse(binary: Data([0, 0, 0, 1])), .unknown(type: "binary:1", data: nil, promptID: nil))
        XCTAssertEqual(
            ComfyEvent.parse(binary: Data([0, 0, 0, 3, 0, 0, 0, 99, 65])), .unknown(type: "binary:3", data: nil, promptID: nil))
        XCTAssertEqual(ComfyEvent.parse(binary: Data([0, 0, 0, 7, 1])), .unknown(type: "binary:7", data: nil, promptID: nil))
    }

    func testHistoryEntry() throws {
        let raw = try JSONValue.parse(
            #"""
            {"p1": {"outputs": {"10": {"images": [{"filename": "b.png", "subfolder": "s", "type": "output"}]},
                                "9": {"images": [{"filename": "a.png", "subfolder": "", "type": "temp"}], "text": ["hi"]}},
                    "status": {"status_str": "success", "completed": true,
                               "messages": [["execution_start", {"prompt_id": "p1"}]]}}}
            """#)
        let entry = try XCTUnwrap(HistoryEntry.list(raw.objectValue ?? [:]).first)
        XCTAssertTrue(entry.succeeded)
        XCTAssertEqual(entry.files().map(\.file.filename), ["a.png", "b.png"])
        XCTAssertEqual(entry.files("images").first?.file.type, "temp")
        XCTAssertEqual(entry.files().last?.file.inputPath, "s/b.png")
        XCTAssertEqual(entry.messages.map(\.event), ["execution_start"])
    }
}

final class WorkflowTests: XCTestCase {
    let text = #"""
        {"3": {"class_type": "KSampler", "inputs": {"seed": 1, "model": ["4", 0]}},
         "10": {"class_type": "SaveImage", "inputs": {}, "_meta": {"title": "Out"}},
         "4": {"class_type": "CheckpointLoaderSimple", "inputs": {}}}
        """#

    func testLookups() throws {
        let w = try Workflow(json: text)
        XCTAssertEqual(w.nodeIDs, ["3", "4", "10"])
        XCTAssertEqual(w.nodes(ofClass: "KSampler"), ["3"])
        XCTAssertEqual(w.nodes(titled: "Out"), ["10"])
        XCTAssertEqual(w.input("model", of: "3"), ["4", 0])
        XCTAssertNil(w.classType(of: "99"))
    }

    func testSettingIsACopy() throws {
        let w = try Workflow(json: text)
        let w2 = try w.setting("seed", to: UInt64.max, on: "3").setting("filename_prefix", to: "x", on: "10")
        XCTAssertEqual(w.input("seed", of: "3"), .int(1))
        XCTAssertEqual(w2.input("seed", of: "3"), .uint(UInt64.max))
        XCTAssertEqual(w2.input("filename_prefix", of: "10"), "x")
        XCTAssertEqual(try w.setting("seed", to: UInt64(7), on: "3").input("seed", of: "3"), .int(7))
        XCTAssertThrowsError(try w.setting("seed", to: 1, on: "99")) { XCTAssertEqual($0 as? WorkflowError, .noSuchNode("99")) }
    }

    func testRejectsEditorFormat() {
        XCTAssertThrowsError(try Workflow(json: #"{"nodes": [], "links": []}"#)) {
            XCTAssertEqual($0 as? WorkflowError, .editorFormat)
        }
        XCTAssertThrowsError(try Workflow(json: #"{"1": {"inputs": {}}}"#)) {
            XCTAssertEqual($0 as? WorkflowError, .missingClassType(nodeID: "1"))
        }
        XCTAssertThrowsError(try Workflow(json: "[1]")) { XCTAssertEqual($0 as? WorkflowError, .notAnObject) }
    }
}
