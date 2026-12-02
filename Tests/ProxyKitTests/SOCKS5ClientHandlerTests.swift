import XCTest
import NIOCore
import NIOEmbedded
import NIOPosix
@testable import ProxyKit

/// The client-side SOCKS5 negotiation, driven byte by byte without a socket.
///
/// The integration suite proves the hop works end to end; these pin the parts a live hop
/// rarely shows: a reply split across reads, a hop that refuses, and every bound-address
/// shape a reply may carry.
final class SOCKS5ClientHandlerTests: XCTestCase {

    /// Every parse attempt either completes or rewinds, so a reply delivered in pieces
    /// must reach the same place as one delivered whole.
    func testReplySplitAcrossReadsIsReassembled() throws {
        let (channel, handover) = try makeChannel(target: "example.com", port: 443)

        try writeInbound(channel, [0x05, 0x00])
        XCTAssertEqual(try readOutbound(channel), connectRequest(host: "example.com", port: 443))

        // Version, success, reserved, IPv4, then the address one byte at a time.
        try writeInbound(channel, [0x05])
        try writeInbound(channel, [0x00])
        try writeInbound(channel, [0x00, 0x01])
        XCTAssertFalse(handover.installed, "a half-delivered reply must not establish the tunnel")
        try writeInbound(channel, [127, 0, 0, 1, 0x1F])
        XCTAssertFalse(handover.installed, "the bound port is still owed")
        try writeInbound(channel, [0x90])

        XCTAssertTrue(handover.installed, "the complete reply establishes the tunnel")
    }

    func testDomainAndIPv6BoundAddressesAreSkipped() throws {
        // A hop that binds a domain is what the listener answers; an IPv6 one is what a
        // dual-stack hop answers. Both must be consumed, not mistaken for payload.
        for (name, reply) in [
            ("domain", [0x05, 0x00, 0x00, 0x03, 0x09] + Array("localhost".utf8) + [0x1F, 0x90]),
            ("ipv6", [0x05, 0x00, 0x00, 0x04] + Array(repeating: 0, count: 16) + [0x1F, 0x90])
        ] {
            let (channel, handover) = try makeChannel(target: "example.com", port: 443)
            try writeInbound(channel, [0x05, 0x00])
            try writeInbound(channel, reply)
            XCTAssertTrue(handover.installed, "\(name) bound address must establish the tunnel")
        }
    }

    /// Bytes the hop sent after its reply belong to whatever the caller installs, so they
    /// are replayed rather than dropped.
    func testPayloadAfterTheReplyIsHandedOver() throws {
        let (channel, handover) = try makeChannel(target: "example.com", port: 443)
        try writeInbound(channel, [0x05, 0x00])
        try writeInbound(channel, [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x1F, 0x90] + Array("early".utf8))

        XCTAssertTrue(handover.installed)
        let remainder = try XCTUnwrap(handover.remainder)
        XCTAssertEqual(String(bytes: remainder.readableBytesView, encoding: .utf8), "early")
    }

    /// A hop that will not take no-auth must fail the dial, not leave it waiting.
    func testRefusedMethodFailsTheDial() throws {
        let (channel, _) = try makeChannel(target: "example.com", port: 443)
        try writeInbound(channel, [0x05, 0xFF])
        XCTAssertFalse(channel.isActive)
    }

    /// Status 0x05 is the hop reporting its own dial failed.
    func testRefusedConnectFailsTheDial() throws {
        let (channel, _) = try makeChannel(target: "example.com", port: 443)
        try writeInbound(channel, [0x05, 0x00])
        try writeInbound(channel, [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        XCTAssertFalse(channel.isActive)
    }

    func testUnsupportedBoundAddressTypeFailsTheDial() throws {
        let (channel, _) = try makeChannel(target: "example.com", port: 443)
        try writeInbound(channel, [0x05, 0x00])
        try writeInbound(channel, [0x05, 0x00, 0x00, 0x07])
        XCTAssertFalse(channel.isActive)
    }

    /// SOCKS carries the destination as a name, so the hop resolves it — which is the
    /// reason this exists at all.
    func testRequestCarriesTheDestinationAsAName() throws {
        let (channel, _) = try makeChannel(target: "internal.example.test", port: 8443)
        try writeInbound(channel, [0x05, 0x00])
        let request = try XCTUnwrap(try readOutbound(channel))
        let bytes = Array(request.readableBytesView)
        XCTAssertEqual(bytes[0], 0x05)
        XCTAssertEqual(bytes[3], 0x03, "ATYP must be a domain, not an address literal")
        XCTAssertEqual(bytes[4], 21)
        XCTAssertEqual(String(bytes: bytes[5..<26], encoding: .utf8), "internal.example.test")
        XCTAssertEqual(Array(bytes[26..<28]), [0x20, 0xFB], "8443 big-endian")
    }

    // MARK: - Helpers

    private func makeChannel(target: String, port: Int) throws -> (EmbeddedChannel, TestHandover) {
        let handover = TestHandover()
        let handler = SOCKS5ClientHandler(
            targetHost: target,
            targetPort: port,
            timeoutSeconds: 5
        ) { channel in
            handover.installed = true
            // Stand in for the real upstream stack: the handler replays what the hop sent
            // after its reply, and this is what has to receive it.
            return channel.pipeline.addHandler(handover)
        }
        let channel = EmbeddedChannel(handler: handler)
        _ = try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1080))
        // The greeting goes out on connect; every test starts after it.
        _ = try channel.readOutbound(as: ByteBuffer.self)
        return (channel, handover)
    }

    private func connectRequest(host: String, port: Int) -> ByteBuffer {
        let name = Array(host.utf8)
        return buffer([0x05, 0x01, 0x00, 0x03, UInt8(name.count)] + name
            + [UInt8(port >> 8), UInt8(port & 0xFF)])
    }

    private func buffer(_ bytes: [UInt8]) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        return buffer
    }

    private func writeInbound(_ channel: EmbeddedChannel, _ bytes: [UInt8]) throws {
        try channel.writeInbound(buffer(bytes))
    }

    private func readOutbound(_ channel: EmbeddedChannel) throws -> ByteBuffer? {
        try channel.readOutbound(as: ByteBuffer.self)
    }
}

/// Stands in for the caller's own handlers: records that the tunnel came up, and any
/// bytes the hop sent ahead of that.
private final class TestHandover: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    var installed = false
    var remainder: ByteBuffer?

    func handlerAdded(context: ChannelHandlerContext) {
        installed = true
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        remainder = unwrapInboundIn(data)
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }
}
