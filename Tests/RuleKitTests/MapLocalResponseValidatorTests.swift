import XCTest
@testable import RuleKit

final class MapLocalResponseValidatorTests: XCTestCase {
    func testValidJSONReportsValid() {
        XCTAssertEqual(MapLocalResponseValidator.validate(#"{"a":1,"b":[true,null]}"#), .valid)
        XCTAssertEqual(MapLocalResponseValidator.validate("  [1, 2, 3]  "), .valid)
    }

    func testInvalidJSONReportsFirstMistake() throws {
        let result = MapLocalResponseValidator.validate(#"{"a" 1}"#)
        let issue = try XCTUnwrap(result.issue)
        XCTAssertEqual(issue.utf16Offset, 5)
        XCTAssertEqual(issue.line, 1)
        XCTAssertEqual(issue.column, 6)
        XCTAssertGreaterThan(issue.utf16Length, 0)
        XCTAssertFalse(issue.message.isEmpty)
    }

    func testMultilineMistakeReportsLineAndColumn() throws {
        let result = MapLocalResponseValidator.validate("""
        {
          "a": 1
          "b": 2
        }
        """)
        let issue = try XCTUnwrap(result.issue)
        XCTAssertEqual(issue.line, 3)
        XCTAssertEqual(issue.column, 3)
    }

    func testHTTPMessageReportsPositionInWholeDocument() throws {
        let content = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"a\" 1}"
        let result = MapLocalResponseValidator.validate(content)
        let issue = try XCTUnwrap(result.issue)
        XCTAssertEqual(issue.line, 4)
        XCTAssertEqual(issue.column, 6)
        XCTAssertEqual((content as NSString).substring(with: NSRange(location: issue.utf16Offset, length: 1)), "1")
    }

    func testNonASCIIOffsetsMapFromUTF8ToUTF16() throws {
        let content = #"{"é": 1, "b" 2}"#
        let result = MapLocalResponseValidator.validate(content)
        let issue = try XCTUnwrap(result.issue)
        XCTAssertEqual(issue.line, 1)
        XCTAssertEqual(issue.column, 14)
        XCTAssertEqual((content as NSString).substring(with: NSRange(location: issue.utf16Offset, length: 1)), "2")
    }

    func testNonJSONContentIsIgnored() {
        XCTAssertEqual(MapLocalResponseValidator.validate("<html><body>ok</body></html>"), .notJSON)
        XCTAssertEqual(MapLocalResponseValidator.validate("plain text body"), .notJSON)
        XCTAssertEqual(MapLocalResponseValidator.validate(""), .notJSON)
        XCTAssertEqual(MapLocalResponseValidator.validate("   \n\t "), .notJSON)
    }

    func testRawJSONWithBlankLineInsideStringIsNotSplitAsHTTP() {
        XCTAssertEqual(MapLocalResponseValidator.validate(#"{"text":"a\n\nb"}"#), .valid)
    }

    func testInvalidRawJSONWithBlankLineStaysOneDocument() throws {
        let result = MapLocalResponseValidator.validate("{\n\n\"a\" 1}")
        let issue = try XCTUnwrap(result.issue)
        XCTAssertEqual(issue.line, 3)
    }
}
