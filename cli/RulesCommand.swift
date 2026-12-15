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
    static let supportedTools = [
        "map-local", "map-remote", "ssl-proxying", "block-list", "allow-list",
        "protobuf", "reverse-proxy", "dns-spoofing", "throttling", "scripting",
        "breakpoint", "websocket",
    ]
    /// Every tool the shipped CLI names, so an agent gets the same vocabulary here and a
    /// precise "not in this build" instead of "unknown command" for the rest.
    static let knownTools = supportedTools + [
        "network-condition",
    ]

    /// The shipped CLI calls this tool `network-condition`; this build ships it as
    /// `throttling`. Either name resolves to the same list, so an agent written against
    /// one vocabulary keeps working against the other.
    static func canonicalTool(_ tool: String) -> String {
        tool == "network-condition" ? "throttling" : tool
    }

    static func run(_ arguments: Arguments) async throws {
        guard let rawTool = arguments.positional.first else {
            throw CLIError("rules needs a tool", hint: knownTools.joined(separator: "|"))
        }
        let tool = canonicalTool(rawTool)
        guard knownTools.contains(rawTool) else {
            throw CLIError("unknown tool '\(rawTool)'", hint: knownTools.joined(separator: "|"))
        }
        let body = arguments.after(rawTool)
        guard let action = body.positional.first else {
            throw CLIError("rules \(tool) needs an action (list|get|create|update|delete|enable|disable)")
        }
        let rest = body.after(action)

        guard supportedTools.contains(tool) else {
            RulesEnvelope.fail(
                tool: tool,
                action: action,
                code: "unsupported",
                message: "This build has no \(tool) tool yet; only map-local, map-remote, block-list, allow-list, protobuf, reverse-proxy, dns-spoofing, throttling, scripting, breakpoint, websocket and ssl-proxying are implemented."
            )
        }
        switch tool {
        case "map-local": try await mapLocal(action: action, arguments: rest)
        case "map-remote": try await mapRemote(action: action, arguments: rest)
        case "protobuf": try await protobuf(action: action, arguments: rest)
        case "reverse-proxy": try await inlet(action: action, arguments: rest)
        case "dns-spoofing": try await dnsSpoofing(action: action, arguments: rest)
        case "scripting": try await scripting(action: action, arguments: rest)
        case "breakpoint": try await breakpoint(action: action, arguments: rest)
        case "websocket": try await webSocket(action: action, arguments: rest)
        case "throttling": try await throttling(action: action, arguments: rest)
        case "block-list": try await blockList(tool: tool, list: .block, action: action, arguments: rest)
        case "allow-list": try await blockList(tool: tool, list: .allow, action: action, arguments: rest)
        default: try await sslProxying(action: action, arguments: rest)
        }
    }

    // MARK: - Protobuf

    private static func protobuf(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listProtobuf(arguments)
        case "get": try await getProtobuf(arguments)
        case "create": try await createProtobuf(arguments)
        case "update": try await updateProtobuf(arguments)
        case "delete": try await deleteProtobuf(arguments)
        case "enable": try await setProtobufEnabled(arguments, enabled: true)
        case "disable": try await setProtobufEnabled(arguments, enabled: false)
        default:
            throw CLIError("protobuf has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The rules and the master switch, from the rule file both front ends share.
    private static func protobufSnapshot(_ arguments: Arguments) throws -> (rules: [ProtobufRule], enabled: Bool) {
        let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
        return (file.protobufRules, file.isProtobufEnabled)
    }

    private static func listProtobuf(_ arguments: Arguments) async throws {
        let snapshot = try protobufSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") { rules = rules.filter { $0.isEnabled == only } }
        RulesEnvelope.emit(
            tool: "protobuf",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(ProtobufJSON.object)]
        )
    }

    private static func getProtobuf(_ arguments: Arguments) async throws {
        let snapshot = try protobufSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "protobuf", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "protobuf", action: "get", data: ProtobufJSON.object(rule))
    }

    private static func createProtobuf(_ arguments: Arguments) async throws {
        var rule = ProtobufRule()
        if let input = arguments.value("input") {
            try ProtobufJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyProtobufFlags(arguments, to: &rule)
        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "protobuf", action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules protobuf create 'api.example.com/*' --message-type demo.User`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "protobuf", action: "create", code: "invalid_input",
                message: "create needs --message-type naming a message the imported schemas define"
            )
        }
        let url = RuleCommand.resolveRulesFile(arguments)
        var file = try RuleCommand.loadRulesFile(url)
        file.protobufRules.append(rule)
        file.isProtobufEnabled = true
        try file.write(to: url)
        RulesEnvelope.emit(tool: "protobuf", action: "create", data: ProtobufJSON.object(rule))
    }

    private static func updateProtobuf(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "protobuf", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        var file = try RuleCommand.loadRulesFile(path)
        guard let index = file.protobufRules.firstIndex(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "protobuf", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        var rule = file.protobufRules[index]
        if let input = arguments.value("input") {
            try ProtobufJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyProtobufFlags(arguments, to: &rule)
        file.protobufRules[index] = rule
        try file.write(to: path)
        RulesEnvelope.emit(tool: "protobuf", action: "update", data: ProtobufJSON.object(rule))
    }

    private static func deleteProtobuf(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "protobuf", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        var file = try RuleCommand.loadRulesFile(path)
        let before = file.protobufRules.count
        file.protobufRules.removeAll { $0.id == id }
        guard file.protobufRules.count < before else {
            RulesEnvelope.fail(tool: "protobuf", action: "delete", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        try file.write(to: path)
        RulesEnvelope.emit(tool: "protobuf", action: "delete", data: ["deleted": id.uuidString])
    }

    private static func setProtobufEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        let path = RuleCommand.resolveRulesFile(arguments)
        var file = try RuleCommand.loadRulesFile(path)
        if let id = idArgument(arguments) {
            guard let index = file.protobufRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "protobuf", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.protobufRules[index].isEnabled = enabled
        } else {
            file.isProtobufEnabled = enabled
        }
        try file.write(to: path)
        RulesEnvelope.emit(tool: "protobuf", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyProtobufFlags(_ arguments: Arguments, to rule: inout ProtobufRule) throws {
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
        if let type = arguments.value("message-type") { rule.requestMessageType = type }
        if let type = arguments.value("response-message-type") { rule.responseMessageType = type }
        if let mode = arguments.value("payload-mode") {
            guard let parsed = ProtobufPayloadMode(rawValue: mode) else {
                throw CLIError("payload-mode must be auto|singleMessage|delimited")
            }
            rule.payloadMode = parsed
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

    // MARK: - Map Remote

    private static func mapRemote(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listMapRemote(arguments)
        case "get": try await getMapRemote(arguments)
        case "create": try await createMapRemote(arguments)
        case "update": try await updateMapRemote(arguments)
        case "delete": try await deleteMapRemote(arguments)
        case "enable": try await setMapRemoteEnabled(arguments, enabled: true)
        case "disable": try await setMapRemoteEnabled(arguments, enabled: false)
        default:
            throw CLIError("map-remote has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The Map Remote rules and the master switch, from the app when it owns the engine
    /// and from the rule file otherwise — the same transport the other tools use.
    private static func mapRemoteSnapshot(_ arguments: Arguments) async throws -> (rules: [MapRemoteRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.mapRemoteRules, file.isMapRemoteEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "map-remote"),
              let rules = result.mapRemoteRules else {
            throw CLIError("the GUI app did not return its live Map Remote rules")
        }
        return (rules, true)
    }

    private static func listMapRemote(_ arguments: Arguments) async throws {
        let snapshot = try await mapRemoteSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "map-remote",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(MapRemoteJSON.object)]
        )
    }

    private static func getMapRemote(_ arguments: Arguments) async throws {
        let snapshot = try await mapRemoteSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "map-remote", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "map-remote", action: "get", data: MapRemoteJSON.object(rule))
    }

    private static func createMapRemote(_ arguments: Arguments) async throws {
        var rule = MapRemoteRule()
        if let input = arguments.value("input") {
            try MapRemoteJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        if let host = arguments.value("to") {
            let (endpoint, path) = parseRemoteEndpoint(host)
            rule.destination = endpoint
            if let path { rule.destination.path = path }
        }
        try applyMapRemoteFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "map-remote", action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules map-remote create 'api.example.com/*' --to http://127.0.0.1:3000`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "map-remote", action: "create", code: "invalid_input",
                message: "create needs a destination, e.g. --to http://127.0.0.1:3000"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, mapRemoteRule: rule, tool: "map-remote")?.mapRemoteRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.mapRemoteRules.append(rule)
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "map-remote", action: "create", data: MapRemoteJSON.object(rule))
    }

    private static func updateMapRemote(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "map-remote", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await mapRemoteSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "map-remote", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try MapRemoteJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let host = arguments.value("to") {
            let (endpoint, path) = parseRemoteEndpoint(host)
            rule.destination = endpoint
            if let path { rule.destination.path = path }
        }
        try applyMapRemoteFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, mapRemoteRule: rule, tool: "map-remote")?.mapRemoteRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.mapRemoteRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "map-remote", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.mapRemoteRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "map-remote", action: "update", data: MapRemoteJSON.object(rule))
    }

    private static func deleteMapRemote(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "map-remote", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "map-remote"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.mapRemoteRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "map-remote", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setMapRemoteEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "map-remote"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.mapRemoteRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "map-remote", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.mapRemoteRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "map-remote", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "map-remote", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "map-remote", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyMapRemoteFlags(_ arguments: Arguments, to rule: inout MapRemoteRule) throws {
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
        if let preserve = try boolValue(arguments, "preserve-host") { rule.keepsOriginalHost = preserve }
        if let scheme = arguments.value("scheme") { rule.destination.scheme = MapRemoteDestination.normalizeScheme(scheme) }
        if let host = arguments.value("host") { rule.destination.host = host }
        if let port = arguments.value("port").flatMap(Int.init) {
            guard (1...65535).contains(port) else {
                throw CLIError("--port must be between 1 and 65535")
            }
            rule.destination.port = port
        }
        if let path = arguments.value("path") {
            let trimmed = path.trimmingCharacters(in: .whitespaces)
            rule.destination.path = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Parse `http://host:port/path`, `host:port` or a bare scheme.
    ///
    /// `--to` is the one-stop form: a full URL names scheme, host, port and path, and a
    /// bare `host:port` is read as https unless `--scheme` says otherwise.
    static func parseRemoteEndpoint(_ value: String) -> (MapRemoteDestination, String?) {
        var text = value.trimmingCharacters(in: .whitespaces)
        var scheme = "https"
        if let separator = text.range(of: "://") {
            scheme = MapRemoteDestination.normalizeScheme(String(text[text.startIndex..<separator.lowerBound]))
            text = String(text[separator.upperBound...])
        }
        var path: String?
        if let slash = text.firstIndex(of: "/") {
            path = String(text[slash...])
            text = String(text[..<slash])
        }
        var host = text
        var port = MapRemoteDestination.defaultPort(forScheme: scheme)
        if let colon = text.lastIndex(of: ":"), let parsedPort = Int(text[text.index(after: colon)...]) {
            host = String(text[..<colon])
            port = parsedPort
        }
        return (MapRemoteDestination(scheme: scheme, host: host, port: port), path)
    }


    // MARK: - Reverse Proxy

    private static func inlet(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listInlet(arguments)
        case "get": try await getInlet(arguments)
        case "create": try await createInlet(arguments)
        case "update": try await updateInlet(arguments)
        case "delete": try await deleteInlet(arguments)
        case "enable": try await setInletEnabled(arguments, enabled: true)
        case "disable": try await setInletEnabled(arguments, enabled: false)
        default:
            throw CLIError("reverse-proxy has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The entries and the master switch, from the app when it owns the engine and from
    /// the rule file otherwise — the same transport the other tools use.
    private static func inletSnapshot(_ arguments: Arguments) async throws -> (rules: [InletRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.inletRules, file.isInletEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "reverse-proxy"),
              let rules = result.inletRules else {
            throw CLIError("the GUI app did not return its live Reverse Proxy entries")
        }
        return (rules, true)
    }

    private static func listInlet(_ arguments: Arguments) async throws {
        let snapshot = try await inletSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "reverse-proxy",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(InletJSON.object)]
        )
    }

    private static func getInlet(_ arguments: Arguments) async throws {
        let snapshot = try await inletSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "reverse-proxy", action: "get", code: "not_found", message: "no entry with that id")
        }
        RulesEnvelope.emit(tool: "reverse-proxy", action: "get", data: InletJSON.object(rule))
    }

    private static func createInlet(_ arguments: Arguments) async throws {
        var rule = InletRule()
        if let input = arguments.value("input") {
            try InletJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let upstream = arguments.positional.first {
            let parsed = InletJSON.parseUpstream(upstream)
            // A positional upstream wins over `--input`'s host and port, but keeps the
            // local port and preserve flag a payload set.
            rule.upstreamHost = parsed.upstreamHost
            rule.upstreamPort = parsed.upstreamPort
            rule.upstreamScheme = parsed.upstreamScheme
        }
        try applyInletFlags(arguments, to: &rule)

        guard !rule.upstreamHost.isEmpty else {
            RulesEnvelope.fail(
                tool: "reverse-proxy", action: "create", code: "invalid_input",
                message: "create needs an upstream, e.g. `rules reverse-proxy create httpbin.org:443 --local-port 10000`"
            )
        }
        if let duplicate = InletMatcher.conflict(port: rule.localPort, in: try await inletSnapshot(arguments).rules, excluding: nil) {
            RulesEnvelope.fail(
                tool: "reverse-proxy", action: "create", code: "invalid_input",
                message: "local port \(rule.localPort) is already used by '\(duplicate.displayName)'"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, inletRule: rule, tool: "reverse-proxy")?.inletRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.inletRules.append(rule)
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "reverse-proxy", action: "create", data: InletJSON.object(rule))
    }

    private static func updateInlet(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "reverse-proxy", action: "update", code: "invalid_input", message: "update needs an entry id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await inletSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "reverse-proxy", action: "update", code: "not_found", message: "no entry with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try InletJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let upstream = arguments.positional.dropFirst().first {
            let parsed = InletJSON.parseUpstream(upstream)
            rule.upstreamHost = parsed.upstreamHost
            rule.upstreamPort = parsed.upstreamPort
            rule.upstreamScheme = parsed.upstreamScheme
        }
        try applyInletFlags(arguments, to: &rule)

        if let duplicate = InletMatcher.conflict(port: rule.localPort, in: snapshot.rules, excluding: rule.id) {
            RulesEnvelope.fail(
                tool: "reverse-proxy", action: "update", code: "invalid_input",
                message: "local port \(rule.localPort) is already used by '\(duplicate.displayName)'"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, inletRule: rule, tool: "reverse-proxy")?.inletRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.inletRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "reverse-proxy", action: "update", code: "not_found", message: "no entry with id \(id.uuidString)")
            }
            file.inletRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "reverse-proxy", action: "update", data: InletJSON.object(rule))
    }

    private static func deleteInlet(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "reverse-proxy", action: "delete", code: "invalid_input", message: "delete needs an entry id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "reverse-proxy"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.inletRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "reverse-proxy", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one entry; without one, flip the tool's master switch.
    private static func setInletEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "reverse-proxy"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.inletRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "reverse-proxy", action: enabled ? "enable" : "disable", code: "not_found", message: "no entry with id \(id.uuidString)")
                }
                file.inletRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "reverse-proxy", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "reverse-proxy", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "reverse-proxy", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyInletFlags(_ arguments: Arguments, to rule: inout InletRule) throws {
        if let name = arguments.value("name") { rule.name = name }
        if let enabled = try boolValue(arguments, "enabled") { rule.isEnabled = enabled }
        if let preserve = try boolValue(arguments, "preserve-host") { rule.keepsClientHost = preserve }
        if let localPort = arguments.value("local-port").flatMap(Int.init) {
            guard (0...65535).contains(localPort) else {
                throw CLIError("--local-port must be 0 (automatic) or 1–65535")
            }
            rule.localPort = localPort
        }
        if let scheme = arguments.value("scheme") { rule.upstreamScheme = InletRule.normalizeScheme(scheme) }
        if let host = arguments.value("host") { rule.upstreamHost = host.trimmingCharacters(in: .whitespaces) }
        if let port = arguments.value("port").flatMap(Int.init) {
            guard (1...65535).contains(port) else { throw CLIError("--port must be between 1 and 65535") }
            rule.upstreamPort = port
        }
        if let certificate = arguments.value("client-certificate") {
            let trimmed = certificate.trimmingCharacters(in: .whitespaces)
            rule.clientCertificatePath = trimmed.isEmpty ? nil : trimmed
        }
        if let key = arguments.value("client-key") {
            let trimmed = key.trimmingCharacters(in: .whitespaces)
            rule.clientKeyPath = trimmed.isEmpty ? nil : trimmed
        }
    }

    // MARK: - DNS Spoofing

    private static func dnsSpoofing(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listDns(arguments)
        case "get": try await getDns(arguments)
        case "create": try await createDns(arguments)
        case "update": try await updateDns(arguments)
        case "delete": try await deleteDns(arguments)
        case "enable": try await setDnsEnabled(arguments, enabled: true)
        case "disable": try await setDnsEnabled(arguments, enabled: false)
        default:
            throw CLIError("dns-spoofing has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The rules and the master switch, from the app when it owns the engine and from the
    /// rule file otherwise — the same transport the other tools use.
    private static func dnsSnapshot(_ arguments: Arguments) async throws -> (rules: [DnsRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.dnsRules, file.isDnsSpoofingEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "dns-spoofing"),
              let rules = result.dnsRules else {
            throw CLIError("the GUI app did not return its live DNS Spoofing rules")
        }
        return (rules, true)
    }

    private static func listDns(_ arguments: Arguments) async throws {
        let snapshot = try await dnsSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "dns-spoofing",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(DnsJSON.object)]
        )
    }

    private static func getDns(_ arguments: Arguments) async throws {
        let snapshot = try await dnsSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "dns-spoofing", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "dns-spoofing", action: "get", data: DnsJSON.object(rule))
    }

    private static func createDns(_ arguments: Arguments) async throws {
        var rule = DnsRule()
        if let input = arguments.value("input") {
            try DnsJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let host = arguments.positional.first { rule.host = host }
        try applyDnsFlags(arguments, to: &rule)

        guard !rule.host.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "dns-spoofing", action: "create", code: "invalid_input",
                message: "create needs a host, e.g. `rules dns-spoofing create api.example.com --to 127.0.0.1`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "dns-spoofing", action: "create", code: "invalid_input",
                message: "create needs an address to dial, e.g. --to 127.0.0.1"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, dnsRule: rule, tool: "dns-spoofing")?.dnsRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.dnsRules.append(rule)
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "dns-spoofing", action: "create", data: DnsJSON.object(rule))
    }

    private static func updateDns(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "dns-spoofing", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await dnsSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "dns-spoofing", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try DnsJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyDnsFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, dnsRule: rule, tool: "dns-spoofing")?.dnsRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.dnsRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "dns-spoofing", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.dnsRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "dns-spoofing", action: "update", data: DnsJSON.object(rule))
    }

    private static func deleteDns(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "dns-spoofing", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "dns-spoofing"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.dnsRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "dns-spoofing", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setDnsEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "dns-spoofing"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.dnsRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "dns-spoofing", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.dnsRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "dns-spoofing", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "dns-spoofing", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "dns-spoofing", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyDnsFlags(_ arguments: Arguments, to rule: inout DnsRule) throws {
        if let name = arguments.value("name") { rule.name = name }
        if let match = arguments.value("match") {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let enabled = try boolValue(arguments, "enabled") { rule.isEnabled = enabled }
        if let target = arguments.value("to") { rule.targetHost = target.trimmingCharacters(in: .whitespaces) }
        if let target = arguments.value("target") { rule.targetHost = target.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: - Network Throttling

    private static func throttling(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listThrottling(arguments)
        case "get": try await getThrottling(arguments)
        case "create": try await createThrottling(arguments)
        case "update": try await updateThrottling(arguments)
        case "delete": try await deleteThrottling(arguments)
        case "enable": try await setThrottlingEnabled(arguments, enabled: true)
        case "disable": try await setThrottlingEnabled(arguments, enabled: false)
        default:
            throw CLIError("throttling has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The rules and the master switch, from the app when it owns the engine and from the
    /// rule file otherwise — the same transport the other tools use.
    private static func throttlingSnapshot(_ arguments: Arguments) async throws -> (rules: [ThrottlingRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.throttlingRules, file.isThrottlingEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "throttling"),
              let rules = result.throttlingRules else {
            throw CLIError("the GUI app did not return its live Network Throttling rules")
        }
        return (rules, result.isThrottlingEnabled ?? true)
    }

    private static func listThrottling(_ arguments: Arguments) async throws {
        let snapshot = try await throttlingSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "throttling",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(ThrottlingJSON.object)]
        )
    }

    private static func getThrottling(_ arguments: Arguments) async throws {
        let snapshot = try await throttlingSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "throttling", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "throttling", action: "get", data: ThrottlingJSON.object(rule))
    }

    private static func createThrottling(_ arguments: Arguments) async throws {
        var rule = ThrottlingRule()
        if let input = arguments.value("input") {
            try ThrottlingJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        // A positional URL is the one-stop form: `rules throttling create 'cdn.example.com/*' --download-kbps 500`.
        if let url = arguments.positional.first { rule.url = url }
        try applyThrottlingFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "throttling", action: "create", code: "invalid_input",
                message: "create needs a URL pattern, e.g. `rules throttling create 'cdn.example.com/*' --download-kbps 500 --latency 200`"
            )
        }
        guard !rule.profile.isPassthrough else {
            RulesEnvelope.fail(
                tool: "throttling", action: "create", code: "invalid_input",
                message: "a rule that limits nothing changes nothing; set --download-kbps, --upload-kbps or --latency"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, throttlingRule: rule, tool: "throttling")?.throttlingRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.throttlingRules.append(rule)
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "throttling", action: "create", data: ThrottlingJSON.object(rule))
    }

    private static func updateThrottling(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "throttling", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await throttlingSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "throttling", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try ThrottlingJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyThrottlingFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, throttlingRule: rule, tool: "throttling")?.throttlingRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.throttlingRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "throttling", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.throttlingRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "throttling", action: "update", data: ThrottlingJSON.object(rule))
    }

    private static func deleteThrottling(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "throttling", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "throttling"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.throttlingRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "throttling", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setThrottlingEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "throttling"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.throttlingRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "throttling", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.throttlingRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "throttling", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "throttling", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "throttling", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyThrottlingFlags(_ arguments: Arguments, to rule: inout ThrottlingRule) throws {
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
        if let url = arguments.value("url") { rule.url = url }

        if let kbps = arguments.value("download-kbps").flatMap(Int.init) {
            guard kbps >= 0 else { throw CLIError("--download-kbps must be zero or more") }
            rule.profile.downBytesPerSecond = ThrottlingProfile.bytesPerSecond(fromKbps: kbps)
        }
        if let kbps = arguments.value("upload-kbps").flatMap(Int.init) {
            guard kbps >= 0 else { throw CLIError("--upload-kbps must be zero or more") }
            rule.profile.upBytesPerSecond = ThrottlingProfile.bytesPerSecond(fromKbps: kbps)
        }
        if let latency = arguments.value("latency").flatMap(Int.init) {
            guard latency >= 0 else { throw CLIError("--latency must be zero or more milliseconds") }
            rule.profile.latencyMilliseconds = latency
        }
    }

    // MARK: - Scripting

    private static func scripting(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listScripting(arguments)
        case "get": try await getScripting(arguments)
        case "create": try await createScripting(arguments)
        case "update": try await updateScripting(arguments)
        case "delete": try await deleteScripting(arguments)
        case "enable": try await setScriptingEnabled(arguments, enabled: true)
        case "disable": try await setScriptingEnabled(arguments, enabled: false)
        default:
            throw CLIError("scripting has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    /// The rules and the master switch, from the app when it owns the engine and from the
    /// rule file otherwise — the same transport the other tools use.
    private static func scriptingSnapshot(_ arguments: Arguments) async throws -> (rules: [ScriptRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.scriptRules, file.isScriptingEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "scripting"),
              let rules = result.scriptRules else {
            throw CLIError("the GUI app did not return its live scripting rules")
        }
        return (rules, true)
    }

    private static func listScripting(_ arguments: Arguments) async throws {
        let snapshot = try await scriptingSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "scripting",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(ScriptingJSON.object)]
        )
    }

    private static func getScripting(_ arguments: Arguments) async throws {
        let snapshot = try await scriptingSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "scripting", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "scripting", action: "get", data: ScriptingJSON.object(rule))
    }

    private static func createScripting(_ arguments: Arguments) async throws {
        var rule = ScriptRule()
        if let input = arguments.value("input") {
            try ScriptingJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyScriptingFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "scripting", action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules scripting create 'api.example.com/*' --request-file rewrite.js`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "scripting", action: "create", code: "invalid_input",
                message: "create needs --request-file, --response-file or --input carrying a script"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, scriptRule: rule, tool: "scripting")?.scriptRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.scriptRules.append(rule)
            file.isScriptingEnabled = true
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "scripting", action: "create", data: ScriptingJSON.object(rule))
    }

    private static func updateScripting(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "scripting", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await scriptingSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "scripting", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try ScriptingJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyScriptingFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, scriptRule: rule, tool: "scripting")?.scriptRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.scriptRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "scripting", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.scriptRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "scripting", action: "update", data: ScriptingJSON.object(rule))
    }

    private static func deleteScripting(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "scripting", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "scripting"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.scriptRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "scripting", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setScriptingEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "scripting"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.scriptRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "scripting", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.scriptRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "scripting", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "scripting", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "scripting", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    /// Apply the flags shared by `create` and `update`.
    ///
    /// Both script bodies travel as file paths, because a multi-line JavaScript snippet is
    /// not something a shell flag should carry; `--input` remains the escape hatch for a
    /// complete JSON rule, and `--request-script` / `--response-script` accept a short
    /// inline body for a one-liner.
    private static func applyScriptingFlags(_ arguments: Arguments, to rule: inout ScriptRule) throws {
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
        if let path = arguments.value("request-file") {
            rule.requestScript = try scriptText(at: path)
        }
        if let path = arguments.value("response-file") {
            rule.responseScript = try scriptText(at: path)
        }
        if let inline = arguments.value("request-script") { rule.requestScript = inline }
        if let inline = arguments.value("response-script") { rule.responseScript = inline }
    }

    /// Read one script body; `-` reads standard input, so a heredoc works.
    private static func scriptText(at path: String) throws -> String {
        if path == "-" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        }
        let expanded = (path as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: expanded, encoding: .utf8) else {
            throw CLIError("no readable JavaScript at \(expanded)")
        }
        return text
    }

    // MARK: - Breakpoint

    private static func breakpoint(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listBreakpoint(arguments)
        case "get": try await getBreakpoint(arguments)
        case "create": try await createBreakpoint(arguments)
        case "update": try await updateBreakpoint(arguments)
        case "delete": try await deleteBreakpoint(arguments)
        case "enable": try await setBreakpointEnabled(arguments, enabled: true)
        case "disable": try await setBreakpointEnabled(arguments, enabled: false)
        default:
            throw CLIError("breakpoint has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    private static func breakpointSnapshot(_ arguments: Arguments) async throws -> (rules: [BreakpointRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.breakpointRules, file.isBreakpointEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "breakpoint"),
              let rules = result.breakpointRules else {
            throw CLIError("the GUI app did not return its live breakpoint rules")
        }
        return (rules, result.isBreakpointEnabled ?? true)
    }

    private static func listBreakpoint(_ arguments: Arguments) async throws {
        let snapshot = try await breakpointSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "breakpoint",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(BreakpointJSON.object)]
        )
    }

    private static func getBreakpoint(_ arguments: Arguments) async throws {
        let snapshot = try await breakpointSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "breakpoint", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "breakpoint", action: "get", data: BreakpointJSON.object(rule))
    }

    private static func createBreakpoint(_ arguments: Arguments) async throws {
        var rule = BreakpointRule()
        if let input = arguments.value("input") {
            try BreakpointJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyBreakpointFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "breakpoint", action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules breakpoint create 'api.example.com/*'`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "breakpoint", action: "create", code: "invalid_input",
                message: "create needs at least one of break_on_request or break_on_response enabled"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, breakpointRule: rule, tool: "breakpoint")?.breakpointRule ?? rule
        } else {
            let url = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(url)
            file.breakpointRules.append(rule)
            file.isBreakpointEnabled = true
            try file.write(to: url)
        }
        RulesEnvelope.emit(tool: "breakpoint", action: "create", data: BreakpointJSON.object(rule))
    }

    private static func updateBreakpoint(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "breakpoint", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await breakpointSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "breakpoint", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try BreakpointJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyBreakpointFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, breakpointRule: rule, tool: "breakpoint")?.breakpointRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.breakpointRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "breakpoint", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.breakpointRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "breakpoint", action: "update", data: BreakpointJSON.object(rule))
    }

    private static func deleteBreakpoint(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "breakpoint", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "breakpoint"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.breakpointRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "breakpoint", action: "delete", data: ["id": id.uuidString])
    }

    private static func setBreakpointEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "breakpoint"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.breakpointRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(tool: "breakpoint", action: enabled ? "enable" : "disable", code: "not_found", message: "no rule with id \(id.uuidString)")
                }
                file.breakpointRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "breakpoint", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "breakpoint", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "breakpoint", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func applyBreakpointFlags(_ arguments: Arguments, to rule: inout BreakpointRule) throws {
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
        if let req = try boolValue(arguments, "request") ?? boolValue(arguments, "break-on-request") {
            rule.breakOnRequest = req
        }
        if let resp = try boolValue(arguments, "response") ?? boolValue(arguments, "break-on-response") {
            rule.breakOnResponse = resp
        }
    }

    // MARK: - WebSocket

    /// `websocket on|off` — the frame rules' master switch, from its own command.
    static func setWebSocketToolSwitch(enabled: Bool, arguments: Arguments) async throws {
        try await setToolSwitch(fileTool: "websocket", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "websocket", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    private static func webSocket(action: String, arguments: Arguments) async throws {
        switch action {
        case "list": try await listWebSocket(arguments)
        case "get": try await getWebSocket(arguments)
        case "create": try await createWebSocket(arguments)
        case "update": try await updateWebSocket(arguments)
        case "delete": try await deleteWebSocket(arguments)
        case "enable": try await setWebSocketEnabled(arguments, enabled: true)
        case "disable": try await setWebSocketEnabled(arguments, enabled: false)
        default:
            throw CLIError("websocket has no '\(action)' action", hint: "list|get|create|update|delete|enable|disable")
        }
    }

    private static func webSocketSnapshot(_ arguments: Arguments) async throws -> (rules: [WebSocketRule], enabled: Bool) {
        guard RuleCommand.appOwned(for: arguments) else {
            let file = try RuleCommand.loadRulesFile(RuleCommand.resolveRulesFile(arguments))
            return (file.webSocketRules, file.isWebSocketScriptingEnabled)
        }
        guard let result = try await RuleCommand.deliver(.listBundles, tool: "websocket"),
              let rules = result.webSocketRules else {
            throw CLIError("the GUI app did not return its live WebSocket rules")
        }
        return (rules, result.isWebSocketScriptingEnabled ?? true)
    }

    private static func listWebSocket(_ arguments: Arguments) async throws {
        let snapshot = try await webSocketSnapshot(arguments)
        var rules = snapshot.rules
        if let only = try boolValue(arguments, "enabled") {
            rules = rules.filter { $0.isEnabled == only }
        }
        RulesEnvelope.emit(
            tool: "websocket",
            action: "list",
            data: ["enabled": snapshot.enabled, "rules": rules.map(WebSocketRuleJSON.object)]
        )
    }

    private static func getWebSocket(_ arguments: Arguments) async throws {
        let snapshot = try await webSocketSnapshot(arguments)
        guard let id = idArgument(arguments),
              let rule = snapshot.rules.first(where: { $0.id == id })
        else {
            RulesEnvelope.fail(tool: "websocket", action: "get", code: "not_found", message: "no rule with that id")
        }
        RulesEnvelope.emit(tool: "websocket", action: "get", data: WebSocketRuleJSON.object(rule))
    }

    private static func createWebSocket(_ arguments: Arguments) async throws {
        var rule = WebSocketRule()
        if let input = arguments.value("input") {
            try WebSocketRuleJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        if let url = arguments.positional.first { rule.url = url }
        try applyWebSocketFlags(arguments, to: &rule)

        guard !rule.url.trimmingCharacters(in: .whitespaces).isEmpty else {
            RulesEnvelope.fail(
                tool: "websocket", action: "create", code: "invalid_input",
                message: "create needs a URL, e.g. `rules websocket create 'chat.example.com/socket' --script-file stub.js`"
            )
        }
        guard rule.isActionable else {
            RulesEnvelope.fail(
                tool: "websocket", action: "create", code: "invalid_input",
                message: "create needs --script, --script-file or --input carrying the JavaScript that runs per message"
            )
        }

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.add, webSocketRule: rule, tool: "websocket")?.webSocketRule ?? rule
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.webSocketRules.append(rule)
            file.isWebSocketScriptingEnabled = true
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "websocket", action: "create", data: WebSocketRuleJSON.object(rule))
    }

    private static func updateWebSocket(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "websocket", action: "update", code: "invalid_input", message: "update needs a rule id")
        }
        let path = RuleCommand.resolveRulesFile(arguments)
        let snapshot = try await webSocketSnapshot(arguments)
        guard var rule = snapshot.rules.first(where: { $0.id == id }) else {
            RulesEnvelope.fail(tool: "websocket", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
        }
        if let input = arguments.value("input") {
            try WebSocketRuleJSON.apply(try readJSONObject(at: input), to: &rule)
        }
        try applyWebSocketFlags(arguments, to: &rule)

        if RuleCommand.appOwned(for: arguments) {
            rule = try await RuleCommand.deliver(.update, webSocketRule: rule, tool: "websocket")?.webSocketRule ?? rule
        } else {
            var file = try RuleCommand.loadRulesFile(path)
            guard let index = file.webSocketRules.firstIndex(where: { $0.id == id }) else {
                RulesEnvelope.fail(tool: "websocket", action: "update", code: "not_found", message: "no rule with id \(id.uuidString)")
            }
            file.webSocketRules[index] = rule
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "websocket", action: "update", data: WebSocketRuleJSON.object(rule))
    }

    private static func deleteWebSocket(_ arguments: Arguments) async throws {
        guard let id = idArgument(arguments) else {
            RulesEnvelope.fail(tool: "websocket", action: "delete", code: "invalid_input", message: "delete needs a rule id")
        }
        if RuleCommand.appOwned(for: arguments) {
            _ = try await RuleCommand.deliver(
                .remove, target: RuleCommand.Selector(id: id, name: nil, url: nil), tool: "websocket"
            )
        } else {
            let path = RuleCommand.resolveRulesFile(arguments)
            var file = try RuleCommand.loadRulesFile(path)
            file.webSocketRules.removeAll { $0.id == id }
            try file.write(to: path)
        }
        RulesEnvelope.emit(tool: "websocket", action: "delete", data: ["id": id.uuidString])
    }

    /// With an id, flip one rule; without one, flip the tool's master switch.
    private static func setWebSocketEnabled(_ arguments: Arguments, enabled: Bool) async throws {
        if let id = idArgument(arguments) {
            if RuleCommand.appOwned(for: arguments) {
                _ = try await RuleCommand.deliver(
                    enabled ? .enable : .disable,
                    target: RuleCommand.Selector(id: id, name: nil, url: nil),
                    tool: "websocket"
                )
            } else {
                let path = RuleCommand.resolveRulesFile(arguments)
                var file = try RuleCommand.loadRulesFile(path)
                guard let index = file.webSocketRules.firstIndex(where: { $0.id == id }) else {
                    RulesEnvelope.fail(
                        tool: "websocket", action: enabled ? "enable" : "disable",
                        code: "not_found", message: "no rule with id \(id.uuidString)"
                    )
                }
                file.webSocketRules[index].isEnabled = enabled
                try file.write(to: path)
            }
            RulesEnvelope.emit(tool: "websocket", action: enabled ? "enable" : "disable", data: ["id": id.uuidString, "enabled": enabled])
            return
        }
        try await setToolSwitch(fileTool: "websocket", enabled: enabled, arguments: arguments)
        RulesEnvelope.emit(tool: "websocket", action: enabled ? "enable" : "disable", data: ["enabled": enabled])
    }

    /// Apply the flags shared by `create` and `update`. The script travels as a file path
    /// or an inline body; `--input` remains the escape hatch for a complete JSON rule.
    private static func applyWebSocketFlags(_ arguments: Arguments, to rule: inout WebSocketRule) throws {
        if let name = arguments.value("name") { rule.name = name }
        // `create` takes the pattern positionally; `update` has the id there, so it needs
        // the flag to be able to change the URL at all.
        if let url = arguments.value("url") { rule.url = url }
        if let method = arguments.value("method") { rule.method = MethodMatch(method) }
        if let match = arguments.value("match") {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let enabled = try boolValue(arguments, "enabled") { rule.isEnabled = enabled }
        if let include = try boolValue(arguments, "include-subpaths") { rule.includePath = include }
        if let direction = arguments.value("direction") {
            guard let parsed = WebSocketDirectionFilter(rawValue: direction)
                ?? WebSocketDirectionFilter(direction: direction) else {
                throw CLIError("--direction must be both, client or server")
            }
            rule.direction = parsed
        }
        if let opcode = arguments.value("opcode") { rule.opcode = opcode.lowercased() }
        if let path = arguments.value("script-file") { rule.script = try scriptText(at: path) }
        if let inline = arguments.value("script") { rule.script = inline }
    }

    // MARK: - SSL Proxying

    private static func sslProxying(action: String, arguments: Arguments) async throws {        switch action {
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
            case "map-remote": file.isMapRemoteEnabled = enabled
            case "reverse-proxy": file.isInletEnabled = enabled
            case "dns-spoofing": file.isDnsSpoofingEnabled = enabled
            case "scripting": file.isScriptingEnabled = enabled
            case "breakpoint": file.isBreakpointEnabled = enabled
            case "websocket": file.isWebSocketScriptingEnabled = enabled
            case "throttling": file.isThrottlingEnabled = enabled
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
