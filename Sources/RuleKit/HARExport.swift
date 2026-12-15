import Foundation
import FlowKit

/// Turns captured ``Flow``s into an HTTP Archive (`.har`) document.
///
/// The inverse of ``HARImporter``: an archive written here reads back through
/// ``HARImporter/parse(_:)`` and produces the same rules a capture would, so a
/// session exported from one machine restores an equivalent Map Local setup on
/// another. Bodies are written decoded — the bytes ``HTTPResponse/decodedBody``
/// returns — with `Content-Encoding` dropped from the copied headers, which is
/// the shape the importer also writes and what a HAR consumer expects.
public enum HARExporter {
    /// The HAR format version this writes. `1.2` is what every browser and tool
    /// (DevTools, Charles, Proxyman, mitmproxy) emits and reads.
    public static let version = "1.2"

    /// Build a document from `flows`, skipping any that never completed.
    ///
    /// A flow with no response and no error is still open; it has nothing to
    /// record, so it is left out rather than exported as an empty entry. A flow
    /// that failed is exported with its `error` in the entry's `comment`, so the
    /// archive keeps the fact instead of silently dropping it.
    public static func document(
        for flows: [Flow],
        creatorName: String = "ProxyMaxx",
        creatorVersion: String? = nil
    ) -> HARDocument {
        let entries = flows
            .filter { $0.response != nil || $0.error != nil }
            .map { self.entry(for: $0) }
        return HARDocument(log: HARLog(
            version: version,
            creator: HARCreator(name: creatorName, version: creatorVersion),
            entries: entries
        ))
    }

    /// Encode `flows` as pretty-printed, key-sorted JSON.
    ///
    /// Sorted keys keep a re-export of an unchanged capture byte-identical, so a
    /// test or a diff can compare two archives directly.
    public static func data(
        for flows: [Flow],
        creatorName: String = "ProxyMaxx",
        creatorVersion: String? = nil
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document(for: flows, creatorName: creatorName, creatorVersion: creatorVersion))
    }

    /// Write `flows` to `url`, creating parent directories as needed.
    @discardableResult
    public static func write(
        _ flows: [Flow],
        to url: URL,
        creatorName: String = "ProxyMaxx",
        creatorVersion: String? = nil,
        fileManager: FileManager = .default
    ) throws -> URL {
        let data = try data(for: flows, creatorName: creatorName, creatorVersion: creatorVersion)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Entry

    /// One entry for `flow`.
    public static func entry(for flow: Flow) -> HAREntry {
        let decodedRequest = flow.request.decodedBody
        let decodedResponse = flow.response?.decodedBody

        var comment: [String] = []
        if let error = flow.error { comment.append("error: \(error)") }
        if flow.isRequestBodyTruncated { comment.append("request body truncated by capture limits") }
        if flow.isResponseBodyTruncated { comment.append("response body truncated by capture limits") }
        if flow.isMappedLocally { comment.append("served by Map Local: \(flow.localMapSource ?? "unknown source")") }
        if flow.isBlocked { comment.append("blocked by ProxyMaxx rule: \(flow.blockedBy ?? "unknown rule")") }
        if flow.isRemapped { comment.append("remapped by ProxyMaxx rule: \(flow.remappedBy ?? "unknown rule") to \(flow.remappedTo ?? "unknown origin")") }
        if let rule = flow.scriptedBy { comment.append("scripted by ProxyMaxx rule: \(rule)") }
        if let rule = flow.breakpointedBy { comment.append("breakpointed by ProxyMaxx rule: \(rule)") }
        if let connection = flow.connectionID { comment.append("http2 connection #\(connection)") }

        return HAREntry(
            startedDateTime: timestampFormatter.string(from: flow.timing.start),
            time: milliseconds(flow.timing.total),
            request: request(for: flow, decodedBody: decodedRequest),
            response: response(for: flow, decodedBody: decodedResponse),
            timings: timings(for: flow.timing),
            comment: comment.isEmpty ? nil : comment.joined(separator: "; "),
            webSocketMessages: flow.webSocketMessages?.map(webSocketMessage)
        )
    }

    private static func request(for flow: Flow, decodedBody: Data) -> HARRequest {
        let request = flow.request
        var headers = request.headers.entries
        if decodedBody != request.body {
            headers = headers.filter { !isFramingHeader($0.name) }
        }
        return HARRequest(
            method: request.method,
            url: request.urlString,
            headers: nameValues(headers),
            httpVersion: httpVersionValue(request.httpVersion),
            queryString: queryString(from: request),
            headersSize: headerBytes(request.headers),
            bodySize: request.body.count,
            postData: postData(for: request, decodedBody: decodedBody)
        )
    }

    private static func response(for flow: Flow, decodedBody: Data?) -> HARResponse? {
        guard let response = flow.response else { return nil }
        var headers = response.headers.entries
        if let decodedBody, decodedBody != response.body {
            headers = headers.filter { !isFramingHeader($0.name) }
        }
        let body = decodedBody ?? response.body
        let mimeType = response.contentType?.essence
            ?? headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value

        return HARResponse(
            status: response.statusCode,
            statusText: response.statusText,
            headers: nameValues(headers),
            content: HARContent(
                size: body.count,
                mimeType: mimeType,
                text: text(for: body),
                encoding: encoding(for: body),
                compression: compression(wire: response.body.count, decoded: decodedBody?.count)
            ),
            httpVersion: httpVersionValue(response.httpVersion),
            redirectURL: headers.first { $0.name.caseInsensitiveCompare("Location") == .orderedSame }?.value,
            headersSize: headerBytes(response.headers),
            bodySize: response.body.count
        )
    }

    /// The request body, as HAR's `postData`. Nil when there is no body.
    private static func postData(for request: HTTPRequest, decodedBody: Data) -> HARPostData? {
        guard !decodedBody.isEmpty else { return nil }
        let contentType = request.headers["Content-Type"]
        var params: [HARNameValue]?
        if let contentType, contentType.lowercased().hasPrefix("application/x-www-form-urlencoded"),
           let form = String(data: decodedBody, encoding: .utf8) {
            params = formParameters(form)
        }
        return HARPostData(
            mimeType: contentType,
            text: text(for: decodedBody),
            params: params,
            encoding: encoding(for: decodedBody)
        )
    }

    private static func webSocketMessage(_ message: WebSocketMessage) -> HARWebSocketMessage {
        HARWebSocketMessage(
            type: message.direction == .clientToServer ? "send" : "receive",
            time: (message.timestamp.timeIntervalSince1970 * 1000).rounded(),
            opcode: opcode(for: message.opcode),
            data: String(data: message.payload, encoding: .utf8)
                ?? message.payload.base64EncodedString(),
            injected: message.isInjected == true ? true : nil
        )
    }

    // MARK: - Field helpers

    /// HAR `timings` from ``FlowTiming``, in milliseconds.
    ///
    /// A phase the proxy did not record is written as `-1`, the HAR sentinel for
    /// "not applicable", rather than omitted, so a consumer can compute the full
    /// breakdown without falling back to the total.
    private static func timings(for timing: FlowTiming) -> HARTimings {
        HARTimings(
            blocked: -1,
            dns: milliseconds(timing.dnsDuration),
            connect: milliseconds(timing.connectDuration),
            ssl: milliseconds(timing.tlsDuration),
            send: milliseconds(timing.requestDuration),
            wait: milliseconds(timing.latency),
            receive: milliseconds(timing.responseDuration)
        )
    }

    /// Milliseconds for a duration, rounded, or `-1` when it was not observed.
    private static func milliseconds(_ interval: TimeInterval?) -> Double {
        guard let interval else { return -1 }
        return (interval * 1000).rounded()
    }

    private static func nameValues(_ headers: [Header]) -> [HARNameValue] {
        headers.map { HARNameValue(name: $0.name, value: $0.value) }
    }

    /// Headers that describe framing the exporter has already resolved, and so
    /// would be wrong on a decoded body.
    private static func isFramingHeader(_ name: String) -> Bool {
        name.caseInsensitiveCompare("Content-Encoding") == .orderedSame
            || name.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame
            || name.caseInsensitiveCompare("Content-Length") == .orderedSame
    }

    /// The approximate on-wire size of `headers`, in bytes, as `Name: value\r\n`.
    private static func headerBytes(_ headers: HTTPHeaders) -> Int {
        headers.entries.reduce(0) { total, header in
            total + header.name.utf8.count + 2 + header.value.utf8.count + 2
        }
    }

    private static func queryString(from request: HTTPRequest) -> [HARNameValue]? {
        let items = request.queryItems
        guard !items.isEmpty else { return nil }
        return items.map { HARNameValue(name: $0.name, value: $0.value) }
    }

    private static func formParameters(_ text: String) -> [HARNameValue] {
        text.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts.first ?? "")
            let value = parts.count > 1 ? String(parts[1]) : ""
            return HARNameValue(
                name: name.removingPercentEncoding ?? name,
                value: value.removingPercentEncoding ?? value
            )
        }
    }

    /// The body as text, or base64 when the bytes are not valid UTF-8. Nil for an
    /// empty body.
    private static func text(for body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        if let text = String(data: body, encoding: .utf8) { return text }
        return body.base64EncodedString()
    }

    /// `base64` when ``text(for:)`` returned an encoded string, nil otherwise.
    private static func encoding(for body: Data) -> String? {
        guard !body.isEmpty, String(data: body, encoding: .utf8) == nil else { return nil }
        return "base64"
    }

    /// HAR's `content.compression`: the bytes `Content-Encoding` saved, which is the
    /// wire body subtracted from the decoded body. Reported only when a body was
    /// actually inflated, since an uncompressed body saved nothing.
    private static func compression(wire: Int, decoded: Int?) -> Int? {
        guard let decoded, decoded != wire else { return nil }
        return max(0, decoded - wire)
    }

    private static func opcode(for name: String) -> Int {
        switch name.lowercased() {
        case "continuation": return 0x0
        case "text": return 0x1
        case "binary": return 0x2
        case "close": return 0x8
        case "ping": return 0x9
        case "pong": return 0xA
        default: return 0x1
        }
    }

    /// The HAR `httpVersion` for a captured version: `HTTP/2` and `HTTP/1.1` pass
    /// through, and anything without the `HTTP/` prefix gets one.
    private static func httpVersionValue(_ version: String) -> String {
        version.hasPrefix("HTTP/") ? version : "HTTP/\(version)"
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
