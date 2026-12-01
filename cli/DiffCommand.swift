import Foundation
import FlowKit
import RuleKit

/// `proxymaxx-cli flows diff`: compare two captured exchanges.
///
/// Two flows from the session log, or two entries from `.har` files, or one of each.
/// The comparison is the same `FlowDiffEngine` the app's Diff window uses, so an agent
/// reading this output and a person reading the window see the same lines.
///
/// Exit codes: 0 when the captures differ (the ordinary case), 1 when they are
/// identical — so `if proxymaxx-cli flows diff a b; then echo same` reads naturally.
enum DiffCommand {
    static func run(_ arguments: Arguments) async throws {
        let positional = arguments.positional
        let format = try parseFormat(arguments)

        let left = try resolve(side: "a", positional: positional.first, arguments: arguments)
        let right = try resolve(side: "b", positional: positional.count > 1 ? positional[1] : nil, arguments: arguments)

        var limits = DiffLimits()
        if let bodyLines = try positiveInt(arguments, "body-lines") {
            limits.maxLines = bodyLines
        }

        let diff = FlowDiffEngine.compare(left, right, limits: limits)

        switch format {
        case "json":
            let data = try JSONSerialization.data(
                withJSONObject: jsonObject(diff),
                options: [.sortedKeys, .prettyPrinted]
            )
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
        case "summary":
            print(summary(diff))
        default:
            print(unified(diff))
        }

        if diff.isIdentical { exit(ExitCode.failure) }
    }

    // MARK: - Resolving a side

    /// One side of the comparison. `--file-a/--entry-a` and `--file-b/--entry-b` name a
    /// HAR entry; a positional identifier names a flow in the session log.
    private static func resolve(side: String, positional: String?, arguments: Arguments) throws -> Flow {
        let file = arguments.value("file-\(side)")
        let entryIndex = arguments.value("entry-\(side)")

        if let file, !file.isEmpty {
            let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
            guard let data = try? Data(contentsOf: url) else {
                throw CLIError("cannot read \(url.path)")
            }
            let flows = try HARFlowBridge.flows(fromDocument: data)
            guard !flows.isEmpty else {
                throw CLIError("\(url.lastPathComponent) has no requests to compare")
            }
            guard let entryIndex else { return flows[0] }
            guard let index = Int(entryIndex) else {
                throw CLIError("--entry-\(side) must be a number")
            }
            guard index > 0, index <= flows.count else {
                throw CLIError("--entry-\(side) must be between 1 and \(flows.count)")
            }
            return flows[index - 1]
        }

        guard let positional, !positional.isEmpty else {
            throw CLIError("give two flow ids, or --file-a/--file-b with --entry-a/--entry-b")
        }
        let url = sessionLogURL(arguments)
        let flows = SessionLog.read(url: url)
        if let match = flows.first(where: { $0.id.uuidString.caseInsensitiveCompare(positional) == .orderedSame }) {
            return match
        }
        // A bare identifier is also accepted as a prefix, so an agent can pass the first
        // characters of a long UUID without copying all of it.
        if let match = flows.first(where: { $0.id.uuidString.lowercased().hasPrefix(positional.lowercased()) }) {
            return match
        }
        throw CLIError("no flow matching '\(positional)' in \(url.path)")
    }

    // MARK: - Rendering

    private static func parseFormat(_ arguments: Arguments) throws -> String {
        guard let format = arguments.value("format"), !format.isEmpty else { return "unified" }
        guard ["unified", "json", "summary"].contains(format) else {
            throw CLIError("--format must be unified, json or summary")
        }
        return format
    }

    private static func positiveInt(_ arguments: Arguments, _ name: String) throws -> Int? {
        guard let raw = arguments.value(name), !raw.isEmpty else { return nil }
        guard let value = Int(raw), value > 0 else {
            throw CLIError("--\(name) must be a positive integer")
        }
        return value
    }

    /// A unified diff of the response body, which is what most comparisons are about,
    /// prefixed by the header and status changes.
    static func unified(_ diff: FlowDiff) -> String {
        var lines: [String] = []
        lines.append("--- \(diff.leftLabel)")
        lines.append("+++ \(diff.rightLabel)")

        for change in diff.response?.headers ?? [] {
            switch (change.left, change.right) {
            case (nil, let right?):
                lines.append("+\(change.name): \(right)")
            case (let left?, nil):
                lines.append("-\(change.name): \(left)")
            case (let left?, let right?):
                lines.append("-\(change.name): \(left)")
                lines.append("+\(change.name): \(right)")
            case (nil, nil):
                break
            }
        }

        switch diff.response?.body {
        case .text(let bodyLines, let truncated):
            if truncated { lines.append("@@ diff truncated @@") }
            for line in bodyLines {
                switch line.kind {
                case .equal: lines.append(" \(line.text)")
                case .removed: lines.append("-\(line.text)")
                case .added: lines.append("+\(line.text)")
                }
            }
        case .binary(let leftBytes, let rightBytes, let isIdentical):
            lines.append("binary body: \(leftBytes) vs \(rightBytes) bytes\(isIdentical ? " (identical)" : "")")
        case .onlyOneSide(let side):
            lines.append("body present on the \(side) side only")
        case .unavailable:
            lines.append("body cannot be compared as text")
        case .identical:
            break
        case nil:
            lines.append("no response on one side")
        }

        return lines.joined(separator: "\n")
    }

    static func summary(_ diff: FlowDiff) -> String {
        var parts: [String] = []
        parts.append(diff.isIdentical ? "identical" : "different")
        if diff.methodChanged { parts.append("method changed") }
        if diff.urlChanged { parts.append("url changed") }
        if diff.statusChanged { parts.append("status \(diff.leftStatus.map(String.init) ?? "-") → \(diff.rightStatus.map(String.init) ?? "-")") }
        let headerChanges = (diff.request.headers.count) + (diff.response?.headers.count ?? 0)
        if headerChanges > 0 { parts.append("\(headerChanges) header change\(headerChanges == 1 ? "" : "s")") }
        if let delta = diff.response?.byteDelta, delta != 0 {
            parts.append("body \(delta > 0 ? "+" : "")\(delta) bytes")
        }
        return parts.joined(separator: " · ")
    }

    static func jsonObject(_ diff: FlowDiff) -> [String: Any] {
        func message(_ value: MessageDiff) -> [String: Any] {
            [
                "headers": value.headers.map {
                    ["name": $0.name, "left": $0.left as Any, "right": $0.right as Any]
                },
                "body": bodyObject(value.body),
                "byte_delta": value.byteDelta,
            ]
        }
        var object: [String: Any] = [
            "left": diff.leftLabel,
            "right": diff.rightLabel,
            "identical": diff.isIdentical,
            "method_changed": diff.methodChanged,
            "url_changed": diff.urlChanged,
            "status_changed": diff.statusChanged,
            "request": message(diff.request),
        ]
        if let left = diff.leftStatus { object["left_status"] = left }
        if let right = diff.rightStatus { object["right_status"] = right }
        if let response = diff.response { object["response"] = message(response) }
        return object
    }

    private static func bodyObject(_ body: BodyDiff) -> [String: Any] {
        switch body {
        case .identical:
            return ["kind": "identical"]
        case .text(let lines, let truncated):
            return [
                "kind": "text",
                "truncated": truncated,
                "lines": lines.map { ["kind": $0.kind.rawValue, "text": $0.text] },
            ]
        case .binary(let leftBytes, let rightBytes, let isIdentical):
            return ["kind": "binary", "left_bytes": leftBytes, "right_bytes": rightBytes, "identical": isIdentical]
        case .onlyOneSide(let side):
            return ["kind": "one-side", "side": side]
        case .unavailable:
            return ["kind": "unavailable"]
        }
    }
}
