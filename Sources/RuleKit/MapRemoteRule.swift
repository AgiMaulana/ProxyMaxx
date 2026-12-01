import Foundation
import FlowKit

/// Where a Map Remote rule sends a matched request.
///
/// The scheme decides whether the upstream dial is wrapped in TLS, exactly as the
/// request's own scheme does on the direct path. A rule keeps the original path unless
/// it names a replacement, so the common case — "send this host's traffic to my local
/// build instead" — leaves the URL alone apart from its origin.
public struct MapRemoteDestination: Codable, Hashable, Sendable {
    /// `http` or `https`. Anything else is normalized to `https` when saved.
    public var scheme: String
    public var host: String
    public var port: Int
    /// When non-empty, replaces the matched request's path outright. When nil the
    /// request's own path and query are kept, which is what a host-only remap wants.
    public var path: String?

    public init(scheme: String = "https", host: String = "", port: Int = 443, path: String? = nil) {
        self.scheme = MapRemoteDestination.normalizeScheme(scheme)
        self.host = host.trimmingCharacters(in: .whitespaces)
        self.port = port
        let trimmed = path?.trimmingCharacters(in: .whitespaces)
        self.path = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    public var isTLS: Bool { scheme.caseInsensitiveCompare("https") == .orderedSame }

    /// The default port for the scheme, used when a rule names none.
    public static func defaultPort(forScheme scheme: String) -> Int {
        scheme.caseInsensitiveCompare("http") == .orderedSame ? 80 : 443
    }

    public static func normalizeScheme(_ scheme: String) -> String {
        scheme.trimmingCharacters(in: .whitespaces).lowercased() == "http" ? "http" : "https"
    }

    /// What the rule list shows: `https://host[:port][/path]`.
    public var displayName: String {
        let portPart = port == MapRemoteDestination.defaultPort(forScheme: scheme) ? "" : ":\(port)"
        return "\(scheme)://\(host)\(portPart)\(path ?? "")"
    }

    public var symbolName: String { "arrow.triangle.swap" }

    private enum CodingKeys: String, CodingKey {
        case scheme, host, port, path
    }

    // A destination written before a field existed still loads: a rule only ever gains a
    // path, never loses one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scheme = try container.decodeIfPresent(String.self, forKey: .scheme) ?? "https"
        self.scheme = MapRemoteDestination.normalizeScheme(scheme)
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try container.decodeIfPresent(Int.self, forKey: .port)
            ?? MapRemoteDestination.defaultPort(forScheme: self.scheme)
        let path = try container.decodeIfPresent(String.self, forKey: .path)
        let trimmed = path?.trimmingCharacters(in: .whitespaces)
        self.path = (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
}

/// One Map Remote rule: a URL pattern, an optional method, and the origin to send a match to.
///
/// Matching is `RequestMatchSpec`, the same comparison Map Local and the Allow/Block lists
/// use, so a pattern means the same thing in every tool. Rules are evaluated in list order
/// and the first match wins.
public struct MapRemoteRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `api.example.com/v1/*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// Where a matched request is sent instead of its own origin.
    public var destination: MapRemoteDestination
    /// Keep the client's `Host` header instead of replacing it with the destination's.
    ///
    /// The dial still goes to the destination; only the header the origin sees is the
    /// one the client sent. That is what a remap to a virtual host needs — the local
    /// server routes on `Host`, and rewriting it would fall through to its default site.
    public var keepsOriginalHost: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        destination: MapRemoteDestination = MapRemoteDestination(),
        keepsOriginalHost: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.destination = destination
        self.keepsOriginalHost = keepsOriginalHost
    }

    // Every field added after the first release is `decodeIfPresent` with a default, so a
    // file written before the field existed still decodes whole. A required key would make
    // `RuleFile.load` fall back to defaults and lose every rule the user had.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        destination = try container.decodeIfPresent(MapRemoteDestination.self, forKey: .destination)
            ?? MapRemoteDestination()
        keepsOriginalHost = try container.decodeIfPresent(Bool.self, forKey: .keepsOriginalHost) ?? false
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

    /// A rule with no host to send to cannot be applied; the resolver treats it as
    /// unusable rather than dialling an empty origin.
    public var isActionable: Bool {
        !destination.host.trimmingCharacters(in: .whitespaces).isEmpty && destination.port > 0 && destination.port <= 65535
    }
}

/// Decides whether a Map Remote rule applies to a request.
///
/// Same comparison as Map Local — the rules differ in what happens after a match, not in
/// how a match is decided.
public enum MapRemoteMatcher {
    public static func matches(_ rule: MapRemoteRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    /// The first enabled rule that matches, in list order.
    public static func firstMatch(in rules: [MapRemoteRule], request: HTTPRequest) -> MapRemoteRule? {
        rules.first { matches($0, request: request) }
    }
}
