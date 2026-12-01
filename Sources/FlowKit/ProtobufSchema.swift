import Foundation

/// A parsed protobuf descriptor set (`.desc`), enough to decode a body with field names.
///
/// The artifact is a `google.protobuf.FileDescriptorSet`, produced by
/// `protoc --include_imports --descriptor_set_out=schema.desc -I <dir> <file>.proto`.
/// Only the parts that name a field are read here — message and enum names, numbers,
/// types and labels — so a body can be rendered as `user.name` instead of `2`, and the
/// protobuf compiler's own bytes for everything else are ignored.
public struct ProtobufSchema: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public enum Kind: Sendable, Equatable {
            case double, float, int64, uint64, int32, fixed64, fixed32, bool
            case string, bytes, message(String), enumeration(String)
            case uint32, sfixed32, sfixed64, sint32, sint64
            case group(String), unknown(Int)
        }

        public let name: String
        public let number: Int
        public let kind: Kind
        /// Points at another message or enum, already fully qualified.
        public var typeName: String? {
            switch kind {
            case .message(let name), .enumeration(let name), .group(let name): return name
            default: return nil
            }
        }

        /// Repeated fields render as a list; a map is a repeated entry message.
        public let isRepeated: Bool
        /// Packed repeated scalars arrive as one length-delimited field.
        public let isPacked: Bool
    }

    public struct Message: Sendable, Equatable {
        public let name: String
        public let fieldsByNumber: [Int: Field]
        public let fieldsByName: [String: Field]
    }

    public struct Enumeration: Sendable, Equatable {
        public let name: String
        public let namesByNumber: [Int: String]
    }

    public let messages: [String: Message]
    public let enums: [String: Enumeration]

    /// Message type names in definition order, for a picker.
    public var messageTypeNames: [String] { messages.keys.sorted() }

    /// Parse a serialized `FileDescriptorSet`. Returns nil for bytes that are not one.
    public init?(descriptorSet data: Data) {
        guard let files = ProtobufDescriptorReader.fileDescriptorSet([UInt8](data)) else {
            return nil
        }
        var messages: [String: Message] = [:]
        var enums: [String: Enumeration] = [:]
        // Types are collected first, then fields resolved, because a field may name a
        // message declared in a later file (an import) than the one that uses it.
        var pending: [PendingMessage] = []
        for file in files {
            for message in Self.flatten(file.messages, prefix: file.package) {
                pending.append(PendingMessage(fullName: message.fullName, proto: message.proto, file: file))
            }
            for (fullName, enumeration) in Self.messageEnumerations(file) {
                enums[fullName] = enumeration
            }
            for enumeration in file.enums {
                let fullName = Self.qualified(enumeration.name, in: file, parent: nil)
                enums[fullName] = Enumeration(
                    name: fullName,
                    namesByNumber: Dictionary(
                        enumeration.values.map { ($0.number, $0.name) },
                        uniquingKeysWith: { first, _ in first }
                    )
                )
            }
        }
        for entry in pending {
            var byNumber: [Int: Field] = [:]
            var byName: [String: Field] = [:]
            for field in entry.proto.fields {
                let kind = Field.Kind(descriptorType: field.type, typeName: field.typeName)
                let isRepeated = field.label == 3
                let resolvedType = Self.resolve(kind, in: entry.file)
                let packed = isRepeated && Self.isPackable(resolvedType)
                let model = Field(
                    name: field.name,
                    number: field.number,
                    kind: resolvedType,
                    isRepeated: isRepeated,
                    isPacked: packed
                )
                byNumber[field.number] = model
                byName[field.name] = model
            }
            messages[entry.fullName] = Message(
                name: entry.fullName,
                fieldsByNumber: byNumber,
                fieldsByName: byName
            )
        }
        guard !messages.isEmpty else { return nil }
        self.messages = messages
        self.enums = enums
    }

    /// Look a message up by its fully qualified name, tolerating a leading dot and a
    /// short name that is unambiguous across the set.
    public func message(named name: String) -> Message? {
        let trimmed = name.hasPrefix(".") ? String(name.dropFirst()) : name
        if let exact = messages[trimmed] { return exact }
        let matches = messages.keys.filter { $0.hasSuffix("." + trimmed) || $0 == trimmed }
        return matches.count == 1 ? messages[matches[0]] : nil
    }

    public func enumeration(named name: String) -> Enumeration? {
        let trimmed = name.hasPrefix(".") ? String(name.dropFirst()) : name
        if let exact = enums[trimmed] { return exact }
        let matches = enums.keys.filter { $0.hasSuffix("." + trimmed) || $0 == trimmed }
        return matches.count == 1 ? enums[matches[0]] : nil
    }

    // MARK: - Internals

    private struct PendingMessage {
        let fullName: String
        let proto: RawMessage
        let file: RawFile
    }

    /// Every message in a file, nested ones included, each with its parent's full name
    /// so a nested type is registered as `pkg.Outer.Inner` rather than `pkg.Inner`.
    private struct FlattenedMessage {
        let proto: RawMessage
        let fullName: String
    }

    private static func flatten(_ messages: [RawMessage], prefix: String) -> [FlattenedMessage] {
        var result: [FlattenedMessage] = []
        for message in messages where !message.isMapEntry {
            let full = prefix.isEmpty ? message.name : "\(prefix).\(message.name)"
            result.append(FlattenedMessage(proto: message, fullName: full))
            result.append(contentsOf: flatten(message.nested, prefix: full))
        }
        return result
    }

    private static func resolve(_ kind: Field.Kind, in file: RawFile) -> Field.Kind {
        switch kind {
        case .message(let name), .group(let name):
            let full = Self.qualifyReference(name, in: file)
            return .message(full)
        case .enumeration(let name):
            let full = Self.qualifyReference(name, in: file)
            return .enumeration(full)
        case .unknown(let raw):
            return .unknown(raw)
        default:
            return kind
        }
    }

    /// Resolve a type name written in a `.proto` against its file's package and scope.
    private static func qualifyReference(_ name: String, in file: RawFile) -> String {
        if name.hasPrefix(".") { return String(name.dropFirst()) }
        if !file.package.isEmpty { return "\(file.package).\(name)" }
        return name
    }

    private static func isPackable(_ kind: Field.Kind) -> Bool {
        switch kind {
        case .string, .bytes, .message, .group: return false
        default: return true
        }
    }

    private static func qualified(_ name: String, in file: RawFile, parent: String?) -> String {
        if let parent { return "\(parent).\(name)" }
        return file.package.isEmpty ? name : "\(file.package).\(name)"
    }

    private static func messageEnumerations(_ file: RawFile) -> [(String, Enumeration)] {
        var result: [(String, Enumeration)] = []
        func walk(_ messages: [RawMessage], scope: String) {
            for message in messages {
                let full = "\(scope).\(message.name)"
                for enumeration in message.enums {
                    result.append((
                        "\(full).\(enumeration.name)",
                        Enumeration(
                            name: "\(full).\(enumeration.name)",
                            namesByNumber: Dictionary(
                                enumeration.values.map { ($0.number, $0.name) },
                                uniquingKeysWith: { first, _ in first }
                            )
                        )
                    ))
                }
                walk(message.nested, scope: full)
            }
        }
        walk(file.messages, scope: file.package.isEmpty ? "" : file.package)
        return result
    }
}

extension ProtobufSchema.Field.Kind {
    /// `FieldDescriptorProto.Type` values, from descriptor.proto.
    init(descriptorType: Int, typeName: String?) {
        switch descriptorType {
        case 1: self = .double
        case 2: self = .float
        case 3: self = .int64
        case 4: self = .uint64
        case 5: self = .int32
        case 6: self = .fixed64
        case 7: self = .fixed32
        case 8: self = .bool
        case 9: self = .string
        case 10: self = .group(typeName ?? "")
        case 11: self = .message(typeName ?? "")
        case 12: self = .bytes
        case 13: self = .uint32
        case 14: self = .enumeration(typeName ?? "")
        case 15: self = .sfixed32
        case 16: self = .sfixed64
        case 17: self = .sint32
        case 18: self = .sint64
        default: self = .unknown(descriptorType)
        }
    }
}

// MARK: - Descriptor wire structures

/// The subset of descriptor.proto this reader needs.
struct RawFile {
    var name = ""
    var package = ""
    var messages: [RawMessage] = []
    var enums: [RawEnum] = []
}

struct RawMessage {
    var name = ""
    var fields: [RawField] = []
    var nested: [RawMessage] = []
    var enums: [RawEnum] = []
    var isMapEntry = false
}

struct RawField {
    var name = ""
    var number = 0
    var label = 0
    var type = 0
    var typeName: String?
}

struct RawEnum {
    var name = ""
    var values: [(name: String, number: Int)] = []
}

/// A minimal protobuf reader over descriptor.proto messages.
///
/// Hand-written rather than generated: the descriptors are read once when a schema is
/// imported and never written, so a full runtime is not worth a dependency.
enum ProtobufDescriptorReader {
    static func fileDescriptorSet(_ bytes: [UInt8]) -> [RawFile]? {
        guard let entries = fields(bytes[...]) else { return nil }
        let files = entries.filter { $0.number == 1 }.compactMap { $0.bytes.flatMap(file) }
        return files.isEmpty ? nil : files
    }

    private static func file(_ bytes: [UInt8]) -> RawFile? {
        guard let entries = fields(bytes[...]) else { return nil }
        var file = RawFile()
        for field in entries {
            switch field.number {
            case 1: file.name = field.string ?? ""
            case 2: file.package = field.string ?? ""
            case 4: if let data = field.bytes, let message = self.message(data) { file.messages.append(message) }
            case 5: if let data = field.bytes, let enumeration = `enum`(data) { file.enums.append(enumeration) }
            default: break
            }
        }
        return file
    }

    private static func message(_ bytes: [UInt8]) -> RawMessage? {
        guard let entries = fields(bytes[...]) else { return nil }
        var message = RawMessage()
        for field in entries {
            switch field.number {
            case 1: message.name = field.string ?? ""
            case 2: if let data = field.bytes, let value = self.field(data) { message.fields.append(value) }
            case 3: if let data = field.bytes, let nested = self.message(data) { message.nested.append(nested) }
            case 4: if let data = field.bytes, let value = `enum`(data) { message.enums.append(value) }
            case 7: message.isMapEntry = field.varint == 1
            default: break
            }
        }
        return message
    }

    private static func field(_ bytes: [UInt8]) -> RawField? {
        guard let entries = fields(bytes[...]) else { return nil }
        var field = RawField()
        for entry in entries {
            switch entry.number {
            case 1: field.name = entry.string ?? ""
            case 3: field.number = Int(entry.varint ?? 0)
            case 4: field.label = Int(entry.varint ?? 0)
            case 5: field.type = Int(entry.varint ?? 0)
            case 6: field.typeName = entry.string
            default: break
            }
        }
        return field.number > 0 ? field : nil
    }

    private static func `enum`(_ bytes: [UInt8]) -> RawEnum? {
        guard let entries = fields(bytes[...]) else { return nil }
        var enumeration = RawEnum()
        for entry in entries {
            switch entry.number {
            case 1: enumeration.name = entry.string ?? ""
            case 2:
                guard let data = entry.bytes, let values = fields(data[...]) else { continue }
                var name = ""
                var number = 0
                for value in values {
                    if value.number == 1 { name = value.string ?? "" }
                    if value.number == 2 { number = Int(value.varint ?? 0) }
                }
                enumeration.values.append((name, number))
            default: break
            }
        }
        return enumeration.name.isEmpty ? nil : enumeration
    }

    struct Value {
        let number: Int
        let varint: UInt64?
        let bytes: [UInt8]?
        var string: String? { bytes.flatMap { String(bytes: $0, encoding: .utf8) } }
    }

    /// Split one message into its fields, skipping wire types this reader does not need.
    static func fields(_ bytes: ArraySlice<UInt8>) -> [Value]? {
        var index = bytes.startIndex
        var values: [Value] = []
        while index < bytes.endIndex {
            guard let key = varint(bytes, &index) else { return nil }
            let number = Int(key >> 3)
            switch key & 0x7 {
            case 0:
                guard let value = varint(bytes, &index) else { return nil }
                values.append(Value(number: number, varint: value, bytes: nil))
            case 1:
                guard index + 8 <= bytes.endIndex else { return nil }
                index += 8
            case 2:
                guard let length = varint(bytes, &index), index + Int(length) <= bytes.endIndex else {
                    return nil
                }
                let end = index + Int(length)
                values.append(Value(number: number, varint: nil, bytes: Array(bytes[index..<end])))
                index = end
            case 5:
                guard index + 4 <= bytes.endIndex else { return nil }
                index += 4
            default:
                return nil
            }
        }
        return values
    }

    private static func varint(_ bytes: ArraySlice<UInt8>, _ index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.endIndex {
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 70 { return nil }
        }
        return nil
    }
}
