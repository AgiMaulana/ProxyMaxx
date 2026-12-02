import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end scripting tests: a real `curl` client, a real origin, and JavaScript that
/// edits the exchange. The assertion that matters is what the client received and what
/// the origin saw, not only what the rule intended.
final class ScriptingIntegrationTests: XCTestCase {

    // MARK: - Request phase

    func testRequestScriptEditsHeadersAndTheOriginSeesThem() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "tag-request",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: #"request.headers.push({ name: "X-Scripted", value: "yes" });"#
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertTrue(
            proxy.origin.receivedHeaders.contains { $0["X-Scripted"] == "yes" },
            "the origin must see the header the script added, saw \(proxy.origin.receivedHeaders)"
        )

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.scriptedBy, "tag-request")
        XCTAssertTrue(flow.isScripted)
    }

    func testRequestScriptCanRewriteThePathTheOriginReceives() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "rewrite-path",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: #"request.path = "/rewritten";"#
            )
        ]

        _ = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /rewritten"])
    }

    /// Assigning `response` answers the exchange; the origin must never hear about it.
    func testRequestScriptCanAnswerWithoutADial() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "answer",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: #"response = { status: 418, headers: [], body: "from-script" };"#
            )
        ]

        let result = try curlThroughProxy(
            proxy.engine,
            url: "http://127.0.0.1:\(proxy.originPort)/scripted",
            extraArguments: ["-i"]
        )
        XCTAssertTrue(result.output.contains("418"), result.output)
        XCTAssertTrue(result.output.hasSuffix("from-script"), result.output)
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty, "a scripted answer must not reach the origin")

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.response?.statusCode, 418)
        XCTAssertEqual(flow.scriptedBy, "answer")
    }

    // MARK: - Response phase

    func testResponseScriptEditsTheBodyTheClientReceives() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "rewrite-body",
                url: "/scripted",
                matchStyle: .contains,
                responseScript: #"response.body = "from-script";"#
                    + #"response.headers.push({ name: "X-Scripted", value: "1" });"#
            )
        ]

        let result = try curlThroughProxy(
            proxy.engine,
            url: "http://127.0.0.1:\(proxy.originPort)/scripted",
            extraArguments: ["-i"]
        )
        XCTAssertTrue(result.output.hasSuffix("from-script"), result.output)
        XCTAssertTrue(result.output.lowercased().contains("x-scripted: 1"), result.output)
        XCTAssertFalse(result.output.contains("from-origin"))

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.response?.body, Data("from-script".utf8))
    }

    /// A body the script replaced must be framed by its new length, not the origin's.
    func testResponseScriptReframesContentLengthForTheEditedBody() throws {
        let proxy = try start(originBody: "a-much-longer-origin-body")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "shorten",
                url: "/scripted",
                matchStyle: .contains,
                responseScript: #"response.body = "ok";"#
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        XCTAssertEqual(result.output, "ok", "a stale Content-Length would truncate or hang the client")
    }

    // MARK: - Failure containment

    /// A thrown script is reported and the exchange is forwarded unchanged: a debugging
    /// tool must not break the page it is inspecting.
    func testThrowingScriptLeavesTheExchangeIntact() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "broken",
                url: "/scripted",
                matchStyle: .contains,
                requestScript: "throw new Error('boom');"
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertTrue(
            proxy.collector.diagnostics.contains { $0.contains("boom") },
            "the throw should be reported, saw \(proxy.collector.diagnostics)"
        )
    }

    /// A runaway script is terminated rather than wedging the event loop.
    func testRunawayScriptIsTerminatedAndTheRequestProceeds() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(name: "loop", url: "/scripted", matchStyle: .contains, requestScript: "while (true) {}")
        ]

        let started = Date()
        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertLessThan(elapsed, 10, "the execution limit should end the loop well before curl's timeout")
    }

    /// A rule that does not match leaves the exchange exactly as it was.
    func testNonMatchingRequestIsNotScripted() throws {
        let proxy = try start(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.scriptRules = [
            ScriptRule(
                name: "elsewhere",
                url: "/other",
                matchStyle: .contains,
                requestScript: #"request.path = "/hijacked";"#
            )
        ]

        let result = try curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/scripted")
        XCTAssertEqual(result.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["GET /scripted"])

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertFalse(flow.isScripted)
        XCTAssertNil(flow.scriptedBy)
    }

    // MARK: - Harness

    private struct PlainProxy {
        let engine: ProxyEngine
        let origin: OriginServer
        let originPort: Int
        let collector: MapLocalCollector

        func stop() {
            engine.stop()
            origin.stop()
        }
    }

    private func start(originBody: String) throws -> PlainProxy {
        let authority = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let origin = try OriginServer(tls: false, body: originBody)
        let originPort = try origin.start()
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        addTeardownBlock {
            engine.stop()
            origin.stop()
        }
        return PlainProxy(engine: engine, origin: origin, originPort: originPort, collector: collector)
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
        var arguments = ["-sS", "--max-time", "20", "--proxy", "http://127.0.0.1:\(port)"]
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
        let output = String(bytes: data, encoding: .utf8) ?? ""
        return CurlResult(status: process.terminationStatus, output: output)
    }
}
