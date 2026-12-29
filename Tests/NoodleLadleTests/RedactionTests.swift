import Foundation
import XCTest

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@testable import NoodleLadle

/// Fails every request the way URLSession does when it can't connect: the request URL in the user info.
final class FailingProtocol: URLProtocol {
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        client?.urlProtocol(self, didFailWithError: RedactionTests.urlError(url))
    }

    override func stopLoading() {}
}

// URLProtocol is marked not Sendable on Android, so claiming it there only earns a warning.
#if !os(Android)
    extension FailingProtocol: @unchecked Sendable {}
#endif

/// A password in the base URL is accepted (some proxies want basic auth), so it must not show up in errors.
final class RedactionTests: XCTestCase {
    static let password = "hunter2-pw"

    /// Keys are spelled out: the Android SDK marks some of the constants deprecated, and tests build with warnings
    /// as errors there.
    static func urlError(_ url: URL) -> URLError {
        URLError(
            .cannotConnectToHost,
            userInfo: [
                "NSErrorFailingURLKey": url,
                SecretRedaction.failingURLStringKey: url.absoluteString,
                "NSLocalizedDescription": "Could not connect to \(url.absoluteString)",
                "NSUnderlyingError": NSError(
                    domain: "kCFErrorDomainCFNetwork", code: -1004,
                    userInfo: [SecretRedaction.failingURLStringKey: url.absoluteString]),
            ])
    }

    private func assertClean(_ error: any Error, file: StaticString = #filePath, line: UInt = #line) {
        var texts = [String(describing: error), String(reflecting: error), error.localizedDescription]
        let ns = error as NSError
        texts.append(String(describing: ns.userInfo))
        if let u = error as? URLError {
            texts.append(u.failingURL?.absoluteString ?? "")
            texts.append(String(describing: u.userInfo))
        }
        for text in texts {
            XCTAssertFalse(text.contains(Self.password), "password leaked: \(text)", file: file, line: line)
        }
    }

    func testTransportErrorHidesPassword() async throws {
        let base = URL(string: "http://viewer:\(Self.password)@comfy.test/prefix/")!
        let client = try ComfyUIClient(baseURL: base, session: FailingProtocol.session())
        do {
            _ = try await client.queue()
            XCTFail("expected an error")
        } catch {
            assertClean(error)
            let u = try XCTUnwrap(error as? URLError)
            XCTAssertEqual(u.code, .cannotConnectToHost)
            XCTAssertEqual(u.failingURL?.host, "comfy.test")
            XCTAssertEqual(u.failingURL?.user, "viewer")
        }
    }

    /// Foundation's own error for a host that doesn't resolve.
    func testRealTransportErrorHidesPassword() async throws {
        let base = URL(string: "http://viewer:\(Self.password)@noodleladle-redaction.invalid/")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = try ComfyUIClient(baseURL: base, session: URLSession(configuration: config))
        do {
            _ = try await client.queue()
            XCTFail("expected an error")
        } catch {
            assertClean(error)
            XCTAssertTrue(error is URLError, "\(type(of: error))")
        }
    }

    func testNestedErrorsAreCleaned() {
        let url = URL(string: "http://viewer:\(Self.password)@comfy.test/x")!
        let inner = Self.urlError(url)
        let outer = URLError(
            .networkConnectionLost,
            userInfo: [
                "NSUnderlyingError": inner,
                "NSMultipleUnderlyingErrorsKey": [inner, inner as NSError],
                SecretRedaction.resumeDataKey: Data(url.absoluteString.utf8),
            ])
        let e = SecretRedaction.redact(outer)
        assertClean(e)
        XCTAssertEqual(e.code, .networkConnectionLost)
        XCTAssertNil(e.userInfo[SecretRedaction.resumeDataKey])
    }

    func testPercentEncodedPassword() {
        let url = URL(string: "http://viewer:a-b%40c%3Ahunter2-pw@comfy.test/x")!
        let e = SecretRedaction.redact(Self.urlError(url))
        let text = String(describing: (e as NSError).userInfo)
        XCTAssertFalse(text.contains("hunter2-pw"), text)
        XCTAssertFalse(text.contains("a-b"), text)
    }

    func testErrorsWithoutPasswordsAreUntouched() {
        let e = Self.urlError(URL(string: "http://comfy.test/x")!)
        XCTAssertEqual(String(describing: SecretRedaction.redact(e)), String(describing: e))
        let other = UnexpectedResponse(message: "x")
        XCTAssertEqual(String(describing: SecretRedaction.redact(other)), String(describing: other))
        XCTAssertEqual(SecretRedaction.redact(urlString: "http://[::1"), "REDACTED")
        XCTAssertEqual(SecretRedaction.redact(urlString: "ws://u:p@h.test/ws"), "ws://u:REDACTED@h.test/ws")
    }
}
