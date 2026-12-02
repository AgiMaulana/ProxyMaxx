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

    /// What one parse attempt settled.
    private enum Step {
        /// Not enough bytes yet; the reader was rewound and the next read completes it.
        case incomplete
        /// The step finished and the handler state moved on.
        case progressed
        /// The reply is whole: hand the channel over, keeping whatever followed it.
        case established
        /// The hop answered something this client cannot use.
        case rejected
    }

    /// Parses as far as the reply has arrived. A partial reply stays buffered rather than
    /// being misread, the same discipline the listener applies to its own side.
    private func advance(context: ChannelHandlerContext) {
        guard var buffer = pending else { return }
        let start = buffer.readerIndex
        let step: Step
        switch state {
        case .greeting:
            step = readGreeting(context: context, from: &buffer)
        case .request:
            step = readReply(context: context, from: &buffer)
        case .established:
            return
        }
        // The buffer is stored before the hand-over, so `establish` sees a remainder that
        // excludes the reply rather than the bytes this step already consumed.
        switch step {
        case .incomplete:
            buffer.moveReaderIndex(to: start)
            pending = buffer
        case .progressed:
            pending = buffer
        case .established:
            pending = buffer
            establish(context: context)
        case .rejected:
            pending = nil
            fail(context: context)
        }
    }

    /// The two-byte method selection, answered with the request if the hop took no-auth.
    private func readGreeting(context: ChannelHandlerContext, from buffer: inout ByteBuffer) -> Step {
        guard let version = buffer.readInteger(as: UInt8.self),
              let method = buffer.readInteger(as: UInt8.self)
        else { return .incomplete }
        guard version == Self.version, method == Self.methodNoAuthentication else { return .rejected }
        // A SOCKS address carries a one-byte length, so a longer name cannot be expressed;
        // fail rather than truncate to the wrong host.
        let hostBytes = Array(targetHost.utf8)
        guard hostBytes.count <= 255 else { return .rejected }
        state = .request
        send(context: context, bytes: requestBytes(hostBytes))
        return .progressed
    }

    /// What the bound-address field of a CONNECT reply looks like.
    private enum BoundAddress {
        /// The address bytes plus the two port bytes still owed.
        case length(Int)
        /// A domain address whose length byte has not arrived yet.
        case needMore
        /// An address type this client cannot skip.
        case unsupported
    }

    /// The CONNECT reply: a version, a status, and a bound address whose length varies.
    private func readReply(context: ChannelHandlerContext, from buffer: inout ByteBuffer) -> Step {
        guard let version = buffer.readInteger(as: UInt8.self),
              let reply = buffer.readInteger(as: UInt8.self),
              buffer.readInteger(as: UInt8.self) != nil,  // reserved
              let addressType = buffer.readInteger(as: UInt8.self)
        else { return .incomplete }
        guard version == Self.version, reply == 0x00 else { return .rejected }
        switch boundAddressLength(addressType, from: &buffer) {
        case .length(let length):
            guard buffer.readableBytes >= length + 2 else { return .incomplete }
            buffer.moveReaderIndex(forwardBy: length + 2)
            return .established
        case .needMore:
            return .incomplete
        case .unsupported:
            return .rejected
        }
    }

    /// The address bytes still owed for `addressType`, or why they cannot be skipped.
    private func boundAddressLength(_ addressType: UInt8, from buffer: inout ByteBuffer) -> BoundAddress {
        switch addressType {
        case 0x01: return .length(4)
        case 0x04: return .length(16)
        case Self.addressDomain:
            guard let length = buffer.readInteger(as: UInt8.self) else { return .needMore }
            return .length(Int(length))
        default: return .unsupported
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
