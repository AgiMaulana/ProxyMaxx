import Foundation

/// MCP protocol version support and wire types.
public enum MCPProtocol {
    public static let supportedVersions = [
        "2025-06-18",
        "2025-03-26",
        "2024-11-05",
    ]
    public static let defaultVersion = "2025-03-26"

    public static func negotiateVersion(requested: String?) -> String {
        guard let requested, supportedVersions.contains(requested) else {
            return defaultVersion
        }
        return requested
    }
}

/// Optional MCP tool behavior annotations (2025-03-26+).
public struct MCPToolAnnotations: Equatable, Sendable {
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [:]
        if let readOnlyHint { object["readOnlyHint"] = .bool(readOnlyHint) }
        if let destructiveHint { object["destructiveHint"] = .bool(destructiveHint) }
        if let idempotentHint { object["idempotentHint"] = .bool(idempotentHint) }
        if let openWorldHint { object["openWorldHint"] = .bool(openWorldHint) }
        return .object(object)
    }
}

/// Metadata advertised by `tools/list`.
public struct MCPToolDefinition: Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        description: String,
        inputSchema: JSONValue,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(name),
            "description": .string(description),
            "inputSchema": inputSchema,
        ]
        if let annotations {
            object["annotations"] = annotations.jsonValue
        }
        return .object(object)
    }
}

/// Content item returned by `tools/call`.
public enum MCPContent: Equatable, Sendable {
    case text(String)

    public var jsonValue: JSONValue {
        switch self {
        case .text(let text):
            return .object([
                "type": "text",
                "text": .string(text),
            ])
        }
    }
}

/// Result returned by `tools/call`.
public struct MCPToolResult: Equatable, Sendable {
    public let content: [MCPContent]
    public let isError: Bool

    public init(content: [MCPContent], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ text: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(content: [.text(text)], isError: isError)
    }

    public static func json(_ value: JSONValue, isError: Bool = false) -> MCPToolResult {
        let rendered = (try? value.encodedString(prettyPrinted: true)) ?? "{}"
        return MCPToolResult(content: [.text(rendered)], isError: isError)
    }

    public var jsonValue: JSONValue {
        .object([
            "content": .array(content.map(\.jsonValue)),
            "isError": .bool(isError),
        ])
    }
}

/// Read-only MCP resource metadata advertised by `resources/list`.
public struct MCPResourceDefinition: Equatable, Sendable {
    public let uri: String
    public let name: String
    public let description: String
    public let mimeType: String

    public init(uri: String, name: String, description: String, mimeType: String) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }

    public var jsonValue: JSONValue {
        .object([
            "uri": .string(uri),
            "name": .string(name),
            "description": .string(description),
            "mimeType": .string(mimeType),
        ])
    }
}

/// Resource contents returned by `resources/read`.
public struct MCPResourceContent: Equatable, Sendable {
    public let uri: String
    public let mimeType: String
    public let text: String

    public init(uri: String, mimeType: String, text: String) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
    }

    public var jsonValue: JSONValue {
        .object([
            "uri": .string(uri),
            "mimeType": .string(mimeType),
            "text": .string(text),
        ])
    }
}
