import Foundation
import FlowKit

/// Which frames a WebSocket rule applies to.
public enum WebSocketDirectionFilter: String, Codable, CaseIterable, Sendable {
    case both
    case clientToServer
    case serverToClient

    public var displayName: String {
        switch self {
        case .both: return "Both directions"
        case .clientToServer: return "Client → Server"
        case .serverToClient: return "Server → Client"
        }
    }

    /// Parse the side names a rule author types, instead of the camel-case raw values.
    public init?(direction: String) {
        switch direction.lowercased() {
        case "both", "any", "": self = .both
        case "client", "clienttoserver", "client-to-server", "up": self = .clientToServer
        case "server", "servertoclient", "server-to-client", "down": self = .serverToClient
        default: return nil
        }
    }

    public func matches(_ direction: WebSocketMessage.Direction) -> Bool {
        switch self {
        case .both: return true
        case .clientToServer: return direction == .clientToServer
        case .serverToClient: return direction == .serverToClient
        }
    }
}

/// One WebSocket rule: a URL pattern whose matched frames run JavaScript.
///
/// Matching reuses the comparison every other tool uses, so `api.example.com/socket`
/// means the same thing here as in Map Local. Rules are evaluated in list order, the
/// first match wins, and a rule with no script is skipped rather than swallowing a match
/// a later rule could use. The connection is only put on the inspecting path while at
/// least one rule matches it; otherwise the relay stays the verbatim pipe it always was.
public struct WebSocketRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `api.example.com/socket*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// Which end's frames to intercept.
    public var direction: WebSocketDirectionFilter
    /// Restrict the rule to one opcode (`text`, `binary`); empty matches every data frame.
    public var opcode: String
    /// JavaScript evaluated with `frame` in scope.
    public var script: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        direction: WebSocketDirectionFilter = .both,
        opcode: String = "",
        script: String = ""
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.direction = direction
        self.opcode = opcode
        self.script = script
    }

    // A rule file written before the tool existed still loads whole.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        direction = try container.decodeIfPresent(WebSocketDirectionFilter.self, forKey: .direction) ?? .both
        opcode = try container.decodeIfPresent(String.self, forKey: .opcode) ?? ""
        script = try container.decodeIfPresent(String.self, forKey: .script) ?? ""
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? url : trimmed
    }

    public var matchSpec: RequestMatchSpec {
        RequestMatchSpec(method: method, url: url, matchStyle: matchStyle, includePath: includePath)
    }

    public var hasScript: Bool {
        !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `text`, `binary` or empty for every data frame. Control frames are never scripted.
    public var opcodeFilter: String {
        opcode.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// A rule with no URL or no script cannot run; the list keeps it but the engine never
    /// treats it as a catch-all.
    public var isActionable: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty && hasScript
    }
}

/// Decides whether a WebSocket rule applies to a connection and a frame.
public enum WebSocketRuleMatcher {
    /// Rules whose URL and frame filters match this connection, in list order.
    public static func matching(in rules: [WebSocketRule], request: HTTPRequest) -> [WebSocketRule] {
        rules.filter { $0.isEnabled && $0.isActionable && MapLocalMatcher.matches($0.matchSpec, request: request) }
    }

    /// The first rule that applies to this frame, or nil when none does.
    public static func firstMatch(
        in rules: [WebSocketRule],
        direction: WebSocketMessage.Direction,
        opcode: String
    ) -> WebSocketRule? {
        rules.first { rule in
            // The list is already connection-filtered, but a disabled or scriptless rule
            // must never run even if a caller passes one straight through.
            guard rule.isEnabled, rule.isActionable else { return false }
            guard rule.direction.matches(direction) else { return false }
            let filter = rule.opcodeFilter
            return filter.isEmpty || filter == opcode
        }
    }
}

/// Starter scripts the editor's template button inserts.
public enum WebSocketTemplate {
    public static let script = """
    // Runs once per message, with `frame` in scope:
    //   frame = { direction, opcode, isFinal, payload, payloadBase64, connectionID, flowID }
    // Return nothing to forward unchanged, or:
    //   { forward: false }                      drop the frame, keep the connection open
    //   { payload: "..." }                      forward with this payload
    //   { send: { opcode: "text", payload: "..." } }   also write a synthetic frame
    if (frame.opcode !== "text") return {};
    return { payload: frame.payload.toUpperCase() };
    """
}
