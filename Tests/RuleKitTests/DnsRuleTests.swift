import XCTest
@testable import RuleKit

final class DnsRuleTests: XCTestCase {

    private func rule(
        _ host: String,
        style: URLMatchStyle = .exact,
        target: String = "127.0.0.1",
        enabled: Bool = true
    ) -> DnsRule {
        DnsRule(name: host, isEnabled: enabled, host: host, matchStyle: style, targetHost: target)
    }

    // MARK: - Matching

    func testExactMatchesOnlyTheWholeHost() {
        XCTAssertTrue(DnsMatcher.matches(rule("api.example.com"), host: "api.example.com"))
        XCTAssertFalse(DnsMatcher.matches(rule("api.example.com"), host: "cdn.example.com"))
        XCTAssertFalse(DnsMatcher.matches(rule("api.example.com"), host: "api.example.com.evil.test"))
    }

    func testMatchIsCaseInsensitive() {
        XCTAssertTrue(DnsMatcher.matches(rule("API.Example.COM"), host: "api.example.com"))
    }

    func testWildcardAndContainsAndRegex() {
        XCTAssertTrue(DnsMatcher.matches(rule("*.example.com", style: .wildcard), host: "api.example.com"))
        XCTAssertFalse(DnsMatcher.matches(rule("*.example.com", style: .wildcard), host: "example.com"))
        XCTAssertTrue(DnsMatcher.matches(rule("example.com", style: .contains), host: "api.example.com"))
        XCTAssertTrue(DnsMatcher.matches(rule("api\\.(example|test)\\.com", style: .regex), host: "api.test.com"))
        XCTAssertFalse(DnsMatcher.matches(rule("api\\.example\\.com", style: .regex), host: "api.example.com.evil"))
    }

    func testDisabledAndEmptyRulesNeverMatch() {
        XCTAssertFalse(DnsMatcher.matches(rule("api.example.com", enabled: false), host: "api.example.com"))
        XCTAssertFalse(DnsMatcher.matches(rule(""), host: "api.example.com"), "an empty pattern is not a catch-all")
        XCTAssertFalse(DnsMatcher.matches(rule("api.example.com", target: ""), host: "api.example.com"),
                       "a rule with no address to dial is not actionable")
    }

    // MARK: - Resolution

    func testFirstMatchInListOrderWins() {
        let first = rule("api.example.com", target: "10.0.0.1")
        let second = rule("*.example.com", style: .wildcard, target: "10.0.0.2")
        XCTAssertEqual(DnsMatcher.override(for: "api.example.com", rules: [first, second])?.targetHost, "10.0.0.1")
    }

    func testNoMatchResolvesToNil() {
        XCTAssertNil(DnsMatcher.override(for: "api.example.com", rules: [rule("other.example.com")]))
        XCTAssertNil(DnsMatcher.override(for: "api.example.com", rules: []))
    }

    // MARK: - Persistence

    func testDecodingAFileWrittenBeforeTheToolStillLoads() throws {
        // Every field but the id is optional, so a hand-written or older entry decodes.
        let json = #"{"id":"\#(UUID().uuidString)"}"#
        let decoded = try JSONDecoder().decode(DnsRule.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.host, "")
        XCTAssertEqual(decoded.matchStyle, .wildcard)
        XCTAssertEqual(decoded.targetHost, "")
        XCTAssertFalse(decoded.isActionable)
    }

    func testRuleFileRoundTripsDnsRules() throws {
        var file = RuleFile()
        file.dnsRules = [rule("api.example.com", target: "127.0.0.1")]
        let decoded = try JSONDecoder().decode(RuleFile.self, from: try JSONEncoder().encode(file))
        XCTAssertEqual(decoded.dnsRules, file.dnsRules)
        XCTAssertTrue(decoded.isDnsSpoofingEnabled)
    }

    func testRuleFileWrittenBeforeDnsSpoofingStillLoads() throws {
        // The key is absent from an older file; defaults must fill it rather than fail.
        let json = """
        {"isSSLProxyingEnabled":true,"sslProxyingPolicy":{"include":[],"exclude":[]},
         "isMapLocalEnabled":true,"mapLocalRules":[]}
        """
        let decoded = try JSONDecoder().decode(RuleFile.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.dnsRules, [])
        XCTAssertTrue(decoded.isDnsSpoofingEnabled)
    }
}
