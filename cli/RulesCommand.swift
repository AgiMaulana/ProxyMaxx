import Foundation
import RuleKit

/// `proxymaxx-cli rules <tool> <action>` — the JSON rule surface that mirrors the shipped
/// `proxymaxx-cli`. The verbs (`list`, `get`, `create`, `update`, `delete`, `enable`,
/// `disable`) and the response envelope are ProxyMaxx's; the tool set is ours, so only
/// the tools this build implements answer, and the rest say so in the same envelope
/// instead of failing as an unknown command.
///
/// Reads and writes go through `RuleCommand`'s transport: the app's live engine over
/// `CommandIPC` when the app owns the proxy, the shared rule file otherwise.
enum RulesCommand {
    /// Tools with a working rule set behind them.
    static let supportedTools = ["map-local", "ssl-proxying", "block-list", "allow-list"]
    /// Every tool the shipped CLI names, so an agent gets the same vocabulary here and a
    /// precise "not in this build" instead of "unknown command" for the rest.
    static let knownTools = supportedTools + [
        "map-remote", "breakpoint", "scripting", "network-condition",
        "reverse-proxy", "block-list", "allow-list", "protobuf", "dns-spoofing",
    ]

    static func run(_ arguments: Arguments) async throws {
        guard let tool = arguments.positional.first else {
            throw CLIError("rules needs a tool", hint: knownTools.joined(separator: "|"))
        }
        guard knownTools.contains(tool) else {
            throw CLIError("unknown tool '\(tool)'", hint: knownTools.joined(separator: "|"))
        }
        let body = arguments.after(tool)
        guard let action = body.positional.first else {
            throw CLIError("rules \(tool) needs an action (list|get|create|update|delete|enable|disable)")
        }
        let rest = body.after(action)

        guard supportedTools.contains(tool) else {
            RulesEnvelope.fail(
                tool: tool,
                action: action,
                code: "unsupported",
                message: "This build has no \(tool) tool yet; only map-local and ssl-proxying are implemented."
            )
        }
        switch tool {
        case "map-local": try await mapLocal(action: action, arguments: rest)
        case "block-list": try await blockList(tool: tool, list: .block, action: action, arguments: rest)
        case "allow-list": try await blockList(tool: tool, list: .allow, action: action, arguments: rest)
        default: try await sslProxying(action: action, arguments: rest)
        }
    }

    // MARK: - Map Local

    private static func mapLocal(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listMapLocal(arguments)
        case "get": try await getMapLocal(arguments)
        case "create": try await createMapLocal(arguments)
        case "update": try await updateMapLocal(arguments)
        case "delete": try await deleteMapLocal(arguments)
        case "enable": try await setMapLocalEnabled(arguments, enabled: true)
        case "disable": try await setMapLocalEnabled(arguments, enabled: false)
        default:
            throw CLIError("map-local has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    private static func listMapLocal(_ arguments: Arguments) async throws {
        let file = try await RuleCommand.mapLocalSnapshot(arguments)
        var rules = file.mapLocalRules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "map-local",
            action: "list",
            data: ["enabled": file.isMapLocalEnabled, "rules": rules.map(MapLocalJSON.object)]
        )
    }

    private static func getMapLocal(_ arguments: Arguments) async throws {
        let file = try await RuleCommand.mapLocalSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = file.mapLocalRules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "map-local", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "map-local", action: "get", data: MapLocalJSON.object(rule))
    }

    /// Build a rule from `--input` and the field flags (flags win), then insert it.
    private static func createMapLocal(_ arguments: Arguments) async throws {
        var rule = MapLocalRule()
        if let input = arguments.value("input") {
            try MapLocalJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyMapLocalFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(tool: "map-local", action: "create", code: "invalid_input", message: "create needs a URL, e.g. `rules map-local create 'api.example.com/v1/*' --path stub.json`")
        }
        guard !rule.destination.path.isEmpty else {
            RulesEnvelope.fail(tool: "map-local", action: "create", code: "invalid_input", message: "create needs --path pointing at the response to serve")
        }
        try requireReadable(rule.destination.path)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, rule: rule)?.rule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.mapLocalRules.append(rule)
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "map-local", action: "create", data: MapLocalJSON.object(rule))
    }

    private static func updateMapLocal(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "map-local", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        var file = try await RuleCommand.mapLocalSnapshot(arguments)
        guard let index = file.mapLocalRules.firstIndex(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "map-local", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        var rule = file.mapLocalRules[index]
        if let input = arguments.value("input") {
            try MapLocalJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyMapLocalFlags(arguments, to: &rule)
        if !rule.destination.path.isEmpty { try requireReadable(rule.destination.path) }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, rule: rule)?.rule ?? rule
        } else {
            file.mapLocalRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "map-local", action: "update", data: MapLocalJSON.object(rule))
    }

    private static func deleteMapLocal(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "map-local", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(.remove, target: RuleCommand.Selector(id: id, name: nil, url: nil))
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.mapLocalRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "map-local", action: "delete", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.mapLocalRules.remove(at: index)
            RuleCommand.pruneBundleMembership(in: &file)
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "map-local", action: "delete", data: ["id": id.uuidString])
    }

    /// `enable`/`disable` with an id flips one rule; without one it flips the tool switch,
    /// which is what `maplocal on|off` and the shipped CLI both do.
    private static func setMapLocalEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(enabled ? .enable : .disable, target: RuleCommand.Selector(id: id, name: nil, url: nil))
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.mapLocalRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "map-local", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.mapLocalRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "map-local", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "map-local", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "map-local", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyMapLocalFlags(_ arguments: Arguments, to rule: inout MapLocalRule) throws {
        if let name = arguments.value("name") { rule.name = name }
        if let method = arguments.value("method") { rule.method = MethodMatch(method) }
        if let match = arguments.value("match") {
            guard let style = URLMatchStyle(rawValue: match) else {
                RulesEnvelope.fail(tool: "map-local", action: "create", code: "invalid_input", message: "match must be contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let enabled = try boolValue(arguments, "enabled") { rule.isEnabled = enabled }
        if let include = try boolValue(arguments, "include-subpaths") { rule.includePath = include }
        if let delay = arguments.value("delay-ms").flatMap(Int.init) {
            guard delay >= 0 else {
                RulesEnvelope.fail(tool: "map-local", action: "create", code: "invalid_input", message: "--delay-ms must be 0 or greater")
            }
            rule.responseDelay = Double(delay) / 1000
        }
        if let path = arguments.value("path") {
            let kind = arguments.value("kind") ?? (rule.destination.isFile ? "file" : "directory")
            let expanded = MapLocalJSON.expanded(path)
            rule.destination = kind == "directory" ? .directory(expanded) : .file(expanded)
        }
    }

    // MARK: - Allow / Block list

    /// `rules block-list <action>` and `rules allow-list <action>`.
    ///
    /// Both tools hold the same `BlockRule`, so they share one implementation and the
    /// list decides which array it reads or writes. `tool` is also what travels over IPC,
    /// which is how the app knows which list a rule belongs to.
    private static func blockList(
        tool: String,
        list: RuleStore.RuleList,
        action: String,
        arguments: Arguments
    ) async throws {
        switch action {
        case "list": try await listBlock(tool: tool, list: list, arguments: arguments)
        case "get": try await getBlock(tool: tool, list: list, arguments: arguments)
        case "create": try await createBlock(tool: tool, list: list, arguments: arguments)
        case "update": try await updateBlock(tool: tool, list: list, arguments: arguments)
        case "delete": try await deleteBlock(tool: tool, list: list, arguments: arguments)
        case "enable": try await setBlockEnabled(tool: tool, list: list, arguments: arguments, enabled: true)
        case "disable": try await setBlockEnabled(tool: tool, list: list, arguments: arguments, enabled: false)
        default:
            throw CLIError("\(tool) has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The rules of `list`, from the app when it owns the engine and from the rule file
    /// otherwise — the same transport Map Local uses, so both agree on every byte.
    private static func blockSnapshot(
        tool: String,
        list: RuleStore.RuleList,
        _ arguments: Arguments
    ) async throws -> (rules: [BlockRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return list == .block
                ? (file.blockListRules, file.isBlockListEnabled)
                : (file.allowListRules, file.isAllowListEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: tool),
              let rules = result.blockRules else {
            throw CLIError("the GUI app did not return its live \(tool) rules")
        }
        return (rules, true)
    }

    private static func listBlock(tool: String, list: RuleStore.RuleList, arguments: Arguments) async throws {
        let snapshot = try await blockSnapshot(tool: tool, list: list, arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: tool,
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(BlockRuleJSON.object)]
        )
    }

    private static func getBlock(tool: String, list: RuleStore.RuleList, arguments: Arguments) async throws {
        let snapshot = try await blockSnapshot(tool: tool, list: list, arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: tool, action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: tool, action: "get", data: BlockRuleJSON.object(rule))
    }

    private static func createBlock(tool: String, list: RuleStore.RuleList, arguments: Arguments) async throws {
        var rule = BlockRule()
        if let input = arguments.value("input") {
            try BlockRuleJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyBlockFlags(arguments, to: &rule)
        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: tool, action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules \(tool) create '*/analytics/*'`"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, blockRule: rule, tool: tool)?.blockRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            switch list {
            case .block: file.blockListRules.append(rule)
            case .allow: file.allowListRules.append(rule)
            }
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: tool, action: "create", data: BlockRuleJSON.object(rule))
    }

    private static func updateBlock(tool: String, list: RuleStore.RuleList, arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: tool, action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await blockSnapshot(tool: tool, list: list, arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: tool, action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try BlockRuleJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyBlockFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, blockRule: rule, tool: tool)?.blockRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            switch list {
            case .block:
                guard let index = file.blockListRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: tool, action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.blockListRules[index] = rule
            case .allow:
                guard let index = file.allowListRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: tool, action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.allowListRules[index] = rule
            }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: tool, action: "update", data: BlockRuleJSON.object(rule))
    }

    private static func deleteBlock(tool: String, list: RuleStore.RuleList, arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: tool, action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: tool
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            switch list {
            case .block: file.blockListRules.removeAll { $0.id == id }
            case .allow: file.allowListRules.removeAll { $0.id == id }
            }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: tool, action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setBlockEnabled(
        tool: String,
        list: RuleStore.RuleList,
        arguments: Arguments,
        enabled: Bool
    ) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: tool
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                let found: Bool
                switch list {
                case .block:
                    if let index = file.blockListRules.firstIndex(where: { $0.id == id }) {
                        file.blockListRules[index].isEnabled = enabled
                        found = true
                    } else { found = false }
                case .allow:
                    if let index = file.allowListRules.firstIndex(where: { $0.id == id }) {
                        file.allowListRules[index].isEnabled = enabled
                        found = true
                    } else { found = false }
                }
                guard found else {
                    RulesEnvelope.fail(tool: tool, action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: tool, action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: tool, enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: tool, action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyBlockFlags(_ arguments: Arguments, to rule: inout BlockRule) throws {
        if let name = arguments.value("name") { rule.name = name }
        if let method = arguments.value("method") { rule.method = MethodMatch(method) }
        if let match = arguments.value("match") {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let enabled = try boolValue(arguments, "enabled") { rule.isEnabled = enabled }
        if let include = try boolValue(arguments, "include-subpaths") { rule.includePath = include }
        if let status = arguments.value("status").flatMap(Int.init) { rule.statusCode = status }
        if let body = arguments.value("body") { rule.message = body }
    }

    // MARK: - SSL Proxying

    private static func sslProxying(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try listSSLProxying(arguments)
        case "create", "update": try await mutateSSLProxying(arguments, action: action, add: true)
        case "delete": try await mutateSSLProxying(arguments, action: action, add: false)
        case "enable": try await setToolSwitch(fileTool: "ssl-proxying", enabled: true, arguments: arguments)
        case "disable": try await setToolSwitch(fileTool: "ssl-proxying", enabled: false, arguments: arguments)
        default:
            throw CLIError("ssl-proxying has no '\(action)' action", hint: "list|create|update|delete|enable|disable")
        }
    }

    private static func listSSLProxying(_ arguments: Arguments) throws {
        let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
        RulesEnvelope.emit(
            tool: "ssl-proxying",
            action: "list",
            data: [
                "enabled": file.isSSLProxyingEnabled,
                "include": file.sslProxyingPolicy.include,
                "exclude": file.sslProxyingPolicy.exclude,
            ]
        )
    }

    /// SSL Proxying has no per-rule ids in this build; the unit of change is one
    /// include/exclude pattern, named by `--list` and `--pattern`.
    private static func mutateSSLProxying(_ arguments: Arguments, action: String, add: Bool) async throws {
        guard let list = arguments.value("list"), list == "include" || list == "exclude" else {
            RulesEnvelope.fail(tool: "ssl-proxying", action: action, code: "invalid_input", message: "--list must be include or exclude")
        }
        guard let pattern = arguments.value("pattern"), !pattern.isEmpty else {
            RulesEnvelope.fail(tool: "ssl-proxying", action: action, code: "invalid_input", message: "\(action) needs --pattern")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(.setSSLProxying, list: list, pattern: pattern, add: add)
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            var policy = file.sslProxyingPolicy
            switch list {
            case "include":
                policy.include.removeAll { $0 == pattern }
                if add { policy.include.append(pattern) }
            default:
                policy.exclude.removeAll { $0 == pattern }
                if add { policy.exclude.append(pattern) }
            }
            file.sslProxyingPolicy = policy
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "ssl-proxying", action: action, data: ["list": list, "pattern": pattern, "add": add])
    }

    // MARK: - Shared

    /// Flip a whole-tool master switch, over IPC when the app owns the engine and in the
    /// shared rule file otherwise. Both transports end in identical engine state.
    static func setToolSwitch(fileTool: String, enabled: Bool, arguments: Arguments) async throws {
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(.setToolEnabled, tool: fileTool, enabled: enabled)
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            switch fileTool {
            case "map-local": file.isMapLocalEnabled = enabled
            case "block-list": file.isBlockListEnabled = enabled
            case "allow-list": file.isAllowListEnabled = enabled
            default: file.isSSLProxyingEnabled = enabled
            }
            try file.write(to: path)
        }
    }

    /// The positional id after the action, when present and well-formed.
    private static func idArgument(_ arguments: Arguments) -> UUID? {
        arguments.positional.first.flatMap(UUID.init)
    }

    private static func requireReadable(_ path: String) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            RulesEnvelope.fail(tool: "map-local", action: "create", code: "invalid_input", message: "no file or directory at \(path)")
        }
    }
}
