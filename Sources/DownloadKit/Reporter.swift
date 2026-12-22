import Foundation
import os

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
