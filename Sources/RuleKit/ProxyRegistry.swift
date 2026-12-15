import Foundation
import Darwin
import Branding
import FlowKit

/// Who currently owns the listening proxy: the GUI app (`ProxyMaxx`) or the CLI
/// (`proxymaxx-cli serve`).
///
/// Both write the same small JSON file under `Application Support/ProxyMaxx/` right
/// after their engine binds, and both erase it when they stop. Any other piece of the
/// tool — the GUI noticing a CLI-run proxy, or the CLI refusing to start a second
/// engine — reads this file instead of probing ports. Readers treat a dead `pid` as a
/// missing entry so a crash never leaves a ghost owner.
///
/// This mirrors ProxyMaxx's CLI↔app setup: one engine, one owner, and clients that
/// attach rather than bind.
public struct ProxyRegistryEntry: Codable, Equatable, Sendable {
    public enum Owner: String, Codable, Sendable {
        case app
        case cli
    }

    public var owner: Owner
    /// Process id of the writer, so readers can detect a stale entry after a crash.
    public var pid: Int
    public var httpPort: Int
    /// SOCKS port when the engine was started with one.
    public var socksPort: Int?
    public var startedAt: Date

    public init(owner: Owner, pid: Int, httpPort: Int, socksPort: Int?, startedAt: Date = Date()) {
        self.owner = owner
        self.pid = pid
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.startedAt = startedAt
    }
}

public enum ProxyRegistry {
    /// Both directions pinned to seconds-since-1970. Swift's defaults encode from 1970
    /// but decode from the 2001 reference date, so an unpinned round-trip skews every
    /// timestamp by 978307160 s — which would push CommandIPC `createdAt` into the
    /// future and permanently disable stale-request expiry.
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// Same folder the rule file lives in, so one location covers the whole contract.
    public static var defaultDirectory: URL {
        Brand.supportDirectory
    }

    static func url(directory: URL?) -> URL {
        (directory ?? defaultDirectory).appendingPathComponent("proxy-registry.json")
    }

    /// The current owner, or nil when nothing is serving. A `pid` that no longer exists
    /// is treated as a leftover from a crashed run, not as an owner.
    public static func read(directory: URL? = nil) -> ProxyRegistryEntry? {
        let fileURL = url(directory: directory)
        guard let data = try? Data(contentsOf: fileURL),
              let entry = try? decoder.decode(ProxyRegistryEntry.self, from: data),
              pidAlive(entry.pid)
        else { return nil }
        return entry
    }

    /// The record on disk even when its writer is gone — the leftover from a crash, which
    /// `read()` deliberately hides. Callers use it only to prove that a system proxy
    /// pointing at this record's port is stale, then clear it.
    public static func readStale(directory: URL? = nil) -> ProxyRegistryEntry? {
        let fileURL = url(directory: directory)
        guard let data = try? Data(contentsOf: fileURL),
              let entry = try? decoder.decode(ProxyRegistryEntry.self, from: data),
              !pidAlive(entry.pid)
        else { return nil }
        return entry
    }

    /// Publish ownership. Called with the bound engine's ports right after binding.
    public static func write(_ entry: ProxyRegistryEntry, directory: URL? = nil) throws {
        let fileURL = url(directory: directory)
        let data = try encoder.encode(entry)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
    }

    /// Remove the ownership record. Writers call this when their engine stops; if the
    /// writer crashes instead, `read()` notices the dead pid on the next read.
    public static func clear(directory: URL? = nil) {
        try? FileManager.default.removeItem(at: url(directory: directory))
    }

    /// True when the process exists right now. `kill(pid, 0)` succeeds for any process
    /// this user owns, whether or not it is the proxy — good enough, since pids match
    /// the writer and collisions only matter within a presence window.
    static func pidAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid_t(pid), 0) == 0 || errno == EPERM
    }
}

/// File-backed command channel between `proxymaxx-cli rule …` and the GUI's engine, used
/// only when the GUI (`owner = .app`) is serving. Layout:
///
/// `…/ProxyMaxx/ipc/request-<uuid>.json`   written by the CLI, waiting to be consumed
/// `…/ProxyMaxx/ipc/response-<id>.json`    written by the app, read once by the CLI
///
/// Mirrors ProxyMaxx's `ProxyMaxxCLIIPCFileStore` + Command request/response notification
/// pair, with a polling reader instead of cross-process notifications. Requests older
/// than `staleAfter` are dropped on read so a vanished CLI never leaves work behind.
public enum CommandIPC {
    public static var defaultDirectory: URL {
        ProxyRegistry.defaultDirectory.appendingPathComponent("ipc", isDirectory: true)
    }

    /// Requests older than this are expired instead of executed.
    public static let staleAfter: TimeInterval = 60

    public struct Message: Codable, Equatable {
        public let id: String
        public let op: Operation
        /// `add`: the complete rule to insert at the end of the list.
        public let rule: MapLocalRule?
        /// `add`/`update` for the Allow/Block lists: the rule to insert or replace. Which
        /// list it belongs to is the `tool` field (`block-list` or `allow-list`).
        public let blockRule: BlockRule?
        /// `add`/`update` for the Map Remote list: the rule to insert or replace.
        public let mapRemoteRule: MapRemoteRule?
        /// `add`/`update` for the DNS Spoofing list: the rule to insert or replace.
        public let dnsRule: DnsRule?
        /// `add`/`update` for the Reverse Proxy entries: the entry to insert or replace.
        public let inletRule: InletRule?
        /// `add`/`update` for the Network Throttling list: the rule to insert or replace.
        public let throttlingRule: ThrottlingRule?
        /// `add`/`update` for the Scripting rules: the rule to insert or replace.
        public let scriptRule: ScriptRule?
        /// `add`/`update` for the Breakpoint rules: the rule to insert or replace.
        public let breakpointRule: BreakpointRule?
        /// `add`/`update` for the WebSocket rules: the rule to insert or replace.
        public let webSocketRule: WebSocketRule?
        /// `breakpointResume`: optional edited request when resuming a paused request.
        public let editedRequest: HTTPRequest?
        /// `breakpointResume`/`breakpointRespond`: optional edited or mock response.
        public let editedResponse: HTTPResponse?
        /// Selector for `remove`, `enable`, `disable`; first present field wins.
        public let targetID: String?
        public let targetName: String?
        public let targetURL: String?
        /// `move`: signed positions between the rule and its now-neighbour.
        public let by: Int?
        /// `setToolEnabled`: which tool's master switch to flip (`map-local`, `ssl-proxying`).
        public let tool: String?
        /// `setToolEnabled`: the desired switch state.
        public let enabled: Bool?
        /// `setSSLProxying`: `include` or `exclude`.
        public let list: String?
        /// `setSSLProxying`: the pattern to add or remove.
        public let pattern: String?
        /// `setSSLProxying`: true adds the pattern, false removes it.
        public let add: Bool?
        public let archivePath: String?
        public let bundleName: String?
        public let ruleIDs: [UUID]?
        /// `webSocketPush`: which end produces the frame (`client` or `server`).
        public let frameDirection: String?
        /// `webSocketPush`: `text`, `binary`, `ping`, `pong`, `close` or `continuation`.
        public let frameOpcode: String?
        /// `webSocketPush`: the frame payload, base64 so binary frames survive the file hop.
        public let framePayload: String?
        public let createdAt: Date

        public init(
            op: Operation,
            rule: MapLocalRule? = nil,
            blockRule: BlockRule? = nil,
            mapRemoteRule: MapRemoteRule? = nil,
            dnsRule: DnsRule? = nil,
            inletRule: InletRule? = nil,
            throttlingRule: ThrottlingRule? = nil,
            scriptRule: ScriptRule? = nil,
            breakpointRule: BreakpointRule? = nil,
            webSocketRule: WebSocketRule? = nil,
            editedRequest: HTTPRequest? = nil,
            editedResponse: HTTPResponse? = nil,
            targetID: String? = nil,
            targetName: String? = nil,
            targetURL: String? = nil,
            by: Int? = nil,
            tool: String? = nil,
            enabled: Bool? = nil,
            list: String? = nil,
            pattern: String? = nil,
            add: Bool? = nil,
            archivePath: String? = nil,
            bundleName: String? = nil,
            ruleIDs: [UUID]? = nil,
            frameDirection: String? = nil,
            frameOpcode: String? = nil,
            framePayload: String? = nil
        ) {
            self.id = UUID().uuidString
            self.op = op
            self.rule = rule
            self.blockRule = blockRule
            self.mapRemoteRule = mapRemoteRule
            self.dnsRule = dnsRule
            self.inletRule = inletRule
            self.throttlingRule = throttlingRule
            self.scriptRule = scriptRule
            self.breakpointRule = breakpointRule
            self.webSocketRule = webSocketRule
            self.editedRequest = editedRequest
            self.editedResponse = editedResponse
            self.targetID = targetID
            self.targetName = targetName
            self.targetURL = targetURL
            self.by = by
            self.tool = tool
            self.enabled = enabled
            self.list = list
            self.pattern = pattern
            self.add = add
            self.archivePath = archivePath
            self.bundleName = bundleName
            self.ruleIDs = ruleIDs
            self.frameDirection = frameDirection
            self.frameOpcode = frameOpcode
            self.framePayload = framePayload
            self.createdAt = Date()
        }
    }

    public struct Result: Codable, Equatable {
        public let id: String
        public let ok: Bool
        public let error: String?
        public let rule: MapLocalRule?
        /// The Allow/Block rule an `add` or `update` inserted or replaced.
        public let blockRule: BlockRule?
        /// The Allow/Block list a `list` request answered for, in evaluation order.
        public let blockRules: [BlockRule]?
        /// The Map Remote rule an `add` or `update` inserted or replaced.
        public let mapRemoteRule: MapRemoteRule?
        /// The Map Remote rules a `list` request answered with, in evaluation order.
        public let mapRemoteRules: [MapRemoteRule]?
        /// The DNS Spoofing rule an `add` or `update` inserted or replaced.
        public let dnsRule: DnsRule?
        /// The DNS Spoofing rules a `list` request answered with, in evaluation order.
        public let dnsRules: [DnsRule]?
        /// The Reverse Proxy entry an `add` or `update` inserted or replaced.
        public let inletRule: InletRule?
        /// The Reverse Proxy entries a `list` request answered with, in list order.
        public let inletRules: [InletRule]?
        /// The Network Throttling rule an `add` or `update` inserted or replaced.
        public let throttlingRule: ThrottlingRule?
        /// The Network Throttling rules a `list` request answered with, in list order.
        public let throttlingRules: [ThrottlingRule]?
        /// Whether the Network Throttling master switch is on.
        public let isThrottlingEnabled: Bool?
        /// The Scripting rule an `add` or `update` inserted or replaced.
        public let scriptRule: ScriptRule?
        /// The Scripting rules a `list` request answered with, in list order.
        public let scriptRules: [ScriptRule]?
        /// The Breakpoint rule an `add` or `update` inserted or replaced.
        public let breakpointRule: BreakpointRule?
        /// The Breakpoint rules a `list` request answered with, in list order.
        public let breakpointRules: [BreakpointRule]?
        /// Whether the Breakpoint master switch is on.
        public let isBreakpointEnabled: Bool?
        /// The WebSocket rule an `add` or `update` inserted or replaced.
        public let webSocketRule: WebSocketRule?
        /// The WebSocket rules a `list` request answered with, in list order.
        public let webSocketRules: [WebSocketRule]?
        /// Whether the WebSocket rule master switch is on.
        public let isWebSocketScriptingEnabled: Bool?
        /// Currently paused breakpoint exchanges, for `breakpointList`.
        public let breakpointPauses: [BreakpointPauseSnapshot]?
        /// Single paused breakpoint exchange, for `breakpointGet`.
        public let breakpointPause: BreakpointPauseSnapshot?
        public let applied: Int?
        public let bundles: [MapLocalBundle]?
        public let bundle: MapLocalBundle?
        public let rules: [MapLocalRule]?
        public let isMapLocalEnabled: Bool?
        /// `webSocketList`: the open connections a push can address.
        public let webSockets: [WebSocketConnectionInfo]?
        /// `webSocketPush`: what the push wrote.
        public let webSocketReceipt: WebSocketInjectionReceipt?

        public init(
            id: String,
            ok: Bool,
            error: String? = nil,
            rule: MapLocalRule? = nil,
            blockRule: BlockRule? = nil,
            blockRules: [BlockRule]? = nil,
            mapRemoteRule: MapRemoteRule? = nil,
            mapRemoteRules: [MapRemoteRule]? = nil,
            dnsRule: DnsRule? = nil,
            dnsRules: [DnsRule]? = nil,
            inletRule: InletRule? = nil,
            inletRules: [InletRule]? = nil,
            throttlingRule: ThrottlingRule? = nil,
            throttlingRules: [ThrottlingRule]? = nil,
            isThrottlingEnabled: Bool? = nil,
            scriptRule: ScriptRule? = nil,
            scriptRules: [ScriptRule]? = nil,
            breakpointRule: BreakpointRule? = nil,
            breakpointRules: [BreakpointRule]? = nil,
            isBreakpointEnabled: Bool? = nil,
            webSocketRule: WebSocketRule? = nil,
            webSocketRules: [WebSocketRule]? = nil,
            isWebSocketScriptingEnabled: Bool? = nil,
            breakpointPauses: [BreakpointPauseSnapshot]? = nil,
            breakpointPause: BreakpointPauseSnapshot? = nil,
            applied: Int? = nil,
            bundles: [MapLocalBundle]? = nil,
            bundle: MapLocalBundle? = nil,
            rules: [MapLocalRule]? = nil,
            isMapLocalEnabled: Bool? = nil,
            webSockets: [WebSocketConnectionInfo]? = nil,
            webSocketReceipt: WebSocketInjectionReceipt? = nil
        ) {
            self.id = id
            self.ok = ok
            self.error = error
            self.rule = rule
            self.blockRule = blockRule
            self.blockRules = blockRules
            self.mapRemoteRule = mapRemoteRule
            self.mapRemoteRules = mapRemoteRules
            self.dnsRule = dnsRule
            self.dnsRules = dnsRules
            self.inletRule = inletRule
            self.inletRules = inletRules
            self.throttlingRule = throttlingRule
            self.throttlingRules = throttlingRules
            self.isThrottlingEnabled = isThrottlingEnabled
            self.scriptRule = scriptRule
            self.scriptRules = scriptRules
            self.breakpointRule = breakpointRule
            self.breakpointRules = breakpointRules
            self.isBreakpointEnabled = isBreakpointEnabled
            self.webSocketRule = webSocketRule
            self.webSocketRules = webSocketRules
            self.isWebSocketScriptingEnabled = isWebSocketScriptingEnabled
            self.breakpointPauses = breakpointPauses
            self.breakpointPause = breakpointPause
            self.applied = applied
            self.bundles = bundles
            self.bundle = bundle
            self.rules = rules
            self.isMapLocalEnabled = isMapLocalEnabled
            self.webSockets = webSockets
            self.webSocketReceipt = webSocketReceipt
        }
    }

    public enum Operation: String, Codable, Sendable {
        case add
        /// Replace a rule, matched by the id of the carried rule. The CLI's counterpart
        /// of `add` for edits, so the app's live engine sees the change without a restart.
        case update
        case remove
        case enable
        case disable
        case move
        case clear
        /// Flip a tool's master switch (`tool` names it, `enabled` is the target state).
        case setToolEnabled
        /// Add or remove one SSL Proxying include/exclude pattern.
        case setSSLProxying
        /// Empty the app's current session. Only meaningful while the app owns the engine.
        case clearSession
        case importBundle
        case exportBundle
        case activateBundle
        case deactivateBundle
        case removeBundle
        case listBundles
        /// Live breakpoint control for held exchanges (app or CLI `serve`).
        case breakpointList
        case breakpointGet
        case breakpointResume
        case breakpointRespond
        case breakpointAbort
        /// Live WebSocket control: list open connections, or push a frame into one.
        case webSocketList
        case webSocketPush
    }

    static func directory(_ directory: URL?) -> URL {
        directory ?? defaultDirectory
    }

    // MARK: - CLI side

    /// Write the request and wait for the consumer's response file.
    /// Returns nil on timeout — the consumer may not be running after all.
    public static func request(
        _ message: Message,
        directory: URL? = nil,
        timeout: TimeInterval = 5
    ) -> Result? {
        let base = self.directory(directory)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        } catch { return nil }
        let requestURL = base.appendingPathComponent("request-\(message.id).json")
        guard let data = try? ProxyRegistry.encoder.encode(message),
              (try? data.write(to: requestURL, options: .atomic)) != nil
        else { return nil }

        let responseURL = base.appendingPathComponent("response-\(message.id).json")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: responseURL),
               let result = try? ProxyRegistry.decoder.decode(Result.self, from: data) {
                try? FileManager.default.removeItem(at: responseURL)
                try? FileManager.default.removeItem(at: requestURL)
                return result
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        try? FileManager.default.removeItem(at: requestURL)
        return nil
    }

    // MARK: - Consumer side (the GUI)

    /// Pending requests, oldest first. Only files this user owns inside the IPC
    /// directory are considered, and stale ones are deleted silently — a CLI that died
    /// before its request was picked up must not later mutate the engine.
    public static func pendingMessages(directory: URL? = nil) -> [(url: URL, message: Message)] {
        let base = self.directory(directory)
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isRegularFileKey]
        )) ?? []
        var stale: [URL] = []
        var pending: [(URL, Message)] = []

        for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.lastPathComponent.hasPrefix("request-") else { continue }
            guard FileManager.default.fileExists(atPath: url.path),
                  isOwnedByCurrentUser(at: url)
            else { continue }
            guard let data = try? Data(contentsOf: url),
                  let message = try? ProxyRegistry.decoder.decode(Message.self, from: data)
            else { stale.append(url); continue }

            if Date().timeIntervalSince(message.createdAt) > staleAfter {
                stale.append(url)
            } else {
                pending.append((url, message))
            }
        }
        for url in stale { try? FileManager.default.removeItem(at: url) }
        return pending
    }

    /// Publish the outcome for the CLI that is waiting on this request.
    public static func respond(_ result: Result, directory: URL? = nil) throws {
        let base = self.directory(directory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let data = try ProxyRegistry.encoder.encode(result)
        try data.write(
            to: base.appendingPathComponent("response-\(result.id).json"),
            options: .atomic
        )
    }

    /// Refuse payloads that live outside the IPC directory or that some other user
    /// owns — the same check ProxyMaxx runs on its CLI IPC payload.
    static func isOwnedByCurrentUser(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true else { return false }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        guard let owner = attributes[FileAttributeKey.ownerAccountName] as? String else { return false }
        return owner == NSUserName()
    }
}
