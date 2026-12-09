import Foundation
import os

/// Blocking file work (hashing a file already on disk) on a queue of its own, so an async caller never holds one of
/// the cooperative pool's few threads while a big file is read.
enum Blocking {
    static let queue = DispatchQueue(label: "com.matguitarist.DownloadKit.files", qos: .utility, attributes: .concurrent)

    /// Runs `work` on `queue` and returns what it returns. `work` gets a check that says when the calling task
    /// was cancelled, since `Task.isCancelled` can't see it from there; it should throw `CancellationError` then.
    static func run<T: Sendable>(_ work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let isCancelled: @Sendable () -> Bool = { cancelled.withLock { $0 } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try work(isCancelled) }) }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
