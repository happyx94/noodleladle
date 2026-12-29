import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Keeps a password from the base URL out of transport errors. URLSession puts the request URL, user info and all,
/// into the `URLError` it throws (the failing URL, often the message and the underlying error too), so logging the
/// error would log the password. The error keeps its type and code; only the password is replaced with `REDACTED`.
enum SecretRedaction {
    static let placeholder = "REDACTED"

    /// `NSURLSessionDownloadTaskResumeData`, spelled out since corelibs Foundation doesn't define it.
    static let resumeDataKey = "NSURLSessionDownloadTaskResumeData"

    /// `NSURLErrorFailingURLStringErrorKey`, spelled out since some SDKs (Android) mark the constant deprecated.
    static let failingURLStringKey = "NSErrorFailingURLStringKey"

    /// `error` with URL passwords replaced. Errors other than `URLError` are returned as they are.
    static func redact(_ error: any Error) -> any Error {
        guard let e = error as? URLError else { return error }
        return redact(e)
    }

    static func redact(_ error: URLError) -> URLError {
        let userInfo = error.userInfo
        let secrets = passwords(in: userInfo)
        if secrets.isEmpty { return error }
        return URLError(error.code, userInfo: redact(userInfo: userInfo, secrets: secrets))
    }

    /// Passwords in any URL in `userInfo`, nested errors and error arrays included, raw and decoded.
    private static func passwords(in userInfo: [String: Any], depth: Int = 0) -> Set<String> {
        guard depth < 8 else { return [] }
        var found = Set<String>()
        func visit(_ value: Any) {
            if let url = value as? URL {
                found.formUnion(passwords(in: url.absoluteString))
            } else if let s = value as? String {
                if s.contains("@") { found.formUnion(passwords(in: s)) }
            } else if let list = value as? [Any] {
                list.forEach(visit)
            } else if let u = value as? URLError {
                found.formUnion(passwords(in: u.userInfo, depth: depth + 1))
            } else if let e = value as? any Error {
                found.formUnion(passwords(in: (e as NSError).userInfo, depth: depth + 1))
            }
        }
        userInfo.values.forEach(visit)
        return found
    }

    private static func passwords(in string: String) -> Set<String> {
        guard let pw = URLComponents(string: string)?.percentEncodedPassword, !pw.isEmpty else { return [] }
        var found: Set<String> = [pw]
        if let decoded = pw.removingPercentEncoding { found.insert(decoded) }
        return found
    }

    private static func redact(userInfo: [String: Any], secrets: Set<String>, depth: Int = 0) -> [String: Any] {
        func clean(_ value: Any, name: String) -> Any {
            if let url = value as? URL { return redact(url: url) }
            if let s = value as? String {
                return name == failingURLStringKey ? redact(urlString: s) : scrub(s, secrets)
            }
            guard depth < 8 else { return value }
            if let list = value as? [Any] { return list.map { clean($0, name: name) } }
            if let u = value as? URLError {
                return URLError(u.code, userInfo: redact(userInfo: u.userInfo, secrets: secrets, depth: depth + 1))
            }
            if let e = value as? any Error {
                let ns = e as NSError
                return NSError(
                    domain: ns.domain, code: ns.code,
                    userInfo: redact(userInfo: ns.userInfo, secrets: secrets, depth: depth + 1))
            }
            return value
        }
        var out: [String: Any] = [:]
        for (name, value) in userInfo {
            // Resume data is a plist that holds the original request, URL and all. This client never resumes.
            if name == resumeDataKey { continue }
            out[name] = clean(value, name: name)
        }
        return out
    }

    static func redact(url: URL) -> URL {
        URL(string: redact(urlString: url.absoluteString)) ?? URL(string: placeholder)!
    }

    /// `urlString` with its password replaced. A string that doesn't parse is replaced as a whole, since there is no
    /// telling which part is secret.
    static func redact(urlString: String) -> String {
        guard var c = URLComponents(string: urlString) else { return placeholder }
        if c.percentEncodedPassword != nil { c.percentEncodedPassword = placeholder }
        return c.string ?? placeholder
    }

    /// `text` with each secret (and its percent-encoded form) replaced. Values under 4 characters are left alone so
    /// they can't mangle ordinary words; the URLs themselves are redacted by structure regardless of length.
    static func scrub(_ text: String, _ secrets: Set<String>) -> String {
        var text = text
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 4 {
            text = text.replacingOccurrences(of: secret, with: placeholder)
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics), encoded != secret {
                text = text.replacingOccurrences(of: encoded, with: placeholder)
            }
        }
        return text
    }
}
