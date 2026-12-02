import Foundation
import NIOCore
import NIOHTTP1
import RuleKit

/// Paces a body's bytes onto a channel so an exchange moves at a profile's rate instead
/// of as fast as the socket allows.
///
/// The pacer is the whole of Network Throttling's enforcement: the rule layer decides
/// *which* profile applies to a request (`ThrottlingResponder`), and this decides *when*
/// each chunk of its body may be written. Nothing here buffers unboundedly — a caller
/// hands over one chunk at a time and gets a promise back, so the upstream connection's
/// own back-pressure is what stops a fast origin from filling memory.
///
/// Pacing is a token bucket per direction, drained by the chunk being written and refilled
/// by wall-clock time: a 100 KB body at 50 KB/s is two writes a second apart, and a body
/// smaller than one second's worth still waits its share. The bucket starts empty so the
/// advertised rate is honest from the first byte. The latency is a separate hold applied to
/// the head, so a page's first byte is delayed without being rate-limited.
///
/// All state lives on the channel's event loop; a `ThrottlePacer` is never touched from a
/// second thread. `Channel.write` is thread-safe, but the bucket arithmetic is not.
final class ThrottlePacer {
    /// The rate limiting itself, shared with the h2 leg so both paths pace identically.
    private var bucket: TokenBucket
    /// The profile being enforced. A pacer with no rates still applies its latency.
    let profile: ThrottlingProfile
    /// The rule's name, for the flow's inspector line and diagnostics.
    let ruleName: String

    private let eventLoop: EventLoop
    /// The pending task that will wake the pacer when the next chunk may go. Kept so a
    /// closed channel can cancel it instead of writing to a dead pipeline.
    private var scheduled: Scheduled<Void>?
    /// True once the channel this pacer writes to is gone; every later write is dropped.
    private(set) var isCancelled = false

    /// Chunk size cap. Big bodies are split so the rate is observable between them — a
    /// single 10 MB write would arrive in one go however small the rate.
    static let maximumChunkBytes = 16 * 1024

    init(profile: ThrottlingProfile, ruleName: String, eventLoop: EventLoop) {
        self.profile = profile
        self.ruleName = ruleName
        self.eventLoop = eventLoop
        self.bucket = TokenBucket(
            downBytesPerSecond: profile.downBytesPerSecond,
            upBytesPerSecond: profile.upBytesPerSecond,
            eventLoop: eventLoop
        )
    }

    /// True when this pacer has anything to do. A profile with no rate and no latency is
    /// not worth constructing one for, and the caller writes straight through instead.
    var isActive: Bool { !profile.isPassthrough }

    // MARK: - Writing

    /// Write `parts` to `channel` once the profile allows, splitting them so no single
    /// write carries more than a chunk's worth of body.
    ///
    /// Each returned part is written with its own promise; the promise the caller gets
    /// back fires when the last of them has been handed to the channel, not when the peer
    /// has read them. That is enough for back-pressure: the next call does not come until
    /// the origin sends more.
    ///
    /// - Parameters:
    ///   - parts: the parts to write, in order. Bodies are what is paced; a head or an end
    ///     is written with them at no cost, since it is the body that carries the rate.
    ///   - direction: which bucket this write spends from.
    ///   - channel: the channel to write to, already on this pacer's event loop.
    func write(
        _ parts: [HTTPServerResponsePart],
        direction: ThrottleDirection,
        to channel: Channel
    ) -> EventLoopFuture<Void> {
        guard !isCancelled else { return eventLoop.makeSucceededVoidFuture() }

        // Split the parts into writes that each spend at most one chunk of tokens.
        var writes: [[HTTPServerResponsePart]] = []
        for part in parts {
            if case .body(let ioData) = part, case .byteBuffer(let buffer) = ioData, buffer.readableBytes > Self.maximumChunkBytes {
                var remaining = buffer
                while remaining.readableBytes > 0 {
                    let size = min(Self.maximumChunkBytes, remaining.readableBytes)
                    writes.append([.body(.byteBuffer(remaining.readSlice(length: size)!))])
                }
            } else {
                // A head following a split body still belongs to the same write stream;
                // keep order by appending to the last group when one is open.
                if var last = writes.last, case .body = last.last {
                    last.append(part)
                    writes[writes.count - 1] = last
                } else {
                    writes.append([part])
                }
            }
        }

        var chain = eventLoop.makeSucceededVoidFuture()
        for group in writes {
            let bytes = group.reduce(0) { total, part in
                if case .body(let ioData) = part, case .byteBuffer(let buffer) = ioData {
                    return total + buffer.readableBytes
                }
                return total
            }
            let delay = bucket.delayForWriting(bytes, direction: direction)
            let group = group
            chain = chain.flatMap { [weak self] in
                guard let self, !self.isCancelled else { return self?.eventLoop.makeSucceededVoidFuture() ?? chain }
                guard delay.nanoseconds > 0 else {
                    return self.writeNow(group, to: channel)
                }
                let promise = self.eventLoop.makePromise(of: Void.self)
                let task = self.eventLoop.scheduleTask(in: delay) { [weak self] in
                    guard let self, !self.isCancelled else {
                        promise.succeed(())
                        return
                    }
                    self.writeNow(group, to: channel).cascade(to: promise)
                }
                self.scheduled = task
                return promise.futureResult
            }
        }
        return chain
    }

    private func writeNow(_ parts: [HTTPServerResponsePart], to channel: Channel) -> EventLoopFuture<Void> {
        guard !isCancelled else { return eventLoop.makeSucceededVoidFuture() }
        var last: EventLoopPromise<Void>?
        for part in parts {
            let promise = eventLoop.makePromise(of: Void.self)
            channel.write(NIOAny(part), promise: promise)
            last = promise
        }
        channel.flush()
        return last?.futureResult ?? eventLoop.makeSucceededVoidFuture()
    }

    // MARK: - Lifetime

    /// Hold every later write until `delay` has passed, without blocking the loop.
    ///
    /// This is the latency half of a profile: the rule says the link is slow to answer,
    /// so the head is written after the delay instead of at once.
    func applyLatency(to channel: Channel, completion: @escaping @Sendable () -> Void) {
        guard profile.hasLatency, !isCancelled else {
            completion()
            return
        }
        let task = eventLoop.scheduleTask(in: .milliseconds(Int64(profile.latencyMilliseconds))) { [weak self] in
            guard let self, !self.isCancelled else { return }
            // The latency hold is idle time, not a burst: restart the bucket's clock so the
            // delay does not bank a second's worth of tokens the transfer never earned.
            self.bucket.resetClock()
            completion()
        }
        scheduled = task
    }

    /// Stop pacing: cancel any pending wake-up so a closed channel is not written to. The
    /// caller still owns the channel's lifetime; this only forgets it.
    func cancel() {
        isCancelled = true
        scheduled?.cancel()
        scheduled = nil
    }
}

/// Which half of a profile a write spends from.
enum ThrottleDirection {
    /// Proxy → client. The download ceiling.
    case download
    /// Client → upstream. The upload ceiling.
    case upload
}

/// Paces a buffered request body onto the upstream channel at a profile's upload rate.
///
/// The direct path buffers the whole request body before dialling (`HTTPForwardHandler`),
/// so unlike the response side there is no chunk stream to interleave with: this walks one
/// body in `ThrottlePacer.maximumChunkBytes` steps, waiting `bytes ÷ rate` between each.
/// The profile's latency is paid first, because a slow link is slow to accept a request as
/// well as to answer it.
///
/// Kept apart from `ThrottlePacer` because it schedules a whole sequence at once rather
/// than answering a per-chunk question, and because request parts are not response parts.
enum RequestBodyPacer {
    /// Write `head` and `body` to `upstream` through `profile`, returning a future that
    /// completes once the closing, flushed write has been handed to the channel.
    ///
    /// A passthrough profile writes everything at once on the dial's event loop, exactly as
    /// the unthrottled path does.
    static func write(
        head: HTTPRequestHead,
        body: ByteBuffer,
        profile: ThrottlingProfile,
        to upstream: Channel
    ) -> EventLoopFuture<Void> {
        let loop = upstream.eventLoop
        guard !profile.isPassthrough else {
            upstream.write(NIOAny(HTTPClientRequestPart.head(head)), promise: nil)
            if body.readableBytes > 0 {
                upstream.write(NIOAny(HTTPClientRequestPart.body(.byteBuffer(body))), promise: nil)
            }
            return upstream.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)))
        }

        let rate = Double(profile.upBytesPerSecond)
        // Every part gets a step: the head first, then each chunk, then the end. The delay
        // accumulates, so part N leaves after the whole transfer's worth of time up to it.
        var steps: [(part: HTTPClientRequestPart, offsetMS: Int)] = []
        var offset = profile.latencyMilliseconds
        steps.append((.head(head), offset))

        var remaining = body
        while remaining.readableBytes > 0 {
            let size = min(ThrottlePacer.maximumChunkBytes, remaining.readableBytes)
            let chunk = remaining.readSlice(length: size)!
            // This chunk's share of the rate, rounded up so the transfer never runs fast.
            if rate > 0 {
                offset += max(1, Int((Double(size) / rate * 1000).rounded(.up)))
            }
            steps.append((.body(.byteBuffer(chunk)), offset))
        }
        steps.append((.end(nil), offset))

        var future = loop.makeSucceededVoidFuture()
        for step in steps {
            let part = step.part
            future = future.flatMap {
                write(part, after: step.offsetMS, on: upstream)
            }
        }
        return future
    }

    /// Write one part once `ms` has elapsed, flushing behind it so the origin sees each
    /// chunk as it is due rather than all of them at the end.
    private static func write(
        _ part: HTTPClientRequestPart,
        after ms: Int,
        on channel: Channel
    ) -> EventLoopFuture<Void> {
        let loop = channel.eventLoop
        let promise = loop.makePromise(of: Void.self)
        loop.scheduleTask(in: .milliseconds(Int64(max(0, ms)))) {
            channel.write(NIOAny(part), promise: promise)
            channel.flush()
        }
        return promise.futureResult
    }
}

/// A token bucket per direction, shared by the HTTP/1.1 and h2 legs so both pace a body at
/// exactly the same rate.
///
/// The bucket holds at most one second's worth of tokens per direction, drained by a write
/// and refilled by wall-clock time. A write larger than the bucket is delayed by its
/// shortfall but never blocked forever, since the bucket is full at exactly one second's
/// rate. All state is confined to the event loop the bucket was built on.
struct TokenBucket {
    private let downBytesPerSecond: Int
    private let upBytesPerSecond: Int
    private let eventLoop: EventLoop
    private var downloadTokens: Double = 0
    private var uploadTokens: Double = 0
    private var lastRefill: NIODeadline

    init(downBytesPerSecond: Int, upBytesPerSecond: Int, eventLoop: EventLoop) {
        self.downBytesPerSecond = downBytesPerSecond
        self.upBytesPerSecond = upBytesPerSecond
        self.eventLoop = eventLoop
        // Starts empty: a rule that says 20 KB/s must not hand out a free second's worth of
        // bytes before it starts charging, or a sustained transfer finishes at up to twice
        // the advertised rate. Latency is a separate hold on the head, not a token.
        self.lastRefill = eventLoop.now
    }

    /// How long to wait before `bytes` may move in `direction`, spending them now.
    ///
    /// Zero when the direction is unlimited or nothing is being written. A paced direction
    /// waits the shortfall at its rate, so the caller schedules the write instead of
    /// blocking: the loop stays free for the other direction and for other connections.
    mutating func delayForWriting(_ bytes: Int, direction: ThrottleDirection) -> TimeAmount {
        let rate: Double
        switch direction {
        case .download: rate = Double(downBytesPerSecond)
        case .upload: rate = Double(upBytesPerSecond)
        }
        // An unlimited direction costs nothing, and its bytes are not paced.
        guard rate > 0, bytes > 0 else { return .nanoseconds(0) }

        refill(rate: rate)
        let available: Double
        switch direction {
        case .download: available = downloadTokens
        case .upload: available = uploadTokens
        }

        let needed = Double(bytes)
        if needed <= available {
            spend(needed, direction: direction)
            return .nanoseconds(0)
        }

        // Wait for the shortfall at the profile's rate, then spend the whole chunk. The
        // bucket is clamped at one second's worth of tokens, so a chunk of exactly that
        // size or smaller never waits longer than a second.
        let shortfall = needed - available
        let waitSeconds = shortfall / rate
        spend(needed, direction: direction)
        return .nanoseconds(Int64((waitSeconds * 1_000_000_000).rounded()))
    }

    /// Forget any idle time since the last refill, so a hold that just ended does not hand
    /// the next write a burst of tokens earned while nothing was being sent.
    mutating func resetClock() {
        lastRefill = eventLoop.now
    }

    private mutating func refill(rate: Double) {
        let now = eventLoop.now
        let elapsed = Double(now.uptimeNanoseconds &- lastRefill.uptimeNanoseconds) / 1_000_000_000
        guard elapsed > 0 else { return }
        lastRefill = now
        let capacity = rate
        downloadTokens = min(capacity, downloadTokens + elapsed * rate)
        uploadTokens = min(capacity, uploadTokens + elapsed * rate)
    }

    private mutating func spend(_ amount: Double, direction: ThrottleDirection) {
        switch direction {
        case .download: downloadTokens -= amount
        case .upload: uploadTokens -= amount
        }
    }
}
