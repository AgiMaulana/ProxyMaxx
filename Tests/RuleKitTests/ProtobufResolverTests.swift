import XCTest
@testable import FlowKit
import RuleKit

/// End-to-end over the artifacts a user actually has: an imported `.desc`, a rule that
/// names its message type, and the body bytes a client sends.
final class ProtobufResolverTests: XCTestCase {
    private static let descriptorBase64 = """
    Ct8BCgp1c2VyLnByb3RvEgRkZW1vIqMBCgRVc2VyEgoKAmlkGAEgASgFEgwKBG5hbWUYAiABKAkSDAoEdGFncxgDIAMoCRIOCgZhY3RpdmUYBCABKAgSGAoEcm9sZRgFIAEoDjIKLmRlbW8uUm9sZRIjCgdhZGRyZXNzGAYgASgLMhIuZGVtby5Vc2VyLkFkZHJlc3MaJAoHQWRkcmVzcxIMCgRjaXR5GAEgASgJEgsKA3ppcBgCIAEoCSodCgRSb2xlEgkKBUFETUlOEAASCgoGTUVNQkVSEAFiBnByb3RvMw==
    """

    private var storeDirectory: URL!
    private var store: ProtobufSchemaStore!

    override func setUpWithError() throws {
        storeDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pb-\(UUID().uuidString)", isDirectory: true)
        store = ProtobufSchemaStore(directory: storeDirectory)
        let descriptor = try XCTUnwrap(Data(base64Encoded: Self.descriptorBase64))
        // Import through the store's own path, so the test exercises parsing and storage.
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("user-\(UUID().uuidString).desc")
        try descriptor.write(to: temp)
        try store.importSchema(at: temp)
        try? FileManager.default.removeItem(at: temp)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: storeDirectory)
    }

    private func makeFlow(url: String, contentType: String) -> Flow {
        let request = HTTPRequest(
            method: "POST",
            scheme: "http",
            host: "127.0.0.1",
            port: 9193,
            path: "/v1/users",
            headers: HTTPHeaders([.init(name: "Content-Type", value: contentType)]),
            body: Data([0x08, 0x01])
        )
        return Flow(request: request, response: nil)
    }

    func testRuleResolvesSchemaAndNamedFieldsRender() throws {
        let rule = ProtobufRule(url: "127.0.0.1:9193/*", requestMessageType: "demo.User")
        let resolver = ProtobufResolver(rules: [rule], store: store)
        let flow = makeFlow(url: "http://127.0.0.1:9193/v1/users", contentType: "application/octet-stream")
        let context = try XCTUnwrap(resolver.context(for: flow, isRequest: true))
        XCTAssertEqual(context.messageType, "demo.User")

        let text = BodyFormatting.rendered(
            data: Data([0x08, 0x01, 0x12, 0x03, 0x41, 0x6e, 0x6e]),
            contentType: MIMEType(rawValue: "application/protobuf"),
            mode: .pretty,
            limit: 1 << 20,
            protobuf: context
        )
        XCTAssertEqual(text, "id: 1\nname: \"Ann\"")
    }

    func testContentTypeMessageTypeResolvesWithoutARule() throws {
        let resolver = ProtobufResolver(rules: [], store: store)
        let flow = makeFlow(
            url: "http://127.0.0.1:9193/v1/users",
            contentType: "application/grpc+proto; messageType=demo.User"
        )
        XCTAssertEqual(resolver.declaredMessageType(for: flow, isRequest: true), "demo.User")
        XCTAssertNotNil(resolver.context(for: flow, isRequest: true))
    }

    func testMissingSchemaIsReportedNotSilent() throws {
        let rule = ProtobufRule(url: "127.0.0.1:9193/*", requestMessageType: "demo.NotImported")
        let resolver = ProtobufResolver(rules: [rule], store: store)
        let flow = makeFlow(url: "http://127.0.0.1:9193/v1/users", contentType: "application/protobuf")
        XCTAssertNil(resolver.context(for: flow, isRequest: true))
        XCTAssertEqual(resolver.declaredMessageType(for: flow, isRequest: true), "demo.NotImported")
        XCTAssertTrue(resolver.isSchemaMissing(for: flow, isRequest: true))
    }

    func testGRPCBodyUsesTheSchema() throws {
        let rule = ProtobufRule(url: "127.0.0.1:9193/*", requestMessageType: "demo.User")
        let context = try XCTUnwrap(
            ProtobufResolver(rules: [rule], store: store)
                .context(for: makeFlow(url: "http://127.0.0.1:9193/v1/users", contentType: "application/grpc"),
                         isRequest: true)
        )
        // gRPC frame carrying {id: 150}
        let frame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x96, 0x01])
        let text = BodyFormatting.rendered(
            data: frame,
            contentType: MIMEType(rawValue: "application/grpc"),
            mode: .pretty,
            limit: 1 << 20,
            protobuf: context
        )
        XCTAssertEqual(text, "message 1\nid: 150")
    }

    func testRuleDefaultsDecodeIntoAnOlderRuleFile() throws {
        // A rules.json written before Protobuf existed: only the older keys.
        let json = """
        {"isSSLProxyingEnabled":true,"sslProxyingPolicy":{"include":[],"exclude":[]},
         "isMapLocalEnabled":true,"mapLocalRules":[]}
        """
        let file = try JSONDecoder().decode(RuleFile.self, from: Data(json.utf8))
        XCTAssertFalse(file.isProtobufEnabled)
        XCTAssertTrue(file.protobufRules.isEmpty)
    }
}
