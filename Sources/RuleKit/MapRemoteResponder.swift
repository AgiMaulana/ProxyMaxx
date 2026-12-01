import Foundation
import FlowKit

/// A Map Remote rule that matched, together with the origin the request is sent to.
public struct MapRemoteResolution: Sendable {
    public let ruleName: String
    /// The host the client asked for, kept for the inspector so a remapped flow still
    /// says what the app was trying to reach.
    public let originalHost: String
    public let originalPort: Int
    /// The origin the request is actually dialled against. `path` here is the path that
    /// goes on the wire, which is the request's own unless the rule replaced it.
    public let targetHost: String
    public let targetPort: Int
    public let targetScheme: String
    public let targetPath: String
    /// True when the request must keep the `Host` header the client sent rather than
    /// name the destination. The dial still uses `targetHost`.
    public let keepsOriginalHost: Bool

    /// One line for the inspector: what was remapped and to where.
    public var sourceDescription: String {
        let isDefault = (targetScheme == "https" && targetPort == 443)
            || (targetScheme == "http" && targetPort == 80)
        let authority = isDefault ? targetHost : "\(targetHost):\(targetPort)"
        return "\(originalHost) → \(targetScheme)://\(authority)"
    }
}

/// What happened when a request was checked against the Map Remote rules.
public enum MapRemoteOutcome: Sendable {
    /// A rule matched and named a usable origin.
    case remapped(MapRemoteResolution)
    /// A rule matched but could not be applied. The request is forwarded to its own
    /// origin and the reason reported, so a half-written rule does not break the request.
    case unusable(ruleName: String, reason: String)
}

/// Turns a matched Map Remote rule into the origin a request should be dialled against.
///
/// Pure mapping: nothing is dialled here. The caller swaps in the returned target and
/// keeps the captured request describing what the client actually asked for.
public enum MapRemoteResponder {
    /// Check `rules` in order and produce a target for the first match.
    ///
    /// Returns nil when no rule matched, which means the request goes to its own origin.
    public static func resolve(request: HTTPRequest, rules: [MapRemoteRule]) -> MapRemoteOutcome? {
        guard let rule = MapRemoteMatcher.firstMatch(in: rules, request: request) else { return nil }
        guard rule.isActionable else {
            return .unusable(ruleName: rule.displayName, reason: "the rule names no usable destination host")
        }
        let destination = rule.destination
        return .remapped(
            MapRemoteResolution(
                ruleName: rule.displayName,
                originalHost: request.host,
                originalPort: request.port,
                targetHost: destination.host,
                targetPort: destination.port,
                targetScheme: destination.scheme,
                // A rule that names no path keeps the request's own path and query, so a
                // host-only remap preserves the endpoint the app was calling.
                targetPath: destination.path ?? request.path,
                keepsOriginalHost: rule.keepsOriginalHost
            )
        )
    }
}
