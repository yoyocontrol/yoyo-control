import Foundation

// Time for the modules that run on every system the package supports: `Duration`, `ContinuousClock` and
// `Task.sleep(for:)` are iOS 16's. Lengths of time are seconds (`TimeInterval`); a moment is a reading of `KitClock`.

/// A clock for "how long since" and deadlines: seconds that only go forward and keep counting while the device
/// sleeps (as `ContinuousClock` does).
package enum KitClock {
    package static var now: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

    /// Whole milliseconds since `start` (a reading of `now`).
    package static func ms(since start: TimeInterval) -> Int { Int(((now - start) * 1000).rounded(.down)) }
}

extension Task where Success == Never, Failure == Never {
    /// Waits `seconds` (not at all for zero or less); throws when the task is cancelled meanwhile. From iOS 16 on this
    /// is `Task.sleep(for:)` on the continuous clock, as before the kit ran on older systems.
    package static func sleep(seconds: TimeInterval) async throws {
        if #available(iOS 16.0, macOS 13.0, *) {
            try await sleep(for: Duration.rounded(seconds: max(0, seconds)))
        } else {
            try await sleep(nanoseconds: UInt64((max(0, seconds) * 1_000_000_000).rounded()))
        }
    }

    /// Waits until `KitClock.now` reaches `deadline`.
    package static func sleep(untilClock deadline: TimeInterval) async throws {
        try await sleep(seconds: deadline - KitClock.now)
    }
}

@available(iOS 16.0, macOS 13.0, *)
extension Duration {
    /// Seconds, as a `Double`.
    package var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }

    /// `seconds` to the nanosecond: 0.4 is exactly 400 ms (through `.seconds(_:)` a `Double` carries its binary
    /// fraction along, and the result equals no round `Duration`).
    package static func rounded(seconds: TimeInterval) -> Duration {
        .nanoseconds(Int64((seconds * 1_000_000_000).rounded()))
    }
}
