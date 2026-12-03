import XCTest
import Foundation
import FlowKit
@testable import RuleKit

final class BreakpointRuleTests: XCTestCase {

    private func request(
        method: String = "GET",
        scheme: String = "https",
        host: String = "api.example.test",
        port: Int = 443,
        path: String = "/v1/users"
    ) -> HTTPRequest {
        HTTPRequest(method: method, scheme: scheme, host: host, port: port, path: path)
    }

    private func rule(
        _ url: String,
        style: URLMatchStyle = .wildcard,
        method: String = "",
        enabled: Bool = true,
        breakOnRequest: Bool = true,
        breakOnResponse: Bool = true
    ) -> BreakpointRule {
        BreakpointRule(
            name: url,
            isEnabled: enabled,
            method: MethodMatch(method),
            url: url,
            matchStyle: style,
            breakOnRequest: breakOnRequest,
            breakOnResponse: breakOnResponse
        )
    }

    // MARK: - Matching

    func testMatchStylesShareTheOtherToolsSemantics() {
        let req = request()
        XCTAssertTrue(BreakpointMatcher.matches(rule("v1/users", style: .contains), request: req))
        XCTAssertTrue(BreakpointMatcher.matches(rule("api.example.test/*"), request: req))
        XCTAssertTrue(BreakpointMatcher.matches(rule("api\\.example\\.test/v1/(.*)", style: .regex), request: req))
        XCTAssertTrue(BreakpointMatcher.matches(rule("api.example.test/v1/users", style: .exact), request: req))
        XCTAssertFalse(BreakpointMatcher.matches(rule("api.example.test/v1/other", style: .exact), request: req))
    }

    func testMethodFilterDisabledRulesAndFirstMatch() {
        XCTAssertFalse(
            BreakpointMatcher.matches(rule("v1/users", style: .contains, method: "POST"), request: request())
        )
        XCTAssertTrue(BreakpointMatcher.matches(
            rule("v1/users", style: .contains, method: "post"),
            request: request(method: "POST")
        ))
        XCTAssertFalse(BreakpointMatcher.matches(
            rule("v1/users", style: .contains, enabled: false),
            request: request()
        ))

        let first = rule("v1/users", style: .contains)
        let second = rule("v1/users", style: .contains)
        XCTAssertEqual(BreakpointMatcher.firstMatch(in: [first, second], request: request())?.id, first.id)
    }

    func testRuleWithNeitherPhaseEnabledIsNotActionable() {
        let inert = rule("v1/users", style: .contains, breakOnRequest: false, breakOnResponse: false)
        XCTAssertFalse(inert.isActionable)
        XCTAssertFalse(BreakpointMatcher.matches(inert, request: request()))

        let active = rule("v1/users", style: .contains, breakOnRequest: false, breakOnResponse: true)
        XCTAssertTrue(active.isActionable)
        XCTAssertEqual(BreakpointMatcher.firstMatch(in: [inert, active], request: request())?.id, active.id)
    }

    func testEmptyPatternIsNotACatchAll() {
        XCTAssertFalse(BreakpointMatcher.matches(rule(""), request: request()))
    }

    // MARK: - Persistence

    func testRuleFileCarriesBreakpointsAndOlderFilesStillLoad() throws {
        var file = RuleFile()
        XCTAssertTrue(file.isBreakpointEnabled)
        XCTAssertTrue(file.breakpointRules.isEmpty)

        let bp = rule("api.example.test/*", breakOnRequest: true, breakOnResponse: false)
        file.breakpointRules = [bp]
        file.isBreakpointEnabled = false
        let decoded = try JSONDecoder().decode(RuleFile.self, from: file.encoded())
        XCTAssertFalse(decoded.isBreakpointEnabled)
        XCTAssertEqual(decoded.breakpointRules, [bp])

        guard var legacy = try JSONSerialization.jsonObject(with: file.encoded()) as? [String: Any] else {
            return XCTFail("rule file is not a JSON object")
        }
        legacy.removeValue(forKey: "isBreakpointEnabled")
        legacy.removeValue(forKey: "breakpointRules")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let reloaded = try JSONDecoder().decode(RuleFile.self, from: legacyData)
        XCTAssertTrue(reloaded.isBreakpointEnabled)
        XCTAssertTrue(reloaded.breakpointRules.isEmpty)
    }

    func testRuleDecodesWithDefaultsForMissingFields() throws {
        let minimal = #"{"id":"0F9B2E5E-5C7D-4B3E-9D3E-1A5B7C9D0E11"}"#
        let decoded = try JSONDecoder().decode(BreakpointRule.self, from: Data(minimal.utf8))
        XCTAssertEqual(decoded.url, "")
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertEqual(decoded.matchStyle, .wildcard)
        XCTAssertTrue(decoded.breakOnRequest)
        XCTAssertTrue(decoded.breakOnResponse)
        XCTAssertFalse(decoded.isActionable)
    }

    @MainActor
    func testRuleStoreCRUDAndEffectiveRules() {
        let store = RuleStore()
        let bp = rule("api.example.test/*")
        store.addBreakpointRule(bp)
        XCTAssertEqual(store.effectiveBreakpointRules, [bp])

        store.isBreakpointEnabled = false
        XCTAssertTrue(store.effectiveBreakpointRules.isEmpty)

        store.isBreakpointEnabled = true
        store.duplicateBreakpointRule(id: bp.id)
        XCTAssertEqual(store.breakpointRules.count, 2)

        let secondID = store.breakpointRules[1].id
        store.moveBreakpointRule(id: secondID, by: -1)
        XCTAssertEqual(store.breakpointRules.first?.id, secondID)

        store.removeBreakpointRules(ids: [bp.id])
        XCTAssertEqual(store.breakpointRules.count, 1)
    }
}
