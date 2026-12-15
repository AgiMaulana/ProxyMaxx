import Foundation
import ProxyKit
import RuleKit
import CertKit
import SystemKit
import LogKit

/// Command dispatch for the `proxymaxx-cli` front-end. Every command touches the same libraries the
/// GUI app does — ProxyKit engines, CertKit certificates, RuleKit rules — so behaviour is
/// identical whether you drive it from the window or from an agent shell.
@main
@MainActor
struct ProxyMaxxCLI {
    static func main() async {
        LogKit.bootstrap()
        let arguments = Arguments(CommandLine.operandArguments)
        if arguments.has("h") || arguments.has("help") {
            print(Help.text)
            exit(ExitCode.success)
        }
        if arguments.has("v") || arguments.has("version") {
            VersionCommand.run(arguments)
            exit(ExitCode.success)
        }
        guard let command = arguments.positional.first else {
            print(Help.text)
            exit(ExitCode.usage)
        }

        do {
            switch command {
            case "version":
                VersionCommand.run(arguments.after(command))
            case "serve":
                try await ServeCommand.run(arguments.after(command))
            case "stop":
                try StopCommand.run(arguments.after(command))
            case "flows":
                try await FlowsCommand.run(arguments.after(command))
            case "compose":
                try await ComposeCommand.run(arguments.after(command))
            case "status":
                StatusCommand.printCurrent()
            case "report":
                ReportCommand.run(arguments.after(command))
            case "rule":
                try await RuleCommand.run(arguments.after(command))
            case "rules":
                try await RulesCommand.run(arguments.after(command))
            case "bundle":
                try await BundleCommand.run(arguments.after(command))
            case "cert":
                try await CertCommand.run(arguments.after(command))
            case "android":
                try await AndroidCommand.run(arguments.after(command))
            case "proxy":
                try await ToolCommand.proxy(arguments.after(command))
            case "proxy-host":
                ToolCommand.proxyHost(arguments.after(command))
            case "maplocal":
                try await ToolCommand.maplocal(arguments.after(command))
            case "clear-session":
                try await ToolCommand.clearSession()
            case "export":
                let exportArguments = arguments.after(command)
                if isRuleExport(exportArguments) {
                    try TransferCommand.export(exportArguments)
                } else {
                    try PathExportCommand.run(exportArguments)
                }
            case "import":
                try TransferCommand.import(arguments.after(command))
            case "mcp":
                try await MCPCommand.run(arguments.after(command))
            case "activate", "unlink":
                ToolCommand.unsupported(command, reason: "ProxyMaxx has no licence key, so there is nothing to activate or unlink.")
            case "export-log":
                ToolCommand.unsupported("export-log", reason: "Use `proxymaxx-cli flows --format har --output capture.har`, which exports the session the engine recorded.")
            case "custom-cert":
                ToolCommand.unsupported("custom-cert", reason: "This build trusts its own generated root CA; use `proxymaxx-cli cert` to install, export or remove it.")
            case "block-list", "allow-list":
                ToolCommand.unsupported(command, reason: "Manage the lists with `proxymaxx-cli rules \(command) list|create|update|delete|enable|disable`; this shorthand has no whole-tool verb of its own.")
            case "scripting":
                try await ToolCommand.scripting(arguments.after(command))
            case "breakpoint":
                try await ToolCommand.breakpoint(arguments.after(command))
            case "ws", "websocket":
                try await WebSocketCommand.run(arguments.after(command))
            case "map-remote", "no-caching":
                ToolCommand.unsupported(command, reason: "The \(command) tool is not implemented in this build yet.")
            case "throttling", "network-condition":
                // The shipped CLI names this tool `network-condition`; both verbs reach the
                // same switch, so a script written for either keeps working.
                try await ToolCommand.throttling(arguments.after(command))
            case "reverse-proxy":
                try await ToolCommand.reverseProxy(arguments.after(command))
            case "dns-spoofing":
                try await ToolCommand.dnsSpoofing(arguments.after(command))
            case "protobuf":
                try await ProtobufCommand.run(arguments.after(command))
            case "paths":
                printPaths()
            default:
                fail("unknown command '\(command)'", usage: true)
            }
        } catch let error as CLIError {
            fail(error.message)
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// `export` is two things: a rule-file transfer when any transfer flag is present, and
    /// the PATH helper when called bare. The issue-friendly bare form is the documented one.
    private static func isRuleExport(_ arguments: Arguments) -> Bool {
        ["output", "o", "mode", "m", "rules"].contains { arguments.value($0) != nil }
    }

    private static func printPaths() {
        print("""
        rule file \(RuleCommand.defaultRulesFile.path)
        cert dir   \(CertificateStorage.defaultDirectory.path)
        ca pem     \(CertificateStorage.defaultDirectory.appendingPathComponent(CertificateStorage.certificateFileName).path)
        session    \(SessionLog.defaultURL.path)
        log        \(LogKit.logFile.url.path)
        """)
    }
}

/// A user-facing CLI failure; thrown so every command reports in one uniform shape.
struct CLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }

    init(_ message: String, hint: String) {
        self.message = "\(message) — hint: \(hint)"
    }
}
