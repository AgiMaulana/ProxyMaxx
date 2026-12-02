import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end Allow/Block tests: a real `curl` client, a real origin server, and a real
/// refusal in between.
///
/// The assertion that matters in every case is `origin.receivedRequests`: a blocked
/// request must be refused *here*, not forwarded and answered 403 upstream. A status
/// check alone could not tell those apart.
final class BlockListIntegrationTests: XCTestCase {

    // MARK: - Blocking

    func testBlockedRequestIsRefusedWithoutReachingTheOrigin() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.blockListRules = [pathRule("/blocked", name: "blocked-rule")]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/blocked")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "Blocked by ProxyMaxx")

        XCTAssertTrue(
            proxy.origin.receivedRequests.isEmpty,
            "the origin must never see a blocked request, saw \(proxy.origin.receivedRequests)"
        )

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.response?.statusCode, 403)
        XCTAssertTrue(flow.isBlocked)
        XCTAssertEqual(flow.blockedBy, "blocked-rule (403)")
        XCTAssertFalse(flow.isMappedLocally)
    }

    func testNonMatchingRequestStillReachesTheOrigin() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.blockListRules = [pathRule("/blocked", name: "blocked-rule")]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/allowed")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /allowed"])

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertFalse(flow.isBlocked)
        XCTAssertNil(flow.blockedBy)
    }

    // MARK: - Precedence

    func testAllowRuleExemptsARequestABlockRuleWouldRefuse() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        // The block covers the whole host; the allow carves out this one path.
        proxy.engine.blockListRules = [hostRule("127.0.0.1", name: "block-all")]
        proxy.engine.allowListRules = [pathRule("/exempt", name: "exempt")]

        let exempt = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/exempt")
        XCTAssertEqual(exempt.output, "from-origin", "an allow match must be forwarded")

        let blocked = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/other")
        XCTAssertEqual(blocked.output, "Blocked by ProxyMaxx", "everything else is still refused")

        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /exempt"], "only the exempt path reached the origin")
    }

    func testDisablingTheBlockToolForwardsEverything() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        // An empty list is what the app pushes when the tool's master switch is off.
        proxy.engine.blockListRules = []

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/blocked")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /blocked"])
    }

    // MARK: - Custom response

    func testCustomStatusAndBodyAreSent() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        var rule = pathRule("/blocked", name: "legal")
        rule.statusCode = 451
        rule.message = "unavailable for legal reasons"
        proxy.engine.blockListRules = [rule]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/blocked")
        XCTAssertEqual(result.output, "unavailable for legal reasons")
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)
    }

    // MARK: - Map Local still wins

    func testMapLocalAnswersBeforeTheBlockList() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        let mapped = proxy.scratch.appendingPathComponent("mapped.txt")
        try Data("from-local".utf8).write(to: mapped)

        let mapRule = MapLocalRule(
            name: "mapped", url: "/mapped", matchStyle: .contains, includePath: true,
            destination: .file(mapped.path)
        )
        proxy.engine.mapLocalRules = [mapRule]
        proxy.engine.blockListRules = [pathRule("/mapped", name: "blocked")]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.port)/mapped")
        XCTAssertEqual(result.output, "from-local", "a mapped URL keeps winning over a block")
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)
    }

    // MARK: - Fixtures

    private struct PlainProxy {
        let engine: ProxyEngine
        let origin: OriginServer
        let port: Int
        let collector: MapLocalCollector
        let scratch: URL

        func stop() {
            engine.stop()
            origin.stop()
        }
    }

    private func startPlainProxy(originBody: String) throws -> PlainProxy {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("block-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        let ca = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let origin = try OriginServer(tls: false, body: originBody)
        let port = try origin.start()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: ca
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        return PlainProxy(engine: engine, origin: origin, port: port, collector: collector, scratch: scratch)
    }

    /// Match a path fragment anywhere in the URL, which covers the ephemeral test port.
    private func pathRule(
        _ path: String,
        name: String = "rule",
        style: URLMatchStyle = .contains,
        includePath: Bool = true
    ) -> BlockRule {
        BlockRule(name: name, url: path, matchStyle: style, includePath: includePath)
    }

    /// Match the host alone, so every path under it is covered.
    private func hostRule(_ host: String, name: String = "rule") -> BlockRule {
        BlockRule(name: name, url: host, matchStyle: .contains, includePath: false)
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    /// Drive the proxy with the real `curl`, the same way the shipped integration tests do.
    private func curlThroughProxy(_ engine: ProxyEngine, url: String) throws -> CurlResult {
        guard let port = engine.boundPort else { throw XCTSkip("proxy did not bind") }
        var arguments = ["-s", "--proxy", "http://127.0.0.1:\(port)"]
        arguments.append(url)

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
