import Foundation
import NIOCore
import NIOHTTP2

/// Relays HTTP/2 frames between the two decrypted legs of an intercepted tunnel.
///
/// This is the engine layer (#81) as it lives in the proxy: one relay sits above each
/// leg's `NIOHTTP2Handler`, frames decoded on one leg are re-encoded on the other, and
/// nothing else moves. The HPACK dynamic tables stay per connection — `NIOHTTP2Handler`
/// decodes and re-encodes every header block, so raw header bytes never cross the
/// middle. Connection-management frames are consumed by each leg's own handler and are
/// deliberately not relayed: the two connections negotiate SETTINGS and flow control
/// independently, and `NIOHTTP2Handler` buffers outbound DATA against each peer's
/// windows, so the middle answers `WINDOW_UPDATE` on both sides on its own behalf.
///
/// Observation hooks make this the capture seam without pulling FlowKit in: a caller
/// can watch the frames crossing, and learn when the connection ends or errors, without
/// this handler knowing why. A relay built with no hooks is a pure pipe.
final class HTTP2FrameRelay: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let lock = NSLock()
    private var peerChannel: Channel?
    private var paused = false
    private var pendingFrames: [HTTP2Frame] = []
    private let onFrame: ((HTTP2Frame) -> Void)?
    private let shouldRelay: ((HTTP2Frame) -> Bool)?
    /// Rewrites a frame on its way to the peer. The Reverse Proxy inlet uses it to
    /// name the upstream authority on a request the client addressed to the listener.
    private let transform: ((HTTP2Frame) -> HTTP2Frame)?
    private let onEnded: (() -> Void)?
    private let onError: ((Error) -> Void)?

    /// The opposite leg, written with the frames this relay carries.
    var peer: Channel? {
        get {
            lock.lock(); defer { lock.unlock() }
            return peerChannel
        }
        set {
            lock.lock()
            peerChannel = newValue
            let buffered: [HTTP2Frame]
            if newValue != nil && !paused {
                buffered = pendingFrames
                pendingFrames.removeAll()
            } else {
                buffered = []
            }
            lock.unlock()
            guard let newValue else { return }
            for frame in buffered {
                newValue.writeAndFlush(NIOAny(frame), promise: nil)
            }
        }
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused
    }

    func pause() {
        lock.lock()
        paused = true
        lock.unlock()
    }

    func resume() {
        lock.lock()
        paused = false
        let peer = peerChannel
        let buffered: [HTTP2Frame]
        if peer != nil {
            buffered = pendingFrames
            pendingFrames.removeAll()
        } else {
            buffered = []
        }
        lock.unlock()
        guard let peer else { return }
        for frame in buffered {
            peer.writeAndFlush(NIOAny(frame), promise: nil)
        }
    }

    /// - Parameters:
    ///   - onFrame: every frame this leg decoded, before it is relayed.
    ///   - shouldRelay: whether a stream frame crosses the middle. Returning false
    ///     swallows the frame here — the Map Local path (#83) uses this to keep the
    ///     frames of a locally answered stream from ever reaching the origin. Nil
    ///     relays everything relayable, the pre-Phase-4 behavior.
    ///   - transform: rewrites a frame after observation and before it is relayed.
    ///   - onEnded: the connection went away (cleanly or not) — exactly once.
    ///   - onError: a protocol error tore the connection down, before `onEnded`.
    init(
        onFrame: ((HTTP2Frame) -> Void)? = nil,
        shouldRelay: ((HTTP2Frame) -> Bool)? = nil,
        transform: ((HTTP2Frame) -> HTTP2Frame)? = nil,
        onEnded: (() -> Void)? = nil,
        onError: ((Error) -> Void)? = nil
    ) {
        self.onFrame = onFrame
        self.shouldRelay = shouldRelay
        self.transform = transform
        self.onEnded = onEnded
        self.onError = onError
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        onFrame?(frame)
        guard shouldRelay?(frame) ?? true else { return }
        guard Self.isRelayable(frame) else { return }
        let outgoing = transform?(frame) ?? frame
        lock.lock()
        if paused {
            pendingFrames.append(outgoing)
            lock.unlock()
            return
        }
        let peer = peerChannel
        lock.unlock()
        peer?.writeAndFlush(NIOAny(outgoing), promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onError?(error)
        peer?.close(promise: nil)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        onEnded?()
        peer?.close(promise: nil)
    }

    /// Frames that belong to a stream (or tear one down) cross the middle; everything
    /// connection-level stays between each leg and its own peer. Frames on a
    /// server-initiated stream ID never cross in either direction: such IDs exist only
    /// because `PUSH_PROMISE` reserved them, and the middle does not honor pushes (#84)
    /// — the capture refuses the push on the leg that received it, and these frames are
    /// consumed here instead of reaching the other leg's handler as traffic for a
    /// stream it never heard of.
    private static func isRelayable(_ frame: HTTP2Frame) -> Bool {
        switch frame.payload {
        case .headers, .data, .rstStream, .goAway: return !frame.streamID.isServerInitiated
        default: return false
        }
    }
}
