import Foundation
import FlowKit

/// Turns a captured request into the schema and message type its bodies should decode with.
///
/// Resolution order: a matching rule first (it knows the request and, when it differs,
/// the response), then the content type's declared `messageType`. Nothing
/// resolves for a body whose rule names a type no imported schema defines, which is the
/// `missingSchema` state the inspector badges.
public struct ProtobufResolver: Sendable {
    public let rules: [ProtobufRule]
    public let store: ProtobufSchemaStore

    public init(rules: [ProtobufRule], store: ProtobufSchemaStore = ProtobufSchemaStore()) {
        self.rules = rules
        self.store = store
    }

    /// The context for one side of a flow, or nil when nothing names its type.
    public func context(for flow: Flow, isRequest: Bool) -> ProtobufDecodeContext? {
        let rule = ProtobufRuleMatcher.firstMatch(in: rules, request: flow.request)
        let contentType = isRequest ? flow.request.contentType : flow.response?.contentType
        let declaredName = rule.map { isRequest ? $0.requestMessageType : $0.effectiveResponseMessageType }
            ?? contentType?.protobufMessageType
        guard let messageType = declaredName?.trimmingCharacters(in: .whitespaces),
              !messageType.isEmpty,
              let schema = store.schema(defining: messageType) else {
            return nil
        }
        let mode = rule?.payloadMode ?? .auto
        let isDelimited = mode == .delimited
        return ProtobufDecodeContext(
            messageType: messageType,
            schema: schema,
            isDelimited: isDelimited
        )
    }

    /// The message type a rule or content type names, whether or not a schema defines it.
    /// The inspector uses this to tell "not protobuf" apart from "schema missing".
    public func declaredMessageType(for flow: Flow, isRequest: Bool) -> String? {
        if let rule = ProtobufRuleMatcher.firstMatch(in: rules, request: flow.request) {
            let name = isRequest ? rule.requestMessageType : rule.effectiveResponseMessageType
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        let contentType = isRequest ? flow.request.contentType : flow.response?.contentType
        return contentType?.protobufMessageType
    }

    /// True when a type is named but no imported schema defines it.
    public func isSchemaMissing(for flow: Flow, isRequest: Bool) -> Bool {
        guard let name = declaredMessageType(for: flow, isRequest: isRequest) else { return false }
        return !store.hasSchema(for: name)
    }
}
