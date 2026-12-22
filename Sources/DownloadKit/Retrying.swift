import Foundation

enum Retrying {
    /// Failures a moment later can fix: the network going away (a Wi-Fi drop says notConnectedToInternet, then
    /// cannotFindHost or secureConnectionFailed while it comes back), a dropped or slow connection, a busy server.
    static let transientCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .secureConnectionFailed, .dataNotAllowed, .internationalRoamingOff, .callIsActive, .badServerResponse, .resourceUnavailable,
    ]

    static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case let error as URLError:
            transientCodes.contains(error.code)
        case DownloadError.http(let status, _):
            status == 408 || status == 429 || (500...599).contains(status)
        default:
            false
        }
    }

    /// How long to wait before the next try, or nil when `error` isn't worth another. A rate limit is waited out
    /// when it ends within `maxRetryAfter`; when no reset time is given (`until == nil`), falls back to the policy's
    /// exponential backoff.
    static func wait(before next: Int, after error: Error, policy: RetryPolicy, now: Date = .now) -> Duration? {
        if case DownloadError.rateLimited(let until, _) = error {
            guard let until else { return policy.wait(after: next - 1) }
            let seconds = max(0, until.timeIntervalSince(now))
            let wait = Duration.milliseconds(Int64((seconds * 1000).rounded(.up)))
            return wait <= policy.maxRetryAfter ? wait : nil
        }
        return isRetryable(error) ? policy.wait(after: next - 1) : nil
    }

    /// Runs `body` until it works, fails in a way a retry won't fix, or runs out of tries.
    static func run<T>(_ policy: RetryPolicy, _ body: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await body()
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                guard attempt < policy.attempts, let wait = wait(before: attempt + 1, after: error, policy: policy) else { throw error }
                try await Task.sleep(for: wait)
                attempt += 1
            }
        }
    }
}
