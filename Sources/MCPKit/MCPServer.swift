import Foundation

/// Stdio JSON-RPC 2.0 MCP server wrapping ProxyMaxx's headless CLI surface.
///
/// Protocol transport uses newline-delimited JSON on stdin/stdout; diagnostics go exclusively
/// to stderr so stdout remains a clean JSON-RPC stream.
public final class MCPServer: @unchecked Sendable {
    private let toolRegistry: ProxyMaxxToolRegistry
    private let resourceRegistry: ProxyMaxxResourceRegistry
    private let serverVersion: String
    private let outputHandle: FileHandle
    private let errorHandle: FileHandle
    private let writeLock = NSLock()

    public init(
        runner: CLIRunning,
        serverVersion: String,
        defaultRulesPath: String? = nil,
        defaultSessionLogPath: String? = nil,
        outputHandle: FileHandle = .standardOutput,
        errorHandle: FileHandle = .standardError
    ) {
        self.toolRegistry = ProxyMaxxToolRegistry(
            runner: runner,
            defaultRulesPath: defaultRulesPath,
            defaultSessionLogPath: defaultSessionLogPath
        )
        self.resourceRegistry = ProxyMaxxResourceRegistry(runner: runner)
        self.serverVersion = serverVersion
        self.outputHandle = outputHandle
        self.errorHandle = errorHandle
    }

    /// Run the stdio loop until stdin reaches EOF.
    public func runStdio(inputHandle: FileHandle = .standardInput) async {
        logDiagnostic("MCP stdio server started (ProxyMaxx \(serverVersion))")
        var buffer = Data()
        while true {
            let chunk = inputHandle.availableData
            if chunk.isEmpty {
                // Process any final unterminated line before exiting on EOF.
                let remainder = buffer.trimmingWhitespaceAndNewlines()
                if !remainder.isEmpty {
                    if let response = await handleMessageData(remainder) {
                        writeLine(response)
                    }
                }
                break
            }
            buffer.append(chunk)
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newlineIndex]).trimmingWhitespaceAndNewlines()
                buffer.removeSubrange(...newlineIndex)
                guard !line.isEmpty else { continue }
                if let response = await handleMessageData(line) {
                    writeLine(response)
                }
            }
        }
        logDiagnostic("MCP stdio server stopped (EOF)")
    }

    /// Process a single JSON-RPC 2.0 message line and return encoded response bytes,
    /// or `nil` for notifications that must not receive a response.
    public func handleMessageData(_ data: Data) async -> Data? {
        let decoded: JSONValue
        do {
            decoded = try JSONValue.decode(from: data)
        } catch {
            let response = JSONRPCResponse.failure(
                id: nil,
                error: JSONRPCError(code: JSONRPCErrorCode.parseError, message: "Parse error: \(error.localizedDescription)")
            )
            return try? response.encodedData()
        }

        if let batch = decoded.arrayValue {
            guard !batch.isEmpty else {
                let response = JSONRPCResponse.failure(
                    id: nil,
                    error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Empty JSON-RPC batch")
                )
                return try? response.encodedData()
            }
            var responses: [JSONValue] = []
            for element in batch {
                if let reply = await handleSingleValue(element) {
                    responses.append(reply)
                }
            }
            guard !responses.isEmpty else { return nil }
            return try? JSONValue.array(responses).encodedData()
        }

        guard let reply = await handleSingleValue(decoded) else {
            return nil
        }
        return try? reply.encodedData()
    }

    private func handleSingleValue(_ value: JSONValue) async -> JSONValue? {
        guard let object = value.objectValue else {
            return JSONRPCResponse.failure(
                id: nil,
                error: JSONRPCError(code: JSONRPCErrorCode.invalidRequest, message: "Request must be a JSON object")
            )
        }
        let parsedID = object["id"].flatMap(JSONRPCID.init(jsonValue:))
        switch JSONRPCMessage.parse(from: object) {
        case .failure(let error):
            return JSONRPCResponse.failure(id: parsedID, error: error)
        case .success(let message):
            return await dispatch(message)
        }
    }

    private func dispatch(_ message: JSONRPCMessage) async -> JSONValue? {
        if message.isNotification {
            // MCP notifications (`notifications/initialized`, `notifications/cancelled`, etc.)
            // never receive a JSON-RPC response.
            return nil
        }
        guard let id = message.id else { return nil }

        do {
            let result: JSONValue
            switch message.method {
            case "initialize":
                result = handleInitialize(params: message.params)
            case "ping":
                result = .object([:])
            case "tools/list":
                result = .object([
                    "tools": .array(toolRegistry.tools.map(\.jsonValue)),
                ])
            case "tools/call":
                result = try await handleToolCall(params: message.params)
            case "resources/list":
                result = .object([
                    "resources": .array(resourceRegistry.resources.map(\.jsonValue)),
                ])
            case "resources/read":
                result = try await handleResourceRead(params: message.params)
            default:
                return JSONRPCResponse.failure(
                    id: id,
                    error: JSONRPCError(
                        code: JSONRPCErrorCode.methodNotFound,
                        message: "Method not found: \(message.method)"
                    )
                )
            }
            return JSONRPCResponse.success(id: id, result: result)
        } catch let error as JSONRPCError {
            return JSONRPCResponse.failure(id: id, error: error)
        } catch {
            return JSONRPCResponse.failure(
                id: id,
                error: JSONRPCError(code: JSONRPCErrorCode.internalError, message: error.localizedDescription)
            )
        }
    }

    private func handleInitialize(params: JSONValue?) -> JSONValue {
        let requestedVersion = params?.objectValue?["protocolVersion"]?.stringValue
        let negotiatedVersion = MCPProtocol.negotiateVersion(requested: requestedVersion)
        return .object([
            "protocolVersion": .string(negotiatedVersion),
            "capabilities": .object([
                "tools": .object(["listChanged": false]),
                "resources": .object(["subscribe": false, "listChanged": false]),
            ]),
            "serverInfo": .object([
                "name": "proxymaxx",
                "version": .string(serverVersion),
            ]),
            "instructions": .string(
                "Control ProxyMaxx HTTP/HTTPS debugging proxy: start/stop the headless proxy, query and diff captured flows, send compose requests, manage interception/mock/rewrite/throttling/scripting/breakpoint rules, inspect live breakpoints, manage ZIP bundles and Protobuf schemas, and configure macOS certificates or Android devices."
            ),
        ])
    }

    private func handleToolCall(params: JSONValue?) async throws -> JSONValue {
        guard let object = params?.objectValue,
              let name = object["name"]?.stringValue,
              !name.isEmpty
        else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "tools/call requires a non-empty 'name'")
        }
        guard toolRegistry.hasTool(named: name) else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Unknown tool '\(name)'")
        }
        let arguments: [String: JSONValue]
        if let rawArgs = object["arguments"] {
            guard let dict = rawArgs.objectValue else {
                throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "'arguments' must be a JSON object")
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        do {
            let result = try await toolRegistry.callTool(name: name, arguments: arguments)
            return result.jsonValue
        } catch let rpcError as JSONRPCError {
            throw rpcError
        } catch {
            return MCPToolResult.text(error.localizedDescription, isError: true).jsonValue
        }
    }

    private func handleResourceRead(params: JSONValue?) async throws -> JSONValue {
        guard let object = params?.objectValue,
              let uri = object["uri"]?.stringValue,
              !uri.isEmpty
        else {
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "resources/read requires a non-empty 'uri'")
        }
        let content = try await resourceRegistry.readResource(uri: uri)
        return .object([
            "contents": .array([content.jsonValue]),
        ])
    }

    private func writeLine(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        var line = data
        line.append(0x0A)
        outputHandle.write(line)
    }

    private func logDiagnostic(_ message: String) {
        writeLock.lock()
        defer { writeLock.unlock() }
        errorHandle.write(Data("[proxymaxx-mcp] \(message)\n".utf8))
    }
}

private extension Data {
    func trimmingWhitespaceAndNewlines() -> Data {
        guard let string = String(data: self, encoding: .utf8) else { return self }
        return Data(string.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }
}
