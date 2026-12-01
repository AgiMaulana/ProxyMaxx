import Foundation

/// What the renderer needs to decode a body by name: the schema and the message type.
///
/// The rule that supplied them lives in `RuleKit`, which `FlowKit` must not depend on —
/// the renderer is shared with the CLI and the diff view — so the resolved pair travels
/// as this small value instead.
public struct ProtobufDecodeContext: Sendable, Equatable {
    public let messageType: String
    public let schema: ProtobufSchema
    /// True when the body is a stream of length-delimited messages rather than one
    /// message preceded by a gRPC prefix.
    public let isDelimited: Bool

    public init(messageType: String, schema: ProtobufSchema, isDelimited: Bool = false) {
        self.messageType = messageType
        self.schema = schema
        self.isDelimited = isDelimited
    }
}
