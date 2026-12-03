import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOSSL
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end Reverse Proxy tests: a real `curl` client pointed at a local listener
/// instead of at the proxy, a real origin, and the captured flow that results.
///
/// The assertion that matters is that the client never speaks HTTP proxy: it dials the
/// local port as an origin server, and the entry's upstream answers. A status check alone
/// could not tell that apart from a proxied request.
final class InletIntegrationTests: XCTestCase {

    // MARK: - Plaintext forwarding

    func testAnInletForwardsToItsUpstreamAndRecordsTheFlow() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let rule = InletRule(name: "plain", localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: fixture.originPort, upstreamScheme: "http")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id], "the entry must bind a listener")

        let result = try curl(url: "http://127.0.0.1:\(localPort)/hello?x=1")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")

        XCTAssertEqual(
            fixture.origin.receivedRequests, ["GET /hello?x=1"],
            "path and query reach the upstream unchanged"
        )
        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertTrue(flow.isInlet, "the flow says it arrived through a Reverse Proxy listener")
        XCTAssertEqual(flow.inletSource, "plain → http://127.0.0.1:\(fixture.originPort)")
        XCTAssertEqual(flow.request.path, "/hello?x=1")
    }

    func testTheUpstreamIsToldItsOwnAuthorityByDefault() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let rule = InletRule(localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: fixture.originPort, upstreamScheme: "http")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(url: "http://127.0.0.1:\(localPort)/")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            fixture.origin.receivedHosts, ["127.0.0.1:\(fixture.originPort)"],
            "the origin is addressed by the upstream authority, not the local listener"
        )
    }

    func testPreservingTheHostKeepsWhatTheClientSent() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let rule = InletRule(localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: fixture.originPort, upstreamScheme: "http",
                             keepsClientHost: true)
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(url: "http://127.0.0.1:\(localPort)/")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            fixture.origin.receivedHosts, ["127.0.0.1:\(localPort)"],
            "Preserve Host leaves the client's authority on the request"
        )
    }

    // MARK: - Lifecycle

    func testRemovingOrDisablingAnEntryClosesItsListener() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let rule = InletRule(localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: fixture.originPort, upstreamScheme: "http")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])
        XCTAssertEqual(try curl(url: "http://127.0.0.1:\(localPort)/").status, 0)

        var disabled = rule
        disabled.isEnabled = false
        fixture.engine.inletRules = [disabled]
        XCTAssertNil(fixture.engine.boundInletPorts[rule.id], "a disabled entry stops serving")
        XCTAssertNotEqual(
            try curl(url: "http://127.0.0.1:\(localPort)/").status, 0,
            "nothing listens on the closed port"
        )

        fixture.engine.inletRules = []
        XCTAssertTrue(fixture.engine.boundInletPorts.isEmpty)
    }

    func testATakenPortIsReportedAndTheProxyKeepsServing() throws {
        let fixture = try start()
        defer { fixture.stop() }

        // Bind a port first, then ask an entry to take it.
        let blocker = try OriginServer(tls: false, body: "blocker")
        let takenPort = try blocker.start()
        defer { blocker.stop() }

        let blocked = InletRule(name: "taken", localPort: takenPort, upstreamHost: "127.0.0.1",
                                upstreamPort: fixture.originPort, upstreamScheme: "http")
        let working = InletRule(name: "working", localPort: 0, upstreamHost: "127.0.0.1",
                                upstreamPort: fixture.originPort, upstreamScheme: "http")
        fixture.engine.inletRules = [blocked, working]

        XCTAssertNil(fixture.engine.boundInletPorts[blocked.id], "the taken port is not taken over")
        let workingPort = try XCTUnwrap(
            fixture.engine.boundInletPorts[working.id],
            "the other entry still binds"
        )
        XCTAssertEqual(try curl(url: "http://127.0.0.1:\(workingPort)/").output, "from-origin")
        var proxied = ["-sS", "--max-time", "20", "--proxy",
                       "http://127.0.0.1:\(try XCTUnwrap(fixture.engine.boundPort))"]
        proxied.append("http://127.0.0.1:\(fixture.originPort)/")
        XCTAssertEqual(
            try runCurl(proxied).output,
            "from-origin",
            "the HTTP proxy itself is unaffected"
        )
        XCTAssertTrue(
            fixture.collector.diagnostics.contains { $0.contains("could not listen") },
            "the failure is reported, got \(fixture.collector.diagnostics)"
        )
    }

    // MARK: - TLS

    func testATLSInletTerminatesWithTheClientsSNIAndDialsOverTLS() throws {
        let fixture = try start(tlsOrigin: true)
        defer { fixture.stop() }

        let rule = InletRule(name: "secure", localPort: 0, upstreamHost: "localhost",
                             upstreamPort: fixture.originPort, upstreamScheme: "https")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/secure",
            extraArguments: ["--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(fixture.origin.receivedRequests, ["GET /secure"])

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertTrue(flow.isIntercepted, "the listener terminated TLS, so the flow is decrypted")
        XCTAssertTrue(flow.isInlet)
        XCTAssertEqual(flow.request.scheme, "https")
    }

    func testAnH2InletDecodesEachStreamAndTagsTheConnection() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let leaf = try fixture.certificateAuthority.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: leaf.certificatePEM,
            privateKeyPEM: leaf.privateKeyPEM,
            body: "from-h2-origin"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let rule = InletRule(name: "h2", localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: originPort, upstreamScheme: "https")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/h2",
            extraArguments: ["--http2", "--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-h2-origin")

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.request.path, "/h2")
        XCTAssertEqual(flow.response?.statusCode, 200)
        XCTAssertEqual(flow.response?.body, Data("from-h2-origin".utf8))
        XCTAssertTrue(flow.isInlet)
        XCTAssertEqual(flow.inletSource, "h2 → https://127.0.0.1:\(originPort)")
        XCTAssertNotNil(flow.connectionID, "h2 inlet streams group by connection")
    }

    func testAnH2InletRecordsOneFlowPerStream() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let leaf = try fixture.certificateAuthority.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: leaf.certificatePEM,
            privateKeyPEM: leaf.privateKeyPEM,
            body: "from-h2-origin"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let rule = InletRule(name: "h2", localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: originPort, upstreamScheme: "https")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try runCurl([
            "-sS", "--max-time", "20", "--noproxy", "*", "--http2",
            "--cacert", fixture.caURL().path,
            "https://localhost:\(localPort)/one",
            "https://localhost:\(localPort)/two",
        ])
        XCTAssertEqual(result.status, 0, result.output)

        let flows = fixture.collector.waitForFlows(
            matching: { $0.request.httpVersion == "HTTP/2" },
            count: 2,
            timeout: 5
        )
        XCTAssertEqual(Set(flows.map(\.request.path)), ["/one", "/two"])
        XCTAssertEqual(Set(flows.compactMap(\.connectionID)).count, 1, "both streams share one connection number")
    }

    func testMapLocalAnswersAnH2InletStreamBeforeTheOrigin() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let leaf = try fixture.certificateAuthority.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: leaf.certificatePEM,
            privateKeyPEM: leaf.privateKeyPEM,
            body: "from-h2-origin"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let mapped = fixture.scratch.appendingPathComponent("mapped-h2.txt")
        try Data("from-map-local".utf8).write(to: mapped)

        let rule = InletRule(name: "h2", localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: originPort, upstreamScheme: "https")
        fixture.engine.inletRules = [rule]
        fixture.engine.mapLocalRules = [
            MapLocalRule(name: "mapped", url: "/mapped", matchStyle: .contains,
                         includePath: true, destination: .file(mapped.path))
        ]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/mapped",
            extraArguments: ["--http2", "--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-map-local")
        XCTAssertTrue(origin.receivedRequests.isEmpty, "a Map Local match never dials the h2 origin")

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.response?.body, Data("from-map-local".utf8))
    }

    func testAnH2ClientFallsBackToH1WhenTheUpstreamIsH1Only() throws {
        let fixture = try start(tlsOrigin: true)
        defer { fixture.stop() }

        let rule = InletRule(name: "h1-upstream", localPort: 0, upstreamHost: "localhost",
                             upstreamPort: fixture.originPort, upstreamScheme: "https")
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/fallback",
            extraArguments: ["--http2", "--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/1.1", "an h1-only origin keeps the client on h1")
        XCTAssertNil(flow.connectionID, "the h1 fallback produces no h2 flow")
    }

    func testAnH2InletPresentsItsClientCertificateToTheUpstream() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let originLeaf = try fixture.certificateAuthority.makeLeafCertificate(forHost: "127.0.0.1")
        let identity = try fixture.certificateAuthority.makeClientCertificate(commonName: "client.test")
        let certificateURL = fixture.scratch.appendingPathComponent("h2-client.pem")
        let keyURL = fixture.scratch.appendingPathComponent("h2-client-key.pem")
        try identity.certificatePEM.write(to: certificateURL, atomically: true, encoding: .utf8)
        try identity.privateKeyPEM.write(to: keyURL, atomically: true, encoding: .utf8)

        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            clientCertificateAuthorityPEM: fixture.certificateAuthority.certificatePEM,
            body: "from-h2-origin"
        )
        let originPort = try origin.start()
        defer { origin.stop() }

        let rule = InletRule(
            name: "h2-mutual",
            localPort: 0,
            upstreamHost: "127.0.0.1",
            upstreamPort: originPort,
            upstreamScheme: "https",
            clientCertificatePath: certificateURL.path,
            clientKeyPath: keyURL.path
        )
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/mutual",
            extraArguments: ["--http2", "--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-h2-origin")

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow.inletClientIdentity, "h2-client.pem")
    }

    func testAnInletPresentsItsClientCertificateToTheUpstream() throws {
        let fixture = try start(tlsOrigin: true, requireClientCertificate: true)
        defer { fixture.stop() }

        // A client identity signed by the same test CA the origin trusts. The PEM pair
        // exercises the file-based path the editor records in rules.json.
        let identity = try fixture.certificateAuthority.makeClientCertificate(commonName: "client.test")
        let certificateURL = fixture.scratch.appendingPathComponent("client.pem")
        let keyURL = fixture.scratch.appendingPathComponent("client-key.pem")
        try identity.certificatePEM.write(to: certificateURL, atomically: true, encoding: .utf8)
        try identity.privateKeyPEM.write(to: keyURL, atomically: true, encoding: .utf8)

        let rule = InletRule(
            name: "mutual",
            localPort: 0,
            upstreamHost: "localhost",
            upstreamPort: fixture.originPort,
            upstreamScheme: "https",
            clientCertificatePath: certificateURL.path,
            clientKeyPath: keyURL.path
        )
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/mutual",
            extraArguments: ["--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(fixture.origin.receivedRequests, ["GET /mutual"])

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.inletClientIdentity, "client.pem")
    }

    func testAPKCS12ClientIdentityIsPresented() throws {
        let fixture = try start(tlsOrigin: true, requireClientCertificate: true)
        defer { fixture.stop() }

        let identity = try fixture.certificateAuthority.makeClientCertificate(commonName: "client.test")
        let certificates = try NIOSSLCertificate.fromPEMBytes(Array(identity.certificatePEM.utf8))
        let key = try NIOSSLPrivateKey(bytes: Array(identity.privateKeyPEM.utf8), format: .pem)
        let bundle = NIOSSLPKCS12Bundle(certificateChain: certificates, privateKey: key)
        let bytes = try bundle.serialize(passphrase: [])
        let bundleURL = fixture.scratch.appendingPathComponent("client.p12")
        try Data(bytes).write(to: bundleURL)

        let rule = InletRule(
            name: "pkcs12",
            localPort: 0,
            upstreamHost: "localhost",
            upstreamPort: fixture.originPort,
            upstreamScheme: "https",
            clientCertificatePath: bundleURL.path
        )
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(
            url: "https://localhost:\(localPort)/pkcs12",
            extraArguments: ["--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin")

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.inletClientIdentity, "client.p12")
    }

    func testAMissingClientIdentityIsReportedAndTheEntryStillDials() throws {
        let fixture = try start(tlsOrigin: true)
        defer { fixture.stop() }

        let missing = fixture.scratch.appendingPathComponent("missing.p12")
        let rule = InletRule(
            name: "broken-identity",
            localPort: 0,
            upstreamHost: "localhost",
            upstreamPort: fixture.originPort,
            upstreamScheme: "https",
            clientCertificatePath: missing.path
        )
        fixture.engine.inletRules = [rule]
        let localPort = try XCTUnwrap(
            fixture.engine.boundInletPorts[rule.id],
            "a broken identity must not stop the listener from binding"
        )

        let result = try curl(
            url: "https://localhost:\(localPort)/plain",
            extraArguments: ["--cacert", fixture.caURL().path]
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "from-origin", "the entry still serves plain TLS")

        let diagnostic = try XCTUnwrap(
            fixture.collector.diagnostics.first { $0.contains("client certificate missing.p12") },
            "the unreadable identity is named, got \(fixture.collector.diagnostics)"
        )
        XCTAssertTrue(diagnostic.contains("Continuing without it."))

        let flow = try XCTUnwrap(fixture.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertNil(flow.inletClientIdentity, "no identity was presented")
    }

    // MARK: - Rules still apply

    func testMapLocalAnswersBeforeTheInletDialsItsUpstream() throws {
        let fixture = try start()
        defer { fixture.stop() }

        let mapped = fixture.scratch.appendingPathComponent("mapped.txt")
        try Data("from-map-local".utf8).write(to: mapped)

        let rule = InletRule(localPort: 0, upstreamHost: "127.0.0.1",
                             upstreamPort: fixture.originPort, upstreamScheme: "http")
        fixture.engine.inletRules = [rule]
        fixture.engine.mapLocalRules = [
            MapLocalRule(name: "mapped", url: "/mapped", matchStyle: .contains,
                         includePath: true, destination: .file(mapped.path))
        ]
        let localPort = try XCTUnwrap(fixture.engine.boundInletPorts[rule.id])

        let result = try curl(url: "http://127.0.0.1:\(localPort)/mapped")
        XCTAssertEqual(result.output, "from-map-local")
        XCTAssertTrue(fixture.origin.receivedRequests.isEmpty, "a Map Local match never dials upstream")
    }

    // MARK: - Fixtures

    private struct Fixture {
        let engine: ProxyEngine
        let origin: OriginServer
        let originPort: Int
        let collector: MapLocalCollector
        let scratch: URL
        let certificateAuthority: CertificateAuthority

        func caURL() -> URL {
            let url = scratch.appendingPathComponent("ca.pem")
            if !FileManager.default.fileExists(atPath: url.path) {
                try? certificateAuthority.certificatePEM.write(to: url, atomically: true, encoding: .utf8)
            }
            return url
        }

        func stop() {
            engine.stop()
            origin.stop()
        }
    }

    private func start(tlsOrigin: Bool = false, requireClientCertificate: Bool = false) throws -> Fixture {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("inlet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        let authority = try CertificateAuthority(commonName: "ProxyKit Test CA")

        let origin: OriginServer
        if tlsOrigin {
            // The origin presents a leaf signed by its own CA; curl trusts it through the
            // engine CA only when the test passes `--cacert`, so the origin gets a leaf
            // for `localhost` from the same authority the proxy will trust.
            let leaf = try authority.makeLeafCertificate(forHost: "localhost")
            origin = try OriginServer(
                tls: true,
                certificatePEM: leaf.certificatePEM,
                privateKeyPEM: leaf.privateKeyPEM,
                clientCertificateAuthorityPEM: requireClientCertificate ? authority.certificatePEM : nil,
                body: "from-origin"
            )
        } else {
            origin = try OriginServer(tls: false, body: "from-origin")
        }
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
            collector: collector, scratch: scratch, certificateAuthority: authority
        )
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    /// Curl straight at a local listener — deliberately no `--proxy` argument, because
    /// the whole point of a Reverse Proxy entry is a client that cannot use one.
    private func curl(url: String, extraArguments: [String] = []) throws -> CurlResult {
        var arguments = ["-sS", "--max-time", "20", "--noproxy", "*"]
        arguments.append(contentsOf: extraArguments)
        arguments.append(url)
        return try runCurl(arguments)
    }

    private func runCurl(_ arguments: [String]) throws -> CurlResult {

        let process = Process()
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
