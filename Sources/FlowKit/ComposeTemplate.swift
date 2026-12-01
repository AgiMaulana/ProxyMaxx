import Foundation

/// A ready-made request offered from the Compose window's Template menu.
///
/// Generated rather than stored: a template is a `ComposeRequest` with a name, so it
/// lands in the same editor a saved request does and nothing new has to be persisted.
public enum ComposeTemplate: String, CaseIterable, Sendable, Identifiable {
    case getWithQuery
    case postJSON
    case postForm
    case head
    case options
    case trace
    case delete

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .getWithQuery: return "GET with Query"
        case .postJSON: return "POST with JSON"
        case .postForm: return "POST with Form"
        case .head: return "HEAD"
        case .options: return "OPTIONS"
        case .trace: return "TRACE"
        case .delete: return "DELETE"
        }
    }

    public var request: ComposeRequest {
        switch self {
        case .getWithQuery:
            return ComposeRequest(
                method: "GET",
                url: "https://example.com/api/items?page=1&limit=20"
            )
        case .postJSON:
            return ComposeRequest(
                method: "POST",
                url: "https://example.com/api/items",
                headers: [
                    Header(name: "Content-Type", value: "application/json"),
                    Header(name: "Accept", value: "application/json")
                ],
                body: """
                {
                  "name": "example",
                  "enabled": true
                }
                """
            )
        case .postForm:
            return ComposeRequest(
                method: "POST",
                url: "https://example.com/api/login",
                headers: [Header(name: "Content-Type", value: "application/x-www-form-urlencoded")],
                body: "username=user&password=secret"
            )
        case .head:
            return ComposeRequest(method: "HEAD", url: "https://example.com/")
        case .options:
            return ComposeRequest(method: "OPTIONS", url: "https://example.com/api/items")
        case .trace:
            return ComposeRequest(method: "TRACE", url: "https://example.com/")
        case .delete:
            return ComposeRequest(method: "DELETE", url: "https://example.com/api/items/1")
        }
    }
}

/// One finished Compose exchange, kept so it can be reopened without editing the
/// saved collection.
///
/// Separate from `ComposeRequest`: the history is a log of what was sent, so it keeps
/// the result too, and capping it cannot drop a saved request.
public struct ComposeHistoryEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var sentAt: Date
    public var request: ComposeRequest
    /// Nil when the exchange failed, in which case `error` explains why.
    public var statusCode: Int?
    public var error: String?
    /// Round-trip time in seconds, when the exchange completed.
    public var duration: TimeInterval?

    public init(
        id: UUID = UUID(),
        sentAt: Date = Date(),
        request: ComposeRequest,
        statusCode: Int? = nil,
        error: String? = nil,
        duration: TimeInterval? = nil
    ) {
        self.id = id
        self.sentAt = sentAt
        self.request = request
        self.statusCode = statusCode
        self.error = error
        self.duration = duration
    }

    /// `200 · POST https://…` or `Failed · POST https://…` for the list.
    public var summary: String {
        let result = statusCode.map(String.init) ?? (error == nil ? "…" : "Failed")
        return "\(result) · \(request.method) \(request.url)"
    }

    private enum CodingKeys: String, CodingKey {
        case id, sentAt, request, statusCode, error, duration
    }

    /// Every field decodes with a default so a file written before a field existed
    /// still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        sentAt = try container.decodeIfPresent(Date.self, forKey: .sentAt) ?? Date()
        request = try container.decodeIfPresent(ComposeRequest.self, forKey: .request) ?? ComposeRequest()
        statusCode = try container.decodeIfPresent(Int.self, forKey: .statusCode)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
    }
}
