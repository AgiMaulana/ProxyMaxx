import XCTest
import Foundation
import FlowKit
@testable import RuleKit

final class ScriptRuleTests: XCTestCase {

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
        requestScript: String = "request.headers.push({ name: 'A', value: '1' });",
        responseScript: String = ""
    ) -> ScriptRule {
        ScriptRule(
            name: url,
            isEnabled: enabled,
            method: MethodMatch(method),
            url: url,
            matchStyle: style,
            requestScript: requestScript,
            responseScript: responseScript
        )
    }

    // MARK: - Matching

    func testMatchStylesShareTheOtherToolsSemantics() {
        let request = request()
        XCTAssertTrue(ScriptRuleMatcher.matches(rule("v1/users", style: .contains), request: request))
        XCTAssertTrue(ScriptRuleMatcher.matches(rule("api.example.test/*"), request: request))
        XCTAssertTrue(ScriptRuleMatcher.matches(rule("api\\.example\\.test/v1/(.*)", style: .regex), request: request))
        XCTAssertTrue(ScriptRuleMatcher.matches(rule("api.example.test/v1/users", style: .exact), request: request))
        XCTAssertFalse(ScriptRuleMatcher.matches(rule("api.example.test/v1/other", style: .exact), request: request))
    }

    func testMethodFilterDisabledRulesAndFirstMatch() {
        XCTAssertFalse(
            ScriptRuleMatcher.matches(rule("v1/users", style: .contains, method: "POST"), request: request())
        )
        XCTAssertTrue(ScriptRuleMatcher.matches(
            rule("v1/users", style: .contains, method: "post"),
            request: request(method: "POST")
        ))
        XCTAssertFalse(ScriptRuleMatcher.matches(
            rule("v1/users", style: .contains, enabled: false),
            request: request()
        ))

        let first = rule("v1/users", style: .contains)
        let second = rule("v1/users", style: .contains)
        XCTAssertEqual(ScriptRuleMatcher.firstMatch(in: [first, second], request: request())?.id, first.id)
    }

    /// A row the user has not filled in yet must not swallow a match a later rule wants.
    func testRuleWithNoScriptIsNotAnActionableMatch() {
        let empty = rule("v1/users", style: .contains, requestScript: "")
        XCTAssertFalse(empty.isActionable)
        XCTAssertFalse(ScriptRuleMatcher.matches(empty, request: request()))

        let later = rule("v1/users", style: .contains)
        XCTAssertEqual(ScriptRuleMatcher.firstMatch(in: [empty, later], request: request())?.id, later.id)
    }

    func testEmptyPatternIsNotACatchAll() {
        XCTAssertFalse(ScriptRuleMatcher.matches(rule(""), request: request()))
    }

    // MARK: - Persistence

    /// A rule file written before this tool existed still decodes whole, and a file that
    /// carries scripts round-trips them.
    func testRuleFileCarriesScriptsAndOlderFilesStillLoad() throws {
        var file = RuleFile()
        XCTAssertFalse(file.isScriptingEnabled)
        XCTAssertTrue(file.scriptRules.isEmpty)

        let scripted = rule("api.example.test/*")
        file.scriptRules = [scripted]
        file.isScriptingEnabled = true
        let decoded = try JSONDecoder().decode(RuleFile.self, from: file.encoded())
        XCTAssertTrue(decoded.isScriptingEnabled)
        XCTAssertEqual(decoded.scriptRules, [scripted])

        // The pre-scripting shape: no `isScriptingEnabled`, no `scriptRules`.
        guard var legacy = try JSONSerialization.jsonObject(with: file.encoded()) as? [String: Any] else {
            return XCTFail("the rule file is not a JSON object")
        }
        legacy.removeValue(forKey: "isScriptingEnabled")
        legacy.removeValue(forKey: "scriptRules")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        let reloaded = try JSONDecoder().decode(RuleFile.self, from: legacyData)
        XCTAssertFalse(reloaded.isScriptingEnabled)
        XCTAssertTrue(reloaded.scriptRules.isEmpty)
    }

    /// Every field added after the first release decodes with a default, so a bare rule
    /// written by another build still loads.
    func testRuleDecodesWithDefaultsForMissingFields() throws {
        let minimal = #"{"id":"0F9B2E5E-5C7D-4B3E-9D3E-1A5B7C9D0E11"}"#
        let rule = try JSONDecoder().decode(ScriptRule.self, from: Data(minimal.utf8))
        XCTAssertEqual(rule.url, "")
        XCTAssertTrue(rule.isEnabled)
        XCTAssertEqual(rule.matchStyle, .wildcard)
        XCTAssertFalse(rule.hasRequestScript)
        XCTAssertNil(ScriptRuleMatcher.firstMatch(in: [rule], request: request()))
    }
}
