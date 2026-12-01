import XCTest
@testable import FlowKit

final class GraphQLFormattingTests: XCTestCase {
    private func data(_ text: String) -> Data { Data(text.utf8) }

    func testRequestShowsOperationVariablesAndDocument() {
        let body = data("""
        {"query":"mutation AddItem($id: ID!) { add(id: $id) { id } }","variables":{"id":"1"},"operationName":"AddItem"}
        """)
        let text = GraphQLFormatting.rendered(body, contentType: nil)
        XCTAssertNotNil(text)
        let lines = text?.components(separatedBy: "\n") ?? []
        XCTAssertEqual(lines.first, "operation: mutation AddItem")
        XCTAssertTrue(lines.contains("operationName: AddItem"))
        XCTAssertTrue(lines.contains("variables:"))
        XCTAssertTrue(text?.contains("\"id\" : \"1\"") == true || text?.contains("\"id\": \"1\"") == true)
        XCTAssertTrue(text?.hasSuffix("mutation AddItem($id: ID!) { add(id: $id) { id } }") == true)
    }

    func testShorthandQueryHasNoOperationName() {
        let text = GraphQLFormatting.rendered(data("{\"query\":\"{ hero { name } }\"}"), contentType: nil)
        XCTAssertEqual(text, "operation: query\nquery:\n{ hero { name } }")
    }

    func testCommentMentioningMutationIsNotTheOperation() {
        let body = data("{\"query\":\"# mutation decoy\\nquery Real { a }\"}")
        let text = GraphQLFormatting.rendered(body, contentType: nil)
        XCTAssertTrue(text?.hasPrefix("operation: query Real") == true)
    }

    func testStringLiteralBeforeTheOperationIsSkipped() {
        let body = data("{\"query\":\"query A { f(s: \\\"mutation B\\\") }\"}")
        let text = GraphQLFormatting.rendered(body, contentType: nil)
        XCTAssertTrue(text?.hasPrefix("operation: query A") == true)
    }

    func testBareDocumentWithGraphQLContentTypeIsRendered() {
        let type = MIMEType(rawValue: "application/graphql")!
        let text = GraphQLFormatting.rendered(data("mutation Go { a }"), contentType: type)
        XCTAssertEqual(text, "operation: mutation Go\nquery:\nmutation Go { a }")
    }

    func testBareDocumentWithoutTheHeaderIsIgnored() {
        XCTAssertNil(GraphQLFormatting.rendered(data("mutation Go { a }"), contentType: nil))
    }

    func testResponseBodyIsNotClaimed() {
        // A GraphQL response is ordinary JSON and must keep the existing pretty printer.
        let body = data("{\"data\":{\"hero\":{\"name\":\"R2\"}}}")
        XCTAssertNil(GraphQLFormatting.rendered(body, contentType: MIMEType(rawValue: "application/json")!))
    }

    func testEmptyOrNonJSONIsNil() {
        XCTAssertNil(GraphQLFormatting.rendered(Data(), contentType: nil))
        XCTAssertNil(GraphQLFormatting.rendered(data("not json"), contentType: nil))
        XCTAssertNil(GraphQLFormatting.rendered(data("{\"query\":\"\"}"), contentType: nil))
    }

    func testRendererPrefersTheGraphQLView() {
        let body = data("{\"query\":\"query Hero { hero { name } }\"}")
        let text = BodyFormatting.rendered(data: body, contentType: nil, mode: .pretty, limit: 1 << 20)
        XCTAssertTrue(text.hasPrefix("operation: query Hero"))
    }

    func testGRPCBodyIsDecodedFromTheRenderer() {
        let type = MIMEType(rawValue: "application/grpc")!
        let frame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x96, 0x01])
        let text = BodyFormatting.rendered(data: frame, contentType: type, mode: .pretty, limit: 1 << 20)
        XCTAssertEqual(text, "message 1\n1: 150")
    }

    func testRawModeStillShowsBytes() {
        let type = MIMEType(rawValue: "application/grpc")!
        let frame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x96, 0x01])
        let text = BodyFormatting.rendered(data: frame, contentType: type, mode: .raw, limit: 1 << 20)
        XCTAssertFalse(text.contains("message 1"))
    }

    func testProtobufAndGRPCAreTextForTheDiff() {
        XCTAssertTrue(MIMEType(rawValue: "application/grpc")!.isText)
        XCTAssertTrue(MIMEType(rawValue: "application/grpc+proto")!.isText)
        XCTAssertTrue(MIMEType(rawValue: "application/protobuf")!.isText)
        XCTAssertTrue(MIMEType(rawValue: "application/grpc-web+proto")!.isGRPC)
        XCTAssertTrue(MIMEType(rawValue: "application/grpc-web+proto")!.isGRPCWeb)
        XCTAssertFalse(MIMEType(rawValue: "application/grpc")!.isGRPCWeb)
        XCTAssertTrue(MIMEType(rawValue: "application/graphql")!.isGraphQL)
    }
}
