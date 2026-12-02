import XCTest
import NIOCore
import NIOPosix
@testable import ProxyKit
import RuleKit

/// The rate math both the HTTP/1.1 and h2 legs share. Tested directly so a change to the
/// bucket is caught here rather than only by a slow, timing-sensitive integration test.
final class TokenBucketTests: XCTestCase {

    /// Runs `body` on a live event loop and returns its result, so the bucket is exercised
    /// exactly as it is in the proxy — confined to one loop.
    private func onLoop<T>(_ body: @escaping (EventLoop) -> T) throws -> T {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        return try group.next().submit { body(group.next()) }.wait()
    }

    func testTheFirstChunkWaitsItsShareBecauseTheBucketStartsEmpty() throws {
        // 20 KB/s and a 10 KB chunk is half a second, from a cold bucket. A bucket that
        // started full would hand the whole chunk over for free, which is the burst a
        // sustained transfer must not get.
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 20_000, upBytesPerSecond: 0, eventLoop: loop)
            let delay = bucket.delayForWriting(10_000, direction: .download)
            XCTAssertGreaterThanOrEqual(delay.nanoseconds, 490_000_000)
            XCTAssertLessThanOrEqual(delay.nanoseconds, 510_000_000)
        }
    }

    func testAnUnlimitedDirectionCostsNothing() throws {
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 0, upBytesPerSecond: 5_000, eventLoop: loop)
            XCTAssertEqual(bucket.delayForWriting(1_000_000, direction: .download).nanoseconds, 0)
            XCTAssertGreaterThan(bucket.delayForWriting(1_000, direction: .upload).nanoseconds, 0)
        }
    }

    func testAZeroByteWriteIsFree() throws {
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 1_000, upBytesPerSecond: 1_000, eventLoop: loop)
            XCTAssertEqual(bucket.delayForWriting(0, direction: .download).nanoseconds, 0)
        }
    }

    func testEachDirectionHasItsOwnBudget() throws {
        // A download must not spend the upload's tokens or vice versa.
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 100_000, upBytesPerSecond: 100_000, eventLoop: loop)
            let up = bucket.delayForWriting(50_000, direction: .upload)
            XCTAssertGreaterThan(up.nanoseconds, 0, "the upload pays its own share")
            // The download bucket is still empty and independent, so it also pays.
            let down = bucket.delayForWriting(50_000, direction: .download)
            XCTAssertGreaterThan(down.nanoseconds, 0)
        }
    }

    func testAChunkBiggerThanOneSecondsRateStillMovesInBoundedTime() throws {
        // A 200 KB chunk at 20 KB/s is ten seconds of rate, but the bucket is capped at one
        // second's worth, so the wait is the shortfall over the rate, not forever.
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 20_000, upBytesPerSecond: 0, eventLoop: loop)
            let delay = bucket.delayForWriting(200_000, direction: .download)
            // 200 000 - 0 tokens / 20 000 B/s = 10 s, plus the fill it waits for.
            XCTAssertGreaterThan(delay.nanoseconds, 0)
            XCTAssertLessThanOrEqual(delay.nanoseconds, 11_000_000_000)
        }
    }

    func testResetClockForgetsIdleTime() throws {
        try onLoop { loop in
            var bucket = TokenBucket(downBytesPerSecond: 20_000, upBytesPerSecond: 0, eventLoop: loop)
            _ = bucket.delayForWriting(20_000, direction: .download)
            bucket.resetClock()
            // With the clock reset the next write is charged as if from empty, not as if
            // the idle time had banked tokens.
            let delay = bucket.delayForWriting(10_000, direction: .download)
            XCTAssertGreaterThanOrEqual(delay.nanoseconds, 490_000_000)
        }
    }
}
