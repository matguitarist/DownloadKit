import Foundation
import os
import Testing
@testable import DownloadKit

@Test func segmentedDownloadSplitsIntoParallelRangesAndVerifiesHash() async throws {
    let body = Samples.bytes(40_000)
    let (id, baseOptions) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: [
                "Content-Length": "\(body.count)",
                "Accept-Ranges": "bytes",
                "ETag": "\"v1\"",
            ])
        }
        guard let range = request.value(forHTTPHeaderField: "Range"),
              let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
              let first = Int(match.1), let last = Int(match.2) else {
            return Stub.Reply(status: 200, body: body)
        }
        let slice = body.subdata(in: first..<(last + 1))
        return Stub.Reply(status: 206, headers: [
            "Content-Range": "bytes \(first)-\(last)/\(body.count)",
            "ETag": "\"v1\"",
        ], body: slice)
    }
    var options = baseOptions
    options.connections = 4
    let reports = Samples.Reports()
    let part = Samples.folder().appending(path: ".game.zip.part")
    _ = try await Download.fetch(Samples.url, into: part, expected: SHA256Hex.of(body), options: options,
                                 progress: { reports.add($0) }, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part) == body)
    #expect(reports.all.last == DownloadProgress(received: Int64(body.count), total: Int64(body.count)))
    let requests = Stub.requests(id)
    #expect(requests.filter { $0.httpMethod == "HEAD" }.count == 1)
    #expect(requests.filter { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Range") != nil }.count == 4)
}

@Test func segmentedDownloadFallsBackWhenServerDoesNotSupportRanges() async throws {
    let body = Samples.bytes(20_000)
    let (id, baseOptions) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: ["Content-Length": "\(body.count)"])
        }
        return Stub.Reply(status: 200, body: body)
    }
    var options = baseOptions
    options.connections = 4
    let part = Samples.folder().appending(path: ".game.zip.part")
    _ = try await Download.fetch(Samples.url, into: part, expected: SHA256Hex.of(body), options: options,
                                 progress: nil, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part) == body)
    #expect(Stub.requests(id).filter { $0.httpMethod == "GET" }.count == 1)
}

@Test func segmentedDownloadResumesDroppedSegment() async throws {
    let body = Samples.bytes(40_000)
    let dropped = OSAllocatedUnfairLock(initialState: false)
    let (_, baseOptions) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: [
                "Content-Length": "\(body.count)",
                "Accept-Ranges": "bytes",
                "ETag": "\"v1\"",
            ])
        }
        guard let range = request.value(forHTTPHeaderField: "Range"),
              let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
              let first = Int(match.1), let last = Int(match.2) else {
            return Stub.Reply(status: 200, body: body)
        }
        let slice = body.subdata(in: first..<(last + 1))
        let shouldDrop = first == 10_000 && dropped.withLock { already in
            if already { return false }
            already = true
            return true
        }
        return Stub.Reply(status: 206, headers: [
            "Content-Range": "bytes \(first)-\(last)/\(body.count)",
        ], body: slice, dropAfter: shouldDrop ? 3000 : nil)
    }
    var options = baseOptions
    options.connections = 4
    let part = Samples.folder().appending(path: ".game.zip.part")
    _ = try await Download.fetch(Samples.url, into: part, expected: SHA256Hex.of(body), options: options,
                                 progress: nil, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part) == body)
}

@Test func segmentedDownloadRejectsChecksumMismatchAndDeletesPart() async throws {
    let body = Samples.bytes(16_000)
    let (_, baseOptions) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: [
                "Content-Length": "\(body.count)",
                "Accept-Ranges": "bytes",
            ])
        }
        guard let range = request.value(forHTTPHeaderField: "Range"),
              let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
              let first = Int(match.1), let last = Int(match.2) else {
            return Stub.Reply(status: 200, body: body)
        }
        return Stub.Reply(status: 206, headers: [
            "Content-Range": "bytes \(first)-\(last)/\(body.count)",
        ], body: body.subdata(in: first..<(last + 1)))
    }
    var options = baseOptions
    options.connections = 4
    let part = Samples.folder().appending(path: ".game.zip.part")
    let wrong = String(repeating: "0", count: 64)
    await #expect(throws: DownloadError.checksumMismatch(expected: wrong, actual: SHA256Hex.of(body))) {
        _ = try await Download.fetch(Samples.url, into: part, expected: wrong, options: options,
                                     progress: nil, segmentedThreshold: 1024)
    }
    #expect(!FileManager.default.fileExists(atPath: part.path))
}

@Test func alreadyCompletePartFileOn416VerifiesWithoutRedownloading() async throws {
    let body = Samples.bytes(8192)
    let folder = Samples.folder()
    let destination = folder.appending(path: "game.zip")
    let part = folder.appending(path: ".game.zip.part")
    try body.write(to: part)

    let (id, baseOptions) = Stub.server { request, _ in
        if request.value(forHTTPHeaderField: "Range") == "bytes=\(body.count)-" {
            return Stub.Reply(status: 416, headers: ["Content-Range": "bytes */\((body.count))"])
        }
        return Stub.Reply(status: 200, body: body)
    }
    var options = baseOptions
    options.keepsPartialFile = true
    let out = try await Download.file(Samples.url, to: destination, sha256: SHA256Hex.of(body), options: options)
    #expect(try Data(contentsOf: out) == body)
    // Only the single Range probe was sent — no full re-download.
    #expect(Stub.requests(id).count == 1)
}

@Test func contentLengthReadsHeadSize() async {
    let (_, options) = Stub.server { request, _ in
        if request.url?.lastPathComponent == "missing" { return Stub.Reply(status: 404) }
        return Stub.Reply(status: 200, headers: ["Content-Length": "123456"])
    }
    #expect(await Download.contentLength(of: Samples.url, options: options) == 123_456)
    #expect(await Download.contentLength(of: URL(string: "https://example.org/missing")!, options: options) == nil)
}

@Test func progressComputesSpeedAndETA() async throws {
    let p = DownloadProgress(received: 250, total: 1000, bytesPerSecond: 250)
    #expect(p.estimatedSecondsRemaining == 3.0)
    #expect(DownloadProgress(received: 250, total: nil, bytesPerSecond: 250).estimatedSecondsRemaining == nil)
    #expect(DownloadProgress(received: 250, total: 1000, bytesPerSecond: 0).estimatedSecondsRemaining == nil)

    let reports = Samples.Reports()
    let reporter = Reporter { reports.add($0) }
    reporter.report(0, 10_000, force: true)
    try await Task.sleep(for: .milliseconds(70))
    reporter.report(5_000, 10_000, force: true)
    let speed = try #require(reports.all.last?.bytesPerSecond)
    #expect(speed > 0)
    #expect(reports.all.last?.estimatedSecondsRemaining != nil)
}

@Test func redirectsDropAuthorizationOnSchemeDowngradeAndKeepAcceptEncoding() {
    var original = URLRequest(url: URL(string: "https://api.github.com/repos/a/b")!)
    original.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
    original.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    var downgraded = URLRequest(url: URL(string: "http://api.github.com/repos/a/b")!)
    downgraded.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
    let carried = Redirects.carry(from: original, to: downgraded)
    #expect(carried.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(carried.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
}

@Test func redirectsNormalizeDefaultPortsForOriginEquality() {
    var httpsPort = URLRequest(url: URL(string: "https://example.com:443/a")!)
    httpsPort.setValue("Bearer token", forHTTPHeaderField: "Authorization")
    let httpsDefault = URLRequest(url: URL(string: "https://example.com/b")!)
    #expect(Redirects.carry(from: httpsPort, to: httpsDefault).value(forHTTPHeaderField: "Authorization") == "Bearer token")

    var httpsImplicit = URLRequest(url: URL(string: "https://example.com/a")!)
    httpsImplicit.setValue("Bearer token", forHTTPHeaderField: "Authorization")
    #expect(Redirects.carry(from: httpsImplicit, to: URLRequest(url: URL(string: "https://example.com:443/b")!))
        .value(forHTTPHeaderField: "Authorization") == "Bearer token")

    var httpPort = URLRequest(url: URL(string: "http://example.com:80/a")!)
    httpPort.setValue("Bearer token", forHTTPHeaderField: "Authorization")
    #expect(Redirects.carry(from: httpPort, to: URLRequest(url: URL(string: "http://example.com/b")!))
        .value(forHTTPHeaderField: "Authorization") == "Bearer token")

    var customPort = URLRequest(url: URL(string: "https://example.com:8443/a")!)
    customPort.setValue("Bearer token", forHTTPHeaderField: "Authorization")
    var defaultPort = URLRequest(url: URL(string: "https://example.com/b")!)
    defaultPort.setValue("Bearer token", forHTTPHeaderField: "Authorization")
    #expect(Redirects.carry(from: customPort, to: defaultPort).value(forHTTPHeaderField: "Authorization") == nil)
}

@Test func segmentedDownloadFallsBackWhen206OmitsOrMismatchesContentRange() async throws {
    let body = Samples.bytes(20_000)

    // Case 1: 206 without Content-Range -> Segmented.fetch returns nil and deletes part; Download.fetch falls back cleanly.
    let (_, missingCRBase) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: ["Content-Length": "\(body.count)", "Accept-Ranges": "bytes"])
        }
        if request.value(forHTTPHeaderField: "Range") != nil {
            return Stub.Reply(status: 206, body: body.prefix(5000))
        }
        return Stub.Reply(status: 200, body: body)
    }
    var missingCROptions = missingCRBase
    missingCROptions.connections = 4
    let part1 = Samples.folder().appending(path: ".missing-cr.part")
    #expect(try await Segmented.fetch(Samples.url, into: part1, expected: nil, options: missingCROptions, progress: nil, threshold: 1024) == nil)
    #expect(!FileManager.default.fileExists(atPath: part1.path(percentEncoded: false)))
    _ = try await Download.fetch(Samples.url, into: part1, expected: SHA256Hex.of(body), options: missingCROptions, progress: nil, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part1) == body)

    // Case 2: 206 reports a different total size (e.g. file changed on server with no ETag/Last-Modified validator).
    let changedBody = Samples.bytes(24_000)
    let (_, mismatchBase) = Stub.server { request, _ in
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: ["Content-Length": "\(body.count)", "Accept-Ranges": "bytes"])
        }
        if let range = request.value(forHTTPHeaderField: "Range"),
           let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
           let first = Int(match.1), let last = Int(match.2) {
            return Stub.Reply(status: 206, headers: [
                "Content-Range": "bytes \(first)-\(last)/\(changedBody.count)",
            ], body: changedBody.subdata(in: first..<(last + 1)))
        }
        return Stub.Reply(status: 200, body: changedBody)
    }
    var mismatchOptions = mismatchBase
    mismatchOptions.connections = 4
    let part2 = Samples.folder().appending(path: ".changed-total.part")
    #expect(try await Segmented.fetch(Samples.url, into: part2, expected: nil, options: mismatchOptions, progress: nil, threshold: 1024) == nil)
    #expect(!FileManager.default.fileExists(atPath: part2.path(percentEncoded: false)))
    _ = try await Download.fetch(Samples.url, into: part2, expected: SHA256Hex.of(changedBody), options: mismatchOptions, progress: nil, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part2) == changedBody)
}

@Test func segmentedDownloadReusesRedirectedHeadURLWithoutLeakingAuthorization() async throws {
    let body = Samples.bytes(40_000)
    let origin = URL(string: "https://api.example.com/files/game.zip")!
    let cdn = URL(string: "https://cdn.storage.net/blobs/game.zip")!
    let (id, baseOptions) = Stub.server { request, _ in
        if request.url == origin {
            return Stub.Reply(redirect: cdn)
        }
        if request.httpMethod == "HEAD" {
            return Stub.Reply(status: 200, headers: [
                "Content-Length": "\(body.count)",
                "Accept-Ranges": "bytes",
                "ETag": "\"v1\"",
            ])
        }
        guard let range = request.value(forHTTPHeaderField: "Range"),
              let match = range.wholeMatch(of: /bytes=(\d+)-(\d+)/),
              let first = Int(match.1), let last = Int(match.2) else {
            return Stub.Reply(status: 200, body: body)
        }
        return Stub.Reply(status: 206, headers: [
            "Content-Range": "bytes \(first)-\(last)/\(body.count)",
        ], body: body.subdata(in: first..<(last + 1)))
    }
    var options = baseOptions
    options.connections = 4
    options.headers["Authorization"] = "Bearer secret"
    let part = Samples.folder().appending(path: ".redir.part")
    _ = try await Download.fetch(origin, into: part, expected: SHA256Hex.of(body), options: options, progress: nil, segmentedThreshold: 1024)
    #expect(try Data(contentsOf: part) == body)

    let requests = Stub.requests(id)
    // Only the initial HEAD hit the redirector; all 4 segment GETs went straight to the resolved CDN URL.
    let originRequests = requests.filter { $0.url == origin }
    let cdnGets = requests.filter { $0.url == cdn && $0.httpMethod == "GET" }
    #expect(originRequests.count == 1 && originRequests[0].httpMethod == "HEAD")
    #expect(cdnGets.count == 4)
    #expect(cdnGets.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
}
