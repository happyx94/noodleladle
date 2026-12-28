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
        #if canImport(FoundationNetworking)
            var request = request
            // Apple platforms already resolve it this way, so leave their request alone.
            if let fixed = Self.resolvedRedirectURL(response), fixed != request.url { request.url = fixed }
        #endif
        completionHandler(redirected(request, original: task.originalRequest?.url ?? response.url, previous: task.currentRequest))
    }

    /// The target of a relative `Location`, resolved against the URL that sent the redirect as RFC 3986 says.
    /// swift-corelibs-foundation (Linux, Android) resolves it against the server root instead, which breaks a
    /// server behind a path prefix. Nil for a missing or absolute `Location`, which every platform gets right.
    static func resolvedRedirectURL(_ response: HTTPURLResponse) -> URL? {
        guard let location = response.value(forHTTPHeaderField: "Location"), !location.isEmpty, let base = response.url,
            let reference = URL(string: location), reference.scheme == nil
        else { return nil }
        return URL(string: location, relativeTo: base)?.absoluteURL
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
