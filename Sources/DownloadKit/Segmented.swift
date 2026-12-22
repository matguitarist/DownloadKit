import Foundation
import os

/// Downloads a file in parallel byte-range segments when the server supports `Accept-Ranges: bytes`
/// and the file is at least `threshold` bytes. Falls back cleanly to single-connection `Download.fetch`
/// whenever the server doesn't advertise byte ranges, rejects a range mid-transfer, or the file is small.
enum Segmented {
    /// Minimum file size worth opening multiple connections for (4 MB).
    static let defaultThreshold: Int64 = 4 << 20
    /// Upper bound on concurrent connections per file.
    static let maxConnections = 8

    /// Thrown when the server refuses ranges or the file changed mid-download; caller falls back to single stream.
    struct Fallback: Error {}

    /// Downloads `url` into `part` using `connections` parallel byte ranges, returning the first segment's
    /// HTTP response, or `nil` when single-connection download should be used instead.
    static func fetch(_ url: URL, into part: URL, expected: String?, options: DownloadOptions,
                      progress: (@Sendable (DownloadProgress) -> Void)?,
                      threshold: Int64 = defaultThreshold) async throws -> HTTPURLResponse? {
        let count = min(max(options.connections, 1), maxConnections)
        guard count > 1 else { return nil }
        // If a kept single-stream part file already exists, let normal fetch resume it.
        if options.keepsPartialFile, FileManager.default.fileExists(atPath: part.path(percentEncoded: false)) {
            return nil
        }
        guard let head = await Download.head(of: url, options: options) else { return nil }
        let acceptRanges = head.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
        guard acceptRanges.contains("bytes"), let total = Download.contentLength(from: head), total >= threshold else { return nil }

        let validator = Download.strongValidator(head)
        let segmentURL = head.url ?? url
        let segmentOptions: DownloadOptions = {
            var copy = options
            if !Redirects.sameOrigin(url, segmentURL) {
                copy.headers = options.headers.filter { $0.key.lowercased() != "authorization" }
            }
            return copy
        }()
        let ranges = split(total: total, into: count)
        guard ranges.count > 1 else { return nil }

        let fileManager = FileManager.default
        try? fileManager.removeItem(at: part)
        guard fileManager.createFile(atPath: part.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: part])
        }
        let handle = try FileHandle(forUpdating: part)
        let fd = handle.fileDescriptor
        guard ftruncate(fd, total) == 0 else {
            let err = errno
            try? handle.close()
            try? fileManager.removeItem(at: part)
            if err == ENOSPC || err == EDQUOT {
                throw CocoaError(.fileWriteOutOfSpace, userInfo: [NSURLErrorKey: part])
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        let reporter = progress.map(Reporter.init)
        reporter?.report(0, total, force: true)
        let counter = OSAllocatedUnfairLock<Int64>(initialState: 0)
        let firstResponse = OSAllocatedUnfairLock<HTTPURLResponse?>(initialState: nil)

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        let response = try await downloadSegment(
                            url: segmentURL, fd: fd, start: range.start, end: range.end, total: total,
                            validator: validator, options: segmentOptions, counter: counter, reporter: reporter)
                        if index == 0 { firstResponse.withLock { $0 = response } }
                    }
                }
                try await group.waitForAll()
            }
        } catch is Fallback {
            try? handle.close()
            try? fileManager.removeItem(at: part)
            return nil
        } catch {
            try? handle.close()
            try? fileManager.removeItem(at: part)
            throw error
        }

        try? handle.close()
        if let expected {
            let actual = try await SHA256Hex.ofFileOffPool(part)
            guard actual == expected else {
                try? fileManager.removeItem(at: part)
                throw DownloadError.checksumMismatch(expected: expected, actual: actual)
            }
        }
        reporter?.report(total, total, force: true)
        return firstResponse.withLock { $0 } ?? head
    }

    /// Splits `0..<total` into `count` contiguous inclusive byte ranges.
    static func split(total: Int64, into count: Int) -> [(start: Int64, end: Int64)] {
        let n = min(Int64(max(1, count)), total)
        guard n > 1 else { return total > 0 ? [(Int64(0), total - 1)] : [] }
        let base = total / n
        let extra = total % n
        var ranges: [(Int64, Int64)] = []
        ranges.reserveCapacity(Int(n))
        var cursor: Int64 = 0
        for i in 0..<n {
            let length = base + (i < extra ? 1 : 0)
            ranges.append((cursor, cursor + length - 1))
            cursor += length
        }
        return ranges
    }

    private static func downloadSegment(
        url: URL, fd: Int32, start: Int64, end: Int64, total: Int64, validator: String?,
        options: DownloadOptions, counter: OSAllocatedUnfairLock<Int64>, reporter: Reporter?
    ) async throws -> HTTPURLResponse {
        let segmentLength = end - start + 1
        let written = OSAllocatedUnfairLock<Int64>(initialState: 0)
        var lastResponse: HTTPURLResponse?
        try await Retrying.run(options.retry) {
            let done = written.withLock { $0 }
            guard done < segmentLength else { return }
            let offset = start + done
            var request = options.fileRequest(url)
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
            let transfer = SegmentTransfer(
                fd: fd, start: offset, expectedLength: segmentLength - done, total: total,
                written: written, counter: counter, reporter: reporter)
            try await transfer.run(request, session: options.session)
            lastResponse = transfer.response
        }
        guard let lastResponse else { throw DownloadError.badResponse(url) }
        return lastResponse
    }
}

/// One segment's URLSessionDataTask delegate writing directly to its byte offset via `pwrite`.
private final class SegmentTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let fd: Int32
    private let start: Int64
    private let expectedLength: Int64
    private let total: Int64
    private let written: OSAllocatedUnfairLock<Int64>
    private let counter: OSAllocatedUnfairLock<Int64>
    private let reporter: Reporter?

    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var receivedThisAttempt: Int64 = 0
    private(set) var response: HTTPURLResponse?

    init(fd: Int32, start: Int64, expectedLength: Int64, total: Int64,
         written: OSAllocatedUnfairLock<Int64>, counter: OSAllocatedUnfairLock<Int64>, reporter: Reporter?) {
        self.fd = fd
        self.start = start
        self.expectedLength = expectedLength
        self.total = total
        self.written = written
        self.counter = counter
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
            if http.statusCode == 206 {
                guard let range = ContentRange(http), range.first == start, range.total == total else {
                    throw Segmented.Fallback()
                }
                completionHandler(.allow)
                return
            }
            // File changed (If-Range rejected -> 200) or server doesn't honor ranges: fall back to single stream.
            if (200..<300).contains(http.statusCode) || http.statusCode == 416 {
                throw Segmented.Fallback()
            }
            throw HTTPStatus.error(http, url: url)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, !data.isEmpty else { return }
        let remaining = expectedLength - receivedThisAttempt
        guard remaining > 0 else { return }
        let count = min(Int64(data.count), remaining)
        let writeOffset = start + receivedThisAttempt
        do {
            try pwriteAll(fd: fd, data: data, count: Int(count), offset: writeOffset)
            receivedThisAttempt += count
            written.withLock { $0 += count }
            let aggregate = counter.withLock { current -> Int64 in
                current += count
                return current
            }
            reporter?.report(aggregate, total)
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
        } else if let error {
            continuation?.resume(throwing: error)
        } else if receivedThisAttempt < expectedLength {
            continuation?.resume(throwing: URLError(.networkConnectionLost))
        } else {
            continuation?.resume()
        }
    }

    private func pwriteAll(fd: Int32, data: Data, count: Int, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var done = 0
            while done < count {
                let n = pwrite(fd, base.advanced(by: done), count - done, offset + Int64(done))
                if n > 0 {
                    done += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }
}
