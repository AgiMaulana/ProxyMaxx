import Foundation

/// Read-only protobuf wire-format decoding, and the gRPC framing around it.
///
/// Without a `.proto` or a descriptor set only field numbers survive, so the output
/// follows `protoc --decode_raw`: numbered fields, a nested message as an indented
/// block, and a printable byte string quoted. Nothing is guessed silently — a body that
/// does not walk cleanly (unknown wire type, a length past the buffer, a varint over ten
/// bytes) returns nil so the caller keeps its existing rendering instead of showing a
/// half-parsed message.
public enum ProtobufFormatting {
    /// Nesting ceiling. Beyond it a payload is shown as bytes, which is also what stops
    /// a crafted body from driving deep recursion.
    private static let maximumDepth = 8

    /// Ceiling on emitted lines so a body of one-field messages cannot balloon into a
    /// multi-megabyte string. Reached only by adversarial or accidentally binary input.
    private static let maximumLines = 50_000

    /// Render `data` as protobuf text.
    ///
    /// `isWeb` additionally recognises a gRPC-Web trailer frame, whose length carries the
    /// high bit of its five-byte prefix; plain gRPC never sets it.
    public static func rendered(_ data: Data, isGRPC: Bool, isWeb: Bool = false) -> String? {
        guard !data.isEmpty else { return nil }
        let bytes = [UInt8](data)
        if isGRPC { return grpcMessages(bytes, isWeb: isWeb) }
        return fields(bytes[...], depth: 0)?.joined(separator: "\n")
    }

    // MARK: - gRPC framing

    /// Split a gRPC body into its length-delimited messages.
    ///
    /// A capture is capped, so the last frame may be cut in half; that frame is named as
    /// truncated and every complete message before it is still rendered.
    private static func grpcMessages(_ bytes: [UInt8], isWeb: Bool) -> String? {
        var pos = 0
        var blocks: [String] = []
        var messageNumber = 0
        while pos < bytes.count {
            guard bytes.count - pos >= 5 else {
                blocks.append("truncated frame header")
                break
            }
            let flag = bytes[pos]
            let length = Int((1...4).reduce(0) { ($0 << 8) | Int(bytes[pos + $1]) })
            pos += 5
            if isWeb, flag & 0x80 != 0 {
                let end = min(pos + length, bytes.count)
                let text = String(decoding: bytes[pos..<end], as: UTF8.self)
                let lines = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
                blocks.append(lines.isEmpty ? "trailers: (none)" : lines.joined(separator: "\n"))
                pos = end
                continue
            }
            messageNumber += 1
            let label = "message \(messageNumber)"
            guard pos + length <= bytes.count else {
                blocks.append("\(label): truncated (\(bytes.count - pos) of \(length) bytes captured)")
                break
            }
            let payload = bytes[pos..<(pos + length)]
            pos += length
            blocks.append(messageBlock(label, payload: payload, compressed: flag & 0x01 != 0))
        }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    private static func messageBlock(_ label: String, payload: ArraySlice<UInt8>, compressed: Bool) -> String {
        if compressed {
            // A per-message `grpc-encoding` the outer Content-Encoding does not cover.
            return "\(label): \(payload.count) bytes, compressed"
        }
        guard let text = fields(payload, depth: 0)?.joined(separator: "\n") else {
            return "\(label): \(payload.count) bytes, not decodable as protobuf"
        }
        return "\(label)\n\(text)"
    }

    // MARK: - Wire format

    /// Walk one message. Returns nil when the bytes are not a clean sequence of fields,
    /// which is how a string payload avoids being mistaken for a nested message.
    private static func fields(_ bytes: ArraySlice<UInt8>, depth: Int) -> [String]? {
        guard !bytes.isEmpty else { return nil }
        let indent = String(repeating: "  ", count: depth)
        var lines: [String] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            guard let key = readVarint(bytes, &index) else { return nil }
            let number = key >> 3
            guard number > 0, number <= 536_870_911 else { return nil }
            guard let line = value(number, wire: key & 0x7, bytes: bytes, index: &index, depth: depth) else {
                return nil
            }
            lines.append(contentsOf: line.components(separatedBy: "\n").map { indent + $0 })
            if lines.count >= maximumLines {
                lines.append("\(indent)… truncated")
                break
            }
        }
        return lines.isEmpty ? nil : lines
    }

    /// One field's text without its indentation: the number, then the value in the shape
    /// its wire type calls for.
    private static func value(
        _ number: UInt64,
        wire: UInt64,
        bytes: ArraySlice<UInt8>,
        index: inout Int,
        depth: Int
    ) -> String? {
        switch wire {
        case 0:
            guard let value = readVarint(bytes, &index) else { return nil }
            return "\(number): \(value)"
        case 1:
            guard let value = readFixed(bytes, &index, width: 8) else { return nil }
            return "\(number): \(value)"
        case 2:
            return lengthDelimited(number, bytes: bytes, index: &index, depth: depth)
        case 5:
            guard let value = readFixed(bytes, &index, width: 4) else { return nil }
            return "\(number): \(value)"
        default:
            // Wire types 3/4 (deprecated groups) and 6/7 (undefined) end the walk.
            return nil
        }
    }

    private static func lengthDelimited(
        _ number: UInt64,
        bytes: ArraySlice<UInt8>,
        index: inout Int,
        depth: Int
    ) -> String? {
        guard let length = readVarint(bytes, &index),
              length <= UInt64(bytes.endIndex - index) else { return nil }
        let end = index + Int(length)
        let payload = bytes[index..<end]
        index = end
        if depth < maximumDepth, let nested = fields(payload, depth: depth + 1) {
            return "\(number) {\n\(nested.joined(separator: "\n"))\n}"
        }
        if let string = quoted(payload) {
            return "\(number): \(string)"
        }
        return "\(number): <\(payload.count) bytes>"
    }

    private static func readFixed(_ bytes: ArraySlice<UInt8>, _ index: inout Int, width: Int) -> UInt64? {
        guard bytes.endIndex - index >= width else { return nil }
        var value: UInt64 = 0
        for offset in 0..<width {
            value = (value << 8) | UInt64(bytes[index + offset])
        }
        index += width
        return value
    }

    private static func readVarint(_ bytes: ArraySlice<UInt8>, _ index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.endIndex {
            let byte = bytes[index]
            index += 1
            // Bits above 64 are dropped, matching how a C decoder truncates a long varint.
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 70 { return nil }
        }
        return nil
    }

    /// A byte payload as a quoted string when it is printable, otherwise nil.
    private static func quoted(_ bytes: ArraySlice<UInt8>) -> String? {
        guard let string = String(bytes: bytes, encoding: .utf8) else { return nil }
        let printable = string.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 || scalar == "\n" || scalar == "\t"
        }
        guard printable else { return nil }
        return quote(string)
    }

    static func quote(_ string: String) -> String {
        let escaped = string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }
}

// MARK: - Shared wire primitives

/// The wire walk is the same whether a schema names the fields or not, so the pieces
/// are shared with `ProtobufDecoding` rather than written twice.
extension ProtobufFormatting {
    /// The same nesting ceiling, for a schema-aware walk.
    static var maximumDepthForSchema: Int { 8 }

    /// One field value as it sits on the wire.
    enum WireValue {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(ArraySlice<UInt8>)
        case fixed32(UInt64)
    }

    static func readWireVarint(_ bytes: ArraySlice<UInt8>, _ index: inout Int) -> UInt64? {
        readVarint(bytes, &index)
    }

    static func readWireValue(
        _ bytes: ArraySlice<UInt8>,
        _ index: inout Int,
        wire: UInt64
    ) -> WireValue? {
        switch wire {
        case 0:
            guard let value = readVarint(bytes, &index) else { return nil }
            return .varint(value)
        case 1:
            guard let value = readFixed(bytes, &index, width: 8) else { return nil }
            return .fixed64(value)
        case 2:
            guard let length = readVarint(bytes, &index),
                  length <= UInt64(bytes.endIndex - index) else { return nil }
            let end = index + Int(length)
            let payload = bytes[index..<end]
            index = end
            return .bytes(payload)
        case 5:
            guard let value = readFixed(bytes, &index, width: 4) else { return nil }
            return .fixed32(value)
        default:
            return nil
        }
    }

    /// The numbered fallback, for a field the schema does not describe.
    static func renderAnonymous(_ bytes: [UInt8], depth: Int) -> [String]? {
        fields(bytes[...], depth: depth)
    }

    /// A packed repeated scalar: a run of varints or fixed-width values in one field.
    static func packedValues(
        _ payload: ArraySlice<UInt8>,
        field: ProtobufSchema.Field
    ) -> [WireValue]? {
        var values: [WireValue] = []
        var index = payload.startIndex
        while index < payload.endIndex {
            let wire: UInt64
            switch field.kind {
            case .fixed32, .sfixed32, .float: wire = 5
            case .fixed64, .sfixed64, .double: wire = 1
            default: wire = 0
            }
            guard let value = readWireValue(payload, &index, wire: wire) else { return nil }
            values.append(value)
        }
        return values.isEmpty ? nil : values
    }

    static func zigZag(_ value: Int32) -> Int32 {
        Int32(bitPattern: UInt32(bitPattern: value) >> 1) ^ -(value & 1)
    }

    static func zigZag(_ value: Int64) -> Int64 {
        Int64(bitPattern: UInt64(bitPattern: value) >> 1) ^ -(value & 1)
    }
}
