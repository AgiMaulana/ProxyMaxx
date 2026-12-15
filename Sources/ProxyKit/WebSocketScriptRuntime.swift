import Foundation
import JavaScriptCore
import FlowKit
import RuleKit

/// One logical WebSocket message as a rule's script sees it.
///
/// A fragmented message arrives here assembled: `opcode` is the one the first frame
/// carried and `payload` is every fragment's bytes in order. A compressed message arrives
/// as plaintext, which is what a script can inspect as text.
struct WebSocketScriptFrame: Sendable {
    let direction: WebSocketMessage.Direction
    let opcode: String
    let isFinal: Bool
    let payload: Data
    let flowID: UUID
    let connectionID: String
}

/// One frame a script asked the relay to write to the receiving side.
struct WebSocketSyntheticFrame: Sendable {
    let opcode: UInt8
    let payload: Data
}

/// What a script decided for one message. The default forwards it unchanged.
struct WebSocketScriptDecision: Sendable {
    var forwards = true
    /// Set when the script returned a payload. Nil keeps the bytes that arrived.
    var payload: Data?
    /// Frames the script asked the relay to write as well, in order.
    var send: [WebSocketSyntheticFrame] = []
}

/// Runs WebSocket rule scripts against one connection with a single user-code budget.
///
/// Unlike `ScriptRuntime`, which creates a fresh context per HTTP exchange, a live socket
/// can carry thousands of frames a minute, so one context is built on first use and kept
/// with the connection. Each rule is compiled once into a function and called with
/// `frame`; the execution-time limit that protects the event loop is the same private
/// JavaScriptCore entry point the HTTP runtime uses.
///
/// Not thread-safe: the relay serialises every call on its own queue, which is also what
/// keeps scripted frames in the order they arrived.
final class WebSocketScriptRuntime {
    private let timeLimitSeconds: Double
    private var group: JSContextGroupRef?
    private var context: JSContext?
    private var functions: [UUID: JSValue] = [:]
    private var failures: [UUID: String] = [:]
    /// The sink `console.log` writes to for the call in progress.
    private var logSink: ((String) -> Void)?
    /// Set when the platform cannot bound script execution, which disables the tool.
    private var unavailableReason: String?
    /// The exception the last call raised. JavaScriptCore's block handler is the only
    /// place a thrown value surfaces: it clears `JSContext.exception` afterwards.
    private var lastException: String?

    init(timeLimitMilliseconds: Int = 250) {
        timeLimitSeconds = Double(max(50, timeLimitMilliseconds)) / 1000
    }

    deinit {
        functions.removeAll()
        failures.removeAll()
        context = nil
        if let group { JSContextGroupRelease(group) }
    }

    private typealias ShouldTerminate = @convention(c) (JSContextGroupRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetExecutionTimeLimit = @convention(c) (
        JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?
    ) -> Void

    /// Absent from the public headers, so it is resolved once by name; a macOS without it
    /// refuses the script rather than running it unbounded.
    private static let setExecutionTimeLimit: SetExecutionTimeLimit? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore",
            RTLD_NOW | RTLD_LOCAL
        ), let symbol = dlsym(handle, "JSContextGroupSetExecutionTimeLimit") else {
            return nil
        }
        return unsafeBitCast(symbol, to: SetExecutionTimeLimit.self)
    }()

    private static let terminate: ShouldTerminate = { _, _ in true }

    /// Run one rule against one message.
    ///
    /// A script that throws or returns something outside the contract fails here: the
    /// caller forwards the message unchanged and reports why, because a debugging tool
    /// must not silently drop or corrupt traffic.
    func evaluate(
        rule: WebSocketRule,
        frame: WebSocketScriptFrame,
        log: @escaping (String) -> Void
    ) -> Result<WebSocketScriptDecision, ScriptError> {
        guard let context = preparedContext() else {
            return .failure(ScriptError(unavailableReason ?? "WebSocket rules are unavailable"))
        }
        guard let function = function(for: rule, in: context) else {
            return .failure(ScriptError(failures[rule.id] ?? "the rule's script could not be compiled"))
        }

        logSink = log
        defer { logSink = nil }

        let object = JSValue(newObjectIn: context)
        object?.setObject(frame.direction.rawValue, forKeyedSubscript: "direction" as NSString)
        object?.setObject(frame.opcode, forKeyedSubscript: "opcode" as NSString)
        object?.setObject(frame.isFinal, forKeyedSubscript: "isFinal" as NSString)
        object?.setObject(frame.payload.base64EncodedString(), forKeyedSubscript: "payloadBase64" as NSString)
        object?.setObject(frame.flowID.uuidString, forKeyedSubscript: "flowID" as NSString)
        object?.setObject(frame.connectionID, forKeyedSubscript: "connectionID" as NSString)
        if let text = String(data: frame.payload, encoding: .utf8) {
            object?.setObject(text, forKeyedSubscript: "payload" as NSString)
        } else {
            object?.setObject(NSNull(), forKeyedSubscript: "payload" as NSString)
        }

        lastException = nil
        let result = function.call(withArguments: [object as Any])
        // A script that throws, or one the time limit terminated, leaves its exception on
        // the context and calls back with nothing: that is a failure to report, not a
        // frame to forward as if the stub had run.
        if let reason = lastException {
            lastException = nil
            return .failure(ScriptError(reason))
        }
        if let exception = context.exception {
            context.exception = nil
            return .failure(ScriptError(exception.toString() ?? "the script threw"))
        }
        guard let result else {
            return .failure(ScriptError("the script returned nothing usable"))
        }
        if result.isUndefined || result.isNull {
            return .success(WebSocketScriptDecision())
        }
        guard result.isObject else {
            return .failure(ScriptError("a WebSocket script must return an object, not \(describe(result))"))
        }
        guard let json = Self.json(from: result, in: context),
              let dictionary = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return .failure(ScriptError("the script's return value cannot be read as an object"))
        }
        return Self.decision(from: dictionary)
    }

    /// Apply the return contract, refusing anything it does not name.
    ///
    /// Silently ignoring an unknown key is how a stub looks like it ran and then forwards
    /// the frame it was meant to replace, so an unknown key is an error the user sees.
    static func decision(from dictionary: [String: Any]) -> Result<WebSocketScriptDecision, ScriptError> {
        let allowed: Set<String> = ["forward", "payload", "send"]
        if let unknown = Set(dictionary.keys).subtracting(allowed).sorted().first {
            return .failure(ScriptError(
                "unknown key '\(unknown)' in the script result; allowed keys are forward, payload, send"
            ))
        }

        var decision = WebSocketScriptDecision()
        if let value = dictionary["forward"] {
            guard let forwards = value as? Bool else {
                return .failure(ScriptError("'forward' must be true or false"))
            }
            decision.forwards = forwards
        }
        if let value = dictionary["payload"], !(value is NSNull) {
            guard let text = value as? String else {
                return .failure(ScriptError("'payload' must be a string; use send for binary frames"))
            }
            decision.payload = Data(text.utf8)
        }
        if let value = dictionary["send"], !(value is NSNull) {
            guard let object = value as? [String: Any] else {
                return .failure(ScriptError("'send' must be an object with opcode and payload"))
            }
            if let unknown = Set(object.keys).subtracting(["opcode", "payload"]).sorted().first {
                return .failure(ScriptError("unknown key '\(unknown)' in 'send'; allowed keys are opcode, payload"))
            }
            guard let name = object["opcode"] as? String,
                  let opcode = WebSocketFrame.opcode(forName: name),
                  opcode == 0x1 || opcode == 0x2 else {
                return .failure(ScriptError("'send.opcode' must be text or binary"))
            }
            guard let text = object["payload"] as? String else {
                return .failure(ScriptError("'send.payload' must be a string"))
            }
            decision.send.append(WebSocketSyntheticFrame(opcode: opcode, payload: Data(text.utf8)))
        }
        return .success(decision)
    }

    // MARK: - Context

    private func preparedContext() -> JSContext? {
        if let context { return context }
        guard let limit = Self.setExecutionTimeLimit else {
            unavailableReason = "this macOS does not expose a script time limit, so WebSocket rules are disabled"
            return nil
        }
        let group = JSContextGroupCreate()
        limit(group, timeLimitSeconds, Self.terminate, nil)
        guard let raw = JSGlobalContextCreateInGroup(group, nil) else {
            JSContextGroupRelease(group)
            return nil
        }
        let context = JSContext(jsGlobalContextRef: raw)!
        context.exceptionHandler = { [weak self] _, exception in
            guard let self else { return }
            self.lastException = exception?.toString() ?? "the script threw"
        }

        let sink: @convention(block) (JSValue) -> Void = { [weak self] value in
            self?.logSink?(value.toString() ?? "")
        }
        context.setObject(unsafeBitCast(sink, to: AnyObject.self), forKeyedSubscript: "__log" as NSString)
        _ = context.evaluateScript("var console = { log: __log, info: __log, warn: __log, error: __log };")

        self.group = group
        self.context = context
        return context
    }

    private func function(for rule: WebSocketRule, in context: JSContext) -> JSValue? {
        if let cached = functions[rule.id] { return cached }
        if failures[rule.id] != nil { return nil }
        // A rule body is ordinary statements, so it is wrapped in a function to make
        // `return` legal and to give every frame a fresh scope.
        let source = "(function(frame) {\n\(rule.script)\n})"
        guard let value = context.evaluateScript(source), value.isObject, !value.isUndefined else {
            let reason = context.exception?.toString() ?? "the script did not compile"
            failures[rule.id] = "rule \"\(rule.displayName)\": \(reason)"
            return nil
        }
        functions[rule.id] = value
        return value
    }

    /// Serialise a script's return value through `JSON.stringify`, which is the only
    /// shape JavaScriptCore and Swift agree on for nested objects.
    private static func json(from value: JSValue, in context: JSContext) -> String? {
        let program = context.objectForKeyedSubscript("JSON")?
            .objectForKeyedSubscript("stringify")
        guard let program, !program.isUndefined else { return nil }
        let text = program.call(withArguments: [value as Any])
        guard let text, text.isString else { return nil }
        return text.toString()
    }

    private func describe(_ value: JSValue) -> String {
        if value.isBoolean { return "a boolean" }
        if value.isNumber { return "a number" }
        if value.isString { return "a string" }
        if value.isArray { return "an array" }
        return value.toString() ?? "an unsupported value"
    }
}
