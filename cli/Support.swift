import Foundation
import Dispatch
import RuleKit
import LogKit
import Logging

/// Shared argument-parsing helpers for the CLI. Hand-rolled on purpose: a debugging
/// proxy that pulls in a package manager's worth of argument libraries does not earn it.
struct Arguments {
    /// Raw tokens as passed on the command line (after the program name).
    let tokens: [String]
    /// Words that were not part of a `--flag value` pair.
    let positional: [String]
    /// Values for flags that take one, keyed without the leading dashes.
    let values: [String: String]
    private let positionalIndices: [Int]

    init(_ arguments: [String], inheritedValues: [String: String] = [:]) {
        self.tokens = arguments
        var positional: [String] = []
        var positionalIndices: [Int] = []
        var values = inheritedValues

        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            guard let name = Self.optionName(token) else {
                positional.append(token)
                positionalIndices.append(index)
                index += 1
                continue
            }
            if Self.booleanOptions.contains(name) {
                values[name] = ""
                index += 1
            } else if index + 1 < arguments.count, Self.optionName(arguments[index + 1]) == nil {
                values[name] = arguments[index + 1]
                index += 2
            } else {
                values[name] = ""
                index += 1
            }
        }
        self.positional = positional
        self.values = values
        self.positionalIndices = positionalIndices
    }

    private static let booleanOptions: Set<String> = [
        "activate", "certificate-only", "detach", "dry-run", "enable-magisk", "errors-only",
        "fail-on-match", "follow", "force", "h", "help", "host-only", "include-non-success",
        "include-physical", "json", "magisk", "no-magisk", "open", "pem", "pinned", "print",
        "remove", "saved", "short", "text", "v", "version", "via-proxy",
    ]

    /// The option name behind a token, or nil when the token is a positional value.
    ///
    /// `--output` and `-o` both count, so a script written against the shipped
    /// `proxymaxx-cli` (`-o`, `-i`, `-m`) runs here unchanged. A leading dash followed by a
    /// digit stays positional, which is what keeps `--by -1` reading as a value.
    private static func optionName(_ token: String) -> String? {
        if token.hasPrefix("--"), token.count > 2 {
            return String(token.dropFirst(2))
        }
        if token.hasPrefix("-"), token.count > 1, let first = token.dropFirst().first, first.isLetter {
            return String(token.dropFirst())
        }
        return nil
    }

    /// Everything after `word` in the original token order — subcommand dispatch.
    func after(_ word: String) -> Arguments {
        guard let position = positional.firstIndex(of: word) else {
            return Arguments([])
        }
        let index = positionalIndices[position]
        return Arguments(Array(tokens[(index + 1)...]), inheritedValues: values)
    }

    func has(_ name: String) -> Bool { values[name] != nil }
    func value(_ name: String) -> String? { values[name] }

    /// Every occurrence of a repeatable flag, in the order given.
    ///
    /// `values` keeps one entry per name, which is right for a flag that means one thing
    /// once; `-H` repeats and each repeat must survive, so `compose` reads them here.
    func allValues(_ name: String) -> [String] {
        var collected: [String] = []
        var index = 0
        while index < tokens.count {
            guard Self.optionName(tokens[index]) == name else {
                index += 1
                continue
            }
            if index + 1 < tokens.count, Self.optionName(tokens[index + 1]) == nil {
                collected.append(tokens[index + 1])
                index += 2
            } else {
                index += 1
            }
        }
        return collected
    }
}

extension CommandLine {
    /// Everything after the program name.
    static var operandArguments: [String] {
        Array(arguments.dropFirst())
    }
}

/// Terminal help text, written for both humans and agents choosing a command.
enum Help {
    static let text = """
    proxymaxx-cli — headless companion CLI for the ProxyMaxx debugging proxy

    Usage:
      proxymaxx-cli serve   [--port N] [--socks-port N] [--rules PATH] [--flow-mode summary|full]
                           [--upstream-socks HOST[:PORT]] [--out PATH] [--detach]
                           Run the MITM proxy headless. Flow lines stream as NDJSON on
                           stdout; status notices go to stderr. Watches the rule file and
                           reloads Map Local rules into the live engine when it changes.
                           --upstream-socks tunnels every origin dial through another
                           SOCKS5 proxy (default port 1080), so DNS and egress both leave
                           from the hop; TLS still runs end to end.
                           Refuses to start when a proxy (GUI app or serve) is running.
                           --detach starts the engine in the background and returns, so an
                           agent gets fire-and-forget; read the session afterwards with
                           `proxymaxx-cli flows`. --out names the session log (default under
                           Application Support/ProxyMaxx/session.ndjson).
      proxymaxx-cli stop   [--force]
                           Ask the process that owns the engine (CLI or app) to stop.
                           Idempotent: stopping when nothing runs still succeeds. Also
                           repairs a system proxy left pointing at a dead engine when
                           the leftover registry proves an unclean exit wrote it.
      proxymaxx-cli flows  [--filter TEXT] [--method M] [--http2] [--errors-only] [--host H]
                           [--app A] [--connection N] [--pinned] [--saved] [--since 30s|5m|2h|1d]
                           [--limit N] [--flow-mode summary|full] [--out PATH] [--follow] [--text]
                           [--fail-on-match] [--format har [--output PATH]]
                           Print captured flows from the session log, narrowed exactly
                           like the app's filter bar. --http2 keeps only the flows that
                           spoke HTTP/2 — intercepted tunnels, the direct client leg,
                           and cleartext h2c tunnels all share the tag. --connection N
                           keeps only the flows that rode the h2 tunnel numbered N, the
                           `#N` badge the app shows on decoded HTTP/2 rows. --follow
                           tails new flows until interrupted or the engine stops,
                           printing each flow once from its closing snapshot; while an
                           engine runs it skips what the session already captured. One
                           NDJSON object per line, the same shape `serve` streams;
                           --text prints one line per flow. --fail-on-match exits 4
                           after printing when any flow matched. --format har writes
                           the selected flows as one HTTP Archive instead: to stdout
                           by default, or to --output PATH. The same filters apply,
                           so an archive can hold one host or one app. It cannot be
                           combined with --follow or --text.
      proxymaxx-cli flows diff ID_A ID_B  [--format unified|json|summary] [--out PATH]
                           [--body-lines N]
      proxymaxx-cli flows diff --file-a A.har --file-b B.har [--entry-a N] [--entry-b N]
                           Compare two captured exchanges: two flows from the session
                           log, two entries from HTTP Archives, or one of each. Prints a
                           unified diff by default, or --format json / summary. Exits 1
                           when the two are identical, so `... && echo same` reads
                           naturally.
      proxymaxx-cli compose --url URL [-H "Name: value"]... [--method M]
                           [--body TEXT | --body-file PATH] [--via-proxy] [--port N]
                           [--timeout SECONDS] [--format text|json|full]
      proxymaxx-cli compose --saved NAME [route and format flags as above]
      proxymaxx-cli compose list [--json]
      proxymaxx-cli compose save --name NAME --url URL [-H …] [--method] [--body|--body-file]
      proxymaxx-cli compose delete --name NAME
                           Send an ad-hoc request and print the exchange in the same shape
                           `flows` emits. `direct` (default) dials the origin regardless of
                           proxy state; `--via-proxy` points at --port, else the running
                           engine, else 9090, so rules and capture apply. --format full adds
                           headers and a body preview. Exit 1 on a transport failure or a
                           URL that does not parse, 2 on usage. The saved collection is
                           compose.json; `save` replaces a request of the same name, and
                           the app sees CLI writes the next time its Compose window opens.
      proxymaxx-cli status                 Print owner/pid/ports of the running proxy.
      proxymaxx-cli mcp    [--rules PATH] [--out PATH]
                           Run the Model Context Protocol (MCP) server over stdio
                           JSON-RPC 2.0, exposing ProxyMaxx proxy, flow, compose,
                           rule, breakpoint, bundle, protobuf, cert and android tools.
      proxymaxx-cli version [--short] [--json]
                           Print the installed version of ProxyMaxx. --short prints
                           the version number only; --json prints a JSON object with
                           bundle and install details. -v and --version also work.
      proxymaxx-cli report [--open | --print]
                           Print the tail of the newest local log (Logs/0.log). --open
                           opens a prefilled GitHub new-issue page carrying it; --print
                           prints that page's URL instead.
      proxymaxx-cli proxy on | off | status   Manage the macOS system HTTP/HTTPS proxy.
      proxymaxx-cli proxy-host             Print local proxy IP and port as JSON for scripts.
      proxymaxx-cli maplocal on | off      Toggle the Map Local tool.
      proxymaxx-cli rules block-list  list | get <id> | create <url> | update <id>
                                      | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli rules protobuf    list | get <id> | create <url> | update <id>
                                      | delete <id> | enable [<id>] | disable [<id>]
                           Decode Protobuf and gRPC bodies with your own schemas. Fields:
                           --message-type, --response-message-type,
                           --payload-mode auto|singleMessage|delimited, plus the shared
                           --name --method --match --include-subpaths --enabled. A gRPC
                           body is deframed automatically; a body that carries
                           `messageType=` in its Content-Type needs no rule.
      proxymaxx-cli protobuf list | import <schema.desc> | delete <fileName>
                           Imported descriptor sets (protoc --include_imports
                           --descriptor_set_out) and the message types they define. A
                           schema is saved under Application Support/ProxyMaxx/protobuf;
                           importing the same file name replaces it.
      proxymaxx-cli rules allow-list  <same actions>
                           Manage the Allow and Block lists. A block match is refused with
                           the rule's status and body (403 "Blocked by ProxyMaxx" by
                           default) instead of reaching the server. The allow list is
                           checked first, so a match there exempts a request from every
                           block rule. Fields: --name --method --match
                           contains|wildcard|regex|exact --include-subpaths --status
                           --body --enabled. An id flips or edits one rule; no id flips the
                           tool's master switch.
      proxymaxx-cli clear-session          Empty the app's captured flows (app must be open).

      proxymaxx-cli rules map-local list | get <id> | create <url> | update <id> | delete <id>
                                    | enable [<id>] | disable [<id>]
      proxymaxx-cli rules reverse-proxy list | get <id> | create <host:port> | update <id>
                                    | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli reverse-proxy on | off
                           A Reverse Proxy entry opens a local port and forwards it to a
                           fixed upstream, so a client that cannot use a proxy is pointed
                           at http://localhost:<local port> instead. Fields: --local-port N
                           (0 = automatic), --host, --port, --scheme http|https,
                           --preserve-host BOOL, --client-certificate PATH,
                           --client-key PATH, --name, --enabled. A positional upstream
                           accepts host:port or scheme://host[:port]. The exchange is
                           captured like proxied traffic, so Map Local and the rest apply.
                           A client identity is a .p12/.pfx bundle, or a PEM certificate
                           plus --client-key; a passphrase lives in the login keychain.
      proxymaxx-cli rules dns-spoofing list | get <id> | create <host> | update <id>
                                    | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli dns-spoofing on | off
                           Send a matched host name's dial to another address without
                           changing the client's URL, Host header or TLS SNI. Fields:
                           --to ADDR (or --target), --match contains|wildcard|regex|exact,
                           --name, --enabled. A positional host names the pattern.
                           The captured flow keeps the original URL and names the rule.
      proxymaxx-cli rules scripting list | get <id> | create <url> | update <id>
                                    | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli scripting on | off
                           Run JavaScript over matched requests and responses. Fields:
                           --request-file PATH|- and --response-file PATH|- (or the inline
                           --request-script / --response-script), plus the shared --name
                           --method --match --include-subpaths --enabled. A request script
                           mutates `request` or assigns `response` to answer without a
                           dial; a response script mutates `response`.
      proxymaxx-cli rules breakpoint list | get <id> | create <url> | update <id>
                                     | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli breakpoint on | off
      proxymaxx-cli breakpoint list | get <id>
      proxymaxx-cli breakpoint resume <id> [--method M] [--url URL] [--status N]
                                      [-H "Name: value"]... [--body TEXT | --body-file PATH]
      proxymaxx-cli breakpoint respond <id> [--status N] [-H "Name: value"]...
                                       [--body TEXT | --body-file PATH]
      proxymaxx-cli breakpoint abort <id>
                           Pause matched requests, responses, or opaque tunnels to inspect,
                           edit, mock, resume, or abort them live. Rule flags: --request
                           BOOL, --response BOOL, plus --name --method --match
                           --include-subpaths --enabled.
      proxymaxx-cli ws list
      proxymaxx-cli ws push <flow-id> --direction client|server
                            --opcode text|binary|ping|pong|close
                            [--body TEXT | --body-file PATH | --base64 B64]
                           Push a frame into an open WebSocket connection, addressed by
                           the flow id of its handshake. `server` writes toward the client
                           (a server push), `client` toward the origin; the relay masks
                           per direction and records the frame as injected. Requires a
                           running engine; `ws list` names the connections.
      proxymaxx-cli rules websocket list | get <id> | create <url> | update <id>
                                     | delete <id> | enable [<id>] | disable [<id>]
                           Run JavaScript over the frames of a connection whose handshake
                           matched. Fields: --script-file PATH|- or --script BODY,
                           --direction both|client|server, --opcode text|binary, plus
                           --name --method --match --include-subpaths --enabled. The script
                           sees `frame` and returns nothing to forward unchanged,
                           {forward:false} to drop, {payload:"…"} to rewrite, or
                           {send:{opcode,payload}} to write a synthetic frame. Control
                           frames are never scripted. `disable` with no id flips the tool.
      proxymaxx-cli rules ssl-proxying list | create --list include|exclude --pattern P
                                    | delete --list include|exclude --pattern P
                                    | enable | disable
      proxymaxx-cli rules throttling  list | get <id> | create <url> | update <id>
                                    | delete <id> | enable [<id>] | disable [<id>]
      proxymaxx-cli throttling on | off
                            Slow matched traffic to a simulated link. Fields: --download-kbps N,
                            --upload-kbps N (empty or 0 = no limit), --latency N (milliseconds
                            added before the first byte), plus the shared --name --method
                            --match --include-subpaths --enabled. Throttling shapes how fast a
                            forwarded exchange moves; it never decides whether the request is
                            sent, so Map Local, Map Remote and the Allow/Block lists still
                            apply. `network-condition` is accepted as the same tool.
                           JSON rule surface mirroring the shipped `proxymaxx-cli`, with the
                           same envelope: {"api_version":1,"ok":…,"tool":…,"action":…,…}.
                           map-local create/update take --path [--kind file|directory]
                           [--delay-ms N] [--name N] [--method M] [--match wildcard|regex|
                           contains|exact] [--include-subpaths BOOL] [--enabled BOOL]
                           [--input PATH|-]; update also needs the rule id positionally.
                           Other tools answer with an `unsupported` envelope.

      proxymaxx-cli bundle import ZIP [--activate] [--rules PATH]
      proxymaxx-cli bundle list [--text] [--rules PATH]
      proxymaxx-cli bundle show <name|id|slug> [--rules PATH]
      proxymaxx-cli bundle activate <name|id|slug> [--rules PATH]
      proxymaxx-cli bundle deactivate <name|id|slug> [--rules PATH]
      proxymaxx-cli bundle remove <name|id|slug> [--rules PATH]
      proxymaxx-cli bundle export [<name|id|slug>] --output ZIP [--rules PATH]
                                 [--include RULE[,RULE...]] [--name NAME]
                           Portable ZIPs contain rules and their response files or directories.
                           Import defaults off; --activate enables the imported rules and
                           disables every other rule. Deactivate disables only bundle members;
                           remove deletes their rules and managed response files.
                           Export without a selector includes all current rules; --include
                           selects names, URLs or ids. Fresh exports use --name or the output
                           basename and do not create a local bundle. Existing ZIPs are never
                           overwritten. List emits NDJSON; show emits a JSON object.

      proxymaxx-cli rule list      [--rules PATH] [--text]
      proxymaxx-cli rule add       --url PATTERN --file PATH [--method M] [--name NAME]
                                  [--style contains|wildcard|regex|exact] [--host-only]
                                  [--delay SECONDS]
      proxymaxx-cli rule import-har <file.har> [--include-non-success] [--dry-run]
                           Import a HAR capture as Map Local overrides: every entry
                           with a response body becomes one rule whose destination is
                           a full HTTP/1.1 response file written into the app's
                           map-local directory, exactly like the GUI's Import HAR.
                           Only 2xx responses are imported by default;
                           --include-non-success adds the rest. --dry-run lists what
                           would be imported as NDJSON without writing anything.
                           Emits one NDJSON rule per import on stdout.
      proxymaxx-cli rule template  [--out PATH] [--force] [--print]
                           Write a starter HTTP/1.1 response file for Local Override.
                           With no --out, a fresh default_message_<8>.http under the
                           app's map-local directory; stdout is {"path":…,"bytes":…}.
                           --print (or --out -) prints the template itself. An existing
                           path is refused unless --force, so edits are never lost.
      proxymaxx-cli rule remove    (--id UUID | --name NAME | --url PATTERN)
      proxymaxx-cli rule enable    (--id UUID | --name NAME | --url PATTERN)
      proxymaxx-cli rule disable   (--id UUID | --name NAME | --url PATTERN)
      proxymaxx-cli rule move      --id UUID --by (-1|1 ...)
      proxymaxx-cli rule clear

      proxymaxx-cli export [--print] [--shell zsh|bash|fish] [--profile PATH]
                           [--remove]
                           Add this binary's folder to PATH so `proxymaxx-cli` runs
                           from any terminal. Appends a marked block to the shell
                           profile; open a new terminal, or run
                           `source ~/.zshrc` in this one. --print prints the export
                           line and writes nothing; --remove deletes the block.
      proxymaxx-cli export --output PATH [--mode all|enabledRules]
      proxymaxx-cli import --input  PATH [--mode append|override]
                           Transfer the map local rule configuration as JSON.
      proxymaxx-cli cert status | cert install | cert uninstall | cert export --out PATH

      proxymaxx-cli android devices
      proxymaxx-cli android install [--serial S] [--mode auto|google-apis|play-magisk|manual]
                                    [--magisk] [--no-magisk] [--certificate-only]
                                    [--include-physical]
                           One-click emulator setup from the shell: start the proxy if none
                           is running, install the root CA as a system certificate, point
                           the device at the proxy (or its tunnel), and install and launch
                           the tunnel app. Uses `adb root` on Google APIs images; on a
                           Google Play AVD the bundled Magisk route runs only with
                           `--magisk` (or `--mode play-magisk`), which is the consent the
                           GUI's toggle would otherwise give. Prints one NDJSON step object
                           per transition on stdout. `prepare` is the same command.
                           --certificate-only reinstalls the CA after a reboot without
                           touching the proxy or the tunnel. --mode manual prints the exact
                           installer command and touches nothing.
      proxymaxx-cli android status [--serial S]
                           Print one JSON object: whether the CA is in the system store,
                           the device's HTTP proxy, and whether the tunnel app is installed.
                           Read-only; needs no engine.
      proxymaxx-cli android revert  [--serial S] [--magisk|--no-magisk]
                                    [--include-physical]
                           Clear the proxy, remove the certificate and tunnel app, and
                           return a Magisk-patched AVD to its stock boot.

      proxymaxx-cli paths

    Default rule commands use the app's live state over IPC while the GUI owns the proxy;
    otherwise they read and write its JSON rule file. Explicit --rules PATH always targets
    that file, never the GUI. `serve` watches its rule file and applies edits without a
    restart. Short options (-o, -i, -m) are accepted alongside the long ones.
    """
}

/// Exit codes the CLI uses, deliberately reserved to stable values an agent can branch on.
enum ExitCode {
    static let success: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 2
    /// `serve` found an engine it must not double-run: either the GUI app or another
    /// `proxymaxx-cli serve` is on the port. Agents can branch on it to switch to attach mode.
    static let proxyAlreadyRunning: Int32 = 3
    /// `flows --fail-on-match` printed at least one selected flow.
    static let matchedFlows: Int32 = 4
}

/// Print one line to stderr so agents tailing the process see progress without it
/// polluting the NDJSON flow stream on stdout.
func note(_ message: String) {
    FileHandle.standardError.write(Data("[proxymaxx-cli] \(message)\n".utf8))
    LogKit.record(message, component: "CLI")
}

func fail(_ message: String, usage: Bool = false) -> Never {
    FileHandle.standardError.write(Data("[proxymaxx-cli] error: \(message)\n".utf8))
    LogKit.record("error: \(message)", component: "CLI", level: .error)
    if usage { print(Help.text) }
    exit(usage ? ExitCode.usage : ExitCode.failure)
}

/// The JSON envelope every `rules` command emits, matching the shape `proxymaxx-cli`
/// uses so an agent that already parses the shipped tool can parse this one:
///
///     {"api_version":1,"ok":true,"tool":"map-local","action":"list","data":{…}}
///
/// Errors carry `{"code","message"}` in place of `data`. Keys are sorted so two runs
/// with the same state are byte-identical.
enum RulesEnvelope {
    static func text(tool: String, action: String, data: Any? = nil, code: String? = nil, message: String? = nil) -> String {
        var object: [String: Any] = [
            "api_version": 1,
            "ok": code == nil,
            "tool": tool,
            "action": action,
        ]
        if let data { object["data"] = data }
        if let code { object["error"] = ["code": code, "message": message ?? code] }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
            ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// Print a success envelope and return, so the caller continues normally.
    static func emit(tool: String, action: String, data: Any? = nil) {
        print(text(tool: tool, action: action, data: data))
    }

    /// Print an error envelope and exit non-zero: the command completed, it just failed.
    static func fail(tool: String, action: String, code: String, message: String) -> Never {
        print(text(tool: tool, action: action, code: code, message: message))
        exit(ExitCode.failure)
    }
}

/// Convert a `MapLocalRule` into the flat JSON object the `rules map-local` commands
/// read and write. Field names follow `proxymaxx-cli` where the concepts line up
/// (`enabled`, `method`, `url`, `match`, `include_subpaths`, `path`, `delay_ms`); `kind`
/// is ours alone, because a ProxyMaxx rule carries a file and a directory at once and
/// this build models `Map To` as one exclusive choice.
enum MapLocalJSON {
    static func object(_ rule: MapLocalRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "path": rule.destination.path,
            "kind": rule.destination.isFile ? "file" : "directory",
            "delay_ms": Int((rule.responseDelay * 1000).rounded()),
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored
    /// rather than fatal so a payload written for the shipped `proxymaxx-cli` still loads
    /// the fields both tools share.
    static func apply(_ object: [String: Any], to rule: inout MapLocalRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let delay = object["delay_ms"] as? Int { rule.responseDelay = Double(delay) / 1000 }
        if let path = object["path"] as? String {
            let kind = (object["kind"] as? String) ?? (rule.destination.isFile ? "file" : "directory")
            rule.destination = kind == "directory" ? .directory(expanded(path)) : .file(expanded(path))
        } else if let kind = object["kind"] as? String, !rule.destination.path.isEmpty {
            rule.destination = kind == "directory" ? .directory(rule.destination.path) : .file(rule.destination.path)
        }
    }

    static func expanded(_ path: String) -> String { (path as NSString).expandingTildeInPath }
}

/// Convert a `BlockRule` into the flat JSON object the `rules block-list` and
/// `rules allow-list` commands read and write.
///
/// Field names follow `MapLocalJSON` where the concepts line up (`enabled`, `method`,
/// `url`, `match`, `include_subpaths`), so an agent that learnt one tool already knows the
/// shape of the other. `status` and `body` exist only on the block list.
enum BlockRuleJSON {
    static func object(_ rule: BlockRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "status": rule.statusCode,
            "body": rule.message,
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored.
    static func apply(_ object: [String: Any], to rule: inout BlockRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let status = object["status"] as? Int { rule.statusCode = status }
        if let body = object["body"] as? String { rule.message = body }
    }
}

/// Convert a `MapRemoteRule` into the flat JSON object the `rules map-remote` commands
/// read and write.
///
/// Field names follow `MapLocalJSON` where the concepts line up (`enabled`, `method`,
/// `url`, `match`, `include_subpaths`), so an agent that learnt one tool already knows the
/// shape of the other. `scheme`, `host`, `port` and `path` exist only on Map Remote and
/// describe the origin a match is sent to.
enum MapRemoteJSON {
    static func object(_ rule: MapRemoteRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "scheme": rule.destination.scheme,
            "host": rule.destination.host,
            "port": rule.destination.port,
            "path": rule.destination.path ?? "",
            "preserve_host": rule.keepsOriginalHost,
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored.
    static func apply(_ object: [String: Any], to rule: inout MapRemoteRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let preserve = object["preserve_host"] as? Bool { rule.keepsOriginalHost = preserve }

        var destination = rule.destination
        var touched = false
        if let scheme = object["scheme"] as? String { destination.scheme = MapRemoteDestination.normalizeScheme(scheme); touched = true }
        if let host = object["host"] as? String { destination.host = host; touched = true }
        if let port = object["port"] as? Int { destination.port = port; touched = true }
        if let path = object["path"] as? String {
            let trimmed = path.trimmingCharacters(in: .whitespaces)
            destination.path = trimmed.isEmpty ? nil : trimmed
            touched = true
        }
        if touched { rule.destination = destination }
    }
}

/// Convert an `InletRule` into the flat JSON object the `rules reverse-proxy` commands
/// read and write.
///
/// Field names follow `proxymaxx-cli` where the concepts line up (`enabled`, `name`,
/// `local_port`, `host`, `port`, `preserve_host`); `scheme` is explicit here because a
/// ProxyMaxx entry states it rather than inferring it from the port.
enum InletJSON {
    static func object(_ rule: InletRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "local_port": rule.localPort,
            "host": rule.upstreamHost,
            "port": rule.upstreamPort,
            "scheme": rule.upstreamScheme,
            "preserve_host": rule.keepsClientHost,
            "client_certificate": rule.clientCertificatePath ?? NSNull(),
            "client_key": rule.clientKeyPath ?? NSNull()
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored so
    /// a payload written for the shipped CLI still loads the fields both tools share.
    static func apply(_ object: [String: Any], to rule: inout InletRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let localPort = object["local_port"] as? Int {
            guard (0...65535).contains(localPort) else {
                throw CLIError("local_port must be 0 (automatic) or 1–65535")
            }
            rule.localPort = localPort
        }
        if let host = object["host"] as? String { rule.upstreamHost = host.trimmingCharacters(in: .whitespaces) }
        if let scheme = object["scheme"] as? String { rule.upstreamScheme = InletRule.normalizeScheme(scheme) }
        if let port = object["port"] as? Int {
            guard (1...65535).contains(port) else { throw CLIError("port must be between 1 and 65535") }
            rule.upstreamPort = port
        }
        if let preserve = object["preserve_host"] as? Bool { rule.keepsClientHost = preserve }
        if let certificate = object["client_certificate"] as? String {
            let trimmed = certificate.trimmingCharacters(in: .whitespaces)
            rule.clientCertificatePath = trimmed.isEmpty ? nil : trimmed
        }
        if let key = object["client_key"] as? String {
            let trimmed = key.trimmingCharacters(in: .whitespaces)
            rule.clientKeyPath = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// Parse `host:port`, `scheme://host[:port]` or a bare host.
    ///
    /// The scheme is explicit when written; otherwise port 443 means https and anything
    /// else means http, which is the mapping the Reverse Proxy editor shows.
    static func parseUpstream(_ value: String) -> InletRule {
        var text = value.trimmingCharacters(in: .whitespaces)
        var scheme: String?
        if let separator = text.range(of: "://") {
            scheme = InletRule.normalizeScheme(String(text[text.startIndex..<separator.lowerBound]))
            text = String(text[separator.upperBound...])
        }
        var host = text
        var port: Int?
        if let colon = text.lastIndex(of: ":"), let parsed = Int(text[text.index(after: colon)...]) {
            host = String(text[..<colon])
            port = parsed
        }
        let resolvedScheme = scheme ?? ((port ?? 443) == 443 ? "https" : "http")
        return InletRule(
            upstreamHost: host,
            upstreamPort: port ?? InletRule.defaultPort(forScheme: resolvedScheme),
            upstreamScheme: resolvedScheme
        )
    }
}

/// Convert a `DnsRule` into the flat JSON object the `rules dns-spoofing` commands
/// read and write.
///
/// Field names follow `MapLocalJSON` where the concepts line up (`enabled`, `match`), so
/// an agent that learnt one tool already knows the shape of this one. `host` is the
/// pattern; `target` is the address the dial reaches instead.
enum DnsJSON {
    static func object(_ rule: DnsRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "host": rule.host,
            "match": rule.matchStyle.rawValue,
            "target": rule.targetHost,
        ]
    }

    static func apply(_ object: [String: Any], to rule: inout DnsRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let host = object["host"] as? String { rule.host = host }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let target = object["target"] as? String {
            rule.targetHost = target.trimmingCharacters(in: .whitespaces)
        }
    }
}

/// Network Throttling rules as JSON: the shape an agent reads and writes.
///
/// The rates are bytes per second, matching the rule file and the pacer. A person thinking
/// in kbps or Mbps can ask for those units on the flags (`--download-kbps`), so the JSON
/// stays the one unambiguous representation while the flags stay readable.
enum ThrottlingJSON {
    static func object(_ rule: ThrottlingRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "download_bytes_per_second": rule.profile.downBytesPerSecond,
            "upload_bytes_per_second": rule.profile.upBytesPerSecond,
            "latency_ms": rule.profile.latencyMilliseconds,
            "summary": rule.profile.displaySummary,
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored so a
    /// payload written for another tool still loads the fields they share.
    static func apply(_ object: [String: Any], to rule: inout ThrottlingRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let down = object["download_bytes_per_second"] as? Int {
            guard down >= 0 else { throw CLIError("download_bytes_per_second must be zero or more") }
            rule.profile.downBytesPerSecond = down
        }
        if let up = object["upload_bytes_per_second"] as? Int {
            guard up >= 0 else { throw CLIError("upload_bytes_per_second must be zero or more") }
            rule.profile.upBytesPerSecond = up
        }
        if let latency = object["latency_ms"] as? Int {
            guard latency >= 0 else { throw CLIError("latency_ms must be zero or more") }
            rule.profile.latencyMilliseconds = latency
        }
    }
}

/// The flat JSON object `rules scripting` reads and writes. Field names follow the tool's
/// own vocabulary (`url`, `match`, `include_subpaths`, `method`) so an agent sees one shape
/// across every rule type, plus the two script bodies as strings.
enum ScriptingJSON {
    static func object(_ rule: ScriptRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "request_script": rule.requestScript,
            "response_script": rule.responseScript,
        ]
    }

    /// Apply the changed fields of a JSON object onto a rule. Unknown keys are ignored.
    static func apply(_ object: [String: Any], to rule: inout ScriptRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let script = object["request_script"] as? String { rule.requestScript = script }
        if let script = object["response_script"] as? String { rule.responseScript = script }
    }
}

/// The flat JSON object `rules breakpoint` reads and writes.
enum BreakpointJSON {
    static func object(_ rule: BreakpointRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "break_on_request": rule.breakOnRequest,
            "break_on_response": rule.breakOnResponse,
        ]
    }

    static func apply(_ object: [String: Any], to rule: inout BreakpointRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let req = object["break_on_request"] as? Bool { rule.breakOnRequest = req }
        if let resp = object["break_on_response"] as? Bool { rule.breakOnResponse = resp }
    }
}

/// The flat JSON object `rules websocket` reads and writes.
enum WebSocketRuleJSON {
    static func object(_ rule: WebSocketRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "direction": rule.direction.rawValue,
            "opcode": rule.opcode,
            "script": rule.script,
        ]
    }

    static func apply(_ object: [String: Any], to rule: inout WebSocketRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let direction = object["direction"] as? String {
            guard let parsed = WebSocketDirectionFilter(rawValue: direction)
                ?? WebSocketDirectionFilter(direction: direction) else {
                throw CLIError("direction must be both, client or server")
            }
            rule.direction = parsed
        }
        if let opcode = object["opcode"] as? String { rule.opcode = opcode }
        if let script = object["script"] as? String { rule.script = script }
    }
}

/// Parse a `--flag` value as a boolean. A bare `--flag` (empty value) reads as true,
/// matching how the app treats an `--enabled` switch with no argument.
func boolValue(_ arguments: Arguments, _ name: String) throws -> Bool? {
    guard let raw = arguments.value(name) else { return nil }
    switch raw.lowercased() {
    case "", "true", "yes", "1", "on": return true
    case "false", "no", "0", "off": return false
    default: throw CLIError("--\(name) must be true or false, got '\(raw)'")
    }
}

/// Read a JSON object from a file path, or from stdin when the path is `-`.
func readJSONObject(at path: String) throws -> [String: Any] {
    let data: Data
    if path == "-" {
        data = FileHandle.standardInput.readDataToEndOfFile()
    } else {
        let expanded = (path as NSString).expandingTildeInPath
        guard let read = FileManager.default.contents(atPath: expanded) else {
            throw CLIError("no readable JSON at \(expanded)")
        }
        data = read
    }
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw CLIError("--input must contain a JSON object")
    }
    return object
}

/// Where a detached `serve` writes its diagnostics. Flows go to the session log, not
/// here; this file is only the stderr the background process would otherwise lose.
enum ServeLog {
    static var logURL: URL {
        ProxyRegistry.defaultDirectory.appendingPathComponent("serve.log")
    }
}

/// The session log a command should use: `--out PATH` when given, else the shared
/// default under Application Support. `serve` writes it, `flows` reads it.
func sessionLogURL(_ arguments: Arguments) -> URL {
    guard let out = arguments.value("out"), !out.isEmpty else {
        return SessionLog.defaultURL
    }
    return URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
}

/// A one-way interrupt flag for long-running reads like `flows --follow`.
///
/// The Dispatch sources must be retained for the process lifetime — a scope-local one is
/// released right after `resume()` and never fires — so they live here and the owner
/// keeps this object alive for as long as it polls.
final class InterruptFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var sources: [DispatchSourceSignal] = []

    func install() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        for name in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: name, queue: .global())
            source.setEventHandler { [weak self] in
                guard let self else { return }
                lock.lock(); flag = true; lock.unlock()
            }
            source.resume()
            sources.append(source)
        }
    }

    var isInterrupted: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }
}

/// Convert a `ProtobufRule` into the flat JSON object `rules protobuf` reads and writes.
/// Field names: `url`, `method`, `match`, `include_subpaths`, `requestMessageType`,
/// `responseMessageType`, `payloadMode`.
enum ProtobufJSON {
    static func object(_ rule: ProtobufRule) -> [String: Any] {
        [
            "id": rule.id.uuidString,
            "name": rule.name,
            "enabled": rule.isEnabled,
            "method": rule.method.displayName,
            "url": rule.url,
            "match": rule.matchStyle.rawValue,
            "include_subpaths": rule.includePath,
            "requestMessageType": rule.requestMessageType,
            "responseMessageType": rule.responseMessageType,
            "payloadMode": rule.payloadMode.rawValue,
        ]
    }

    static func apply(_ object: [String: Any], to rule: inout ProtobufRule) throws {
        if let name = object["name"] as? String { rule.name = name }
        if let enabled = object["enabled"] as? Bool { rule.isEnabled = enabled }
        if let method = object["method"] as? String { rule.method = MethodMatch(method) }
        if let url = object["url"] as? String { rule.url = url }
        if let match = object["match"] as? String {
            guard let style = URLMatchStyle(rawValue: match) else {
                throw CLIError("match must be one of contains|wildcard|regex|exact")
            }
            rule.matchStyle = style
        }
        if let include = object["include_subpaths"] as? Bool { rule.includePath = include }
        if let type = object["requestMessageType"] as? String { rule.requestMessageType = type }
        if let type = object["responseMessageType"] as? String { rule.responseMessageType = type }
        if let mode = object["payloadMode"] as? String {
            guard let parsed = ProtobufPayloadMode(rawValue: mode) else {
                throw CLIError("payloadMode must be auto|singleMessage|delimited")
            }
            rule.payloadMode = parsed
        }
    }
}

/// `proxymaxx-cli protobuf <action>` — imported `.desc` schemas.
enum ProtobufCommand {
    static func run(_ arguments: Arguments) async throws {
        guard let action = arguments.positional.first else {
            throw CLIError("protobuf needs an action (list|import|delete)", hint: "protobuf list|import <file.desc>|delete <fileName>")
        }
        let rest = arguments.after(action)
        let store = arguments.value("store").map {
            ProtobufSchemaStore(directory: URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath))
        } ?? ProtobufSchemaStore()
        switch action {
        case "list":
            let schemas = store.schemas()
            RulesEnvelope.emit(tool: "protobuf", action: "list", data: [
                "schemas": schemas.map { ["fileName": $0.fileName, "messageTypes": $0.messageTypes] },
                "messageTypes": store.allMessageTypes(),
            ])
        case "import":
            guard let path = rest.positional.first else {
                throw CLIError("protobuf import needs a .desc path", hint: "protobuf import schema.desc")
            }
            let expanded = (path as NSString).expandingTildeInPath
            do {
                let schema = try store.importSchema(at: URL(fileURLWithPath: expanded))
                RulesEnvelope.emit(tool: "protobuf", action: "import", data: [
                    "fileName": schema.fileName,
                    "messageTypes": schema.messageTypes,
                ])
            } catch {
                RulesEnvelope.fail(tool: "protobuf", action: "import", code: "invalid_input", message: error.localizedDescription)
            }
        case "delete":
            guard let fileName = rest.positional.first else {
                throw CLIError("protobuf delete needs a schema file name", hint: "protobuf delete schema.desc")
            }
            do {
                try store.removeSchema(fileName: fileName)
                RulesEnvelope.emit(tool: "protobuf", action: "delete", data: ["fileName": fileName])
            } catch {
                RulesEnvelope.fail(tool: "protobuf", action: "delete", code: "not_found", message: error.localizedDescription)
            }
        default:
            throw CLIError("protobuf has no '\(action)' action", hint: "list|import|delete")
        }
    }
}
