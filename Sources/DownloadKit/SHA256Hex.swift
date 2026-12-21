import CryptoKit
import Foundation

/// SHA-256 as lowercase hex: of bytes, of a file read in chunks, and found in a checksums file.
public enum SHA256Hex {
    static let chunk = 1 << 20

    /// The hash of `data`.
    public static func of(_ data: Data) -> String {
        string(SHA256.hash(data: data))
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// A digest as 64 lowercase hex characters.
    public static func string(_ digest: SHA256.Digest) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The hash of a file, read 1 MB at a time so a big file never sits in memory. `progress` gets the
    /// bytes read so far. Stops with `CancellationError` when the task is cancelled. Call it off the main thread.
    public static func ofFile(_ url: URL, progress: ((Int64) -> Void)? = nil) throws -> String {
        try ofFile(url, progress: progress, isCancelled: { Task.isCancelled })
    }

    static func ofFile(_ url: URL, progress: ((Int64) -> Void)? = nil, isCancelled: () -> Bool) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        try update(&hasher, reading: handle, progress: progress, isCancelled: isCancelled)
        return string(hasher.finalize())
    }

    /// The hash of a file, read on a queue of its own (`Blocking`) so the async caller's thread stays free.
    static func ofFileOffPool(_ url: URL) async throws -> String {
        try await Blocking.run { isCancelled in try ofFile(url, isCancelled: isCancelled) }
    }

    /// Feeds the rest of `handle` to `hasher`. Stops with `CancellationError` once `isCancelled` says so.
    static func update(_ hasher: inout SHA256, reading handle: FileHandle, progress: ((Int64) -> Void)? = nil,
                       isCancelled: () -> Bool = { Task.isCancelled }) throws {
        var read: Int64 = 0
        while let data = try handle.read(upToCount: chunk), !data.isEmpty {
            if isCancelled() { throw CancellationError() }
            hasher.update(data: data)
            read += Int64(data.count)
            progress?(read)
        }
    }

    /// A hash as this package writes it, or nil when `text` isn't one. Takes "ABC…", " abc… ", and GitHub's
    /// "sha256:abc…".
    public static func normalized(_ text: String) -> String? {
        var hash = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hash.hasPrefix("sha256:") { hash.removeFirst(7) }
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return hash
    }

    /// Whether two hashes are the same, whatever their case or prefix.
    public static func matches(_ a: String, _ b: String) -> Bool {
        guard let a = normalized(a) else { return false }
        return a == normalized(b)
    }

    /// The SHA-256 for `fileName` in a checksums file. Reads "<hash>  <name>" and "<hash> *<name>" (sha256sum),
    /// "SHA256 (<name>) = <hash>" (BSD), files that mix MD5, SHA-1 and SHA-256 lines (only 64-digit hashes count),
    /// names with a folder in front ("dist/<name>"), and a file that holds only one bare hash (a "<name>.sha256" file).
    ///
    /// A bare hash names no file, so it only counts when `checksumsFile`, the checksums file's own name (or its URL's
    /// last part), says it is `fileName`'s: "<fileName>.sha256", ".sha256sum" or ".sha256.txt", any case for the
    /// extension. Without `checksumsFile`, or for a list like SHA256SUMS, only a line naming `fileName` counts.
    public static func find(for fileName: String, in checksums: String, from checksumsFile: String? = nil) -> String? {
        func names(_ candidate: String) -> Bool {
            var name = candidate.trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            return name == fileName || (name as NSString).lastPathComponent == fileName
        }
        let lines = checksums.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        for line in lines {
            if let bsd = line.wholeMatch(of: /SHA256 ?\((.+)\) ?= ?([0-9A-Fa-f]{64})/) {
                if names(String(bsd.1)) { return normalized(String(bsd.2)) }
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let hash = normalized(String(parts[0])) else { continue }
            let rest = line.dropFirst(parts[0].count)
            if names(String(rest)) || names(String(parts[parts.count - 1])) { return hash }
        }
        if lines.count == 1, !lines[0].contains(where: \.isWhitespace), let checksumsFile, isSidecar(checksumsFile, of: fileName) {
            return normalized(lines[0])
        }
        return nil
    }

    /// Whether `checksumsFile` is named for `fileName` alone ("<fileName>.sha256", ".sha256sum", ".sha256.txt").
    static func isSidecar(_ checksumsFile: String, of fileName: String) -> Bool {
        let name = (checksumsFile as NSString).lastPathComponent
        guard name.hasPrefix(fileName) else { return false }
        return [".sha256", ".sha256sum", ".sha256.txt"].contains(name.dropFirst(fileName.count).lowercased())
    }
}
