import XCTest
import Foundation
import FlowKit
@testable import RuleKit

/// The Reverse Proxy entry model: defaults that keep an older rule file loadable, port
/// arithmetic the editor and the engine both rely on, and the shared-file round trip.
final class InletRuleTests: XCTestCase {

    // MARK: - Decoding

    func testARuleFileWrittenBeforeTheToolStillLoads() throws {
        // Exactly what `rules.json` looked like before Reverse Proxy existed.
        let legacy = """
        {
          "isSSLProxyingEnabled": true,
          "sslProxyingPolicy": {"include": [], "exclude": []},
          "isMapLocalEnabled": true,
          "mapLocalRules": [],
          "isBlockListEnabled": true,
          "blockListRules": [],
          "isAllowListEnabled": true,
          "allowListRules": [],
          "isMapRemoteEnabled": true,
          "mapRemoteRules": [],
          "isProtobufEnabled": false,
          "protobufRules": []
        }
        """
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(legacy.utf8))
        XCTAssertTrue(file.isInletEnabled, "an absent switch means the tool is on")
        XCTAssertTrue(file.inletRules.isEmpty)
    }

    func testAnEntryDecodesWithEveryFieldMissingExceptItsID() throws {
        // The id is required; every other field defaults, so a partial payload produces a
        // coherent entry instead of throwing and losing the whole file.
        let partial = #"{"id":"0A0A0A0A-0000-0000-0000-00000000000A","upstreamHost":"x.test"}"#
        let rule = try JSONDecoder().decode(InletRule.self, from: Data(partial.utf8))
        XCTAssertEqual(rule.upstreamHost, "x.test")
        XCTAssertEqual(rule.localPort, 0, "an absent local port asks for a free one")
        XCTAssertEqual(rule.upstreamPort, 443)
        XCTAssertEqual(rule.upstreamScheme, "https")
        XCTAssertFalse(rule.keepsClientHost)
        XCTAssertTrue(rule.isEnabled)
        XCTAssertNil(rule.clientCertificatePath)
        XCTAssertNil(rule.clientKeyPath)
        XCTAssertFalse(rule.hasClientIdentity)

        let noID = #"{"upstreamHost":"x.test"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(InletRule.self, from: Data(noID.utf8)))
    }

    func testRoundTripPreservesEveryField() throws {
        let rule = InletRule(
            name: "staging",
            localPort: 10000,
            upstreamHost: "staging.example.test",
            upstreamPort: 8443,
            upstreamScheme: "https",
            keepsClientHost: true,
            clientCertificatePath: "/tmp/client.p12",
            clientKeyPath: nil
        )
        let data = try JSONEncoder().encode(rule)
        XCTAssertEqual(try JSONDecoder().decode(InletRule.self, from: data), rule)
        XCTAssertEqual(rule.clientIdentityName, "client.p12")
        XCTAssertTrue(rule.hasClientIdentity)
    }

    func testAClientIdentityPathIsTrimmedAndKeepsAMatchingKey() throws {
        let rule = InletRule(
            upstreamHost: "x.test",
            clientCertificatePath: "  /tmp/client.pem  ",
            clientKeyPath: "  /tmp/client-key.pem  "
        )
        XCTAssertEqual(rule.clientCertificatePath, "/tmp/client.pem")
        XCTAssertEqual(rule.clientKeyPath, "/tmp/client-key.pem")
    }

    // MARK: - Validation

    func testActionabilityNeedsAReachableUpstream() {
        XCTAssertTrue(InletRule(upstreamHost: "example.test", upstreamPort: 443).isActionable)
        XCTAssertFalse(InletRule(upstreamHost: "", upstreamPort: 443).isActionable, "no host, no dial")
        XCTAssertFalse(InletRule(upstreamHost: "example.test", upstreamPort: 0).isActionable)
        XCTAssertFalse(InletRule(upstreamHost: "example.test", upstreamPort: 70000).isActionable)
    }

    func testSchemeDecidesTLSAndPortDefaults() {
        XCTAssertTrue(InletRule(upstreamScheme: "https").usesTLS)
        XCTAssertFalse(InletRule(upstreamScheme: "http").usesTLS)
        XCTAssertEqual(InletRule(upstreamScheme: "HTTP").upstreamScheme, "http", "scheme is normalized")
        XCTAssertEqual(InletRule(upstreamScheme: "ftp").upstreamScheme, "https", "anything unknown is https")
        XCTAssertEqual(InletRule.defaultPort(forScheme: "http"), 80)
        XCTAssertEqual(InletRule.defaultPort(forScheme: "https"), 443)
    }

    func testUpstreamDescriptionElidesTheDefaultPort() {
        XCTAssertEqual(
            InletRule(upstreamHost: "example.test", upstreamPort: 443, upstreamScheme: "https").upstreamDescription,
            "https://example.test"
        )
        XCTAssertEqual(
            InletRule(upstreamHost: "example.test", upstreamPort: 8443, upstreamScheme: "https").upstreamDescription,
            "https://example.test:8443"
        )
    }

    // MARK: - Port conflicts

    func testAConflictIsOnlyAnotherEnabledFixedPort() {
        let first = InletRule(name: "a", localPort: 10000, upstreamHost: "a.test")
        let automatic = InletRule(name: "c", localPort: 0, upstreamHost: "c.test")
        let disabled = InletRule(name: "d", isEnabled: false, localPort: 10000, upstreamHost: "d.test")

        XCTAssertEqual(InletMatcher.conflict(port: 10000, in: [first], excluding: nil)?.id, first.id)
        XCTAssertNil(
            InletMatcher.conflict(port: 10000, in: [first], excluding: first.id),
            "a rule does not conflict with itself"
        )
        XCTAssertNil(InletMatcher.conflict(port: 0, in: [automatic], excluding: nil), "automatic ports never conflict")
        XCTAssertNil(
            InletMatcher.conflict(port: 10000, in: [disabled], excluding: nil),
            "a disabled entry holds no port"
        )
    }

    func testFixingDuplicatesKeepsTheFirstClaimAndReleasesTheRest() {
        let first = InletRule(name: "a", localPort: 10000, upstreamHost: "a.test")
        let duplicate = InletRule(name: "b", localPort: 10000, upstreamHost: "b.test")
        let other = InletRule(name: "c", localPort: 10001, upstreamHost: "c.test")

        let fixed = InletMatcher.fixPortConflicts(in: [first, duplicate, other])
        XCTAssertEqual(fixed[0].localPort, 10000)
        XCTAssertEqual(fixed[1].localPort, 0, "the later duplicate is moved to automatic")
        XCTAssertEqual(fixed[2].localPort, 10001)
    }

    // MARK: - Persistence

    func testEntriesSurviveTheRuleFileRoundTrip() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("inlet-rule-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        var file = RuleFile()
        file.inletRules = [InletRule(name: "one", localPort: 10000, upstreamHost: "one.test")]
        file.isInletEnabled = false
        try file.write(to: scratch)

        let loaded = RuleFile.load(from: scratch)
        XCTAssertEqual(loaded.inletRules, file.inletRules)
        XCTAssertFalse(loaded.isInletEnabled)
    }

    @MainActor
    func testTheStoreExposesTheEffectiveEntriesOnlyWhileTheToolIsOn() {
        let store = RuleStore()
        let rule = InletRule(name: "one", localPort: 10000, upstreamHost: "one.test")
        store.addInletRule(rule)
        XCTAssertEqual(store.effectiveInletRules.map(\.id), [rule.id])

        store.isInletEnabled = false
        XCTAssertTrue(store.effectiveInletRules.isEmpty, "the master switch empties what the engine serves")
    }
}
