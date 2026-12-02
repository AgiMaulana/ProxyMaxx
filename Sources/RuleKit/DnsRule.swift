import Foundation

/// One DNS Spoofing rule: dial a different address for a host name without changing what
/// the client asked for.
///
/// The proxy still believes — and tells the origin — that it is talking to `host`; only
/// the address it connects to changes. That is exactly what a hosts-file entry does, but
/// confined to the proxy and hot-reloadable. TLS keeps presenting the original host name
/// in SNI and in the leaf a client verifies, so a spoofed HTTPS request reaches a local
/// build or a test box without any certificate warning.
///
/// `host` is matched like every other rule pattern in this build: Contains, Match
/// Wildcard, Match Regex (full-match) or Exact, against the host name alone.
public struct DnsRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    /// The host name to match, for example `api.example.com` or `*.example.com`.
    public var host: String
    public var matchStyle: URLMatchStyle
    /// The address the dial reaches instead: an IPv4/IPv6 literal or another host name.
    ///
    /// A host name here is resolved by the system as usual, so `localhost` works and so
    /// does a name that only the proxy's own resolver knows.
    public var targetHost: String

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        host: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        targetHost: String = ""
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.host = host
        self.matchStyle = matchStyle
        self.targetHost = targetHost.trimmingCharacters(in: .whitespaces)
    }

    // Every field added after the first release decodes with a default, so a rule file
    // written before this tool existed still loads whole.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        targetHost = try container.decodeIfPresent(String.self, forKey: .targetHost) ?? ""
    }

    /// The value the list shows. An unnamed rule falls back to its pattern and target.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "\(host) → \(targetHost)" : trimmed
    }

    /// A rule with no address to dial cannot be applied; the resolver treats it as
    /// unusable rather than dialling an empty host.
    public var isActionable: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty
            && !targetHost.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// What the table shows for the target: the dial address itself.
    public var targetDescription: String { targetHost }
}

/// Decides which DNS Spoofing rule applies to a dial, and what it should reach instead.
///
/// Pure comparison: nothing is dialled here. `ProxyEngine.connectUpstream` is the one
/// place the answer is used, which is what makes every transport — HTTP/1.1, the h2
/// client leg, decoded h2 streams and their remaps — obey the same rules.
public enum DnsMatcher {
    public static func matches(_ rule: DnsRule, host: String) -> Bool {
        rule.isEnabled && rule.isActionable
            && matches(pattern: rule.host, style: rule.matchStyle, host: host)
    }

    /// The first enabled rule that matches, in list order.
    public static func override(for host: String, rules: [DnsRule]) -> DnsRule? {
        rules.first { matches($0, host: host) }
    }

    /// Match one pattern against a host name. The styles and their semantics are the same
    /// ones Map Local uses, so a pattern copied from another tool means what it meant there.
    static func matches(pattern: String, style: URLMatchStyle, host: String) -> Bool {
        let pattern = MapLocalMatcher.normalize(pattern, preservingCase: style == .regex)
        guard !pattern.isEmpty else { return false }
        let target = host.lowercased()
        switch style {
        case .contains: return target.contains(pattern)
        case .wildcard: return Wildcard.matches(pattern: pattern, value: target)
        case .regex: return MapLocalMatcher.fullRegexMatch(pattern: pattern, value: target)
        case .exact: return target == pattern
        }
    }
}
