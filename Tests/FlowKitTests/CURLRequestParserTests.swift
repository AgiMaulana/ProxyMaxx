import XCTest
@testable import FlowKit

final class CURLRequestParserTests: XCTestCase {
    func testSimpleGet() throws {
        let request = try XCTUnwrap(CURLRequestParser.request(from: "curl https://api.example.com/users"))
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url, "https://api.example.com/users")
        XCTAssertTrue(request.headers.isEmpty)
        XCTAssertTrue(request.body.isEmpty)
    }

    func testExplicitMethodHeadersAndBody() throws {
        let command = """
        curl -X POST 'https://api.example.com/users' \\
          -H 'Content-Type: application/json' \\
          -H "Authorization: Bearer abc" \\
          -d '{"name":"a"}'
        """
        let request = try XCTUnwrap(CURLRequestParser.request(from: command))
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.url, "https://api.example.com/users")
        XCTAssertEqual(request.headers, [
            Header(name: "Content-Type", value: "application/json"),
            Header(name: "Authorization", value: "Bearer abc")
        ])
        XCTAssertEqual(request.body, #"{"name":"a"}"#)
    }

    func testDataImpliesPostAndLongFlagsWork() throws {
        let request = try XCTUnwrap(
            CURLRequestParser.request(from: "curl --data-raw hello https://example.com/x")
        )
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.body, "hello")
    }

    func testHeadFlagAndGetOverride() throws {
        let head = try XCTUnwrap(CURLRequestParser.request(from: "curl -I https://example.com"))
        XCTAssertEqual(head.method, "HEAD")

        let get = try XCTUnwrap(CURLRequestParser.request(from: "curl -G -d a=1 https://example.com"))
        XCTAssertEqual(get.method, "GET")
    }

    func testUrlCanComeFromTheUrlFlag() throws {
        let request = try XCTUnwrap(
            CURLRequestParser.request(from: "curl --url https://example.com/a -X DELETE")
        )
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.url, "https://example.com/a")
    }

    func testRejectsWhatIsNotACurlCommand() {
        for text in ["", "https://example.com", "wget https://x", "curl"] {
            XCTAssertNil(CURLRequestParser.request(from: text), "\(text) must not parse")
        }
    }

    func testTokenizeHonoursQuotesAndEscapes() {
        XCTAssertEqual(
            CURLRequestParser.tokenize(#"curl -H 'A: 1 2' -d "x y" https://e"#),
            ["curl", "-H", "A: 1 2", "-d", "x y", "https://e"]
        )
        XCTAssertEqual(CURLRequestParser.tokenize(#"curl a\ b"#), ["curl", "a b"])
        XCTAssertEqual(CURLRequestParser.tokenize("  curl   x  "), ["curl", "x"])
    }

    func testParsedRequestSendsThroughTheNormalPath() throws {
        let request = try XCTUnwrap(
            CURLRequestParser.request(from: "curl -X PUT https://example.com/thing -d hi")
        )
        let wire = try XCTUnwrap(request.makeRequest())
        XCTAssertEqual(wire.method, "PUT")
        XCTAssertEqual(wire.host, "example.com")
        XCTAssertEqual(wire.body, Data("hi".utf8))
    }
}
