import Foundation
import Darwin
import NIOCore

/// A SOCKS5 hop every upstream dial is tunnelled through (RFC 1928, no authentication).
///
/// Only `CONNECT` is used and the destination is always sent as a domain name, so the hop
/// resolves it and this machine never leaks a DNS lookup of its own.
public struct UpstreamSOCKS5: Sendable, Equatable, Codable {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Parse `host:port`, or a bare host meaning the usual SOCKS port, 1080.
    public init?(hostPort: String) {
        let trimmed = hostPort.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let (host, port) = TargetParser.parseHostPort(trimmed, defaultPort: 1080)
        guard (1...65535).contains(port) else { return nil }
        // A colon can only survive as an IPv6 literal; anything else with one is a value
        // like `:` or `host:` that `parseHostPort` handed back untouched.
        if host.contains(":") {
            var literal = in6_addr()
            guard host.withCString({ inet_pton(AF_INET6, $0, &literal) }) == 1 else { return nil }
        }
        guard !host.isEmpty else { return nil }
        self.host = host
        self.port = port
    }

    public var description: String { "\(host):\(port)" }
}

/// Negotiates the SOCKS5 tunnel on a freshly connected channel, then hands it over.
///
/// The handshake has to finish before anything else is written: a TLS handler installed
/// earlier would emit its ClientHello into the SOCKS greeting and the hop would read it as
/// a malformed request. So this handler goes in alone, and the caller's `then` closure —
/// which installs TLS and the real pipeline — runs only after the reply says the tunnel is
/// up. `RemovableChannelHandler` because the handler takes itself out at that point.
final class SOCKS5ClientHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum State {
        case greeting
        case request
        case established
    }

    private static let version: UInt8 = 0x05
    private static let methodNoAuthentication: UInt8 = 0x00
    private static let commandConnect: UInt8 = 0x01
    private static let addressDomain: UInt8 = 0x03

    private let targetHost: String
    private let targetPort: Int
    private let timeoutSeconds: Int
    private let then: (Channel) -> EventLoopFuture<Void>

    private var state: State = .greeting
    private var pending: ByteBuffer?
    private var timeoutTask: Scheduled<Void>?

    init(
        targetHost: String,
        targetPort: Int,
        timeoutSeconds: Int,
        then: @escaping (Channel) -> EventLoopFuture<Void>
    ) {
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.timeoutSeconds = timeoutSeconds
        self.then = then
    }

    func channelActive(context: ChannelHandlerContext) {
        // The TCP connect timeout is spent by now; the hop can still accept and never
        // answer, so the handshake gets its own deadline.
        timeoutTask = context.eventLoop.scheduleTask(in: .seconds(Int64(timeoutSeconds))) { [weak self, weak context] in
            guard let self, let context, self.state != .established else { return }
            self.fail(context: context)
        }
        send(context: context, bytes: [Self.version, 0x01, Self.methodNoAuthentication])
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard state != .established else { return }
        var incoming = unwrapInboundIn(data)
        var buffer = pending ?? context.channel.allocator.buffer(capacity: 0)
        buffer.writeBuffer(&incoming)
        pending = buffer
        advance(context: context)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        timeoutTask = nil
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }

    /// Parses as far as the reply has arrived. A partial reply stays buffered rather than
    /// being misread, the same discipline the listener applies to its own side.
    private func advance(context: ChannelHandlerContext) {
        guard var buffer = pending else { return }
        // Every byte a completed step consumed is gone; a step that cannot complete rewinds
        // and leaves the buffer for the next read.
        let start = buffer.readerIndex
        defer { pending = buffer }

        switch state {
        case .greeting:
            guard let version = buffer.readInteger(as: UInt8.self),
                  let method = buffer.readInteger(as: UInt8.self)
            else {
                buffer.moveReaderIndex(to: start)
                return
            }
            guard version == Self.version, method == Self.methodNoAuthentication else {
                pending = buffer
                fail(context: context)
                return
            }
            // A SOCKS address carries a one-byte length, so a longer name cannot be
            // expressed; fail rather than truncate to the wrong host.
            let hostBytes = Array(targetHost.utf8)
            guard hostBytes.count <= 255 else {
                pending = buffer
                fail(context: context)
                return
            }
            state = .request
            send(context: context, bytes: requestBytes(hostBytes))

        case .request:
            guard buffer.readableBytes >= 4,
                  let version = buffer.readInteger(as: UInt8.self),
                  let reply = buffer.readInteger(as: UInt8.self),
                  buffer.readInteger(as: UInt8.self) != nil,  // reserved
                  let addressType = buffer.readInteger(as: UInt8.self)
            else {
                buffer.moveReaderIndex(to: start)
                return
            }
            guard version == Self.version, reply == 0x00 else {
                pending = buffer
                fail(context: context)
                return
            }
            // Consume the bound address, whose length depends on the type it names.
            let addressLength: Int
            switch addressType {
            case 0x01: addressLength = 4
            case 0x04: addressLength = 16
            case Self.addressDomain:
                guard let length = buffer.readInteger(as: UInt8.self) else {
                    buffer.moveReaderIndex(to: start)
                    return
                }
                addressLength = Int(length)
            default:
                pending = buffer
                fail(context: context)
                return
            }
            guard buffer.readableBytes >= addressLength + 2 else {
                buffer.moveReaderIndex(to: start)
                return
            }
            buffer.moveReaderIndex(forwardBy: addressLength + 2)
            pending = buffer
            establish(context: context)

        case .established:
            break
        }
    }

    private func requestBytes(_ host: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = [Self.version, Self.commandConnect, 0x00, Self.addressDomain]
        bytes.append(UInt8(host.count))
        bytes.append(contentsOf: host)
        bytes.append(UInt8(targetPort >> 8))
        bytes.append(UInt8(targetPort & 0xFF))
        return bytes
    }

    private func establish(context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        timeoutTask = nil
        state = .established
        let channel = context.channel
        let remainder = pending
        pending = nil
        let then = self.then
        channel.pipeline.removeHandler(self).flatMap { _ -> EventLoopFuture<Void> in
            // Installed first, replayed second: a remainder means the origin spoke before
            // the caller's handlers existed, and they must be in place to receive it.
            then(channel).map {
                // The hop owes nothing after its reply, so a remainder means the origin
                // spoke first; it belongs to whatever the caller just installed.
                if let remainder, remainder.readableBytes > 0 {
                    channel.pipeline.fireChannelRead(NIOAny(remainder))
                }
            }
        }.whenFailure { _ in
            channel.close(promise: nil)
        }
    }

    private func send(context: ChannelHandlerContext, bytes: [UInt8]) {
        var buffer = context.channel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }

    private func fail(context: ChannelHandlerContext) {
        timeoutTask?.cancel()
        timeoutTask = nil
        context.close(promise: nil)
    }
}
