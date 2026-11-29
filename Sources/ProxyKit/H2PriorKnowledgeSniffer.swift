import NIOCore

/// Detects the HTTP/2 prior-knowledge connection preface on the direct listener (#98).
///
/// A client that speaks h2 to the proxy itself opens the connection with the RFC 7540
/// §3.5 preface — `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` — before anything else. The direct
/// leg otherwise carries HTTP/1.1, which the codec stack below this sniffer parses, so
/// the preface must be recognized — and everything after it protected from the HTTP/1.1
/// decoder — before the h1 pipeline ever sees a byte.
///
/// The discipline mirrors `ClientHelloSniffer`: bytes are buffered and never propagated
/// while the decision is pending, and once the preface is recognized the engine rebuilds
/// the pipeline and replays the buffered bytes into it. A client that is not speaking h2
/// keeps exactly the HTTP/1.1 path it always had: the sniffer hands what it buffered to
/// the codecs byte-for-byte and removes itself, with no engine involvement, so enabling
/// the feature changes nothing observable for an existing h1 client.
final class H2PriorKnowledgeSniffer: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    /// RFC 7540 §3.5: the 24-byte connection preface every h2 client sends first.
    static let prefaceBytes: [UInt8] = Array("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

    private var buffered: ByteBuffer?
    private var decided = false
    /// Whether the h1 replay already ran; afterwards, straggling bytes pass straight
    /// through to the codecs below.
    private var replayed = false
    private let onHTTP2: (H2PriorKnowledgeSniffer) -> Void

    init(onHTTP2: @escaping (H2PriorKnowledgeSniffer) -> Void) {
        self.onHTTP2 = onHTTP2
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // The h1 fallback runs inline (the codecs sit directly below and stay put), so
        // bytes that straggle in after it go straight through.
        if decided, replayed {
            context.fireChannelRead(data)
            return
        }

        var chunk = unwrapInboundIn(data)
        var buffer = buffered ?? context.channel.allocator.buffer(capacity: 0)
        buffer.writeBuffer(&chunk)
        buffered = buffer

        guard !decided else { return }
        // Bytes are never propagated: nothing downstream may see them until the decision.

        let readable = buffer.getBytes(
            at: buffer.readerIndex,
            length: min(buffer.readableBytes, Self.prefaceBytes.count)
        ) ?? []
        // Compare against the first `readable.count` bytes of the preface, not with
        // `starts(with:)`: a short chunk cannot "start with" a longer sequence, and
        // `PRI ` — the h2 preface's own opening — must hold the decision, not take
        // the h1 fallback before the next byte settles it.
        if readable.elementsEqual(Self.prefaceBytes.prefix(readable.count)) {
            if readable.count == Self.prefaceBytes.count {
                decided = true
                onHTTP2(self)
            }
            // A strict prefix of the preface: keep waiting — `PRI ` alone is not proof,
            // and the next byte decides.
        } else {
            decided = true
            resumeHTTP1(context: context)
        }
    }

    /// The HTTP/1.1 fallback, completed by the sniffer itself: hand everything buffered
    /// to the untouched codec stack below and leave the pipeline. Running inline keeps
    /// the h1 path byte-exact and free of engine reconfiguration that could race the
    /// read that just decided.
    private func resumeHTTP1(context: ChannelHandlerContext) {
        replayed = true
        if let buffer = buffered {
            // The buffer was only ever inspected (never consumed), so every byte since
            // the connection opened is still readable and goes down as-is.
            context.fireChannelRead(NIOAny(buffer))
        }
        buffered = nil
        context.pipeline.removeHandler(self, promise: nil)
    }

    /// Everything buffered so far, replayed by the engine into the h2 handler it just
    /// installed. The buffer must stay intact until then, so bytes that arrive during
    /// the pipeline switch (the client's SETTINGS frame, typically) are never lost.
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
        // Nothing downstream can handle errors while the decision is pending.
        context.close(promise: nil)
    }
}
