import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit
import CodeGenKit

/// HTTP/2 Phase 4 fixtures (#83): feature parity — Map Local and code generation on
/// h2 streams, behind the same `http2DecodingEnabled` flag as Phase 3.
///
/// A matched rule answers the stream locally with correct h2 framing and its frames
/// never reach the origin; an unusable rule falls through to the origin like it does
/// on HTTP/1.1. Rule matching and cURL generation ride on the request the Phase 3
/// pseudo-header mapping produces, so the parity work is exercised end to end against
/// a real h2 origin.
final class HTTP2Phase4Tests: XCTestCase {
    // MARK: - Map Local on h2 streams

    /// A Map Local rule matched against an h2 stream answers from the local file: the
    /// client sees the file's body, the flow records the local source, and the origin's
    /// body never appears — the stream was never forwarded upstream.
    func testMapLocalServesH2StreamFromLocalFile() throws {
        let bodyFile = try Self.writeTemporaryFile("mapped", contents: "{\"mapped\":true}")
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let harness = try makeHarness(originBody: "{\"from-origin\":true}") { originPort in
            [Self.pathRule("/mapped", destination: .file(bodyFile.path), port: originPort)]
        }
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/mapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"mapped\":true}")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow, "the locally served exchange must still be captured")
        XCTAssertEqual(flow?.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.request.path, "/mapped")
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.response?.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.response?.body, Data("{\"mapped\":true}".utf8))
        XCTAssertNotNil(flow?.localMapSource, "the flow records that Map Local answered it")
        XCTAssertNil(flow?.error)
        XCTAssertNotNil(flow?.timing.end)
    }

    /// A rule whose content is unusable falls through to the origin, matching the
    /// documented HTTP/1.1 behaviour for a missing mapped file.
    func testMapLocalUnusableRuleFallsThroughToOrigin() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-missing-\(UUID().uuidString).json")

        let harness = try makeHarness(originBody: "{\"from-origin\":true}") { originPort in
            [Self.pathRule("/mapped", destination: .file(missing.path), port: originPort)]
        }
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/mapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"from-origin\":true}")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertNil(flow?.localMapSource, "the fall-through is not recorded as a local serve")
        XCTAssertEqual(flow?.response?.body, Data("{\"from-origin\":true}".utf8))
    }

    /// A HEAD request on an h2 stream is answered with headers only: the response
    /// carries the mapped body's `Content-Length` without any DATA frame, the way the
    /// HTTP/1.1 path suppresses the body for HEAD.
    func testMapLocalAnswersHEADOnH2StreamWithoutABody() throws {
        let bodyFile = try Self.writeTemporaryFile("head", contents: "{\"head-body\":true}")
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let harness = try makeHarness(originBody: "{\"from-origin\":true}") { originPort in
            [Self.pathRule("/mapped", destination: .file(bodyFile.path), port: originPort)]
        }
        defer { harness.stop() }

        let result = try harness.curl(["--http2", "--head"], path: "/mapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("HTTP/2"), "the HEAD response is spoken over h2")
        XCTAssertTrue(result.output.contains("200"), result.output)
        XCTAssertTrue(result.output.contains("content-length: 18"), "HEAD names the would-be body length")
        XCTAssertTrue(result.output.hasSuffix("\r\n"), "curl -I prints headers only — no body followed the head")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.method, "HEAD")
        XCTAssertEqual(flow?.response?.body, Data("{\"head-body\":true}".utf8),
                       "the captured response carries the mapped body, as on HTTP/1.1")
        XCTAssertNotNil(flow?.localMapSource)
    }

    /// A rule's delay holds the mapped response back — the exchange takes at least the
    /// configured delay — and the flow still completes.
    func testMapLocalDelayAppliesOnH2Stream() throws {
        let bodyFile = try Self.writeTemporaryFile("delayed", contents: "{\"delayed\":true}")
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let harness = try makeHarness(originBody: "{\"from-origin\":true}") { originPort in
            [Self.pathRule("/mapped", destination: .file(bodyFile.path), port: originPort, delay: 2)]
        }
        defer { harness.stop() }

        let started = Date()
        let result = try harness.curl(["--http2"], path: "/mapped")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"delayed\":true}")
        XCTAssertGreaterThanOrEqual(elapsed, 1.5, "the rule's delay holds the response back")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.response?.body, Data("{\"delayed\":true}".utf8))
    }

    /// Two streams multiplexed on one tunnel split cleanly: the mapped stream is
    /// answered locally while its neighbour on the same connection still reaches the
    /// origin — per-stream suppression, not per-connection.
    func testMappedStreamLeavesSiblingStreamUntouched() throws {
        let bodyFile = try Self.writeTemporaryFile("split", contents: "{\"mapped\":true}")
        defer { try? FileManager.default.removeItem(at: bodyFile) }

        let harness = try makeHarness(originBody: "{\"from-origin\":true}") { originPort in
            [Self.pathRule("/mapped", destination: .file(bodyFile.path), port: originPort)]
        }
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let result = try HTTP2Phase4Tests.runCurl([
            "-sS", "--max-time", "20", "--http2", "--parallel",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
            "https://127.0.0.1:\(port)/mapped",
            "https://127.0.0.1:\(port)/unmapped",
        ])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("{\"mapped\":true}"), result.output)
        XCTAssertTrue(result.output.contains("{\"from-origin\":true}"), result.output)

        let flows = harness.waitForH2Flows(count: 2, timeout: 5)
        XCTAssertEqual(flows.count, 2)
        let mapped = flows.first { $0.request.path == "/mapped" }
        let unmapped = flows.first { $0.request.path == "/unmapped" }
        XCTAssertNotNil(mapped?.localMapSource)
        XCTAssertEqual(mapped?.response?.body, Data("{\"mapped\":true}".utf8))
        XCTAssertNil(unmapped?.localMapSource)
        XCTAssertEqual(unmapped?.response?.body, Data("{\"from-origin\":true}".utf8))
    }

    // MARK: - RuleKit matching on h2 flows

    /// Rule matching works on the request the pseudo-header mapping produces: method,
    /// host, port, path, query, and headers all resolve, so Map Local and matching
    /// rules need no h2-specific branch.
    func testRuleMatchersResolveH2FlowRequests() {
        let request = HTTPRequest(
            method: "POST",
            scheme: "https",
            host: "api.example.com",
            port: 443,
            path: "/v2/users?limit=10",
            httpVersion: "HTTP/2",
            headers: FlowKit.HTTPHeaders([
                .init(name: "content-type", value: "application/grpc"),
                .init(name: "x-trace", value: "abc"),
            ]),
            body: Data()
        )

        XCTAssertTrue(MapLocalMatcher.matches(
            Self.pathRule("/v2/", url: "api.example.com/v2/*", matchStyle: .wildcard, destination: .file("/unused"), port: nil),
            request: request
        ))
        XCTAssertFalse(MapLocalMatcher.matches(
            Self.pathRule("/v1/", url: "api.example.com/v1/*", matchStyle: .wildcard, destination: .file("/unused"), port: nil),
            request: request
        ))

        let grpcMethod = MatchingRule(
            name: "grpc",
            logic: .and,
            conditions: [
                MatchCondition(field: .method, op: .equals, value: "POST"),
                MatchCondition(field: .host, op: .equals, value: "api.example.com"),
            ]
        )
        XCTAssertTrue(RuleMatcher.matches(grpcMethod, request: request))

        let headerRule = MatchingRule(
            name: "trace",
            logic: .and,
            conditions: [MatchCondition(field: .header, name: "x-trace", op: .exists, value: "")]
        )
        XCTAssertTrue(RuleMatcher.matches(headerRule, request: request))

        let queryRule = MatchingRule(
            name: "query",
            logic: .and,
            conditions: [MatchCondition(field: .query, op: .contains, value: "limit=10")]
        )
        XCTAssertTrue(RuleMatcher.matches(queryRule, request: request))
    }

    // MARK: - CodeGenKit on h2 flows

    /// A cURL generated from an h2 flow asks curl for h2 so the replay does not
    /// silently downgrade to HTTP/1.1, and carries the full request line.
    func testCurlFromH2FlowUsesTheHTTP2Flag() {
        let request = HTTPRequest(
            method: "GET",
            scheme: "https",
            host: "api.example.com",
            port: 443,
            path: "/v2/users",
            httpVersion: "HTTP/2",
            headers: FlowKit.HTTPHeaders([.init(name: "authorization", value: "Bearer tok")]),
            body: Data()
        )
        let command = CurlCommand.make(from: request)
        XCTAssertTrue(command.contains("--http2"), command)
        XCTAssertTrue(command.contains("https://api.example.com/v2/users"), command)
        XCTAssertTrue(command.contains("--header 'authorization: Bearer tok'"), command)

        let http1Request = HTTPRequest(
            method: "GET", scheme: "https", host: "api.example.com", port: 443,
            path: "/v2/users", httpVersion: "HTTP/1.1", headers: FlowKit.HTTPHeaders(), body: Data()
        )
        XCTAssertFalse(CurlCommand.make(from: http1Request).contains("--http2"))
    }

    /// The cURL generated from a captured h2 flow replays successfully against the
    /// origin — with `--http2`, over the origin's TLS — which is the acceptance
    /// criterion for code generation.
    func testCurlGeneratedFromH2FlowReplays() throws {
        let harness = try makeHarness(originBody: "{\"replayed\":true}")
        defer { harness.stop() }

        let first = try harness.curl(["--http2"], path: "/replay-me")
        XCTAssertEqual(first.status, 0, first.output)
        let flow = try XCTUnwrap(harness.waitForH2Flow(timeout: 5))

        let command = flow.curlCommand
        XCTAssertTrue(command.contains("--http2"), command)
        // The replay runs against the origin directly, so the self-signed origin
        // certificate has to be trusted for the run; the generated command itself is
        // untouched (`-sS` only quiets the meter, `--cacert` only trusts the origin).
        // A clean environment keeps inherited proxy variables from redirecting the
        // replay somewhere else.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\(command) -sS --cacert '\(harness.originCAURL.path)'"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"replayed\":true}")
    }

    // MARK: - Fixtures

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let originPort: Int
        let caURL: URL
        let originCAURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "20"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: [
                "--proxy", "http://127.0.0.1:\(engine.boundPort!)",
                "--cacert", caURL.path,
                "https://127.0.0.1:\(originPort)\(path)",
            ])
            return try HTTP2Phase4Tests.runCurl(arguments)
        }

        /// The first decoded h2 flow, completed when its stream closes.
        func waitForH2Flow(timeout: TimeInterval) -> Flow? {
            waitForH2Flows(count: 1, timeout: timeout).first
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
        originBody: String,
        rules: ((Int) -> [MapLocalRule])? = nil
    ) throws -> Harness {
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
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                http2DecodingEnabled: true
            ),
            authority: engineCA
        )
        if let rules {
            engine.mapLocalRules = rules(originPort)
        }
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-test-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)
        let originCAURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-origin-\(UUID().uuidString).pem")
        try originCA.certificatePEM.write(to: originCAURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            collector: collector,
            originPort: originPort,
            caURL: caURL,
            originCAURL: originCAURL,
            stop: {
                engine.stop()
                origin.stop()
                try? FileManager.default.removeItem(at: caURL)
                try? FileManager.default.removeItem(at: originCAURL)
            }
        )
    }

    /// A contains-style rule against this origin's loopback URL, the shape the Map
    /// Local integration suite uses.
    private static func pathRule(
        _ path: String,
        url: String? = nil,
        name: String = "h2",
        matchStyle: URLMatchStyle = .contains,
        destination: MapLocalDestination,
        port: Int?,
        delay: TimeInterval = 0
    ) -> MapLocalRule {
        let pattern = url ?? "127.0.0.1\(port.map { ":\($0)" } ?? "")\(path)"
        return MapLocalRule(
            name: name,
            url: pattern,
            matchStyle: matchStyle,
            includePath: true,
            destination: destination,
            responseDelay: delay
        )
    }

    private static func writeTemporaryFile(_ name: String, contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-\(name)-\(UUID().uuidString).json")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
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
