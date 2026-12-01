import XCTest
@testable import FlowKit

final class ComposeRequestTests: XCTestCase {
    // MARK: - URL decomposition

    func testURLIsSplitIntoItsParts() throws {
        let request = try XCTUnwrap(HTTPRequest(urlString: "https://api.example.com/users?page=2"))
        XCTAssertEqual(request.scheme, "https")
        XCTAssertEqual(request.host, "api.example.com")
        XCTAssertEqual(request.port, 443)
        XCTAssertEqual(request.path, "/users?page=2")
    }

    func testSchemeLessInputDefaultsToHTTPS() throws {
        let request = try XCTUnwrap(HTTPRequest(urlString: "  example.com/api  "))
        XCTAssertEqual(request.scheme, "https")
        XCTAssertEqual(request.host, "example.com")
        XCTAssertEqual(request.port, 443)
        XCTAssertEqual(request.path, "/api")
    }

    func testPlainHTTPKeepsPortEighty() throws {
        let request = try XCTUnwrap(HTTPRequest(urlString: "http://example.com"))
        XCTAssertEqual(request.scheme, "http")
        XCTAssertEqual(request.port, 80)
        XCTAssertEqual(request.path, "/")
    }

    func testExplicitPortIsKept() throws {
        let request = try XCTUnwrap(HTTPRequest(urlString: "http://localhost:8080/health"))
        XCTAssertEqual(request.port, 8080)
        XCTAssertEqual(request.path, "/health")
    }

    func testInvalidInputReturnsNil() {
        for text in ["", "   ", "ftp://example.com", "https://", "mailto:a@b.c", "https:///path"] {
            XCTAssertNil(HTTPRequest(urlString: text), "\(text) must not parse")
        }
    }

    // MARK: - Draft → request

    func testHeadersFoldAndKeepDuplicates() throws {
        let draft = ComposeRequest(
            method: "post",
            url: "https://example.com",
            headers: [
                Header(name: "Accept", value: "application/json"),
                Header(name: "Accept", value: "text/plain"),
                Header(name: "  ", value: "ignored")
            ]
        )
        let request = try XCTUnwrap(draft.makeRequest())
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers.allValues(for: "accept"), ["application/json", "text/plain"])
        XCTAssertFalse(request.headers.contains(name: ""))
    }

    func testContentTypeIsAddedOnlyWhenABodyIsPresentAndUnset() throws {
        let withBody = try XCTUnwrap(
            ComposeRequest(method: "POST", url: "https://example.com", body: "{}").makeRequest()
        )
        XCTAssertEqual(withBody.headers["Content-Type"], "text/plain; charset=utf-8")
        XCTAssertEqual(withBody.body, Data("{}".utf8))

        let typed = try XCTUnwrap(
            ComposeRequest(
                method: "POST",
                url: "https://example.com",
                headers: [Header(name: "Content-Type", value: "application/json")],
                body: "{}"
            ).makeRequest()
        )
        XCTAssertEqual(typed.headers.allValues(for: "Content-Type"), ["application/json"])

        let empty = try XCTUnwrap(ComposeRequest(url: "https://example.com").makeRequest())
        XCTAssertFalse(empty.headers.contains(name: "Content-Type"))
        XCTAssertTrue(empty.body.isEmpty)
    }

    func testUnparseableDraftHasNoRequest() {
        XCTAssertNil(ComposeRequest(url: "not a url at all://").makeRequest())
    }

    func testDisplayNameFallsBackToMethodAndURL() {
        XCTAssertEqual(ComposeRequest(method: "GET", url: "https://x/y").displayName, "GET https://x/y")
        XCTAssertEqual(ComposeRequest(name: "  ", method: "GET", url: "https://x/y").displayName, "GET https://x/y")
        XCTAssertEqual(ComposeRequest(name: "Health", method: "GET", url: "https://x/y").displayName, "Health")
    }

    func testDraftSeededFromAFlowDropsHopByHopHeadersAndKeepsTheBody() {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "api.example.com")
        headers.add(name: "Connection", value: "keep-alive")
        headers.add(name: "Accept", value: "application/json")
        let flow = Flow(
            request: HTTPRequest(
                method: "POST",
                scheme: "http",
                host: "api.example.com",
                port: 80,
                path: "/v1/thing",
                headers: headers,
                body: Data(#"{"a":1}"#.utf8)
            )
        )

        let draft = ComposeRequest(flow: flow)

        XCTAssertEqual(draft.method, "POST")
        XCTAssertEqual(draft.url, "http://api.example.com/v1/thing")
        XCTAssertEqual(draft.headers.map(\.name), ["Host", "Accept"])
        XCTAssertEqual(draft.body, #"{"a":1}"#)
    }

    // MARK: - Decoding

    func testOlderFileMissingFieldsStillDecodes() throws {
        let json = #"{"id":"0A1B2C3D-0000-0000-0000-000000000000","url":"https://x","method":"GET"}"#
        let draft = try JSONDecoder().decode(ComposeRequest.self, from: Data(json.utf8))
        XCTAssertEqual(draft.url, "https://x")
        XCTAssertEqual(draft.name, "")
        XCTAssertEqual(draft.headers, [])
        XCTAssertFalse(draft.isBodyBase64)
    }
}
