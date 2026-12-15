import XCTest
@testable import RuleKit
import FlowKit

/// The GUI's WebSocket rule wiring, minus SwiftUI.
///
/// `AppModel` sits in the app executable, so a test target cannot import it. What it
/// actually does for a WebSocket rule is small and entirely here: decode the
/// `CommandIPC.Message` the CLI sent, hand the rule to `RuleStore`, then push
/// `effectiveWebSocketRules` at the engine. These tests drive that same seam — the
/// message, the store, the master switch, the file the store reloads from, and the
/// handshake the matcher is given — so a change that breaks the window's plumbing
/// fails here even though the window itself is never opened.
@MainActor
final class WebSocketRuleStoreTests: XCTestCase {
    private func rule(_ url: String = "chat.example.com/socket") -> WebSocketRule {
        WebSocketRule(
            name: "stub",
            url: url,
            direction: .serverToClient,
            opcode: "text",
            script: "return { payload: frame.payload.toUpperCase() };"
        )
    }

    // MARK: - IPC transport

    /// What the CLI sends to the app when the window's list is edited from outside.
    func testAddMessageRoundTripsTheRule() throws {
        let sent = rule()
        let message = CommandIPC.Message(op: .add, webSocketRule: sent, tool: "websocket")
        let decoded = try ProxyRegistry.decoder.decode(
            CommandIPC.Message.self,
            from: ProxyRegistry.encoder.encode(message)
        )
        XCTAssertEqual(decoded.op, .add)
        XCTAssertEqual(decoded.tool, "websocket")
        XCTAssertEqual(decoded.webSocketRule, sent)
    }

    func testUpdateMessageRoundTripsTheRule() throws {
        var edited = rule()
        edited.url = "api.example.com/stream"
        edited.direction = .both
        edited.opcode = ""
        let message = CommandIPC.Message(op: .update, webSocketRule: edited, tool: "websocket")
        let decoded = try ProxyRegistry.decoder.decode(
            CommandIPC.Message.self,
            from: ProxyRegistry.encoder.encode(message)
        )
        XCTAssertEqual(decoded.op, .update)
        XCTAssertEqual(decoded.webSocketRule, edited)
    }

    /// What the app answers for `listBundles`: the list plus its master switch, which is
    /// what makes `rules websocket list` report `enabled`.
    func testListBundlesResultCarriesRulesAndSwitch() throws {
        let stored = rule()
        let result = CommandIPC.Result(
            id: "1",
            ok: true,
            webSocketRules: [stored],
            isWebSocketScriptingEnabled: true
        )
        let decoded = try ProxyRegistry.decoder.decode(
            CommandIPC.Result.self,
            from: ProxyRegistry.encoder.encode(result)
        )
        XCTAssertEqual(decoded.webSocketRules, [stored])
        XCTAssertEqual(decoded.isWebSocketScriptingEnabled, true)
    }

    func testMasterSwitchMessageRoundTrips() throws {
        let message = CommandIPC.Message(op: .setToolEnabled, tool: "websocket", enabled: false)
        let decoded = try ProxyRegistry.decoder.decode(
            CommandIPC.Message.self,
            from: ProxyRegistry.encoder.encode(message)
        )
        XCTAssertEqual(decoded.op, .setToolEnabled)
        XCTAssertEqual(decoded.tool, "websocket")
        XCTAssertEqual(decoded.enabled, false)
    }

    // MARK: - Store

    func testStoreAppliesAddUpdateDeleteAndEnable() {
        let store = RuleStore()
        store.isWebSocketScriptingEnabled = true
        let first = rule()
        store.addWebSocketRule(first)
        XCTAssertEqual(store.effectiveWebSocketRules, [first])

        var edited = first
        edited.script = "return { forward: false };"
        store.updateWebSocketRule(edited)
        XCTAssertEqual(store.effectiveWebSocketRules.first?.script, "return { forward: false };")

        store.setWebSocketRule(id: first.id, enabled: false)
        XCTAssertEqual(store.effectiveWebSocketRules.first?.isEnabled, false)

        store.removeWebSocketRules(ids: [first.id])
        XCTAssertTrue(store.effectiveWebSocketRules.isEmpty)
    }

    /// The master switch hides the rules from the engine without destroying them, so
    /// flipping it back does not lose the list the window is showing.
    func testMasterSwitchGatesEffectiveRulesWithoutLosingThem() {
        let store = RuleStore()
        let stored = rule()
        store.addWebSocketRule(stored)
        store.isWebSocketScriptingEnabled = false
        XCTAssertTrue(store.effectiveWebSocketRules.isEmpty)
        XCTAssertEqual(store.webSocketRules, [stored])
        store.isWebSocketScriptingEnabled = true
        XCTAssertEqual(store.effectiveWebSocketRules, [stored])
    }

    /// Rules are evaluated in list order, and the window's reordering is what picks which
    /// one wins for a frame.
    func testStoreKeepsListOrder() {
        let store = RuleStore()
        store.isWebSocketScriptingEnabled = true
        let first = rule("a.example.com/ws")
        let second = rule("a.example.com/ws")
        store.addWebSocketRule(first)
        store.addWebSocketRule(second)
        store.moveWebSocketRule(id: second.id, by: -1)
        XCTAssertEqual(store.webSocketRules.map(\.id), [second.id, first.id])
        XCTAssertEqual(store.effectiveWebSocketRules.map(\.id), [second.id, first.id])
    }

    // MARK: - Persistence

    func testRuleFileRoundTripsTheSwitchAndTheRules() throws {
        let stored = rule()
        let file = RuleFile(isWebSocketScriptingEnabled: true, webSocketRules: [stored])
        let reloaded = try JSONDecoder().decode(RuleFile.self, from: JSONEncoder().encode(file))
        XCTAssertTrue(reloaded.isWebSocketScriptingEnabled)
        XCTAssertEqual(reloaded.webSocketRules, [stored])
    }

    /// A `rules.json` written before this feature must still load, with the switch off and
    /// no rules, rather than taking the whole file down with it.
    func testLegacyRuleFileWithoutWebSocketKeysStillDecodes() throws {
        let file = RuleFile()
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(file)) as? [String: Any]
        )
        json.removeValue(forKey: "webSocketRules")
        json.removeValue(forKey: "isWebSocketScriptingEnabled")
        let legacy = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(RuleFile.self, from: legacy)
        XCTAssertFalse(decoded.isWebSocketScriptingEnabled)
        XCTAssertTrue(decoded.webSocketRules.isEmpty)
    }

    func testStoreLoadsSavedWebSocketRules() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyMaxx-ws-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rules.json")

        let stored = rule()
        let file = RuleFile(isWebSocketScriptingEnabled: true, webSocketRules: [stored])
        try file.write(to: url)

        let store = RuleStore(persistenceURL: url)
        XCTAssertTrue(store.isWebSocketScriptingEnabled)
        XCTAssertEqual(store.effectiveWebSocketRules.map(\.url), [stored.url])
        XCTAssertEqual(store.effectiveWebSocketRules.map(\.script), [stored.script])
    }

    // MARK: - Matching the handshake the engine records

    /// The engine matches the rule against the recorded handshake request, so the pattern
    /// comparisons have to agree with what the window's URL field promises. `includePath`
    /// is what makes a bare `host:port` pattern *not* match a socket on `/ws`.
    func testRuleMatchesTheRecordedHandshake() {
        let matching = rule("chat.example.com:8765/ws")
        let store = RuleStore()
        store.isWebSocketScriptingEnabled = true
        store.addWebSocketRule(matching)

        let handshake = HTTPRequest(
            method: "GET",
            scheme: "https",
            host: "chat.example.com",
            port: 8765,
            path: "/ws"
        )
        XCTAssertEqual(
            WebSocketRuleMatcher.matching(in: store.effectiveWebSocketRules, request: handshake)
                .map(\.id),
            [matching.id]
        )

        let bareHost = rule("chat.example.com:8765")
        XCTAssertTrue(
            WebSocketRuleMatcher.matching(in: [bareHost], request: handshake).isEmpty,
            "a pattern without the path only matches when includePath is off"
        )
        var hostOnly = bareHost
        hostOnly.includePath = false
        XCTAssertEqual(WebSocketRuleMatcher.matching(in: [hostOnly], request: handshake).count, 1)
    }

    /// The switch gates the engine, but the handshake matcher runs off the effective list,
    /// so a disabled tool cannot script a connection.
    func testDisabledSwitchMatchesNothing() {
        let store = RuleStore()
        store.addWebSocketRule(rule("chat.example.com:8765/ws"))
        store.isWebSocketScriptingEnabled = false
        let handshake = HTTPRequest(
            method: "GET",
            scheme: "https",
            host: "chat.example.com",
            port: 8765,
            path: "/ws"
        )
        XCTAssertTrue(
            WebSocketRuleMatcher.matching(in: store.effectiveWebSocketRules, request: handshake).isEmpty
        )
    }
}
