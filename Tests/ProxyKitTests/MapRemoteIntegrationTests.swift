import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end Map Remote tests: a real `curl` client, a real origin, and a rule that
/// sends the request somewhere else.
///
/// The assertion that matters is which server answered: a remapped request must be
/// answered by the rule's destination and never reach the URL's own origin. A status
/// check alone could not tell "remapped" from "forwarded as usual" when both answer 200.
final class MapRemoteIntegrationTests: XCTestCase {

    // MARK: - Remapping

    func testRemappedRequestIsAnsweredByTheDestinationNotTheOrigin() throws {
        let proxy = try start()
        defer { proxy.stop() }

        // The URL names the original origin; the rule sends it to a second server.
        let destinationPort = proxy.destinationPort
        proxy.engine.mapRemoteRules = [
            pathRule(
                "/remapped",
                destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: destinationPort)
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-destination", "the rule's destination must answer")

        XCTAssertTrue(
            proxy.origin.receivedRequests.isEmpty,
            "the URL's origin must never see a remapped request, saw \(proxy.origin.receivedRequests)"
        )
        XCTAssertEqual(proxy.destination.receivedRequests, ["GET /remapped"])
        XCTAssertEqual(
            proxy.destination.receivedHosts, ["127.0.0.1:\(proxy.destinationPort)"],
            "the destination is told which host it is serving, not the URL the client asked for"
        )
    }

    func testFlowNamesTheRuleAndKeepsTheClientsURL() throws {
        let proxy = try start()
        defer { proxy.stop() }

        proxy.engine.mapRemoteRules = [
            pathRule(
                "/remapped",
                name: "to-local-build",
                destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort)
            )
        ]

        _ = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertTrue(flow.isRemapped, "the flow is tagged as remapped")
        XCTAssertEqual(flow.remappedBy, "to-local-build")
        XCTAssertEqual(flow.remappedTo, "127.0.0.1 → http://127.0.0.1:\(proxy.destinationPort)")
        XCTAssertEqual(flow.request.port, proxy.originPort, "the captured request keeps the URL the client called")
    }

    func testNonMatchingRequestStillReachesItsOwnOrigin() throws {
        let proxy = try start()
        defer { proxy.stop() }

        proxy.engine.mapRemoteRules = [
            pathRule("/remapped", destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort))
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/other")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /other"])
        XCTAssertTrue(proxy.destination.receivedRequests.isEmpty)

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertFalse(flow.isRemapped)
        XCTAssertNil(flow.remappedBy)
    }

    func testARuleNamingAPathReplacesIt() throws {
        let proxy = try start()
        defer { proxy.stop() }

        proxy.engine.mapRemoteRules = [
            pathRule(
                "/original/path",
                destination: MapRemoteDestination(
                    scheme: "http", host: "127.0.0.1", port: proxy.destinationPort, path: "/stubbed"
                )
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/original/path")
        XCTAssertEqual(result.output, "from-destination")
        XCTAssertEqual(proxy.destination.receivedRequests, ["GET /stubbed"], "the rule's path replaces the request's")
    }

    func testMethodFilterIsHonoured() throws {
        let proxy = try start()
        defer { proxy.stop() }

        var rule = pathRule(
            "/remapped",
            destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort)
        )
        rule.method = MethodMatch("POST")
        proxy.engine.mapRemoteRules = [rule]

        let get = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        XCTAssertEqual(get.output, "from-origin", "a GET does not match a POST-only rule")

        let post = try curlThroughProxy(
            proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped",
            extraArguments: ["-X", "POST", "-d", "hello"]
        )
        XCTAssertEqual(post.output, "from-destination")
        XCTAssertEqual(proxy.destination.receivedRequests, ["POST /remapped"])
    }

    func testARuleCanKeepTheClientsHostHeader() throws {
        let proxy = try start()
        defer { proxy.stop() }

        var rule = pathRule(
            "/remapped",
            destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort)
        )
        rule.keepsOriginalHost = true
        proxy.engine.mapRemoteRules = [rule]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        XCTAssertEqual(result.output, "from-destination", "the dial still goes to the destination")

        XCTAssertEqual(
            proxy.destination.receivedHosts, ["127.0.0.1:\(proxy.originPort)"],
            "the destination sees the Host the client asked for, not its own authority"
        )
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)
    }

    // MARK: - Precedence

    func testMapLocalAnswersBeforeMapRemote() throws {
        let proxy = try start()
        defer { proxy.stop() }

        let mapped = proxy.scratch.appendingPathComponent("mapped.txt")
        try Data("from-local".utf8).write(to: mapped)

        proxy.engine.mapLocalRules = [
            MapLocalRule(name: "mapped", url: "/remapped", matchStyle: .contains, includePath: true, destination: .file(mapped.path))
        ]
        proxy.engine.mapRemoteRules = [
            pathRule("/remapped", destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort))
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        XCTAssertEqual(result.output, "from-local", "Map Local keeps winning over Map Remote")
        XCTAssertTrue(proxy.destination.receivedRequests.isEmpty)
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)
    }

    func testBlockListStillRefusesARequestMapRemoteDoesNotMatch() throws {
        let proxy = try start()
        defer { proxy.stop() }

        proxy.engine.mapRemoteRules = [
            pathRule("/remapped", destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: proxy.destinationPort))
        ]
        proxy.engine.blockListRules = [BlockRule(name: "blocked", url: "/blocked", matchStyle: .contains, includePath: true)]

        let blocked = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/blocked")
        XCTAssertEqual(blocked.output, "Blocked by ProxyMaxx")
        XCTAssertTrue(proxy.destination.receivedRequests.isEmpty)
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)
    }

    func testDisablingTheToolForwardsEverything() throws {
        let proxy = try start()
        defer { proxy.stop() }

        // An empty list is what the app pushes when the tool's master switch is off.
        proxy.engine.mapRemoteRules = []

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /remapped"])
    }

    // MARK: - Failures

    func testADeadDestinationIsReportedAsAnUpstreamError() throws {
        let proxy = try start()
        defer { proxy.stop() }

        // Nothing listens here: the dial must fail rather than fall back to the origin.
        proxy.engine.mapRemoteRules = [
            pathRule("/remapped", destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: 1))
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/remapped")
        // The proxy answers a failed dial with its own 502 and a plain-text body, so the
        // client sees a clean refusal rather than a hung socket; curl therefore exits 0.
        XCTAssertTrue(result.output.contains("Upstream error"), "the failure reaches the client, got \(result.output)")
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty, "a failed remap never falls back to the origin")

        let flow = try XCTUnwrap(
            proxy.collector.waitFor(timeout: 5) { $0.error != nil },
            "the failed exchange is still recorded, tagged as remapped"
        )
        XCTAssertTrue(flow.isRemapped, "the flow still says where it was sent")
        XCTAssertEqual(flow.remappedBy, "rule")
    }

    // MARK: - Fixtures

    private struct Fixture {
        let engine: ProxyEngine
        let origin: OriginServer
        let destination: OriginServer
        let originPort: Int
        let destinationPort: Int
        let collector: MapLocalCollector
        let scratch: URL

        func stop() {
            engine.stop()
            origin.stop()
            destination.stop()
        }
    }

    private func start() throws -> Fixture {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("map-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        let ca = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let origin = try OriginServer(tls: false, body: "from-origin")
        let destination = try OriginServer(tls: false, body: "from-destination")
        let originPort = try origin.start()
        let destinationPort = try destination.start()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: ca
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        return Fixture(
            engine: engine, origin: origin, destination: destination,
            originPort: originPort, destinationPort: destinationPort,
            collector: collector, scratch: scratch
        )
    }

    /// Match a path fragment anywhere in the URL, which covers the ephemeral test port.
    private func pathRule(
        _ path: String,
        name: String = "rule",
        destination: MapRemoteDestination
    ) -> MapRemoteRule {
        MapRemoteRule(name: name, url: path, matchStyle: .contains, includePath: true, destination: destination)
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private func curlThroughProxy(
        _ engine: ProxyEngine,
        url: String,
        extraArguments: [String] = []
    ) throws -> CurlResult {
        guard let port = engine.boundPort else { throw XCTSkip("proxy did not bind") }
        var arguments = ["-s", "--proxy", "http://127.0.0.1:\(port)"]
        arguments.append(contentsOf: extraArguments)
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
