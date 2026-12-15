import XCTest
@testable import FlowKit

/// A frame recorded by an older build has no `isInjected` key: the session log must keep
/// decoding it rather than dropping the flow's frames.
final class WebSocketMessageCodingTests: XCTestCase {
    func testLegacyFrameWithoutInjectedFlagDecodes() throws {
        let json = """
        {"timestamp":0,"direction":"serverToClient","opcode":"text","isFinal":true,"payload":"aGk="}
        """
        let message = try JSONDecoder().decode(WebSocketMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.direction, .serverToClient)
        XCTAssertEqual(message.opcode, "text")
        XCTAssertNil(message.isInjected)
        XCTAssertEqual(String(decoding: message.payload, as: UTF8.self), "hi")
    }

    func testInjectedFlagRoundTrips() throws {
        let original = WebSocketMessage(
            direction: .clientToServer,
            opcode: "binary",
            isFinal: true,
            payload: Data([0x00, 0x01]),
            isInjected: true
        )
        let decoded = try JSONDecoder().decode(
            WebSocketMessage.self, from: JSONEncoder().encode(original)
        )
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.isInjected, true)
    }

    func testDirectionAcceptsSideNames() {
        XCTAssertEqual(WebSocketMessage.Direction.fromSide("server"), .serverToClient)
        XCTAssertEqual(WebSocketMessage.Direction.fromSide("Client"), .clientToServer)
        XCTAssertEqual(WebSocketMessage.Direction.fromSide("server-to-client"), .serverToClient)
        XCTAssertNil(WebSocketMessage.Direction.fromSide("sideways"))
    }
}
