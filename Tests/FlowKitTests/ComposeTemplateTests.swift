import XCTest
@testable import FlowKit

final class ComposeTemplateTests: XCTestCase {
    func testEveryTemplateProducesAValidRequest() {
        for template in ComposeTemplate.allCases {
            let request = template.request
            XCTAssertFalse(template.title.isEmpty)
            XCTAssertNotNil(
                request.makeRequest(),
                "\(template.rawValue) must produce a parseable request"
            )
        }
    }

    func testTemplatesCarryTheMethodAndBodyTheyAdvertise() {
        XCTAssertEqual(ComposeTemplate.getWithQuery.request.method, "GET")
        XCTAssertEqual(ComposeTemplate.head.request.method, "HEAD")
        XCTAssertEqual(ComposeTemplate.delete.request.method, "DELETE")

        let json = ComposeTemplate.postJSON.request
        XCTAssertEqual(json.method, "POST")
        XCTAssertEqual(json.headers.first { $0.name == "Content-Type" }?.value, "application/json")
        XCTAssertNotNil(json.makeRequest()?.body.first)

        let form = ComposeTemplate.postForm.request
        XCTAssertEqual(form.headers.first { $0.name == "Content-Type" }?.value,
                       "application/x-www-form-urlencoded")
    }

    func testTemplateTitlesAreDistinct() {
        let titles = ComposeTemplate.allCases.map(\.title)
        XCTAssertEqual(Set(titles).count, titles.count)
    }
}

final class ComposeHistoryTests: XCTestCase {
    func testSummaryReadsTheOutcome() {
        XCTAssertEqual(
            ComposeHistoryEntry(request: ComposeRequest(method: "POST", url: "https://x/y"), statusCode: 200)
                .summary,
            "200 · POST https://x/y"
        )
        XCTAssertEqual(
            ComposeHistoryEntry(request: ComposeRequest(method: "GET", url: "https://x/y"), error: "boom")
                .summary,
            "Failed · GET https://x/y"
        )
    }

    func testEntryRoundTripsThroughJSON() throws {
        let entry = ComposeHistoryEntry(
            request: ComposeRequest(name: "a", method: "PUT", url: "https://x", body: "b"),
            statusCode: 204
        )
        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(ComposeHistoryEntry.self, from: data)
        XCTAssertEqual(decoded.request, entry.request)
        XCTAssertEqual(decoded.statusCode, 204)
    }

    func testEntryMissingFieldsStillDecodes() throws {
        let json = #"{"request":{"url":"https://x","method":"GET"}}"#
        let entry = try JSONDecoder().decode(ComposeHistoryEntry.self, from: Data(json.utf8))
        XCTAssertEqual(entry.request.url, "https://x")
        XCTAssertNil(entry.statusCode)
        XCTAssertNil(entry.error)
    }
}

final class ComposeWebSocketURLTests: XCTestCase {
    func testBareHostDefaultsToSecureWebSocket() {
        XCTAssertEqual(
            ComposeWebSocketSession.webSocketURL(from: "example.com/socket")?.absoluteString,
            "wss://example.com/socket"
        )
    }

    func testExplicitSchemesAreKept() {
        XCTAssertEqual(
            ComposeWebSocketSession.webSocketURL(from: "ws://127.0.0.1:9001/echo")?.absoluteString,
            "ws://127.0.0.1:9001/echo"
        )
    }

    func testNonWebSocketInputIsRejected() {
        for text in ["", "http://example.com", "https://example.com", "ftp://x"] {
            XCTAssertNil(ComposeWebSocketSession.webSocketURL(from: text), "\(text) must be rejected")
        }
    }
}
