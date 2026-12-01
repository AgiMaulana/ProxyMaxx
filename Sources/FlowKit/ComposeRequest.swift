import Foundation

/// The editable, persisted draft of an outbound request.
///
/// Deliberately not an `HTTPRequest`: a saved request must not be bound to a resolved
/// host, port or method casing, so it survives a proxy-port change and stays editable.
public struct ComposeRequest: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    /// Empty until the request is saved; the list falls back to `METHOD url`.
    public var name: String
    public var method: String
    /// Exactly what the user typed, scheme included or not.
    public var url: String
    /// Editable rows, order and duplicate names preserved.
    public var headers: [Header]
    /// UTF-8 text; empty means no body.
    public var body: String
    /// Reserved for raw binary bodies: when true, `body` is base64.
    public var isBodyBase64: Bool

    public init(
        id: UUID = UUID(),
        name: String = "",
        method: String = "GET",
        url: String = "",
        headers: [Header] = [],
        body: String = "",
        isBodyBase64: Bool = false
    ) {
        self.id = id
        self.name = name
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.isBodyBase64 = isBodyBase64
    }

    /// The wire request this draft describes, or nil when the URL cannot be parsed.
    public func makeRequest() -> HTTPRequest? {
        var requestHeaders = HTTPHeaders()
        for header in headers {
            let name = header.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            requestHeaders.add(name: name, value: header.value)
        }

        let payload = isBodyBase64
            ? (Data(base64Encoded: body) ?? Data())
            : Data(body.utf8)
        if !payload.isEmpty, !requestHeaders.contains(name: "Content-Type") {
            requestHeaders.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        }

        let trimmedMethod = method.trimmingCharacters(in: .whitespaces).uppercased()
        return HTTPRequest(
            urlString: url,
            method: trimmedMethod.isEmpty ? "GET" : trimmedMethod,
            headers: requestHeaders,
            body: payload
        )
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "\(method) \(url)" : trimmed
    }
}

public extension ComposeRequest {
    /// Seeds a draft from a capture: replay with an edit.
    ///
    /// Hop-by-hop headers are dropped because they describe a connection this draft
    /// will not reuse; the body is only carried when it is valid UTF-8 text.
    init(flow: Flow) {
        self.init(
            method: flow.method,
            url: flow.url,
            headers: flow.request.headers.entries.filter {
                !Self.hopByHop.contains($0.name.lowercased())
            },
            body: String(data: flow.request.decodedBody, encoding: .utf8) ?? ""
        )
    }

    private static let hopByHop: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "transfer-encoding",
        "te", "trailer", "upgrade", "proxy-authenticate", "proxy-authorization"
    ]
}

public extension ComposeRequest {
    private enum CodingKeys: String, CodingKey {
        case id, name, method, url, headers, body, isBodyBase64
    }

    /// Every field added after the first release decodes with a default, so a file
    /// written by an older build still loads instead of failing whole.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        method = try container.decodeIfPresent(String.self, forKey: .method) ?? "GET"
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        headers = try container.decodeIfPresent([Header].self, forKey: .headers) ?? []
        body = try container.decodeIfPresent(String.self, forKey: .body) ?? ""
        isBodyBase64 = try container.decodeIfPresent(Bool.self, forKey: .isBodyBase64) ?? false
    }
}
