import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// HTTP/2 Phase 3 fixtures (#82): decode-only MITM visibility, behind the
/// `http2DecodingEnabled` flag.
///
/// With the flag on, an intercepted h2 tunnel is decoded into one flow per stream —
/// method/path/host from the pseudo-headers, bodies from DATA frames, trailers folded
/// into the header list. With it off, the Phase 1 byte pass-through must be untouched.
final class HTTP2Phase3Tests: XCTestCase {
    // MARK: - Flag on: decoded flows

    /// `curl --http2` through the proxy (MITM on) shows a fully decoded request and
    /// response: real method, path, host, headers, status, and body — not the opaque
    /// connection-level flow Phase 1 captures.
    func testHTTP2DecodedFlowCapturesRequestAndResponse() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"decoded\":true}")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/decoded")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"decoded\":true}")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow, "the exchange must be captured")
        XCTAssertEqual(flow?.request.method, "GET")
        XCTAssertEqual(flow?.request.path, "/decoded")
        XCTAssertEqual(flow?.request.host, "127.0.0.1")
        XCTAssertEqual(flow?.request.port, harness.originPort)
        XCTAssertEqual(flow?.request.scheme, "https")
        XCTAssertEqual(flow?.request.httpVersion, "HTTP/2")
        XCTAssertNotNil(flow?.request.headers["user-agent"], "request headers arrive decoded from HPACK")
        XCTAssertEqual(flow?.isIntercepted, true)
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.response?.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.response?.body, Data("{\"decoded\":true}".utf8))
        XCTAssertNil(flow?.error)
        XCTAssertNotNil(flow?.timing.end, "the flow completes when the stream ends")
        XCTAssertEqual(harness.collector.all.count, 1, "one stream, one flow")
    }

    /// A request body arrives across DATA frames and is captured whole.
    func testHTTP2DecodedFlowCapturesRequestBody() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "echo-target")
        defer { harness.stop() }

        let result = try harness.curl(
            ["--http2", "--request", "POST", "--header", "content-type: text/plain", "--data", "posted-payload"],
            path: "/upload"
        )
        XCTAssertEqual(result.status, 0, result.output)

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.method, "POST")
        XCTAssertEqual(flow?.request.body, Data("posted-payload".utf8))
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.response?.body, Data("echo-target".utf8))
    }

    /// Several streams multiplexed on one tunnel appear as separate flows, each with
    /// its own request and response.
    func testConcurrentStreamsCaptureAsSeparateFlows() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"multi\":true}")
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let result = try HTTP2Phase3Tests.runCurl([
            "-sS", "--max-time", "20", "--http2", "--parallel",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
            "https://127.0.0.1:\(port)/first",
            "https://127.0.0.1:\(port)/second",
        ])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"multi\":true}{\"multi\":true}")

        let flows = harness.waitForH2Flows(count: 2, timeout: 5)
        XCTAssertEqual(flows.count, 2, "two streams, two flows: \(harness.collector.all.map { $0.request.path })")
        XCTAssertEqual(Set(flows.map { $0.request.path }), ["/first", "/second"])
        for flow in flows {
            XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
            XCTAssertEqual(flow.response?.statusCode, 200)
            XCTAssertEqual(flow.response?.body, Data("{\"multi\":true}".utf8))
            XCTAssertNil(flow.error)
        }
    }

    /// A gRPC-style exchange (DATA body closed by `grpc-status` trailers) is captured
    /// with the trailers folded into the response headers.
    func testGRPCStyleTrailersFoldIntoResponseHeaders() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "grpc-payload", mode: .grpc)
        defer { harness.stop() }

        let result = try harness.curl(
            ["--http2", "--request", "POST", "--header", "content-type: application/grpc", "--data", "grpc-request"],
            path: "/pkg.Service/Method"
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("grpc-payload"), result.output)

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.method, "POST")
        XCTAssertEqual(flow?.request.path, "/pkg.Service/Method")
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.response?.headers["grpc-status"], "0", "response trailers belong in the header list")
        XCTAssertTrue(flow?.response?.body.contains(Data("grpc-payload".utf8)) ?? false, "the DATA frame body is captured")
        XCTAssertNil(flow?.error)
        XCTAssertNotNil(flow?.timing.end, "trailers close the stream and the flow")
    }

    // MARK: - Flag off: Phase 1 parity

    /// With the flag off (the default), an h2 tunnel is still the Phase 1 byte
    /// pass-through: one opaque connection-level flow, no decoded streams.
    func testFlagOffKeepsThePhase1PassThrough() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"opaque\":true}", decoding: false)
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/opaque")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"opaque\":true}")

        let flow = harness.waitForOpaqueH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.method, "PRI", "the RFC 7540 §3.5 connection preface is the flow's head")
        XCTAssertEqual(flow?.request.httpVersion, "HTTP/2")
        XCTAssertNil(flow?.response, "frames stay opaque with decoding off")
        XCTAssertEqual(harness.collector.all.count, 1)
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
            return try HTTP2Phase3Tests.runCurl(arguments)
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

        /// Distinct decoded h2 flows, waited for until `count` have appeared.
        func waitForH2Flows(count: Int, timeout: TimeInterval) -> [Flow] {
            let deadline = Date().addingTimeInterval(timeout)
            var seen: [Flow] = []
            while Date() < deadline {
                seen = collector.all.filter { $0.request.httpVersion == "HTTP/2" && $0.response != nil }
                if seen.count >= count { return seen }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return seen
        }
    }

    private func makeHarness(
        origin alpn: H2TestServer.ALPNConfiguration,
        originBody: String,
        mode: H2TestServer.ResponseMode = .plain,
        decoding: Bool = true
    ) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: alpn,
            mode: mode,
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
