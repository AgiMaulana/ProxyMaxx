import Foundation
import NIOCore
import FlowKit
import RuleKit

/// Everything a WebSocket rule script needs about the connection it runs on.
///
/// The rules are the ones that matched the handshake, captured when the relay was
/// installed: an edited rule takes effect on the next connection rather than halfway
/// through a live one.
struct WebSocketScriptContext {
    let flowID: UUID
    let connectionID: String
    let host: String
    let rules: [WebSocketRule]
    let runtime: WebSocketScriptRuntime
    let onDiagnostic: @Sendable (String) -> Void
}

/// Relays a connection that upgraded to WebSocket, records the frames it carries, and
/// writes frames the tool pushes onto it.
///
/// With no WebSocket rule the forwarding stays verbatim: the proxy does not need to
/// understand extensions or permessage-deflate, and the parser only observes a copy. A
/// rule opts the connection into the inspecting path, where a message is assembled from
/// its fragments, run through the script off the event loop, and written back re-framed.
/// A pushed frame is the other exception — it is framed here too, in this relay's
/// direction, so the mask bit is right.
final class WebSocketRelayHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    let direction: WebSocketMessage.Direction
    private let recorder: FlowRecorder
    private let scripting: WebSocketScriptContext?
    private let lock = NSLock()
    private var peerChannel: Channel?
    /// Bytes that arrived before the peer was wired up, flushed as soon as it is.
    private var pending: [ByteBuffer] = []
    private var parser = WebSocketFrameParser()
    private var isClosed = false
    /// Called once when either end goes away, so the engine drops the connection from
    /// the list a push can address.
    private var closeHandler: (() -> Void)?
    private var hasNotifiedClose = false

    // Inspecting path state. All of it is touched only from `readBuffer`, which runs on
    // this channel's event loop, and from the script queue it serialises onto.
    private let scriptQueue = DispatchQueue(label: "com.proxymaxx.websocket.rules")
    /// Opcode of the message being assembled; nil when no fragments are pending.
    private var messageOpcode: UInt8?
    private var messagePayload = Data()
    private var messageCompressed = false
    /// Set once a frame broke the parse cap: the rest of this connection forwards as-is.
    private var isPassthrough = false
    private var hasReportedBypass = false

    init(
        direction: WebSocketMessage.Direction,
        recorder: FlowRecorder,
        scripting: WebSocketScriptContext? = nil
    ) {
        self.direction = direction
        self.recorder = recorder
        self.scripting = scripting
    }

    var peer: Channel? {
        get {
            lock.lock(); defer { lock.unlock() }
            return peerChannel
        }
        set {
            lock.lock()
            peerChannel = newValue
            let buffered = pending
            pending.removeAll()
            lock.unlock()
            guard let newValue else { return }
            for buffer in buffered {
                newValue.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
            }
        }
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !isClosed && peerChannel?.isActive == true
    }

    func onClose(_ handler: @escaping () -> Void) {
        lock.lock()
        closeHandler = handler
        lock.unlock()
    }

    /// Write a frame onto the receiving side of this direction.
    ///
    /// Returns false when the connection is gone: a push that races a close must be a
    /// reported failure, never a write to a stale channel or a crash. The frame is
    /// recorded with `isInjected` so the inspector shows what the proxy produced.
    @discardableResult
    func inject(opcode: UInt8, payload: Data) -> Bool {
        lock.lock()
        guard !isClosed, let peer = peerChannel, peer.isActive else {
            lock.unlock()
            return false
        }
        lock.unlock()

        let bytes = WebSocketFrame.encode(
            opcode: opcode,
            payload: payload,
            masked: direction == .clientToServer
        )
        // NIO channel writes are not thread-safe, and a push arrives from the UI or the
        // IPC consumer's thread rather than this channel's event loop.
        peer.eventLoop.execute {
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(bytes)), promise: nil)
        }
        recorder.appendWebSocketMessage(
            WebSocketMessage(
                direction: direction,
                opcode: WebSocketFrame.name(forOpcode: opcode),
                isFinal: true,
                payload: payload,
                isInjected: true
            )
        )
        return true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        guard scripting != nil else {
            observe(buffer)
            forward(buffer)
            return
        }
        inspect(buffer)
    }

    func channelInactive(context: ChannelHandlerContext) {
        peer?.close(promise: nil)
        markClosed()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        peer?.close(promise: nil)
        context.close(promise: nil)
        markClosed()
    }

    // MARK: - Verbatim path

    /// Record the frames in a copy of the bytes on their way through.
    private func observe(_ buffer: ByteBuffer) {
        for frame in parser.consume(buffer) {
            recorder.appendWebSocketMessage(
                WebSocketMessage(
                    direction: direction,
                    opcode: WebSocketFrame.name(forOpcode: frame.opcode),
                    isFinal: frame.isFinal,
                    payload: frame.payload
                )
            )
        }
    }

    private func forward(_ buffer: ByteBuffer) {
        lock.lock()
        if let peer = peerChannel, !isClosed {
            lock.unlock()
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
        } else {
            pending.append(buffer)
            lock.unlock()
        }
    }

    // MARK: - Inspecting path

    /// Assemble messages, run the matching rule off the event loop, write the outcome.
    ///
    /// Every write on this path rides the script queue even when no rule matched, so a
    /// scripted message can never overtake one that arrived before it.
    private func inspect(_ buffer: ByteBuffer) {
        guard !isPassthrough else {
            // Bytes after the bypass still ride the queue: writes already enqueued for
            // the frames before them have not been submitted yet.
            var bytes: [UInt8] = []
            bytes.reserveCapacity(buffer.readableBytes)
            bytes.append(contentsOf: buffer.readableBytesView)
            enqueue { $0.writeRaw(bytes) }
            return
        }

        let frames = parser.consume(buffer)
        if parser.isDisabled {
            // The parser stopped at a frame over the cap. Its bytes are still buffered;
            // hand them, and the rest of the connection, back to the verbatim path.
            isPassthrough = true
            let buffered = parser.drainBuffered()
            // A message already being assembled is written first, so the peer never sees
            // the tail of the connection before the frames that preceded the huge one.
            if messageOpcode != nil {
                let partial = takeMessage()
                enqueue { relay in
                    relay.write(OutboundFrame(
                        opcode: partial.opcode,
                        payload: partial.payload,
                        isCompressed: partial.isCompressed,
                        scriptedBy: nil,
                        isDropped: false,
                        isInjected: false
                    ))
                }
            }
            if !buffered.isEmpty {
                enqueue { $0.writeRaw(buffered) }
            }
            reportBypass("a frame over the \(WebSocketFrameParser.maximumFrameBytes) byte cap")
            return
        }

        for frame in frames {
            switch frame.opcode {
            case 0x8, 0x9, 0xA:
                // Control frames are never scripted on their own. They are written in
                // order with the data messages around them, which is why they still hop
                // through the queue.
                enqueue { $0.write(OutboundFrame(
                    opcode: frame.opcode,
                    payload: frame.payload,
                    isCompressed: false,
                    scriptedBy: nil,
                    isDropped: false,
                    isInjected: false
                )) }
            case 0x0:
                guard messageOpcode != nil else {
                    enqueue { $0.write(OutboundFrame(
                        opcode: frame.opcode,
                        payload: frame.payload,
                        isCompressed: frame.isCompressed,
                        scriptedBy: nil,
                        isDropped: false,
                        isInjected: false
                    )) }
                    continue
                }
                messagePayload.append(frame.payload)
                if frame.isFinal {
                    let completed = takeMessage()
                    enqueue { $0.script(completed) }
                }
            case 0x1, 0x2:
                // A new message that starts while fragments are pending means the peer
                // sent a malformed sequence; forward what was collected and start over
                // rather than holding bytes hostage.
                if messageOpcode != nil {
                    let abandoned = takeMessage()
                    enqueue { $0.script(abandoned) }
                }
                messageOpcode = frame.opcode
                messagePayload = frame.payload
                messageCompressed = frame.isCompressed
                if frame.isFinal {
                    let completed = takeMessage()
                    enqueue { $0.script(completed) }
                }
            default:
                enqueue { $0.write(OutboundFrame(
                    opcode: frame.opcode,
                    payload: frame.payload,
                    isCompressed: frame.isCompressed,
                    scriptedBy: nil,
                    isDropped: false,
                    isInjected: false
                )) }
            }
        }
    }

    private struct AssembledMessage {
        let opcode: UInt8
        let payload: Data
        let isCompressed: Bool
    }

    private func takeMessage() -> AssembledMessage {
        let message = AssembledMessage(
            opcode: messageOpcode ?? 0x1,
            payload: messagePayload,
            isCompressed: messageCompressed
        )
        messageOpcode = nil
        messagePayload = Data()
        messageCompressed = false
        return message
    }

    private func enqueue(_ work: @escaping (WebSocketRelayHandler) -> Void) {
        scriptQueue.async { [weak self] in
            guard let self else { return }
            work(self)
        }
    }

    /// One frame this direction writes to its peer, with what to record about it.
    private struct OutboundFrame {
        let opcode: UInt8
        let payload: Data
        /// RSV1 on the wire: a rewritten compressed message is re-emitted compressed.
        let isCompressed: Bool
        let scriptedBy: String?
        let isDropped: Bool
        let isInjected: Bool
    }

    /// Run the matching rule over one logical message and write the result.
    ///
    /// Called on the script queue only.
    private func script(_ message: AssembledMessage) {
        guard let scripting else { return }
        let opcodeName = WebSocketFrame.name(forOpcode: message.opcode)

        guard let rule = WebSocketRuleMatcher.firstMatch(
            in: scripting.rules,
            direction: direction,
            opcode: opcodeName
        ) else {
            write(OutboundFrame(
                opcode: message.opcode,
                payload: message.payload,
                isCompressed: message.isCompressed,
                scriptedBy: nil,
                isDropped: false,
                isInjected: false
            ))
            return
        }

        // A message over the cap is never scripted: holding it would cost more memory
        // than the cap exists to bound, and the peer still needs the bytes.
        guard message.payload.count <= WebSocketFrameParser.maximumFrameBytes else {
            reportBypass("a \(message.payload.count) byte message on a scripted connection")
            write(OutboundFrame(
                opcode: message.opcode,
                payload: message.payload,
                isCompressed: message.isCompressed,
                scriptedBy: nil,
                isDropped: false,
                isInjected: false
            ))
            return
        }

        let plaintext: Data
        if message.isCompressed {
            guard let inflated = ContentDecoding.inflatePermessageDeflate(message.payload) else {
                scripting.onDiagnostic(
                    "WebSocket rule \"\(rule.displayName)\" skipped a message it could not inflate [\(scripting.host)]"
                )
                write(OutboundFrame(
                    opcode: message.opcode,
                    payload: message.payload,
                    isCompressed: true,
                    scriptedBy: nil,
                    isDropped: false,
                    isInjected: false
                ))
                return
            }
            plaintext = inflated
        } else {
            plaintext = message.payload
        }

        let frame = WebSocketScriptFrame(
            direction: direction,
            opcode: opcodeName,
            isFinal: true,
            payload: plaintext,
            flowID: scripting.flowID,
            connectionID: scripting.connectionID
        )

        switch scripting.runtime.evaluate(rule: rule, frame: frame) { line in
            scripting.onDiagnostic("WebSocket rule \"\(rule.displayName)\": \(line)")
        } {
        case .failure(let error):
            scripting.onDiagnostic(
                "WebSocket rule \"\(rule.displayName)\" failed [\(scripting.host)]: \(error.message)"
            )
            write(OutboundFrame(
                opcode: message.opcode,
                payload: message.payload,
                isCompressed: message.isCompressed,
                scriptedBy: nil,
                isDropped: false,
                isInjected: false
            ))
        case .success(let decision):
            for synthetic in decision.send {
                write(OutboundFrame(
                    opcode: synthetic.opcode,
                    payload: synthetic.payload,
                    isCompressed: false,
                    scriptedBy: rule.displayName,
                    isDropped: false,
                    isInjected: true
                ))
            }
            guard decision.forwards else {
                write(OutboundFrame(
                    opcode: message.opcode,
                    payload: plaintext,
                    isCompressed: false,
                    scriptedBy: rule.displayName,
                    isDropped: true,
                    isInjected: false
                ))
                return
            }
            guard let rewritten = decision.payload else {
                write(OutboundFrame(
                    opcode: message.opcode,
                    payload: message.payload,
                    isCompressed: message.isCompressed,
                    scriptedBy: rule.displayName,
                    isDropped: false,
                    isInjected: false
                ))
                return
            }
            // A compressed message stays compressed: an uncompressed one would leave the
            // peer's inflate window behind on a context-takeover connection. Stored
            // blocks put exactly the plaintext back into that window without a
            // compressor.
            write(OutboundFrame(
                opcode: message.opcode,
                payload: message.isCompressed
                    ? WebSocketCompression.storedBlocks(rewritten)
                    : rewritten,
                isCompressed: message.isCompressed,
                scriptedBy: rule.displayName,
                isDropped: false,
                isInjected: false
            ))
        }
    }

    /// Frame, write, and record one frame. Called on the script queue only.
    private func write(_ frame: OutboundFrame) {
        if !frame.isDropped {
            let bytes = WebSocketFrame.encode(
                opcode: frame.opcode,
                payload: frame.payload,
                masked: direction == .clientToServer,
                isCompressed: frame.isCompressed
            )
            if let peer = livePeer {
                // Submitting from one serial queue keeps the frames in arrival order.
                peer.eventLoop.execute {
                    peer.writeAndFlush(NIOAny(IOData.byteBuffer(bytes)), promise: nil)
                }
            }
        }

        recorder.appendWebSocketMessage(
            WebSocketMessage(
                direction: direction,
                opcode: WebSocketFrame.name(forOpcode: frame.opcode),
                isFinal: true,
                payload: frame.payload,
                isInjected: frame.isInjected ? true : nil,
                scriptedBy: frame.scriptedBy,
                isDropped: frame.isDropped ? true : nil
            )
        )
    }

    /// Write bytes the parser could not frame. Called on the script queue only.
    private func writeRaw(_ bytes: [UInt8]) {
        guard let peer = livePeer else { return }
        let buffer = ByteBufferAllocator().buffer(bytes: bytes)
        peer.eventLoop.execute {
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
        }
    }

    private var livePeer: Channel? {
        lock.lock(); defer { lock.unlock() }
        guard !isClosed, let peer = peerChannel, peer.isActive else { return nil }
        return peer
    }

    private func reportBypass(_ reason: String) {
        lock.lock()
        let alreadyReported = hasReportedBypass
        hasReportedBypass = true
        lock.unlock()
        guard !alreadyReported, let scripting else { return }
        scripting.onDiagnostic(
            "WebSocket rules stopped on \(scripting.host) after \(reason); the connection continues unscripted"
        )
    }

    private func markClosed() {
        lock.lock()
        isClosed = true
        let handler = hasNotifiedClose ? nil : closeHandler
        hasNotifiedClose = true
        closeHandler = nil
        lock.unlock()
        handler?()
    }
}
