import CryptoKit
import Foundation
import os

/// The file a download writes to: appended to, and hashed as the bytes arrive.
final class Sink: @unchecked Sendable {
    // Used by one transfer at a time: on the session's serial delegate queue while it runs, by the caller between runs.
    private let handle: FileHandle
    private(set) var hasher: SHA256?
    private(set) var written: Int64
    /// What tells the file these bytes came from (a strong ETag, else Last-Modified), for If-Range on resume. Kept on
    /// the file as an extended attribute, so a part file kept by `keepsPartialFile` resumes on a later launch only
    /// if the server still has the same file.
    private(set) var validator: String?
    /// The file's size before this download's first byte: bytes before it belong to something else (an earlier
    /// range appended to the same file). Zero for a whole file.
    var base: Int64 = 0
    /// This download's bytes in the file.
    var received: Int64 { written - base }

    static let validatorAttribute = "com.matguitarist.DownloadKit.validator"

    /// Opens `file` (made when missing) at its end, on `Blocking`'s queue: with `hashing`, the bytes already there
    /// are hashed first, and a kept part file can be big.
    static func open(_ file: URL, hashing: Bool) async throws -> Sink {
        try await Blocking.run { isCancelled in try Sink(file: file, hashing: hashing, isCancelled: isCancelled) }
    }

    /// Opens `file` (made when missing) at its end. With `hashing`, the bytes already there are hashed first.
    /// Blocks while it reads: async code calls `open`.
    init(file: URL, hashing: Bool, isCancelled: () -> Bool = { Task.isCancelled }) throws {
        if !FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
            guard FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: file])
            }
        }
        handle = try FileHandle(forUpdating: file)
        if hashing {
            var hasher = SHA256()
            do {
                try SHA256Hex.update(&hasher, reading: handle, isCancelled: isCancelled)
            } catch {
                try? handle.close()
                throw error
            }
            self.hasher = hasher
        }
        written = Int64(try handle.seekToEnd())
        if hashing, written > 0 { validator = attribute(Self.validatorAttribute) }
    }

    /// Records `value` as the validator of the bytes in the file (nil forgets it).
    func setValidator(_ value: String?) {
        validator = value
        // A volume without extended attributes resumes without If-Range, as before; the hash still guards.
        setAttribute(Self.validatorAttribute, value)
    }

    /// An extended attribute of the file, as text.
    func attribute(_ name: String) -> String? {
        let fd = handle.fileDescriptor
        let size = fgetxattr(fd, name, nil, 0, 0, 0)
        guard size > 0, size <= 4096 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard fgetxattr(fd, name, &bytes, size, 0, 0) == size else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Sets or, with nil, removes an extended attribute of the file. Best effort.
    func setAttribute(_ name: String, _ value: String?) {
        let fd = handle.fileDescriptor
        if let value {
            let bytes = Array(value.utf8)
            _ = fsetxattr(fd, name, bytes, bytes.count, 0, 0)
        } else {
            _ = fremovexattr(fd, name, 0)
        }
    }

    func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        hasher?.update(data: data)
        written += Int64(data.count)
    }

    /// Empties the file to start over.
    func reset() throws {
        try handle.truncate(atOffset: 0)
        written = 0
        if hasher != nil { hasher = SHA256() }
        if validator != nil { setValidator(nil) }
    }

    func digest() -> String? { hasher.map { SHA256Hex.string($0.finalize()) } }

    func close() { try? handle.close() }
}

/// Sends progress at most ten times a second (plus first bytes and forced updates), tracking a smoothed
/// bytes-per-second rate so UIs can show speed and ETA without jitter. Thread-safe for segmented transfers.
final class Reporter: Sendable {
    private struct State {
        var lastReport: ContinuousClock.Instant?
        var lastReportedReceived: Int64 = 0
        var lastSampleTime: ContinuousClock.Instant?
        var lastSampleReceived: Int64 = 0
        var speed: Double?
    }

    private let send: @Sendable (DownloadProgress) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(_ send: @escaping @Sendable (DownloadProgress) -> Void) { self.send = send }

    func report(_ received: Int64, _ total: Int64?, force: Bool = false) {
        let now = ContinuousClock.now
        let progress: DownloadProgress? = state.withLock { s in
            if s.lastSampleTime == nil {
                s.lastSampleTime = now
                s.lastSampleReceived = received
            } else if received < s.lastSampleReceived {
                // Download restarted from 0: reset speed measurement.
                s.lastSampleTime = now
                s.lastSampleReceived = received
                s.speed = nil
            } else if let sampleTime = s.lastSampleTime {
                let elapsed = sampleTime.duration(to: now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
                if seconds >= 0.05 {
                    let delta = received - s.lastSampleReceived
                    if delta > 0 {
                        let instant = Double(delta) / seconds
                        s.speed = s.speed.map { $0 * 0.7 + instant * 0.3 } ?? instant
                    }
                    s.lastSampleTime = now
                    s.lastSampleReceived = received
                }
            }
            let firstBytes = s.lastReportedReceived == 0 && received > 0
            if !force, !firstBytes, let last = s.lastReport, now - last < .milliseconds(100) { return nil }
            s.lastReport = now
            s.lastReportedReceived = received
            return DownloadProgress(received: received, total: total, bytesPerSecond: s.speed)
        }
        if let progress { send(progress) }
    }
}

/// Keeps the headers a ranged request needs across a redirect (archive.org sends to a storage node), and
/// drops Authorization when the redirect leaves the origin (host, scheme, or port).
enum Redirects {
    static func carry(from original: URLRequest?, to new: URLRequest) -> URLRequest {
        var request = new
        for name in ["Range", "If-Range", "Accept-Encoding"] {
            if let value = original?.value(forHTTPHeaderField: name) { request.setValue(value, forHTTPHeaderField: name) }
        }
        let sameOrigin = original?.url?.host?.lowercased() == new.url?.host?.lowercased()
            && original?.url?.scheme?.lowercased() == new.url?.scheme?.lowercased()
            && original?.url?.port == new.url?.port
        if !sameOrigin {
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

/// Cancels a task started after, or before, the Swift task asking for it was cancelled.
final class TaskHandle: Sendable {
    private struct State: @unchecked Sendable {
        var task: URLSessionTask?
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func start(_ task: URLSessionTask) {
        let cancelled = state.withLock { state in
            state.task = task
            return state.cancelled
        }
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        let task = state.withLock { state in
            state.cancelled = true
            return state.task
        }
        task?.cancel()
    }
}

/// One request streamed into a Sink, on a data task with this object as its delegate.
final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// The server can't continue from where the file stopped; empty it and ask for everything.
    struct Restart: Error {}

    enum Mode {
        /// The whole file; `resumingAt` is the byte asked for with Range, when continuing.
        case whole(resumingAt: Int64?)
        /// A byte range of `length` bytes starting at `start` (the first byte asked for this time).
        case range(start: Int64, length: Int64)
    }

    // Set before the task starts, then only touched on the session's serial delegate queue.
    private let sink: Sink
    private let mode: Mode
    private let reporter: Reporter?
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var alreadyComplete = false
    private(set) var response: HTTPURLResponse?
    private(set) var total: Int64?

    init(sink: Sink, mode: Mode, reporter: Reporter?) {
        self.sink = sink
        self.mode = mode
        self.reporter = reporter
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let handle = TaskHandle()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    self.continuation = continuation
                    let task = session.dataTask(with: request)
                    task.delegate = self
                    handle.start(task)
                }
            } onCancel: {
                handle.cancel()
            }
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let url = dataTask.originalRequest?.url ?? response.url ?? URL(filePath: "/")
        do {
            guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(url) }
            self.response = http
            let length: Int64? = http.expectedContentLength >= 0 ? http.expectedContentLength : nil
            switch mode {
            case .whole(let resumingAt?) where http.statusCode == 206:
                guard let range = ContentRange(http), range.first == resumingAt, resumingAt == sink.written else { throw Restart() }
                total = range.total ?? length.map { sink.written + $0 }
            case .whole(.some) where http.statusCode == 416:
                // A kept part file that already holds every byte gets 416 with "bytes */<total>": don't wipe it.
                if let total = ContentRange.unsatisfiedTotal(http), total == sink.written {
                    self.total = total
                    self.alreadyComplete = true
                    reporter?.report(sink.received, total, force: true)
                    completionHandler(.cancel)
                    return
                }
                throw Restart()
            case .whole where (200..<300).contains(http.statusCode) && http.statusCode != 206:
                if sink.written > 0 { try sink.reset() }
                // Recorded before any byte, so a part file kept after a crash knows which file it holds.
                sink.setValidator(Download.strongValidator(http))
                total = length
            case .whole:
                throw HTTPStatus.error(http, url: url)
            case .range(let start, let length):
                guard http.statusCode == 206 else {
                    throw (200..<300).contains(http.statusCode) ? DownloadError.rangesNotSupported(url) : HTTPStatus.error(http, url: url)
                }
                if let range = ContentRange(http), range.first != start { throw DownloadError.badResponse(url) }
                total = length
            }
            reporter?.report(sink.received, total, force: true)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try sink.write(data)
            reporter?.report(sink.received, total)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(Redirects.carry(from: task.originalRequest, to: request))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = self.continuation
        self.continuation = nil
        if let failure {
            continuation?.resume(throwing: failure)
        } else if alreadyComplete {
            reporter?.report(sink.received, total ?? sink.received, force: true)
            continuation?.resume()
        } else if let error {
            continuation?.resume(throwing: error)
        } else if let total, sink.received < total {
            // The connection closed early without saying so: try again from here.
            continuation?.resume(throwing: URLError(.networkConnectionLost))
        } else {
            reporter?.report(sink.received, total ?? sink.received, force: true)
            continuation?.resume()
        }
    }
}

/// "Content-Range: bytes 100-199/1000".
struct ContentRange {
    let first: Int64
    let total: Int64?

    init?(_ response: HTTPURLResponse) {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let match = value.wholeMatch(of: /\s*bytes\s+(\d+)-(\d+)\/(\d+|\*)\s*/),
              let first = Int64(match.1) else { return nil }
        self.first = first
        total = Int64(match.3)
    }

    /// The total length in a 416 response's "Content-Range: bytes */1000".
    static func unsatisfiedTotal(_ response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let match = value.wholeMatch(of: /\s*bytes\s+\*\/(\d+)\s*/) else { return nil }
        return Int64(match.1)
    }
}

enum HTTPStatus {
    /// The error for a status that isn't a success: a rate limit when the server says so, else `.http`.
    static func error(_ response: HTTPURLResponse, url: URL) -> DownloadError {
        let status = response.statusCode
        if status == 403 || status == 429 {
            if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
                return .rateLimited(until: reset.map { Date(timeIntervalSince1970: $0) }, status: status)
            }
            if let until = response.value(forHTTPHeaderField: "Retry-After").flatMap({ retryAfter($0) }) {
                return .rateLimited(until: until, status: status)
            }
        }
        return .http(status: status, url: url)
    }

    /// Retry-After as seconds ("120") or as an HTTP date ("Wed, 21 Oct 2026 07:28:00 GMT").
    static func retryAfter(_ value: String, now: Date = .now) -> Date? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if let seconds = TimeInterval(text) { return now.addingTimeInterval(max(0, seconds)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    static func check(_ response: URLResponse, url: URL) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(url) }
        guard (200..<300).contains(http.statusCode) else { throw error(http, url: url) }
        return http
    }
}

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
    /// when it ends within `maxRetryAfter`.
    static func wait(before next: Int, after error: Error, policy: RetryPolicy, now: Date = .now) -> Duration? {
        if case DownloadError.rateLimited(let until, _) = error {
            guard let until else { return nil }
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
