import Foundation
import FlowKit

/// One Allow or Block rule: a URL pattern, an optional method, and the response to send
/// when it matches.
///
/// The two tools share this type. An Allow rule's response fields are simply unused: its
/// only job is to exempt a request from blocking, so the status and message it carries are
/// always the block defaults and never reach the wire.
///
/// Rules are evaluated in list order and the first match wins, the same convention Map
/// Local follows.
public struct BlockRule: Identifiable, Codable, Hashable, Sendable {
    /// The status a matched request is refused with when the rule does not name one.
    public static let defaultStatusCode = 403
    /// The body a matched request is refused with when the rule does not name one.
    public static let defaultMessage = "Blocked by ProxyMaxx"

    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `*/analytics/*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// The status sent for a match. Ignored by allow-list rules.
    public var statusCode: Int
    /// The body sent for a match. Ignored by allow-list rules.
    public var message: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        statusCode: Int = BlockRule.defaultStatusCode,
        message: String = BlockRule.defaultMessage
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.statusCode = statusCode
        self.message = message
    }

    // A file written before these fields existed still loads: a rule only ever gains a
    // status, a body and the switches, never loses one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decode(String.self, forKey: .url)
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        statusCode = try container.decodeIfPresent(Int.self, forKey: .statusCode) ?? BlockRule.defaultStatusCode
        message = try container.decodeIfPresent(String.self, forKey: .message) ?? BlockRule.defaultMessage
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
}

/// Decides whether an Allow or Block rule applies to a request.
///
/// Same comparison as Map Local — the rules differ in what happens after a match, not in
/// how a match is decided.
public enum BlockMatcher {
    public static func matches(_ rule: BlockRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    /// The first enabled rule that matches, in list order.
    public static func firstMatch(in rules: [BlockRule], request: HTTPRequest) -> BlockRule? {
        rules.first { matches($0, request: request) }
    }
}
