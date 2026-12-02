import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end DNS Spoofing tests: a real `curl` client asks for a host name that does not
/// resolve anywhere, and the proxy's rule sends the dial to a local origin instead.
///
/// The assertion that matters is `origin.receivedRequests`: the request must arrive at the
/// address the rule names, which the system DNS could never produce — `.test` is reserved
/// and never resolves.
final class DnsSpoofingIntegrationTests: XCTestCase {

    func testSpoofedHostReachesTheRuleAddress() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit DNS Test CA")
        let origin = try OriginServer(tls: false, body: "from-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        engine.dnsRules = [
            DnsRule(name: "spoof", host: "nowhere.invalid", matchStyle: .exact, targetHost: "127.0.0.1")
        ]
        try engine.start()
        defer { engine.stop() }

        let result = try curlThroughProxy(
            engine,
            url: "http://nowhere.invalid:\(originPort)/spoofed"
        )

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin", "the dial must reach the rule's address")
        XCTAssertEqual(origin.receivedRequests, ["GET /spoofed"])

        let flow = try XCTUnwrap(collector.waitForCompletedFlow(timeout: 5))
        XCTAssertTrue(flow.isDNSSpoofed, "the flow should record the substitution")
        XCTAssertEqual(flow.dnsSpoofedTo, "127.0.0.1")
        XCTAssertEqual(flow.request.host, "nowhere.invalid", "the captured request keeps the client's host")
    }

    func testNoRuleLeavesTheDialAlone() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit DNS Test CA")
        let origin = try OriginServer(tls: false, body: "from-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        engine.dnsRules = [
            DnsRule(name: "other", host: "elsewhere.invalid", matchStyle: .exact, targetHost: "127.0.0.1")
        ]
        try engine.start()
        defer { engine.stop() }

        // A host with no rule cannot resolve, so the dial fails and the proxy answers 502.
        // The point is that the rule did not silently catch everything.
        let result = try curlThroughProxy(engine, url: "http://nowhere.invalid:\(originPort)/spoofed")
        XCTAssertNotEqual(result.output, "from-origin", "an unmatched host must not be spoofed")
        XCTAssertTrue(origin.receivedRequests.isEmpty)
        _ = collector
    }

    /// The spoof composes with an upstream SOCKS5 hop: the override supplies the address,
    /// and the handshake asks the hop for that address rather than the unresolvable name.
    func testSpoofIsHonouredThroughAnUpstreamSOCKS5Hop() throws {
        let origin = try OriginServer(tls: false, body: "via-hop")
        let originPort = try origin.start()
        defer { origin.stop() }

        let hopEngine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: 0),
            authority: try CertificateAuthority(commonName: "ProxyKit Hop CA")
        )
        try hopEngine.start()
        defer { hopEngine.stop() }
        let hopPort = try XCTUnwrap(hopEngine.boundSocksPort)

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: 0,
                socksPort: nil,
                upstreamSOCKS: UpstreamSOCKS5(host: "127.0.0.1", port: hopPort)
            ),
            authority: try CertificateAuthority(commonName: "ProxyKit DNS Test CA")
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        engine.dnsRules = [
            DnsRule(name: "spoof", host: "nowhere.invalid", matchStyle: .exact, targetHost: "127.0.0.1")
        ]
        try engine.start()
        defer { engine.stop() }

        let result = try curlThroughProxy(engine, url: "http://nowhere.invalid:\(originPort)/via-hop")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "via-hop")
        XCTAssertEqual(origin.receivedRequests, ["GET /via-hop"])

        let flow = try XCTUnwrap(collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.request.host, "nowhere.invalid", "the captured request keeps the client's host")
        XCTAssertEqual(flow.dnsSpoofedTo, "127.0.0.1")
    }

    // MARK: - Harness

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private func curlThroughProxy(_ engine: ProxyEngine, url: String) throws -> CurlResult {
        guard let port = engine.boundPort else { throw XCTSkip("proxy did not bind") }
        let process = Process()
        process.environment = curlEnvironment()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-s", "--max-time", "20", "--proxy", "http://127.0.0.1:\(port)", url]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CurlResult(status: process.terminationStatus, output: String(bytes: data, encoding: .utf8) ?? "")
    }
}
