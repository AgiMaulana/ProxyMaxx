import XCTest
import Foundation
import NIOCore
import NIOHTTP2
import NIOHPACK
import CertKit
@testable import ProxyKit
@testable import FlowKit

/// The h2 connection identifier (#96): every stream a tunnel multiplexed carries the
/// number the engine gave that tunnel, so the flow list can group and filter by
/// connection. The identifier is assigned by the engine, applied by the capture, and
/// never fabricated where no tunnel was decoded.
final class HTTP2ConnectionGroupingTests: XCTestCase {
    // MARK: - Capture level

    /// Two streams multiplexed on one tunnel share the capture's connection identifier.
    func testStreamsOnOneCaptureShareTheConnectionID() {
        let emit = FlowBox()
        let capture = Self.makeCapture(connectionID: 3, emit: emit)

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/first")],
            endStream: true
        ))
        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: true))
        capture.observeClientFrame(Self.headersFrame(
            streamID: 3,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/second")],
            endStream: true
        ))
        capture.observeOriginFrame(Self.headersFrame(streamID: 3, fields: [(":status", "404")], endStream: true))

        let flows = emit.all
        XCTAssertEqual(flows.count, 2)
        XCTAssertEqual(Set(flows.compactMap(\.connectionID)), [3], "both streams name the tunnel they rode")
    }

    /// A capture built without a number tags nothing: HTTP/1.1 capture paths never
    /// construct a connection identifier, and neither may the capture invent one.
    func testCaptureWithoutConnectionIDLeavesFlowsUntagged() {
        let emit = FlowBox()
        let capture = Self.makeCapture(emit: emit)

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/only")],
            endStream: true
        ))
        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: true))

        let flows = emit.all
        XCTAssertEqual(flows.count, 1)
        XCTAssertNil(flows.first?.connectionID)
    }

    // MARK: - Engine level

    /// Flows the engine emits for a decoded h2 tunnel carry a connection number. Which
    /// number is the session's business; the pin is that decoded streams are always
    /// tagged, because an untagged h2 flow would silently drop out of connection scope.
    func testEngineTagsDecodedH2FlowsWithAConnectionID() throws {
        let harness = try makeHarness(originBody: "{\"grouped\":true}")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/grouped")
        XCTAssertEqual(result.status, 0, result.output)

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        let connectionID = try XCTUnwrap(flow?.connectionID, "a decoded h2 flow carries its tunnel's number")
        XCTAssertGreaterThanOrEqual(connectionID, 1)
    }

    /// The opaque pass-through flow (#80) names the tunnel too: it is the connection's
    /// own flow, and filtering by connection should keep it visible alongside decoded
    /// streams.
    func testEngineTagsTheOpaquePassThroughFlowWithAConnectionID() throws {
        let harness = try makeHarness(originBody: "{\"opaque\":true}", decoding: false)
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/opaque")
        XCTAssertEqual(result.status, 0, result.output)

        let flow = harness.waitForOpaqueH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.method, "PRI")
        XCTAssertNotNil(flow?.connectionID, "the connection-level flow carries the tunnel's number")
    }

    // MARK: - Fixtures

    /// Collects the flows a capture emits, keyed by flow ID, so tests assert on the
    /// final snapshot of each stream.
    private final class FlowBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flows: [UUID: Flow] = [:]
        func handle(_ flow: Flow) {
            lock.lock()
            flows[flow.id] = flow
            lock.unlock()
        }
        var all: [Flow] {
            lock.lock(); defer { lock.unlock() }
            return Array(flows.values)
        }
    }

    private static func makeCapture(
        connectionID: Int? = nil,
        emit: FlowBox
    ) -> HTTP2StreamCapture {
        HTTP2StreamCapture(
            target: ("example.com", 443),
            configuration: ProxyConfiguration(),
            clientApp: nil,
            clientAddress: nil,
            connectionID: connectionID,
            onEmit: { emit.handle($0) }
        )
    }

    private static func headersFrame(
        streamID: Int,
        fields: [(String, String)],
        endStream: Bool
    ) -> HTTP2Frame {
        var hpack = HPACKHeaders()
        for (name, value) in fields {
            hpack.add(name: name, value: value)
        }
        return HTTP2Frame(
            streamID: HTTP2StreamID(streamID),
            payload: .headers(.init(headers: hpack, endStream: endStream))
        )
    }

    // MARK: - Engine harness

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
            return try HTTP2ConnectionGroupingTests.runCurl(arguments)
        }

        /// The first decoded h2 flow, completed when its stream closes.
        func waitForH2Flow(timeout: TimeInterval) -> Flow? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let flow = collector.all.first(where: {
                    $0.request.httpVersion == "HTTP/2" && $0.response != nil
                }) {
                    return flow
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return nil
        }

        /// The Phase 1 connection-level flow: tagged `HTTP/2`, never decoded.
        func waitForOpaqueH2Flow(timeout: TimeInterval) -> Flow? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let flow = collector.all.first(where: { $0.request.method == "PRI" }) {
                    return flow
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return nil
        }
    }

    private func makeHarness(
        originBody: String,
        decoding: Bool = true
    ) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            mode: .plain,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                http2DecodingEnabled: decoding
            ),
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
