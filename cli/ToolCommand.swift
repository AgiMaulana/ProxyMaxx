import Foundation
import FlowKit
import RuleKit
import CertKit
import SystemKit

/// The tool-control half of the parity surface: system proxy, the "where do I point a
/// device" endpoint, the Map Local master switch, and session clearing. Each maps to a
/// command the shipped `proxymaxx-cli` has, and each acts on the same state the app does —
/// the live engine over `CommandIPC`, or the shared rule file.
enum ToolCommand {
    /// `proxymaxx-cli proxy on|off|status`
    static func proxy(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first else {
            throw CLIError("proxy needs an action (on|off|status)")
        }
        switch action {
        case "status":
            // `currentWebProxy` returns an optional tuple; `?? nil` flattens the double
            // optional that `try?` adds so `enabled` reads off a single check.
            let current = (try? SystemProxy.currentWebProxy()) ?? nil
            print(json([
                "enabled": current != nil,
                "host": current?.host ?? "127.0.0.1",
                "port": current?.port ?? activePort(),
            ]))
        case "on":
            try enableSystemProxy(arguments)
        case "off":
            try SystemProxy.disable()
            note("system proxy turned off on every network service")
        default:
            throw CLIError("proxy action must be on, off or status")
        }
    }

    /// `proxymaxx-cli proxy-host` — the address a device or script should use, as JSON.
    /// Matches the shipped command's `{"ip":…,"port":…}` shape so existing scripts keep
    /// working; falls back to loopback when there is no LAN address to hand out.
    static func proxyHost(_ arguments: Arguments) {
        let ip = AndroidToolchain.lanIPv4Address() ?? "127.0.0.1"
        print(json(["ip": ip, "port": activePort()]))
    }

    /// `proxymaxx-cli maplocal on|off` — the Map Local master switch, and the same command the
    /// shipped CLI exposes under this exact name.
    static func maplocal(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first, action == "on" || action == "off" else {
            throw CLIError("maplocal needs on or off")
        }
        try await RulesCommand.setToolSwitch(fileTool: "map-local", enabled: action == "on", arguments: arguments)
        note("map local \(action == "on" ? "enabled" : "disabled")")
    }

    /// `proxymaxx-cli reverse-proxy on|off` — the Reverse Proxy master switch. The
    /// entries themselves live in `rules reverse-proxy`, like every other tool.
    static func reverseProxy(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first, action == "on" || action == "off" else {
            throw CLIError("reverse-proxy needs on or off", hint: "list the entries with `rules reverse-proxy list`")
        }
        try await RulesCommand.setToolSwitch(
            fileTool: "reverse-proxy", enabled: action == "on", arguments: arguments
        )
        note("reverse proxy \(action == "on" ? "enabled" : "disabled")")
    }

    /// `proxymaxx-cli dns-spoofing on|off` — the DNS Spoofing master switch. The rules
    /// themselves live in `rules dns-spoofing`, like every other tool.
    static func dnsSpoofing(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first, action == "on" || action == "off" else {
            throw CLIError("dns-spoofing needs on or off", hint: "list the rules with `rules dns-spoofing list`")
        }
        try await RulesCommand.setToolSwitch(
            fileTool: "dns-spoofing", enabled: action == "on", arguments: arguments
        )
        note("dns spoofing \(action == "on" ? "enabled" : "disabled")")
    }

    /// `proxymaxx-cli throttling on|off` — the Network Throttling master switch. The rules
    /// themselves live in `rules throttling`, like every other tool.
    static func throttling(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first, action == "on" || action == "off" else {
            throw CLIError("throttling needs on or off", hint: "list the rules with `rules throttling list`")
        }
        try await RulesCommand.setToolSwitch(
            fileTool: "throttling", enabled: action == "on", arguments: arguments
        )
        note("network throttling \(action == "on" ? "enabled" : "disabled")")
    }

    /// `proxymaxx-cli scripting on|off` — the scripting master switch. The rules
    /// themselves live in `rules scripting`, like every other tool.
    static func scripting(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first, action == "on" || action == "off" else {
            throw CLIError("scripting needs on or off", hint: "list the rules with `rules scripting list`")
        }
        try await RulesCommand.setToolSwitch(
            fileTool: "scripting", enabled: action == "on", arguments: arguments
        )
        note("scripting \(action == "on" ? "enabled" : "disabled")")
    }

    /// `proxymaxx-cli breakpoint on|off|list|get|resume|respond|abort`
    static func breakpoint(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first else {
            throw CLIError("breakpoint needs an action (on|off|list|get|resume|respond|abort)")
        }
        let rest = arguments.after(action)
        switch action {
        case "on", "off":
            try await RulesCommand.setToolSwitch(
                fileTool: "breakpoint", enabled: action == "on", arguments: rest
            )
            note("breakpoint \(action == "on" ? "enabled" : "disabled")")
        case "list":
            let result = try deliverLiveBreakpoint(CommandIPC.Message(op: .breakpointList))
            let pauses = result.breakpointPauses ?? []
            RulesEnvelope.emit(
                tool: "breakpoint",
                action: "list",
                data: ["paused": pauses.map(pauseObject)]
            )
        case "get":
            guard let id = rest.positional.first, UUID(uuidString: id) != nil else {
                RulesEnvelope.fail(tool: "breakpoint", action: "get", code: "invalid_input", message: "get needs a paused exchange id")
            }
            let result = try deliverLiveBreakpoint(CommandIPC.Message(op: .breakpointGet, targetID: id))
            guard let pause = result.breakpointPause else {
                RulesEnvelope.fail(tool: "breakpoint", action: "get", code: "not_found", message: "no paused exchange with id \(id)")
            }
            RulesEnvelope.emit(tool: "breakpoint", action: "get", data: pauseObject(pause))
        case "resume":
            guard let id = rest.positional.first, UUID(uuidString: id) != nil else {
                RulesEnvelope.fail(tool: "breakpoint", action: "resume", code: "invalid_input", message: "resume needs a paused exchange id")
            }
            let current = try deliverLiveBreakpoint(CommandIPC.Message(op: .breakpointGet, targetID: id)).breakpointPause
            guard let current else {
                RulesEnvelope.fail(tool: "breakpoint", action: "resume", code: "not_found", message: "no paused exchange with id \(id)")
            }
            var editedRequest: HTTPRequest?
            var editedResponse: HTTPResponse?
            switch current.phase {
            case .request:
                if hasRequestEdits(rest) {
                    editedRequest = try applyRequestEdits(rest, to: current.request)
                }
            case .response:
                if hasResponseEdits(rest), let original = current.response {
                    editedResponse = try applyResponseEdits(rest, to: original)
                }
            case .tunnel:
                break
            }
            _ = try deliverLiveBreakpoint(
                CommandIPC.Message(op: .breakpointResume, editedRequest: editedRequest, editedResponse: editedResponse, targetID: id)
            )
            RulesEnvelope.emit(tool: "breakpoint", action: "resume", data: ["id": id, "phase": current.phase.rawValue])
        case "respond":
            guard let id = rest.positional.first, UUID(uuidString: id) != nil else {
                RulesEnvelope.fail(tool: "breakpoint", action: "respond", code: "invalid_input", message: "respond needs a paused exchange id")
            }
            let response = try applyResponseEdits(rest, to: HTTPResponse(statusCode: 200))
            _ = try deliverLiveBreakpoint(
                CommandIPC.Message(op: .breakpointRespond, editedResponse: response, targetID: id)
            )
            RulesEnvelope.emit(tool: "breakpoint", action: "respond", data: ["id": id, "status": response.statusCode])
        case "abort":
            guard let id = rest.positional.first, UUID(uuidString: id) != nil else {
                RulesEnvelope.fail(tool: "breakpoint", action: "abort", code: "invalid_input", message: "abort needs a paused exchange id")
            }
            _ = try deliverLiveBreakpoint(CommandIPC.Message(op: .breakpointAbort, targetID: id))
            RulesEnvelope.emit(tool: "breakpoint", action: "abort", data: ["id": id])
        default:
            throw CLIError("breakpoint has no '\(action)' action", hint: "on|off|list|get|resume|respond|abort")
        }
    }

    private static func deliverLiveBreakpoint(_ message: CommandIPC.Message) throws -> CommandIPC.Result {
        guard ProxyRegistry.read() != nil else {
            throw CLIError("no proxy is running — start the app or `proxymaxx-cli serve` first")
        }
        guard let result = CommandIPC.request(message, timeout: 8) else {
            throw CLIError("the running proxy did not respond within 8s")
        }
        guard result.ok else {
            throw CLIError(result.error ?? "breakpoint command rejected")
        }
        return result
    }

    private static func hasRequestEdits(_ arguments: Arguments) -> Bool {
        arguments.value("method") != nil
            || arguments.value("url") != nil
            || !arguments.allValues("H").isEmpty
            || arguments.value("body") != nil
            || arguments.value("body-file") != nil
    }

    private static func hasResponseEdits(_ arguments: Arguments) -> Bool {
        arguments.value("status") != nil
            || !arguments.allValues("H").isEmpty
            || arguments.value("body") != nil
            || arguments.value("body-file") != nil
    }

    private static func applyRequestEdits(_ arguments: Arguments, to original: HTTPRequest) throws -> HTTPRequest {
        var req = original
        if let method = arguments.value("method"), !method.isEmpty {
            req.method = method.uppercased()
        }
        if let rawURL = arguments.value("url") {
            guard let components = URLComponents(string: rawURL),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host, !host.isEmpty
            else {
                throw CLIError("--url must be a valid http:// or https:// URL")
            }
            req.scheme = scheme
            req.host = host
            req.port = components.port ?? (scheme == "https" ? 443 : 80)
            var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery, !query.isEmpty {
                path += "?\(query)"
            }
            req.path = path
        }
        for headerLine in arguments.allValues("H") {
            guard let colon = headerLine.firstIndex(of: ":") else {
                throw CLIError("-H must be 'Name: value'")
            }
            let name = String(headerLine[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(headerLine[headerLine.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            req.headers.set(name: name, value: value)
        }
        if let body = try readOptionalBody(arguments) {
            req.body = body
        }
        return req
    }

    private static func applyResponseEdits(_ arguments: Arguments, to original: HTTPResponse) throws -> HTTPResponse {
        var resp = original
        if let rawStatus = arguments.value("status") {
            guard let code = Int(rawStatus), (100...599).contains(code) else {
                throw CLIError("--status must be between 100 and 599")
            }
            resp.statusCode = code
        }
        for headerLine in arguments.allValues("H") {
            guard let colon = headerLine.firstIndex(of: ":") else {
                throw CLIError("-H must be 'Name: value'")
            }
            let name = String(headerLine[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(headerLine[headerLine.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            resp.headers.set(name: name, value: value)
        }
        if let body = try readOptionalBody(arguments) {
            resp.headers.remove(name: "Content-Encoding")
            resp.body = body
        }
        return resp
    }

    private static func readOptionalBody(_ arguments: Arguments) throws -> Data? {
        if let body = arguments.value("body") {
            return Data(body.utf8)
        }
        if let path = arguments.value("body-file") {
            let expanded = (path as NSString).expandingTildeInPath
            guard let data = FileManager.default.contents(atPath: expanded) else {
                throw CLIError("cannot read body file at \(expanded)")
            }
            return data
        }
        return nil
    }

    private static func pauseObject(_ pause: BreakpointPauseSnapshot) -> [String: Any] {
        var object: [String: Any] = [
            "id": pause.id.uuidString,
            "rule_name": pause.ruleName,
            "phase": pause.phase.rawValue,
            "request": [
                "method": pause.request.method,
                "url": pause.request.urlString,
                "headers": pause.request.headers.entries.map { ["name": $0.name, "value": $0.value] },
                "body": String(data: pause.request.body, encoding: .utf8) ?? pause.request.body.base64EncodedString(),
            ],
        ]
        if let flowID = pause.flowID {
            object["flow_id"] = flowID.uuidString
        }
        if let response = pause.response {
            object["response"] = [
                "status": response.statusCode,
                "headers": response.headers.entries.map { ["name": $0.name, "value": $0.value] },
                "body": String(data: response.decodedBody, encoding: .utf8) ?? response.body.base64EncodedString(),
            ]
        }
        return object
    }

    /// `proxymaxx-cli clear-session` — empty the app's captured flows. Over IPC when the app
    /// owns the engine; a headless `serve` keeps no session, so there is nothing to clear.
    static func clearSession() async throws {
        guard RuleCommand.appOwned() else {
            note("nothing to clear: a headless `proxymaxx-cli serve` streams flows and keeps no session")
            return
        }
        _ = try await RuleCommand.deliver(.clearSession)
        note("session cleared in the app")
    }

    /// A tool the shipped CLI has but this build does not implement yet. Report it in the
    /// same shape as a real failure so an agent's error handling does not fork.
    static func unsupported(_ tool: String, reason: String) -> Never {
        RulesEnvelope.fail(tool: tool, action: "info", code: "unsupported", message: reason)
    }

    // MARK: - Helpers

    private static func enableSystemProxy(_ arguments: Arguments) throws {
        // The app refuses to route the machine through the proxy until the root CA is
        // trusted; doing it here too keeps the CLI from being the one way to break HTTPS.
        let authority = try CertificateStorage.loadOrCreate()
        guard CertificateTrust.isInstalled(commonName: authority.commonName) else {
            throw CLIError("the root CA is not trusted yet — run `proxymaxx-cli cert install` first", hint: "enabling the system proxy without it makes every HTTPS connection fail")
        }
        let port = arguments.value("port").flatMap(Int.init) ?? activePort()
        try SystemProxy.enable(host: "127.0.0.1", port: port)
        note("system proxy on for every network service → 127.0.0.1:\(port)")
    }

    /// The port a client should target: the running engine's, whichever owns it, else the
    /// default the app stores. Read from the registry so the CLI and the app agree.
    private static func activePort() -> Int {
        if let owner = ProxyRegistry.read() { return owner.httpPort }
        return 9090
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
