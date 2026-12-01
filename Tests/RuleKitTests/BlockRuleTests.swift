import XCTest
import Foundation
import FlowKit
@testable import RuleKit

final class BlockRuleTests: XCTestCase {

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
        enabled: Bool = true
    ) -> BlockRule {
        BlockRule(
            name: url,
            isEnabled: enabled,
            method: MethodMatch(method),
            url: url,
            matchStyle: style,
            includePath: includePath
        )
    }

    // MARK: - Matching

    func testMatchStylesShareMapLocalSemantics() {
        XCTAssertTrue(BlockMatcher.matches(rule("v1/users", style: .contains), request: request()))
        XCTAssertTrue(BlockMatcher.matches(rule("api.example.test/*", style: .wildcard), request: request()))
        XCTAssertTrue(BlockMatcher.matches(rule("api\\.example\\.test/v1/(.*)", style: .regex), request: request()))
        XCTAssertTrue(BlockMatcher.matches(rule("api.example.test/v1/users", style: .exact), request: request()))
        XCTAssertFalse(BlockMatcher.matches(rule("api.example.test/v1/other", style: .exact), request: request()))
    }

    func testMethodFilterAndDisabledRules() {
        let postOnly = rule("v1/users", style: .contains, method: "POST")
        XCTAssertTrue(BlockMatcher.matches(postOnly, request: request(method: "post")))
        XCTAssertFalse(BlockMatcher.matches(postOnly, request: request(method: "GET")))
        XCTAssertFalse(BlockMatcher.matches(rule("v1/users", style: .contains, enabled: false), request: request()))
    }

    func testEmptyPatternIsNotACatchAll() {
        XCTAssertFalse(BlockMatcher.matches(rule(""), request: request()))
    }

    func testHostOnlyRuleIgnoresThePath() {
        let hostOnly = rule("api.example.test", style: .exact, includePath: false)
        XCTAssertTrue(BlockMatcher.matches(hostOnly, request: request(path: "/anything")))
    }

    func testFirstMatchWins() {
        // Both match the whole target; the first in list order is the one that applies.
        let first = rule("api.example.test/*", style: .wildcard)
        let second = rule("api.example.test/v1/users", style: .exact)
        XCTAssertEqual(BlockMatcher.firstMatch(in: [first, second], request: request())?.id, first.id)
        XCTAssertEqual(BlockMatcher.firstMatch(in: [second, first], request: request())?.id, second.id)
    }

    // MARK: - Precedence

    func testBlockedRequestProducesItsStatusAndBody() throws {
        let blocked = BlockResponder.resolve(
            request: request(),
            allow: [],
            block: [rule("api.example.test/*")]
        )
        let resolution = try XCTUnwrap(blocked)
        XCTAssertEqual(resolution.response.statusCode, 403)
        XCTAssertEqual(resolution.response.headers["Content-Type"], "text/plain; charset=utf-8")
        XCTAssertEqual(resolution.response.body, Data("Blocked by ProxyMaxx".utf8))
        XCTAssertEqual(resolution.response.headers["Content-Length"], "\(resolution.response.body.count)")
    }

    func testRuleStatusAndMessageAreUsed() throws {
        var custom = rule("api.example.test/*")
        custom.statusCode = 451
        custom.message = "unavailable for legal reasons"

        let resolution = try XCTUnwrap(BlockResponder.resolve(request: request(), allow: [], block: [custom]))
        XCTAssertEqual(resolution.response.statusCode, 451)
        XCTAssertEqual(resolution.response.body, Data("unavailable for legal reasons".utf8))
    }

    func testAllowBeatsBlock() {
        let block = rule("api.example.test/*", style: .wildcard)
        let allow = rule("api.example.test/v1/users", style: .exact, includePath: true)
        XCTAssertNil(
            BlockResponder.resolve(request: request(), allow: [allow], block: [block]),
            "an allow match must exempt the request from a broader block"
        )
    }

    func testAllowDoesNotExemptAnUnrelatedRequest() throws {
        let block = rule("api.example.test/*", style: .wildcard)
        let allow = rule("api.example.test/v1/health", style: .exact)
        let resolution = try XCTUnwrap(
            BlockResponder.resolve(request: request(), allow: [allow], block: [block])
        )
        XCTAssertEqual(resolution.response.statusCode, 403)
    }

    func testEmptyConfigurationChangesNothing() {
        XCTAssertNil(BlockResponder.resolve(request: request(), allow: [], block: []))
    }

    func testDisabledAllowRuleDoesNotExempt() throws {
        let block = rule("api.example.test/*")
        let allow = rule("api.example.test/*", enabled: false)
        XCTAssertNotNil(BlockResponder.resolve(request: request(), allow: [allow], block: [block]))
    }

    func testUnmatchedRequestPasses() {
        XCTAssertNil(BlockResponder.resolve(request: request(), allow: [], block: [rule("other.test/*")]))
    }

    // MARK: - Codable

    func testMissingResponseFieldsDecodeWithDefaults() throws {
        // A rule written before the fields existed still loads.
        let json = """
        {"id":"\(UUID().uuidString)","url":"api.example.test/*","matchStyle":"wildcard","includePath":true,
         "method":{"value":""}}
        """
        let decoded = try JSONDecoder().decode(BlockRule.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.statusCode, BlockRule.defaultStatusCode)
        XCTAssertEqual(decoded.message, BlockRule.defaultMessage)
        XCTAssertTrue(decoded.isEnabled)
    }

    func testRoundTripKeepsEveryField() throws {
        var original = rule("api.example.test/v1/*")
        original.name = "analytics"
        original.statusCode = 418
        original.message = "nope"
        original.includePath = false

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(BlockRule.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - Rule file tolerance

    func testRuleFileLoadsWithoutBlockFields() throws {
        // The schema that shipped before this tool: no block or allow keys at all.
        let json = """
        {"isSSLProxyingEnabled":true,"sslProxyingPolicy":{"include":[],"exclude":[]},
         "isMapLocalEnabled":true,"mapLocalRules":[]}
        """
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(json.utf8))
        XCTAssertTrue(file.isBlockListEnabled)
        XCTAssertTrue(file.isAllowListEnabled)
        XCTAssertTrue(file.blockListRules.isEmpty)
        XCTAssertTrue(file.allowListRules.isEmpty)
    }

    func testRuleFileRoundTripsBothLists() throws {
        var file = RuleFile()
        file.blockListRules = [rule("blocked.test/*")]
        file.allowListRules = [rule("allowed.test/*")]

        let decoded = try JSONDecoder().decode(RuleFile.self, from: try file.encoded())
        XCTAssertEqual(decoded.blockListRules.count, 1)
        XCTAssertEqual(decoded.allowListRules.count, 1)
        XCTAssertEqual(decoded, file)
    }

    func testEncodedKeysAreSortedForDeterministicBytes() throws {
        let text = String(decoding: try RuleFile().encoded(), as: UTF8.self)
        let blockIndex = try XCTUnwrap(text.range(of: "\"blockListRules\""))
        let mapIndex = try XCTUnwrap(text.range(of: "\"mapLocalRules\""))
        XCTAssertLessThan(blockIndex.lowerBound, mapIndex.lowerBound, "sorted keys keep re-encodes byte-identical")
    }
}
