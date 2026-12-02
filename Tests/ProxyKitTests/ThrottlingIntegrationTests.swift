import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end Network Throttling: a real `curl` through a real engine, timing how long the
/// body takes to arrive.
///
/// Wall-clock assertions are the only way to test a rate limiter — nothing about the
/// response's bytes says how fast they moved. The margins are wide (the fast path must
/// finish in well under the slow path's floor) because a CI machine's timing is not the
/// pacer's; the point is the difference, not a precise rate.
final class ThrottlingIntegrationTests: XCTestCase {

    // MARK: - Download

    func testADownloadRateRuleMakesTheBodyTakeItsShareOfTheLink() throws {
        let fixture = try start()
        defer { fixture.stop() }

        // 40 KB at 20 KB/s is two seconds; a fast path is milliseconds.
        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "slow", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 20_000)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedCurl("/big")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, fixture.bodyBytes, "the whole body still arrives")
        XCTAssertGreaterThanOrEqual(elapsed, 1.2, "a 40 KB body at 20 KB/s cannot finish in under a second")
    }

    func testWithNoRuleTheSameBodyArrivesImmediately() throws {
        let fixture = try start()
        defer { fixture.stop() }
        XCTAssertTrue(fixture.engine.throttlingRules.isEmpty)

        let started = Date()
        let result = try fixture.proxiedCurl("/big")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, fixture.bodyBytes)
        XCTAssertLessThan(elapsed, 1.2, "an unthrottled body is not paced")
    }

    // MARK: - Latency

    func testLatencyDelaysTheResponseWithoutChangingIt() throws {
        let fixture = try start()
        defer { fixture.stop() }

        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "laggy", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(latencyMilliseconds: 800)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedCurl("/small")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, fixture.bodyBytes, "the body is unchanged")
        XCTAssertGreaterThanOrEqual(elapsed, 0.75, "the profile's latency is paid before the first byte")
    }

    // MARK: - Matching

    func testARuleThatDoesNotMatchLeavesTheExchangeAtFullSpeed() throws {
        let fixture = try start()
        defer { fixture.stop() }

        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "other host", url: "elsewhere.example.com/*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 1)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedCurl("/big")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertLessThan(elapsed, 1.2, "a rule for another host must not pace this one")
    }

    func testADisabledRuleDoesNothing() throws {
        let fixture = try start()
        defer { fixture.stop() }

        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "off", isEnabled: false, url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 1)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedCurl("/big")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertLessThan(elapsed, 1.2)
    }

    // MARK: - Upload

    func testAnUploadRateRulePacesTheRequestBody() throws {
        let fixture = try start()
        defer { fixture.stop() }

        // 40 KB up at 20 KB/s is two seconds before the origin can answer.
        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "slow up", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(upBytesPerSecond: 20_000)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedUpload("/upload", bodyBytes: 40 * 1024)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertGreaterThanOrEqual(elapsed, 1.2, "a 40 KB upload at 20 KB/s cannot finish in under a second")
        XCTAssertEqual(
            fixture.origin.receivedRequests, ["POST /upload"],
            "the origin still received the whole request"
        )
    }

    // MARK: - Throttling is not a verdict

    func testAThrottledRequestStillReachesItsOrigin() throws {
        let fixture = try start()
        defer { fixture.stop() }

        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "slow", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 50_000)
            )
        ]

        _ = try fixture.proxiedCurl("/small")
        XCTAssertEqual(
            fixture.origin.receivedRequests, ["GET /small"],
            "throttling shapes the exchange; it never stops the request being forwarded"
        )
    }

    func testABlockRuleStillRefusesBeforeAnyThrottling() throws {        let fixture = try start()
        defer { fixture.stop() }

        fixture.engine.blockListRules = [BlockRule(url: "*", matchStyle: .wildcard)]
        fixture.engine.throttlingRules = [
            ThrottlingRule(
                name: "slow", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 1, latencyMilliseconds: 5000)
            )
        ]

        let started = Date()
        let result = try fixture.proxiedCurl("/blocked")
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertLessThan(elapsed, 2.0, "a blocked request is answered here, not paced upstream")
        XCTAssertTrue(fixture.origin.receivedRequests.isEmpty, "the origin never saw it")
    }

    // MARK: - h2 parity

    /// A remapped h2 stream is paced by the same rule as an h1 exchange: its own
    /// upstream is an h1 dial relayed through `UpstreamH1ToH2Relay`, which shares the
    /// token bucket. A plain h2 tunnel stream is relayed frame-for-frame between two h2
    /// legs with no byte-level seam, so it is not paced (documented in the README).
    func testARemappedH2StreamIsThrottledAtTheSameRate() throws {
        // A Map Remote dial is an h1 request, so the destination is a plain h1 origin.
        let body = String(repeating: "y", count: 40 * 1024)
        let remoteOrigin = try OriginServer(tls: false, body: body)
        let remotePort = try remoteOrigin.start()
        defer { remoteOrigin.stop() }

        let engineCA = try CertificateAuthority(commonName: "ProxyKit h2 Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1", port: 0, socksPort: nil,
                verifyUpstreamCertificates: false, http2DecodingEnabled: true
            ),
            authority: engineCA
        )
        // Map Remote sends the stream through its own h1 upstream, which is where its
        // bytes can be paced; the throttling rule then applies to that dial.
        engine.mapRemoteRules = [
            MapRemoteRule(
                url: "*", matchStyle: .wildcard,
                destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: remotePort, path: "/big")
            )
        ]
        engine.throttlingRules = [
            ThrottlingRule(
                name: "slow h2", url: "*", matchStyle: .wildcard,
                profile: ThrottlingProfile(downBytesPerSecond: 20_000)
            )
        ]
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-ca-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: caURL) }

        // The client speaks h2 to the proxy over TLS at a loopback address the tunnel can
        // dial; the proxy's own remap dial is h1 to a second origin, which is where
        // pacing happens.
        let tunnelCA = try CertificateAuthority(commonName: "ProxyKit tunnel Origin CA")
        let tunnelLeaf = try tunnelCA.makeLeafCertificate(forHost: "127.0.0.1")
        let tunnelOrigin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: tunnelLeaf.certificatePEM,
            privateKeyPEM: tunnelLeaf.privateKeyPEM,
            body: "tunnel"
        )
        let tunnelPort = try tunnelOrigin.start()
        defer { tunnelOrigin.stop() }
        let arguments = [
            "-sS", "--max-time", "30", "--http2",
            "--proxy", "http://127.0.0.1:\(try XCTUnwrap(engine.boundPort))",
            "--cacert", caURL.path,
            "https://127.0.0.1:\(tunnelPort)/big",
        ]
        let started = Date()
        let result = try Self.runCurl(arguments)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, body.utf8.count, "the whole body still arrives")
        XCTAssertGreaterThanOrEqual(elapsed, 1.2, "40 KB at 20 KB/s cannot finish in under a second on h2 either")
    }

    // MARK: - Fixture
    private struct Fixture {
        let engine: ProxyEngine
        let origin: OriginServer
        let originPort: Int
        let collector: MapLocalCollector
        /// The length of the body the origin answers with, so a test can assert all of it
        /// arrived without hard-coding the size in two places.
        let bodyBytes: Int

        func proxiedCurl(_ path: String) throws -> (status: Int32, output: String) {
            var arguments = [
                "-sS", "--max-time", "30",
                "--proxy", "http://127.0.0.1:\(try XCTUnwrap(engine.boundPort))",
            ]
            arguments.append("http://127.0.0.1:\(originPort)\(path)")
            return try ThrottlingIntegrationTests.runCurl(arguments)
        }

        /// POST `bodyBytes` of filler through the proxy so the upload path is exercised.
        func proxiedUpload(_ path: String, bodyBytes: Int) throws -> (status: Int32, output: String) {
            let payload = FileManager.default.temporaryDirectory
                .appendingPathComponent("throttle-upload-\(UUID().uuidString).bin")
            try Data(repeating: 0x61, count: bodyBytes).write(to: payload)
            defer { try? FileManager.default.removeItem(at: payload) }
            var arguments = [
                "-sS", "--max-time", "30",
                "--proxy", "http://127.0.0.1:\(try XCTUnwrap(engine.boundPort))",
                "--data-binary", "@\(payload.path)",
            ]
            arguments.append("http://127.0.0.1:\(originPort)\(path)")
            return try ThrottlingIntegrationTests.runCurl(arguments)
        }

        func stop() {
            engine.stop()
            origin.stop()
        }
    }

    private func start() throws -> Fixture {
        let authority = try CertificateAuthority(commonName: "ProxyKit Test CA")

        // A body large enough that pacing is observable, and small enough that a slow test
        // still finishes in a couple of seconds at 20 KB/s.
        let body = String(repeating: "x", count: 40 * 1024)
        let origin = try OriginServer(tls: false, body: body)
        let originPort = try origin.start()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1", port: 0, socksPort: nil, verifyUpstreamCertificates: false
            ),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        return Fixture(
            engine: engine, origin: origin, originPort: originPort,
            collector: collector, bodyBytes: body.utf8.count
        )
    }

    private static func runCurl(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = arguments
        process.environment = curlEnvironment()
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
