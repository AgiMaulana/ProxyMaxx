import Foundation

/// The on-disk shape of the rule file, shared by the app and the CLI.
///
/// Both write the same JSON, so `proxymaxx-cli rule add` and the app agree on every byte of
/// `Application Support/ProxyMaxx/rules.json`. Field names must not change without a
/// migration: an older build reading a newer file loses everything it cannot decode.
public struct RuleFile: Codable, Equatable, Sendable {
    public var isSSLProxyingEnabled: Bool
    public var sslProxyingPolicy: SSLProxyingPolicy
    public var isMapLocalEnabled: Bool
    public var mapLocalRules: [MapLocalRule]
    public var mapLocalBundles: [MapLocalBundle]
    public var isBlockListEnabled: Bool
    public var blockListRules: [BlockRule]
    public var isAllowListEnabled: Bool
    public var allowListRules: [BlockRule]
    public var isMapRemoteEnabled: Bool
    public var mapRemoteRules: [MapRemoteRule]
    /// Protobuf decoding rules and whether the decoder runs at all.
    public var isProtobufEnabled: Bool
    public var protobufRules: [ProtobufRule]
    /// Reverse Proxy entries (local listener → fixed upstream) and the master switch.
    public var isInletEnabled: Bool
    public var inletRules: [InletRule]
    /// DNS Spoofing rules (match a host, dial another address) and the master switch.
    public var isDnsSpoofingEnabled: Bool
    public var dnsRules: [DnsRule]
    /// Network Throttling rules (per-URL rate and latency) and the master switch.
    public var isThrottlingEnabled: Bool
    public var throttlingRules: [ThrottlingRule]
    /// Scripting rules and whether the scripts run at all.
    public var isScriptingEnabled: Bool
    public var scriptRules: [ScriptRule]
    /// Breakpoint rules and whether breakpoint pausing is active.
    public var isBreakpointEnabled: Bool
    public var breakpointRules: [BreakpointRule]
    /// WebSocket rules — scripts over frames on a connection that matched them — and
    /// whether they run at all.
    public var isWebSocketScriptingEnabled: Bool
    public var webSocketRules: [WebSocketRule]

    public init(
        isSSLProxyingEnabled: Bool = true,
        sslProxyingPolicy: SSLProxyingPolicy = .decryptAll,
        isMapLocalEnabled: Bool = true,
        mapLocalRules: [MapLocalRule] = [],
        mapLocalBundles: [MapLocalBundle] = [],
        isBlockListEnabled: Bool = true,
        blockListRules: [BlockRule] = [],
        isAllowListEnabled: Bool = true,
        allowListRules: [BlockRule] = [],
        isMapRemoteEnabled: Bool = true,
        mapRemoteRules: [MapRemoteRule] = [],
        isProtobufEnabled: Bool = false,
        protobufRules: [ProtobufRule] = [],
        isInletEnabled: Bool = true,
        inletRules: [InletRule] = [],
        isDnsSpoofingEnabled: Bool = true,
        dnsRules: [DnsRule] = [],
        isThrottlingEnabled: Bool = true,
        throttlingRules: [ThrottlingRule] = [],
        isScriptingEnabled: Bool = false,
        scriptRules: [ScriptRule] = [],
        isBreakpointEnabled: Bool = true,
        breakpointRules: [BreakpointRule] = [],
        isWebSocketScriptingEnabled: Bool = false,
        webSocketRules: [WebSocketRule] = []
    ) {
        self.isSSLProxyingEnabled = isSSLProxyingEnabled
        self.sslProxyingPolicy = sslProxyingPolicy
        self.isMapLocalEnabled = isMapLocalEnabled
        self.mapLocalRules = mapLocalRules
        self.mapLocalBundles = mapLocalBundles
        self.isBlockListEnabled = isBlockListEnabled
        self.blockListRules = blockListRules
        self.isAllowListEnabled = isAllowListEnabled
        self.allowListRules = allowListRules
        self.isMapRemoteEnabled = isMapRemoteEnabled
        self.mapRemoteRules = mapRemoteRules
        self.isProtobufEnabled = isProtobufEnabled
        self.protobufRules = protobufRules
        self.isInletEnabled = isInletEnabled
        self.inletRules = inletRules
        self.isDnsSpoofingEnabled = isDnsSpoofingEnabled
        self.dnsRules = dnsRules
        self.isThrottlingEnabled = isThrottlingEnabled
        self.throttlingRules = throttlingRules
        self.isScriptingEnabled = isScriptingEnabled
        self.scriptRules = scriptRules
        self.isBreakpointEnabled = isBreakpointEnabled
        self.breakpointRules = breakpointRules
        self.isWebSocketScriptingEnabled = isWebSocketScriptingEnabled
        self.webSocketRules = webSocketRules
    }

    private enum CodingKeys: String, CodingKey {
        case isSSLProxyingEnabled
        case sslProxyingPolicy
        case isMapLocalEnabled
        case mapLocalRules
        case mapLocalBundles
        case isBlockListEnabled
        case blockListRules
        case isAllowListEnabled
        case allowListRules
        case isMapRemoteEnabled
        case mapRemoteRules
        case isProtobufEnabled
        case protobufRules
        case isInletEnabled
        case inletRules
        case isDnsSpoofingEnabled
        case dnsRules
        case isThrottlingEnabled
        case throttlingRules
        case isScriptingEnabled
        case scriptRules
        case isBreakpointEnabled
        case breakpointRules
        case isWebSocketScriptingEnabled
        case webSocketRules
    }

    /// Existing ordinary rules survive upgrades; imported ownership is optional.
    ///
    /// Every field added after the first release is `decodeIfPresent` with a default. A
    /// required key would make a build that predates the field fail to decode the whole
    /// file, and `load` would fall back to defaults — losing every rule the user had.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isSSLProxyingEnabled = try container.decode(Bool.self, forKey: .isSSLProxyingEnabled)
        sslProxyingPolicy = try container.decode(SSLProxyingPolicy.self, forKey: .sslProxyingPolicy)
        isMapLocalEnabled = try container.decode(Bool.self, forKey: .isMapLocalEnabled)
        mapLocalRules = try container.decode([MapLocalRule].self, forKey: .mapLocalRules)
        mapLocalBundles = try container.decodeIfPresent([MapLocalBundle].self, forKey: .mapLocalBundles) ?? []
        isBlockListEnabled = try container.decodeIfPresent(Bool.self, forKey: .isBlockListEnabled) ?? true
        blockListRules = try container.decodeIfPresent([BlockRule].self, forKey: .blockListRules) ?? []
        isAllowListEnabled = try container.decodeIfPresent(Bool.self, forKey: .isAllowListEnabled) ?? true
        allowListRules = try container.decodeIfPresent([BlockRule].self, forKey: .allowListRules) ?? []
        isMapRemoteEnabled = try container.decodeIfPresent(Bool.self, forKey: .isMapRemoteEnabled) ?? true
        mapRemoteRules = try container.decodeIfPresent([MapRemoteRule].self, forKey: .mapRemoteRules) ?? []
        isProtobufEnabled = try container.decodeIfPresent(Bool.self, forKey: .isProtobufEnabled) ?? false
        protobufRules = try container.decodeIfPresent([ProtobufRule].self, forKey: .protobufRules) ?? []
        isInletEnabled = try container.decodeIfPresent(Bool.self, forKey: .isInletEnabled) ?? true
        inletRules = try container.decodeIfPresent([InletRule].self, forKey: .inletRules) ?? []
        isDnsSpoofingEnabled = try container.decodeIfPresent(Bool.self, forKey: .isDnsSpoofingEnabled) ?? true
        dnsRules = try container.decodeIfPresent([DnsRule].self, forKey: .dnsRules) ?? []
        isThrottlingEnabled = try container.decodeIfPresent(Bool.self, forKey: .isThrottlingEnabled) ?? true
        throttlingRules = try container.decodeIfPresent([ThrottlingRule].self, forKey: .throttlingRules) ?? []
        isScriptingEnabled = try container.decodeIfPresent(Bool.self, forKey: .isScriptingEnabled) ?? false
        scriptRules = try container.decodeIfPresent([ScriptRule].self, forKey: .scriptRules) ?? []
        isBreakpointEnabled = try container.decodeIfPresent(Bool.self, forKey: .isBreakpointEnabled) ?? true
        breakpointRules = try container.decodeIfPresent([BreakpointRule].self, forKey: .breakpointRules) ?? []
        isWebSocketScriptingEnabled = try container.decodeIfPresent(
            Bool.self, forKey: .isWebSocketScriptingEnabled
        ) ?? false
        webSocketRules = try container.decodeIfPresent([WebSocketRule].self, forKey: .webSocketRules) ?? []
    }

    /// Read a rule file, falling back to defaults when it is missing or corrupt.
    public static func load(from url: URL) -> RuleFile {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(RuleFile.self, from: data)
        else { return RuleFile() }
        return file
    }

    /// Write the rule file atomically, creating its parent directory as needed.
    public func write(to url: URL) throws {
        let data = try encoded()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    /// The exact bytes this file occupies on disk.
    ///
    /// Deterministic on purpose (sorted keys, pretty printed): a writer can compare what it
    /// encoded against what is actually in the file to notice that another process has
    /// replaced it since.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
