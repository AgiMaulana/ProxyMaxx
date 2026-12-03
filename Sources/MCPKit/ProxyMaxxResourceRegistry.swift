import Foundation

/// Read-only MCP resources exposing ProxyMaxx state, paths, version, and response templates.
public struct ProxyMaxxResourceRegistry: Sendable {
    public let runner: CLIRunning

    public init(runner: CLIRunning) {
        self.runner = runner
    }

    public var resources: [MCPResourceDefinition] {
        [
            MCPResourceDefinition(
                uri: "proxymaxx://status",
                name: "Proxy Status",
                description: "Current running ProxyMaxx engine owner, PID, HTTP port, and SOCKS5 port.",
                mimeType: "application/json"
            ),
            MCPResourceDefinition(
                uri: "proxymaxx://version",
                name: "ProxyMaxx Version",
                description: "Installed ProxyMaxx version, build number, bundle path, and install origin.",
                mimeType: "application/json"
            ),
            MCPResourceDefinition(
                uri: "proxymaxx://paths",
                name: "ProxyMaxx Paths",
                description: "File paths for rules.json, Root CA directory, session.ndjson, and logs.",
                mimeType: "text/plain"
            ),
            MCPResourceDefinition(
                uri: "proxymaxx://template/http-response",
                name: "HTTP Response Template",
                description: "Starter HTTP/1.1 response message template for Map Local rules.",
                mimeType: "text/plain"
            ),
        ]
    }

    public func readResource(uri: String) async throws -> MCPResourceContent {
        let cliArgs: [String]
        let mimeType: String
        switch uri {
        case "proxymaxx://status":
            cliArgs = ["status"]
            mimeType = "application/json"
        case "proxymaxx://version":
            cliArgs = ["version", "--json"]
            mimeType = "application/json"
        case "proxymaxx://paths":
            cliArgs = ["paths"]
            mimeType = "text/plain"
        case "proxymaxx://template/http-response":
            cliArgs = ["rule", "template", "--print"]
            mimeType = "text/plain"
        default:
            throw JSONRPCError(code: JSONRPCErrorCode.invalidParams, message: "Unknown resource URI '\(uri)'")
        }

        let output = try await runner.run(arguments: cliArgs)
        guard output.exitCode == 0 else {
            let reason = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw JSONRPCError(
                code: JSONRPCErrorCode.internalError,
                message: reason.isEmpty ? "Failed to read resource '\(uri)'" : reason
            )
        }
        return MCPResourceContent(uri: uri, mimeType: mimeType, text: output.stdout)
    }
}
