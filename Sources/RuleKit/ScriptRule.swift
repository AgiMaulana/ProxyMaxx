import Foundation
import FlowKit

/// One scripting rule: a URL pattern whose matched requests and responses run JavaScript.
///
/// Matching is `RequestMatchSpec`, the same comparison Map Local, Map Remote and the
/// Allow/Block lists use, so a pattern means the same thing in every tool. Rules are
/// evaluated in list order and the first match wins, and one rule owns both phases:
/// `requestScript` runs before the request is dialled, `responseScript` runs on the
/// response that came back. An empty script skips its phase, so a rule can rewrite only
/// the request, only the response, or both.
public struct ScriptRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `api.example.com/v1/*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// JavaScript evaluated with `request` in scope, before the request is dialled.
    public var requestScript: String
    /// JavaScript evaluated with `response` in scope, on the response that came back.
    public var responseScript: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        requestScript: String = "",
        responseScript: String = ""
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.requestScript = requestScript
        self.responseScript = responseScript
    }

    // A file written before the tool existed still loads whole, and a rule only ever
    // gains a phase, never loses one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        requestScript = try container.decodeIfPresent(String.self, forKey: .requestScript) ?? ""
        responseScript = try container.decodeIfPresent(String.self, forKey: .responseScript) ?? ""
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

    public var hasRequestScript: Bool {
        !requestScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasResponseScript: Bool {
        !responseScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// A rule with nothing written in it cannot run; the list keeps it but the engine
    /// never matches an empty rule against every URL by accident.
    public var isActionable: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty && (hasRequestScript || hasResponseScript)
    }
}

/// Decides whether a scripting rule applies to a request.
///
/// Same comparison as Map Local — the rules differ in what happens after a match, not in
/// how a match is decided. A rule with no script is skipped: an unfilled row in the list
/// must not swallow a match that a later rule could use.
public enum ScriptRuleMatcher {
    public static func matches(_ rule: ScriptRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && rule.isActionable && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    /// The first enabled, actionable rule that matches, in list order.
    public static func firstMatch(in rules: [ScriptRule], request: HTTPRequest) -> ScriptRule? {
        rules.first { matches($0, request: request) }
    }
}

/// Starter scripts the editor's template buttons insert.
public enum ScriptTemplate {
    public static let request = """
    // Runs before the request is dialled. Mutate `request`; assign `response` to answer
    // here instead of going to the network:
    //   response = { status: 200, headers: [], body: "served by a script" };
    request.headers.push({ name: "X-ProxyMaxx-Script", value: "on" });
    """

    public static let response = """
    // Runs on the upstream response. Mutate `response.status`, `response.headers` or
    // `response.body`; returning normally forwards the edited response to the client.
    response.headers.push({ name: "X-ProxyMaxx-Script", value: "on" });
    """
}
