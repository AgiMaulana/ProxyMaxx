import XCTest
@testable import RuleKit

final class InletImporterTests: XCTestCase {
    func testImportsNestedProxymanReverseProxySettings() throws {
        let json = #"""
        {"reverseProxy":{"rules":[
          {"name":"API","localPort":8080,"remoteHost":"api.example.test",
           "remotePort":443,"preserveHostInHeader":true,"isForceUsingSSL":false},
          {"localPort":8081,"remoteHost":"dev.example.test","remotePort":8443,
           "preserveHostInHeader":false,"isForceUsingSSL":true}
        ]}}
        """#

        let rules = try InletImporter.parseProxyman(Data(json.utf8))

        XCTAssertEqual(rules.count, 2)
        XCTAssertEqual(rules[0].name, "API")
        XCTAssertEqual(rules[0].localPort, 8080)
        XCTAssertEqual(rules[0].upstreamHost, "api.example.test")
        XCTAssertEqual(rules[0].upstreamScheme, "https")
        XCTAssertTrue(rules[0].keepsClientHost)
        XCTAssertEqual(rules[1].upstreamScheme, "https")
        XCTAssertFalse(rules[1].keepsClientHost)
    }

    func testImportsCharlesReverseProxyXMLAndSSLFlag() throws {
        let xml = """
        <charles-export><toolConfiguration><configs><entry>
        <string>Reverse Proxies</string><reverseProxies><active>true</active>
        <reverseProxies>
          <reverseProxy><localPort>9000</localPort><host>plain.example.test</host>
            <port>80</port><ssl>false</ssl></reverseProxy>
          <reverseProxy><localPort>9001</localPort><host>secure.example.test</host>
            <port>8443</port><ssl>true</ssl></reverseProxy>
        </reverseProxies></reverseProxies></entry></configs></toolConfiguration></charles-export>
        """

        let rules = try InletImporter.parseCharles(Data(xml.utf8))

        XCTAssertEqual(rules.map(\.localPort), [9000, 9001])
        XCTAssertEqual(rules.map(\.upstreamHost), ["plain.example.test", "secure.example.test"])
        XCTAssertEqual(rules.map(\.upstreamScheme), ["http", "https"])
    }

    func testRejectsUnrecognizedProxymanJSONWithReason() {
        XCTAssertThrowsError(try InletImporter.parseProxyman(Data(#"{"unrelated":[]}"#.utf8))) { error in
            XCTAssertTrue(error.localizedDescription.contains("no entries"))
        }
    }

    func testPortConflictsBecomeAutomaticPorts() {
        let existing = [InletRule(localPort: 8080, upstreamHost: "existing.test")]
        let imported = [
            InletRule(localPort: 8080, upstreamHost: "same.test"),
            InletRule(localPort: 8081, upstreamHost: "new.test"),
            InletRule(localPort: 8081, upstreamHost: "duplicate.test")
        ]
        let resolved = InletImporter.resolvingPortConflicts(in: imported, against: existing)

        XCTAssertEqual(resolved.map(\.rule.localPort), [0, 8081, 0])
        XCTAssertEqual(resolved.map(\.portConflict), [true, false, true])
    }
}
