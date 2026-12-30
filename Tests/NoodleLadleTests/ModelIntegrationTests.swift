import Foundation
import XCTest

@testable import NoodleLadle

/// Model calls against a real server when COMFYUI_URL is set. CI copies testdata/comfyui/noodleladle_meta.safetensors
/// into the server's models/loras folder.
final class ModelIntegrationTests: XCTestCase {
    private func client() throws -> ComfyUIClient {
        let env = ProcessInfo.processInfo.environment
        guard let value = env["COMFYUI_URL"], !value.isEmpty, let url = URL(string: value) else {
            if env["COMFYUI_REQUIRED"] == "1" { XCTFail("COMFYUI_URL must be set in CI") }
            throw XCTSkip("COMFYUI_URL not set")
        }
        return try ComfyUIClient(baseURL: url)
    }

    /// Reads the fixture's metadata block, then checks that a missing file and a non-.safetensors name both get a 404.
    func testModelMetadata() async throws {
        let c = try client()
        let m = try await c.modelMetadata(in: "loras", filename: "noodleladle_meta.safetensors")
        XCTAssertEqual(m, ["ss_base_model_version": "sdxl_base_v1-0", "ss_output_name": "noodlewok-fixture"])
        for name in ["noodleladle_missing.safetensors", "noodleladle_meta.ckpt"] {
            do {
                _ = try await c.modelMetadata(in: "loras", filename: name)
                XCTFail("\(name): expected a 404")
            } catch let e as ComfyHTTPError {
                XCTAssertEqual(e.statusCode, 404, name)
            }
        }
    }
}
