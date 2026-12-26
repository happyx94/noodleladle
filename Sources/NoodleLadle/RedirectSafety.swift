import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A `URLSession` delegate that follows redirects but drops credential headers when a redirect goes to a
/// different origin (scheme, host or port) than the original request, so a token meant for your proxy is never
/// sent to another host.
///
/// It always drops `Authorization`, `Proxy-Authorization` and `Cookie`, plus the header names you pass in
/// `sensitiveHeaders`. An upgrade from `http` to `https` on the same host keeps them, since they already went out on
/// the first request. Anything that can't be parsed counts as a different origin.
///
/// ``ComfyUIClient`` builds a session with this delegate when you don't pass your own. If you do pass one, give it
/// this delegate:
///
/// ```swift
/// let delegate = CredentialStrippingRedirectDelegate(sensitiveHeaders: ["X-Api-Key"])
/// let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
/// ```
public final class CredentialStrippingRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    /// Headers that are always treated as credentials.
    public static let credentialHeaders: [String] = ["Authorization", "Proxy-Authorization", "Cookie"]

    /// Every header name this delegate removes on a cross-origin redirect.
    public let sensitiveHeaders: [String]

    public init(sensitiveHeaders: [String] = []) {
        var seen = Set<String>()
        self.sensitiveHeaders = (Self.credentialHeaders + sensitiveHeaders).filter { seen.insert($0.lowercased()).inserted }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(redirected(request, original: task.originalRequest?.url ?? response.url, previous: task.currentRequest))
    }

    /// The request to follow for a redirect from `original` to `request.url`. `previous` is the request being
    /// redirected; on a same-origin redirect its credential headers are put back, because Apple's `URLSession`
    /// drops `Authorization` on every redirect.
    public func redirected(_ request: URLRequest, original: URL?, previous: URLRequest?) -> URLRequest {
        var next = request
        if let original, let target = request.url, Origin.keepsCredentials(from: Origin(original), to: Origin(target)) {
            if let previous {
                for name in sensitiveHeaders where next.value(forHTTPHeaderField: name) == nil {
                    if let value = previous.value(forHTTPHeaderField: name) { next.setValue(value, forHTTPHeaderField: name) }
                }
            }
            return next
        }
        let names = Set(sensitiveHeaders.map { $0.lowercased() })
        for name in (request.allHTTPHeaderFields ?? [:]).keys where names.contains(name.lowercased()) {
            next.setValue(nil, forHTTPHeaderField: name)
        }
        return next
    }

    struct Origin: Equatable {
        var scheme: String?
        var host: String?
        var port: Int?

        init(_ url: URL) {
            let c = URLComponents(url: url, resolvingAgainstBaseURL: true)
            scheme = c?.scheme?.lowercased()
            host = c?.host.flatMap { $0.isEmpty ? nil : $0.lowercased() }
            port = c?.port ?? Origin.defaultPort(scheme)
        }

        static func keepsCredentials(from a: Origin, to b: Origin) -> Bool {
            guard a.scheme != nil, a.host != nil, b.scheme != nil, b.host != nil else { return false }
            if a == b { return true }
            return a.scheme == "http" && a.port == 80 && b.scheme == "https" && b.port == 443 && a.host == b.host
        }

        static func defaultPort(_ scheme: String?) -> Int? {
            switch scheme {
            case "http", "ws": return 80
            case "https", "wss": return 443
            default: return nil
            }
        }
    }
}
