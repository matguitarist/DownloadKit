import CryptoKit
import Foundation

/// Downloads to files and into memory, with progress, retries, resume and a SHA-256 check.
///
/// Files stream to disk as they arrive, hashed on the way, into a hidden ".<name>.part" beside the destination;
/// the destination only appears once every byte is in and the hash matches. Nothing is held in memory but a chunk.
/// Every function here is safe to call from any thread, the main actor included: the work runs off it.
public enum Download {
    /// Downloads `url` to `destination` and returns it.
    ///
    /// - With `sha256`, a file already at `destination` with that hash is kept and nothing is downloaded, and a
    ///   download that doesn't match throws `DownloadError.checksumMismatch` and leaves `destination` as it was.
    /// - A dropped connection is tried again from the byte it stopped at (`options.retry`).
    /// - `progress` is called at most ten times a second from a background queue, and once at the end.
    @discardableResult
    public static func file(_ url: URL, to destination: URL, sha256: String? = nil, options: DownloadOptions = DownloadOptions(),
                            progress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws -> URL {
        let expected = try sha256.map(expectedHash)
        let fileManager = FileManager.default
        if let expected, fileManager.fileExists(atPath: destination.path(percentEncoded: false)),
           try await hashIfReadable(destination) == expected {
            let size = fileSize(destination)
            progress?(DownloadProgress(received: size, total: size))
            return destination
        }
        let folder = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let partName = options.keepsPartialFile
            ? ".\(destination.lastPathComponent).part"
            : ".\(destination.lastPathComponent).part-\(UUID().uuidString)"
        let part = folder.appending(path: partName)
        _ = try await fetch(url, into: part, expected: expected, options: options, progress: progress)
        do {
            try moveIntoPlace(part, at: destination)
        } catch {
            if !options.keepsPartialFile { try? fileManager.removeItem(at: part) }
            throw error
        }
        return destination
    }

    /// Downloads `url` into `folder` under the server's file name (Content-Disposition, else the URL's last
    /// part), so an archive keeps its extension. With `options.prefersSuggestedFilename`, URLSession's suggested
    /// name comes first (Content-Disposition, else the redirected URL's last part). Replaces a file of that name.
    /// Returns the file.
    ///
    /// With `sha256`, a file in `folder` under the URL's last part with that hash is kept and nothing is downloaded
    /// (a name only the server gives, from Content-Disposition or a redirect, isn't known without asking, so such a
    /// file downloads again). A download that doesn't match throws `DownloadError.checksumMismatch`.
    @discardableResult
    public static func file(_ url: URL, into folder: URL, sha256: String? = nil, options: DownloadOptions = DownloadOptions(),
                            progress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws -> URL {
        let expected = try sha256.map(expectedHash)
        if let expected, let name = urlFileName(url) {
            let candidate = folder.appending(path: name, directoryHint: .notDirectory)
            if isRegularFile(candidate), try await hashIfReadable(candidate) == expected {
                let size = fileSize(candidate)
                progress?(DownloadProgress(received: size, total: size))
                return candidate
            }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = SHA256Hex.of(Data(url.absoluteString.utf8)).prefix(16)
        let partName = options.keepsPartialFile
            ? ".download-\(key).part"
            : ".download-\(key).part-\(UUID().uuidString)"
        let part = folder.appending(path: partName)
        let response = try await fetch(url, into: part, expected: expected, options: options, progress: progress)
        let destination = folder.appending(path: fileName(response, url: url, prefersSuggested: options.prefersSuggestedFilename))
        do {
            try moveIntoPlace(part, at: destination)
        } catch {
            if !options.keepsPartialFile { try? FileManager.default.removeItem(at: part) }
            throw error
        }
        return destination
    }

    /// A new empty folder in the temporary folder ("<prefix>-<UUID>"), for a download the app unpacks then deletes.
    public static func temporaryFolder(prefix: String = "download") throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Downloads `length` bytes of `url` from `offset` and appends them to `file` (made when missing). A stopped
    /// range picks up where it stopped, and a complete one asks for nothing, even after a relaunch: each call records
    /// the range and where it starts on the file (an extended attribute). A different range appends after the
    /// bytes already there, so several ranges can go into one file. Bytes in a file with no record count as this
    /// range's.
    /// The server must send ranges (206); one that sends the whole file throws `DownloadError.rangesNotSupported`.
    /// `progress` gets the range's bytes on disk. Nothing is hashed: check what the bytes make, after.
    public static func range(_ url: URL, offset: Int64, length: Int64, appendingTo file: URL, options: DownloadOptions = DownloadOptions(),
                             progress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws {
        guard offset >= 0, length >= 0 else {
            throw DownloadError.invalidRange(offset: offset, length: length)
        }
        if length > 0 {
            let (_, overflow) = offset.addingReportingOverflow(length - 1)
            if overflow { throw DownloadError.invalidRange(offset: offset, length: length) }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let reporter = progress.map(Reporter.init)
        let sink = try await Sink.open(file, hashing: false)
        defer { sink.close() }
        sink.base = rangeBase(of: sink, url: url, offset: offset, length: length)
        reporter?.report(sink.received, length, force: true)
        guard sink.received < length else { return }
        let lastByte = offset + (length - 1)
        try await Retrying.run(options.retry) {
            guard sink.received < length else { return }
            var request = options.fileRequest(url)
            let start = offset + sink.received
            request.setValue("bytes=\(start)-\(lastByte)", forHTTPHeaderField: "Range")
            try await Transfer(sink: sink, mode: .range(start: start, length: length), reporter: reporter).run(request, session: options.session)
        }
    }

    static let rangeAttribute = "com.matguitarist.DownloadKit.range"

    /// Where this range's bytes start in `sink`'s file, recorded on the file ("<offset> <length> <base> <url hash>")
    /// so a call after a stop or a relaunch finds them. The same range again resumes from its recorded start; any
    /// other range starts at the file's end, after what earlier ranges wrote. A file no range was recorded on
    /// counts all its bytes as this range's, like a part file from before the record.
    static func rangeBase(of sink: Sink, url: URL, offset: Int64, length: Int64) -> Int64 {
        let key = "\(offset) \(length)"
        let urlHash = String(SHA256Hex.of(Data(url.absoluteString.utf8)).prefix(16))
        let record = sink.attribute(rangeAttribute)
        let base: Int64
        if let record {
            let fields = record.split(separator: " ")
            if fields.count == 4, "\(fields[0]) \(fields[1])" == key, fields[3] == urlHash, let recorded = Int64(fields[2]),
               recorded <= sink.written {
                base = recorded
            } else {
                base = sink.written
            }
        } else {
            base = 0
        }
        sink.setAttribute(rangeAttribute, "\(key) \(base) \(urlHash)")
        return base
    }

    /// The body of `url`, for small things: an API answer, a checksums file. Retried like a download.
    /// Pass `maxBytes` to cap memory usage and throw `DownloadError.responseTooLarge` if the server sends more.
    public static func data(from url: URL, maxBytes: Int? = nil, options: DownloadOptions = DownloadOptions()) async throws -> Data {
        try await data(for: options.request(url), maxBytes: maxBytes, options: options)
    }

    /// Fetches `url` conditionally with `If-None-Match` (`etag`) and/or `If-Modified-Since` (`lastModified`).
    /// Returns `.notModified` on HTTP 304, or `.modified(data, etag:lastModified:)` on 2xx. Retried like `data`.
    public static func dataIfModified(
        from url: URL,
        etag: String? = nil,
        lastModified: String? = nil,
        maxBytes: Int? = nil,
        options: DownloadOptions = DownloadOptions()
    ) async throws -> ConditionalResponse {
        var request = options.request(url)
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified, !lastModified.isEmpty { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        return try await dataIfModified(for: request, maxBytes: maxBytes, options: options)
    }

    static func dataIfModified(for request: URLRequest, maxBytes: Int? = nil,
                               options: DownloadOptions) async throws -> ConditionalResponse {
        let (data, http) = try await Retrying.run(options.retry) {
            try await DataTransfer(maxBytes: maxBytes, allowNotModified: true).run(request, session: options.session)
        }
        if http.statusCode == 304 { return .notModified }
        return .modified(data, etag: http.value(forHTTPHeaderField: "ETag"),
                         lastModified: http.value(forHTTPHeaderField: "Last-Modified"))
    }

    static func data(for request: URLRequest, maxBytes: Int? = nil, options: DownloadOptions) async throws -> Data {
        try await dataWithResponse(for: request, maxBytes: maxBytes, options: options).0
    }

    static func dataWithResponse(for request: URLRequest, maxBytes: Int? = nil,
                                 options: DownloadOptions) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(filePath: "/")
        return try await Retrying.run(options.retry) {
            if let maxBytes {
                return try await DataTransfer(maxBytes: maxBytes).run(request, session: options.session)
            }
            let (data, response) = try await options.session.data(for: request, delegate: RedirectGuard())
            let http = try HTTPStatus.check(response, url: url)
            return (data, http)
        }
    }

    /// What identifies the file now at `url`, from a HEAD request: its ETag and Last-Modified, joined by a
    /// space. Tells a new build behind a fixed link. Retried like a download (`options.retry`). Nil when the server
    /// says neither or can't be reached.
    public static func stamp(of url: URL, options: DownloadOptions = DownloadOptions()) async -> String? {
        guard let http = await head(of: url, options: options) else { return nil }
        let parts = [http.value(forHTTPHeaderField: "ETag"), http.value(forHTTPHeaderField: "Last-Modified")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The file's size in bytes from a HEAD request, or nil when the server didn't say or can't be reached.
    /// Retried like a download (`options.retry`).
    public static func contentLength(of url: URL, options: DownloadOptions = DownloadOptions()) async -> Int64? {
        guard let http = await head(of: url, options: options) else { return nil }
        return contentLength(from: http)
    }

    static func contentLength(from http: HTTPURLResponse) -> Int64? {
        if let header = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespaces),
           let value = Int64(header), value >= 0 {
            return value
        }
        return http.expectedContentLength >= 0 ? http.expectedContentLength : nil
    }

    /// Sends a HEAD request through `Retrying.run` and `RedirectGuard`; nil when unreachable or non-2xx.
    static func head(of url: URL, options: DownloadOptions) async -> HTTPURLResponse? {
        var request = options.fileRequest(url)
        request.httpMethod = "HEAD"
        return try? await Retrying.run(options.retry) {
            let (_, response) = try await options.session.data(for: request, delegate: RedirectGuard())
            return try HTTPStatus.check(response, url: url)
        }
    }

    // MARK: Inside

    /// Streams `url` into `part` with retries and resume (or parallel segments when `options.connections > 1`),
    /// then checks the hash. Returns the last response.
    static func fetch(_ url: URL, into part: URL, expected: String?, options: DownloadOptions,
                      progress: (@Sendable (DownloadProgress) -> Void)?,
                      segmentedThreshold: Int64 = Segmented.defaultThreshold) async throws -> HTTPURLResponse {
        if let response = try await Segmented.fetch(url, into: part, expected: expected, options: options,
                                                    progress: progress, threshold: segmentedThreshold) {
            return response
        }
        let fileManager = FileManager.default
        if !options.keepsPartialFile { try? fileManager.removeItem(at: part) }
        let reporter = progress.map(Reporter.init)
        let sink = try await Sink.open(part, hashing: true)
        let response: HTTPURLResponse
        do {
            response = try await Retrying.run(options.retry) {
                try await restartingOnce(url, sink: sink) {
                    try await attempt(url, sink: sink, options: options, reporter: reporter)
                }
            }
        } catch {
            sink.close()
            if !options.keepsPartialFile { try? fileManager.removeItem(at: part) }
            throw error
        }
        let actual = sink.digest() ?? ""
        sink.setValidator(nil)
        sink.close()
        if let expected, actual != expected {
            try? fileManager.removeItem(at: part)
            throw DownloadError.checksumMismatch(expected: expected, actual: actual)
        }
        return response
    }

    /// Runs `body`; when the server can't continue from the part file (`Transfer.Restart`), empties it and runs
    /// `body` once more from zero. A second Restart is the server's fault and comes out as `.badResponse`, never
    /// as the internal error.
    static func restartingOnce<T>(_ url: URL, sink: Sink, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch is Transfer.Restart {
            try sink.reset()
            do {
                return try await body()
            } catch is Transfer.Restart {
                throw DownloadError.badResponse(url)
            }
        }
    }

    private static func attempt(_ url: URL, sink: Sink, options: DownloadOptions,
                                reporter: Reporter?) async throws -> HTTPURLResponse {
        var request = options.fileRequest(url)
        let resumingAt: Int64? = sink.written > 0 ? sink.written : nil
        if let resumingAt {
            request.setValue("bytes=\(resumingAt)-", forHTTPHeaderField: "Range")
            // Only the same file continues; a changed one comes back whole (200) and starts over. The validator is
            // the one recorded on the part file, so this holds for a part file kept from an earlier launch too.
            if let validator = sink.validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        let transfer = Transfer(sink: sink, mode: .whole(resumingAt: resumingAt), reporter: reporter)
        try await transfer.run(request, session: options.session)
        guard let response = transfer.response else { throw DownloadError.badResponse(url) }
        return response
    }

    /// A strong ETag, else Last-Modified: what If-Range accepts.
    static func strongValidator(_ response: HTTPURLResponse) -> String? {
        if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.hasPrefix("W/") { return etag }
        return response.value(forHTTPHeaderField: "Last-Modified")
    }

    /// The hash of a file already there, off the cooperative pool; nil when it can't be read. Cancellation throws.
    static func hashIfReadable(_ url: URL) async throws -> String? {
        do {
            return try await SHA256Hex.ofFileOffPool(url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    static func expectedHash(_ text: String) throws -> String {
        guard let hash = SHA256Hex.normalized(text) else { throw DownloadError.invalidChecksum(text) }
        return hash
    }

    static func fileName(_ response: HTTPURLResponse, url: URL, prefersSuggested: Bool = false) -> String {
        let candidates = prefersSuggested
            ? [response.suggestedFilename, url.lastPathComponent.removingPercentEncoding]
            : [contentDispositionName(response), url.lastPathComponent.removingPercentEncoding, response.suggestedFilename]
        for case let name? in candidates {
            if let clean = cleanName(name) { return clean }
        }
        return "download"
    }

    /// The file name `url` gives by itself (its last part), as `fileName` would clean it; nil when it gives none.
    static func urlFileName(_ url: URL) -> String? {
        url.lastPathComponent.removingPercentEncoding.flatMap(cleanName)
    }

    /// `name`'s last part, with NUL bytes and leading dots removed, trimmed; nil when nothing usable is left.
    static func cleanName(_ name: String) -> String? {
        let noNul = name.replacingOccurrences(of: "\0", with: "")
        var clean = (noNul as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = clean.first, first == "." || first.isWhitespace {
            clean.removeFirst()
        }
        clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty || clean == "/" ? nil : clean
    }

    static func isRegularFile(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isFolder) && !isFolder.boolValue
    }

    private static func contentDispositionName(_ response: HTTPURLResponse) -> String? {
        guard response.value(forHTTPHeaderField: "Content-Disposition") != nil else { return nil }
        return response.suggestedFilename
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func moveIntoPlace(_ part: URL, at destination: URL) throws {
        let fileManager = FileManager.default
        let partPath = part.path(percentEncoded: false)
        let destPath = destination.path(percentEncoded: false)
        var st = stat()
        if lstat(destPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            // Broken or valid symlink: replace the link itself (fileExists returns false for broken symlinks).
            if rename(partPath, destPath) == 0 { return }
            try fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: part, to: destination)
            return
        }
        // Atomic rename replaces an existing regular file or creates a new one without TOCTOU races across
        // concurrent downloads to the same destination, while refusing to overwrite a directory (EISDIR).
        if rename(partPath, destPath) == 0 { return }
        let err = errno
        if err == EXDEV {
            if fileManager.fileExists(atPath: destPath) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: part)
            } else {
                try fileManager.moveItem(at: part, to: destination)
            }
            return
        }
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
    }
}
