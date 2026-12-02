import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// Scripting on the decoded h2 tunnel — the path a browser's HTTPS actually takes.
///
/// A response script holds the origin's frames and writes the edited response onto the
/// stream, so these fixtures drive the tunnel with a real `curl --http2`.
final class ScriptingH2Tests: XCTestCase {

    func testResponseScriptEditsTheBodyOnAnH2Stream() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.scriptRules = [
            ScriptRule(
                name: "rewrite",
                url: "/scripted",
                matchStyle: .contains,
                responseScript: #"response.body = "from-script";"#
            )
        ]

        let result = try harness.curl(["--http2"], path: "/scripted")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-script", "the client receives the scripted body")

        let flow = try XCTUnwrap(harness.waitForH2Flow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.scriptedBy, "rewrite")
        XCTAssertEqual(flow.response?.body, Data("from-script".utf8))
    }

    /// A stream the rule does not match crosses verbatim, and its neighbour's script
    /// does not leak onto it.
    func testUnmatchedStreamIsUntouched() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.scriptRules = [
            ScriptRule(
                name: "only-scripted",
                url: "/scripted",
                matchStyle: .contains,
                responseScript: #"response.body = "from-script";"#
            )
        ]

        let scripted = try harness.curl(["--http2"], path: "/scripted")
        let untouched = try harness.curl(["--http2"], path: "/other")

        XCTAssertEqual(scripted.output, "from-script")
        XCTAssertEqual(untouched.output, "{\"from-origin\":true}")
    }

    /// A request script that assigns `response` answers the stream without a dial.
    func testAnsweringScriptServesTheStreamWithoutTheOrigin() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.scriptRules = [
            ScriptRule(
                name: "answer",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: #"response = { status: 418, headers: [], body: "from-script" };"#
            )
        ]

        let result = try harness.curl(["--http2", "-i"], path: "/scripted")
        XCTAssertTrue(result.output.contains("418"), result.output)
        XCTAssertTrue(result.output.hasSuffix("from-script"), result.output)
        XCTAssertTrue(harness.origin.receivedRequests.isEmpty, "the origin must never see an answered stream")
    }

    /// The h2 wire has no way to re-encode a rewritten HEADERS block from here, so a
    /// request rewrite is reported and the original request is forwarded — never
    /// silently dropped.
    func testRequestRewriteOnH2IsReportedAndForwardedUnchanged() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.scriptRules = [
            ScriptRule(
                name: "rewrite",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: #"request.path = "/rewritten";"#
            )
        ]

        let result = try harness.curl(["--http2"], path: "/scripted")
        XCTAssertEqual(result.output, "{\"from-origin\":true}")
        XCTAssertEqual(harness.origin.receivedRequests, ["GET /scripted"])
        XCTAssertTrue(
            harness.origin.receivedRequests.count == 1,
            "the stream must cross exactly once"
        )
    }

    // MARK: - Fixtures

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let origin: H2TestServer
        let originPort: Int
        let caURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "20"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: [
                "--proxy", "http://127.0.0.1:\(engine.boundPort!)",
                "--cacert", caURL.path,
                "https://127.0.0.1:\(originPort)\(path)"
            ])
            return try ScriptingH2Tests.runCurl(arguments)
        }

        func waitForH2Flow(timeout: TimeInterval) -> Flow? {
            let deadline = Date().addingTimeInterval(timeout)
            var flows: [Flow] = []
            while Date() < deadline {
                flows = collector.all.filter { $0.request.httpVersion == "HTTP/2" && $0.response != nil }
                if !flows.isEmpty { return flows[0] }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return flows.first
        }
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
        let output = String(bytes: data, encoding: .utf8) ?? ""
        return CurlResult(status: process.terminationStatus, output: output)
    }

    private func makeHarness(originBody: String) throws -> Harness {
        // The origin speaks h2 over TLS, which is what makes the proxy take the decoded
        // tunnel path.
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "origin.test")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2DecodingEnabled: true),
            authority: engineCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-script-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            collector: collector,
            origin: origin,
            originPort: originPort,
            caURL: caURL,
            stop: {
                engine.stop()
                origin.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
    }
}
