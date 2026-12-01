import Foundation
import FlowKit

/// A Block rule that matched, together with the response it produces.
public struct BlockResolution: Sendable {
    public let ruleName: String
    public let response: HTTPResponse

    /// One line for the inspector: which rule refused the request and why.
    public var sourceDescription: String {
        "\(ruleName) (\(response.statusCode))"
    }
}

/// Refuses a request that a Block rule matches, unless an Allow rule exempts it.
///
/// Precedence is Allow then Block: an allow match passes the request through untouched,
/// so adding one is how a user carves an exception out of a broad block. When neither
/// list matches, the request is forwarded — an empty configuration changes nothing.
public enum BlockResponder {
    /// The refusal for `request`, or nil when it should be forwarded.
    ///
    /// Allow is checked first and short-circuits: a request an Allow rule matches is never
    /// blocked, even when a Block rule also matches it.
    public static func resolve(
        request: HTTPRequest,
        allow: [BlockRule],
        block: [BlockRule]
    ) -> BlockResolution? {
        if BlockMatcher.firstMatch(in: allow, request: request) != nil { return nil }
        guard let rule = BlockMatcher.firstMatch(in: block, request: request) else { return nil }
        return BlockResolution(ruleName: rule.displayName, response: makeResponse(for: rule))
    }

    /// The response a matched rule sends: its status and message as a short plain-text body.
    static func makeResponse(for rule: BlockRule) -> HTTPResponse {
        let body = Data(rule.message.utf8)
        var headers = HTTPHeaders()
        headers["Content-Type"] = "text/plain; charset=utf-8"
        headers["Content-Length"] = "\(body.count)"
        return HTTPResponse(statusCode: rule.statusCode, headers: headers, body: body)
    }
}
