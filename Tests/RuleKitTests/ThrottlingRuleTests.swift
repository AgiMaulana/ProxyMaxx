import XCTest
@testable import RuleKit
import FlowKit

/// Network Throttling's rule layer: matching, resolution, and the persistence shape that
/// keeps an older rule file readable.
final class ThrottlingRuleTests: XCTestCase {

    private func request(_ method: String = "GET", host: String = "cdn.example.com", path: String = "/app.js") -> HTTPRequest {
        HTTPRequest(method: method, scheme: "https", host: host, port: 443, path: path, httpVersion: "HTTP/1.1", headers: HTTPHeaders(), body: Data())
    }

    // MARK: - Matching

    func testAWildcardRuleMatchesItsHostAndSubpath() {
        let rule = ThrottlingRule(url: "cdn.example.com/*", matchStyle: .wildcard)
        XCTAssertTrue(ThrottlingMatcher.matches(rule, request: request(path: "/app.js")))
        XCTAssertFalse(ThrottlingMatcher.matches(rule, request: request(host: "other.example.com")))
    }

    func testADisabledRuleNeverMatches() {
        let rule = ThrottlingRule(isEnabled: false, url: "cdn.example.com/*", matchStyle: .wildcard)
        XCTAssertFalse(ThrottlingMatcher.matches(rule, request: request()))
    }

    func testAMethodRuleOnlyMatchesThatMethod() {
        let rule = ThrottlingRule(method: MethodMatch("POST"), url: "cdn.example.com/*", matchStyle: .wildcard)
        XCTAssertFalse(ThrottlingMatcher.matches(rule, request: request("GET")))
        XCTAssertTrue(ThrottlingMatcher.matches(rule, request: request("POST")))
    }

    func testTheFirstMatchingRuleWins() {
        let first = ThrottlingRule(name: "first", url: "cdn.example.com/*", matchStyle: .wildcard,
                                   profile: ThrottlingProfile(downBytesPerSecond: 1))
        let second = ThrottlingRule(name: "second", url: "cdn.example.com/*", matchStyle: .wildcard,
                                    profile: ThrottlingProfile(downBytesPerSecond: 2))
        let match = ThrottlingMatcher.firstMatch(in: [first, second], request: request())
        XCTAssertEqual(match?.id, first.id)
    }

    // MARK: - Resolution

    func testResolveReturnsTheMatchedProfileNamedByItsRule() {
        let rule = ThrottlingRule(name: "slow cdn", url: "cdn.example.com/*", matchStyle: .wildcard,
                                  profile: ThrottlingProfile(downBytesPerSecond: 5000, latencyMilliseconds: 120))
        let resolution = ThrottlingResponder.resolve(request: request(), rules: [rule])
        XCTAssertEqual(resolution?.ruleName, "slow cdn")
        XCTAssertEqual(resolution?.profile.downBytesPerSecond, 5000)
        XCTAssertEqual(resolution?.profile.latencyMilliseconds, 120)
    }

    func testAPassthroughProfileResolvesToNothing() {
        // A rule that limits nothing must not make the engine pace at full speed: the
        // resolver treats it as "no match" so the fast path stays fast.
        let rule = ThrottlingRule(url: "cdn.example.com/*", matchStyle: .wildcard, profile: ThrottlingProfile())
        XCTAssertNil(ThrottlingResponder.resolve(request: request(), rules: [rule]))
    }

    func testAnEmptyPatternIsNotActionable() {
        let rule = ThrottlingRule(url: "   ", matchStyle: .wildcard,
                                  profile: ThrottlingProfile(downBytesPerSecond: 1000))
        XCTAssertFalse(rule.isActionable)
        XCTAssertNil(ThrottlingResponder.resolve(request: request(), rules: [rule]))
    }

    func testNoMatchingRuleResolvesToNothing() {
        let rule = ThrottlingRule(url: "other.example.com/*", matchStyle: .wildcard,
                                  profile: ThrottlingProfile(downBytesPerSecond: 1000))
        XCTAssertNil(ThrottlingResponder.resolve(request: request(), rules: [rule]))
    }

    // MARK: - Profiles

    func testAProfileNormalizesNegativeValuesToZero() {
        let profile = ThrottlingProfile(downBytesPerSecond: -1, upBytesPerSecond: -1, latencyMilliseconds: -1)
        XCTAssertEqual(profile.downBytesPerSecond, 0)
        XCTAssertEqual(profile.upBytesPerSecond, 0)
        XCTAssertEqual(profile.latencyMilliseconds, 0)
        XCTAssertTrue(profile.isPassthrough)
    }

    func testRateLabelsReadInBitsPerSecond() {
        // 125 000 bytes/s is 1 Mbps, which is how a person describes the link.
        XCTAssertEqual(ThrottlingProfile.rateLabel(125_000), "1.0 Mbps")
        XCTAssertEqual(ThrottlingProfile.rateLabel(62_500), "500 kbps")
    }

    func testKbpsAndBytesRoundTrip() {
        XCTAssertEqual(ThrottlingProfile.bytesPerSecond(fromKbps: 8000), 1_000_000)
        XCTAssertEqual(ThrottlingProfile.kbps(fromBytesPerSecond: 1_000_000), 8000)
    }

    func testTheDisplaySummaryNamesOnlyTheDirectionsThatAreLimited() {
        let profile = ThrottlingProfile(downBytesPerSecond: 125_000, latencyMilliseconds: 200)
        XCTAssertEqual(profile.displaySummary, "1.0 Mbps ↓ · 200 ms")
        XCTAssertEqual(ThrottlingProfile().displaySummary, "no limit")
    }

    func testEveryPresetChangesSomething() {
        for preset in ThrottlingPreset.allCases {
            XCTAssertFalse(preset.profile.isPassthrough, "\(preset) must not be a no-op")
        }
    }

    // MARK: - Persistence

    func testARuleFileWrittenWithoutThrottlingStillLoads() throws {
        // A file from a build that predates the tool has neither field; the defaults must
        // fill them so the whole file decodes rather than falling back to an empty one.
        let json = """
        {
          "isSSLProxyingEnabled": true,
          "sslProxyingPolicy": {"include": [], "exclude": []},
          "isMapLocalEnabled": true,
          "mapLocalRules": []
        }
        """
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(json.utf8))
        XCTAssertTrue(file.isThrottlingEnabled)
        XCTAssertTrue(file.throttlingRules.isEmpty)
    }

    func testARuleRoundTripsThroughTheRuleFile() throws {
        let rule = ThrottlingRule(
            name: "cdn", url: "cdn.example.com/*", matchStyle: .wildcard,
            profile: ThrottlingProfile(downBytesPerSecond: 12_500, upBytesPerSecond: 2500, latencyMilliseconds: 80)
        )
        let file = RuleFile(throttlingRules: [rule])
        let data = try file.encoded()
        let decoded = try JSONDecoder().decode(RuleFile.self, from: data)
        XCTAssertEqual(decoded.throttlingRules, [rule])
        XCTAssertTrue(decoded.isThrottlingEnabled)
    }

    func testAProfileWrittenWithoutAKnobLoadsWithADefault() throws {
        // The tool gained its fields over time; a rule from an earlier shape keeps the
        // knobs it had and zeroes the rest instead of failing to decode.
        let json = """
        {"id": "\(UUID().uuidString)", "url": "a.example.com/*", "profile": {"downBytesPerSecond": 4000}}
        """
        let rule = try JSONDecoder().decode(ThrottlingRule.self, from: Data(json.utf8))
        XCTAssertEqual(rule.profile.downBytesPerSecond, 4000)
        XCTAssertEqual(rule.profile.upBytesPerSecond, 0)
        XCTAssertEqual(rule.profile.latencyMilliseconds, 0)
        XCTAssertTrue(rule.isEnabled, "a missing isEnabled reads as on, like every other rule type")
    }
}
