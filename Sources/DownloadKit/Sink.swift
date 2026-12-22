import CryptoKit
import Foundation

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
