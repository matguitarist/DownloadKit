import Foundation
import Testing
@testable import DownloadKit

@Test func fileHashingRunsOnItsOwnQueueNotTheTaskPool() async throws {
    let value = try await Blocking.run { _ in
        dispatchPrecondition(condition: .onQueue(Blocking.queue))
        return 42
    }
    #expect(value == 42)
    let body = Samples.bytes(100_000)
    let file = Samples.folder().appending(path: "x.bin")
    try body.write(to: file)
    #expect(try await SHA256Hex.ofFileOffPool(file) == SHA256Hex.of(body))
}

@Test func cancellingTheTaskStopsFileWorkOnTheQueue() async throws {
    let started = AsyncStream.makeStream(of: Void.self)
    let task = Task {
        try await Blocking.run { isCancelled in
            started.continuation.yield()
            let deadline = Date.now.addingTimeInterval(10)
            while !isCancelled() {
                guard Date.now < deadline else { return "never cancelled" }
                Thread.sleep(forTimeInterval: 0.001)
            }
            throw CancellationError()
        }
    }
    for await _ in started.stream { break }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func aFileThatCantBeReadIsNotAMatch() async throws {
    #expect(try await Download.hashIfReadable(Samples.folder().appending(path: "none")) == nil)
}
