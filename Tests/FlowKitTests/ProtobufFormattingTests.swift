import XCTest
@testable import FlowKit

final class ProtobufFormattingTests: XCTestCase {
    private func bytes(_ values: [UInt8]) -> Data { Data(values) }

    func testVarintField() {
        // field 1, wire 0, value 150 -> `protoc --decode_raw`: 1: 150
        let text = ProtobufFormatting.rendered(bytes([0x08, 0x96, 0x01]), isGRPC: false)
        XCTAssertEqual(text, "1: 150")
    }

    func testStringFieldIsQuoted() {
        // field 2 (0x12), length 5, "hello"
        let text = ProtobufFormatting.rendered(
            bytes([0x12, 0x05] + Array("hello".utf8)),
            isGRPC: false
        )
        XCTAssertEqual(text, "2: \"hello\"")
    }

    func testNestedMessageIsABlock() {
        // field 2, length 4, inner: field 1 varint 1, field 2 varint 2 (0x08 0x01 0x10 0x02)
        let text = ProtobufFormatting.rendered(
            bytes([0x12, 0x04, 0x08, 0x01, 0x10, 0x02]),
            isGRPC: false
        )
        XCTAssertEqual(text, "2 {\n  1: 1\n  2: 2\n}")
    }

    func testFixedWidthFields() {
        // field 3 fixed32 = 0x1a2b3c4d, field 4 fixed64 = 1
        let fixed32 = bytes([0x1d, 0x1a, 0x2b, 0x3c, 0x4d])
        let fixed64 = bytes([0x21, 0, 0, 0, 0, 0, 0, 0, 1])
        let text = ProtobufFormatting.rendered(fixed32 + fixed64, isGRPC: false)
        XCTAssertEqual(text, "3: 439041101\n4: 1")
    }

    func testNonPrintableBytesRenderAsALength() {
        // field 2, length 2, bytes that are not UTF-8
        let text = ProtobufFormatting.rendered(bytes([0x12, 0x02, 0xff, 0xfe]), isGRPC: false)
        XCTAssertEqual(text, "2: <2 bytes>")
    }

    func testUnknownWireTypeGivesNil() {
        // field 1, wire 6 — undefined, so the walk must refuse the whole message
        XCTAssertNil(ProtobufFormatting.rendered(bytes([0x0e, 0x00]), isGRPC: false))
    }

    func testTruncatedLengthGivesNil() {
        // field 2 claims 9 bytes, only 2 present
        XCTAssertNil(ProtobufFormatting.rendered(bytes([0x12, 0x09, 0x01, 0x02]), isGRPC: false))
    }

    func testEmptyBodyGivesNil() {
        XCTAssertNil(ProtobufFormatting.rendered(Data(), isGRPC: false))
        XCTAssertNil(ProtobufFormatting.rendered(Data(), isGRPC: true))
    }

    func testGRPCFrameIsUnwrapped() {
        // flag 0, length 3, payload: field 1 varint 150
        let frame = bytes([0x00, 0x00, 0x00, 0x00, 0x03, 0x08, 0x96, 0x01])
        XCTAssertEqual(ProtobufFormatting.rendered(frame, isGRPC: true), "message 1\n1: 150")
    }

    func testGRPCStreamRendersEveryMessage() {
        let first = bytes([0x00, 0x00, 0x00, 0x00, 0x02, 0x08, 0x01])
        let second = bytes([0x00, 0x00, 0x00, 0x00, 0x02, 0x08, 0x02])
        let text = ProtobufFormatting.rendered(first + second, isGRPC: true)
        XCTAssertEqual(text, "message 1\n1: 1\n\nmessage 2\n1: 2")
    }

    func testGRPCTruncatedTailKeepsCompleteMessages() {
        let complete = bytes([0x00, 0x00, 0x00, 0x00, 0x02, 0x08, 0x01])
        let cut = bytes([0x00, 0x00, 0x00, 0x00, 0x05, 0x08])
        let text = ProtobufFormatting.rendered(complete + cut, isGRPC: true)
        XCTAssertEqual(text, "message 1\n1: 1\n\nmessage 2: truncated (1 of 5 bytes captured)")
    }

    func testGRPCWebTrailerFrameIsNamed() {
        // high bit marks the trailer frame; payload is `grpc-status:0`
        let message = bytes([0x00, 0x00, 0x00, 0x00, 0x02, 0x08, 0x01])
        let trailer = bytes([0x80, 0x00, 0x00, 0x00, 0x0e] + Array("grpc-status: 0".utf8.prefix(14)))
        let text = ProtobufFormatting.rendered(message + trailer, isGRPC: true, isWeb: true)
        XCTAssertEqual(text, "message 1\n1: 1\n\ngrpc-status: 0")
    }

    func testPlainGRPCStillReadsTheFrameWithoutATrailerBranch() {
        // The high bit only means "trailers" on gRPC-Web; plain gRPC ignores it.
        let frame = bytes([0x80, 0x00, 0x00, 0x00, 0x02, 0x08, 0x01])
        XCTAssertEqual(ProtobufFormatting.rendered(frame, isGRPC: true), "message 1\n1: 1")
    }

    func testCompressedFrameSaysSo() {
        let frame = bytes([0x01, 0x00, 0x00, 0x00, 0x02, 0x08, 0x01])
        XCTAssertEqual(
            ProtobufFormatting.rendered(frame, isGRPC: true),
            "message 1: 2 bytes, compressed"
        )
    }

    func testRandomBytesAreNotClaimed() {
        XCTAssertNil(ProtobufFormatting.rendered(Data("hello world".utf8), isGRPC: false))
    }
}
