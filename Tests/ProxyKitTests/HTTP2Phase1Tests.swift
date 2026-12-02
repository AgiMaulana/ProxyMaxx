import XCTest
import Foundation
import NIOCore
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// HTTP/2 Phase 1 fixtures (#80): ALPN plumbing.
///
/// The negotiation is mirror-serialized through the client's ClientHello: the MITM side
/// advertises h2 only when the origin actually negotiated it, so an h2-capable client
/// reaches an h2 origin as a decrypted pass-through (tagged `HTTP/2`, bodies opaque
/// until Phase 2/3) while an h1-only origin keeps the silent HTTP/1.1 fallback — the
/// Phase 0 baseline that must not move.
final class HTTP2Phase1Tests: XCTestCase {
    // MARK: - Acceptance (#80): `curl --http2` through MITM reaches an h2-only origin

    /// Flips the Phase 0 pin `testH2OnlyOriginIsUnreachableThroughMITMToday`: the
    /// upstream leg now offers `h2, http/1.1` and mirrors the origin's h2 answer onto
    /// the client leg, so no 1.1 downgrade is forced anymore.
    func testH2OnlyOriginIsReachableThroughMITMWithH2Client() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"h2-alpn\":true}")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/alpn")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"h2-alpn\":true}")
    }

    /// The h2 tunnel is captured as exactly one connection-level flow tagged `HTTP/2`,
    /// with no parsed response — frames stay opaque until the engine phases land.
    func testHTTP2PassThroughProducesH2TaggedFlow() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"h2-flow\":true}")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/flow")
        XCTAssertEqual(result.status, 0, result.output)

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow, "the h2 tunnel must be captured as a flow")
        XCTAssertEqual(flow?.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.request.method, "PRI", "the RFC 7540 §3.5 connection preface is the flow's head")
        XCTAssertEqual(flow?.request.host, "127.0.0.1")
        XCTAssertEqual(flow?.request.port, harness.originPort)
        XCTAssertEqual(flow?.isIntercepted, true)
        XCTAssertNil(flow?.response, "h2 frames are opaque in Phase 1")
        XCTAssertNotNil(flow?.timing.end, "the flow completes when the tunnel closes")
        XCTAssertEqual(harness.collector.all.count, 1, "an h2 tunnel must not produce an HTTP/1.1 flow")
    }

    // MARK: - ClientHello parser

    func testClientHelloParsesALPNOffersInClientOrder() {
        let hello = Self.makeClientHello(alpnProtocols: ["h2", "http/1.1"])
        XCTAssertEqual(ClientHello.inspect(hello), .complete(protocols: ["h2", "http/1.1"], serverName: nil))
    }

    func testClientHelloWithoutALPNExtensionReportsNoOffer() {
        let hello = Self.makeClientHello(alpnProtocols: nil)
        XCTAssertEqual(ClientHello.inspect(hello), .complete(protocols: [], serverName: nil))
    }

    func testClientHelloSpanningTwoRecordsParses() {
        // A ClientHello fragmented across TLS records must still be recognized once
        // both halves are buffered: the parser works on accumulated bytes.
        let hello = Self.makeClientHello(alpnProtocols: ["h2"])
        var bytes = hello
        let full = bytes.readBytes(length: bytes.readableBytes) ?? []

        let split = full.count / 2
        var first = ByteBufferAllocator().buffer(capacity: split)
        first.writeBytes(full.prefix(split))
        var second = ByteBufferAllocator().buffer(capacity: full.count - split)
        second.writeBytes(full.dropFirst(split))

        XCTAssertEqual(ClientHello.inspect(first), .needMore)

        var combined = first
        combined.writeBuffer(&second)
        XCTAssertEqual(ClientHello.inspect(combined), .complete(protocols: ["h2"], serverName: nil))
    }

    func testRecordThatIsNotAClientHelloIsRejected() {
        // Application-data record type (0x17) instead of a handshake (0x16).
        var appData = ByteBufferAllocator().buffer(capacity: 8)
        appData.writeBytes([0x17, 0x03, 0x03, 0x00, 0x01, 0x00])
        XCTAssertEqual(ClientHello.inspect(appData), .notAClientHello)

        // A handshake record whose message is not a ClientHello (0x02 = ServerHello).
        var serverHello = ByteBufferAllocator().buffer(capacity: 8)
        serverHello.writeInteger(UInt8(0x16))
        serverHello.writeBytes([0x03, 0x03])
        serverHello.writeInteger(UInt16(1))
        serverHello.writeInteger(UInt8(0x02))
        XCTAssertEqual(ClientHello.inspect(serverHello), .notAClientHello)
    }

    func testShortRecordNeedsMoreBytes() {
        var bytes = ByteBufferAllocator().buffer(capacity: 4)
        bytes.writeBytes([0x16, 0x03, 0x01])
        XCTAssertEqual(ClientHello.inspect(bytes), .needMore)
    }

    func testALPNListWithMalformedLengthsIsNotTrusted() {
        // The list claims more bytes than the extension payload holds.
        var body = ByteBufferAllocator().buffer(capacity: 64)
        body.writeBytes([0x03, 0x03])
        body.writeBytes([UInt8](repeating: 0x22, count: 32))
        body.writeInteger(UInt8(0))
        body.writeInteger(UInt16(2))
        body.writeBytes([0x13, 0x01])
        body.writeInteger(UInt8(1))
        body.writeBytes([0x00])

        var alpn = ByteBufferAllocator().buffer(capacity: 16)
        alpn.writeInteger(UInt16(6)) // list claims 6, but only 3 follow
        alpn.writeInteger(UInt8(2))
        alpn.writeBytes(Array("h2".utf8))

        var extensions = ByteBufferAllocator().buffer(capacity: 16)
        extensions.writeInteger(UInt16(0x0010))
        extensions.writeInteger(UInt16(alpn.readableBytes))
        extensions.writeBuffer(&alpn)

        body.writeInteger(UInt16(extensions.readableBytes))
        body.writeBuffer(&extensions)

        var handshake = ByteBufferAllocator().buffer(capacity: 64)
        handshake.writeInteger(UInt8(0x01))
        handshake.writeInteger(UInt8((body.readableBytes >> 16) & 0xff))
        handshake.writeInteger(UInt8((body.readableBytes >> 8) & 0xff))
        handshake.writeInteger(UInt8(body.readableBytes & 0xff))
        handshake.writeBuffer(&body)

        var record = ByteBufferAllocator().buffer(capacity: 64)
        record.writeInteger(UInt8(0x16))
        record.writeBytes([0x03, 0x01])
        record.writeInteger(UInt16(handshake.readableBytes))
        record.writeBuffer(&handshake)

        XCTAssertEqual(ClientHello.inspect(record), .notAClientHello)
    }

    // MARK: - ClientHello fixture

    /// A minimal, well-formed TLS 1.2 ClientHello record with an optional ALPN extension.
    private static func makeClientHello(alpnProtocols: [String]?) -> ByteBuffer {
        let allocator = ByteBufferAllocator()
        var body = allocator.buffer(capacity: 128)
        body.writeBytes([0x03, 0x03]) // legacy_version
        body.writeBytes([UInt8](repeating: 0x11, count: 32)) // random
        body.writeInteger(UInt8(0)) // session_id: empty
        body.writeInteger(UInt16(2))
        body.writeBytes([0x13, 0x01]) // one cipher suite (TLS_AES_128_GCM_SHA256)
        body.writeInteger(UInt8(1))
        body.writeBytes([0x00]) // compression: null

        var extensions = allocator.buffer(capacity: 64)
        if let alpnProtocols {
            var list = allocator.buffer(capacity: 32)
            for name in alpnProtocols {
                list.writeInteger(UInt8(name.utf8.count))
                list.writeBytes(name.utf8)
            }
            var alpn = allocator.buffer(capacity: 32)
            alpn.writeInteger(UInt16(list.readableBytes))
            alpn.writeBuffer(&list)
            extensions.writeInteger(UInt16(0x0010))
            extensions.writeInteger(UInt16(alpn.readableBytes))
            extensions.writeBuffer(&alpn)
        }
        body.writeInteger(UInt16(extensions.readableBytes))
        body.writeBuffer(&extensions)

        var handshake = allocator.buffer(capacity: 160)
        handshake.writeInteger(UInt8(0x01)) // ClientHello
        handshake.writeInteger(UInt8((body.readableBytes >> 16) & 0xff))
        handshake.writeInteger(UInt8((body.readableBytes >> 8) & 0xff))
        handshake.writeInteger(UInt8(body.readableBytes & 0xff))
        handshake.writeBuffer(&body)

        var record = allocator.buffer(capacity: 192)
        record.writeInteger(UInt8(0x16))
        record.writeBytes([0x03, 0x01])
        record.writeInteger(UInt16(handshake.readableBytes))
        record.writeBuffer(&handshake)
        return record
    }

    // MARK: - Harness

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let originPort: Int
        let caURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "20"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: [
                "--proxy", "http://127.0.0.1:\(engine.boundPort!)",
                "--cacert", caURL.path,
                "https://127.0.0.1:\(originPort)\(path)",
            ])
            return try HTTP2Phase1Tests.runCurl(arguments)
        }

        /// The tunnel's connection-level flow, completed when the tunnel closes.
        func waitForH2Flow(timeout: TimeInterval) -> Flow? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let flow = collector.all.first(where: { $0.request.httpVersion == "HTTP/2" }) {
                    return flow
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return nil
        }
    }

    private func makeHarness(
        origin alpn: H2TestServer.ALPNConfiguration,
        originBody: String,
        decoding: Bool = false
    ) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: alpn,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        // Phase 5 (#84) flipped `http2DecodingEnabled` on by default; this suite keeps
        // pinning the *pass-through path*, so it builds the engine with the flag
        // explicitly off rather than relying on the default.
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2DecodingEnabled: decoding),
            authority: engineCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-test-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            collector: collector,
            originPort: originPort,
            caURL: caURL,
            stop: {
                engine.stop()
                origin.stop()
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
