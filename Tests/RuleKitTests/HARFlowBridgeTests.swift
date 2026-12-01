import XCTest
import FlowKit
@testable import RuleKit

final class HARFlowBridgeTests: XCTestCase {
    private let sample = """
    {
      "log": {
        "version": "1.2",
        "entries": [
          {
            "startedDateTime": "2024-05-01T10:00:00.000Z",
            "time": 42,
            "request": {
              "method": "POST",
              "url": "https://api.example.com/users?page=2",
              "httpVersion": "HTTP/1.1",
              "headers": [
                { "name": "Content-Type", "value": "application/json" },
                { "name": "X-Client", "value": "tests" }
              ],
              "postData": { "mimeType": "application/json", "text": "{\\"name\\":\\"ada\\"}" }
            },
            "response": {
              "status": 201,
              "statusText": "Created",
              "httpVersion": "HTTP/1.1",
              "headers": [ { "name": "Content-Type", "value": "application/json" } ],
              "content": { "mimeType": "application/json", "text": "{\\"id\\":1}" }
            }
          },
          {
            "startedDateTime": "2024-05-01T10:00:01.000Z",
            "time": 10,
            "request": {
              "method": "GET",
              "url": "https://api.example.com/logo.png",
              "headers": []
            },
            "response": {
              "status": 200,
              "headers": [ { "name": "Content-Type", "value": "image/png" } ],
              "content": { "mimeType": "image/png", "text": "iVBORw0K", "encoding": "base64" }
            }
          }
        ]
      }
    }
    """

    func testConvertsEveryEntryWithARequest() throws {
        let flows = try HARFlowBridge.flows(fromDocument: Data(sample.utf8))

        XCTAssertEqual(flows.count, 2)
        XCTAssertEqual(flows[0].method, "POST")
        XCTAssertEqual(flows[1].method, "GET")
    }

    func testMapsURLIntoRequestFields() throws {
        let flow = try XCTUnwrap(try HARFlowBridge.flows(fromDocument: Data(sample.utf8)).first)

        XCTAssertEqual(flow.request.scheme, "https")
        XCTAssertEqual(flow.request.host, "api.example.com")
        XCTAssertEqual(flow.request.port, 443)
        XCTAssertEqual(flow.request.path, "/users?page=2")
        XCTAssertEqual(flow.url, "https://api.example.com/users?page=2")
    }

    func testMapsHeadersAndBodies() throws {
        let flow = try XCTUnwrap(try HARFlowBridge.flows(fromDocument: Data(sample.utf8)).first)

        XCTAssertEqual(flow.request.headers["X-Client"], "tests")
        XCTAssertEqual(flow.request.body, Data("{\"name\":\"ada\"}".utf8))
        XCTAssertEqual(flow.response?.statusCode, 201)
        XCTAssertEqual(flow.response?.headers["Content-Type"], "application/json")
        XCTAssertEqual(flow.response?.body, Data("{\"id\":1}".utf8))
    }

    func testDecodesBase64ResponseBodies() throws {
        let flows = try HARFlowBridge.flows(fromDocument: Data(sample.utf8))
        let image = try XCTUnwrap(flows.last?.response)

        XCTAssertEqual(image.body, Data(base64Encoded: "iVBORw0K"))
        XCTAssertEqual(image.contentType?.essence, "image/png")
    }

    func testLabelNamesMethodURLAndStatus() throws {
        let entry = try XCTUnwrap(HARImporter.parse(Data(sample.utf8)).first)
        XCTAssertEqual(HARFlowBridge.label(for: entry), "POST https://api.example.com/users?page=2 · 201")
    }

    func testConvertedFlowDiffsAgainstItselfAsIdentical() throws {
        let flow = try XCTUnwrap(try HARFlowBridge.flows(fromDocument: Data(sample.utf8)).first)

        let diff = FlowDiffEngine.compare(flow, flow)

        XCTAssertTrue(diff.isIdentical)
        XCTAssertEqual(diff.request.body, .identical)
        XCTAssertEqual(diff.response?.body, .identical)
    }

    func testSkippedEntryWithoutARequest() {
        let entry = HAREntry(request: nil, response: nil)
        XCTAssertNil(HARFlowBridge.flow(from: entry))
        XCTAssertTrue(HARFlowBridge.flows(from: [entry]).isEmpty)
    }
}
