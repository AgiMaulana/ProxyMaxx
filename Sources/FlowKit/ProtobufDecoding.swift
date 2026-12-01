import Foundation

/// Renders a protobuf body against a descriptor set, so a field reads as
/// `user.name` instead of `2`, and an enum as `MEMBER` instead of `1`.
///
/// A schema only changes how a field is labelled; the wire walk stays the same. Anything the schema does not describe — an unknown field
/// number, a message type the set never declared — falls back to the shape
/// `ProtobufFormatting` already produces, so a body always renders, with names where
/// they are known and numbers where they are not.
public enum ProtobufDecoding {
    /// Render one message body with the schema's names.
    ///
    /// `messageType` may be fully qualified (`demo.User`) or short when unambiguous.
    /// `isDelimited` reads a stream of length-delimited messages, which is how gRPC
    /// bodies and `writeDelimitedTo` files are framed.
    public static func rendered(
        _ data: Data,
        messageType: String,
        schema: ProtobufSchema,
        isDelimited: Bool
    ) -> String? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        if isDelimited {
            guard let blocks = delimitedMessages(bytes, schema: schema, messageType: messageType) else {
                return nil
            }
            return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
        }
        guard let message = schema.message(named: messageType) else { return nil }
        return render(bytes[...], message: message, schema: schema, depth: 0)?.joined(separator: "\n")
    }

    /// Render a gRPC body: each five-byte-prefixed message decoded with the schema, or
    /// the numbered fallback when the schema does not name a field.
    public static func renderedGRPC(
        _ data: Data,
        messageType: String,
        schema: ProtobufSchema
    ) -> String? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        var index = 0
        var blocks: [String] = []
        var number = 0
        while index < bytes.count {
            guard bytes.count - index >= 5 else {
                blocks.append("truncated frame header")
                break
            }
            let flag = bytes[index]
            let length = Int((1...4).reduce(0) { ($0 << 8) | Int(bytes[index + $1]) })
            index += 5
            number += 1
            let label = "message \(number)"
            guard index + length <= bytes.count else {
                blocks.append("\(label): truncated (\(bytes.count - index) of \(length) bytes captured)")
                break
            }
            let payload = bytes[index..<(index + length)]
            index += length
            if flag & 0x01 != 0 {
                blocks.append("\(label): \(payload.count) bytes, compressed")
            } else if let text = render(payload, messageType: messageType, schema: schema) {
                blocks.append("\(label)\n\(text)")
            } else {
                blocks.append("\(label): not decodable with \(messageType)")
            }
        }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    // MARK: - Internals

    private static func render(
        _ bytes: ArraySlice<UInt8>,
        messageType: String,
        schema: ProtobufSchema
    ) -> String? {
        guard let message = schema.message(named: messageType) else { return nil }
        return render(bytes, message: message, schema: schema, depth: 0)?.joined(separator: "\n")
    }

    private static func render(
        _ bytes: ArraySlice<UInt8>,
        message: ProtobufSchema.Message,
        schema: ProtobufSchema,
        depth: Int
    ) -> [String]? {
        guard !bytes.isEmpty, depth < ProtobufFormatting.maximumDepthForSchema else { return nil }
        let indent = String(repeating: "  ", count: depth)
        var lines: [String] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard let key = ProtobufFormatting.readWireVarint(bytes, &index) else { return nil }
            let fieldNumber = Int(key >> 3)
            let wire = key & 0x7
            let field = message.fieldsByNumber[fieldNumber]
            guard let value = ProtobufFormatting.readWireValue(bytes, &index, wire: wire) else {
                return nil
            }
            let label = field?.name ?? "\(fieldNumber)"
            guard let emitted = emit(
                value,
                label: label,
                field: field,
                schema: schema,
                depth: depth
            ) else { return nil }
            lines.append(contentsOf: emitted.components(separatedBy: "\n").map { indent + $0 })
        }
        return lines.isEmpty ? nil : lines
    }

    private static func emit(
        _ value: ProtobufFormatting.WireValue,
        label: String,
        field: ProtobufSchema.Field?,
        schema: ProtobufSchema,
        depth: Int
    ) -> String? {
        switch value {
        case .varint(let raw):
            return "\(label): \(scalar(raw, field: field, schema: schema))"
        case .fixed64(let raw), .fixed32(let raw):
            return "\(label): \(raw)"
        case .bytes(let payload):
            return lengthDelimited(payload, label: label, field: field, schema: schema, depth: depth)
        }
    }

    private static func lengthDelimited(
        _ payload: ArraySlice<UInt8>,
        label: String,
        field: ProtobufSchema.Field?,
        schema: ProtobufSchema,
        depth: Int
    ) -> String? {
        guard let field else {
            // No schema for this number: keep the numbered fallback rather than guessing.
            if let nested = ProtobufFormatting.renderAnonymous(Array(payload), depth: depth + 1) {
                return "\(label) {\n\(nested.joined(separator: "\n"))\n}"
            }
            return "\(label): <\(payload.count) bytes>"
        }
        switch field.kind {
        case .string:
            guard let string = String(bytes: payload, encoding: .utf8) else {
                return "\(label): <\(payload.count) bytes>"
            }
            return "\(label): \(ProtobufFormatting.quote(string))"
        case .bytes:
            return "\(label): <\(payload.count) bytes>"
        case .message(let name), .group(let name):
            guard let nestedMessage = schema.message(named: name),
                  let nested = render(payload, message: nestedMessage, schema: schema, depth: depth + 1) else {
                return "\(label): <\(payload.count) bytes>"
            }
            return "\(label) {\n\(nested.joined(separator: "\n"))\n}"
        case .enumeration(let name):
            var cursor = payload.startIndex
            if let raw = ProtobufFormatting.readWireVarint(payload, &cursor) {
                return "\(label): \(enumName(raw, type: name, schema: schema))"
            }
            return "\(label): <\(payload.count) bytes>"
        default:
            // A packed repeated scalar arrives as one length-delimited field.
            if let packed = ProtobufFormatting.packedValues(payload, field: field) {
                let values = packed.map { scalarText($0, field: field, schema: schema) }
                return "\(label): [\(values.joined(separator: ", "))]"
            }
            return "\(label): <\(payload.count) bytes>"
        }
    }

    private static func scalar(
        _ raw: UInt64,
        field: ProtobufSchema.Field?,
        schema: ProtobufSchema
    ) -> String {
        guard let field else { return "\(raw)" }
        switch field.kind {
        case .bool: return raw == 0 ? "false" : "true"
        case .int32, .int64: return "\(Int64(bitPattern: raw))"
        case .sint32: return "\(ProtobufFormatting.zigZag(Int32(truncatingIfNeeded: raw)))"
        case .sint64: return "\(ProtobufFormatting.zigZag(Int64(bitPattern: raw)))"
        case .enumeration(let name): return enumName(raw, type: name, schema: schema)
        default: return "\(raw)"
        }
    }

    private static func scalarText(
        _ value: ProtobufFormatting.WireValue,
        field: ProtobufSchema.Field?,
        schema: ProtobufSchema
    ) -> String {
        switch value {
        case .varint(let raw): return scalar(raw, field: field, schema: schema)
        case .fixed64(let raw), .fixed32(let raw): return "\(raw)"
        case .bytes(let payload): return "<\(payload.count) bytes>"
        }
    }

    private static func enumName(_ raw: UInt64, type: String, schema: ProtobufSchema) -> String {
        let number = Int(truncatingIfNeeded: raw)
        if let enumeration = schema.enumeration(named: type),
           let name = enumeration.namesByNumber[number] {
            return "\(name) (\(number))"
        }
        return "\(number)"
    }

    private static func delimitedMessages(
        _ bytes: [UInt8],
        schema: ProtobufSchema,
        messageType: String
    ) -> [String]? {
        var index = 0
        var blocks: [String] = []
        while index < bytes.count {
            guard let length = ProtobufFormatting.readWireVarint(bytes[...], &index),
                  length <= UInt64(bytes.count - index) else { return nil }
            let end = index + Int(length)
            guard let text = render(bytes[index..<end], messageType: messageType, schema: schema) else {
                return nil
            }
            blocks.append(text)
            index = end
        }
        return blocks
    }
}
