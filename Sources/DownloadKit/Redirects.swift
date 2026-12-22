import Foundation

/// Keeps the headers a ranged request needs across a redirect (archive.org sends to a storage node), and
/// drops Authorization when the redirect leaves the origin (host, scheme, or effective port).
enum Redirects {
    /// Explicit port if present, else the default port for `http` (80) or `https` (443).
    static func effectivePort(of url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// Whether `a` and `b` share scheme, host, and normalized port (so `:443` matches default `https`).
    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b,
              let aHost = a.host?.lowercased(), let bHost = b.host?.lowercased(),
              let aScheme = a.scheme?.lowercased(), let bScheme = b.scheme?.lowercased() else {
            return false
        }
        return aHost == bHost && aScheme == bScheme && effectivePort(of: a) == effectivePort(of: b)
    }

    static func carry(from original: URLRequest?, to new: URLRequest) -> URLRequest {
        var request = new
        for name in ["Range", "If-Range", "Accept-Encoding"] {
            if let value = original?.value(forHTTPHeaderField: name) { request.setValue(value, forHTTPHeaderField: name) }
        }
        if sameOrigin(original?.url, new.url) {
            if request.value(forHTTPHeaderField: "Authorization") == nil,
               let auth = original?.value(forHTTPHeaderField: "Authorization") {
                request.setValue(auth, forHTTPHeaderField: "Authorization")
            }
        } else {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Redirects.carry(from: task.originalRequest, to: request))
    }
}
