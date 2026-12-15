import Foundation
import FlowKit
import RuleKit

/// `proxymaxx-cli ws` — address a live WebSocket connection by the flow that opened it.
///
/// This is the only way to put bytes on a socket the origin never sent: the relay frames
/// a push itself, so the mask bit matches the direction (RFC 6455 §5.3) and the injected
/// frame is recorded on the flow beside the captured ones.
enum WebSocketCommand {
    static func run(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first else {
            RulesEnvelope.fail(
                tool: "websocket", action: "help", code: "invalid_input",
                message: "ws needs an action (list|push), or `websocket on|off` for the frame rules"
            )
        }
        let rest = arguments.after(action)
        switch action {
        case "on", "off":
            // `ws` is the frame-push command, `websocket` doubles as the master switch for
            // the frame rules — the same shape as `scripting on|off`.
            try await RulesCommand.setWebSocketToolSwitch(enabled: action == "on", arguments: rest)
        case "list":
            let result = try deliver(CommandIPC.Message(op: .webSocketList))
            let connections = (result.webSockets ?? []).map(connectionObject)
            RulesEnvelope.emit(tool: "websocket", action: "list", data: ["connections": connections])
        case "push":
            guard let flowID = rest.positional.first, UUID(uuidString: flowID) != nil else {
                RulesEnvelope.fail(
                    tool: "websocket", action: "push", code: "invalid_input",
                    message: "push needs the flow id of the WebSocket handshake (see `ws list`)"
                )
            }
            guard let side = rest.value("direction"),
                  let direction = WebSocketMessage.Direction.fromSide(side) else {
                RulesEnvelope.fail(
                    tool: "websocket", action: "push", code: "invalid_input",
                    message: "push needs --direction client|server; client frames are masked, server frames are not"
                )
            }
            guard let opcode = rest.value("opcode") else {
                RulesEnvelope.fail(
                    tool: "websocket", action: "push", code: "invalid_input",
                    message: "push needs --opcode text|binary|ping|pong|close"
                )
            }
            let payload = try payloadData(rest)
            let result = try deliver(CommandIPC.Message(
                op: .webSocketPush,
                targetID: flowID,
                frameDirection: direction.rawValue,
                frameOpcode: opcode,
                framePayload: payload.base64EncodedString()
            ))
            guard let receipt = result.webSocketReceipt else {
                throw CLIError("the proxy accepted the push but returned no receipt")
            }
            RulesEnvelope.emit(tool: "websocket", action: "push", data: [
                "flow_id": receipt.flowID.uuidString,
                "direction": receipt.direction.rawValue,
                "opcode": receipt.opcode,
                "bytes": receipt.bytes,
            ])
        default:
            throw CLIError("ws has no '\(action)' action", hint: "list|push")
        }
    }

    /// Build the frame payload from exactly one source: `--body`, `--body-file` or
    /// `--base64`. Two sources is a typo, not a merge.
    private static func payloadData(_ arguments: Arguments) throws -> Data {
        var sources: [Data] = []
        if let body = arguments.value("body") { sources.append(Data(body.utf8)) }
        if let path = arguments.value("body-file") {
            do {
                sources.append(try Data(contentsOf: URL(fileURLWithPath: path)))
            } catch {
                throw CLIError("could not read --body-file \(path): \(error.localizedDescription)")
            }
        }
        if let encoded = arguments.value("base64") {
            guard let data = Data(base64Encoded: encoded) else {
                throw CLIError("--base64 is not valid base64")
            }
            sources.append(data)
        }
        guard sources.count == 1 else {
            throw CLIError("push needs exactly one of --body, --body-file or --base64")
        }
        return sources[0]
    }

    private static func connectionObject(_ connection: WebSocketConnectionInfo) -> [String: Any] {
        [
            "flow_id": connection.flowID.uuidString,
            "host": connection.host,
            "opened_at": ISO8601DateFormatter().string(from: connection.openedAt),
        ]
    }

    private static func deliver(_ message: CommandIPC.Message) throws -> CommandIPC.Result {
        guard ProxyRegistry.read() != nil else {
            throw CLIError("no proxy is running — start the app or `proxymaxx-cli serve` first")
        }
        guard let result = CommandIPC.request(message, timeout: 8) else {
            throw CLIError("the running proxy did not respond within 8s")
        }
        guard result.ok else {
            throw CLIError(result.error ?? "websocket command rejected")
        }
        return result
    }
}
