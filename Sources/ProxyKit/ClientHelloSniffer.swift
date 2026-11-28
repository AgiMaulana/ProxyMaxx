import NIOCore
import NIOTLS

/// Holds the first bytes of an intercepted tunnel until the client's ClientHello is
/// complete, then hands the outcome to the engine for the ALPN decision.
///
/// The MITM side must advertise only protocols the origin can actually speak (#80), and
/// mirror-negotiating that means the client's offer has to be read before its TLS
/// handshake is answered. This handler is installed while there is no TLS handler in the
/// pipeline yet, so it is the sole consumer of every tunnel byte: it buffers them (and
/// keeps buffering whatever straggles in while the engine decides), and once the
/// ClientHello is parsed — or proven absent — wakes the engine, which installs the TLS
/// handler with the right advertisement and replays the buffered bytes into it.
final class ClientHelloSniffer: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    /// Upper bound on what a ClientHello can plausibly occupy. Past it the sniffer stops
    /// waiting and decides from what it has, so a malformed peer cannot grow this buffer
    /// without limit; the resulting answer is treated as "no recognizable offer".
    private static let maximumClientHelloBytes = 32 * 1024

    private var buffered: ByteBuffer?
    private var decided = false
    private let onDecided: (ClientHelloSniffer, ClientHello.InspectResult) -> Void

    init(onDecided: @escaping (ClientHelloSniffer, ClientHello.InspectResult) -> Void) {
        self.onDecided = onDecided
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var chunk = unwrapInboundIn(data)
        var buffer = buffered ?? context.channel.allocator.buffer(capacity: 0)
        buffer.writeBuffer(&chunk)
        buffered = buffer

        // Bytes are never propagated: nothing downstream exists yet, and the engine
        // replays the whole buffer through the TLS handler once it is in place.
        guard !decided else { return }

        let outcome = ClientHello.inspect(buffer)
        switch outcome {
        case .complete, .notAClientHello:
            decided = true
            onDecided(self, outcome)
        case .needMore:
            if buffer.readableBytes > Self.maximumClientHelloBytes {
                decided = true
                onDecided(self, .notAClientHello)
            }
        }
    }

    /// Everything buffered so far, replayed by the engine into the TLS handler it just
    /// installed. The buffer must keep intact until then so bytes that arrive during the
    /// decision (an upstream dial, in the h2 case) are never lost.
    func takeBuffered() -> ByteBuffer? {
        defer { buffered = nil }
        return buffered
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Nothing downstream can handle errors while the sniffer is in place; the
        // connection is dead as far as a TLS tunnel is concerned.
        context.close(promise: nil)
    }
}

/// Observes which ALPN protocol an NIOSSL handler negotiated and reports it once.
///
/// NIOSSL does not surface the negotiated protocol through configuration or channel
/// options; it fires `TLSUserEvent.handshakeCompleted` down the pipeline, so an observer
/// beside the SSL handler is the read-back (#80). Bytes and other events pass through
/// untouched, and the observer removes itself after reporting so relays see no
/// intermediate hop.
final class ALPNObserver: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private var reported = false
    private let onResult: (Result<String?, Error>) -> Void

    init(onResult: @escaping (Result<String?, Error>) -> Void) {
        self.onResult = onResult
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted(let negotiated)? = event as? TLSUserEvent, !reported {
            reported = true
            onResult(.success(negotiated))
            context.pipeline.removeHandler(self, promise: nil)
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// A passthrough: the observer never consumes data, whatever the SSL handler emits.
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !reported {
            reported = true
            onResult(.failure(error))
        }
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !reported {
            reported = true
            onResult(.failure(ChannelError.ioOnClosedChannel))
        }
        context.fireChannelInactive()
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }
}
