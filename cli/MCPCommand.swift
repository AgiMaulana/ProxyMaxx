import Foundation
import MCPKit
import SystemKit

/// `proxymaxx-cli mcp [--rules PATH] [--out PATH]` — stdio JSON-RPC 2.0 MCP server.
enum MCPCommand {
    static func run(_ arguments: Arguments) async throws {
        if let unexpected = arguments.positional.first {
            throw CLIError("mcp takes no positional arguments (got '\(unexpected)')", hint: "proxymaxx-cli mcp [--rules PATH] [--out PATH]")
        }
        let executableURL = try resolveExecutableURL()
        let rulesPath = arguments.value("rules").flatMap { $0.isEmpty ? nil : $0 }
        let sessionLogPath = arguments.value("out").flatMap { $0.isEmpty ? nil : $0 }
        let version = InstalledVersion.info().version

        let server = MCPServer(
            runner: ProcessCLIRunner(executableURL: executableURL),
            serverVersion: version,
            defaultRulesPath: rulesPath,
            defaultSessionLogPath: sessionLogPath
        )
        await server.runStdio()
    }

    private static func resolveExecutableURL() throws -> URL {
        if let path = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            if arg0.contains("/") {
                let candidate = URL(fileURLWithPath: arg0).standardizedFileURL
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            } else if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
                for dir in pathEnv.split(separator: ":") {
                    let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(arg0)
                    if FileManager.default.isExecutableFile(atPath: candidate.path) {
                        return candidate
                    }
                }
            }
        }
        throw CLIError("could not locate the proxymaxx-cli executable for MCP tool dispatch")
    }
}
