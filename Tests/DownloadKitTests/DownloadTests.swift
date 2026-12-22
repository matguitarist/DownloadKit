import Foundation
import Testing
@testable import DownloadKit

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
private func parts(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).filter { $0.contains(".part") }
}

@Test func downloadsAFileWithProgressAndLeavesNoPartFile() async throws {
    let body = Samples.bytes(300_000)
    let (_, options) = Stub.server(Stub.serving(body))
    let destination = Samples.folder().appending(path: "new/folder/game.zip")
    let reports = Samples.Reports()
    let file = try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options) { reports.add($0) }
    #expect(file == destination)
    #expect(try Data(contentsOf: file) == body)
    #expect(parts(in: destination.deletingLastPathComponent()).isEmpty)
    let all = reports.all
    #expect(all.last == DownloadProgress(received: 300_000, total: 300_000))
    #expect(all.last?.fraction == 1)
    #expect(zip(all, all.dropFirst()).allSatisfy { $0.received <= $1.received })
}

@Test func takesTheHashInAnyCaseOrWithGitHubsPrefix() async throws {
    let body = Samples.bytes(5000)
    let (_, options) = Stub.server(Stub.serving(body))
    let folder = Samples.folder()
    try await Download.file(Samples.url, to: folder.appending(path: "a"), sha256: SHA256Hex.of(body).uppercased(), options: options)
    try await Download.file(Samples.url, to: folder.appending(path: "b"), sha256: "sha256:" + SHA256Hex.of(body), options: options)
    await #expect(throws: DownloadError.invalidChecksum("abc")) {
        try await Download.file(Samples.url, to: folder.appending(path: "c"), sha256: "abc", options: options)
    }
    #expect(!exists(folder.appending(path: "c")))
}

@Test func aMismatchKeepsNothingAndLeavesTheOldFileAlone() async throws {
    let (_, options) = Stub.server(Stub.serving(Samples.bytes(10_000)))
    let folder = Samples.folder()
    let destination = folder.appending(path: "runtime.tar.bz2")
    try Data("older".utf8).write(to: destination)
    let wrong = String(repeating: "0", count: 64)
    await #expect(throws: DownloadError.checksumMismatch(expected: wrong, actual: SHA256Hex.of(Samples.bytes(10_000)))) {
        try await Download.file(Samples.url, to: destination, sha256: wrong, options: options)
    }
    #expect(try Data(contentsOf: destination) == Data("older".utf8))
    #expect(parts(in: folder).isEmpty)
}

@Test func aFileAlreadyThereWithTheRightHashIsNotDownloadedAgain() async throws {
    let body = Samples.bytes(2000)
    let (id, options) = Stub.server(Stub.serving(body))
    let destination = Samples.folder().appending(path: "game.zip")
    try body.write(to: destination)
    let reports = Samples.Reports()
    try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options) { reports.add($0) }
    #expect(Stub.requests(id).isEmpty)
    #expect(reports.all == [DownloadProgress(received: 2000, total: 2000)])
}

@Test func withoutAHashAFileAlreadyThereIsReplaced() async throws {
    let body = Samples.bytes(2000)
    let (id, options) = Stub.server(Stub.serving(body))
    let destination = Samples.folder().appending(path: "game.zip")
    try Data("stale".utf8).write(to: destination)
    try await Download.file(Samples.url, to: destination, options: options)
    #expect(Stub.requests(id).count == 1)
    #expect(try Data(contentsOf: destination) == body)
}

@Test func aMissingFileFailsAtOnce() async throws {
    let (id, options) = Stub.server { _, _ in Stub.Reply(status: 404) }
    let folder = Samples.folder()
    await #expect(throws: DownloadError.http(status: 404, url: Samples.url)) {
        try await Download.file(Samples.url, to: folder.appending(path: "x.zip"), options: options)
    }
    #expect(Stub.requests(id).count == 1)
    #expect(parts(in: folder).isEmpty)
}

@Test func aServerErrorIsTriedAgain() async throws {
    let body = Samples.bytes(1000)
    let serve = Stub.serving(body)
    let (id, options) = Stub.server { request, index in index == 0 ? Stub.Reply(status: 503) : serve(request, index) }
    let file = try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), options: options)
    #expect(try Data(contentsOf: file) == body)
    #expect(Stub.requests(id).count == 2)
}

@Test func retriesStopAtTheirLimit() async throws {
    let (id, options) = Stub.server(retry: RetryPolicy(attempts: 2, delay: .zero)) { _, _ in Stub.Reply(status: 500) }
    await #expect(throws: DownloadError.http(status: 500, url: Samples.url)) {
        try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), options: options)
    }
    #expect(Stub.requests(id).count == 2)
}

@Test func aDroppedConnectionResumesWhereItStopped() async throws {
    let body = Samples.bytes(100_000)
    let (id, options) = Stub.server(Stub.serving(body, dropFirstAfter: 40_960))
    let file = try await Download.file(Samples.url, to: Samples.folder().appending(path: "big.zip"), sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: file) == body)
    let requests = Stub.requests(id)
    #expect(requests.count == 2)
    #expect(requests[1].value(forHTTPHeaderField: "Range") == "bytes=40960-")
    #expect(requests[1].value(forHTTPHeaderField: "If-Range") == "\"v1\"")
}

@Test func aServerWithoutRangesStartsOver() async throws {
    let body = Samples.bytes(50_000)
    let (id, options) = Stub.server(Stub.serving(body, dropFirstAfter: 8192, ranges: false))
    let file = try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: file) == body)
    #expect(Stub.requests(id).count == 2)
}

@Test func aRangeFromTheWrongByteStartsOver() async throws {
    let body = Samples.bytes(30_000)
    let serve = Stub.serving(body, dropFirstAfter: 8192)
    let (id, options) = Stub.server { request, index in
        guard index == 1 else { return serve(request, index) }
        // Answers a resume with the wrong bytes: the download must start again from zero.
        return Stub.Reply(status: 206, headers: ["Content-Range": "bytes 0-29999/30000"], body: body)
    }
    let file = try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: file) == body)
    let requests = Stub.requests(id)
    #expect(requests.count == 3)
    #expect(requests[2].value(forHTTPHeaderField: "Range") == nil)
}

@Test func aConnectionClosedEarlyCountsAsDropped() async throws {
    let body = Samples.bytes(20_000)
    let serve = Stub.serving(body)
    let (id, options) = Stub.server { request, index in
        guard index == 0 else { return serve(request, index) }
        // Says 20 000 bytes, sends 5000, then ends as if all was well.
        return Stub.Reply(status: 200, headers: ["Content-Length": "20000", "ETag": "\"v1\""], body: body.prefix(5000), noLength: true)
    }
    let file = try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: file) == body)
    #expect(Stub.requests(id).count == 2)
}

@Test func cancellingStopsAndRemovesThePartFile() async throws {
    let (_, options) = Stub.server { _, _ in Stub.Reply(body: Samples.bytes(50_000), hangs: true) }
    let folder = Samples.folder()
    let started = AsyncStream.makeStream(of: Void.self)
    let task = Task {
        try await Download.file(Samples.url, to: folder.appending(path: "x.zip"), options: options) { progress in
            if progress.received > 0 { started.continuation.yield() }
        }
    }
    for await _ in started.stream { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(parts(in: folder).isEmpty)
    #expect(!exists(folder.appending(path: "x.zip")))
}

@Test func aKeptPartialFileIsPickedUpNextTime() async throws {
    let body = Samples.bytes(60_000)
    let serve = Stub.serving(body)
    var (id, options) = Stub.server { request, index in
        index == 0 ? Stub.Reply(body: body, hangs: true) : serve(request, index)
    }
    options.keepsPartialFile = true
    let folder = Samples.folder()
    let destination = folder.appending(path: "x.zip")
    let started = AsyncStream.makeStream(of: Void.self)
    let task = Task {
        try await Download.file(Samples.url, to: destination, options: options) { progress in
            if progress.received > 0 { started.continuation.yield() }
        }
    }
    for await _ in started.stream { break }
    task.cancel()
    _ = try? await task.value
    #expect(parts(in: folder) == [".x.zip.part"])

    try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: destination) == body)
    #expect(Stub.requests(id)[1].value(forHTTPHeaderField: "Range") == "bytes=4096-")
    #expect(parts(in: folder).isEmpty)
}

@Test func aKeptPartialFileOfAChangedFileStartsOverNextLaunch() async throws {
    let old = Samples.bytes(60_000)
    let new = Data(Samples.bytes(70_000).reversed())
    let folder = Samples.folder()
    let destination = folder.appending(path: "x.zip")

    // First launch: version 1 starts, then the app quits.
    var (_, first) = Stub.server { _, _ in Stub.Reply(headers: ["ETag": "\"v1\""], body: old, hangs: true) }
    first.keepsPartialFile = true
    let started = AsyncStream.makeStream(of: Void.self)
    let task = Task {
        try await Download.file(Samples.url, to: destination, options: first) { progress in
            if progress.received > 0 { started.continuation.yield() }
        }
    }
    for await _ in started.stream { break }
    task.cancel()
    _ = try? await task.value
    #expect(parts(in: folder) == [".x.zip.part"])

    // Next launch, a new session: the server now has version 2 and honors If-Range like a real one.
    var (id, second) = Stub.server { request, _ in
        let range = request.value(forHTTPHeaderField: "Range")
        let ifRange = request.value(forHTTPHeaderField: "If-Range")
        if let range, ifRange == nil || ifRange == "\"v2\"", let match = range.wholeMatch(of: /bytes=(\d+)-/), let first = Int(match.1) {
            return Stub.Reply(status: 206, headers: ["ETag": "\"v2\"", "Content-Range": "bytes \(first)-\(new.count - 1)/\(new.count)"],
                              body: new.subdata(in: first..<new.count))
        }
        return Stub.Reply(headers: ["ETag": "\"v2\""], body: new)
    }
    second.keepsPartialFile = true
    try await Download.file(Samples.url, to: destination, options: second)
    #expect(try Data(contentsOf: destination) == new)
    let request = try #require(Stub.requests(id).first)
    #expect(request.value(forHTTPHeaderField: "Range") == "bytes=4096-")
    #expect(request.value(forHTTPHeaderField: "If-Range") == "\"v1\"")
    #expect(parts(in: folder).isEmpty)
    // The finished file carries no bookkeeping.
    #expect(getxattr(destination.path(percentEncoded: false), Sink.validatorAttribute, nil, 0, 0, 0) == -1)
}

@Test func aCancelledTaskNeverStarts() async throws {
    let (id, options) = Stub.server(Stub.serving(Samples.bytes(100)))
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), options: options)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(Stub.requests(id).count <= 1)
}

@Test func aCancelledTaskLeavesAFileAlreadyThereAlone() async throws {
    let body = Samples.bytes(3_500_000)
    let (id, options) = Stub.server(Stub.serving(body))
    let destination = Samples.folder().appending(path: "big.zip")
    try body.write(to: destination)
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(Stub.requests(id).isEmpty)
    #expect(try Data(contentsOf: destination) == body)
}

@Test func aBigKeptPartialFileIsHashedWholeBeforeItResumes() async throws {
    let body = Samples.bytes(3_000_000)
    let (id, options) = Stub.server(Stub.serving(body))
    var keeping = options
    keeping.keepsPartialFile = true
    let folder = Samples.folder()
    let destination = folder.appending(path: "x.zip")
    try body.prefix(2_500_000).write(to: folder.appending(path: ".x.zip.part"))
    try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: keeping)
    #expect(try Data(contentsOf: destination) == body)
    #expect(Stub.requests(id).first?.value(forHTTPHeaderField: "Range") == "bytes=2500000-")
}

@Test func intoAFolderKeepsTheServersName() async throws {
    let body = Samples.bytes(3000)
    let (_, options) = Stub.server { _, _ in
        Stub.Reply(headers: ["Content-Disposition": "attachment; filename=\"SMAPI-4.1.0-installer.zip\""], body: body)
    }
    let folder = try Download.temporaryFolder(prefix: "DownloadKitTests")
    let file = try await Download.file(URL(string: "https://cdn.example.com/dl?id=7")!, into: folder, options: options)
    #expect(file == folder.appending(path: "SMAPI-4.1.0-installer.zip"))
    #expect(try Data(contentsOf: file) == body)

    let (_, plain) = Stub.server(Stub.serving(body))
    let named = try await Download.file(URL(string: "https://example.com/files/My%20Mod.7z")!, into: folder, options: plain)
    #expect(named.lastPathComponent == "My Mod.7z")
    #expect(parts(in: folder).isEmpty)
}

@Test func intoAFolderKeepsAFileAlreadyThereWithTheRightHash() async throws {
    let body = Samples.bytes(2000)
    let (id, options) = Stub.server(Stub.serving(body))
    let folder = Samples.folder()
    let url = URL(string: "https://example.com/files/My%20Mod.7z")!
    try body.write(to: folder.appending(path: "My Mod.7z"))
    let reports = Samples.Reports()
    let file = try await Download.file(url, into: folder, sha256: SHA256Hex.of(body), options: options) { reports.add($0) }
    #expect(file == folder.appending(path: "My Mod.7z"))
    #expect(Stub.requests(id).isEmpty)
    #expect(reports.all == [DownloadProgress(received: 2000, total: 2000)])

    // A stale file under that name, or no hash to check, downloads again.
    try Data("stale".utf8).write(to: file)
    try await Download.file(url, into: folder, sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: file) == body)
    try await Download.file(url, into: folder, options: options)
    #expect(Stub.requests(id).count == 2)
    // A folder under that name is never taken for the file.
    let (dirID, dirOptions) = Stub.server(Stub.serving(body))
    let other = Samples.folder()
    try FileManager.default.createDirectory(at: other.appending(path: "x.zip"), withIntermediateDirectories: true)
    _ = try? await Download.file(URL(string: "https://example.com/x.zip")!, into: other, sha256: SHA256Hex.of(body), options: dirOptions)
    #expect(Stub.requests(dirID).count == 1)
    #expect(parts(in: folder).isEmpty)
}

@Test func theUserAgentNamesTheAppAndNoPerson() async throws {
    let (id, options) = Stub.server(Stub.serving(Data("ok".utf8)))
    _ = try await Download.data(from: Samples.url, options: options)
    let agent = try #require(Stub.requests(id).first?.value(forHTTPHeaderField: "User-Agent"))
    #expect(agent == DownloadOptions.defaultUserAgent)
    #expect(agent.hasSuffix("DownloadKit"))
    #expect(!agent.contains(NSUserName()))

    var custom = options
    custom.userAgent = "Tadpole-macOS/1.0"
    _ = try await Download.data(from: Samples.url, options: custom)
    #expect(Stub.requests(id).last?.value(forHTTPHeaderField: "User-Agent") == "Tadpole-macOS/1.0")
}

@Test func dataReturnsTheBodyAndReadsRateLimits() async throws {
    let (_, options) = Stub.server(Stub.serving(Data("hello".utf8)))
    #expect(try await Download.data(from: Samples.url, options: options) == Data("hello".utf8))

    let (_, limited) = Stub.server { _, _ in
        Stub.Reply(status: 403, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000000"])
    }
    await #expect(throws: DownloadError.rateLimited(until: Date(timeIntervalSince1970: 1_800_000_000), status: 403)) {
        try await Download.data(from: Samples.url, options: limited)
    }
}

@Test func aStampIsTheETagAndDate() async throws {
    let (id, options) = Stub.server { _, _ in
        Stub.Reply(headers: ["ETag": "\"abc\"", "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT"])
    }
    #expect(await Download.stamp(of: Samples.url, options: options) == "\"abc\" Wed, 21 Oct 2026 07:28:00 GMT")
    #expect(Stub.requests(id).first?.httpMethod == "HEAD")
    let (_, none) = Stub.server { _, _ in Stub.Reply() }
    #expect(await Download.stamp(of: Samples.url, options: none) == nil)
    let (_, missing) = Stub.server { _, _ in Stub.Reply(status: 404, headers: ["ETag": "x"]) }
    #expect(await Download.stamp(of: Samples.url, options: missing) == nil)
}

@Test func aStampRidesOutABusyServerOrAWiFiDrop() async throws {
    let (id, options) = Stub.server { _, index in
        switch index {
        case 0: Stub.Reply(status: 503)
        case 1: Stub.Reply(fails: .notConnectedToInternet)
        default: Stub.Reply(headers: ["ETag": "\"abc\""])
        }
    }
    #expect(await Download.stamp(of: Samples.url, options: options) == "\"abc\"")
    #expect(Stub.requests(id).map(\.httpMethod) == ["HEAD", "HEAD", "HEAD"])
    // A missing file isn't asked again.
    let (missingID, missing) = Stub.server { _, _ in Stub.Reply(status: 404) }
    #expect(await Download.stamp(of: Samples.url, options: missing) == nil)
    #expect(Stub.requests(missingID).count == 1)
}

@Test func fileDownloadsAskForUncompressedBytesSoOffsetsMatch() async throws {
    let body = Samples.bytes(30_000)
    var (id, options) = Stub.server(Stub.serving(body, dropFirstAfter: 8192))
    options.headers["Accept-Encoding"] = "gzip, br"
    try await Download.file(Samples.url, to: Samples.folder().appending(path: "x"), options: options)
    try await Download.range(Samples.url, offset: 0, length: 100, appendingTo: Samples.folder().appending(path: "y"), options: options)
    let encodings = Stub.requests(id).map { $0.value(forHTTPHeaderField: "Accept-Encoding") }
    #expect(encodings == ["identity", "identity", "identity"])
    _ = try await Download.data(from: Samples.url, options: options)
    #expect(Stub.requests(id).last?.value(forHTTPHeaderField: "Accept-Encoding") == "gzip, br")
}

@Test func aServerThatCantContinueTwiceThrowsAnErrorAppsKnow() async throws {
    let url = Samples.url
    let sink = try Sink(file: Samples.folder().appending(path: "x.part"), hashing: true)
    defer { sink.close() }
    await #expect(throws: DownloadError.badResponse(url)) {
        try await Download.restartingOnce(url, sink: sink) { throw Transfer.Restart() }
    }
}

// MARK: Ranges

@Test func aRangeIsAppendedAndResumed() async throws {
    let body = Samples.bytes(80_000)
    let (id, options) = Stub.server(Stub.serving(body))
    let file = Samples.folder().appending(path: "entry.packed")
    try body.subdata(in: 1000..<6000).write(to: file)     // 5000 of the range's 20 000 bytes are already there
    let reports = Samples.Reports()
    try await Download.range(Samples.url, offset: 1000, length: 20_000, appendingTo: file, options: options) { reports.add($0) }
    #expect(try Data(contentsOf: file) == body.subdata(in: 1000..<21_000))
    #expect(Stub.requests(id).first?.value(forHTTPHeaderField: "Range") == "bytes=6000-20999")
    #expect(reports.all.first == DownloadProgress(received: 5000, total: 20_000))
    #expect(reports.all.last == DownloadProgress(received: 20_000, total: 20_000))

    try await Download.range(Samples.url, offset: 1000, length: 20_000, appendingTo: file, options: options)
    #expect(Stub.requests(id).count == 1)
}

@Test func aSecondRangeIsAppendedAfterTheFirst() async throws {
    let body = Samples.bytes(80_000)
    let serve = Stub.serving(body)
    let (id, options) = Stub.server { request, index in
        var reply = serve(request, index)
        if index == 1 { reply.dropAfter = 2048 }    // the second range drops once
        return reply
    }
    let file = Samples.folder().appending(path: "two.packed")
    try await Download.range(Samples.url, offset: 1000, length: 3000, appendingTo: file, options: options)
    let reports = Samples.Reports()
    try await Download.range(Samples.url, offset: 50_000, length: 5000, appendingTo: file, options: options) { reports.add($0) }
    #expect(try Data(contentsOf: file) == body.subdata(in: 1000..<4000) + body.subdata(in: 50_000..<55_000))
    let ranges = Stub.requests(id).map { $0.value(forHTTPHeaderField: "Range") }
    #expect(ranges == ["bytes=1000-3999", "bytes=50000-54999", "bytes=52048-54999"])
    #expect(reports.all.first == DownloadProgress(received: 0, total: 5000))
    #expect(reports.all.last == DownloadProgress(received: 5000, total: 5000))

    // Asking for the second range again finds it complete.
    try await Download.range(Samples.url, offset: 50_000, length: 5000, appendingTo: file, options: options)
    #expect(Stub.requests(id).count == 3)
}

@Test func aRangeNeedsAServerThatSendsRanges() async throws {
    let url = Samples.url
    let (_, options) = Stub.server(Stub.serving(Samples.bytes(1000), ranges: false))
    await #expect(throws: DownloadError.rangesNotSupported(url)) {
        try await Download.range(url, offset: 0, length: 100, appendingTo: Samples.folder().appending(path: "x"), options: options)
    }
}

@Test func aRangeSurvivesADropAndARedirect() async throws {
    let body = Samples.bytes(50_000)
    let node = URL(string: "https://node7.storage.example.org/items/game.zip")!
    let (id, options) = Stub.server { request, index in
        if request.url?.host == Samples.url.host { return Stub.Reply(redirect: node) }
        guard let range = request.value(forHTTPHeaderField: "Range"), let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
              let first = Int(match.1), let last = Int(match.2) else { return Stub.Reply(status: 200, body: body) }
        let slice = body.subdata(in: first..<(last + 1))
        return Stub.Reply(status: 206, headers: ["Content-Range": "bytes \(first)-\(last)/50000"], body: slice,
                          dropAfter: index == 1 ? 4096 : nil)
    }
    let file = Samples.folder().appending(path: "x")
    try await Download.range(Samples.url, offset: 10_000, length: 30_000, appendingTo: file, options: options)
    #expect(try Data(contentsOf: file) == body.subdata(in: 10_000..<40_000))
    let ranges = Stub.requests(id).map { $0.value(forHTTPHeaderField: "Range") }
    #expect(ranges == ["bytes=10000-39999", "bytes=10000-39999", "bytes=14096-39999", "bytes=14096-39999"])
}

@Test func retryWaitsDoubleUpToTheLimit() {
    let policy = RetryPolicy(attempts: 9, delay: .seconds(2), maxDelay: .seconds(30))
    #expect((1...6).map { policy.baseWait(after: $0) } == [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30)])
    #expect(RetryPolicy(attempts: 0).attempts == 1)

    // Randomized jitter stays within ±25% of baseWait (and never exceeds maxDelay) and varies across samples.
    var samples: Set<Duration> = []
    for _ in 0..<20 {
        let w = policy.wait(after: 2)    // base 4s -> [3s, 5s]
        #expect(w >= .seconds(3) && w <= .seconds(5))
        samples.insert(w)
        let capped = policy.wait(after: 6)    // base 30s -> [22.5s, 30s]
        #expect(capped >= .milliseconds(22_500) && capped <= .seconds(30))
    }
    #expect(samples.count > 1)
    #expect(RetryPolicy(attempts: 3, delay: .zero).wait(after: 1) == .zero)
}

@Test func progressKnowsWhenItCantTell() {
    #expect(DownloadProgress(received: 5, total: nil).fraction == nil)
    #expect(DownloadProgress(received: 0, total: 0).fraction == 1)
    #expect(DownloadProgress(received: 25, total: 100).fraction == 0.25)
}

// MARK: New safety, concurrency, conditional GET, and maxBytes tests

@Test func rangeCreatesParentDirectoryAndValidatesBounds() async throws {
    let body = Samples.bytes(4096)
    let (id, options) = Stub.server(Stub.serving(body))
    let nested = Samples.folder().appending(path: "deep/nested/range.bin")
    try await Download.range(Samples.url, offset: 100, length: 500, appendingTo: nested, options: options)
    #expect(try Data(contentsOf: nested) == body.subdata(in: 100..<600))

    // Zero length is a valid no-op without issuing a network request.
    let zeroFile = Samples.folder().appending(path: "empty/zero.bin")
    try await Download.range(Samples.url, offset: 0, length: 0, appendingTo: zeroFile, options: options)
    #expect(Stub.requests(id).count == 1)

    // Negative offset, negative length, and Int64 overflow are rejected before any request.
    await #expect(throws: DownloadError.invalidRange(offset: -1, length: 10)) {
        try await Download.range(Samples.url, offset: -1, length: 10, appendingTo: nested, options: options)
    }
    await #expect(throws: DownloadError.invalidRange(offset: 0, length: -5)) {
        try await Download.range(Samples.url, offset: 0, length: -5, appendingTo: nested, options: options)
    }
    await #expect(throws: DownloadError.invalidRange(offset: Int64.max - 5, length: 10)) {
        try await Download.range(Samples.url, offset: Int64.max - 5, length: 10, appendingTo: nested, options: options)
    }
    #expect(Stub.requests(id).count == 1)
}

@Test func rangeCapsOversized206ResponseToRequestedLength() async throws {
    let body = Samples.bytes(20_000)
    let (_, options) = Stub.server { _, _ in
        // Server ignores requested end byte and streams all 20,000 bytes on a 206.
        Stub.Reply(status: 206, headers: ["Content-Range": "bytes 0-19999/20000"], body: body)
    }
    let file = Samples.folder().appending(path: "capped.bin")
    // Request only 1000 bytes (smaller than one 4096-byte Stub chunk).
    try await Download.range(Samples.url, offset: 0, length: 1000, appendingTo: file, options: options)
    #expect(try Data(contentsOf: file) == body.prefix(1000))

    // Request 5000 bytes (spans multiple chunks, second chunk overflows).
    let file2 = Samples.folder().appending(path: "capped2.bin")
    try await Download.range(Samples.url, offset: 0, length: 5000, appendingTo: file2, options: options)
    #expect(try Data(contentsOf: file2) == body.prefix(5000))
}

@Test func concurrentDownloadsWithKeepsPartialFileFalseNeverClobber() async throws {
    let body = Samples.bytes(60_000)
    let expected = SHA256Hex.of(body)
    let (_, options) = Stub.server(Stub.serving(body))
    let folder = Samples.folder()
    let destination = folder.appending(path: "shared.zip")

    try await withThrowingTaskGroup(of: URL.self) { group in
        for _ in 0..<6 {
            group.addTask {
                try await Download.file(Samples.url, to: destination, options: options)
            }
        }
        for try await url in group {
            #expect(url == destination)
        }
    }
    #expect(try SHA256Hex.ofFile(destination) == expected)
    #expect(parts(in: folder).isEmpty)

    // Also test concurrent downloads via `into:` targeting the same folder and URL.
    let intoFolder = Samples.folder()
    try await withThrowingTaskGroup(of: URL.self) { group in
        for _ in 0..<6 {
            group.addTask {
                try await Download.file(Samples.url, into: intoFolder, options: options)
            }
        }
        for try await url in group {
            #expect(url == intoFolder.appending(path: "game-1.0.zip"))
        }
    }
    #expect(try SHA256Hex.ofFile(intoFolder.appending(path: "game-1.0.zip")) == expected)
    #expect(parts(in: intoFolder).isEmpty)
}

@Test func moveIntoPlaceReplacesBrokenSymlinkWithoutOrphaningPart() async throws {
    let body = Samples.bytes(4096)
    let (_, options) = Stub.server(Stub.serving(body))
    let folder = Samples.folder()
    let destination = folder.appending(path: "target.zip")
    let missing = folder.appending(path: "does-not-exist")
    try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: missing)

    // Sanity check: fileExists is false for a broken symlink, while lstat succeeds.
    #expect(!exists(destination))
    var st = stat()
    #expect(lstat(destination.path(percentEncoded: false), &st) == 0)

    let out = try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options)
    #expect(out == destination)
    #expect(try Data(contentsOf: destination) == body)
    #expect(parts(in: folder).isEmpty)
    #expect(lstat(destination.path(percentEncoded: false), &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG)
}

@Test func cleanNameStripsNulBytesAndLeadingDots() {
    #expect(Download.cleanName(".download-abc123.part") == "download-abc123.part")
    #expect(Download.cleanName("...hidden.zip") == "hidden.zip")
    #expect(Download.cleanName("../../.env") == "env")
    #expect(Download.cleanName("foo\0bar.zip") == "foobar.zip")
    #expect(Download.cleanName("\0") == nil)
    #expect(Download.cleanName("...") == nil)
    #expect(Download.cleanName(" . . ") == nil)
    #expect(Download.cleanName("SMAPI-4.1.0-installer.zip") == "SMAPI-4.1.0-installer.zip")
}

@Test func dataIfModifiedHandles304And200() async throws {
    let body = Data("{\"ok\":true}".utf8)
    let (id, options) = Stub.server { request, _ in
        if request.value(forHTTPHeaderField: "If-None-Match") == "\"etag-1\"" {
            return Stub.Reply(status: 304, headers: ["ETag": "\"etag-1\"", "Content-Length": "999999"])
        }
        return Stub.Reply(status: 200, headers: [
            "ETag": "\"etag-2\"",
            "Last-Modified": "Wed, 21 Oct 2026 07:28:00 GMT",
        ], body: body)
    }

    let fresh = try await Download.dataIfModified(from: Samples.url, etag: "\"old\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT", options: options)
    #expect(fresh == .modified(body, etag: "\"etag-2\"", lastModified: "Wed, 21 Oct 2026 07:28:00 GMT"))
    let firstReq = try #require(Stub.requests(id).first)
    #expect(firstReq.value(forHTTPHeaderField: "If-None-Match") == "\"old\"")
    #expect(firstReq.value(forHTTPHeaderField: "If-Modified-Since") == "Mon, 01 Jan 2026 00:00:00 GMT")

    // 304 returns .notModified even with a tight maxBytes guard.
    let cached = try await Download.dataIfModified(from: Samples.url, etag: "\"etag-1\"", maxBytes: 0, options: options)
    #expect(cached == .notModified)
}

@Test func dataMaxBytesRejectsOversizedResponses() async throws {
    let body = Samples.bytes(10_000)

    // 1. Exact fit succeeds.
    let (_, exactOptions) = Stub.server(Stub.serving(body))
    #expect(try await Download.data(from: Samples.url, maxBytes: 10_000, options: exactOptions) == body)

    // 2. Rejected upfront via Content-Length and not retried.
    let (idCL, clOptions) = Stub.server(Stub.serving(body))
    await #expect(throws: DownloadError.responseTooLarge(limit: 1024, url: Samples.url)) {
        _ = try await Download.data(from: Samples.url, maxBytes: 1024, options: clOptions)
    }
    #expect(Stub.requests(idCL).count == 1)

    // 3. Rejected during streaming when server omits Content-Length.
    let (idChunked, chunkedOptions) = Stub.server { _, _ in
        Stub.Reply(status: 200, body: body, noLength: true)
    }
    await #expect(throws: DownloadError.responseTooLarge(limit: 2000, url: Samples.url)) {
        _ = try await Download.data(from: Samples.url, maxBytes: 2000, options: chunkedOptions)
    }
    #expect(Stub.requests(idChunked).count == 1)
}
