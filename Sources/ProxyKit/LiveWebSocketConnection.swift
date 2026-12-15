import Foundation
import FlowKit

/// One open WebSocket connection, addressable by the flow that carried its handshake.
///
/// The relays stay the data path; this is the handle a push goes through, so the UI, the
/// CLI and the MCP tool never touch a channel directly.
final class LiveWebSocketConnection: @unchecked Sendable {
    let flowID: UUID
    let host: String
    let openedAt: Date

    private let clientToServer: WebSocketRelayHandler
    private let serverToClient: WebSocketRelayHandler
    private let lock = NSLock()
    private var isClosed = false

    init(
        flowID: UUID,
        host: String,
        clientToServer: WebSocketRelayHandler,
        serverToClient: WebSocketRelayHandler,
        openedAt: Date = Date()
    ) {
        self.flowID = flowID
        self.host = host
        self.clientToServer = clientToServer
        self.serverToClient = serverToClient
        self.openedAt = openedAt
    }

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !isClosed && clientToServer.isActive && serverToClient.isActive
    }

    /// Drop this connection from the engine's list as soon as either leg goes away.
    func onClose(_ handler: @escaping () -> Void) {
        let once: () -> Void = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let alreadyClosed = self.isClosed
            self.isClosed = true
            self.lock.unlock()
            guard !alreadyClosed else { return }
            handler()
        }
        clientToServer.onClose(once)
        serverToClient.onClose(once)
    }

    var info: WebSocketConnectionInfo {
        WebSocketConnectionInfo(flowID: flowID, host: host, openedAt: openedAt)
    }

    /// Push one frame in the given direction. The relay owns the mask bit, so a
    /// client-bound frame is masked and a server-bound frame is not.
    func push(direction: WebSocketMessage.Direction, opcode: UInt8, payload: Data) -> Bool {
        switch direction {
        case .clientToServer: return clientToServer.inject(opcode: opcode, payload: payload)
        case .serverToClient: return serverToClient.inject(opcode: opcode, payload: payload)
        }
    }
}
