import Foundation
import Testing

@testable import DigiaVideoEngine

// The slow rule (T8): exactly 1500 kbps is not slow, a NaN or negative rate votes nothing, Low Data Mode
// is slow but mobile data alone is not (`NWPath` cannot be built, so the rule is a pure function), and a
// warm is measured in bits per second and only when it was a real download. The core keeps one test that
// the viewer feeds its warms to the source.

extension EngineTests {
    @Suite("Slow network", .tags(.media, .unit, .inline))
    struct SlowNetworkTests {
        // Fails if the threshold moves or flips direction: the `measuredKbps < slowDownstreamKbps`
        // comparison in `slowNetworkFor`.
        @Test("a measured warm below 1500 kbps is slow, 1500 is not")
        func measuredThroughputBoundary() {
            #expect(slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: 1_499.9))
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: 1_500))
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: 9_000))
        }

        // Fails if an unknown signal votes: the `if let measuredKbps` guard (a nil or non-finite
        // sample must leave the full window planned, as on a cold start).
        @Test("an unknown or unusable measurement votes nothing")
        func unknownVotesNothing() {
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: nil))
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: .nan))
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: -5))
        }

        // Guards `Double(bytes) * 8 / 1_000 / elapsed` in `SlowNetworkThroughput.note`: the movie's
        // 318 465 byte first window in 0.8 s is 3.2 Mbps, a fast link (read as bytes instead of bits it
        // would be 398 kbps, slow); in 2.6 s it is 980 kbps, slow.
        @Test("a warm is measured in kilobits: 3.2 Mbps is fast, 980 kbps is slow")
        func warmIsMeasuredInBits() {
            let fast = SlowNetworkThroughput()
            fast.note(bytes: 318_465, elapsed: 0.8)
            #expect(abs((fast.lastKbps ?? 0) - 3_184.65) < 0.1)
            #expect(!slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: fast.lastKbps))

            let slow = SlowNetworkThroughput()
            slow.note(bytes: 318_465, elapsed: 2.6)
            #expect(slowNetworkFor(isExpensive: false, isConstrained: false, measuredKbps: slow.lastKbps))
        }

        // Guards `elapsed >= Self.minimumElapsed` in `SlowNetworkThroughput.note`: a warm served from the
        // cache answers at once and measures nothing; counted, it would read as a link of Gbps and clear
        // a real slow sample.
        @Test("a warm that answered faster than 20 ms measures nothing and keeps a slow sample")
        func cachedWarmDoesNotOverwriteASlowSample() {
            let throughput = SlowNetworkThroughput()
            throughput.note(bytes: storyFirstBytes, elapsed: 10)
            let slow = throughput.lastKbps

            throughput.note(bytes: storyFirstBytes, elapsed: SlowNetworkThroughput.minimumElapsed - 0.001)
            #expect(throughput.lastKbps == slow)

            throughput.note(bytes: storyFirstBytes, elapsed: SlowNetworkThroughput.minimumElapsed)
            #expect(throughput.lastKbps != slow, "20 ms is a real measurement")
        }

        // Fails if mobile data votes slow again: an `isExpensive ||` back in `slowNetworkFor`. Then every
        // cellular connection, 5G included, plans only the current page's player and starts every
        // swipe cold.
        @Test("mobile data alone is not slow: expensive and fast, or expensive and unmeasured")
        func expensiveAloneIsNotSlow() {
            #expect(!slowNetworkFor(isExpensive: true, isConstrained: false, measuredKbps: 50_000))
            #expect(!slowNetworkFor(isExpensive: true, isConstrained: false, measuredKbps: nil))
        }

        // Fails if a slow measurement stops counting on mobile data: the `if let measuredKbps` branch
        // must still vote when the path is expensive (a genuinely slow cellular link is caught here).
        @Test("a slow measurement is slow on mobile data too")
        func expensiveButMeasuredSlowIsSlow() {
            #expect(slowNetworkFor(isExpensive: true, isConstrained: false, measuredKbps: 400))
        }

        // Fails if Low Data Mode stops voting slow: the `if isConstrained { return true }` line, whatever
        // was measured.
        @Test("Low Data Mode is slow whatever was measured")
        func constrainedIsSlow() {
            #expect(slowNetworkFor(isExpensive: false, isConstrained: true, measuredKbps: 50_000))
            #expect(slowNetworkFor(isExpensive: false, isConstrained: true, measuredKbps: nil))
            #expect(slowNetworkFor(isExpensive: true, isConstrained: true, measuredKbps: 50_000))
        }
    }
}
