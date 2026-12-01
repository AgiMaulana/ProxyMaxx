import Foundation
import FlowKit
import Branding

/// How a matched body is framed before it is decoded.
///
/// Three framings exist: a gRPC body carries a five-byte prefix per message, a
/// `writeDelimitedTo` stream carries a length prefix, and a plain message carries
/// neither.
public enum ProtobufPayloadMode: String, Codable, Sendable, CaseIterable {
    /// gRPC framing when the content type says gRPC, a single message otherwise.
    case auto
    case singleMessage
    case delimited

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .singleMessage: return "Single message"
        case .delimited: return "Delimited"
        }
    }
}

/// One Protobuf decoding rule: which URL to decode, and as which message type.
///
/// Matching is the shared `RequestMatchSpec`, so a pattern means the same thing here as
/// in Map Local and Map Remote.
public struct ProtobufRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var method: MethodMatch
    public var url: String
    public var matchStyle: URLMatchStyle
    public var includePath: Bool
    /// Fully qualified message type for the request body, e.g. `demo.User`.
    public var requestMessageType: String
    /// Fully qualified message type for the response body; empty reuses the request's.
    public var responseMessageType: String
    public var payloadMode: ProtobufPayloadMode

    public init(
        id: UUID = UUID(),
        name: String = "",
        isEnabled: Bool = true,
        method: MethodMatch = .any,
        url: String = "",
        matchStyle: URLMatchStyle = .wildcard,
        includePath: Bool = true,
        requestMessageType: String = "",
        responseMessageType: String = "",
        payloadMode: ProtobufPayloadMode = .auto
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.method = method
        self.url = url
        self.matchStyle = matchStyle
        self.includePath = includePath
        self.requestMessageType = requestMessageType
        self.responseMessageType = responseMessageType
        self.payloadMode = payloadMode
    }

    // Decode with defaults, the same contract every rule type in `rules.json` keeps.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        method = try container.decodeIfPresent(MethodMatch.self, forKey: .method) ?? .any
        url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
        matchStyle = try container.decodeIfPresent(URLMatchStyle.self, forKey: .matchStyle) ?? .wildcard
        includePath = try container.decodeIfPresent(Bool.self, forKey: .includePath) ?? true
        requestMessageType = try container.decodeIfPresent(String.self, forKey: .requestMessageType) ?? ""
        responseMessageType = try container.decodeIfPresent(String.self, forKey: .responseMessageType) ?? ""
        payloadMode = try container.decodeIfPresent(ProtobufPayloadMode.self, forKey: .payloadMode) ?? .auto
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? url : trimmed
    }

    public var matchSpec: RequestMatchSpec {
        RequestMatchSpec(method: method, url: url, matchStyle: matchStyle, includePath: includePath)
    }

    /// The message type to decode the response with: its own, or the request's.
    public var effectiveResponseMessageType: String {
        let trimmed = responseMessageType.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? requestMessageType : trimmed
    }

    public var isActionable: Bool {
        !requestMessageType.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

/// Decides whether a Protobuf rule applies to a request.
public enum ProtobufRuleMatcher {
    public static func matches(_ rule: ProtobufRule, request: HTTPRequest) -> Bool {
        rule.isEnabled && rule.isActionable && MapLocalMatcher.matches(rule.matchSpec, request: request)
    }

    public static func firstMatch(in rules: [ProtobufRule], request: HTTPRequest) -> ProtobufRule? {
        rules.first { matches($0, request: request) }
    }
}

// MARK: - Schema storage

/// Imported `.desc` files and the message types they define.
///
/// One directory of descriptor sets, read on demand and keyed by file name. A schema is a
/// file, so importing the same name twice replaces rather than duplicates.
public final class ProtobufSchemaStore: @unchecked Sendable {
    /// One imported descriptor set.
    public struct Schema: Identifiable, Hashable, Sendable {
        public var id: String { fileName }
        public let fileName: String
        public let messageTypes: [String]
    }

    private let directory: URL
    private let lock = NSLock()
    private var cache: [String: (modified: Date, schema: ProtobufSchema)] = [:]

    public init(directory: URL = ProtobufSchemaStore.defaultDirectory) {
        self.directory = directory
    }

    /// `Application Support/ProxyMaxx/protobuf`.
    public static var defaultDirectory: URL {
        Brand.supportDirectory.appendingPathComponent("protobuf", isDirectory: true)
    }

    /// Every imported descriptor set, sorted by name. A file that no longer parses is
    /// skipped rather than failing the list.
    public func schemas() -> [Schema] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "desc" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let schema = load(url) else { return nil }
                return Schema(fileName: url.lastPathComponent, messageTypes: schema.messageTypeNames)
            }
    }

    /// Every message type across every imported schema, for a picker. Duplicates are
    /// collapsed: two descriptor sets may both carry `google.protobuf.Timestamp`.
    public func allMessageTypes() -> [String] {
        Array(Set(schemas().flatMap(\.messageTypes))).sorted()
    }

    /// Copy a descriptor set into the store. Throws when the bytes are not one, so an
    /// import never leaves an unreadable file behind.
    @discardableResult
    public func importSchema(at url: URL) throws -> Schema {
        let data = try Data(contentsOf: url)
        guard let schema = ProtobufSchema(descriptorSet: data) else {
            throw ProtobufSchemaError.notADescriptorSet(url.lastPathComponent)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        try data.write(to: destination, options: .atomic)
        lock.lock()
        cache[url.lastPathComponent] = (Date(), schema)
        lock.unlock()
        return Schema(fileName: url.lastPathComponent, messageTypes: schema.messageTypeNames)
    }

    /// Remove an imported schema. Rules that name its message types survive; they simply
    /// stop resolving.
    public func removeSchema(fileName: String) throws {
        let url = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProtobufSchemaError.schemaNotFound(fileName)
        }
        try FileManager.default.removeItem(at: url)
        lock.lock()
        cache.removeValue(forKey: fileName)
        lock.unlock()
    }

    /// The schema that defines `messageType`, if any. Both files are checked, since a
    /// rule names a type and not the file it came from.
    public func schema(defining messageType: String) -> ProtobufSchema? {
        let trimmed = messageType.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        for url in descriptorFiles() {
            guard let schema = load(url) else { continue }
            if schema.message(named: trimmed) != nil { return schema }
        }
        return nil
    }

    /// Whether any imported schema names `messageType`, for the missing-schema badge.
    public func hasSchema(for messageType: String) -> Bool {
        schema(defining: messageType) != nil
    }

    // MARK: - Internals

    private func descriptorFiles() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "desc" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Parse a file once and reuse it until it changes on disk.
    private func load(_ url: URL) -> ProtobufSchema? {
        let name = url.lastPathComponent
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? Date.distantPast
        lock.lock()
        if let cached = cache[name], cached.modified == modified {
            lock.unlock()
            return cached.schema
        }
        lock.unlock()
        guard let data = try? Data(contentsOf: url),
              let schema = ProtobufSchema(descriptorSet: data) else { return nil }
        lock.lock()
        cache[name] = (modified, schema)
        lock.unlock()
        return schema
    }
}

public enum ProtobufSchemaError: LocalizedError {
    case notADescriptorSet(String)
    case schemaNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .notADescriptorSet(let name):
            return "\(name) is not a protobuf descriptor set. Make one with protoc --include_imports --descriptor_set_out=schema.desc."
        case .schemaNotFound(let name):
            return "No imported Protobuf schema is named \(name)."
        }
    }
}
