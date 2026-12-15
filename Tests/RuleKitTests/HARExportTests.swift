import XCTest
import Foundation
import FlowKit
@testable import RuleKit

final class HARExportTests: XCTestCase {
    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("HARExportTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporary)
    }

    // MARK: - Fixtures

    private func flow(
        method: String = "GET",
        scheme: String = "https",
        host: String = "api.example.test",
        port: Int = 443,
        path: String = "/v1/users?page=2",
        requestHeaders: HTTPHeaders = HTTPHeaders([Header(name: "Accept", value: "application/json")]),
        requestBody: Data = Data(),
        status: Int? = 200,
        responseHeaders: HTTPHeaders = HTTPHeaders([
            Header(name: "Content-Type", value: "application/json; charset=utf-8"),
        ]),
        responseBody: Data = Data(#"{"users":[1,2]}"#.utf8),
        error: String? = nil
    ) -> Flow {
        let request = HTTPRequest(
            method: method,
            scheme: scheme,
            host: host,
            port: port,
            path: path,
            headers: requestHeaders,
            body: requestBody
        )
        let response = status.map {
            HTTPResponse(statusCode: $0, headers: responseHeaders, body: responseBody)
        }
        return Flow(request: request, response: response, error: error)
    }

    // MARK: - Document shape

    func testDocumentNamesCreatorAndVersion() {
        let document = HARExporter.document(for: [flow()], creatorVersion: "1.2.3")
        XCTAssertEqual(document.log?.version, "1.2")
        XCTAssertEqual(document.log?.creator?.name, "ProxyMaxx")
        XCTAssertEqual(document.log?.creator?.version, "1.2.3")
        XCTAssertEqual(document.log?.entries?.count, 1)
    }

    func testOpenAndFailedFlowsAreHandled() {
        let pending = Flow(request: HTTPRequest(method: "GET", scheme: "http", host: "a.test", port: 80, path: "/open"))
        let failed = flow(status: nil, error: "connection reset")

        let entries = HARExporter.document(for: [pending, failed]).log?.entries ?? []
        XCTAssertEqual(entries.count, 1, "a flow with no response and no error is still open and skipped")
        XCTAssertNil(entries.first?.response)
        XCTAssertEqual(entries.first?.comment, "error: connection reset")
    }

    // MARK: - Request

    func testRequestCarriesURLHeadersQueryAndVersion() throws {
        let entry = HARExporter.entry(for: flow())
        let request = try XCTUnwrap(entry.request)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url, "https://api.example.test/v1/users?page=2")
        XCTAssertEqual(request.httpVersion, "HTTP/1.1")
        XCTAssertEqual(request.headers?.first?.name, "Accept")
        XCTAssertEqual(request.queryString, [HARNameValue(name: "page", value: "2")])
        XCTAssertFalse(entry.startedDateTime?.isEmpty ?? true)
    }

    func testRequestWithoutQueryOmitsQueryString() throws {
        let entry = HARExporter.entry(for: flow(path: "/v1/users"))
        XCTAssertNil(try XCTUnwrap(entry.request).queryString)
    }

    func testFormBodyBecomesPostDataWithParameters() throws {
        let entry = HARExporter.entry(for: flow(
            method: "POST",
            path: "/login",
            requestHeaders: HTTPHeaders([Header(name: "Content-Type", value: "application/x-www-form-urlencoded")]),
            requestBody: Data("user=ada&role=admin".utf8)
        ))
        let postData = try XCTUnwrap(entry.request?.postData)
        XCTAssertEqual(postData.mimeType, "application/x-www-form-urlencoded")
        XCTAssertEqual(postData.text, "user=ada&role=admin")
        XCTAssertEqual(postData.params, [
            HARNameValue(name: "user", value: "ada"),
            HARNameValue(name: "role", value: "admin"),
        ])
    }

    func testNoBodyOmitsPostData() {
        XCTAssertNil(HARExporter.entry(for: flow()).request?.postData)
    }

    // MARK: - Response

    func testResponseCarriesStatusContentAndFramingSizes() throws {
        let entry = HARExporter.entry(for: flow())
        let response = try XCTUnwrap(entry.response)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.statusText, "OK")
        XCTAssertEqual(response.content?.mimeType, "application/json")
        XCTAssertEqual(response.content?.text, #"{"users":[1,2]}"#)
        XCTAssertNil(response.content?.encoding)
        XCTAssertEqual(response.content?.size, Data(#"{"users":[1,2]}"#.utf8).count)
        XCTAssertEqual(response.bodySize, Data(#"{"users":[1,2]}"#.utf8).count)
        XCTAssertGreaterThan(response.headersSize ?? -1, 0)
    }

    func testBinaryBodyIsBase64Encoded() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE])
        let entry = HARExporter.entry(for: flow(
            path: "/logo.png",
            responseHeaders: HTTPHeaders([Header(name: "Content-Type", value: "image/png")]),
            responseBody: png
        ))
        let content = try XCTUnwrap(entry.response?.content)
        XCTAssertEqual(content.encoding, "base64")
        XCTAssertEqual(HARImporter.bodyData(for: content), png, "base64 text decodes back to the original bytes")
    }

    func testRedirectURLComesFromLocationHeader() throws {
        let entry = HARExporter.entry(for: flow(
            status: 302,
            responseHeaders: HTTPHeaders([Header(name: "Location", value: "/v1/users")]),
            responseBody: Data()
        ))
        XCTAssertEqual(try XCTUnwrap(entry.response).redirectURL, "/v1/users")
    }

    // MARK: - Framing and compression

    /// A real gzip member of a repetitive JSON document: 164 wire bytes that
    /// decode to 1361, so the compression saving is a real number to assert on.
    private var gzipBody: Data {
        Data(base64Encoded: "H4sIAF14DmsC/4XTOwrCYBRE4b3cOoJ3xme2IhY/5BYBI6LRJmTvFtZy+lN9zCwxzjW9or8sMQ7Rb7u4t6mij2c9qs01bD7t9q5Yu1+QFIgCU7CjYE/BgYIjBScKzgjFlGiZiJmomciZ6JkImiiaSJpoKjQV7xNNhaZCU6Gp0FRoKjQVmhpNjabm06Op0dRoajQ1mhpN/d/0un4BEY2WD1EFAAA=")!
    }

    private var decodedText: Data {
        Data((#"{"items":["# + (0..<40).map { #"{"id":\#($0),"name":"repeated-value"}"# }.joined(separator: ",") + "]}").utf8)
    }

    func testEncodedResponseIsExportedDecodedWithoutFramingHeaders() throws {
        // The import path writes decoded bytes and drops `Content-Encoding`, so the
        // export has to match or a round trip would double-encode.
        let response = HTTPResponse(
            statusCode: 200,
            headers: HTTPHeaders([
                Header(name: "Content-Type", value: "application/json"),
                Header(name: "Content-Encoding", value: "gzip"),
                Header(name: "Transfer-Encoding", value: "chunked"),
                Header(name: "Content-Length", value: "\(gzipBody.count)"),
            ]),
            body: gzipBody
        )
        let flow = Flow(request: HTTPRequest(method: "GET", scheme: "https", host: "a.test", port: 443, path: "/"), response: response)
        let entry = HARExporter.entry(for: flow)
        let names = (entry.response?.headers ?? []).compactMap(\.name)

        XCTAssertFalse(names.contains("Content-Encoding"), "names=\(names)")
        XCTAssertFalse(names.contains("Transfer-Encoding"), "names=\(names)")
        XCTAssertFalse(names.contains("Content-Length"), "names=\(names)")
        XCTAssertTrue(names.contains("Content-Type"))

        let content = try XCTUnwrap(entry.response?.content)
        XCTAssertEqual(content.text, String(decoding: decodedText, as: UTF8.self))
        XCTAssertEqual(content.size, decodedText.count, "size is the decoded body")
        XCTAssertEqual(content.compression, decodedText.count - gzipBody.count, "compression is what gzip saved")
        XCTAssertEqual(entry.response?.bodySize, gzipBody.count, "bodySize is the on-wire body")
        XCTAssertEqual(HARImporter.bodyData(for: content), decodedText)
    }

    func testUndecodableEncodingKeepsFramingHeaders() throws {
        // Bytes that claiming `gzip` cannot be inflated from stay on the wire, so the
        // headers describing them are still true and must be preserved.
        let wire = Data([0x1F, 0x8B, 0x08, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        let response = HTTPResponse(
            statusCode: 200,
            headers: HTTPHeaders([
                Header(name: "Content-Type", value: "application/octet-stream"),
                Header(name: "Content-Encoding", value: "gzip"),
            ]),
            body: wire
        )
        let flow = Flow(request: HTTPRequest(method: "GET", scheme: "https", host: "a.test", port: 443, path: "/"), response: response)
        let entry = HARExporter.entry(for: flow)
        let names = (entry.response?.headers ?? []).compactMap(\.name)
        XCTAssertTrue(names.contains("Content-Encoding"), "names=\(names)")
        XCTAssertEqual(entry.response?.content?.encoding, "base64")
        XCTAssertEqual(HARImporter.bodyData(for: entry.response?.content), wire)
    }

    // MARK: - Timings

    func testTimingsUseNegativeOneForUnobservedPhases() throws {
        var timing = FlowTiming(start: Date(timeIntervalSince1970: 1_000))
        timing.dnsDone = Date(timeIntervalSince1970: 1_000.010)
        timing.connectDone = Date(timeIntervalSince1970: 1_000.030)
        timing.requestSent = Date(timeIntervalSince1970: 1_000.040)
        timing.responseStarted = Date(timeIntervalSince1970: 1_000.090)
        timing.end = Date(timeIntervalSince1970: 1_000.100)

        let flow = Flow(
            request: HTTPRequest(method: "GET", scheme: "http", host: "a.test", port: 80, path: "/"),
            response: HTTPResponse(statusCode: 200),
            timing: timing
        )
        let timings = try XCTUnwrap(HARExporter.entry(for: flow).timings)
        XCTAssertEqual(timings.blocked, -1)
        XCTAssertEqual(timings.dns, 10)
        XCTAssertEqual(timings.connect, 20)
        XCTAssertEqual(timings.send, 10)
        XCTAssertEqual(timings.wait, 50)
        XCTAssertEqual(timings.receive, 10)
        XCTAssertEqual(timings.ssl, -1, "no TLS handshake recorded on a plain HTTP flow")
    }

    // MARK: - Markers

    func testTruncationAndLocalMappingAreRecordedInComment() throws {
        var flow = flow()
        flow.requestBodyTruncated = true
        flow.localMapSource = "/tmp/mock.json"

        let comment = try XCTUnwrap(HARExporter.entry(for: flow).comment)
        XCTAssertTrue(comment.contains("request body truncated"), comment)
        XCTAssertTrue(comment.contains("/tmp/mock.json"), comment)
    }

    // MARK: - WebSocket

    func testWebSocketFramesUseDevToolsShape() throws {
        var flow = flow(status: 101, responseBody: Data())
        flow.webSocketMessages = [
            WebSocketMessage(timestamp: Date(timeIntervalSince1970: 10), direction: .clientToServer, opcode: "text", isFinal: true, payload: Data("hi".utf8)),
            WebSocketMessage(timestamp: Date(timeIntervalSince1970: 11), direction: .serverToClient, opcode: "binary", isFinal: true, payload: Data([0xFF])),
        ]
        let frames = try XCTUnwrap(HARExporter.entry(for: flow).webSocketMessages)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].type, "send")
        XCTAssertEqual(frames[0].opcode, 0x1)
        XCTAssertEqual(frames[0].data, "hi")
        XCTAssertEqual(frames[1].type, "receive")
        XCTAssertEqual(frames[1].opcode, 0x2)
    }

    /// A pushed frame keeps its injected marker through export and re-import, so a
    /// re-opened archive never claims the origin sent it.
    func testInjectedFrameMarkerSurvivesExportAndImport() throws {
        var flow = flow(status: 101, responseBody: Data())
        flow.webSocketMessages = [
            WebSocketMessage(
                timestamp: Date(timeIntervalSince1970: 10),
                direction: .serverToClient,
                opcode: "text",
                isFinal: true,
                payload: Data("pushed".utf8),
                isInjected: true
            ),
        ]
        let data = try HARExporter.data(for: [flow])
        let entries = try HARImporter.parse(data)
        let frames = try XCTUnwrap(entries.first?.webSocketMessages)
        XCTAssertEqual(frames.first?.injected, true)
    }

    // MARK: - Round trip

    func testExportReadsBackThroughImporter() throws {
        let flows = [flow(), flow(method: "POST", path: "/v1/things", requestBody: Data("{}".utf8))]
        let data = try HARExporter.data(for: flows)
        let entries = try HARImporter.parse(data)

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].request?.url, "https://api.example.test/v1/users?page=2")
        XCTAssertTrue(HARImporter.hasBody(entries[0]))
        XCTAssertEqual(HARImporter.bodyData(for: entries[1].response?.content), Data(#"{"users":[1,2]}"#.utf8))

        let rule = try XCTUnwrap(HARImporter.makeRule(for: entries[0], responseFileURL: temporary.appendingPathComponent("r.json")))
        XCTAssertEqual(rule.name, "/v1/users")
        XCTAssertTrue(rule.includePath)
    }

    func testDataIsPrettyAndByteStable() throws {
        let flows = [flow()]
        let first = try HARExporter.data(for: flows)
        let second = try HARExporter.data(for: flows)
        XCTAssertEqual(first, second)
        let text = try XCTUnwrap(String(data: first, encoding: .utf8))
        XCTAssertTrue(text.contains("\n  \"log\""), "pretty printed with sorted keys")
        XCTAssertFalse(text.contains("https:\\/\\/"), "slashes are not escaped")
    }

    func testWriteCreatesParentDirectory() throws {
        let url = temporary.appendingPathComponent("nested/deeper/capture.har")
        try HARExporter.write([flow()], to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try HARImporter.parse(Data(contentsOf: url)).count, 1)
    }
}
