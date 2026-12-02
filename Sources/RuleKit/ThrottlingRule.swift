import Foundation
import FlowKit

/// How slow a matched exchange should feel.
///
/// The three knobs are the ones a real network exhibits and a debugger needs to
/// reproduce: a download ceiling, an upload ceiling, and the round-trip delay before the
/// first byte arrives. A zero means "no limit" for that direction, so a rule can slow
/// downloads without touching uploads.
///
/// Rates are bytes per second, deliberately not bits: the proxy moves bytes and a flow's
/// size is counted in bytes, so a rule that says `50000` and a body of 100 000 bytes take
/// two seconds with no arithmetic in between. `NetworkThrottlingProfile` in the UI and the
/// CLI converts from the kbps a person thinks in.
public struct ThrottlingProfile: Codable, Hashable, Sendable {
    /// Ceiling on bytes the proxy sends to the client, per second. 0 = unlimited.
    public var downBytesPerSecond: Int
    /// Ceiling on bytes the proxy sends upstream, per second. 0 = unlimited.
    public var upBytesPerSecond: Int
    /// Delay before the first byte of a throttled exchange moves. 0 = none.
    public var latencyMilliseconds: Int

    public init(downBytesPerSecond: Int = 0, upBytesPerSecond: Int = 0, latencyMilliseconds: Int = 0) {
        self.downBytesPerSecond = max(0, downBytesPerSecond)
        self.upBytesPerSecond = max(0, upBytesPerSecond)
        self.latencyMilliseconds = max(0, latencyMilliseconds)
    }

    /// A profile that changes nothing. The resolver treats it as "no rule matched", so a
    /// half-filled rule never pays for a scheduling hop it does not need.
    public var isPassthrough: Bool {
        downBytesPerSecond == 0 && upBytesPerSecond == 0 && latencyMilliseconds == 0
    }

    /// True when the download direction has to be paced.
    public var throttlesDownload: Bool { downBytesPerSecond > 0 }
    /// True when the upload direction has to be paced.
    public var throttlesUpload: Bool { upBytesPerSecond > 0 }
    /// True when the exchange waits before its first byte.
    public var hasLatency: Bool { latencyMilliseconds > 0 }

    /// The value the rule list shows: `2.0 Mbps ↓ · 512 kbps ↑ · 200 ms`.
    ///
    /// Bytes per second become the bits-per-second a person compares against a link, so
    /// the number in the list means what a speed test would show for the same profile.
    public var displaySummary: String {
        var parts: [String] = []
        if throttlesDownload { parts.append("\(Self.rateLabel(downBytesPerSecond)) ↓") }
        if throttlesUpload { parts.append("\(Self.rateLabel(upBytesPerSecond)) ↑") }
        if hasLatency { parts.append("\(latencyMilliseconds) ms") }
        return parts.isEmpty ? "no limit" : parts.joined(separator: " · ")
    }

    /// `500 kbps` / `2.0 Mbps`, from bytes per second. Rounded to one decimal so two
    /// profiles that differ only in the noise of the conversion do not read differently.
    public static func rateLabel(_ bytesPerSecond: Int) -> String {
        let bits = Double(bytesPerSecond) * 8
        if bits >= 1_000_000 {
            let mbps = (bits / 1_000_000 * 10).rounded() / 10
            return String(format: "%.1f Mbps", mbps)
        }
        return "\(Int((bits / 1_000).rounded())) kbps"
    }

    /// The byte-per-second value behind a `rateLabel`, for a UI that edits in kbps.
    public static func bytesPerSecond(fromKbps kbps: Int) -> Int {
        max(0, kbps) * 1000 / 8
    }

    /// The kbps a byte-per-second rate reads as, for a UI that edits in kbps.
    public static func kbps(fromBytesPerSecond bytesPerSecond: Int) -> Int {
        Int((Double(max(0, bytesPerSecond)) * 8 / 1000).rounded())
    }

    // A profile written before a field existed still loads; a rule only ever gains a knob.
    private enum CodingKeys: String, CodingKey {
        case downBytesPerSecond, upBytesPerSecond, latencyMilliseconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        downBytesPerSecond = max(0, try container.decodeIfPresent(Int.self, forKey: .downBytesPerSecond) ?? 0)
        upBytesPerSecond = max(0, try container.decodeIfPresent(Int.self, forKey: .upBytesPerSecond) ?? 0)
        latencyMilliseconds = max(0, try container.decodeIfPresent(Int.self, forKey: .latencyMilliseconds) ?? 0)
    }
}

/// Named presets the UI offers, so the common cases are one click and the numbers are
/// consistent across the app and the docs.
public enum ThrottlingPreset: String, CaseIterable, Sendable {
    case offline
    case slow3G
    case fast3G
    case dsl
    case wifi

    public var title: String {
        switch self {
        case .offline: return "Offline"
        case .slow3G: return "Slow 3G"
        case .fast3G: return "Fast 3G"
        case .dsl: return "DSL"
        case .wifi: return "Wi-Fi"
        }
    }

    /// The profile a preset stands for. `offline` is expressed as the slowest link the
    /// pacer can move, not a hard cut: a rule that refuses traffic outright is what the
    /// Block list is for, and a throttle that never answers hangs the client instead of
    /// showing it a slow page.
    public var profile: ThrottlingProfile {
        switch self {
        case .offline:
            return ThrottlingProfile(downBytesPerSecond: 1, upBytesPerSecond: 1, latencyMilliseconds: 5000)
        case .slow3G:
            return ThrottlingProfile(
                downBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 400),
                upBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 400),
                latencyMilliseconds: 2000
            )
        case .fast3G:
            return ThrottlingProfile(
                downBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 1600),
                upBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 750),
                latencyMilliseconds: 563
            )
        case .dsl:
            return ThrottlingProfile(
                downBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 2000),
                upBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 1000),
                latencyMilliseconds: 150
            )
        case .wifi:
            return ThrottlingProfile(
                downBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 30000),
                upBytesPerSecond: ThrottlingProfile.bytesPerSecond(fromKbps: 15000),
                latencyMilliseconds: 2
            )
        }
    }
}

/// One Network Throttling rule: a URL pattern, an optional method, and the shape of link
/// a match is pushed through.
///
/// Matching is `RequestMatchSpec`, the same comparison Map Local, Map Remote and the
/// Allow/Block lists use, so a pattern means the same thing in every tool. Rules are
/// evaluated in list order and the first match wins — the first rule whose profile is not
/// a passthrough decides the link for the whole exchange.
///
/// Throttling is not a verdict: it does not decide *whether* a request is forwarded, only
/// how fast its bytes move once it is. A throttled request still goes through Map Local,
/// Map Remote, Allow and Block exactly as it would unthrottled.
public struct ThrottlingRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    /// The pattern written into the URL field, for example `cdn.example.com/*`.
    public var url: String
    public var matchStyle: URLMatchStyle
    /// When true the path is part of the comparison; otherwise only the host is.
    public var includePath: Bool
    /// How slow a matched exchange is. A passthrough profile makes the rule inert.
    public var profile: ThrottlingProfile

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        profile: ThrottlingProfile = ThrottlingProfile()
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.profile = profile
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
        profile = try container.decodeIfPresent(ThrottlingProfile.self, forKey: .profile) ?? ThrottlingProfile()
    }

    /// The value the rule list shows. An unnamed rule falls back to its pattern.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? url : trimmed
    }

    /// This rule's matching fields, in the shape the shared matcher takes.
    public var matchSpec: RequestMatchSpec {
        RequestMatchSpec(method: method, url: url, matchStyle: matchStyle, includePath: includePath)
    }

    /// A rule with an empty pattern would match everything, which is never what a list
    /// entry means; the resolver treats it as unusable rather than throttling the world.
    public var isActionable: Bool {
        !url.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

/// The profile a request is pushed through, named by the rule that decided it.
public struct ThrottlingResolution: Sendable {
    /// The rule's display name, for the inspector.
    public let ruleName: String
    public let profile: ThrottlingProfile

    public init(ruleName: String, profile: ThrottlingProfile) {
        self.ruleName = ruleName
        self.profile = profile
    }
}

/// Decides whether a Throttling rule applies to a request.
///
/// Same comparison as Map Remote — the tools differ in what happens after a match, not in
/// how a match is decided.
public enum ThrottlingMatcher {
    public static func matches(_ rule: ThrottlingRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    /// The first enabled rule that matches, in list order.
    public static func firstMatch(in rules: [ThrottlingRule], request: HTTPRequest) -> ThrottlingRule? {
        rules.first { matches($0, request: request) }
    }
}

/// Turns a matched Throttling rule into the profile an exchange is paced with.
///
/// Pure mapping: nothing is scheduled here. The caller hands the profile to the pacer on
/// the connection's event loop.
public enum ThrottlingResponder {
    /// Check `rules` in order and produce the profile of the first match.
    ///
    /// Returns nil when no rule matched or the matched rule changes nothing, which means
    /// the exchange moves at full speed.
    public static func resolve(request: HTTPRequest, rules: [ThrottlingRule]) -> ThrottlingResolution? {
        guard let rule = ThrottlingMatcher.firstMatch(in: rules, request: request) else { return nil }
        guard rule.isActionable, !rule.profile.isPassthrough else { return nil }
        return ThrottlingResolution(ruleName: rule.displayName, profile: rule.profile)
    }
}
