import XCTest
@testable import RuleKit

final class MapLocalResponseFormattingTests: XCTestCase {
    func testPrettifiesObjectAndPreservesKeyOrder() {
        let result = MapLocalResponseFormatting.prettify(#"{"b":1,"a":2}"#)
        XCTAssertEqual(result, .formatted("""
        {
          "b": 1,
          "a": 2
        }
        """))
    }

    func testPrettifiesNestedArraysAndObjects() {
        let result = MapLocalResponseFormatting.prettify(#"{"items":[{"id":1},{"id":2}],"ok":true}"#)
        XCTAssertEqual(result, .formatted("""
        {
          "items": [
            {
              "id": 1
            },
            {
              "id": 2
            }
          ],
          "ok": true
        }
        """))
    }

    func testPreservesStringContentsAndEscapes() {
        let source = #"{"text":"a, b: {c} \"quoted\"","path":"/a/b"}"#
        let result = MapLocalResponseFormatting.prettify(source)
        guard case .formatted(let formatted) = result else {
            return XCTFail("expected formatted JSON, got \(result)")
        }
        XCTAssertTrue(formatted.contains(#""text": "a, b: {c} \"quoted\"""#))
        XCTAssertTrue(formatted.contains(#""path": "/a/b""#))
    }

    func testKeepsEmptyContainersCompact() {
        let result = MapLocalResponseFormatting.prettify(#"{"data":{},"items":[]}"#)
        XCTAssertEqual(result, .formatted("""
        {
          "data": {},
          "items": []
        }
        """))
    }

    func testPreservesNumberSpelling() {
        let result = MapLocalResponseFormatting.prettify(#"{"value":1.0,"exponent":1e3}"#)
        XCTAssertEqual(result, .formatted("""
        {
          "value": 1.0,
          "exponent": 1e3
        }
        """))
    }

    func testFormatsBodyInsideHTTPMessageAndKeepsHeaders() {
        let source = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"message\":\"success\"}"
        let result = MapLocalResponseFormatting.prettify(source)
        XCTAssertEqual(result, .formatted("""
        HTTP/1.1 200 OK\r
        Content-Type: application/json\r
        \r
        {
          "message": "success"
        }
        """))
    }

    func testAcceptsJSONFragment() {
        XCTAssertEqual(MapLocalResponseFormatting.prettify("42"), .formatted("42"))
    }

    func testRejectsInvalidJSON() {
        XCTAssertEqual(MapLocalResponseFormatting.prettify("not json"), .notJSON)
        XCTAssertEqual(
            MapLocalResponseFormatting.prettify("HTTP/1.1 200 OK\n\nnot json"),
            .notJSON
        )
    }

    func testWhitespaceOnlyIsEmpty() {
        XCTAssertEqual(MapLocalResponseFormatting.prettify("  \n\t "), .empty)
    }
}
