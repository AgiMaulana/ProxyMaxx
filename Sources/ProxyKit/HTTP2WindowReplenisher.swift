import Foundation
import NIOCore
import NIOHTTP2

/// Replenishes the h2 flow-control windows this leg receives into.
///
/// The decode relay (#82) runs two *independent* h2 connections, and its inline
/// `NIOHTTP2Handler`s manage windows for the frames they are handed but never
/// replenish their own receive windows — that is the stream multiplexer's job, and the
/// proxy does not use one. Without this handler the peer stalls forever once it has
/// sent the RFC-default 65535 bytes of a body: the middle's outbound buffer holds the
/// rest and the stream never completes (#84 — the stuck-stream case the hardening
/// phase exists for). The byte pass-through never had this problem; there, the client
/// and origin share one end-to-end h2 connection whose WINDOW_UPDATEs cross verbatim.
///
/// The handler sits between the leg's `NIOHTTP2Handler` and its relay, watches the
/// DATA frames the leg receives, and grants the bytes back in halves of the default
/// window so a transfer never stops between grants. The peer cannot move this side's
/// receive window — only its own SETTINGS and this handler's WINDOW_UPDATEs define it —
/// so a local counter is exact. Stream windows are replenished only while the stream is
/// still open (a WINDOW_UPDATE for a closed stream is a protocol error); the connection
/// window is replenished regardless, which every DATA frame consumes too.
final class HTTP2WindowReplenisher: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    /// Half of the RFC 7540 § 6.9.2 default receive window; grants at this cadence keep
    /// a sender moving without chattering a WINDOW_UPDATE per frame.
    private static let grantThreshold = 32 * 1024

    private var connectionPendingBytes = 0
    private var streamPendingBytes: [HTTP2StreamID: Int] = [:]

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if case .data(let payload) = frame.payload {
            let bytes = payload.data.readableBytes
            connectionPendingBytes += bytes
            streamPendingBytes[frame.streamID, default: 0] += bytes

            // A DATA frame with END_STREAM closes the stream; anything from here on is
            // connection-level bookkeeping only.
            if !payload.endStream, let pending = streamPendingBytes[frame.streamID], pending >= Self.grantThreshold {
                streamPendingBytes[frame.streamID] = 0
                context.writeAndFlush(NIOAny(HTTP2Frame(
                    streamID: frame.streamID,
                    payload: .windowUpdate(windowSizeIncrement: pending)
                )), promise: nil)
            }
            if connectionPendingBytes >= Self.grantThreshold {
                let pending = connectionPendingBytes
                connectionPendingBytes = 0
                context.writeAndFlush(NIOAny(HTTP2Frame(
                    streamID: .rootStream,
                    payload: .windowUpdate(windowSizeIncrement: pending)
                )), promise: nil)
            }
        } else if case .rstStream = frame.payload {
            // The stream is gone on this side; its un-granted bytes are moot and must
            // not be granted to a dead stream later.
            streamPendingBytes.removeValue(forKey: frame.streamID)
        }
        context.fireChannelRead(data)
    }
}
