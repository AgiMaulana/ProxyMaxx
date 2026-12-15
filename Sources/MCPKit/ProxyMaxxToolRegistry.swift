import Foundation

/// Translates ProxyMaxx's headless `proxymaxx-cli` surface into MCP tools and JSON schemas.
public struct ProxyMaxxToolRegistry: Sendable {
    public let runner: CLIRunning
    public let defaultRulesPath: String?
    public let defaultSessionLogPath: String?

    public init(
        runner: CLIRunning,
        defaultRulesPath: String? = nil,
        defaultSessionLogPath: String? = nil
    ) {
        self.runner = runner
        self.defaultRulesPath = defaultRulesPath
        self.defaultSessionLogPath = defaultSessionLogPath
    }

    public var tools: [MCPToolDefinition] {
        [
            MCPToolDefinition(
                name: "proxy_status",
                description: "Check whether a ProxyMaxx proxy engine is currently running, which process owns it (app or cli), its PID, HTTP port, SOCKS5 port, and start time.",
                inputSchema: Self.schema(properties: [:]),
                annotations: MCPToolAnnotations(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "proxy_start",
                description: "Start the headless ProxyMaxx MITM proxy engine in the background (serve --detach). Returns owner, PID, and bound ports. If an engine is already running, returns its status instead of failing.",
                inputSchema: Self.schema(properties: [
                    "port": Self.intProp("HTTP proxy listen port (1-65535, default 9090)."),
                    "socks_port": Self.intProp("Optional SOCKS5 listen port (1-65535)."),
                    "upstream_socks": Self.stringProp("Route every origin dial through another SOCKS5 proxy (host:port or host)."),
                    "rules_path": Self.stringProp("Path to rules.json (defaults to ProxyMaxx Application Support rules.json)."),
                    "out": Self.stringProp("Path to session NDJSON log file."),
                    "flow_mode": Self.enumProp(["summary", "full"], "Flow detail mode for stream lines (default summary)."),
                    "http2": Self.boolProp("Enable HTTP/2 tunnel decoding (default true; pass false to relay opaque h2 tunnels)."),
                    "client_h2": Self.boolProp("Serve HTTP/2 (h2c prior knowledge) on the direct client leg (default false)."),
                ]),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true)
            ),
            MCPToolDefinition(
                name: "proxy_stop",
                description: "Stop the running ProxyMaxx proxy engine (CLI or GUI app). Idempotent: succeeds even when no proxy is running and repairs stale macOS system proxy settings.",
                inputSchema: Self.schema(properties: [
                    "force": Self.boolProp("Send SIGKILL immediately instead of graceful SIGTERM."),
                ]),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "system_proxy",
                description: "Inspect or toggle the macOS system HTTP/HTTPS proxy across all network services. Enabling requires the ProxyMaxx Root CA to be trusted first.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["status", "on", "off"], "Action to perform."),
                        "port": Self.intProp("Proxy port to configure when action is 'on' (defaults to active proxy port or 9090)."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "proxy_host",
                description: "Get this Mac's LAN IPv4 address and active ProxyMaxx port for configuring mobile devices, emulators, or external clients.",
                inputSchema: Self.schema(properties: [:]),
                annotations: MCPToolAnnotations(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "flows_list",
                description: "Query captured HTTP/HTTPS/HTTP2/WebSocket flows from the session log with filters and format selection. Defaults to limit=50 and flow_mode='summary'; pass flow_mode='full' for headers, decoded bodies, and WebSocket frames.",
                inputSchema: Self.schema(properties: [
                    "filter": Self.stringProp("Free-text filter matching URL, host, method, or status."),
                    "method": Self.enumProp(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "CONNECT"], "Filter by HTTP method."),
                    "host": Self.stringProp("Filter by exact domain/host (mutually exclusive with app, connection, pinned, saved)."),
                    "app": Self.stringProp("Filter by client app name, bundle identifier, or executable path (mutually exclusive with host, connection, pinned, saved)."),
                    "connection": Self.intProp("Filter by decoded HTTP/2 connection number (mutually exclusive with host, app, pinned, saved)."),
                    "pinned": Self.boolProp("Only include pinned flows (mutually exclusive with host, app, connection, saved)."),
                    "saved": Self.boolProp("Only include saved flows (mutually exclusive with host, app, connection, pinned)."),
                    "errors_only": Self.boolProp("Only include HTTP 4xx/5xx responses or transport errors."),
                    "http2": Self.boolProp("Only include HTTP/2 flows."),
                    "since": Self.stringProp("Only include flows captured within this window (e.g. '30s', '5m', '2h', '1d', or seconds)."),
                    "limit": Self.intProp("Maximum number of newest flows to return (default 50 for json/text)."),
                    "flow_mode": Self.enumProp(["summary", "full"], "Include summary fields only or full headers, bodies, and WebSocket frames."),
                    "out": Self.stringProp("Path to session NDJSON log file."),
                    "format": Self.enumProp(["json", "text", "har"], "Output format (default json)."),
                    "output_path": Self.stringProp("Optional file path to write HAR output when format is 'har'."),
                ]),
                annotations: MCPToolAnnotations(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "flows_diff",
                description: "Compare two captured flows from the session log (by flow UUID or UUID prefix), two .har archive entries, or one of each. Returns unified diff, JSON diff, or summary. Identical flows return a non-error result.",
                inputSchema: Self.schema(properties: [
                    "id_a": Self.stringProp("Left flow UUID or prefix from the session log."),
                    "id_b": Self.stringProp("Right flow UUID or prefix from the session log."),
                    "file_a": Self.stringProp("Left .har file path."),
                    "file_b": Self.stringProp("Right .har file path."),
                    "entry_a": Self.intProp("1-based entry index in file_a (defaults to 1)."),
                    "entry_b": Self.intProp("1-based entry index in file_b (defaults to 1)."),
                    "format": Self.enumProp(["unified", "json", "summary"], "Diff output format (default unified)."),
                    "body_lines": Self.intProp("Maximum body diff lines to render."),
                    "out": Self.stringProp("Path to session NDJSON log file."),
                ]),
                annotations: MCPToolAnnotations(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "clear_session",
                description: "Clear captured flows in the running ProxyMaxx GUI app session.",
                inputSchema: Self.schema(properties: [:]),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "compose_send",
                description: "Send an ad-hoc HTTP/HTTPS request or run a saved compose request, optionally routed through the running proxy (via_proxy=true), and return the captured exchange.",
                inputSchema: Self.schema(properties: [
                    "url": Self.stringProp("Target URL (required unless 'saved' is provided)."),
                    "saved": Self.stringProp("Name of a saved compose request to execute."),
                    "method": Self.stringProp("HTTP method (default GET)."),
                    "headers": Self.stringMapProp("Request headers as a JSON object mapping header name to value."),
                    "body": Self.stringProp("UTF-8 request body string."),
                    "body_file": Self.stringProp("Path to a file whose bytes are sent as the request body."),
                    "via_proxy": Self.boolProp("Route through the running ProxyMaxx proxy so rules and capture apply (default false)."),
                    "port": Self.intProp("Proxy port when via_proxy is true."),
                    "timeout": Self.numberProp("Request timeout in seconds (default 60)."),
                    "format": Self.enumProp(["full", "json", "text"], "Response output detail (default full)."),
                ]),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true)
            ),
            MCPToolDefinition(
                name: "compose_saved",
                description: "Manage saved compose requests in compose.json (shared with the GUI Compose window): list, save, or delete.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["list", "save", "delete"], "Action to perform."),
                        "name": Self.stringProp("Saved request name (required for save and delete)."),
                        "url": Self.stringProp("Request URL (required for save)."),
                        "method": Self.stringProp("HTTP method (default GET, for save)."),
                        "headers": Self.stringMapProp("Request headers as a JSON object (for save)."),
                        "body": Self.stringProp("Request body string (for save)."),
                        "body_file": Self.stringProp("Path to request body file (for save)."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "rules_manage",
                description: """
                    Manage ProxyMaxx rules across all tools (map-local, map-remote, block-list, allow-list, protobuf, reverse-proxy, dns-spoofing, throttling, scripting, breakpoint, websocket, ssl-proxying). Changes apply live to the running GUI app or CLI proxy. Pass action='enable' or 'disable' without 'id' to toggle the tool's master switch. For create/update, pass fields inside 'rule': shared fields are url, name, method, match (contains|wildcard|regex|exact), include_subpaths, enabled; tool-specific fields include path/kind/delay_ms (map-local), scheme/host/port/path/preserve_host (map-remote), status/body (block-list), requestMessageType/responseMessageType/payloadMode (protobuf), local_port/host/port/scheme/preserve_host/client_certificate/client_key (reverse-proxy), host/target (dns-spoofing), download_kbps/upload_kbps/latency or download_bytes_per_second/upload_bytes_per_second/latency_ms (throttling), request_script/response_script (scripting), break_on_request/break_on_response (breakpoint), direction/opcode/script (websocket), list/pattern (ssl-proxying). The websocket tool scripts the frames of a connection whose handshake matched: return nothing to forward unchanged, {forward:false} to drop, {payload:\"...\"} to rewrite, or {send:{opcode,payload}} to write a synthetic frame.
                    """,
                inputSchema: Self.schema(
                    properties: [
                        "tool": Self.enumProp(
                            [
                                "map-local", "map-remote", "block-list", "allow-list",
                                "protobuf", "reverse-proxy", "dns-spoofing", "throttling",
                                "scripting", "breakpoint", "websocket", "ssl-proxying",
                            ],
                            "Rule tool to manage."
                        ),
                        "action": Self.enumProp(
                            ["list", "get", "create", "update", "delete", "enable", "disable"],
                            "Operation to perform."
                        ),
                        "id": Self.stringProp("Rule UUID (required for get, update, delete; optional for enable/disable)."),
                        "enabled": Self.boolProp("Filter by enabled state on list, or set rule enabled state on create/update."),
                        "rules_path": Self.stringProp("Optional path to rules.json."),
                        "rule": Self.objectProp("Rule fields for create or update (and list/pattern for ssl-proxying)."),
                    ],
                    required: ["tool", "action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "breakpoint_control",
                description: "Inspect and resolve live HTTP/HTTPS/tunnel exchanges currently paused by Breakpoint rules (list, get, resume, respond, abort).",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["list", "get", "resume", "respond", "abort"], "Breakpoint control action."),
                        "id": Self.stringProp("Paused exchange UUID (required for get, resume, respond, abort)."),
                        "method": Self.stringProp("Override request HTTP method when resuming a request pause."),
                        "url": Self.stringProp("Override request URL when resuming a request pause."),
                        "status": Self.intProp("Override HTTP status code (100-599) when resuming a response pause or mocking with respond."),
                        "headers": Self.stringMapProp("Headers to set/override as a JSON object."),
                        "body": Self.stringProp("Override body string on resume or respond."),
                        "body_file": Self.stringProp("Path to body file on resume or respond."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "websocket_control",
                description: "Inspect open WebSocket connections and push a frame into one, addressed by the flow id of its handshake. A push is the only way to send bytes the origin never sent: 'server' direction writes a server frame toward the client, 'client' writes toward the origin, and the relay masks per RFC 6455. Injected frames are recorded on the flow as injected.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["list", "push"], "WebSocket control action."),
                        "flow_id": Self.stringProp("Flow UUID of the WebSocket handshake (from `list` or flows_list); required for push."),
                        "direction": Self.enumProp(["server", "client"], "Which end produces the pushed frame: server (toward the client) or client (toward the origin)."),
                        "opcode": Self.enumProp(["text", "binary", "ping", "pong", "close"], "Frame opcode for push."),
                        "body": Self.stringProp("UTF-8 frame payload for push."),
                        "body_file": Self.stringProp("Path to a binary frame payload for push."),
                        "body_base64": Self.stringProp("Base64 frame payload for push."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "bundle_manage",
                description: "Manage portable Map Local ZIP bundles (list, show, import, export, activate, deactivate, remove).",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["list", "show", "import", "export", "activate", "deactivate", "remove"], "Bundle operation."),
                        "selector": Self.stringProp("Bundle name, UUID, or slug (required for show, activate, deactivate, remove; optional for export)."),
                        "path": Self.stringProp("ZIP file path (required for import and export)."),
                        "activate": Self.boolProp("Activate immediately after importing (for import)."),
                        "include": Self.arrayProp(Self.stringProp("Rule name, URL, or UUID."), "Rule selectors for a fresh export."),
                        "name": Self.stringProp("Bundle name for a fresh export."),
                        "rules_path": Self.stringProp("Optional path to rules.json."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "protobuf_schemas",
                description: "Manage imported .desc Protobuf descriptor sets used to decode binary gRPC and Protobuf payloads (list, import, delete).",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["list", "import", "delete"], "Schema operation."),
                        "path": Self.stringProp("Path to a .desc file produced by protoc --descriptor_set_out (required for import)."),
                        "file_name": Self.stringProp("Imported schema filename to delete (required for delete)."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "rule_import_har",
                description: "Import a .har HTTP Archive into Map Local rules (each matching entry becomes a full HTTP/1.1 response file).",
                inputSchema: Self.schema(
                    properties: [
                        "path": Self.stringProp("Path to the .har file to import."),
                        "include_non_success": Self.boolProp("Include non-2xx responses in addition to 2xx entries."),
                        "dry_run": Self.boolProp("Preview what would be imported without writing rules or files."),
                        "rules_path": Self.stringProp("Optional path to rules.json."),
                    ],
                    required: ["path"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "cert_manage",
                description: "Inspect, install/trust into the macOS user trust domain (no admin password needed), uninstall, or export the ProxyMaxx Root CA certificate.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["status", "install", "uninstall", "export"], "Certificate action."),
                        "out": Self.stringProp("Destination file path (required for export)."),
                        "pem": Self.boolProp("Export in PEM format instead of DER (for export)."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "android_manage",
                description: "List attached Android devices/emulators and inspect, install, or revert ProxyMaxx Root CA and VPN tunnel setup over adb.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["devices", "status", "install", "revert"], "Android toolchain action."),
                        "serial": Self.stringProp("Target adb device serial (defaults to first emulator, else first device)."),
                        "mode": Self.enumProp(["auto", "google-apis", "play-magisk", "manual"], "Install strategy for 'install'."),
                        "magisk": Self.boolProp("Explicitly consent to the bundled Magisk route on Google Play AVDs."),
                        "no_magisk": Self.boolProp("Refuse Magisk on install or skip Magisk boot restore on revert."),
                        "certificate_only": Self.boolProp("Reinstall only the system CA certificate after an emulator reboot."),
                        "include_physical": Self.boolProp("Allow modifying a physical Android device."),
                    ],
                    required: ["action"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "config_transfer",
                description: "Export or import the full ProxyMaxx rules configuration JSON file.",
                inputSchema: Self.schema(
                    properties: [
                        "action": Self.enumProp(["export", "import"], "Transfer operation."),
                        "path": Self.stringProp("Destination JSON path for export or source JSON path for import."),
                        "mode": Self.stringProp("For export: 'all' or 'enabledRules'. For import: 'append' or 'override'."),
                        "rules_path": Self.stringProp("Optional path to rules.json."),
                    ],
                    required: ["action", "path"]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false)
            ),
            MCPToolDefinition(
                name: "proxy_info",
                description: "Inspect ProxyMaxx installation details, data/config file paths, or recent local diagnostic logs.",
                inputSchema: Self.schema(
                    properties: [
                        "section": Self.enumProp(["all", "version", "paths", "logs"], "Which diagnostic section to return (default all)."),
                    ]
                ),
                annotations: MCPToolAnnotations(readOnlyHint: true, idempotentHint: true, openWorldHint: false)
            ),
        ]
    }

    public func hasTool(named name: String) -> Bool {
        tools.contains { $0.name == name }
    }

    public func callTool(name: String, arguments: [String: JSONValue]) async throws -> MCPToolResult {
        switch name {
        case "proxy_status":
            return try await runJSONCommand(["status"])
        case "proxy_start":
            return try await callProxyStart(arguments)
        case "proxy_stop":
            return try await callProxyStop(arguments)
        case "system_proxy":
            return try await callSystemProxy(arguments)
        case "proxy_host":
            return try await runJSONCommand(["proxy-host"])
        case "flows_list":
            return try await callFlowsList(arguments)
        case "flows_diff":
            return try await callFlowsDiff(arguments)
        case "clear_session":
            return try await runActionCommand(["clear-session"], action: "clear_session")
        case "compose_send":
            return try await callComposeSend(arguments)
        case "compose_saved":
            return try await callComposeSaved(arguments)
        case "rules_manage":
            return try await callRulesManage(arguments)
        case "breakpoint_control":
            return try await callBreakpointControl(arguments)
        case "websocket_control":
            return try await callWebSocketControl(arguments)
        case "bundle_manage":
            return try await callBundleManage(arguments)
        case "protobuf_schemas":
            return try await callProtobufSchemas(arguments)
        case "rule_import_har":
            return try await callRuleImportHAR(arguments)
        case "cert_manage":
            return try await callCertManage(arguments)
        case "android_manage":
            return try await callAndroidManage(arguments)
        case "config_transfer":
            return try await callConfigTransfer(arguments)
        case "proxy_info":
            return try await callProxyInfo(arguments)
        default:
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Unknown tool '\(name)'")
        }
    }

    // MARK: - Tool handlers

    private func callProxyStart(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var cliArgs = ["serve", "--detach"]
        if let port = arguments["port"]?.intValue {
            cliArgs += ["--port", String(port)]
        }
        if let socksPort = arguments["socks_port"]?.intValue {
            cliArgs += ["--socks-port", String(socksPort)]
        }
        if let upstream = nonEmptyString(arguments["upstream_socks"]) {
            cliArgs += ["--upstream-socks", upstream]
        }
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }
        if let out = resolvedOutPath(arguments) {
            cliArgs += ["--out", out]
        }
        if let flowMode = nonEmptyString(arguments["flow_mode"]) {
            cliArgs += ["--flow-mode", flowMode]
        }
        if let http2 = arguments["http2"]?.boolValue {
            cliArgs.append(http2 ? "--http2" : "--no-http2")
        }
        if arguments["client_h2"]?.boolValue == true {
            cliArgs.append("--client-h2")
        }

        let output = try await runner.run(arguments: cliArgs, stdin: nil, timeout: 25)
        if output.exitCode == 3 {
            let statusOutput = try await runner.run(arguments: ["status"])
            if statusOutput.exitCode == 0,
               var object = (try? JSONValue.decode(from: statusOutput.stdout))?.objectValue {
                object["alreadyRunning"] = .bool(true)
                return .json(.object(object))
            }
            return .text(cleanMessage(from: output.stderr).isEmpty ? "Proxy is already running." : cleanMessage(from: output.stderr))
        }
        return formatCLIOutput(output)
    }

    private func callProxyStop(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var cliArgs = ["stop"]
        if arguments["force"]?.boolValue == true {
            cliArgs.append("--force")
        }
        return try await runJSONCommand(cliArgs)
    }

    private func callSystemProxy(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["proxy", action]
        if action == "on", let port = arguments["port"]?.intValue {
            cliArgs += ["--port", String(port)]
        }
        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else {
            return errorResult(from: output)
        }
        if let decoded = try? JSONValue.decode(from: output.stdout) {
            return .json(decoded)
        }
        return .json(.object([
            "ok": true,
            "action": .string(action),
            "message": .string(cleanMessage(from: output.stderr)),
        ]))
    }

    private func callFlowsList(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let format = nonEmptyString(arguments["format"]) ?? "json"
        var cliArgs = ["flows"]
        if let filter = nonEmptyString(arguments["filter"]) { cliArgs += ["--filter", filter] }
        if let method = nonEmptyString(arguments["method"]) { cliArgs += ["--method", method] }
        if let host = nonEmptyString(arguments["host"]) { cliArgs += ["--host", host] }
        if let app = nonEmptyString(arguments["app"]) { cliArgs += ["--app", app] }
        if let connection = arguments["connection"]?.intValue { cliArgs += ["--connection", String(connection)] }
        if arguments["pinned"]?.boolValue == true { cliArgs.append("--pinned") }
        if arguments["saved"]?.boolValue == true { cliArgs.append("--saved") }
        if arguments["errors_only"]?.boolValue == true { cliArgs.append("--errors-only") }
        if arguments["http2"]?.boolValue == true { cliArgs.append("--http2") }
        if let since = nonEmptyString(arguments["since"]) { cliArgs += ["--since", since] }

        if let explicitLimit = arguments["limit"]?.intValue {
            cliArgs += ["--limit", String(explicitLimit)]
        } else if format != "har" {
            cliArgs += ["--limit", "50"]
        }

        if let flowMode = nonEmptyString(arguments["flow_mode"]) {
            cliArgs += ["--flow-mode", flowMode]
        }
        if let out = resolvedOutPath(arguments) {
            cliArgs += ["--out", out]
        }

        switch format {
        case "text":
            cliArgs.append("--text")
            let output = try await runner.run(arguments: cliArgs)
            guard output.exitCode == 0 else { return errorResult(from: output) }
            let trimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return .text(trimmed.isEmpty ? "No matching flows." : trimmed)
        case "har":
            cliArgs += ["--format", "har"]
            if let outputPath = nonEmptyString(arguments["output_path"]) {
                cliArgs += ["--output", outputPath]
            }
            let output = try await runner.run(arguments: cliArgs)
            guard output.exitCode == 0 else { return errorResult(from: output) }
            if let outputPath = nonEmptyString(arguments["output_path"]) {
                return .json(.object([
                    "ok": true,
                    "output_path": .string(outputPath),
                    "message": .string(cleanMessage(from: output.stderr)),
                ]))
            }
            return .text(output.stdout)
        case "json":
            let output = try await runner.run(arguments: cliArgs)
            guard output.exitCode == 0 else { return errorResult(from: output) }
            let flows = parseNDJSON(output.stdout)
            return .json(.object([
                "count": .int(flows.count),
                "flows": .array(flows),
            ]))
        default:
            return .text("Invalid format '\(format)'; expected json, text, or har.", isError: true)
        }
    }

    private func callFlowsDiff(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var cliArgs = ["flows", "diff"]
        if let idA = nonEmptyString(arguments["id_a"]) { cliArgs.append(idA) }
        if let idB = nonEmptyString(arguments["id_b"]) { cliArgs.append(idB) }
        if let fileA = nonEmptyString(arguments["file_a"]) { cliArgs += ["--file-a", fileA] }
        if let fileB = nonEmptyString(arguments["file_b"]) { cliArgs += ["--file-b", fileB] }
        if let entryA = arguments["entry_a"]?.intValue { cliArgs += ["--entry-a", String(entryA)] }
        if let entryB = arguments["entry_b"]?.intValue { cliArgs += ["--entry-b", String(entryB)] }
        if let format = nonEmptyString(arguments["format"]) { cliArgs += ["--format", format] }
        if let bodyLines = arguments["body_lines"]?.intValue { cliArgs += ["--body-lines", String(bodyLines)] }
        if let out = resolvedOutPath(arguments) { cliArgs += ["--out", out] }

        let output = try await runner.run(arguments: cliArgs)
        let stdoutTrimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrTrimmed = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        // `proxymaxx-cli flows diff` exits 1 when the two captures are identical, with empty stderr.
        let isIdenticalResult = output.exitCode == 1 && stderrTrimmed.isEmpty && !stdoutTrimmed.isEmpty
        guard output.exitCode == 0 || isIdenticalResult else {
            return errorResult(from: output)
        }
        return .text(stdoutTrimmed)
    }

    private func callComposeSend(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        var cliArgs = ["compose"]
        if let saved = nonEmptyString(arguments["saved"]) {
            cliArgs += ["--saved", saved]
        } else if let url = nonEmptyString(arguments["url"]) {
            cliArgs += ["--url", url]
        }
        if let method = nonEmptyString(arguments["method"]) { cliArgs += ["--method", method] }
        if let headers = arguments["headers"]?.objectValue {
            for key in headers.keys.sorted() {
                if let value = headers[key]?.stringValue {
                    cliArgs += ["-H", "\(key): \(value)"]
                }
            }
        }
        if let body = arguments["body"]?.stringValue { cliArgs += ["--body", body] }
        if let bodyFile = nonEmptyString(arguments["body_file"]) { cliArgs += ["--body-file", bodyFile] }
        if arguments["via_proxy"]?.boolValue == true { cliArgs.append("--via-proxy") }
        if let port = arguments["port"]?.intValue { cliArgs += ["--port", String(port)] }
        if let timeout = arguments["timeout"]?.doubleValue { cliArgs += ["--timeout", String(timeout)] }
        let format = nonEmptyString(arguments["format"]) ?? "full"
        cliArgs += ["--format", format]

        let timeout = (arguments["timeout"]?.doubleValue ?? 60) + 15
        let output = try await runner.run(arguments: cliArgs, stdin: nil, timeout: timeout)
        if format == "text" {
            guard output.exitCode == 0 else { return errorResult(from: output) }
            return .text(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let decoded = try? JSONValue.decode(from: output.stdout) {
            return .json(decoded, isError: output.exitCode != 0)
        }
        return formatCLIOutput(output)
    }

    private func callComposeSaved(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        switch action {
        case "list":
            let output = try await runner.run(arguments: ["compose", "list", "--json"])
            guard output.exitCode == 0 else { return errorResult(from: output) }
            let items = (try? JSONValue.decode(from: output.stdout))?.arrayValue ?? []
            return .json(.object([
                "count": .int(items.count),
                "requests": .array(items),
            ]))
        case "save":
            let name = try requiredString(arguments, "name")
            let url = try requiredString(arguments, "url")
            var cliArgs = ["compose", "save", "--name", name, "--url", url]
            if let method = nonEmptyString(arguments["method"]) { cliArgs += ["--method", method] }
            if let headers = arguments["headers"]?.objectValue {
                for key in headers.keys.sorted() {
                    if let value = headers[key]?.stringValue {
                        cliArgs += ["-H", "\(key): \(value)"]
                    }
                }
            }
            if let body = arguments["body"]?.stringValue { cliArgs += ["--body", body] }
            if let bodyFile = nonEmptyString(arguments["body_file"]) { cliArgs += ["--body-file", bodyFile] }
            return try await runActionCommand(cliArgs, action: "save")
        case "delete":
            let name = try requiredString(arguments, "name")
            return try await runActionCommand(["compose", "delete", "--name", name], action: "delete")
        default:
            return .text("Unknown compose_saved action '\(action)'; expected list, save, or delete.", isError: true)
        }
    }

    private func callRulesManage(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let tool = try requiredString(arguments, "tool")
        let action = try requiredString(arguments, "action")
        var cliArgs = ["rules", tool, action]

        if tool == "ssl-proxying" {
            return try await callSSLProxyingRules(action: action, cliArgs: cliArgs, arguments: arguments)
        }

        if let id = nonEmptyString(arguments["id"]) {
            cliArgs.append(id)
        }
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }
        if action == "list", let enabled = arguments["enabled"]?.boolValue {
            cliArgs += ["--enabled", enabled ? "true" : "false"]
        }

        var stdinData: Data?
        if action == "create" || action == "update" {
            var rulePayload = arguments["rule"]?.objectValue ?? [:]
            if rulePayload["enabled"] == nil, let enabled = arguments["enabled"]?.boolValue {
                rulePayload["enabled"] = .bool(enabled)
            }
            if tool == "throttling" {
                if let downKbps = rulePayload["download_kbps"]?.intValue {
                    cliArgs += ["--download-kbps", String(downKbps)]
                }
                if let upKbps = rulePayload["upload_kbps"]?.intValue {
                    cliArgs += ["--upload-kbps", String(upKbps)]
                }
                if let latency = rulePayload["latency"]?.intValue {
                    cliArgs += ["--latency", String(latency)]
                }
            }
            if !rulePayload.isEmpty {
                cliArgs += ["--input", "-"]
                stdinData = try JSONValue.object(rulePayload).encodedData()
            }
        }

        let output = try await runner.run(arguments: cliArgs, stdin: stdinData, timeout: 30)
        return formatCLIOutput(output)
    }

    private func callSSLProxyingRules(
        action: String,
        cliArgs baseArgs: [String],
        arguments: [String: JSONValue]
    ) async throws -> MCPToolResult {
        var cliArgs = baseArgs
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }
        let ruleObject = arguments["rule"]?.objectValue ?? [:]
        if action == "create" || action == "update" || action == "delete" {
            if let list = nonEmptyString(ruleObject["list"]) ?? nonEmptyString(arguments["list"]) {
                cliArgs += ["--list", list]
            }
            if let pattern = nonEmptyString(ruleObject["pattern"]) ?? nonEmptyString(arguments["pattern"]) {
                cliArgs += ["--pattern", pattern]
            }
        }
        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else {
            return formatCLIOutput(output)
        }
        if output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .json(.object([
                "ok": true,
                "tool": "ssl-proxying",
                "action": .string(action),
            ]))
        }
        return formatCLIOutput(output)
    }

    private func callBreakpointControl(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["breakpoint", action]
        if let id = nonEmptyString(arguments["id"]) {
            cliArgs.append(id)
        }
        if let method = nonEmptyString(arguments["method"]) { cliArgs += ["--method", method] }
        if let url = nonEmptyString(arguments["url"]) { cliArgs += ["--url", url] }
        if let status = arguments["status"]?.intValue { cliArgs += ["--status", String(status)] }
        if let headers = arguments["headers"]?.objectValue {
            for key in headers.keys.sorted() {
                if let value = headers[key]?.stringValue {
                    cliArgs += ["-H", "\(key): \(value)"]
                }
            }
        }
        if let body = arguments["body"]?.stringValue { cliArgs += ["--body", body] }
        if let bodyFile = nonEmptyString(arguments["body_file"]) { cliArgs += ["--body-file", bodyFile] }
        return try await runJSONCommand(cliArgs)
    }

    private func callWebSocketControl(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["ws", action]
        switch action {
        case "list":
            break
        case "push":
            cliArgs.append(try requiredString(arguments, "flow_id"))
            if let direction = nonEmptyString(arguments["direction"]) {
                cliArgs += ["--direction", direction]
            }
            if let opcode = nonEmptyString(arguments["opcode"]) {
                cliArgs += ["--opcode", opcode]
            }
            if let body = arguments["body"]?.stringValue { cliArgs += ["--body", body] }
            if let bodyFile = nonEmptyString(arguments["body_file"]) { cliArgs += ["--body-file", bodyFile] }
            if let base64 = nonEmptyString(arguments["body_base64"]) { cliArgs += ["--base64", base64] }
        default:
            return .text("Unknown websocket_control action '\(action)'; expected list or push.", isError: true)
        }
        return try await runJSONCommand(cliArgs)
    }

    private func callBundleManage(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {        let action = try requiredString(arguments, "action")
        var cliArgs = ["bundle", action]
        switch action {
        case "list":
            break
        case "show", "activate", "deactivate", "remove":
            cliArgs.append(try requiredString(arguments, "selector"))
        case "import":
            cliArgs.append(try requiredString(arguments, "path"))
            if arguments["activate"]?.boolValue == true {
                cliArgs.append("--activate")
            }
        case "export":
            if let selector = nonEmptyString(arguments["selector"]) {
                cliArgs.append(selector)
            }
            let path = try requiredString(arguments, "path")
            cliArgs += ["--output", path]
            if let include = arguments["include"]?.arrayValue {
                let names = include.compactMap(\.stringValue).filter { !$0.isEmpty }
                if !names.isEmpty {
                    cliArgs += ["--include", names.joined(separator: ",")]
                }
            }
            if let name = nonEmptyString(arguments["name"]) {
                cliArgs += ["--name", name]
            }
        default:
            return .text("Unknown bundle_manage action '\(action)'.", isError: true)
        }
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }

        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else { return errorResult(from: output) }

        if action == "list" {
            let bundles = parseNDJSON(output.stdout)
            return .json(.object([
                "count": .int(bundles.count),
                "bundles": .array(bundles),
            ]))
        }
        if output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .json(.object([
                "ok": true,
                "action": .string(action),
                "message": .string(cleanMessage(from: output.stderr)),
            ]))
        }
        return formatCLIOutput(output)
    }

    private func callProtobufSchemas(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["protobuf", action]
        switch action {
        case "list":
            break
        case "import":
            cliArgs.append(try requiredString(arguments, "path"))
        case "delete":
            cliArgs.append(try requiredString(arguments, "file_name"))
        default:
            return .text("Unknown protobuf_schemas action '\(action)'.", isError: true)
        }
        return try await runJSONCommand(cliArgs)
    }

    private func callRuleImportHAR(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let path = try requiredString(arguments, "path")
        var cliArgs = ["rule", "import-har", path]
        if arguments["include_non_success"]?.boolValue == true {
            cliArgs.append("--include-non-success")
        }
        if arguments["dry_run"]?.boolValue == true {
            cliArgs.append("--dry-run")
        }
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }

        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else { return errorResult(from: output) }
        let rules = parseNDJSON(output.stdout)
        return .json(.object([
            "count": .int(rules.count),
            "dry_run": .bool(arguments["dry_run"]?.boolValue == true),
            "rules": .array(rules),
        ]))
    }

    private func callCertManage(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["cert", action]
        if action == "export" {
            let out = try requiredString(arguments, "out")
            cliArgs += ["--out", out]
            if arguments["pem"]?.boolValue == true {
                cliArgs.append("--pem")
            }
        }
        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else { return errorResult(from: output) }
        if output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .json(.object([
                "ok": true,
                "action": .string(action),
                "message": .string(cleanMessage(from: output.stderr)),
            ]))
        }
        return formatCLIOutput(output)
    }

    private func callAndroidManage(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        var cliArgs = ["android", action]
        if let serial = nonEmptyString(arguments["serial"]) { cliArgs += ["--serial", serial] }
        if let mode = nonEmptyString(arguments["mode"]) { cliArgs += ["--mode", mode] }
        if arguments["magisk"]?.boolValue == true { cliArgs.append("--magisk") }
        if arguments["no_magisk"]?.boolValue == true { cliArgs.append("--no-magisk") }
        if arguments["certificate_only"]?.boolValue == true { cliArgs.append("--certificate-only") }
        if arguments["include_physical"]?.boolValue == true { cliArgs.append("--include-physical") }

        let timeout: TimeInterval = (action == "install" || action == "revert") ? 300 : 60
        let output = try await runner.run(arguments: cliArgs, stdin: nil, timeout: timeout)
        let lines = parseNDJSON(output.stdout)
        if lines.count > 1, var summary = lines.last?.objectValue {
            summary["steps"] = .array(Array(lines.dropLast()))
            return .json(.object(summary), isError: output.exitCode != 0)
        }
        if let single = lines.first {
            return .json(single, isError: output.exitCode != 0)
        }
        return formatCLIOutput(output)
    }

    private func callConfigTransfer(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let action = try requiredString(arguments, "action")
        let path = try requiredString(arguments, "path")
        var cliArgs: [String]
        switch action {
        case "export":
            cliArgs = ["export", "--output", path]
        case "import":
            cliArgs = ["import", "--input", path]
        default:
            return .text("Unknown config_transfer action '\(action)'; expected export or import.", isError: true)
        }
        if let mode = nonEmptyString(arguments["mode"]) {
            cliArgs += ["--mode", mode]
        }
        if let rulesPath = resolvedRulesPath(arguments) {
            cliArgs += ["--rules", rulesPath]
        }
        return try await runActionCommand(cliArgs, action: action)
    }

    private func callProxyInfo(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let section = nonEmptyString(arguments["section"]) ?? "all"
        switch section {
        case "version":
            return try await runJSONCommand(["version", "--json"])
        case "paths":
            let output = try await runner.run(arguments: ["paths"])
            guard output.exitCode == 0 else { return errorResult(from: output) }
            return .text(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        case "logs":
            let output = try await runner.run(arguments: ["report"])
            guard output.exitCode == 0 else { return errorResult(from: output) }
            let trimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return .text(trimmed.isEmpty ? cleanMessage(from: output.stderr) : trimmed)
        case "all":
            async let versionOut = runner.run(arguments: ["version", "--json"])
            async let pathsOut = runner.run(arguments: ["paths"])
            async let statusOut = runner.run(arguments: ["status"])
            let (v, p, s) = try await (versionOut, pathsOut, statusOut)
            var result: [String: JSONValue] = [:]
            if v.exitCode == 0, let decoded = try? JSONValue.decode(from: v.stdout) {
                result["version"] = decoded
            }
            if s.exitCode == 0, let decoded = try? JSONValue.decode(from: s.stdout) {
                result["status"] = decoded
            }
            if p.exitCode == 0 {
                result["paths"] = .string(p.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return .json(.object(result))
        default:
            return .text("Unknown proxy_info section '\(section)'; expected all, version, paths, or logs.", isError: true)
        }
    }

    // MARK: - Helpers

    private func runJSONCommand(_ cliArgs: [String]) async throws -> MCPToolResult {
        let output = try await runner.run(arguments: cliArgs)
        return formatCLIOutput(output)
    }

    private func runActionCommand(_ cliArgs: [String], action: String) async throws -> MCPToolResult {
        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else { return errorResult(from: output) }
        return .json(.object([
            "ok": true,
            "action": .string(action),
            "message": .string(cleanMessage(from: output.stderr)),
        ]))
    }

    private func formatCLIOutput(_ output: CLIOutput) -> MCPToolResult {
        let stdoutTrimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdoutTrimmed.isEmpty, let decoded = try? JSONValue.decode(from: stdoutTrimmed) {
            return .json(decoded, isError: output.exitCode != 0)
        }
        if output.exitCode != 0 {
            return errorResult(from: output)
        }
        if !stdoutTrimmed.isEmpty {
            return .text(stdoutTrimmed)
        }
        let message = cleanMessage(from: output.stderr)
        return .text(message.isEmpty ? "OK" : message)
    }

    private func errorResult(from output: CLIOutput) -> MCPToolResult {
        let stdoutTrimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdoutTrimmed.isEmpty, let decoded = try? JSONValue.decode(from: stdoutTrimmed) {
            return .json(decoded, isError: true)
        }
        let stderrMessage = cleanMessage(from: output.stderr)
        let message = stderrMessage.isEmpty
            ? (stdoutTrimmed.isEmpty ? "proxymaxx-cli exited with status \(output.exitCode)" : stdoutTrimmed)
            : stderrMessage
        return .text(message, isError: true)
    }

    private func cleanMessage(from stderr: String) -> String {
        stderr
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                var text = String(line)
                if text.hasPrefix("[proxymaxx-cli] ") {
                    text.removeFirst("[proxymaxx-cli] ".count)
                }
                if text.hasPrefix("error: ") {
                    text.removeFirst("error: ".count)
                }
                return text
            }
            .joined(separator: "\n")
    }

    private func parseNDJSON(_ text: String) -> [JSONValue] {
        text
            .split(whereSeparator: \.isNewline)
            .compactMap { line in
                let trimmed = String(line).trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }
                return try? JSONValue.decode(from: trimmed)
            }
    }

    private func requiredString(_ arguments: [String: JSONValue], _ key: String) throws -> String {
        guard let value = nonEmptyString(arguments[key]) else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Missing required string parameter '\(key)'")
        }
        return value
    }

    private func nonEmptyString(_ value: JSONValue?) -> String? {
        guard let string = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.isEmpty
        else { return nil }
        return string
    }

    private func resolvedRulesPath(_ arguments: [String: JSONValue]) -> String? {
        nonEmptyString(arguments["rules_path"]) ?? defaultRulesPath
    }

    private func resolvedOutPath(_ arguments: [String: JSONValue]) -> String? {
        nonEmptyString(arguments["out"]) ?? defaultSessionLogPath
    }

    // MARK: - JSON Schema builders

    private static func schema(properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        var object: [String: JSONValue] = [
            "type": "object",
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            object["required"] = .array(required.map { .string($0) })
        }
        return .object(object)
    }

    private static func stringProp(_ description: String) -> JSONValue {
        .object(["type": "string", "description": .string(description)])
    }

    private static func intProp(_ description: String) -> JSONValue {
        .object(["type": "integer", "description": .string(description)])
    }

    private static func numberProp(_ description: String) -> JSONValue {
        .object(["type": "number", "description": .string(description)])
    }

    private static func boolProp(_ description: String) -> JSONValue {
        .object(["type": "boolean", "description": .string(description)])
    }

    private static func enumProp(_ values: [String], _ description: String) -> JSONValue {
        .object([
            "type": "string",
            "enum": .array(values.map { .string($0) }),
            "description": .string(description),
        ])
    }

    private static func objectProp(_ description: String) -> JSONValue {
        .object(["type": "object", "description": .string(description)])
    }

    private static func stringMapProp(_ description: String) -> JSONValue {
        .object([
            "type": "object",
            "additionalProperties": .object(["type": "string"]),
            "description": .string(description),
        ])
    }

    private static func arrayProp(_ itemSchema: JSONValue, _ description: String) -> JSONValue {
        .object([
            "type": "array",
            "items": itemSchema,
            "description": .string(description),
        ])
    }
}
