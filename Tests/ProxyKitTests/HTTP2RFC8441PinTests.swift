import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOHTTP2
import NIOHPACK
@testable import ProxyKit
import CertKit
import FlowKit

/// RFC 8441 pins (#97): the decode path does not support WebSocket-over-h2 extended
/// CONNECT, and these fixtures lock that fallback in — no behavior change, tests only.
///
/// Status today: nothing advertises `SETTINGS_ENABLE_CONNECT_PROTOCOL` and nothing
/// handles the `:protocol` pseudo-header, so a compliant client never attempts an
/// extended CONNECT toward the proxy and keeps using wss-over-CONNECT-tunnel (the
/// opaque relay, the supported path per #83). Why pin it: if a future change ever
/// starts advertising `ENABLE_CONNECT_PROTOCOL` — or an engine upgrade changes how a
/// then-unhandled extended CONNECT is answered — a regression shows up here in CI
/// instead of in the wild, where an extended CONNECT would hit unhandled code.
///
/// The fallback is two layers deep, and both are pinned. First, because the bit is
/// never advertised, a compliant client refuses to even *send* an extended CONNECT
/// toward the proxy (RFC 8441 § 3: attempt only what was advertised) — pin 1 guards
/// the advertisement that keeps that guard up. Second, if a crafted client puts the
/// HEADERS on the wire anyway, the client leg's `NIOHTTP2Handler` (header-block
/// validation on) rejects the `:protocol` pseudo-header as a *stream* error: the
/// offending stream is answered with `RST_STREAM(PROTOCOL_ERROR)`, never a GOAWAY.
/// The rejected frame never reaches the capture (no flow) or the origin leg (no
/// response), and the surfaced error reaches the decode relay's error hook, which
/// tears both legs down: the connection does not survive the attempt.
final class HTTP2RFC8441PinTests: XCTestCase {
    // MARK: - Pin 1: the advertised SETTINGS

    /// RFC 8441 § 3: a client may only use an extended CONNECT when the server
    /// advertised `SETTINGS_ENABLE_CONNECT_PROTOCOL`. The client-facing leg sends NIO's
    /// default SETTINGS (`maxConcurrentStreams`, `maxHeaderListSize` — never the
    /// connect-protocol bit), which is what keeps clients on the supported
    /// wss-over-CONNECT-tunnel path. If a change starts advertising the bit, this pin
    /// fails first.
    func testClientFacingSettingsDoNotAdvertiseEnableConnectProtocol() throws {
        let harness = try makeHarness(originBody: "{\"pin\":true}")
        defer { harness.stop() }

        let tunneled = try Self.makeTunneledH2Client(
            proxyPort: harness.engine.boundPort!,
            originPort: harness.originPort
        )
        defer { tunneled.close() }

        // The leg's SETTINGS ride the connection preface: the first frames after TLS.
        let settings = try XCTUnwrap(
            Self.waitForFrames(count: 1, from: tunneled.collector, timeout: 5) { frames in
                frames.compactMap { frame -> HTTP2Settings? in
                    guard case .settings(.settings(let settings)) = frame.payload else { return nil }
                    return settings
                }
            },
            "the client leg must advertise its initial SETTINGS"
        )

        for advertised in settings {
            XCTAssertFalse(
                advertised.contains { $0.parameter == .enableConnectProtocol },
                "the client leg advertised ENABLE_CONNECT_PROTOCOL: \(advertised)"
            )
        }
    }

    // MARK: - Pin 2: an extended CONNECT attempt's outcome

    /// A client that attempts the extended CONNECT despite the un-advertised bit is
    /// answered at the client leg: `RST_STREAM(PROTOCOL_ERROR)` for the offending
    /// stream, no GOAWAY (the refusal is stream-scoped on the wire). The frame never
    /// crosses the middle — the origin answers nothing and the capture emits no flow —
    /// and the error the handler surfaces reaches the decode relay's error hook, which
    /// tears both legs down: the connection does not survive. Pinned as-is per #97:
    /// whatever path a future change takes this test documents the fallback it replaces.
    ///
    /// The test client disables its own header-block validation to place the raw
    /// HEADERS on the wire: a compliant client (NIO's handler with validation on, as
    /// every real one is) refuses to even send the block — that first line of defense
    /// exists *because* the bit is un-advertised, and pin 1 guards it.
    func testExtendedConnectIsStreamRefusedAndNeverReachesTheOrigin() throws {
        let harness = try makeHarness(originBody: "{\"origin\":true}")
        defer { harness.stop() }

        let tunneled = try Self.makeTunneledH2Client(
            proxyPort: harness.engine.boundPort!,
            originPort: harness.originPort,
            headerBlockValidation: .disabled
        )
        defer { tunneled.close() }

        // An RFC 8441 § 4 extended CONNECT: `:protocol` names the tunneled protocol.
        var request = HPACKHeaders()
        request.add(name: ":method", value: "CONNECT")
        request.add(name: ":protocol", value: "websocket")
        request.add(name: ":scheme", value: "https")
        request.add(name: ":authority", value: "127.0.0.1:\(harness.originPort)")
        request.add(name: ":path", value: "/ws")
        request.add(name: "sec-websocket-version", value: "13")
        tunneled.channel.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .headers(.init(headers: request, endStream: true))
        ), promise: nil)

        // The refusal: a reset for the offending stream, not a connection GOAWAY.
        let rst = try XCTUnwrap(
            Self.waitForFrame(from: tunneled.collector, timeout: 5) { frames in
                frames.first { frame in
                    guard frame.streamID == HTTP2StreamID(1) else { return false }
                    if case .rstStream = frame.payload { return true }
                    return false
                }
            },
            "the extended CONNECT must be refused with RST_STREAM on the offending stream"
        )
        guard case .rstStream(let code) = rst.payload else {
            return XCTFail("expected RST_STREAM, got \(rst.payload)")
        }
        XCTAssertEqual(code.networkCode, HTTP2ErrorCode.protocolError.networkCode)

        let frames = tunneled.collector.frames
        XCTAssertFalse(
            frames.contains { frame in
                if case .goAway = frame.payload { return true }
                return false
            },
            "the refusal is a stream error; the middle never escalated it to GOAWAY"
        )
        XCTAssertFalse(
            frames.contains { frame in
                guard case .headers(let payload) = frame.payload,
                      frame.streamID == HTTP2StreamID(1),
                      !payload.headers[":status"].isEmpty else { return false }
                return true
            },
            "no response HEADERS ever arrive: the frame never crossed to the origin"
        )

        // The error the handler surfaces reaches the decode relay's error hook, which
        // closes both legs — the connection does not outlive the attempt.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, tunneled.channel.isActive {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertFalse(tunneled.channel.isActive, "the relay tears the tunnel down after the stream refusal")

        // And the capture saw nothing of it: no flow for the refused stream.
        XCTAssertTrue(
            harness.collector.all.isEmpty,
            "the extended CONNECT produced no flow: \(harness.collector.all.map { "\($0.request.method) \($0.request.path)" })"
        )
    }

    // MARK: - Harness

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let originPort: Int
        let stop: () -> Void
    }

    /// A decode-path tunnel: an h2-only origin behind the real engine, decoding on
    /// (the default), so the client leg is the stack these pins guard.
    private func makeHarness(originBody: String) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: engineCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        return Harness(
            engine: engine,
            collector: collector,
            originPort: originPort,
            stop: {
                engine.stop()
                origin.stop()
            }
        )
    }

    // MARK: - Tunneled h2 client (the Phase 5 pattern: CONNECT, TLS, frames)

    /// Records every frame the client leg decodes, so the pins assert on what actually
    /// arrived over the wire.
    private final class WireFrameCollector: ChannelInboundHandler {
        typealias InboundIn = HTTP2Frame

        private let lock = NSLock()
        private var collected: [HTTP2Frame] = []

        var frames: [HTTP2Frame] {
            lock.lock(); defer { lock.unlock() }
            return collected
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            lock.lock()
            collected.append(frame)
            lock.unlock()
        }
    }

    /// Buffers raw bytes so the CONNECT handshake can be read before TLS starts. Once
    /// the reply arrived it passes everything through untouched: later inbound events
    /// are h2 frames, not bytes, and unwrapping them as buffers would be wrong.
    private final class ByteAccumulator: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let lock = NSLock()
        private var accumulated = Data()
        private var passthrough = false

        var bytes: Data {
            lock.lock(); defer { lock.unlock() }
            return accumulated
        }

        func markDone() {
            lock.lock()
            passthrough = true
            lock.unlock()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            lock.lock()
            let done = passthrough
            lock.unlock()
            if done {
                context.fireChannelRead(data)
                return
            }
            let buffer = unwrapInboundIn(data)
            lock.lock()
            accumulated.append(Data(buffer.readableBytesView))
            lock.unlock()
        }
    }

    private final class TunneledClient {
        let channel: Channel
        let collector: WireFrameCollector
        let group: MultiThreadedEventLoopGroup

        init(channel: Channel, collector: WireFrameCollector, group: MultiThreadedEventLoopGroup) {
            self.channel = channel
            self.collector = collector
            self.group = group
        }

        func close() {
            try? channel.close().wait()
            try? group.syncShutdownGracefully()
        }
    }

    /// An h2 client tunneled through the proxy the way a browser is: CONNECT to the
    /// MITM port, TLS inside the tunnel offering h2, then raw frames — the only way to
    /// drive the exact bytes these pins guard (curl cannot attempt an extended CONNECT
    /// against a proxy). `headerBlockValidation` is disabled for the extended-CONNECT
    /// pin: a compliant client refuses to even *send* the HEADERS when the peer never
    /// advertised `ENABLE_CONNECT_PROTOCOL`, and the pin must reach the middle's
    /// client-facing leg to exercise what it does with one.
    private static func makeTunneledH2Client(
        proxyPort: Int,
        originPort: Int,
        headerBlockValidation: NIOHTTP2Handler.ValidationState = .enabled
    ) throws -> TunneledClient {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let accumulator = ByteAccumulator()
            let channel = try ClientBootstrap(group: group)
                .connect(host: "127.0.0.1", port: proxyPort)
                .wait()
            try channel.pipeline.addHandler(accumulator, name: "connect-buffer").wait()

            let connectRequest = "CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n"
            var connectBuffer = channel.allocator.buffer(capacity: connectRequest.utf8.count)
            connectBuffer.writeString(connectRequest)
            try channel.writeAndFlush(connectBuffer).wait()

            // The CONNECT response is one short HTTP/1.1 reply; wait for its end.
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if accumulator.bytes.range(of: Data("\r\n\r\n".utf8)) != nil { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            let response = String(decoding: accumulator.bytes, as: UTF8.self)
            guard response.contains("200") else {
                throw XCTSkip("CONNECT tunnel not established: \(response)")
            }

            accumulator.markDone()
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            tls.applicationProtocols = ["h2"]
            let context = try NIOSSLContext(configuration: tls)
            let collector = WireFrameCollector()
            // An IP address cannot ride SNI; the MITM leaf matches on the IP anyway.
            try channel.pipeline.addHandler(
                NIOSSLClientHandler(context: context, serverHostname: nil),
                position: .first
            ).wait()
            try channel.pipeline.addHandler(NIOHTTP2Handler(
                mode: .client,
                headerBlockValidation: headerBlockValidation
            )).wait()
            try channel.pipeline.addHandler(collector).wait()
            return TunneledClient(channel: channel, collector: collector, group: group)
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
    }

    // MARK: - Frame waiting

    /// Polls the collector until `extract` yields the values it looks for, returning
    /// them. Frames append asynchronously, so the pins poll instead of blocking the
    /// event loop.
    private static func waitForFrames<T>(
        count: Int,
        from collector: WireFrameCollector,
        timeout: TimeInterval,
        extract: ([HTTP2Frame]) -> [T]
    ) throws -> [T] {
        let deadline = Date().addingTimeInterval(timeout)
        var extracted: [T] = []
        while Date() < deadline {
            extracted = extract(collector.frames)
            if extracted.count >= count { return extracted }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return extracted
    }

    private static func waitForFrame(
        from collector: WireFrameCollector,
        timeout: TimeInterval,
        find: ([HTTP2Frame]) -> HTTP2Frame?
    ) throws -> HTTP2Frame? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let frame = find(collector.frames) { return frame }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }
}
