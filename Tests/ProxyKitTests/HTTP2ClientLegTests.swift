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

/// Client-leg HTTP/2 fixtures (#98): the proxy as an H2 server to a client that
/// connects to the listener speaking the h2c prior-knowledge preface, with the
/// HTTP/1.1 direct path kept as the per-connection fallback.
///
/// The client is a real h2 stack (swift-nio-http2 in client mode) over a real socket
/// against the real engine listener — the stand-in for the "offending client that
/// refuses HTTP/1.1 toward proxies" the trigger condition asks about. Plain requests
/// dial an HTTP/1.1 origin the way the h1 path does; CONNECT opens a DATA-relayed
/// tunnel; Map Local, body caps, and stream lifecycle are pinned against the same
/// configuration the HTTP/1.1 capture uses.
final class HTTP2ClientLegTests: XCTestCase {
    // MARK: - Sniffer

    /// An HTTP/1.1 request that cannot be a preface prefix is replayed into the codecs
    /// untouched and the sniffer leaves the pipeline, with no engine involvement.
    func testSnifferReplaysHTTP1AndRemovesItself() throws {
        let channel = EmbeddedChannel(handler: H2PriorKnowledgeSniffer { _ in
            XCTFail("an h1 request must never be taken for h2")
        })
        defer { _ = try? channel.finish() }

        var request = channel.allocator.buffer(capacity: 32)
        request.writeString("GET /path HTTP/1.1\r\nHost: example.com\r\n\r\n")
        try channel.writeInbound(request)

        let replayed = try XCTUnwrap(channel.readInbound(as: ByteBuffer.self), "the buffered bytes must reach the codecs below")
        XCTAssertEqual(Data(replayed.readableBytesView), Data("GET /path HTTP/1.1\r\nHost: example.com\r\n\r\n".utf8))
        // `handler(type:)` fails with notFound once removed — which is the removal
        // this assertion wants to see.
        let leftover = try? channel.pipeline.handler(type: H2PriorKnowledgeSniffer.self).wait()
        XCTAssertNil(leftover, "the sniffer must leave the pipeline")
    }

    /// Bytes that match a strict prefix of the preface (`PRI ` is also a legal h1
    /// method) hold the decision until the next byte settles it.
    func testSnifferWaitsOnPrefacePrefixThenReplaysWhenItDiverges() throws {
        let channel = EmbeddedChannel(handler: H2PriorKnowledgeSniffer { _ in
            XCTFail("a diverging prefix must never be taken for h2")
        })
        defer { _ = try? channel.finish() }

        var prefix = channel.allocator.buffer(capacity: 8)
        prefix.writeString("PRI ")
        try channel.writeInbound(prefix)
        let held = try channel.readInbound(as: ByteBuffer.self)
        XCTAssertNil(held, "a preface prefix must hold the bytes")

        var rest = channel.allocator.buffer(capacity: 16)
        rest.writeString(" /other HTTP/1.1\r\nHost: example.com\r\n\r\n")
        try channel.writeInbound(rest)

        let replayed = try XCTUnwrap(channel.readInbound(as: ByteBuffer.self))
        XCTAssertEqual(Data(replayed.readableBytesView), Data("PRI  /other HTTP/1.1\r\nHost: example.com\r\n\r\n".utf8))
    }

    /// The full preface, even split across reads, fires the engine callback once and
    /// keeps the bytes buffered for the replay into the h2 handler.
    func testSnifferDetectsPrefaceAcrossSplitReads() throws {
        let detected = DetectedFlag()
        let sniffer = H2PriorKnowledgeSniffer { _ in detected.mark() }
        let channel = EmbeddedChannel(handler: sniffer)
        defer { _ = try? channel.finish() }

        var first = channel.allocator.buffer(capacity: 8)
        first.writeString("PRI * HTT")
        try channel.writeInbound(first)
        XCTAssertFalse(detected.value)
        let held = try channel.readInbound(as: ByteBuffer.self)
        XCTAssertNil(held, "nothing may reach the codecs while the decision is pending")

        var rest = channel.allocator.buffer(capacity: 24)
        rest.writeString("P/2.0\r\n\r\nSM\r\n\r\n")
        try channel.writeInbound(rest)

        XCTAssertTrue(detected.value, "the engine must be told to build the h2 surface")
        let buffered = try XCTUnwrap(sniffer.takeBuffered(), "the engine replays what the sniffer held")
        XCTAssertEqual(
            Data(buffered.readableBytesView),
            Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8),
            "the preface itself is part of the replay: NIOHTTP2Handler owns it"
        )
    }

    // MARK: - Fallback (the default stays HTTP/1.1)

    /// With the feature off — the default — an h2c client gets exactly today's
    /// behavior: the preface is parsed as HTTP/1.1 garbage and the connection dies.
    /// No h2 surface, no decoded flows.
    func testFlagOffKeepsHTTP1OnlyForAnH2CClient() throws {
        let harness = try makeHarness(clientLeg: false, originBody: "h1-only")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/h2c")

        XCTAssertTrue(client.waitForConnectionEnd(timeout: 5), "the preface must not open an h2 surface with the flag off")
        let statuses = client.statuses(on: streamID)
        XCTAssertTrue(statuses.isEmpty, "no h2 response may arrive: \(statuses)")
        XCTAssertTrue(harness.waitForFlows(matching: { $0.request.httpVersion == "HTTP/2" }, count: 1, timeout: 1).isEmpty)
    }

    /// A plain HTTP/1.1 client keeps its path byte-for-byte with the feature on, both
    /// for a proxied request and for a CONNECT tunnel (the MITM pipeline as always).
    func testHTTP1ClientsUnaffectedWhenFlagOn() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "{\"h1\":true}", tlsOrigin: true)
        defer { harness.stop() }
        let proxyPort = harness.engine.boundPort!
        let plainPort = harness.originPort
        let tlsPort = try XCTUnwrap(harness.tlsOriginPort)

        let plain = try Self.runCurl([
            "-sS", "--max-time", "20",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "http://127.0.0.1:\(plainPort)/plain",
        ])
        XCTAssertEqual(plain.status, 0, plain.output)
        XCTAssertEqual(plain.output, "{\"h1\":true}")

        let tunneled = try Self.runCurl([
            "-sS", "--max-time", "20",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
            "https://127.0.0.1:\(tlsPort)/tunneled",
        ])
        XCTAssertEqual(tunneled.status, 0, tunneled.output)
        XCTAssertEqual(tunneled.output, "{\"h1\":true}")

        let flows = harness.waitForFlows(matching: { _ in true }, count: 2, timeout: 5)
        XCTAssertEqual(flows.count, 2)
        for flow in flows {
            XCTAssertEqual(flow.request.httpVersion, "HTTP/1.1", "h1 flows keep their version")
            XCTAssertNil(flow.connectionID, "HTTP/1.1 flows carry no connection number (#96)")
        }
        XCTAssertTrue(flows.contains { $0.isIntercepted }, "the CONNECT tunnel still decrypts")
    }

    // MARK: - Plain requests

    /// A GET with `:scheme http` dials the origin over plain TCP, relays the response
    /// back as HEADERS/DATA/END_STREAM, and captures a flow tagged HTTP/2 that is not
    /// intercepted and carries the connection's number.
    func testClientLegPlainGETForwardsToHTTPOrigin() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "{\"leg\":\"h2c\"}")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/hello")

        let statuses = client.waitForStatuses(count: 1, on: streamID, timeout: 5)
        XCTAssertEqual(statuses, [200], statuses.description)
        let body = client.waitForBody(on: streamID, timeout: 5)
        XCTAssertEqual(body, Data("{\"leg\":\"h2c\"}".utf8))

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.httpVersion == "HTTP/2" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.request.method, "GET")
        XCTAssertEqual(flow.request.scheme, "http")
        XCTAssertEqual(flow.request.host, "127.0.0.1")
        XCTAssertEqual(flow.request.port, harness.originPort)
        XCTAssertEqual(flow.request.path, "/hello")
        XCTAssertEqual(flow.request.headers["host"], "127.0.0.1:\(harness.originPort)", "the h1 upstream gets a Host naming :authority")
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.isIntercepted, false)
        XCTAssertNotNil(flow.connectionID, "client-leg streams group like decoded tunnels (#96)")
        XCTAssertEqual(flow.response?.statusCode, 200)
        XCTAssertEqual(flow.response?.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.response?.body, Data("{\"leg\":\"h2c\"}".utf8))
        XCTAssertNil(flow.error)
    }

    /// A request body arrives across DATA frames, crosses to the upstream whole, and
    /// the response body comes back.
    func testClientLegPOSTBodyCrossesDataFrames() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "echo-target")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.originPort)",
            path: "/upload",
            headers: [("content-type", "text/plain")],
            body: Data("posted-payload".utf8),
            splitBodyAfter: 6
        )

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.method == "POST" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.request.body, Data("posted-payload".utf8), "DATA frames are captured whole")
        XCTAssertEqual(flow.response?.body, Data("echo-target".utf8))
        XCTAssertNil(flow.error)
    }

    /// An https :scheme dials the origin over TLS (no ALPN, same as the h1 path) and
    /// relays the response onto the cleartext client leg.
    func testClientLegHTTPSSchemeDialsTLSOrigin() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "{\"secure\":true}", tlsOrigin: true)
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let tlsPort = try XCTUnwrap(harness.tlsOriginPort)
        let streamID = try client.request(scheme: "https", authority: "127.0.0.1:\(tlsPort)", path: "/secure")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.scheme == "https" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.response?.body, Data("{\"secure\":true}".utf8))
        XCTAssertNil(flow.error)
    }

    /// Two streams multiplexed on one client connection dial their own upstreams and
    /// complete as separate flows that share the connection's number.
    func testClientLegConcurrentStreamsShareConnectionID() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "{\"multi\":true}")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let first = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/first")
        let second = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/second")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: first, timeout: 5), [200])
        XCTAssertEqual(client.waitForStatuses(count: 1, on: second, timeout: 5), [200])

        let flows = harness.waitForFlows(matching: { $0.request.httpVersion == "HTTP/2" }, count: 2, timeout: 5)
        XCTAssertEqual(Set(flows.map { $0.request.path }), Set(["/first", "/second"]))
        XCTAssertEqual(Set(flows.compactMap { $0.connectionID }).count, 1, "one client connection, one number")
        XCTAssertNil(flows.first { $0.error != nil })
    }

    /// A Map Local rule answers before any upstream dial: with the authority pointed
    /// at a closed port, the mapped response still arrives (a dial would have failed
    /// with a 502), tagged as served locally.
    func testClientLegMapLocalAnswersWithoutUpstream() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        defer { harness.stop() }

        let mappedFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-client-leg-\(UUID().uuidString).txt")
        try Data("mapped-over-h2".utf8).write(to: mappedFile)
        defer { try? FileManager.default.removeItem(at: mappedFile) }
        harness.engine.mapLocalRules = [
            MapLocalRule(name: "h2-leg", url: "/mapped", matchStyle: .contains, includePath: true, destination: .file(mappedFile.path)),
        ]

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        // Port 9 (discard) is closed: only a rule match keeps this from a 502.
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:9", path: "/mapped")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/mapped" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.response?.body, Data("mapped-over-h2".utf8))
        XCTAssertEqual(flow.response?.httpVersion, "HTTP/2")
        XCTAssertNotNil(flow.localMapSource, "the flow names the rule that answered")
        XCTAssertNil(flow.error, "the origin was never dialed")
    }

    /// A Block rule refuses a client-leg stream before any upstream dial: the authority is
    /// pointed at a closed port, so a forwarded request would have failed with a 502. The
    /// 403 arriving instead, with the flow tagged blocked, proves the origin was never
    /// contacted.
    func testClientLegBlockListRefusesWithoutUpstream() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        defer { harness.stop() }

        harness.engine.blockListRules = [
            BlockRule(name: "h2-block", url: "/blocked", matchStyle: .contains, includePath: true),
        ]

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(scheme: "http", authority: "127.0.0.1:9", path: "/blocked")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [403])
        XCTAssertEqual(client.waitForBody(on: streamID, timeout: 5), Data("Blocked by ProxyMaxx".utf8))

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/blocked" }, count: 1, timeout: 5).first)
        XCTAssertEqual(flow.response?.statusCode, 403)
        XCTAssertEqual(flow.response?.httpVersion, "HTTP/2")
        XCTAssertTrue(flow.isBlocked)
        XCTAssertNil(flow.error, "the origin was never dialed")
    }

    /// An allow rule exempts a client-leg stream from a block that covers everything, so
    /// the request is forwarded normally.
    func testClientLegAllowRuleExemptsFromBlock() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "from-origin")
        defer { harness.stop() }

        harness.engine.blockListRules = [
            BlockRule(name: "block-all", url: "127.0.0.1", matchStyle: .contains, includePath: false),
        ]
        harness.engine.allowListRules = [
            BlockRule(name: "exempt", url: "/exempt", matchStyle: .contains, includePath: true),
        ]

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(
            scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/exempt"
        )

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/exempt" }, count: 1, timeout: 5).first)
        XCTAssertFalse(flow.isBlocked)
    }

    // MARK: - Caps and lifecycle

    /// An upload past `maxRequestBodyBytes` is refused with a `413` on the stream and
    /// a reset that tells the client to stop sending — the h1 path's refuse-and-close.
    func testClientLegOversizedBodyRefusedWith413() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused", maxRequestBodyBytes: 16)
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.originPort)",
            path: "/upload",
            body: Data(repeating: 0x61, count: 100)
        )

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [413])
        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/upload" }, count: 1, timeout: 5).first)
        XCTAssertNotNil(flow.error, "the flow records why the request died")
        XCTAssertTrue(harness.waitForFlows(matching: { $0.response?.statusCode == 200 }, count: 1, timeout: 1).isEmpty)
    }

    /// A client reset mid-request fails the flow and tears the dial down — the h2
    /// analog of the h1 client walking away.
    func testClientLegResetFailsTheFlow() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.originPort)",
            path: "/cancel",
            endStream: false
        )
        client.sendRST(streamID)

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/cancel" && $0.error != nil }, count: 1, timeout: 5).first)
        XCTAssertTrue(flow.error?.contains("reset by client") ?? false, flow.error ?? "no error")
    }

    /// A client GOAWAY refuses the streams it names: they fail immediately instead of
    /// hanging until the sockets die, exactly as the decode relay's hardening (#84)
    /// requires of every h2 surface.
    func testClientLegGoAwayFailsInFlightStream() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(harness.originPort)",
            path: "/goaway",
            endStream: false
        )
        client.sendGoAway(lastStreamID: 0)

        let flow = try XCTUnwrap(harness.waitForFlows(matching: { $0.request.path == "/goaway" && $0.error != nil }, count: 1, timeout: 5).first)
        XCTAssertTrue(flow.error?.contains("GOAWAY") ?? false, flow.error ?? "no error")
    }

    /// A request that is missing a usable pseudo-header set is answered with a `400`
    /// on the stream instead of reaching the origin.
    func testClientLegUnsupportedSchemeAnsweredWith400() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        defer { harness.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        // `ws` requires extended CONNECT (RFC 8441, #97), which the direct leg does
        // not support; the same refusal covers every other non-http scheme.
        let streamID = try client.request(scheme: "ws", authority: "127.0.0.1:\(harness.originPort)", path: "/ws")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [400])
        XCTAssertTrue(harness.waitForFlows(matching: { _ in true }, count: 1, timeout: 1).isEmpty, "a refused request creates no flow")
    }

    // MARK: - CONNECT over h2 (RFC 7540 §8.3)

    /// CONNECT opens a DATA-relayed tunnel: the client's tunnel bytes cross verbatim
    /// to the raw upstream, and its responses come back as DATA on the stream. The
    /// echo host is excluded from decryption, which is what makes the tunnel opaque.
    func testClientLegConnectTunnelRelaysDataBothWays() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        harness.engine.sslProxyingPolicy = SSLProxyingPolicy(exclude: ["127.0.0.1"])
        let echo = try RawEchoServer()
        let echoPort = try echo.start()
        defer { harness.stop(); echo.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.sendConnect(authority: "127.0.0.1:\(echoPort)")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [200], "the tunnel answers with a bare h2 200")

        try client.sendTunnelData(streamID, Data("tunnel-ping".utf8))
        XCTAssertEqual(try client.waitForTunnelData(on: streamID, timeout: 5), Data("tunnel-ping".utf8), "the echo comes back as DATA on the stream")
    }

    /// A CONNECT to a decryption-enabled host is refused with `501` and a diagnostic:
    /// MITM would mean a TLS handshake inside the stream's DATA frames, and no client
    /// that needs it is known (#98). The connection itself survives.
    func testClientLegConnectToDecryptionEnabledHostIsRefused() throws {
        let harness = try makeHarness(clientLeg: true, originBody: "unused")
        let echo = try RawEchoServer()
        let echoPort = try echo.start()
        defer { harness.stop(); echo.stop() }

        let client = try H2ProxyClient(proxyPort: harness.engine.boundPort!)
        defer { client.close() }
        let streamID = try client.sendConnect(authority: "127.0.0.1:\(echoPort)")

        XCTAssertEqual(client.waitForStatuses(count: 1, on: streamID, timeout: 5), [501])
        XCTAssertTrue(harness.waitForDiagnostic(containing: "decryption-enabled", timeout: 5), "the refusal names the reason")
        XCTAssertTrue(harness.collector.all.isEmpty, "a refused tunnel creates no flow")

        // The connection survives the refused stream: a following plain request works.
        let next = try client.request(scheme: "http", authority: "127.0.0.1:\(harness.originPort)", path: "/after")
        XCTAssertEqual(client.waitForStatuses(count: 1, on: next, timeout: 5), [200])
    }

    // MARK: - Harness

    private final class DetectedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var detected = false
        var value: Bool {
            lock.lock(); defer { lock.unlock() }
            return detected
        }
        func mark() {
            lock.lock()
            detected = true
            lock.unlock()
        }
    }

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        /// The plain-TCP origin (h1) for `:scheme http` and proxied h1 requests.
        let originPort: Int
        /// The TLS origin (h1) for `:scheme https` and CONNECT-tunnel curls, when made.
        let tlsOriginPort: Int?
        let caURL: URL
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

        /// True once a diagnostic containing `text` has been emitted.
        func waitForDiagnostic(containing text: String, timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if collector.diagnosticMessages.contains(where: { $0.contains(text) }) { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return collector.diagnosticMessages.contains { $0.contains(text) }
        }
    }

    private func makeHarness(
        clientLeg: Bool,
        originBody: String,
        tlsOrigin: Bool = false,
        maxRequestBodyBytes: Int = 64 * 1024 * 1024
    ) throws -> Harness {
        let ca = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let plainOrigin = try OriginServer(tls: false, body: originBody)
        let plainPort = try plainOrigin.start()

        var tlsOriginServer: OriginServer?
        var tlsPort: Int?
        if tlsOrigin {
            let leaf = try ca.makeLeafCertificate(forHost: "127.0.0.1")
            let origin = try OriginServer(
                tls: true,
                certificatePEM: leaf.certificatePEM,
                privateKeyPEM: leaf.privateKeyPEM,
                body: originBody
            )
            tlsPort = try origin.start()
            tlsOriginServer = origin
        }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                maxRequestBodyBytes: maxRequestBodyBytes,
                http2ClientLegEnabled: clientLeg
            ),
            authority: ca
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-test-\(UUID().uuidString).pem")
        try ca.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            collector: collector,
            originPort: plainPort,
            tlsOriginPort: tlsPort,
            caURL: caURL,
            stop: {
                engine.stop()
                plainOrigin.stop()
                tlsOriginServer?.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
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

// MARK: - h2 client fixture

/// Records what the client leg of the fixture decodes: response frames per stream,
/// tunnel DATA, and when the connection ends or errors.
private final class H2FrameCollector: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let lock = NSLock()
    private var frames: [(HTTP2StreamID, HTTP2Frame.FramePayload)] = []
    private var ended = false
    private var error: Error?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        lock.lock()
        frames.append((frame.streamID, frame.payload))
        lock.unlock()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        lock.lock()
        self.error = error
        ended = true
        lock.unlock()
    }

    func channelInactive(context: ChannelHandlerContext) {
        lock.lock()
        ended = true
        lock.unlock()
    }

    var connectionEnded: Bool {
        lock.lock(); defer { lock.unlock() }
        return ended
    }

    /// All payloads seen on `streamID`, in order.
    func payloads(on streamID: HTTP2StreamID) -> [HTTP2Frame.FramePayload] {
        lock.lock(); defer { lock.unlock() }
        return frames.filter { $0.0 == streamID }.map { $0.1 }
    }

    /// The DATA frame bodies seen on `streamID`, concatenated.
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

/// A real HTTP/2 prior-knowledge client speaking directly to the proxy listener: the
/// stand-in for a client that refuses HTTP/1.1 toward proxies (#98).
///
/// `NIOHTTP2Handler` in client mode writes the connection preface and its SETTINGS
/// itself, which is precisely what the listener's sniffer must recognize.
private final class H2ProxyClient {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let collector: H2FrameCollector
    private let channel: Channel
    private var nextStreamID: Int = 1

    init(proxyPort: Int) throws {
        let collector = H2FrameCollector()
        self.collector = collector
        channel = try ClientBootstrap(group: group)
            .connect(host: "127.0.0.1", port: proxyPort)
            .wait()
        // Client mode writes the connection preface and SETTINGS itself, on add —
        // which is exactly what the listener's sniffer must recognize.
        try channel.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: "h2-client").wait()
        try channel.pipeline.addHandler(collector, name: "h2-client-collector").wait()
    }

    func close() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }

    /// Open a request stream. With a body, the DATA is split into two frames at
    /// `splitBodyAfter` bytes so the multi-frame path is exercised; without one, the
    /// HEADERS carry END_STREAM themselves.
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
        let headEndStream = endStream && (body == nil)
        write(HTTP2Frame(streamID: streamID, payload: .headers(.init(headers: block, endStream: headEndStream))))
        if let body {
            writeBody(body, to: streamID, splitAfter: splitBodyAfter, endStream: endStream)
        }
        return streamID
    }

    /// Open a CONNECT tunnel (RFC 7540 §8.3): `:method CONNECT` with `:authority`,
    /// no `:scheme` or `:path`.
    func sendConnect(authority: String) throws -> HTTP2StreamID {
        let streamID = HTTP2StreamID(nextStreamID)
        nextStreamID += 2
        var block = HPACKHeaders()
        block.add(name: ":method", value: "CONNECT")
        block.add(name: ":authority", value: authority)
        write(HTTP2Frame(streamID: streamID, payload: .headers(.init(headers: block, endStream: false))))
        return streamID
    }

    func sendTunnelData(_ streamID: HTTP2StreamID, _ data: Data) throws {
        var buffer = channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        write(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(buffer), endStream: false))))
    }

    func sendRST(_ streamID: HTTP2StreamID) {
        write(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel)))
    }

    func sendGoAway(lastStreamID: Int) {
        write(HTTP2Frame(
            streamID: .rootStream,
            payload: .goAway(lastStreamID: HTTP2StreamID(lastStreamID), errorCode: .noError, opaqueData: nil)
        ))
    }

    private func writeBody(_ body: Data, to streamID: HTTP2StreamID, splitAfter: Int?, endStream: Bool) {
        let splitAt = splitAfter.map { min($0, body.count) } ?? body.count
        let first = body.prefix(splitAt)
        let rest = body.dropFirst(splitAt)
        if !first.isEmpty {
            var buffer = channel.allocator.buffer(capacity: first.count)
            buffer.writeBytes(first)
            write(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(buffer), endStream: false))))
        }
        var tail = channel.allocator.buffer(capacity: rest.count)
        tail.writeBytes(rest)
        write(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(tail), endStream: endStream))))
    }

    /// Response statuses already collected for `streamID`, without waiting.
    func statuses(on streamID: HTTP2StreamID) -> [Int] {
        collector.payloads(on: streamID).compactMap { payload in
            if case .headers(let headers) = payload, let status = headers.headers[":status"].first {
                return Int(status)
            }
            return nil
        }
    }

    private func write(_ frame: HTTP2Frame) {
        channel.writeAndFlush(NIOAny(frame), promise: nil)
    }

    // MARK: - Waiting (the engine is real; poll like the curl fixtures do)

    func waitForConnectionEnd(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if collector.connectionEnded { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return collector.connectionEnded
    }

    func waitForStatuses(count: Int, on streamID: HTTP2StreamID, timeout: TimeInterval) -> [Int] {
        let deadline = Date().addingTimeInterval(timeout)
        var statuses: [Int] = []
        while Date() < deadline {
            statuses = collector.payloads(on: streamID).compactMap { payload in
                if case .headers(let headers) = payload, let status = headers.headers[":status"].first {
                    return Int(status)
                }
                return nil
            }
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

    /// DATA frames only, so a tunnel's payload can be asserted without the CONNECT
    /// answer's HEADERS in the way.
    func waitForTunnelData(on streamID: HTTP2StreamID, timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let data = collector.data(on: streamID)
            if !data.isEmpty { return data }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return collector.data(on: streamID)
    }
}

/// A raw TCP echo server: the tunnel peer for the CONNECT-over-h2 fixtures, so the
/// relay is proven in both directions against real bytes.
private final class RawEchoServer {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?

    func start() throws -> Int {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(EchoHandler(), name: "echo")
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

private final class EchoHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}
