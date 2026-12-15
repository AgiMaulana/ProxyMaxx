import XCTest
import Foundation
@testable import ProxyKit
import FlowKit
import RuleKit

/// Unit-level tests for the WebSocket rule model, the matcher, the script contract, and
/// the stored-block re-compression a rewritten message goes through.
final class WebSocketRuleTests: XCTestCase {

    // MARK: - Matching

    func testRuleMatchesTheHandshakeURL() {
        let rule = WebSocketRule(
            name: "chat",
            url: "api.example.com/socket",
            matchStyle: .contains,
            script: "return { payload: 'x' };"
        )
        let request = HTTPRequest(
            method: "GET",
            scheme: "https",
            host: "api.example.com",
            port: 443,
            path: "/socket?token=1"
        )
        XCTAssertEqual(WebSocketRuleMatcher.matching(in: [rule], request: request).count, 1)
    }

    /// A socket on a neighbouring host must not be opted into the inspecting path.
    func testRuleDoesNotMatchAnotherHost() {
        let rule = WebSocketRule(url: "api.example.com", matchStyle: .contains, script: "1;")
        let request = HTTPRequest(
            method: "GET", scheme: "https", host: "evil.example.com", port: 443, path: "/ws"
        )
        XCTAssertTrue(WebSocketRuleMatcher.matching(in: [rule], request: request).isEmpty)
    }

    func testDisabledOrScriptlessRulesAreSkipped() {
        let disabled = WebSocketRule(isEnabled: false, url: "example.com", script: "return { forward: false };")
        let empty = WebSocketRule(url: "example.com", script: "   ")
        let request = HTTPRequest(
            method: "GET", scheme: "https", host: "example.com", port: 443, path: "/ws"
        )

        XCTAssertNil(WebSocketRuleMatcher.firstMatch(in: [disabled, empty], direction: .clientToServer, opcode: "text"))
        XCTAssertTrue(WebSocketRuleMatcher.matching(in: [disabled, empty], request: request).isEmpty)
    }

    /// The first matching rule wins, and only the matching ones are captured — an edit
    /// during a live connection cannot change what that connection does.
    func testFirstMatchWins() {
        let first = WebSocketRule(name: "first", url: "example.com", script: "return { payload: 'a' };")
        let second = WebSocketRule(name: "second", url: "example.com", script: "return { payload: 'b' };")
        let rule = WebSocketRuleMatcher.firstMatch(in: [first, second], direction: .clientToServer, opcode: "text")
        XCTAssertEqual(rule?.id, first.id)
    }

    func testDirectionFilter() {
        let rule = WebSocketRule(url: "example.com", direction: .serverToClient, script: "1;")
        XCTAssertNil(WebSocketRuleMatcher.firstMatch(in: [rule], direction: .clientToServer, opcode: "text"))
        XCTAssertNotNil(WebSocketRuleMatcher.firstMatch(in: [rule], direction: .serverToClient, opcode: "text"))
        XCTAssertEqual(WebSocketDirectionFilter(direction: "client"), .clientToServer)
        XCTAssertEqual(WebSocketDirectionFilter(direction: "server"), .serverToClient)
        XCTAssertEqual(WebSocketDirectionFilter(direction: "both"), .both)
        XCTAssertNil(WebSocketDirectionFilter(direction: "sideways"))
    }

    func testOpcodeFilter() {
        let binary = WebSocketRule(url: "example.com", opcode: "binary", script: "1;")
        XCTAssertNil(WebSocketRuleMatcher.firstMatch(in: [binary], direction: .clientToServer, opcode: "text"))
        XCTAssertNotNil(WebSocketRuleMatcher.firstMatch(in: [binary], direction: .clientToServer, opcode: "binary"))

        let any = WebSocketRule(url: "example.com", script: "1;")
        XCTAssertNotNil(WebSocketRuleMatcher.firstMatch(in: [any], direction: .clientToServer, opcode: "text"))
        XCTAssertNotNil(WebSocketRuleMatcher.firstMatch(in: [any], direction: .clientToServer, opcode: "binary"))
    }

    /// A rule file written before the tool existed still loads, with the tool off.
    func testRuleAndFileDecodeWithoutTheNewKeys() throws {
        let json = #"{"id":"\#(UUID().uuidString)","url":"example.com"}"#
        let rule = try JSONDecoder().decode(WebSocketRule.self, from: Data(json.utf8))
        XCTAssertEqual(rule.direction, .both)
        XCTAssertEqual(rule.opcode, "")
        XCTAssertTrue(rule.isEnabled)

        let fileJSON = #"""
        {"isSSLProxyingEnabled":false,"sslProxyingPolicy":{"include":[],"exclude":[]},"isMapLocalEnabled":true,"mapLocalRules":[]}
        """#
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(fileJSON.utf8))
        XCTAssertTrue(file.webSocketRules.isEmpty)
        XCTAssertFalse(file.isWebSocketScriptingEnabled)
    }

    // MARK: - Script contract

    func testEmptyAndUndefinedResultsForward() throws {
        let empty = try WebSocketScriptRuntime.decision(from: [:]).get()
        XCTAssertTrue(empty.forwards)
        XCTAssertNil(empty.payload)
        XCTAssertTrue(empty.send.isEmpty)

        let explicit = try WebSocketScriptRuntime.decision(from: ["forward": true]).get()
        XCTAssertTrue(explicit.forwards)
    }

    func testDropRewritesAndSends() throws {
        let drop = try WebSocketScriptRuntime.decision(from: ["forward": false]).get()
        XCTAssertFalse(drop.forwards)

        let rewrite = try WebSocketScriptRuntime.decision(from: ["payload": "hello"]).get()
        XCTAssertEqual(rewrite.payload, Data("hello".utf8))

        let send = try WebSocketScriptRuntime.decision(
            from: ["send": ["opcode": "text", "payload": "extra"]]
        ).get()
        XCTAssertEqual(send.send.count, 1)
        XCTAssertEqual(send.send[0].opcode, 0x1)
        XCTAssertEqual(send.send[0].payload, Data("extra".utf8))
    }

    /// A stub that returns the wrong shape must be reported, not silently forwarded as if
    /// it had done its job.
    func testContractRejectsUnknownKeysAndWrongTypes() {
        XCTAssertThrowsError(try WebSocketScriptRuntime.decision(from: ["payloads": "x"]).get())
        XCTAssertThrowsError(try WebSocketScriptRuntime.decision(from: ["forward": "no"]).get())
        XCTAssertThrowsError(try WebSocketScriptRuntime.decision(from: ["payload": 42]).get())
        XCTAssertThrowsError(
            try WebSocketScriptRuntime.decision(from: ["send": ["opcode": "ping", "payload": "x"]]).get()
        )
        XCTAssertThrowsError(
            try WebSocketScriptRuntime.decision(from: ["send": ["opcode": "text", "payload": "x", "repeat": 2]]).get()
        )
    }

    // MARK: - Runtime

    private func frame(_ text: String) -> WebSocketScriptFrame {
        WebSocketScriptFrame(
            direction: .clientToServer,
            opcode: "text",
            isFinal: true,
            payload: Data(text.utf8),
            flowID: UUID(),
            connectionID: "test"
        )
    }

    func testScriptSeesThePayloadAndRewritesIt() throws {
        let runtime = WebSocketScriptRuntime()
        let rule = WebSocketRule(
            name: "upper",
            url: "example.com",
            script: "return { payload: frame.payload.toUpperCase() };"
        )
        let decision = try runtime.evaluate(rule: rule, frame: frame("hello"), log: { _ in }).get()
        XCTAssertEqual(decision.payload, Data("HELLO".utf8))
    }

    func testScriptErrorsAreReportedNotFatal() {
        let runtime = WebSocketScriptRuntime()
        let rule = WebSocketRule(name: "broken", url: "example.com", script: "throw new Error('nope');")
        XCTAssertThrowsError(try runtime.evaluate(rule: rule, frame: frame("hello"), log: { _ in }).get())
    }

    func testRunawayScriptIsBounded() {
        let runtime = WebSocketScriptRuntime(timeLimitMilliseconds: 100)
        let rule = WebSocketRule(name: "loop", url: "example.com", script: "while (true) {}")
        XCTAssertThrowsError(try runtime.evaluate(rule: rule, frame: frame("hello"), log: { _ in }).get())
    }

    // MARK: - Compression

    /// A rewritten message on a deflate connection has to leave the peer's inflate window
    /// advanced by exactly the plaintext, so a stored block is round-tripped here.
    func testStoredBlocksRoundTripAsPermessageDeflatePlaintext() throws {
        for text in ["", "hello", String(repeating: "abcdefgh", count: 9_000)] {
            let stored = WebSocketCompression.storedBlocks(Data(text.utf8))
            let inflated = try XCTUnwrap(
                ContentDecoding.inflatePermessageDeflate(stored),
                "case \(text.count)"
            )
            XCTAssertEqual(String(decoding: inflated, as: UTF8.self), text)
            XCTAssertFalse(
                stored.suffix(2).elementsEqual([0x00, 0x00]) && stored.count > 4,
                "the wire form must not carry a sync-flush tail"
            )
        }
    }
}
