import Foundation
import os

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
            switch mode {
            case .range(_, let length):
                let remaining = length - sink.received
                guard remaining > 0 else {
                    alreadyComplete = true
                    dataTask.cancel()
                    return
                }
                if Int64(data.count) > remaining {
                    try sink.write(data.prefix(Int(remaining)))
                    reporter?.report(sink.received, total)
                    alreadyComplete = true
                    dataTask.cancel()
                } else {
                    try sink.write(data)
                    reporter?.report(sink.received, total)
                }
            case .whole:
                try sink.write(data)
                reporter?.report(sink.received, total)
            }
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

/// Streams a memory-bound response (`Download.data` with `maxBytes` or `Download.dataIfModified`) so an
/// unexpectedly large payload is cancelled before allocating more than `maxBytes` bytes.
final class DataTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int?
    private let allowNotModified: Bool
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var response: HTTPURLResponse?
    private var buffer = Data()
    private var failure: Error?
    private var notModified = false

    init(maxBytes: Int?, allowNotModified: Bool = false) {
        self.maxBytes = maxBytes
        self.allowNotModified = allowNotModified
    }

    func run(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(filePath: "/")
        if let maxBytes, maxBytes < 0 {
            throw DownloadError.responseTooLarge(limit: maxBytes, url: url)
        }
        let handle = TaskHandle()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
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
            if allowNotModified && http.statusCode == 304 {
                notModified = true
                completionHandler(.allow)
                return
            }
            _ = try HTTPStatus.check(http, url: url)
            if let maxBytes {
                if let expected = Download.contentLength(from: http), expected > Int64(maxBytes) {
                    throw DownloadError.responseTooLarge(limit: maxBytes, url: url)
                }
                if http.expectedContentLength > 0, http.expectedContentLength <= Int64(maxBytes) {
                    buffer.reserveCapacity(Int(http.expectedContentLength))
                }
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, !notModified else { return }
        if let maxBytes, data.count > maxBytes - buffer.count {
            let url = dataTask.originalRequest?.url ?? response?.url ?? URL(filePath: "/")
            buffer.removeAll(keepingCapacity: false)
            failure = DownloadError.responseTooLarge(limit: maxBytes, url: url)
            dataTask.cancel()
            return
        }
        buffer.append(data)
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
        } else if let error {
            continuation?.resume(throwing: error)
        } else if let response {
            continuation?.resume(returning: (notModified ? Data() : buffer, response))
        } else {
            let url = task.originalRequest?.url ?? URL(filePath: "/")
            continuation?.resume(throwing: DownloadError.badResponse(url))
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
