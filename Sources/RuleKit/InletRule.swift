import Foundation

/// One Reverse Proxy entry: a local listener that forwards every request to a fixed
/// upstream, instead of asking the client to speak HTTP proxy.
///
/// A client that cannot be pointed at a proxy — a CLI tool, an embedded runtime, an
/// Android TV box — is pointed at `http://localhost:<localPort>` (or `https://…`)
/// instead. The listener terminates the client's connection, dials `upstreamHost`:
/// `upstreamPort`, and the exchange is captured exactly like proxied traffic, so every
/// rule (Map Local, Map Remote, Allow/Block, Protobuf) applies unchanged.
///
/// `localPort` 0 means "pick a free port", which is what the editor offers by default.
public struct InletRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    /// The loopback port the local listener binds. 0 asks for any free port.
    public var localPort: Int
    public var upstreamHost: String
    public var upstreamPort: Int
    /// `http` or `https`; decides whether the upstream dial is wrapped in TLS.
    public var upstreamScheme: String
    /// Keep the client's `Host` header instead of naming the upstream's authority.
    ///
    /// The dial still goes to the upstream; only the header the origin sees is the one
    /// the client sent. That is what a virtual host needs — the origin routes on `Host`,
    /// and rewriting it would fall through to its default site.
    public var keepsClientHost: Bool
    /// `.p12`/`.pfx` bundle, or the certificate half of a PEM pair, presented only on this
    /// entry's upstream TLS handshake. The path is stored; the passphrase is not.
    public var clientCertificatePath: String?
    /// PEM private key paired with `clientCertificatePath`. Nil when the certificate is a
    /// PKCS#12 bundle that carries its own key.
    public var clientKeyPath: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        localPort: Int = 0,
        upstreamHost: String = "",
        upstreamPort: Int = 443,
        upstreamScheme: String = "https",
        keepsClientHost: Bool = false,
        clientCertificatePath: String? = nil,
        clientKeyPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.localPort = localPort
        self.upstreamHost = upstreamHost.trimmingCharacters(in: .whitespaces)
        self.upstreamPort = upstreamPort
        self.upstreamScheme = InletRule.normalizeScheme(upstreamScheme)
        self.keepsClientHost = keepsClientHost
        self.clientCertificatePath = Self.normalizedPath(clientCertificatePath)
        self.clientKeyPath = Self.normalizedPath(clientKeyPath)
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let path else { return nil }
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// True when the entry names a client certificate for its upstream dial.
    public var hasClientIdentity: Bool { clientCertificatePath != nil }

    /// The file name shown in the entry list and inspector. Never includes the directory.
    public var clientIdentityName: String? {
        guard let path = clientCertificatePath else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    public var usesTLS: Bool { upstreamScheme == "https" }

    public static func normalizeScheme(_ scheme: String) -> String {
        scheme.trimmingCharacters(in: .whitespaces).lowercased() == "http" ? "http" : "https"
    }

    public static func defaultPort(forScheme scheme: String) -> Int {
        normalizeScheme(scheme) == "http" ? 80 : 443
    }

    /// A rule with no reachable upstream cannot be served; the engine reports it and
    /// leaves it out rather than binding a listener to nowhere.
    public var isActionable: Bool {
        !upstreamHost.isEmpty && (1...65535).contains(upstreamPort)
            && localPort >= 0 && localPort <= 65535
    }

    public var isValidLocalPort: Bool { localPort == 0 || (1024...65535).contains(localPort) }

    /// What the list shows: `name` when set, else the mapping itself.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "\(upstreamHost):\(upstreamPort)" : trimmed
    }

    /// `http://host[:port]`, with the default port elided.
    public var upstreamDescription: String {
        let portPart = upstreamPort == InletRule.defaultPort(forScheme: upstreamScheme)
            ? "" : ":\(upstreamPort)"
        return "\(upstreamScheme)://\(upstreamHost)\(portPart)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, isEnabled, localPort
        case upstreamHost, upstreamPort, upstreamScheme, keepsClientHost
        case clientCertificatePath, clientKeyPath
    }

    // Every field added after the first release decodes with a default, so a rule file
    // written before this tool existed still loads whole.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        localPort = try container.decodeIfPresent(Int.self, forKey: .localPort) ?? 0
        upstreamHost = try container.decodeIfPresent(String.self, forKey: .upstreamHost) ?? ""
        upstreamScheme = InletRule.normalizeScheme(
            try container.decodeIfPresent(String.self, forKey: .upstreamScheme) ?? "https"
        )
        upstreamPort = try container.decodeIfPresent(Int.self, forKey: .upstreamPort)
            ?? InletRule.defaultPort(forScheme: upstreamScheme)
        keepsClientHost = try container.decodeIfPresent(Bool.self, forKey: .keepsClientHost) ?? false
        clientCertificatePath = Self.normalizedPath(
            try container.decodeIfPresent(String.self, forKey: .clientCertificatePath)
        )
        clientKeyPath = Self.normalizedPath(
            try container.decodeIfPresent(String.self, forKey: .clientKeyPath)
        )
    }
}

/// Port arithmetic for the Reverse Proxy listeners.
///
/// Two enabled entries cannot share one fixed port; the engine would bind the first and
/// report the second. The editor refuses the duplicate before it reaches the engine, and
/// `fixPortConflicts` is what the store applies to whatever an older file holds.
public enum InletMatcher {
    /// The enabled rule that already claims `port`, if any. Auto-port rules never claim.
    public static func firstMatch(port: Int, in rules: [InletRule]) -> InletRule? {
        guard port != 0 else { return nil }
        return rules.first { $0.isEnabled && $0.localPort == port }
    }

    /// The first enabled rule that claims `port`, ignoring `ownID` — the check an editor
    /// runs for the rule it is about to save.
    public static func conflict(port: Int, in rules: [InletRule], excluding ownID: UUID?) -> InletRule? {
        guard port != 0 else { return nil }
        return rules.first { $0.isEnabled && $0.localPort == port && $0.id != ownID }
    }

    /// Turn duplicate fixed ports into auto-port rules, in list order, so the first entry
    /// keeps the port and the later ones stop fighting it.
    public static func fixPortConflicts(in rules: [InletRule]) -> [InletRule] {
        var claimed = Set<Int>()
        return rules.map { rule in
            guard rule.localPort != 0 else { return rule }
            if claimed.contains(rule.localPort) {
                var copy = rule
                copy.localPort = 0
                return copy
            }
            claimed.insert(rule.localPort)
            return rule
        }
    }
}
