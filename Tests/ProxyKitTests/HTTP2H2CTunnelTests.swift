import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOEmbedded
import NIOHTTP1
import NIOHTTP2
import NIOHPACK
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// h2c prior-knowledge tunnels (#99): a client that opens a plaintext tunnel — HTTP
/// CONNECT with the host excluded from SSL Proxying, or SOCKS5 to a non-TLS target —
/// and speaks the RFC 7540 §3.5 preface into it gets the same per-stream decode the
/// MITM leg gives ALPN-negotiated h2, tagged `isIntercepted == false` because no TLS
/// was ever terminated. Tunnels that are not h2c keep the verbatim relay byte-for-byte:
/// the decision is per connection, from the client's first bytes, with the origin's
/// side held until the decision so a speak-first protocol is never starved of its
/// greeting.
final class HTTP2H2CTunnelTests: XCTestCase {
    // MARK: - Settle-path units

    /// `fallbackIfNoClientBytes` settles only a sniffer that has never seen a byte;
    /// anything else stays with whichever decision got there first.
    func testFallbackIfNoClientBytesSettlesOnlySilentSniffers() throws {
        let silent = H2PriorKnowledgeSniffer { _ in }
        XCTAssertTrue(silent.awaitingFirstClientByte)
        XCTAssertTrue(silent.fallbackIfNoClientBytes(), "a silent sniffer is settled by the origin-side release")
        XCTAssertFalse(silent.fallbackIfNoClientBytes(), "the settle is one-shot")

        // A buffered prefix means client bytes exist: the origin side must keep waiting.
        let spoken = H2PriorKnowledgeSniffer { _ in }
        let spokenChannel = EmbeddedChannel(handler: spoken)
        defer { _ = try? spokenChannel.finish() }
        var partial = spokenChannel.allocator.buffer(capacity: 8)
        partial.writeString("PRI ")
        try spokenChannel.writeInbound(partial)
        XCTAssertFalse(spoken.awaitingFirstClientByte)
        XCTAssertFalse(spoken.fallbackIfNoClientBytes(), "a partial preface holds the decision open")

        let diverged = H2PriorKnowledgeSniffer { _ in }
        let divergedChannel = EmbeddedChannel(handler: diverged)
        defer { _ = try? divergedChannel.finish() }
        var hello = divergedChannel.allocator.buffer(capacity: 16)
        hello.writeString("GET / HTTP/1.1\r\n\r\n")
        try divergedChannel.writeInbound(hello)
        XCTAssertFalse(diverged.fallbackIfNoClientBytes(), "a decided sniffer is never re-settled")
    }

    /// The origin-side release runs the sniffer's fallback: the sniffer leaves the
    /// pipeline (via the engine hook), so nothing holds the client leg back.
    func testSnifferOnFallbackFiresOnDivergenceNotOnH2() throws {
        var fallbackCount = 0
        let sniffer = H2PriorKnowledgeSniffer(onHTTP2: { _ in }, onFallback: { fallbackCount += 1 })
        let channel = EmbeddedChannel(handler: sniffer)
        defer { _ = try? channel.finish() }

        var request = channel.allocator.buffer(capacity: 32)
        request.writeString("GET /path HTTP/1.1\r\n\r\n")
        try channel.writeInbound(request)
        XCTAssertEqual(fallbackCount, 1, "the tunnel's origin side is released when the client diverges")

        let h2Sniffer = H2PriorKnowledgeSniffer(onHTTP2: { _ in }, onFallback: { fallbackCount += 1 })
        let h2Channel = EmbeddedChannel(handler: h2Sniffer)
        defer { _ = try? h2Channel.finish() }
        var preface = h2Channel.allocator.buffer(capacity: 24)
        preface.writeBytes(H2PriorKnowledgeSniffer.prefaceBytes)
        try h2Channel.writeInbound(preface)
        XCTAssertEqual(fallbackCount, 1, "the h2 branch must not release the origin side — the decode owns it")
    }

    /// A relay whose peer is withheld buffers what it receives and hands the whole
    /// prefix over on request; once the peer arrives, live bytes go straight through.
    func testTunnelRelayHoldsPendingUntilPeerArrives() throws {
        let holder = TunnelRelayHandler()
        let channel = EmbeddedChannel(handler: holder)
        defer { _ = try? channel.finish() }

        var first = channel.allocator.buffer(capacity: 16)
        first.writeString("origin-greeting")
        try channel.writeInbound(first)
        let held = try XCTUnwrap(holder.takePending())
        XCTAssertEqual(Data(held.readableBytesView), Data("origin-greeting".utf8))
        XCTAssertNil(holder.takePending(), "the hold is drained by the take")

        let peer = EmbeddedChannel(handler: BytePassthrough())
        defer { _ = try? peer.finish() }
        holder.peer = peer
        var second = channel.allocator.buffer(capacity: 8)
        second.writeString("live")
        try channel.writeInbound(second)
        // A write into the peer's channel is outbound from its pipeline's point of view.
        let relayed = try XCTUnwrap(peer.readOutbound(as: ByteBuffer.self))
        XCTAssertEqual(Data(relayed.readableBytesView), Data("live".utf8))
    }

    /// `onPendingStart` fires once, on the first byte that arrives for want of a peer.
    func testTunnelRelayReportsPendingStartOnce() throws {
        let starts = StartedFlag()
        let holder = TunnelRelayHandler()
        holder.onPendingStart = { starts.mark() }
        let channel = EmbeddedChannel(handler: holder)
        defer { _ = try? channel.finish() }

        var chunk = channel.allocator.buffer(capacity: 4)
        chunk.writeString("abc")
        try channel.writeInbound(chunk)
        XCTAssertTrue(starts.value)

        holder.peer = EmbeddedChannel()
        var more = channel.allocator.buffer(capacity: 4)
        more.writeString("def")
        try channel.writeInbound(more)
        XCTAssertEqual(starts.count, 1, "a wired relay is not pending any more")
    }

    // MARK: - h2c through CONNECT

    /// A CONNECT tunnel to an excluded host whose client speaks h2c prior knowledge is
    /// decoded per stream: the response reaches the client as h2 frames and the flow is
    /// tagged HTTP/2, `:scheme http`, not intercepted, and grouped under the tunnel's
    /// connection number.
    func testCONNECTTunnelToH2COriginIsDecoded() throws {
        let harness = try makeHarness()
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughProxy(proxyPort: harness.engine.boundPort!, authority: "127.0.0.1:\(harness.h2CPort)")
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.h2CPort)", path: "/hello")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        XCTAssertEqual(client.waitForBody(on: streamID, timeout: 5), Data("{\"h2c\":true}".utf8))

        XCTAssertTrue(harness.waitForDiagnostic(containing: "h2c prior-knowledge", timeout: 5), "the decode announces itself")
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/hello" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.request.method, "GET")
        XCTAssertEqual(flow.request.scheme, "http")
        XCTAssertEqual(flow.request.host, "127.0.0.1")
        XCTAssertEqual(flow.request.port, harness.h2CPort)
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.isIntercepted, false, "no TLS was ever terminated on this tunnel")
        XCTAssertNotNil(flow.connectionID, "h2c streams group under the tunnel's number (#96)")
        XCTAssertEqual(flow.response?.statusCode, 200)
        XCTAssertEqual(flow.response?.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.response?.body, Data("{\"h2c\":true}".utf8))
        XCTAssertNil(flow.error)
    }

    /// A request body sent across DATA frames crosses the tunnel and is captured whole.
    func testCONNECTTunnelPOSTBodyCrossesDataFrames() throws {
        let harness = try makeHarness()
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughProxy(proxyPort: harness.engine.boundPort!, authority: "127.0.0.1:\(harness.h2CPort)")
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.h2CPort)",
            path: "/upload",
            headers: [("content-type", "text/plain")],
            body: Data("posted-over-h2c".utf8),
            splitBodyAfter: 6
        )

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.method == "POST" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.request.body, Data("posted-over-h2c".utf8), "DATA frames are captured whole")
        XCTAssertEqual(flow.response?.body, Data("{\"h2c\":true}".utf8))
        XCTAssertNil(flow.error)
    }

    /// Two streams multiplexed on one tunnel complete as separate flows sharing the
    /// connection's number — the #96 grouping on the h2c leg.
    func testCONNECTTunnelConcurrentStreamsShareConnectionID() throws {
        let harness = try makeHarness()
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughProxy(proxyPort: harness.engine.boundPort!, authority: "127.0.0.1:\(harness.h2CPort)")
        defer { client.close() }
        let first = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.h2CPort)", path: "/first")
        let second = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.h2CPort)", path: "/second")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: first, timeout: 5), [200])
        XCTAssertEqual(client.waitForStatuses(count: 1, on: second, timeout: 5), [200])

        let flows = harness.waitForFlows(matching: { $0.request.httpVersion == "HTTP/2" }, count: 2, timeout: 5)
        XCTAssertEqual(Set(flows.map { $0.request.path }), Set(["/first", "/second"]))
        XCTAssertEqual(Set(flows.compactMap { $0.connectionID }).count, 1, "one tunnel, one number")
        XCTAssertNil(flows.first { $0.error != nil })
    }

    /// A client reset mid-stream fails the flow through the h2c path, as it does on the
    /// MITM leg.
    func testCONNECTTunnelResetFailsTheFlow() throws {
        let harness = try makeHarness()
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughProxy(proxyPort: harness.engine.boundPort!, authority: "127.0.0.1:\(harness.h2CPort)")
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.h2CPort)",
            path: "/cancel",
            endStream: false
        )
        client.sendRST(streamID)

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/cancel" && $0.error != nil }, count: 1, timeout: 5).first)
        XCTAssertTrue(flow.error?.contains("reset by client") ?? false, flow.error ?? "no error")
    }

    // MARK: - h2c through SOCKS5

    /// The SOCKS5 entry lands in the same classification: a plaintext target whose
    /// client sends the preface gets decoded, with the held prefix replayed into the
    /// decision (the request's first byte travels with the SOCKS5 request itself).
    func testSOCKS5TunnelToH2COriginIsDecoded() throws {
        let harness = try makeHarness()
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughSOCKS(socksPort: harness.engine.boundSocksPort!, host: "127.0.0.1", port: harness.h2CPort)
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.h2CPort)", path: "/socks")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        XCTAssertEqual(client.waitForBody(on: streamID, timeout: 5), Data("{\"h2c\":true}".utf8))

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/socks" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.request.scheme, "http")
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.isIntercepted, false)
        XCTAssertNotNil(flow.connectionID)
        XCTAssertNil(flow.error)
    }

    // MARK: - Fallbacks (non-h2c tunnels keep the verbatim relay)

    /// A CONNECT tunnel to a plaintext non-h2c peer relays bytes both ways untouched
    /// and captures nothing — the sniffer decides from the first divergent byte and
    /// leaves the relay exactly as it was.
    func testCONNECTTunnelToRawPeerRelaysVerbatim() throws {
        let harness = try makeHarness()
        let echo = try RawEchoServer()
        let echoPort = try echo.start()
        defer { harness.stop(); echo.stop() }

        let client = try RawTunnelClient(proxyPort: harness.engine.boundPort!)
        try client.connect(authority: "127.0.0.1:\(echoPort)")
        defer { client.close() }

        try client.send(Data("tunnel-ping".utf8))
        XCTAssertTrue(try client.receiveUntil("tunnel-ping").contains("tunnel-ping"))
        XCTAssertTrue(harness.waitForFlows(matching: { _ in true }, count: 1, timeout: 1).isEmpty, "a plain relay captures no flow")
        XCTAssertFalse(harness.sawDiagnostic(containing: "h2c prior-knowledge"), "no decode is announced for a diverged tunnel")
    }

    /// An origin that speaks first — a banner-greeting protocol waiting for the client
    /// to move second — still gets its greeting through: the origin's bytes settle the
    /// tunnel as a plain relay the moment they arrive, because a prior-knowledge h2c
    /// client would have spoken by then.
    func testSpeakFirstOriginStillGetsItsBannerThrough() throws {
        let harness = try makeHarness()
        let banner = try BannerEchoServer()
        let bannerPort = try banner.start()
        defer { harness.stop(); banner.stop() }

        let client = try RawTunnelClient(proxyPort: harness.engine.boundPort!)
        try client.connect(authority: "127.0.0.1:\(bannerPort)")
        defer { client.close() }

        XCTAssertTrue(try client.receiveUntil("banner").contains("banner"), "the greeting held by the relay reaches the client")

        try client.send(Data("client-ping".utf8))
        XCTAssertTrue(try client.receiveUntil("client-ping").contains("client-ping"), "the relay is fully wired after the settle")
        XCTAssertTrue(harness.waitForFlows(matching: { _ in true }, count: 1, timeout: 1).isEmpty)
    }

    /// With h2 decoding off, the tunnel runs verbatim as it always has: h2c still works
    /// end to end, opaquely, and nothing is captured.
    func testDecodeOffKeepsTheVerbatimRelayForH2CTunnels() throws {
        let harness = try makeHarness(http2DecodingEnabled: false)
        defer { harness.stop() }

        let client = try TunnelH2Client.connectThroughProxy(proxyPort: harness.engine.boundPort!, authority: "127.0.0.1:\(harness.h2CPort)")
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.h2CPort)", path: "/verbatim")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200], "h2c works through the verbatim relay")
        XCTAssertEqual(client.waitForBody(on: streamID, timeout: 5), Data("{\"h2c\":true}".utf8))
        XCTAssertTrue(harness.waitForFlows(matching: { _ in true }, count: 1, timeout: 1).isEmpty, "no decoder, no flow")
        XCTAssertFalse(harness.sawDiagnostic(containing: "h2c prior-knowledge"))
    }

    // MARK: - Harness

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let h2CPort: Int
        let stop: () -> Void

        /// Distinct flows matching `matching`, waited for until `count` have appeared.
        func waitForFlows(matching predicate: (Flow) -> Bool, count: Int, timeout: TimeInterval) -> [Flow] {
            let deadline = Date().addingTimeInterval(timeout)
            var seen: [Flow] = []
            while Date() < deadline {
                seen = collector.all.filter(predicate)
                if seen.count >= count { return seen }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return seen
        }

        func waitForDiagnostic(containing text: String, timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if sawDiagnostic(containing: text) { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return sawDiagnostic(containing: text)
        }

        func sawDiagnostic(containing text: String) -> Bool {
            collector.diagnosticMessages.contains { $0.contains(text) }
        }
    }

    private func makeHarness(http2DecodingEnabled: Bool = true) throws -> Harness {
        let ca = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let origin = try H2CPriorKnowledgeOrigin(body: "{\"h2c\":true}")
        let h2CPort = try origin.start()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: 0,
                http2DecodingEnabled: http2DecodingEnabled
            ),
            authority: ca
        )
        engine.sslProxyingPolicy = SSLProxyingPolicy(exclude: ["127.0.0.1"])
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        return Harness(
            engine: engine,
            collector: collector,
            h2CPort: h2CPort,
            stop: {
                engine.stop()
                origin.stop()
            }
        )
    }
}

// MARK: - Settle-path flags

private final class StartedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var started = 0
    var value: Bool {
        lock.lock(); defer { lock.unlock() }
        return started > 0
    }
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return started
    }
    func mark() {
        lock.lock()
        started += 1
        lock.unlock()
    }
}

/// Passes inbound bytes through untouched, for use as a relay peer in fixtures.
private final class BytePassthrough: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }
}

// MARK: - Cleartext h2 origin fixture

/// A minimal HTTP/2 origin that speaks prior-knowledge h2c over plain TCP — no TLS, no
/// ALPN — exactly what a tunnel to an internal cleartext service carries (#99). Every
/// complete stream is answered with the fixture's fixed body.
private final class H2CPriorKnowledgeOrigin {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    private let body: String

    init(body: String) {
        self.body = body
    }

    func start() throws -> Int {
        let body = self.body
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(NIOHTTP2Handler(mode: .server))
                    // Same discipline as the engine's own legs: without replenishment an
                    // upload past the default window stalls forever.
                    .flatMap { channel.pipeline.addHandler(HTTP2WindowReplenisher(), name: "h2-windows") }
                    .flatMap { channel.pipeline.addHandler(H2CFixedAnswerHandler(body: body), name: "h2-origin") }
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        self.channel = channel
        return channel.localAddress?.port ?? 0
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }
}

private final class H2CFixedAnswerHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let body: String

    init(body: String) {
        self.body = body
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.payload {
        case .headers(let payload):
            guard payload.endStream else { return }
            respond(context: context, streamID: frame.streamID)
        case .data(let payload):
            guard payload.endStream else { return }
            respond(context: context, streamID: frame.streamID)
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func respond(context: ChannelHandlerContext, streamID: HTTP2StreamID) {
        var headers = HPACKHeaders()
        headers.add(name: ":status", value: "200")
        headers.add(name: "content-type", value: "application/json")
        context.channel.write(HTTP2Frame(
            streamID: streamID,
            payload: .headers(.init(headers: headers, endStream: false))
        ), promise: nil)
        var buffer = context.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        context.channel.writeAndFlush(HTTP2Frame(
            streamID: streamID,
            payload: .data(.init(data: .byteBuffer(buffer), endStream: true))
        ), promise: nil)
    }
}

// MARK: - Frame collector

/// Records what the client leg of a tunnel fixture decodes: response frames per stream
/// and when the connection ends.
private final class TunnelFrameCollector: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let lock = NSLock()
    private var frames: [(HTTP2StreamID, HTTP2Frame.FramePayload)] = []
    private var ended = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        lock.lock()
        frames.append((frame.streamID, frame.payload))
        lock.unlock()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        lock.lock()
        ended = true
        lock.unlock()
    }

    func channelInactive(context: ChannelHandlerContext) {
        lock.lock()
        ended = true
        lock.unlock()
    }

    func payloads(on streamID: HTTP2StreamID) -> [HTTP2Frame.FramePayload] {
        lock.lock(); defer { lock.unlock() }
        return frames.filter { $0.0 == streamID }.map { $0.1 }
    }

    func data(on streamID: HTTP2StreamID) -> Data {
        lock.lock(); defer { lock.unlock() }
        var body = Data()
        for (frameStreamID, payload) in frames where frameStreamID == streamID {
            if case .data(let data) = payload, case .byteBuffer(let buffer) = data.data {
                body.append(Data(buffer.readableBytesView))
            }
        }
        return body
    }
}

// MARK: - Tunnel clients

/// Buffers the raw bytes of a socket so a fixture can read the CONNECT answer before
/// any protocol handler is installed.
private final class RawByteAccumulator: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let lock = NSLock()
    private var data = Data()
    private let marker: String
    private var announced = false

    init(marker: String = "\r\n\r\n") {
        self.marker = marker
    }

    /// Runs once, on the channel's event loop, the first time `marker` appears — the
    /// moment a fixture can swap protocol handlers in without losing a byte.
    var onContains: (() -> Void)?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        lock.lock()
        self.data.append(Data(buffer.readableBytesView))
        let shouldAnnounce = !announced
            && String(decoding: self.data, as: UTF8.self).contains(marker)
        if shouldAnnounce {
            announced = true
        }
        lock.unlock()
        if shouldAnnounce {
            onContains?()
        }
    }

    var collected: Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    /// Drops everything collected so far, once a reply has been fully consumed.
    func clear() {
        lock.lock()
        data.removeAll()
        lock.unlock()
    }

    /// Everything collected after the first `marker` occurrence — tunnel payload that
    /// arrived before the protocol handlers took over and must be replayed into them.
    func takeAfterMarker() -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let range = data.range(of: Data(marker.utf8)) else { return nil }
        let suffix = data[range.upperBound...]
        data.removeAll()
        return suffix.isEmpty ? nil : Data(suffix)
    }

    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }

    /// True once `marker` has arrived, polled like the engine-facing waits elsewhere.
    func waitUntilContains(_ marker: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if String(decoding: collected, as: UTF8.self).contains(marker) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return String(decoding: collected, as: UTF8.self).contains(marker)
    }

    /// True once at least `count` bytes have arrived — the binary counterpart for
    /// fixed-length SOCKS5 replies.
    func waitUntilAtLeast(_ count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if collected.count >= count { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return collected.count >= count
    }
}

/// A client that opens a plaintext tunnel through the proxy and then speaks real h2
/// prior knowledge into it — the stand-in for a gRPC client behind a CONNECT or SOCKS5
/// proxy targeting a cleartext h2 service (#99).
///
/// The CONNECT/SOCKS5 handshake is written and read as raw bytes; only once the tunnel
/// is confirmed does the h2 stack go in, whose client-mode handler sends the connection
/// preface itself — exactly the bytes the tunnel sniffer must recognize.
final class TunnelH2Client {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    private let collector = TunnelFrameCollector()
    private var nextStreamID = 1
    /// Set once the h2 stack is in place and the connection preface has gone out.
    private var stackInstalled = false
    private let stackLock = NSLock()
    /// The tunnel acknowledgment, captured at the moment the swap fired — the swap
    /// itself drains the accumulator, so later reads would see nothing.
    private(set) var connectAck = ""

    private var isStackInstalled: Bool {
        stackLock.lock(); defer { stackLock.unlock() }
        return stackInstalled
    }

    private func markStackInstalled() {
        stackLock.lock()
        stackInstalled = true
        stackLock.unlock()
    }

    /// Polls until the event-loop-driven stack swap has landed, so the first frame
    /// write cannot outrun the handler it needs.
    private func waitForStackInstall(timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !isStackInstalled {
            Thread.sleep(forTimeInterval: 0.002)
        }
        XCTAssertTrue(isStackInstalled, "the h2 stack must be installed before requests are written")
    }

    func close() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }

    /// CONNECT through the HTTP proxy, wait for the 200, then switch to h2.
    ///
    /// The engine dials the origin the moment the tunnel is acknowledged, and a
    /// prior-knowledge origin sends its SETTINGS on accept — so the swap to the h2
    /// stack happens the instant the ack is recognized (on the channel's event loop),
    /// not on a poll: anything the origin sends meanwhile is held by the accumulator
    /// and replayed into the h2 handler, so the decoder never misses a byte.
    static func connectThroughProxy(proxyPort: Int, authority: String) throws -> TunnelH2Client {
        let client = TunnelH2Client()
        let channel = try ClientBootstrap(group: client.group)
            .connect(host: "127.0.0.1", port: proxyPort)
            .wait()
        client.channel = channel

        let accumulator = RawByteAccumulator()
        try channel.pipeline.addHandler(accumulator, name: "raw-accumulator").wait()
        accumulator.onContains = { [weak client] in
            guard let client else { return }
            client.connectAck = String(decoding: accumulator.collected, as: UTF8.self)
            channel.pipeline.removeHandler(accumulator).whenSuccess { _ in
                let sync = channel.pipeline.syncOperations
                try? sync.addHandler(client.collector, name: "h2-collector", position: .first)
                try? sync.addHandler(NIOHTTP2Handler(mode: .client), name: "h2-client", position: .first)
                client.markStackInstalled()
                if let held = accumulator.takeAfterMarker() {
                    var buffer = channel.allocator.buffer(capacity: held.count)
                    buffer.writeBytes(held)
                    channel.pipeline.fireChannelRead(NIOAny(buffer))
                }
            }
        }

        var request = channel.allocator.buffer(capacity: 128)
        request.writeString("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n")
        try channel.writeAndFlush(NIOAny(request)).wait()

        client.waitForStackInstall(timeout: 5)
        XCTAssertTrue(client.connectAck.contains("200"), "the tunnel must be accepted: \(client.connectAck)")
        return client
    }

    /// SOCKS5 handshake (no auth, IPv4 target), then switch to h2.
    static func connectThroughSOCKS(socksPort: Int, host: String, port: Int) throws -> TunnelH2Client {
        let client = TunnelH2Client()
        let channel = try ClientBootstrap(group: client.group)
            .connect(host: "127.0.0.1", port: socksPort)
            .wait()
        client.channel = channel

        let accumulator = RawByteAccumulator()
        try channel.pipeline.addHandler(accumulator, name: "raw-accumulator").wait()

        func write(_ bytes: [UInt8]) throws {
            var buffer = channel.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            try channel.writeAndFlush(NIOAny(buffer)).wait()
        }

        try write([0x05, 0x01, 0x00])
        XCTAssertTrue(accumulator.waitUntilAtLeast(2, timeout: 5), "the method selection must be answered")
        let methodReply = accumulator.collected
        XCTAssertEqual(Array(methodReply), [0x05, 0x00], "no auth must be selected")
        accumulator.clear()

        var request: [UInt8] = [0x05, 0x01, 0x00, 0x01]
        request.append(contentsOf: host.split(separator: ".").compactMap { UInt8($0) })
        request.append(UInt8((port >> 8) & 0xFF))
        request.append(UInt8(port & 0xFF))
        try write(request)

        XCTAssertTrue(accumulator.waitUntilAtLeast(10, timeout: 5), "the SOCKS5 reply must be a full IPv4 acknowledgment")
        let reply = accumulator.collected
        XCTAssertEqual(reply.count, 10)
        XCTAssertEqual(reply[1], 0x00, "the SOCKS5 CONNECT must succeed")

        try channel.pipeline.removeHandler(accumulator).wait()
        try client.installH2Stack(on: channel)
        return client
    }

    private func installH2Stack(on channel: Channel) throws {
        try channel.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: "h2-client").wait()
        try channel.pipeline.addHandler(collector, name: "h2-collector").wait()
        markStackInstalled()
    }

    /// Open a request stream; with a body the DATA is split at `splitBodyAfter` bytes.
    func request(
        method: String = "GET",
        scheme: String,
        authority: String,
        path: String,
        headers: [(String, String)] = [],
        body: Data? = nil,
        splitBodyAfter: Int? = nil,
        endStream: Bool = true
    ) throws -> HTTP2StreamID {
        let channel = try XCTUnwrap(channel)
        let streamID = HTTP2StreamID(nextStreamID)
        nextStreamID += 2

        var block = HPACKHeaders()
        block.add(name: ":method", value: method)
        block.add(name: ":scheme", value: scheme)
        block.add(name: ":authority", value: authority)
        block.add(name: ":path", value: path)
        for (name, value) in headers {
            block.add(name: name, value: value)
        }
        write(HTTP2Frame(streamID: streamID, payload: .headers(.init(headers: block, endStream: endStream && body == nil))))
        if let body {
            let splitAt = splitBodyAfter.map { min($0, body.count) } ?? body.count
            let parts = [body.prefix(splitAt), body.dropFirst(splitAt)].filter { !$0.isEmpty }
            for (index, part) in parts.enumerated() {
                var buffer = channel.allocator.buffer(capacity: part.count)
                buffer.writeBytes(part)
                write(HTTP2Frame(
                    streamID: streamID,
                    payload: .data(.init(data: .byteBuffer(buffer), endStream: endStream && index == parts.count - 1))
                ))
            }
        }
        return streamID
    }

    func sendRST(_ streamID: HTTP2StreamID) {
        write(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel)))
    }

    private func write(_ frame: HTTP2Frame) {
        channel?.writeAndFlush(NIOAny(frame), promise: nil)
    }

    // MARK: Waiting (the engine is real; poll like the other fixtures do)

    func statuses(on streamID: HTTP2StreamID) -> [Int] {
        collector.payloads(on: streamID).compactMap { payload in
            if case .headers(let headers) = payload, let status = headers.headers[":status"].first {
                return Int(status)
            }
            return nil
        }
    }

    func waitForStatuses(count: Int, on streamID: HTTP2StreamID, timeout: TimeInterval) -> [Int] {
        let deadline = Date().addingTimeInterval(timeout)
        var statuses: [Int] = []
        while Date() < deadline {
            statuses = self.statuses(on: streamID)
            if statuses.count >= count { return statuses }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return statuses
    }

    func waitForBody(on streamID: HTTP2StreamID, timeout: TimeInterval) -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let payloads = collector.payloads(on: streamID)
            if let last = payloads.last, case .data(let data) = last, data.endStream {
                return collector.data(on: streamID)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return collector.data(on: streamID)
    }
}

/// A raw socket client for tunnel fixtures that never speak h2: the CONNECT handshake
/// as bytes in, relayed bytes out, both directions asserted against real relays.
final class RawTunnelClient {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let proxyPort: Int
    private var channel: Channel?
    private let accumulator = RawByteAccumulator()

    init(proxyPort: Int) {
        self.proxyPort = proxyPort
    }

    func close() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }

    /// CONNECT through the proxy and confirm the 200, then leave the tunnel raw.
    func connect(authority: String) throws {
        let channel = try ClientBootstrap(group: group)
            .connect(host: "127.0.0.1", port: proxyPort)
            .wait()
        self.channel = channel
        try channel.pipeline.addHandler(accumulator, name: "raw-accumulator").wait()
        var request = channel.allocator.buffer(capacity: 128)
        request.writeString("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\r\n")
        try channel.writeAndFlush(NIOAny(request)).wait()
        XCTAssertTrue(accumulator.waitUntilContains("\r\n\r\n", timeout: 5), "CONNECT must be acknowledged")
    }

    func send(_ data: Data) throws {
        let channel = try XCTUnwrap(channel)
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        try channel.writeAndFlush(NIOAny(buffer)).wait()
    }

    /// Read until `marker` appears, so a relayed response can be checked without
    /// waiting for a close the peer never sends.
    func receiveUntil(_ marker: String, timeout: TimeInterval = 5) throws -> String {
        XCTAssertTrue(accumulator.waitUntilContains(marker, timeout: timeout), "expected \(marker) in the tunnel")
        return String(decoding: accumulator.collected, as: UTF8.self)
    }
}

/// A raw TCP peer that greets on connect and echoes afterwards: the speak-first origin
/// whose banner proves the origin-side release (#99).
private final class BannerEchoServer {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?

    func start() throws -> Int {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(BannerEchoHandler(), name: "banner-echo")
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        self.channel = channel
        return channel.localAddress?.port ?? 0
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }
}

private final class BannerEchoHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func channelActive(context: ChannelHandlerContext) {
        var banner = context.channel.allocator.buffer(capacity: 16)
        banner.writeString("banner\r\n")
        context.writeAndFlush(wrapOutboundOut(banner), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

/// A raw TCP echo server: the non-h2c peer whose tunnel must stay verbatim.
private final class RawEchoServer {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?

    func start() throws -> Int {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(RawEchoHandler(), name: "echo")
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        self.channel = channel
        return channel.localAddress?.port ?? 0
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }
}

private final class RawEchoHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}
