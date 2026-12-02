import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOEmbedded
import NIOSSL
import NIOHTTP2
import NIOHPACK
@testable import ProxyKit
import CertKit

/// HTTP/2 Phase 2 fixtures (#81): the engine layer in isolation — `HTTP2FrameRelay`
/// plus the `NIOHTTP2Handler` discipline it leans on, with no FlowKit and no proxy
/// pipeline involved.
///
/// The architecture this locks in: each leg is [TLS? → `NIOHTTP2Handler` →
/// `HTTP2FrameRelay`], relays wired peer-to-peer; each leg's handler owns its preface,
/// SETTINGS exchange, and HPACK tables; only stream-level frames (HEADERS, DATA,
/// RST_STREAM, GOAWAY) cross the middle, because the two connections negotiate flow
/// control independently. The `h2load` and `nghttpd` roundtrips skip when the nghttp2
/// tools are not installed (`brew install nghttp2`).
final class HTTP2EngineInteropTests: XCTestCase {
    // MARK: - Relay discipline (EmbeddedChannel, no sockets)

    func testRelayForwardsStreamFramesToItsPeer() throws {
        let handler = HTTP2FrameRelay()
        let relay = EmbeddedChannel(handler: handler)
        let peer = EmbeddedChannel()
        handler.peer = peer
        defer { try? relay.finish(); try? peer.finish() }

        var body = ByteBufferAllocator().buffer(capacity: 8)
        body.writeString("hello")
        let data = HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .data(.init(data: .byteBuffer(body), endStream: true))
        )
        try relay.writeInbound(data)

        let relayed = try XCTUnwrap(peer.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(relayed.streamID, data.streamID)
        guard case .data(let payload) = relayed.payload else {
            return XCTFail("expected the DATA frame to cross the middle")
        }
        XCTAssertTrue(payload.endStream)
    }

    func testRelayDropsConnectionLevelFrames() throws {
        let handler = HTTP2FrameRelay()
        let relay = EmbeddedChannel(handler: handler)
        let peer = EmbeddedChannel()
        handler.peer = peer
        defer { try? relay.finish(); try? peer.finish() }

        // SETTINGS and WINDOW_UPDATE belong to each leg's own connection; the middle
        // must never carry them across or the two peers' flow control would mix. PING
        // is answered by each leg's own handler (#84), PRIORITY is advisory, and a
        // PUSH_PROMISE is consumed: the capture refuses the push on the leg that
        // received it and nothing about it may reach the other side.
        try relay.writeInbound(HTTP2Frame(streamID: .rootStream, payload: .settings(.settings([]))))
        try relay.writeInbound(HTTP2Frame(streamID: .rootStream, payload: .windowUpdate(windowSizeIncrement: 100)))
        try relay.writeInbound(HTTP2Frame(streamID: .rootStream, payload: .ping(HTTP2PingData(), ack: false)))
        try relay.writeInbound(HTTP2Frame(streamID: .rootStream, payload: .ping(HTTP2PingData(), ack: true)))
        try relay.writeInbound(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .pushPromise(.init(pushedStreamID: HTTP2StreamID(2), headers: HPACKHeaders()))
        ))
        try relay.writeInbound(HTTP2Frame(streamID: HTTP2StreamID(1), payload: .priority(.init(exclusive: false, dependency: .rootStream, weight: 16))))

        XCTAssertNil(try peer.readOutbound(as: HTTP2Frame.self), "connection-level and push frames must not cross the middle")
    }

    /// Server-initiated stream IDs exist only because PUSH_PROMISE reserved them, and
    /// the middle does not honor pushes (#84): the capture RSTs the promised stream on
    /// the origin leg, and whatever the origin already had in flight for it is consumed
    /// here instead of reaching the client leg's handler as traffic for a stream it
    /// never heard of — the one way a push would break the connection.
    func testRelayDropsServerInitiatedStreamFrames() throws {
        let handler = HTTP2FrameRelay()
        let relay = EmbeddedChannel(handler: handler)
        let peer = EmbeddedChannel()
        handler.peer = peer
        defer { try? relay.finish(); try? peer.finish() }

        var pushedHeaders = HPACKHeaders()
        pushedHeaders.add(name: ":status", value: "200")
        try relay.writeInbound(HTTP2Frame(
            streamID: HTTP2StreamID(2),
            payload: .headers(.init(headers: pushedHeaders, endStream: false))
        ))
        try relay.writeInbound(HTTP2Frame(
            streamID: HTTP2StreamID(2),
            payload: .data(.init(data: .byteBuffer(ByteBufferAllocator().buffer(capacity: 8)), endStream: true))
        ))
        try relay.writeInbound(HTTP2Frame(streamID: HTTP2StreamID(2), payload: .rstStream(.cancel)))

        XCTAssertNil(try peer.readOutbound(as: HTTP2Frame.self), "frames on a server-initiated stream must not cross the middle")
    }

    /// Trailer HEADERS are stream frames like any other: they cross with their fields
    /// and their END_STREAM intact, and the client leg's handler re-encodes them into
    /// its own HPACK table (#84 — trailers must not be dropped on the way through).
    func testRelayForwardsTrailerHeadersIntact() throws {
        let handler = HTTP2FrameRelay()
        let relay = EmbeddedChannel(handler: handler)
        let peer = EmbeddedChannel()
        handler.peer = peer
        defer { try? relay.finish(); try? peer.finish() }

        var trailers = HPACKHeaders()
        trailers.add(name: "grpc-status", value: "0")
        try relay.writeInbound(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .headers(.init(headers: trailers, endStream: true))
        ))

        let relayed = try XCTUnwrap(peer.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(relayed.streamID, HTTP2StreamID(1))
        guard case .headers(let payload) = relayed.payload else {
            return XCTFail("expected the trailer HEADERS frame to cross the middle")
        }
        XCTAssertTrue(payload.endStream, "a trailer closes the stream; END_STREAM must survive")
        XCTAssertEqual(payload.headers["grpc-status"].first, "0")
    }

    func testRelayObservesFramesWithoutAPeer() throws {
        // The capture seam: an observation-only relay records what crosses it — exactly
        // how the proxy's decode capture attaches — and consumes the frame either way.
        var observed: [HTTP2Frame] = []
        let handler = HTTP2FrameRelay(onFrame: { observed.append($0) })
        let relay = EmbeddedChannel(handler: handler)
        defer { try? relay.finish() }

        try relay.writeInbound(HTTP2Frame(streamID: HTTP2StreamID(3), payload: .rstStream(.cancel)))

        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed.first?.streamID, HTTP2StreamID(3))
    }

    // MARK: - Flow-control discipline (#84)

    /// The decode path runs two independent h2 connections whose inline handlers never
    /// replenish their own receive windows. The replenisher grants received bytes back
    /// in half-window batches so a body past the default 65535 bytes cannot stall the
    /// stream — one grant per stream and one per connection once the threshold is hit.
    func testReplenisherGrantsStreamAndConnectionWindowsInHalves() throws {
        let replenisher = HTTP2WindowReplenisher()
        let channel = EmbeddedChannel(handler: replenisher)
        defer { _ = try? channel.finish() }

        func dataFrame(_ streamID: Int, bytes: Int, endStream: Bool = false) -> HTTP2Frame {
            var buffer = ByteBufferAllocator().buffer(capacity: bytes)
            buffer.writeRepeatingByte(0x78, count: bytes)
            return HTTP2Frame(streamID: HTTP2StreamID(streamID), payload: .data(.init(data: .byteBuffer(buffer), endStream: endStream)))
        }

        // Under the threshold: no grants.
        try channel.writeInbound(dataFrame(1, bytes: 1024))
        XCTAssertNil(try channel.readOutbound(as: HTTP2Frame.self), "no WINDOW_UPDATE before half the window is consumed")

        // Crossing the threshold on stream 1: the stream is granted its bytes back and
        // the connection window is granted the same amount.
        try channel.writeInbound(dataFrame(1, bytes: 32 * 1024))
        let streamGrant = try XCTUnwrap(channel.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(streamGrant.streamID, HTTP2StreamID(1))
        guard case .windowUpdate(let streamIncrement) = streamGrant.payload else {
            return XCTFail("expected a stream WINDOW_UPDATE")
        }
        XCTAssertEqual(streamIncrement, 32 * 1024 + 1024)
        let connectionGrant = try XCTUnwrap(channel.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(connectionGrant.streamID, .rootStream)
        guard case .windowUpdate(let connectionIncrement) = connectionGrant.payload else {
            return XCTFail("expected a connection WINDOW_UPDATE")
        }
        XCTAssertEqual(connectionIncrement, 32 * 1024 + 1024)

        // A stream that ended with its DATA must not be granted a stream window (that
        // would be a protocol error on a closed stream); the connection still is.
        try channel.writeInbound(dataFrame(1, bytes: 32 * 1024, endStream: true))
        let connectionOnly = try XCTUnwrap(channel.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(connectionOnly.streamID, .rootStream)
        XCTAssertNil(try channel.readOutbound(as: HTTP2Frame.self))

        // A reset stream clears its pending bytes; nothing is granted to a dead stream.
        try channel.writeInbound(dataFrame(3, bytes: 32 * 1024))
        _ = try channel.readOutbound(as: HTTP2Frame.self) // stream grant
        _ = try channel.readOutbound(as: HTTP2Frame.self) // connection grant
        try channel.writeInbound(HTTP2Frame(streamID: HTTP2StreamID(3), payload: .rstStream(.cancel)))
        XCTAssertNil(try channel.readOutbound(as: HTTP2Frame.self))
        try channel.writeInbound(dataFrame(3, bytes: 32 * 1024))
        let afterReset = try XCTUnwrap(channel.readOutbound(as: HTTP2Frame.self))
        XCTAssertEqual(afterReset.streamID, HTTP2StreamID(3), "the stream was granted only the fresh bytes")
        guard case .windowUpdate(let afterResetIncrement) = afterReset.payload else {
            return XCTFail("expected a WINDOW_UPDATE")
        }
        XCTAssertEqual(afterResetIncrement, 32 * 1024, "the reset stream's pending bytes were dropped, not accumulated")
    }

    // MARK: - Roundtrip through the relay pair (real sockets, real peers)

    /// `curl --http2-prior-knowledge` speaks h2 without ALPN straight into the engine's
    /// client-facing leg; the exchange crosses the pair and the origin answers.
    func testCurlPriorKnowledgeRoundTripsThroughTheRelayPair() throws {
        let fixture = try makeFixture(clientALPN: [])
        defer { fixture.stop() }

        let result = try fixture.curl(["--http2-prior-knowledge"], path: "/prior-knowledge")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"engine\":true}")
    }

    /// With ALPN advertised, curl negotiates h2 the ordinary way and the pair carries
    /// the exchange.
    func testCurlALPNNegotiatedH2RoundTripsThroughTheRelayPair() throws {
        let fixture = try makeFixture(clientALPN: ["h2"])
        defer { fixture.stop() }

        let result = try fixture.curl(["--http2"], path: "/alpn")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"engine\":true}")
    }

    /// Concurrent clients multiplex streams on one tunnel; every exchange crosses.
    func testConcurrentStreamsRoundTripThroughTheRelayPair() throws {
        let fixture = try makeFixture(clientALPN: ["h2"])
        defer { fixture.stop() }

        let result = try fixture.curl(["--parallel"], path: "/first", secondPath: "/second")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"engine\":true}{\"engine\":true}")
    }

    /// `h2load` — the nghttp2 load tool — drives the pair as an independent h2 client
    /// implementation. It offers no CA-trust option, so the client-facing leg is
    /// cleartext h2 (the engine layer is TLS-agnostic); the origin leg stays TLS.
    func testH2LoadDrivesTheRelayPair() throws {
        guard let tool = Self.locateTool("h2load") else {
            throw XCTSkip("h2load not installed (brew install nghttp2)")
        }
        let fixture = try makeFixture(clientALPN: [], cleartextClientLeg: true)
        defer { fixture.stop() }

        let process = Process()
        process.executableURL = tool
        process.arguments = ["-n", "8", "-c", "2", "-p", "h2c", "http://127.0.0.1:\(fixture.enginePort)/"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertTrue(output.contains("8 succeeded"), output)
        XCTAssertTrue(output.contains("0 failed"), output)
    }

    /// Trailers reach the client over the wire after re-encode. curl cannot show them,
    /// so the client here is a second h2 implementation — NIO's own — driving the pair
    /// the proxy wires: the origin's gRPC-style trailers are decoded on the origin leg,
    /// relayed as frames, and re-encoded by the client leg's handler into its own HPACK
    /// table (#84 — trailers must not be dropped on the way through).
    func testTrailersSurviveReEncodeToTheClientLeg() throws {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Engine Origin CA")
        let leaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            mode: .grpc,
            certificatePEM: leaf.certificatePEM,
            privateKeyPEM: leaf.privateKeyPEM,
            body: "trailers-payload"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Engine CA")
        let engineLeaf = try engineCA.makeLeafCertificate(forHost: "127.0.0.1")
        let engine = try RelayEngine(
            certificatePEM: engineLeaf.certificatePEM,
            privateKeyPEM: engineLeaf.privateKeyPEM,
            clientALPN: ["h2"],
            cleartextClientLeg: true,
            originHost: "127.0.0.1",
            originPort: originPort
        )
        let port = try engine.start()
        defer { engine.stop() }

        let collector = FrameCollector()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let client = try ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.pipeline.addHandler(NIOHTTP2Handler(mode: .client))
                    .flatMap { channel.pipeline.addHandler(collector) }
            }
            .connect(host: "127.0.0.1", port: port).wait()
        defer { try? client.close().wait() }

        var request = HPACKHeaders()
        request.add(name: ":method", value: "POST")
        request.add(name: ":scheme", value: "https")
        request.add(name: ":authority", value: "127.0.0.1")
        request.add(name: ":path", value: "/trailers")
        client.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .headers(.init(headers: request, endStream: false))
        ), promise: nil)
        var body = client.allocator.buffer(capacity: 16)
        body.writeString("request-body")
        client.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .data(.init(data: .byteBuffer(body), endStream: true))
        ), promise: nil)

        // The origin answers with HEADERS, DATA, then trailer HEADERS on stream 1. The
        // last of those is what must arrive here with END_STREAM set.
        let deadline = Date().addingTimeInterval(5)
        var sawTrailers: HTTP2Frame?
        while Date() < deadline, sawTrailers == nil {
            sawTrailers = collector.frames.last { frame in
                guard frame.streamID == HTTP2StreamID(1) else { return false }
                if case .headers(let payload) = frame.payload, payload.endStream { return true }
                return false
            }
            if sawTrailers == nil { Thread.sleep(forTimeInterval: 0.05) }
        }
        let trailers = try XCTUnwrap(sawTrailers, "the client leg must receive a closing HEADERS (trailers) frame")
        guard case .headers(let payload) = trailers.payload else {
            return XCTFail("expected HEADERS")
        }
        XCTAssertTrue(payload.endStream)
        XCTAssertEqual(payload.headers["grpc-status"].first, "0", "the re-encoded trailer must carry its field")
    }

    /// `nghttpd` — the nghttp2 origin server — sits behind the engine pair as an
    /// external origin implementation, instead of the in-suite fixture.
    func testNghttpdOriginRoundTripsThroughTheRelayPair() throws {
        guard let tool = Self.locateTool("nghttpd") else {
            throw XCTSkip("nghttpd not installed (brew install nghttp2)")
        }
        let authority = try CertificateAuthority(commonName: "ProxyKit Engine Origin CA")
        let leaf = try authority.makeLeafCertificate(forHost: "127.0.0.1")
        let keyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-nghttpd-\(UUID().uuidString).key")
        let certURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-nghttpd-\(UUID().uuidString).pem")
        try leaf.privateKeyPEM.write(to: keyURL, atomically: true, encoding: .utf8)
        try leaf.certificatePEM.write(to: certURL, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: keyURL)
            try? FileManager.default.removeItem(at: certURL)
        }

        let port = try Self.grabFreePort()
        let nghttpd = Process()
        nghttpd.executableURL = tool
        nghttpd.arguments = ["-a", "127.0.0.1", "-v", "\(port)", keyURL.path, certURL.path]
        nghttpd.standardOutput = Pipe()
        nghttpd.standardError = Pipe()
        try nghttpd.run()
        defer { nghttpd.terminate() }
        try Self.waitUntilAccepting(port: port, timeout: 10)

        let fixture = try makeFixture(clientALPN: ["h2"], originPort: port)
        defer { fixture.stop() }

        let result = try fixture.curl(["--http2"], path: "/nghttpd-origin")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertFalse(result.output.isEmpty, "the external origin's response crossed the pair")
    }

    // MARK: - The engine pair, wired exactly as the proxy wires it

    /// Leg A [TLS? → `NIOHTTP2Handler(.server)` → `HTTP2FrameRelay`] facing the client;
    /// leg B [TLS → `NIOHTTP2Handler(.client)` → `HTTP2FrameRelay`] facing the origin;
    /// relays wired peer-to-peer. No FlowKit anywhere.
    private final class RelayEngine {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        private let clientTLSContext: NIOSSLContext?
        private let originTLSContext: NIOSSLContext
        private let cleartextClientLeg: Bool
        private let originHost: String
        private let originPort: Int
        private var serverChannel: Channel?
        private(set) var legAChannel: Channel?
        private(set) var legBChannel: Channel?

        init(
            certificatePEM: String,
            privateKeyPEM: String,
            clientALPN: [String],
            cleartextClientLeg: Bool,
            originHost: String,
            originPort: Int
        ) throws {
            self.cleartextClientLeg = cleartextClientLeg
            self.originHost = originHost
            self.originPort = originPort

            if cleartextClientLeg {
                clientTLSContext = nil
            } else {
                let certificates = try NIOSSLCertificate.fromPEMBytes(Array(certificatePEM.utf8))
                let key = try NIOSSLPrivateKey(bytes: Array(privateKeyPEM.utf8), format: .pem)
                var legA = TLSConfiguration.makeServerConfiguration(
                    certificateChain: certificates.map { .certificate($0) },
                    privateKey: .privateKey(key)
                )
                legA.minimumTLSVersion = .tlsv12
                legA.applicationProtocols = clientALPN
                clientTLSContext = try NIOSSLContext(configuration: legA)
            }

            var legB = TLSConfiguration.makeClientConfiguration()
            legB.certificateVerification = .none
            legB.applicationProtocols = ["h2"]
            originTLSContext = try NIOSSLContext(configuration: legB)
        }

        /// Bind the client-facing leg. Every accepted connection dials the origin and
        /// wires the relay pair inside the child initializer, which gates reads — so
        /// the client's first byte cannot arrive for an unwired relay.
        func start() throws -> Int {
            let clientTLSContext = self.clientTLSContext
            let originTLSContext = self.originTLSContext
            let cleartext = self.cleartextClientLeg
            let originHost = self.originHost
            let originPort = self.originPort
            let group = self.group

            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { [weak self] channel in
                    let clientRelay = HTTP2FrameRelay()
                    let originRelay = HTTP2FrameRelay()
                    let head: EventLoopFuture<Void>
                    if cleartext {
                        head = channel.pipeline.addHandler(NIOHTTP2Handler(mode: .server), name: "h2")
                    } else {
                        head = channel.pipeline.addHandler(
                            NIOSSLServerHandler(context: clientTLSContext!), position: .first
                        ).flatMap { channel.pipeline.addHandler(NIOHTTP2Handler(mode: .server), name: "h2") }
                    }
                    return head
                        .flatMap { channel.pipeline.addHandler(clientRelay, name: "relay") }
                        .flatMap { () -> EventLoopFuture<Channel> in
                            let bootstrap = ClientBootstrap(group: group)
                                .channelInitializer { upstream in
                                    do {
                                        let ssl = try NIOSSLClientHandler(
                                            context: originTLSContext,
                                            serverHostname: nil
                                        )
                                        return upstream.pipeline.addHandler(ssl, position: .first).flatMap {
                                            upstream.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: "h2")
                                        }.flatMap {
                                            upstream.pipeline.addHandler(originRelay, name: "relay")
                                        }
                                    } catch {
                                        return upstream.eventLoop.makeFailedFuture(error)
                                    }
                                }
                            return bootstrap.connect(host: originHost, port: originPort)
                        }
                        .map { originChannel in
                            self?.legBChannel = originChannel
                            self?.legAChannel = channel
                            clientRelay.peer = originChannel
                            originRelay.peer = channel
                        }
                }
            let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
            serverChannel = channel
            return channel.localAddress?.port ?? 0
        }

        func stop() {
            try? serverChannel?.close().wait()
            try? legAChannel?.close().wait()
            try? legBChannel?.close().wait()
            try? group.syncShutdownGracefully()
        }
    }

    // MARK: - Harness

    private struct Fixture {
        let engine: RelayEngine
        let enginePort: Int
        let caURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String, secondPath: String? = nil) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "20"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: ["--cacert", caURL.path, "https://127.0.0.1:\(enginePort)\(path)"])
            if let secondPath {
                arguments.append("https://127.0.0.1:\(enginePort)\(secondPath)")
            }
            return try HTTP2EngineInteropTests.runCurl(arguments)
        }
    }

    private func makeFixture(
        clientALPN: [String],
        cleartextClientLeg: Bool = false,
        originPort: Int? = nil
    ) throws -> Fixture {
        var originServer: H2TestServer?
        let resolvedOriginPort: Int
        if let originPort {
            // An already-running external origin (nghttpd) stands in for the fixture.
            resolvedOriginPort = originPort
        } else {
            let originCA = try CertificateAuthority(commonName: "ProxyKit Engine Origin CA")
            let leaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
            let server = try H2TestServer(
                alpn: .h2Only,
                certificatePEM: leaf.certificatePEM,
                privateKeyPEM: leaf.privateKeyPEM,
                body: "{\"engine\":true}"
            )
            resolvedOriginPort = try server.start()
            originServer = server
        }

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Engine CA")
        let leaf = try engineCA.makeLeafCertificate(forHost: "127.0.0.1")
        let engine = try RelayEngine(
            certificatePEM: leaf.certificatePEM,
            privateKeyPEM: leaf.privateKeyPEM,
            clientALPN: clientALPN,
            cleartextClientLeg: cleartextClientLeg,
            originHost: "127.0.0.1",
            originPort: resolvedOriginPort
        )
        let enginePort = try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-engine-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Fixture(
            engine: engine,
            enginePort: enginePort,
            caURL: caURL,
            stop: {
                engine.stop()
                originServer?.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
    }

    private static func locateTool(_ name: String) -> URL? {
        for directory in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            let path = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    /// A free TCP port for an external process to bind (grabbed and released).
    private static func grabFreePort() throws -> Int {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let channel = try ServerBootstrap(group: group)
            .bind(host: "127.0.0.1", port: 0).wait()
        let port = channel.localAddress?.port ?? 0
        try channel.close().wait()
        return port
    }

    private static func waitUntilAccepting(port: Int, timeout: TimeInterval) throws {
        struct OriginDidNotStart: Error {}

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let probe = try? ClientBootstrap(group: group)
                .connectTimeout(.milliseconds(500))
                .connect(host: "127.0.0.1", port: port).wait()
            if let probe {
                try? probe.close().wait()
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw OriginDidNotStart()
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private static func runCurl(_ arguments: [String]) throws -> CurlResult {
        let process = Process()
        process.environment = curlEnvironment()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CurlResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// Records every frame the client leg decodes, so a test can assert on what actually
/// arrived over the wire rather than on what the origin sent.
private final class FrameCollector: ChannelInboundHandler {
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
