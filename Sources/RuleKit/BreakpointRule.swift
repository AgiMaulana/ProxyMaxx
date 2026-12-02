import Foundation
import FlowKit

/// Which half of an exchange a breakpoint paused at.
public enum BreakpointPhase: String, Codable, Hashable, Sendable, CaseIterable {
    case request
    case response
    case tunnel

    public var displayName: String {
        switch self {
        case .request: return String(localized: "breakpoint.phase.request", defaultValue: "Request")
        case .response: return String(localized: "breakpoint.phase.response", defaultValue: "Response")
        case .tunnel: return String(localized: "breakpoint.phase.tunnel", defaultValue: "Tunnel")
        }
    }
}

/// Snapshot of one exchange currently paused at a breakpoint, shared by the engine,
/// the Mac app's Held Exchanges UI, and `proxymaxx-cli breakpoint` over IPC.
public struct BreakpointPauseSnapshot: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let flowID: UUID?
    public let ruleName: String
    public let phase: BreakpointPhase
    public let request: HTTPRequest
    public let response: HTTPResponse?
    public let pausedAt: Date

    public init(
        id: UUID,
        flowID: UUID?,
        ruleName: String,
        phase: BreakpointPhase,
        request: HTTPRequest,
        response: HTTPResponse? = nil,
        pausedAt: Date = Date()
    ) {
        self.id = id
        self.flowID = flowID
        self.ruleName = ruleName
        self.phase = phase
        self.request = request
        self.response = response
        self.pausedAt = pausedAt
    }

    public var isTunnel: Bool { phase == .tunnel }
}

/// One breakpoint rule: a URL pattern whose matched requests, responses, or opaque
/// tunnels pause so the user can inspect, edit, mock, resume, or abort them.
///
/// Matching uses `RequestMatchSpec` (the same comparison Map Local, Map Remote, Scripting
/// and the Allow/Block lists use), evaluated top to bottom with the first match winning.
public struct BreakpointRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `api.example.com/v1/*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// Pause matched requests before dialling or relaying upstream.
    public var breakOnRequest: Bool
    /// Pause matched responses after receiving them and before writing to the client.
    public var breakOnResponse: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        breakOnRequest: Bool = true,
        breakOnResponse: Bool = true
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.breakOnRequest = breakOnRequest
        self.breakOnResponse = breakOnResponse
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        breakOnRequest = try container.decodeIfPresent(Bool.self, forKey: .breakOnRequest) ?? true
        breakOnResponse = try container.decodeIfPresent(Bool.self, forKey: .breakOnResponse) ?? true
    }

    /// The value the URL column shows. An unnamed rule falls back to its pattern.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? url : trimmed
    }

    /// This rule's matching fields, in the shape the shared matcher takes.
    public var matchSpec: RequestMatchSpec {
        RequestMatchSpec(method: method, url: url, matchStyle: matchStyle, includePath: includePath)
    }

    /// A rule with no pattern or neither phase enabled never pauses traffic by accident.
    public var isActionable: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty && (breakOnRequest || breakOnResponse)
    }

    /// Short description of which phases this rule intercepts.
    public var phaseSummary: String {
        switch (breakOnRequest, breakOnResponse) {
        case (true, true): return "request + response"
        case (true, false): return "request"
        case (false, true): return "response"
        case (false, false): return "—"
        }
    }
}

/// Decides whether a breakpoint rule applies to a request.
public enum BreakpointMatcher {
    public static func matches(_ rule: BreakpointRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && rule.isActionable && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    /// The first enabled, actionable rule that matches `request`, in list order.
    public static func firstMatch(in rules: [BreakpointRule], request: HTTPRequest) -> BreakpointRule? {
        rules.first { matches($0, request: request) }
    }
}
