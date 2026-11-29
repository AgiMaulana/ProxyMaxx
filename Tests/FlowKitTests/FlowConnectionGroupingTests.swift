import XCTest
@testable import FlowKit

/// The h2 connection identifier threaded into the capture model (#96): the field rides
/// every flow a decoded h2 connection emits, must stay additive in the session format,
/// and must narrow `FlowFilter` so the UI can drill into one tunnel's streams.
final class FlowConnectionGroupingTests: XCTestCase {
    private func makeFlow(connectionID: Int?) -> Flow {
        Flow(
            request: HTTPRequest(
                method: "GET",
                scheme: "https",
                host: "example.com",
                port: 443,
                path: "/a",
                httpVersion: connectionID == nil ? "HTTP/1.1" : "HTTP/2"
            ),
            connectionID: connectionID
        )
    }

    // MARK: - Session format

    /// A snapshot encoded before the field existed carries no `connectionID` key, and
    /// still loads: the identifier decodes as nil rather than failing the line.
    func testLegacySnapshotWithoutConnectionIDStillDecodes() throws {
        let flow = makeFlow(connectionID: nil)
        let legacyJSON = String(data: try JSONEncoder().encode(flow), encoding: .utf8)!
        XCTAssertFalse(legacyJSON.contains("connectionID"), "an untagged flow omits the field, as pre-#96 logs do")

        let decoded = try JSONDecoder().decode(Flow.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.connectionID)
    }

    /// A legacy line rewritten by hand — the exact shape a pre-#96 `session.ndjson` holds
    /// — decodes, pinning that the additive contract holds even against a fixture, not
    /// only against today's own encoder output.
    func testHandWrittenLegacyLineDecodes() throws {
        let legacy = """
        {"id":"11111111-1111-1111-1111-111111111111","request":{"method":"GET","scheme":"https","host":"example.com","port":443,"path":"/a","httpVersion":"HTTP/1.1","headers":{"entries":[]},"body":""},"timing":{"start":735840000},"isIntercepted":true,"source":"local","isPinned":false,"revision":0}
        """
        let flow = try JSONDecoder().decode(Flow.self, from: Data(legacy.utf8))
        XCTAssertNil(flow.connectionID)
        XCTAssertEqual(flow.host, "example.com")
    }

    /// The identifier round-trips through the session format: a tagged flow encodes the
    /// field and reads it back.
    func testConnectionIDRoundTripsThroughSnapshotEncoding() throws {
        let flow = makeFlow(connectionID: 7)
        let json = String(data: try JSONEncoder().encode(flow), encoding: .utf8)!
        XCTAssertTrue(json.contains("\"connectionID\":7"), "the additive field rides the encoded line")

        let decoded = try JSONDecoder().decode(Flow.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.connectionID, 7)
    }

    // MARK: - Filtering

    /// A connection scope keeps only that tunnel's streams; flows with no identifier —
    /// HTTP/1.1 traffic — sit outside every connection, which is what keeps h1 rows
    /// unaffected when an h2 connection is drilled into.
    func testConnectionScopeMatchesOnlyThatConnection() {
        let filter = FlowFilter(sidebarSelection: .connection(3))
        XCTAssertTrue(filter.matches(makeFlow(connectionID: 3)))
        XCTAssertFalse(filter.matches(makeFlow(connectionID: 4)))
        XCTAssertFalse(filter.matches(makeFlow(connectionID: nil)))
    }

    // MARK: - Sidebar counts

    /// The summary lists the connection numbers that have traffic, ascending, with per-
    /// connection counts; untagged flows contribute nothing.
    func testSummaryCountsConnections() {
        let flows = [
            makeFlow(connectionID: 5),
            makeFlow(connectionID: 5),
            makeFlow(connectionID: 2),
            makeFlow(connectionID: nil),
        ]
        let summary = FlowSummary(flows)
        XCTAssertEqual(summary.connections, [2, 5])
        XCTAssertEqual(summary.connectionCount(5), 2)
        XCTAssertEqual(summary.connectionCount(2), 1)
        XCTAssertEqual(summary.connectionCount(9), 0)
    }
}
