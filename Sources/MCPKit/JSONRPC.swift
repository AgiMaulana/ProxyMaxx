import Foundation

/// A type-safe, Sendable JSON value used across JSON-RPC 2.0 messages, MCP tool schemas,
/// and parsed CLI payloads without `NSNumber` boolean/integer ambiguity.
public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value):
            return value
        case .double(let value) where value.rounded() == value && value >= Double(Int.min) && value <= Double(Int.max):
            return Int(value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Encode as a single-line JSON string (sorted keys, unescaped slashes) suitable for
    /// newline-delimited MCP stdio transport.
    public func encodedData(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        }
        return try encoder.encode(self)
    }

    public func encodedString(prettyPrinted: Bool = false) throws -> String {
        String(decoding: try encodedData(prettyPrinted: prettyPrinted), as: UTF8.self)
    }

    public static func decode(from data: Data) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public static func decode(from string: String) throws -> JSONValue {
        try decode(from: Data(string.utf8))
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var dict: [String: JSONValue] = [:]
        dict.reserveCapacity(elements.count)
        for (key, value) in elements {
            dict[key] = value
        }
        self = .object(dict)
    }
}

extension JSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

/// JSON-RPC 2.0 request identifier (string, number, or explicit null).
public enum JSONRPCID: Equatable, Sendable {
    case int(Int)
    case double(Double)
    case string(String)
    case null

    public var jsonValue: JSONValue {
        switch self {
        case .int(let value): return .int(value)
        case .double(let value): return .double(value)
        case .string(let value): return .string(value)
        case .null: return .null
        }
    }

    public init?(jsonValue: JSONValue) {
        switch jsonValue {
        case .int(let value): self = .int(value)
        case .double(let value): self = .double(value)
        case .string(let value): self = .string(value)
        case .null: self = .null
        default: return nil
        }
    }
}

/// Standard JSON-RPC 2.0 error codes.
public enum JSONRPCErrorCode {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603
}

/// Parsed JSON-RPC 2.0 request or notification.
public struct JSONRPCMessage: Equatable, Sendable {
    public let id: JSONRPCID?
    public let method: String
    public let params: JSONValue?

    public var isNotification: Bool { id == nil }

    public static func parse(from object: [String: JSONValue]) -> Result<JSONRPCMessage, JSONRPCError> {
        guard object["jsonrpc"]?.stringValue == "2.0" else {
            return .failure(JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "jsonrpc must be '2.0'"))
        }
        guard let method = object["method"]?.stringValue, !method.isEmpty else {
            return .failure(JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "method must be a non-empty string"))
        }
        let parsedID: JSONRPCID?
        if let rawID = object["id"] {
            guard let validID = JSONRPCID(jsonValue: rawID) else {
                return .failure(JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "id must be a string, number, or null"))
            }
            parsedID = validID
        } else {
            parsedID = nil
        }
        return .success(JSONRPCMessage(id: parsedID, method: method, params: object["params"]))
    }
}

public struct JSONRPCError: Error, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "code": .int(code),
            "message": .string(message),
        ]
        if let data { object["data"] = data }
        return .object(object)
    }
}

public enum JSONRPCResponse {
    public static func success(id: JSONRPCID, result: JSONValue) -> JSONValue {
        .object([
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "result": result,
        ])
    }

    public static func failure(id: JSONRPCID?, error: JSONRPCError) -> JSONValue {
        .object([
            "jsonrpc": "2.0",
            "id": id?.jsonValue ?? .null,
            "error": error.jsonValue,
        ])
    }
}
