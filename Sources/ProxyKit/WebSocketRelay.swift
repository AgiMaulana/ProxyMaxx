import Foundation
import NIOCore
import FlowKit

/// Relays a connection that upgraded to WebSocket, records the frames it carries, and
/// writes frames the tool pushes onto it.
///
/// Forwarding stays verbatim: the proxy does not need to understand extensions or
/// permessage-deflate, and the parser only observes a copy. A pushed frame is the one
/// exception — it is framed here, in this relay's direction, so the mask bit is right.
final class WebSocketRelayHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    let direction: WebSocketMessage.Direction
    private let recorder: FlowRecorder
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

    init(direction: WebSocketMessage.Direction, recorder: FlowRecorder) {
        self.direction = direction
        self.recorder = recorder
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

        lock.lock()
        if let peer = peerChannel, !isClosed {
            lock.unlock()
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
        } else {
            pending.append(buffer)
            lock.unlock()
        }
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
