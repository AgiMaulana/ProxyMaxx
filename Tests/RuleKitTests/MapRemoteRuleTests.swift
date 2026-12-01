import XCTest
import Foundation
import FlowKit
@testable import RuleKit

final class MapRemoteRuleTests: XCTestCase {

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
        includePath: Bool = true,
        enabled: Bool = true,
        destination: MapRemoteDestination = MapRemoteDestination(host: "127.0.0.1", port: 3000)
    ) -> MapRemoteRule {
        MapRemoteRule(
            name: url,
            isEnabled: enabled,
            method: MethodMatch(method),
            url: url,
            matchStyle: style,
            includePath: includePath,
            destination: destination
        )
    }

    // MARK: - Matching

    func testMatchStylesShareMapLocalSemantics() {
        XCTAssertTrue(MapRemoteMatcher.matches(rule("v1/users", style: .contains), request: request()))
        XCTAssertTrue(MapRemoteMatcher.matches(rule("api.example.test/*", style: .wildcard), request: request()))
        XCTAssertTrue(MapRemoteMatcher.matches(rule("api\\.example\\.test/v1/(.*)", style: .regex), request: request()))
        XCTAssertTrue(MapRemoteMatcher.matches(rule("api.example.test/v1/users", style: .exact), request: request()))
        XCTAssertFalse(MapRemoteMatcher.matches(rule("api.example.test/v1/other", style: .exact), request: request()))
    }

    func testMethodFilterAndDisabledRules() {
        let postOnly = rule("v1/users", style: .contains, method: "POST")
        XCTAssertTrue(MapRemoteMatcher.matches(postOnly, request: request(method: "post")))
        XCTAssertFalse(MapRemoteMatcher.matches(postOnly, request: request(method: "GET")))
        XCTAssertFalse(MapRemoteMatcher.matches(rule("v1/users", style: .contains, enabled: false), request: request()))
    }

    func testEmptyPatternIsNotACatchAll() {
        XCTAssertFalse(MapRemoteMatcher.matches(rule(""), request: request()))
    }

    func testHostOnlyRuleIgnoresThePath() {
        let hostOnly = rule("api.example.test", style: .exact, includePath: false)
        XCTAssertTrue(MapRemoteMatcher.matches(hostOnly, request: request(path: "/anything")))

        let withPath = rule("api.example.test/v1/users", style: .exact, includePath: true)
        XCTAssertFalse(MapRemoteMatcher.matches(withPath, request: request(path: "/anything")))
    }

    func testFirstMatchInListOrderWins() {
        let first = rule("v1/users", style: .contains, destination: MapRemoteDestination(host: "first.test"))
        let second = rule("v1/users", style: .contains, destination: MapRemoteDestination(host: "second.test"))
        let match = MapRemoteMatcher.firstMatch(in: [first, second], request: request())
        XCTAssertEqual(match?.destination.host, "first.test")
    }

    // MARK: - Resolution

    func testResolutionKeepsTheRequestPathWhenTheRuleNamesNone() throws {
        let outcome = MapRemoteResponder.resolve(
            request: request(path: "/v1/users?page=2"),
            rules: [rule("api.example.test/*")]
        )
        guard case .remapped(let resolution)? = outcome else {
            return XCTFail("expected a remap, got \(String(describing: outcome))")
        }
        XCTAssertEqual(resolution.targetHost, "127.0.0.1")
        XCTAssertEqual(resolution.targetPort, 3000)
        XCTAssertEqual(resolution.targetScheme, "https")
        XCTAssertEqual(resolution.targetPath, "/v1/users?page=2", "a host-only remap keeps the path and query")
        XCTAssertEqual(resolution.originalHost, "api.example.test")
    }

    func testResolutionReplacesThePathWhenTheRuleNamesOne() throws {
        let destination = MapRemoteDestination(scheme: "http", host: "localhost", port: 8080, path: "/stub")
        let outcome = MapRemoteResponder.resolve(
            request: request(),
            rules: [rule("api.example.test/*", destination: destination)]
        )
        guard case .remapped(let resolution)? = outcome else {
            return XCTFail("expected a remap, got \(String(describing: outcome))")
        }
        XCTAssertEqual(resolution.targetScheme, "http")
        XCTAssertEqual(resolution.targetPath, "/stub")
        XCTAssertEqual(resolution.targetPort, 8080)
    }

    func testNoMatchResolvesToNil() {
        XCTAssertNil(MapRemoteResponder.resolve(request: request(), rules: [rule("elsewhere.test/*")]))
    }

    func testAnEmptyListChangesNothing() {
        XCTAssertNil(MapRemoteResponder.resolve(request: request(), rules: []))
    }

    func testRuleWithoutAHostIsUnusable() {
        let empty = rule("api.example.test/*", destination: MapRemoteDestination(host: ""))
        guard case .unusable(let name, _)? = MapRemoteResponder.resolve(request: request(), rules: [empty]) else {
            return XCTFail("a rule with no destination host must be reported unusable")
        }
        XCTAssertEqual(name, empty.displayName)
    }

    func testOutOfRangePortIsUnusable() {
        let bad = rule("api.example.test/*", destination: MapRemoteDestination(host: "127.0.0.1", port: 70000))
        XCTAssertFalse(bad.isActionable)
        guard case .unusable? = MapRemoteResponder.resolve(request: request(), rules: [bad]) else {
            return XCTFail("an out-of-range port must be reported unusable")
        }
    }

    // MARK: - Destination

    func testSchemeNormalizesAndChoosesTheDefaultPort() {
        XCTAssertEqual(MapRemoteDestination.normalizeScheme("HTTP"), "http")
        XCTAssertEqual(MapRemoteDestination.normalizeScheme("anything-else"), "https")
        XCTAssertEqual(MapRemoteDestination.defaultPort(forScheme: "http"), 80)
        XCTAssertEqual(MapRemoteDestination.defaultPort(forScheme: "https"), 443)
    }

    func testDestinationDisplayOmitsTheDefaultPort() {
        let https = MapRemoteDestination(scheme: "https", host: "example.test", port: 443)
        XCTAssertEqual(https.displayName, "https://example.test")

        let custom = MapRemoteDestination(scheme: "http", host: "example.test", port: 3000, path: "/api")
        XCTAssertEqual(custom.displayName, "http://example.test:3000/api")
    }

    func testEmptyPathBecomesNil() {
        XCTAssertNil(MapRemoteDestination(host: "example.test", path: "  ").path)
        XCTAssertEqual(MapRemoteDestination(host: "example.test", path: "/x").path, "/x")
    }

    // MARK: - Persistence

    func testRuleSurvivesAFullCodableRoundTrip() throws {
        let original = rule(
            "api.example.test/*",
            style: .regex,
            method: "post",
            includePath: false,
            destination: MapRemoteDestination(scheme: "http", host: "localhost", port: 8080, path: "/stub")
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(MapRemoteRule.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - Host preservation

    func testKeepingTheOriginalHostIsCarriedIntoTheResolution() throws {
        var kept = rule("api.example.test/*")
        kept.keepsOriginalHost = true

        guard case .remapped(let resolution)? = MapRemoteResponder.resolve(request: request(), rules: [kept]) else {
            return XCTFail("expected a remap")
        }
        XCTAssertTrue(resolution.keepsOriginalHost)
        XCTAssertEqual(resolution.targetHost, "127.0.0.1", "the dial still goes to the destination")
        XCTAssertEqual(resolution.originalHost, "api.example.test", "the client's Host is what the origin sees")
    }

    func testRewritingTheHostIsTheDefault() throws {
        guard case .remapped(let resolution)? = MapRemoteResponder.resolve(
            request: request(), rules: [rule("api.example.test/*")]
        ) else {
            return XCTFail("expected a remap")
        }
        XCTAssertFalse(resolution.keepsOriginalHost, "a rule that says nothing replaces Host with the destination")
    }

    func testAKeeperDecodesFromAFileWrittenBeforeTheFieldExisted() throws {
        let json = """
        {"id":"\(UUID().uuidString)","url":"api.example.test/*",
         "destination":{"scheme":"http","host":"127.0.0.1","port":3000}}
        """
        let decoded = try JSONDecoder().decode(MapRemoteRule.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.keepsOriginalHost)
    }

    func testAMinimalRuleShapeStillDecodes() throws {
        // What an older build or a hand-written payload might carry: only an id and a URL.
        let json = #"{"id":"\#(UUID().uuidString)","url":"api.example.test/*"}"#
        let decoded = try JSONDecoder().decode(MapRemoteRule.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.matchStyle, .wildcard)
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertEqual(decoded.method, .any)
        XCTAssertFalse(decoded.isActionable, "a rule with no destination decodes but is not actionable")
    }

    func testRuleFileWithoutMapRemoteFieldsDecodesWithDefaults() throws {
        // A rules.json written before Map Remote existed must load whole.
        let json = """
        {
          "isSSLProxyingEnabled": true,
          "sslProxyingPolicy": {"include": [], "exclude": []},
          "isMapLocalEnabled": true,
          "mapLocalRules": []
        }
        """
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(json.utf8))
        XCTAssertTrue(file.isMapRemoteEnabled)
        XCTAssertTrue(file.mapRemoteRules.isEmpty)
    }
}
