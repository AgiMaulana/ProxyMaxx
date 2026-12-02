import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// Map Remote on the decoded h2 tunnel — the path a browser's HTTPS actually takes.
///
/// The tunnel dials its origin once, at CONNECT time, so a remap cannot reuse it: the
/// matching stream gets its own upstream dial while its neighbours keep crossing the
/// tunnel verbatim. These fixtures drive the tunnel with a real `curl --http2`, so the
/// remap is proven on the wire and not just in the capture.
final class MapRemoteH2Tests: XCTestCase {

    /// A remapped stream is answered by the rule's destination, and its frames never
    /// reach the tunnel's own origin.
    func testRemappedStreamIsAnsweredByTheDestination() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.mapRemoteRules = [
            remoteRule(
                originPort: harness.originPort,
                destination: MapRemoteDestination(
                    scheme: "http", host: "127.0.0.1", port: harness.destinationPort
                )
            )
        ]

        let result = try harness.curl(["--http2"], path: "/remapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-destination", "the rule's destination must answer")
        XCTAssertTrue(
            harness.origin.receivedRequests.isEmpty,
            "the tunnel's origin must never see a remapped stream, saw \(harness.origin.receivedRequests)"
        )
        XCTAssertEqual(harness.destination.receivedRequests, ["GET /remapped"])
    }

    /// The flow records the rule and keeps the URL the client called, over h2 like h1.
    func testFlowNamesTheRuleOnAStream() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.mapRemoteRules = [
            remoteRule(
                originPort: harness.originPort,
                name: "to-local-build",
                destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: harness.destinationPort)
            )
        ]

        _ = try harness.curl(["--http2"], path: "/remapped")

        let flow = try XCTUnwrap(harness.waitForH2Flow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertTrue(flow.isRemapped, "the flow is tagged as remapped")
        XCTAssertEqual(flow.remappedBy, "to-local-build")
        XCTAssertEqual(flow.response?.body, Data("from-destination".utf8))
    }

    /// A neighbour on the same tunnel that no rule matches still reaches the origin: the
    /// remap is per stream, not per connection.
    func testAnUnmatchedStreamStillReachesTheOrigin() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.mapRemoteRules = [
            remoteRule(originPort: harness.originPort, destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: harness.destinationPort))
        ]

        let remapped = try harness.curl(["--http2"], path: "/remapped")
        let untouched = try harness.curl(["--http2"], path: "/other")

        XCTAssertEqual(remapped.output, "from-destination")
        XCTAssertEqual(untouched.output, "{\"from-origin\":true}", "an unmatched stream is untouched")
        XCTAssertEqual(harness.destination.receivedRequests, ["GET /remapped"])
        XCTAssertEqual(harness.origin.receivedRequests, ["GET /other"])
    }

    /// A request that carries its body in DATA frames is replayed whole to the
    /// destination: the remapped dial buffers the body until END_STREAM.
    func testABodyIsReplayedToTheDestination() throws {
        let harness = try makeHarness(originBody: "{\"from-origin\":true}")
        defer { harness.stop() }

        harness.engine.mapRemoteRules = [
            remoteRule(originPort: harness.originPort, destination: MapRemoteDestination(scheme: "http", host: "127.0.0.1", port: harness.destinationPort))
        ]

        let result = try harness.curl(["--http2", "-X", "POST", "-d", "payload-bytes"], path: "/remapped")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-destination")
        XCTAssertEqual(harness.destination.receivedRequests, ["POST /remapped"])
        XCTAssertTrue(harness.origin.receivedRequests.isEmpty)
    }

    // MARK: - Fixtures

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let origin: H2TestServer
        let destination: OriginServer
        let originPort: Int
        let destinationPort: Int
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
            return try MapRemoteH2Tests.runCurl(arguments)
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
        return CurlResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    private func remoteRule(
        originPort: Int,
        name: String = "rule",
        destination: MapRemoteDestination
    ) -> MapRemoteRule {
        // A contains-style pattern against this origin's loopback URL, the shape the
        // Map Local h2 fixtures use.
        MapRemoteRule(
            name: name,
            url: "127.0.0.1:\(originPort)/remapped",
            matchStyle: .contains,
            includePath: true,
            destination: destination
        )
    }

    private func makeHarness(originBody: String) throws -> Harness {
        // The tunnel's origin speaks h2 over TLS, which is what makes the proxy take the
        // decoded-tunnel path. The destination is a plain h1 server: the remap dials it
        // directly, and the h1→h2 bridge maps the answer back onto the stream.
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "origin.test")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let destination = try OriginServer(tls: false, body: "from-destination")
        let destinationPort = try destination.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2DecodingEnabled: true),
            authority: engineCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-remap-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        // The origin's certificate is not trusted by the client; the proxy does not verify
        // unless asked, which is the shipped default for debugging proxies.
        return Harness(
            engine: engine,
            collector: collector,
            origin: origin,
            destination: destination,
            originPort: originPort,
            destinationPort: destinationPort,
            caURL: caURL,
            stop: {
                engine.stop()
                origin.stop()
                destination.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
    }
}
