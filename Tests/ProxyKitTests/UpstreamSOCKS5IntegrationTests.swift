import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// Drives the upstream SOCKS5 hop end to end: a second engine dials the first engine's
/// SOCKS5 listener instead of the origin, so one proxy is the other's egress.
final class UpstreamSOCKS5IntegrationTests: XCTestCase {

    /// The hop resolves the name and carries the bytes; the origin's TLS still ends at the
    /// engine under test, and its flow is captured as if the origin were local.
    func testDialsThroughTheHopAndCapturesTheFlow() throws {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "localhost")
        let origin = try OriginServer(
            tls: true,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: "via-hop"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let hopEngine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: 0),
            authority: try CertificateAuthority(commonName: "ProxyKit Hop CA")
        )
        let hopCollector = FlowCollector()
        hopEngine.onEvent = { hopCollector.handle($0) }
        try hopEngine.start()
        defer { hopEngine.stop() }
        let hopPort = try XCTUnwrap(hopEngine.boundSocksPort)

        let testCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                upstreamSOCKS: UpstreamSOCKS5(host: "127.0.0.1", port: hopPort)
            ),
            authority: testCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }
        let proxyPort = try XCTUnwrap(engine.boundPort)
        let caURL = try write(testCA.certificatePEM, name: "test-ca")

        let result = try runCurl([
            "-sS", "--max-time", "20",
            "--noproxy", "",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", caURL.path,
            "https://localhost:\(originPort)/hop"
        ])
        XCTAssertEqual(result.status, 0, result.output + "\n" + collector.diagnosticMessages.joined(separator: "\n"))
        XCTAssertEqual(result.output, "via-hop")

        let flow = collector.waitForCompletedFlow(timeout: 5)
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.request.host, "localhost", "the hop carries the name the client asked for")
        XCTAssertEqual(flow?.response?.body, Data("via-hop".utf8))

        // The hop saw the tunnel and answered it: one flow of its own.
        let hopFlow = hopCollector.waitForCompletedFlow(timeout: 5)
        XCTAssertEqual(hopFlow?.response?.statusCode, 200, "the hop forwarded the request it received")
    }

    /// A hop that is not listening must fail the request, not hang the client.
    func testReportsAHopThatIsNotListening() throws {
        let origin = try OriginServer(tls: false, body: "unreachable", contentType: "text/plain")
        let originPort = try origin.start()
        defer { origin.stop() }

        // A port nothing listens on: bind, read it, close.
        let probe = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: 0),
            authority: try CertificateAuthority(commonName: "ProxyKit Test CA")
        )
        try probe.start()
        let deadPort = try XCTUnwrap(probe.boundSocksPort)
        probe.stop()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                upstreamSOCKS: UpstreamSOCKS5(host: "127.0.0.1", port: deadPort)
            ),
            authority: try CertificateAuthority(commonName: "ProxyKit Test CA")
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }
        let proxyPort = try XCTUnwrap(engine.boundPort)

        let result = try runCurl([
            "-sS", "--max-time", "20",
            "--noproxy", "",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "http://127.0.0.1:\(originPort)/dead-hop"
        ])
        // The proxy answers 502 rather than hanging: curl sees a response, not a timeout.
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("Upstream error"), result.output)
    }

    // MARK: - Helpers

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private func write(_ pem: String, name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-upstream-socks-\(name)-\(UUID().uuidString).pem")
        try pem.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func runCurl(_ arguments: [String]) throws -> CurlResult {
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
        return CurlResult(status: process.terminationStatus, output: String(bytes: data, encoding: .utf8) ?? "")
    }
}
