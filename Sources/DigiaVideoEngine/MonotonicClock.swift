import Darwin
import Foundation

/// Seconds on a clock that only moves forward and ignores wall-clock changes, for measuring the
/// time between two moments. `CLOCK_MONOTONIC` keeps counting while the phone sleeps. It is not
/// `ProcessInfo.systemUptime`, which is a required-reason API (SystemBootTime). Same clock as
/// DigiaEngage's `MonotonicClock`.
/// `@usableFromInline`: `VideoPlayerPool`'s public init uses it as a default argument.
@usableFromInline
enum MonotonicClock {
    @usableFromInline
    static func nowSeconds() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }
}
