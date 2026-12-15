import XCTest
import Foundation
import NIOCore
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end WebSocket rule tests: a real origin, a real client through the proxy, and
/// JavaScript that edits, drops or answers frames. The assertion that matters is what
/// crossed the socket, not only what the script intended.
final class WebSocketScriptingIntegrationTests: XCTestCase {

    func testRewriteReachesTheOriginAndTheEchoComesBackChanged() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "upper",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .clientToServer,
                script: "return { payload: frame.payload.toUpperCase() };"
            )
        ]

        try session.client.upgrade()
        try session.client.send("hello")
        let echo = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "HELLO")

        let messages = try XCTUnwrap(session.flowMessages())
        let sent = try XCTUnwrap(messages.first { $0.direction == .clientToServer })
        XCTAssertEqual(String(decoding: sent.payload, as: UTF8.self), "HELLO")
        XCTAssertEqual(sent.scriptedBy, "upper")
        XCTAssertNil(sent.isDropped)
    }

    func testServerDirectionRuleEditsWhatTheClientReceives() throws {
        let session = try start(greeting: "welcome")
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "shout",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .serverToClient,
                script: "return { payload: frame.payload + '!' };"
            )
        ]

        try session.client.upgrade()
        let greeting = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: greeting.payload, as: UTF8.self), "welcome!")

        // The message the client sent is not edited by a server-side rule; only the
        // origin's reply is.
        try session.client.send("plain")
        _ = try session.client.receiveFrame()
        let messages = try XCTUnwrap(session.flowMessages())
        let sent = try XCTUnwrap(messages.first { $0.direction == .clientToServer })
        XCTAssertEqual(String(decoding: sent.payload, as: UTF8.self), "plain")
        XCTAssertNil(sent.scriptedBy)
    }

    /// A dropped frame must not close anything: the next frame still makes the round trip.
    func testDropLeavesTheConnectionOpen() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "drop-hello",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .clientToServer,
                script: "if (frame.payload === 'hello') { return { forward: false }; }"
            )
        ]

        try session.client.upgrade()
        try session.client.send("hello")
        try session.client.send("world")

        let echo = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "world")

        let messages = try XCTUnwrap(session.flowMessages())
        let dropped = try XCTUnwrap(messages.first { $0.isDropped == true })
        XCTAssertEqual(String(decoding: dropped.payload, as: UTF8.self), "hello")
        XCTAssertEqual(dropped.scriptedBy, "drop-hello")
    }

    /// Fragments are one logical message to the script, and are written back as one frame.
    func testFragmentsAreAssembledBeforeTheScriptRuns() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "count",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .clientToServer,
                script: "return { payload: '[' + frame.payload + ']' };"
            )
        ]

        try session.client.upgrade()
        try session.client.sendFrame(opcode: 0x1, payload: Array("frag".utf8), isFinal: false)
        try session.client.sendFrame(opcode: 0x0, payload: Array("mented".utf8), isFinal: true)

        let echo = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "[fragmented]")

        let messages = try XCTUnwrap(session.flowMessages())
        let scripted = messages.filter { $0.scriptedBy == "count" && $0.direction == .clientToServer }
        XCTAssertEqual(scripted.count, 1, "one scripted frame per logical message")
        XCTAssertEqual(scripted[0].isFinal, true)
    }

    /// Control frames are never handed to a script, even one that drops everything.
    func testControlFramesBypassTheScript() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "drop-all",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .both,
                script: "return { forward: false };"
            )
        ]

        try session.client.upgrade()
        try session.client.sendPing("are-you-there")
        let pong = try session.client.receiveFrame()
        XCTAssertEqual(pong.opcode, 0xA)
        XCTAssertEqual(String(decoding: pong.payload, as: UTF8.self), "are-you-there")

        let messages = try XCTUnwrap(session.flowMessages())
        let ping = try XCTUnwrap(messages.first { $0.opcode == "ping" })
        XCTAssertNil(ping.scriptedBy)
        XCTAssertNil(ping.isDropped)
    }

    /// A script that throws is a reported failure, not a silently dropped frame.
    func testScriptFailureForwardsTheFrameAndReports() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "broken",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .clientToServer,
                script: "throw new Error('nope');"
            )
        ]

        try session.client.upgrade()
        try session.client.send("still-here")
        let echo = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "still-here")

        let messages = try XCTUnwrap(session.flowMessages())
        let sent = try XCTUnwrap(messages.first { $0.direction == .clientToServer })
        XCTAssertNil(sent.scriptedBy)

        let diagnostics = session.diagnostics()
        XCTAssertTrue(
            diagnostics.contains { $0.contains("broken") && $0.contains("nope") },
            "expected a diagnostic naming the rule and reason, saw \(diagnostics)"
        )
    }

    /// A synthetic frame is written before the message it accompanied.
    func testSendWritesAnExtraFrameFirst() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "annotate",
                url: "127.0.0.1",
                matchStyle: .contains,
                direction: .serverToClient,
                script: "return { send: { opcode: 'text', payload: 'note' } };"
            )
        ]

        try session.client.upgrade()
        try session.client.send("hi")

        let first = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: first.payload, as: UTF8.self), "note")
        let second = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: second.payload, as: UTF8.self), "hi")

        let messages = try XCTUnwrap(session.flowMessages())
        XCTAssertEqual(messages.first { $0.direction == .serverToClient }?.isInjected, true)
    }

    /// A rule whose URL does not match must not put the connection on the inspecting path:
    /// the frame is relayed verbatim and the rule never names it.
    func testNonMatchingRuleLeavesTheRelayVerbatim() throws {
        let session = try start()
        defer { session.stop() }

        session.engine.webSocketRules = [
            WebSocketRule(
                name: "elsewhere",
                url: "elsewhere.example.com",
                matchStyle: .contains,
                direction: .both,
                script: "return { forward: false };"
            )
        ]

        try session.client.upgrade()
        try session.client.send("verbatim")
        let echo = try session.client.receiveFrame()
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "verbatim")

        let messages = try XCTUnwrap(session.flowMessages())
        XCTAssertTrue(messages.allSatisfy { $0.scriptedBy == nil && $0.isDropped == nil })
    }

    // MARK: - Harness

    private struct Session {
        let engine: ProxyEngine
        let client: WebSocketTestClient
        let collector: WebSocketEventCollector
        let origin: WebSocketOriginServer

        func stop() {
            client.close()
            engine.stop()
            origin.stop()
        }

        /// The messages the handshake flow has recorded so far.
        func flowMessages(timeout: TimeInterval = 5) -> [WebSocketMessage]? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let flow = collector.flows.first(where: { $0.statusCode == 101 }),
                   let messages = flow.webSocketMessages {
                    return messages
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return nil
        }

        func diagnostics() -> [String] {
            collector.diagnostics
        }
    }

    private func start(greeting: String? = nil) throws -> Session {
        let ca = try CertificateAuthority(commonName: "WebSocket Rule Test CA")
        let origin = try WebSocketOriginServer(greeting: greeting)
        let originPort = try origin.start()

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: ca
        )
        let collector = WebSocketEventCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let client = try WebSocketTestClient(
            proxyPort: engine.boundPort!, originPort: originPort, caPEM: ca.certificatePEM
        )
        return Session(engine: engine, client: client, collector: collector, origin: origin)
    }
}

/// Records the flow updates and diagnostics the engine emits, so a test can read both the
/// captured frames and what the tool said about them.
private final class WebSocketEventCollector {
    private let lock = NSLock()
    private var byID: [UUID: Flow] = [:]
    private var order: [UUID] = []
    private var messages: [String] = []

    var flows: [Flow] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { byID[$0] }
    }

    var diagnostics: [String] {
        lock.lock(); defer { lock.unlock() }
        return messages
    }

    func handle(_ event: ProxyEvent) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .flow(let flow):
            if byID[flow.id] == nil { order.append(flow.id) }
            byID[flow.id] = flow
        case .diagnostic(let message):
            messages.append(message)
        case .stateChanged:
            break
        }
    }
}
