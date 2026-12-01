import XCTest
@testable import FlowKit

final class ProtobufSchemaTests: XCTestCase {
    /// Serialized `FileDescriptorSet` for:
    ///
    ///     package demo;
    ///     enum Role { ADMIN = 0; MEMBER = 1; }
    ///     message User {
    ///       int32 id = 1; string name = 2; repeated string tags = 3;
    ///       bool active = 4; Role role = 5; Address address = 6;
    ///       message Address { string city = 1; string zip = 2; }
    ///     }
    ///
    /// Produced once with `descriptor_pb2` and committed, so the suite needs no protoc.
    static let descriptorSetBase64 = """
    Ct8BCgp1c2VyLnByb3RvEgRkZW1vIqMBCgRVc2VyEgoKAmlkGAEgASgFEgwKBG5hbWUYAiABKAkSDAoEdGFncxgDIAMoCRIOCgZhY3RpdmUYBCABKAgSGAoEcm9sZRgFIAEoDjIKLmRlbW8uUm9sZRIjCgdhZGRyZXNzGAYgASgLMhIuZGVtby5Vc2VyLkFkZHJlc3MaJAoHQWRkcmVzcxIMCgRjaXR5GAEgASgJEgsKA3ppcBgCIAEoCSodCgRSb2xlEgkKBUFETUlOEAASCgoGTUVNQkVSEAFiBnByb3RvMw==
    """

    private func makeSchema() throws -> ProtobufSchema {
        let data = try XCTUnwrap(Data(base64Encoded: Self.descriptorSetBase64))
        return try XCTUnwrap(ProtobufSchema(descriptorSet: data))
    }

    func testParsesMessageAndEnumNames() throws {
        let schema = try makeSchema()
        XCTAssertEqual(schema.messageTypeNames, ["demo.User", "demo.User.Address"])
        let user = try XCTUnwrap(schema.message(named: "demo.User"))
        XCTAssertEqual(user.fieldsByNumber[2]?.name, "name")
        XCTAssertEqual(user.fieldsByNumber[5]?.kind, .enumeration("demo.Role"))
        XCTAssertEqual(user.fieldsByNumber[6]?.kind, .message("demo.User.Address"))
        XCTAssertTrue(user.fieldsByNumber[3]?.isRepeated == true)
        XCTAssertEqual(schema.enumeration(named: "demo.Role")?.namesByNumber[1], "MEMBER")
    }

    func testShortNameResolvesWhenUnambiguous() throws {
        let schema = try makeSchema()
        XCTAssertEqual(schema.message(named: "User")?.name, "demo.User")
    }

    func testNonDescriptorBytesAreRejected() {
        XCTAssertNil(ProtobufSchema(descriptorSet: Data("hello".utf8)))
        XCTAssertNil(ProtobufSchema(descriptorSet: Data()))
    }

    func testNamedFieldsRender() throws {
        let schema = try makeSchema()
        // id=1 (08 01), name="Ann" (12 03 41 6e 6e), active=true (20 01)
        let body = Data([0x08, 0x01, 0x12, 0x03, 0x41, 0x6e, 0x6e, 0x20, 0x01])
        let text = ProtobufDecoding.rendered(
            body,
            messageType: "demo.User",
            schema: schema,
            isDelimited: false
        )
        XCTAssertEqual(text, "id: 1\nname: \"Ann\"\nactive: true")
    }

    func testNestedMessageAndEnumRender() throws {
        let schema = try makeSchema()
        // role=MEMBER (28 01), address { city:"Oslo" } (32 06 0a 04 4f 73 6c 6f)
        let body = Data([0x28, 0x01, 0x32, 0x06, 0x0a, 0x04, 0x4f, 0x73, 0x6c, 0x6f])
        let text = ProtobufDecoding.rendered(
            body,
            messageType: "User",
            schema: schema,
            isDelimited: false
        )
        XCTAssertEqual(text, "role: MEMBER (1)\naddress {\n  city: \"Oslo\"\n}")
    }

    func testUnknownFieldFallsBackToItsNumber() throws {
        let schema = try makeSchema()
        // field 9, varint 7 — not in the schema
        let body = Data([0x48, 0x07])
        let text = ProtobufDecoding.rendered(
            body,
            messageType: "demo.User",
            schema: schema,
            isDelimited: false
        )
        XCTAssertEqual(text, "9: 7")
    }

    func testPackedRepeatedStringsAreNotMisreadAsPacked() throws {
        let schema = try makeSchema()
        // tags repeated string: 1a 03 "a", 1a 03 "b" — length-delimited, never packed
        let body = Data([0x1a, 0x01, 0x61, 0x1a, 0x01, 0x62])
        let text = ProtobufDecoding.rendered(
            body,
            messageType: "demo.User",
            schema: schema,
            isDelimited: false
        )
        XCTAssertEqual(text, "tags: \"a\"\ntags: \"b\"")
    }

    func testDelimitedStreamRendersEveryMessage() throws {
        let schema = try makeSchema()
        // two length-delimited messages: {id:1}, {id:2}
        let body = Data([0x02, 0x08, 0x01, 0x02, 0x08, 0x02])
        let text = ProtobufDecoding.rendered(
            body,
            messageType: "demo.User",
            schema: schema,
            isDelimited: true
        )
        XCTAssertEqual(text, "id: 1\n\nid: 2")
    }

    func testGRPCBodyRendersWithNames() throws {
        let schema = try makeSchema()
        let frame = Data([0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x96, 0x01])
        let text = ProtobufDecoding.renderedGRPC(frame, messageType: "demo.User", schema: schema)
        XCTAssertEqual(text, "message 1\nid: 150")
    }

    func testUnknownMessageTypeRendersNothing() throws {
        let schema = try makeSchema()
        XCTAssertNil(ProtobufDecoding.rendered(
            Data([0x08, 0x01]),
            messageType: "demo.Missing",
            schema: schema,
            isDelimited: false
        ))
    }
}
