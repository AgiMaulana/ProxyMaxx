import Foundation

/// One frame observed on a WebSocket connection the proxy decrypted.
///
/// Frames are recorded against the flow that carried the opening handshake, in the
/// order they crossed the proxy, so the inspector can show what happened after the
/// `101 Switching Protocols`.
public struct WebSocketMessage: Codable, Hashable, Sendable {
    /// Which end of the connection produced the frame.
    public enum Direction: String, Codable, Sendable {
        case clientToServer
        case serverToClient

        /// The direction a frame has when it is pushed by the tool that names the
        /// side it comes from, rather than the side it is sent to.
        public static func fromSide(_ side: String) -> Direction? {
            switch side.lowercased() {
            case "client", "clienttoserver", "client-to-server", "up": return .clientToServer
            case "server", "servertoclient", "server-to-client", "down": return .serverToClient
            default: return nil
            }
        }
    }

    public var timestamp: Date
    public var direction: Direction
    /// Wire opcode: `text`, `binary`, `continuation`, `close`, `ping`, `pong`, or
    /// `reserved` for the values RFC 6455 leaves unassigned.
    public var opcode: String
    /// False for a fragment that another frame continues.
    public var isFinal: Bool
    /// Payload after unmasking. Control frames carry at most 125 bytes.
    public var payload: Data
    /// True for a frame the proxy itself wrote rather than one that crossed it. Optional
    /// so a session log recorded before push existed still decodes.
    public var isInjected: Bool?
    /// Name of the WebSocket rule that rewrote this frame, when one did. The payload
    /// recorded is the one that crossed the wire, so a rewritten frame shows what the
    /// peer actually received.
    public var scriptedBy: String?
    /// True for a frame a rule dropped: it never reached the peer, and the payload shown
    /// is what would have been forwarded.
    public var isDropped: Bool?

    public init(
        timestamp: Date = Date(),
        direction: Direction,
        opcode: String,
        isFinal: Bool,
        payload: Data,
        isInjected: Bool? = nil,
        scriptedBy: String? = nil,
        isDropped: Bool? = nil
    ) {
        self.timestamp = timestamp
        self.direction = direction
        self.opcode = opcode
        self.isFinal = isFinal
        self.payload = payload
        self.isInjected = isInjected
        self.scriptedBy = scriptedBy
        self.isDropped = isDropped
    }
}

/// One open WebSocket connection the engine can address by flow id.
public struct WebSocketConnectionInfo: Codable, Hashable, Sendable {
    /// The flow that carried the opening handshake — the id `ws push` takes.
    public var flowID: UUID
    /// The origin the tunnel dials, as the relay names it in diagnostics.
    public var host: String
    public var openedAt: Date

    public init(flowID: UUID, host: String, openedAt: Date) {
        self.flowID = flowID
        self.host = host
        self.openedAt = openedAt
    }
}

/// What a successful push wrote, echoed back to the CLI and the MCP tool.
public struct WebSocketInjectionReceipt: Codable, Hashable, Sendable {
    public var flowID: UUID
    public var direction: WebSocketMessage.Direction
    public var opcode: String
    public var bytes: Int

    public init(flowID: UUID, direction: WebSocketMessage.Direction, opcode: String, bytes: Int) {
        self.flowID = flowID
        self.direction = direction
        self.opcode = opcode
        self.bytes = bytes
    }
}
