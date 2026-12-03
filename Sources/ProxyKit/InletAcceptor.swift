import Foundation
import NIOCore
import NIOSSL
import NIOHTTP1
import FlowKit
import RuleKit

/// One Reverse Proxy listener that is actually serving: the rule behind it and the port
/// it bound, which differs from the rule's when the rule asked for a free one.
final class InletBinding: @unchecked Sendable {
    let rule: InletRule
    /// Resolved once when the listener binds. Nil when the entry names no certificate or
    /// its file could not be read; the listener then dials with the default TLS context.
    let clientIdentity: UpstreamClientIdentity?
    private let lock = NSLock()
    private var _localPort: Int

    init(rule: InletRule, localPort: Int, clientIdentity: UpstreamClientIdentity?) {
        self.rule = rule
        self.clientIdentity = clientIdentity
        self._localPort = localPort
    }

    /// The bound port. Written once, after `bind` returns and before the first client is
    /// accepted, then read on every connection.
    var localPort: Int {
        get { lock.lock(); defer { lock.unlock() }; return _localPort }
        set { lock.lock(); _localPort = newValue; lock.unlock() }
    }
}

/// Classifies the first bytes of a Reverse Proxy connection and hands it to the engine.
///
/// A reverse-proxy client speaks the origin's protocol directly — there is no `CONNECT`
/// and no proxy handshake to read. TLS announces itself with a handshake record, exactly
/// as `SOCKS5Handler` classifies its tunnel, so the first byte decides between the TLS
/// (MITM) path and the plaintext HTTP path. Nothing is propagated until the decision, and
/// the buffered bytes are replayed into the pipeline the engine installs.
final class InletAcceptor: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    /// First byte of a TLS record carrying a handshake.
    private static let tlsHandshakeRecord: UInt8 = 0x16

    /// Held weakly: a handler lives in a child pipeline, and holding the engine strongly
    /// would let an event loop become its last owner.
    private weak var engine: ProxyEngine?
    private let binding: InletBinding
    private let clientApp: ClientApp?
    private var pending: ByteBuffer?
    private var decided = false

    init(engine: ProxyEngine, binding: InletBinding, clientApp: ClientApp?) {
        self.engine = engine
        self.binding = binding
        self.clientApp = clientApp
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if decided {
            // The engine took over and replays what it holds; a straggler belongs to the
            // pipeline it installed.
            context.fireChannelRead(data)
            return
        }
        var chunk = unwrapInboundIn(data)
        var buffer = pending ?? context.channel.allocator.buffer(capacity: 0)
        buffer.writeBuffer(&chunk)
        pending = buffer

        guard let engine else {
            context.close(promise: nil)
            return
        }
        guard let first = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self) else { return }
        decided = true
        let isTLS = first == Self.tlsHandshakeRecord
        // Reading stops until the new pipeline exists, so bytes that arrive during the
        // switch stay in the socket rather than reach a handler that is leaving.
        context.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
        // Held strongly by the replay closure on purpose: the engine removes this
        // handler before it asks for the bytes, so a weak capture would have been
        // released and the request prefix would vanish.
        engine.beginInlet(
            channel: context.channel,
            binding: binding,
            clientApp: clientApp,
            isTLS: isTLS,
            replay: { self.takePending() }
        )
    }

    /// The bytes buffered so far, handed over once. Deliberately not cleared until the
    /// engine asks: anything that arrives during tunnel setup joins them.
    func takePending() -> ByteBuffer? {
        defer { pending = nil }
        return pending
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        engine?.emit(.diagnostic("reverse proxy connection error [\(binding.rule.displayName)]: \(error)"))
        context.close(promise: nil)
    }
}
