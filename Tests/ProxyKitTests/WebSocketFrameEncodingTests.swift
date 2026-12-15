import XCTest
import NIOCore
@testable import ProxyKit

/// A push is only legal if the mask bit matches the direction, so these pin the exact
/// bytes rather than trusting a round trip through our own parser.
final class WebSocketFrameEncodingTests: XCTestCase {
    func testServerFrameIsNotMasked() {
        let buffer = WebSocketFrame.encode(opcode: 0x1, payload: Data("hey".utf8), masked: false)
        XCTAssertEqual(Array(buffer.readableBytesView), [0x81, 0x03, 0x68, 0x65, 0x79])
    }

    func testClientFrameIsMaskedWithTheGivenKey() {
        let key: [UInt8] = [0x37, 0xFA, 0x21, 0x3D]
        let buffer = WebSocketFrame.encode(
            opcode: 0x1,
            payload: Data("hey".utf8),
            masked: true,
            maskKey: key
        )
        let bytes = Array(buffer.readableBytesView)
        XCTAssertEqual(bytes[0], 0x81)
        // FIN, masked bit set, length 3.
        XCTAssertEqual(bytes[1], 0x80 | 0x03)
        XCTAssertEqual(Array(bytes[2..<6]), key)
        XCTAssertEqual(Array(bytes[6...]), [
            0x68 ^ key[0], 0x65 ^ key[1], 0x79 ^ key[2],
        ])
    }

    func testMaskedFrameRoundTripsThroughTheParser() {
        let key: [UInt8] = [0x01, 0x02, 0x03, 0x04]
        let buffer = WebSocketFrame.encode(
            opcode: 0x2,
            payload: Data([0x00, 0xFF, 0x10, 0x20]),
            masked: true,
            maskKey: key
        )
        var parser = WebSocketFrameParser()
        let frames = parser.consume(buffer)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].opcode, 0x2)
        XCTAssertEqual(frames[0].payload, Data([0x00, 0xFF, 0x10, 0x20]))
    }

    func testExtendedLengthBoundaries() {
        for size in [125, 126, 65_535, 65_536] {
            let buffer = WebSocketFrame.encode(
                opcode: 0x2,
                payload: Data(repeating: 0xAB, count: size),
                masked: false
            )
            var parser = WebSocketFrameParser()
            let frames = parser.consume(buffer)
            XCTAssertEqual(frames.count, 1, "\(size) bytes must frame as one frame")
            XCTAssertEqual(frames[0].payload.count, size)
        }
    }

    func testMaskKeyIsRandomWhenNotGiven() {
        let first = WebSocketFrame.encode(opcode: 0x1, payload: Data("a".utf8), masked: true)
        let second = WebSocketFrame.encode(opcode: 0x1, payload: Data("a".utf8), masked: true)
        XCTAssertNotEqual(
            Array(first.readableBytesView[2..<6]),
            Array(second.readableBytesView[2..<6])
        )
    }

    func testOpcodeNamesRoundTrip() {
        let cases: [(String, UInt8)] = [
            ("text", 0x1), ("binary", 0x2), ("ping", 0x9),
            ("pong", 0xA), ("close", 0x8), ("continuation", 0x0),
        ]
        for (name, opcode) in cases {
            XCTAssertEqual(WebSocketFrame.opcode(forName: name), opcode)
            XCTAssertEqual(WebSocketFrame.name(forOpcode: opcode), name)
        }
        XCTAssertNil(WebSocketFrame.opcode(forName: "reserved"))
        XCTAssertNil(WebSocketFrame.opcode(forName: "nope"))
    }
}
