import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

final class ModelMetadataTests: XCTestCase {
    let base = URL(string: "http://comfy.test/prefix/")!

    private func client() throws -> ComfyUIClient {
        StubProtocol.reset { r in
            guard r.method == "GET", r.url.path == "/prefix/api/view_metadata/loras" else { return (404, Data()) }
            let name = URLComponents(url: r.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "filename" }?.value
            switch name {
            case "sub/x.safetensors":
                return (200, json(#"{"ss_base_model_version": "sdxl_base_v1-0", "ss_tag_frequency": "{\"a\":1}", "custom_number": 42, "nothing": null}"#))
            case "null.safetensors": return (200, json("null"))
            case "missing.safetensors": return (404, json("no metadata"))
            default: return (400, json("metadata filename \(name ?? "nil")"))
            }
        }
        return try ComfyUIClient(baseURL: base, session: StubProtocol.session())
    }

    func testValuesComeBackAsText() async throws {
        let m = try await client().modelMetadata(in: "loras", filename: "sub/x.safetensors")
        XCTAssertEqual(
            m,
            ["ss_base_model_version": "sdxl_base_v1-0", "ss_tag_frequency": #"{"a":1}"#, "custom_number": "42", "nothing": "null"]
        )
        let r = try XCTUnwrap(StubProtocol.requests.last)
        XCTAssertEqual(r.url.query, "filename=sub%2Fx.safetensors")
    }

    func testMissingFileIs404() async throws {
        let c = try client()
        do {
            _ = try await c.modelMetadata(in: "loras", filename: "missing.safetensors")
            XCTFail("expected a 404")
        } catch let e as ComfyHTTPError {
            XCTAssertEqual(e.statusCode, 404)
        }
    }

    func testNonObjectIsUnexpected() async throws {
        let c = try client()
        do {
            _ = try await c.modelMetadata(in: "loras", filename: "null.safetensors")
            XCTFail("expected UnexpectedResponse")
        } catch is UnexpectedResponse {}
    }
}
