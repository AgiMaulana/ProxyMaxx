import Foundation
import JavaScriptCore
import FlowKit

/// A request after its scripting rule ran.
enum ScriptRequestResult: Sendable {
    /// Forward this request (possibly edited) to the origin.
    case forward(HTTPRequest)
    /// The script answered the request itself.
    case respond(HTTPResponse)
}

/// Runs user JavaScript over a captured exchange.
///
/// One fresh JavaScriptCore context per execution: a script's `var`s cannot leak into the
/// next request, and two event loops never share a context. The scripts are ordinary
/// statements with `request` (and, on the response phase, `response`) in scope, which is
/// what a Charles or Proxyman user expects when they paste a snippet.
///
/// Every execution is bounded by an execution-time limit, because a runaway `while (true)`
/// on an event loop would otherwise wedge the proxy. The limit is a private JavaScriptCore
/// entry point; when macOS does not export it, scripts are refused with a diagnostic rather
/// than run unbounded.
final class ScriptRuntime: @unchecked Sendable {
    /// Serialises executions: JavaScriptCore contexts are cheap but not free, and a
    /// debugging session should never run scripts concurrently with themselves.
    private let queue = DispatchQueue(label: "com.proxymaxx.scripting")
    private let timeLimitSeconds: Double

    init(timeLimitMilliseconds: Int = 250) {
        timeLimitSeconds = Double(max(50, timeLimitMilliseconds)) / 1000
    }

    private typealias ShouldTerminate = @convention(c) (JSContextGroupRef?, UnsafeMutableRawPointer?) -> Bool
    private typealias SetExecutionTimeLimit = @convention(c) (
        JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?
    ) -> Void

    /// `JSContextGroupSetExecutionTimeLimit` ships in JavaScriptCore but is absent from
    /// the public headers, so it is resolved once by name.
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

    // MARK: - Public phases

    /// Run `script` with `request` in scope.
    ///
    /// A script that assigns `response` answers the exchange instead of dialling. A script
    /// that leaves the globals alone forwards the request unchanged.
    func runRequest(
        _ script: String,
        request: HTTPRequest,
        log: @escaping (String) -> Void
    ) -> Result<ScriptRequestResult, ScriptError> {
        queue.sync {
            execute(script, request: request, response: nil, log: log) { context, global in
                if let answered = Self.value("response", context: context, global: global),
                   JSValueIsObject(context, answered) {
                    return .success(.respond(Self.response(from: answered, context: context)))
                }
                let edited = Self.value("request", context: context, global: global).flatMap {
                    Self.request(from: $0, context: context)
                } ?? request
                return .success(.forward(edited))
            }
        }
    }

    /// Run `script` with `request` and `response` in scope and return the edited response.
    func runResponse(
        _ script: String,
        request: HTTPRequest,
        response: HTTPResponse,
        log: @escaping (String) -> Void
    ) -> Result<HTTPResponse, ScriptError> {
        queue.sync {
            execute(script, request: request, response: response, log: log) { context, global in
                guard let value = Self.value("response", context: context, global: global) else {
                    return .success(response)
                }
                return .success(Self.response(from: value, context: context, fallback: response))
            }
        }
    }

    // MARK: - Execution

    private func execute<T>(
        _ script: String,
        request: HTTPRequest,
        response: HTTPResponse?,
        log: @escaping (String) -> Void,
        read: (JSContextRef, JSObjectRef) -> Result<T, ScriptError>
    ) -> Result<T, ScriptError> {
        guard let limit = Self.setExecutionTimeLimit else {
            return .failure(ScriptError(
                "this macOS does not expose a script time limit, so scripting rules are disabled"
            ))
        }
        let group = JSContextGroupCreate()
        defer { JSContextGroupRelease(group) }
        limit(group, timeLimitSeconds, Self.terminate, nil)

        guard let raw = JSGlobalContextCreateInGroup(group, nil) else {
            return .failure(ScriptError("could not create a JavaScript context"))
        }
        defer { JSGlobalContextRelease(raw) }

        let context = JSContext(jsGlobalContextRef: raw)!
        var thrown: String?
        context.exceptionHandler = { _, exception in
            thrown = exception?.toString() ?? "unknown JavaScript error"
        }

        let lines = ScriptLog(log)
        let sink: @convention(block) (JSValue) -> Void = { value in
            lines.append(Self.string(from: value))
        }
        context.setObject(unsafeBitCast(sink, to: AnyObject.self), forKeyedSubscript: "__log" as NSString)
        _ = context.evaluateScript("var console = { log: __log, info: __log, warn: __log, error: __log };")

        Self.setJSON(Self.json(from: request), name: "request", context: raw)
        if let response {
            Self.setJSON(Self.json(from: response), name: "response", context: raw)
        }

        _ = context.evaluateScript(script, withSourceURL: URL(string: "proxymaxx://script.js"))
        if let thrown {
            lines.flush()
            return .failure(ScriptError(thrown))
        }
        lines.flush()

        guard let global = JSContextGetGlobalObject(raw) else {
            return .failure(ScriptError("could not reach the script's global object"))
        }
        return read(raw, global)
    }

    // MARK: - JSON bridging

    private static func json(from request: HTTPRequest) -> [String: Any] {
        var object: [String: Any] = [
            "method": request.method,
            "scheme": request.scheme,
            "host": request.host,
            "port": request.port,
            "path": request.path,
            "httpVersion": request.httpVersion,
            "headers": headersJSON(request.headers)
        ]
        appendBody(request.body, to: &object)
        return object
    }

    private static func json(from response: HTTPResponse) -> [String: Any] {
        var object: [String: Any] = [
            "status": response.statusCode,
            "httpVersion": response.httpVersion,
            "headers": headersJSON(response.headers)
        ]
        appendBody(response.body, to: &object)
        return object
    }

    /// A body crosses as text when it is UTF-8, and as base64 when it is not, so a binary
    /// payload survives a script that only touches the headers.
    private static func appendBody(_ body: Data, to object: inout [String: Any]) {
        if let text = String(data: body, encoding: .utf8) {
            object["body"] = text
        } else {
            object["body"] = ""
            object["bodyBase64"] = body.base64EncodedString()
        }
    }

    private static func headersJSON(_ headers: HTTPHeaders) -> [[String: String]] {
        headers.entries.map { ["name": $0.name, "value": $0.value] }
    }

    private static func request(from value: JSValueRef, context: JSContextRef) -> HTTPRequest? {
        guard let dictionary = jsonObject(from: value, context: context),
              let method = dictionary["method"] as? String, !method.isEmpty,
              let path = dictionary["path"] as? String
        else { return nil }
        var headers = HTTPHeaders()
        for entry in (dictionary["headers"] as? [[String: Any]]) ?? [] {
            guard let name = entry["name"] as? String, let value = entry["value"] as? String else { continue }
            headers.add(name: name, value: value)
        }
        return HTTPRequest(
            method: method,
            scheme: dictionary["scheme"] as? String ?? "https",
            host: dictionary["host"] as? String ?? "",
            port: clampPort(dictionary["port"] as? Int),
            path: path,
            httpVersion: dictionary["httpVersion"] as? String ?? "HTTP/1.1",
            headers: headers,
            body: body(from: dictionary)
        )
    }

    private static func response(
        from value: JSValueRef,
        context: JSContextRef,
        fallback: HTTPResponse? = nil
    ) -> HTTPResponse {
        guard let dictionary = jsonObject(from: value, context: context) else {
            return fallback ?? HTTPResponse(statusCode: 502)
        }
        var headers = HTTPHeaders()
        for entry in (dictionary["headers"] as? [[String: Any]]) ?? [] {
            guard let name = entry["name"] as? String, let value = entry["value"] as? String else { continue }
            headers.add(name: name, value: value)
        }
        let status = (dictionary["status"] as? Int).flatMap { (100...599).contains($0) ? $0 : nil }
            ?? fallback?.statusCode
            ?? 502
        return HTTPResponse(
            statusCode: status,
            httpVersion: fallback?.httpVersion ?? "HTTP/1.1",
            headers: headers,
            body: body(from: dictionary)
        )
    }

    /// A body a script produced. `body` wins when the script wrote text; `bodyBase64`
    /// carries a binary payload the script did not touch, and an empty `bodyBase64`
    /// clears one.
    private static func body(from dictionary: [String: Any]) -> Data {
        if let text = dictionary["body"] as? String, !text.isEmpty {
            return Data(text.utf8)
        }
        if let encoded = dictionary["bodyBase64"] as? String, let data = Data(base64Encoded: encoded) {
            return data
        }
        return Data()
    }

    private static func clampPort(_ port: Int?) -> Int {
        guard let port, (1...65535).contains(port) else { return 443 }
        return port
    }

    // MARK: - C helpers

    private static func setJSON(_ object: [String: Any], name: String, context: JSGlobalContextRef) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8)
        else { return }
        let string = JSStringCreateWithUTF8CString(text)
        defer { JSStringRelease(string) }
        let value = JSValueMakeFromJSONString(context, string)
        let key = JSStringCreateWithUTF8CString(name)
        defer { JSStringRelease(key) }
        var exception: JSValueRef?
        JSObjectSetProperty(context, JSContextGetGlobalObject(context), key, value, 0, &exception)
    }

    private static func value(_ name: String, context: JSContextRef, global: JSObjectRef) -> JSValueRef? {
        let key = JSStringCreateWithUTF8CString(name)
        defer { JSStringRelease(key) }
        var exception: JSValueRef?
        let value = JSObjectGetProperty(context, global, key, &exception)
        guard exception == nil, let value, JSValueIsUndefined(context, value) == false else { return nil }
        return value
    }

    private static func jsonObject(from value: JSValueRef, context: JSContextRef) -> [String: Any]? {
        var exception: JSValueRef?
        guard let string = JSValueCreateJSONString(context, value, 0, &exception), exception == nil else {
            return nil
        }
        defer { JSStringRelease(string) }
        let data = Data(utf8(from: string).utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func utf8(from value: JSStringRef) -> String {
        let size = JSStringGetMaximumUTF8CStringSize(value)
        guard size > 1 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        let written = JSStringGetUTF8CString(value, &buffer, size)
        guard written > 1 else { return "" }
        let bytes = buffer[0..<(written - 1)].map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    private static func string(from value: JSValue) -> String {
        value.toString() ?? ""
    }
}

/// One script failure, reported as an engine diagnostic rather than breaking the exchange.
struct ScriptError: Error, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Collects `console.log` output and hands it to the engine's diagnostics.
private final class ScriptLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let sink: (String) -> Void

    init(_ sink: @escaping (String) -> Void) {
        self.sink = sink
    }

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func flush() {
        lock.lock()
        let pending = lines
        lines.removeAll()
        lock.unlock()
        for line in pending { sink("script: \(line)") }
    }
}
