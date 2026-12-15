import Foundation
import Combine
import Branding

/// Observable container for the user's debugging rules.
@MainActor
public final class RuleStore: ObservableObject {
    @Published public var sslProxyingPolicy: SSLProxyingPolicy = .decryptAll
    @Published public var isSSLProxyingEnabled: Bool = true

    /// Map Local rules, in the order they are evaluated.
    @Published public var mapLocalRules: [MapLocalRule] = []
    @Published public var isMapLocalEnabled: Bool = true
    @Published public var mapLocalBundles: [MapLocalBundle] = []

    /// Block list rules, in the order they are evaluated. A match is refused.
    @Published public var blockListRules: [BlockRule] = []
    @Published public var isBlockListEnabled: Bool = true
    /// Allow list rules. A match exempts a request from the block list.
    @Published public var allowListRules: [BlockRule] = []
    @Published public var isAllowListEnabled: Bool = true

    /// Map Remote rules, in the order they are evaluated. A match sends the request to
    /// the rule's destination instead of its own origin.
    @Published public var mapRemoteRules: [MapRemoteRule] = []
    @Published public var isMapRemoteEnabled: Bool = true

    /// Protobuf decoding rules, in the order they are evaluated.
    @Published public var protobufRules: [ProtobufRule] = []
    @Published public var isProtobufEnabled: Bool = false

    /// Reverse Proxy entries: a local listener that forwards to a fixed upstream.
    @Published public var inletRules: [InletRule] = []
    @Published public var isInletEnabled: Bool = true

    /// DNS Spoofing rules: match a host, dial another address. The captured flow and the
    /// TLS SNI keep the host the client asked for.
    @Published public var dnsRules: [DnsRule] = []
    @Published public var isDnsSpoofingEnabled: Bool = true

    /// Network Throttling rules, in the order they are evaluated. A match paces the
    /// exchange through the rule's profile.
    @Published public var throttlingRules: [ThrottlingRule] = []
    @Published public var isThrottlingEnabled: Bool = true
    /// Scripting rules. Off by default: running user code over live traffic is opt-in,
    /// the same way memory rewriting is in every proxy that offers it.
    @Published public var scriptRules: [ScriptRule] = []
    @Published public var isScriptingEnabled: Bool = false

    /// Breakpoint rules, in the order they are evaluated.
    @Published public var breakpointRules: [BreakpointRule] = []
    @Published public var isBreakpointEnabled: Bool = true

    /// WebSocket rules: scripts over the frames of a connection whose handshake matched.
    /// Off by default, like HTTP scripting: they run user code over live traffic.
    @Published public var webSocketRules: [WebSocketRule] = []
    @Published public var isWebSocketScriptingEnabled: Bool = false

    public let bundleStorageDirectory: URL

    /// Where the rules are saved on disk; `nil` keeps the store in memory only, which is
    /// what unit tests want so they never read each other's leftovers.
    private let persistenceURL: URL?
    private var cancellables = Set<AnyCancellable>()
    /// The bytes this store last read from, or wrote to, `persistenceURL`. Comparing the
    /// file against this is how the store notices an outside writer.
    private var lastPersistedBytes: Data?
    /// True when a change made *here* has not reached disk yet. Only such a change is
    /// allowed to replace a file that changed underneath us.
    private var hasPendingLocalChanges = false
    /// Set while adopting an external revision, so its `@Published` writes are not
    /// mistaken for a local edit.
    private var isReloadingFromDisk = false

    /// The on-disk location the app uses, under `Application Support/ProxyMaxx`.
    public static var defaultPersistenceURL: URL {
        Brand.supportDirectory.appendingPathComponent("rules.json")
    }

    public init(persistenceURL: URL? = nil) {
        self.persistenceURL = persistenceURL
        bundleStorageDirectory = (persistenceURL?.deletingLastPathComponent()
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("ProxyMaxx-rules-\(UUID().uuidString)"))
            .appendingPathComponent("local-override-bundles", isDirectory: true)
        if let persistenceURL {
            loadSavedState(from: persistenceURL)
        }
        // Mark the store dirty the moment a value changes, before the debounce: the save
        // that eventually runs has to know whether this store or an outside writer is the
        // newer revision.
        objectWillChange
            .sink { [weak self] _ in
                guard let self, !self.isReloadingFromDisk else { return }
                self.hasPendingLocalChanges = true
            }
            .store(in: &cancellables)
        objectWillChange
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)
    }

    /// Read back a previous run's rules. A missing or corrupt file leaves the defaults.
    private func loadSavedState(from url: URL) {
        isReloadingFromDisk = true
        defer {
            isReloadingFromDisk = false
            hasPendingLocalChanges = false
        }
        guard let data = try? Data(contentsOf: url) else {
            lastPersistedBytes = nil
            return
        }
        lastPersistedBytes = data
        guard let state = try? JSONDecoder().decode(RuleFile.self, from: data) else { return }
        isSSLProxyingEnabled = state.isSSLProxyingEnabled
        sslProxyingPolicy = state.sslProxyingPolicy
        isMapLocalEnabled = state.isMapLocalEnabled
        mapLocalRules = state.mapLocalRules
        mapLocalBundles = state.mapLocalBundles
        isBlockListEnabled = state.isBlockListEnabled
        blockListRules = state.blockListRules
        isAllowListEnabled = state.isAllowListEnabled
        allowListRules = state.allowListRules
        isMapRemoteEnabled = state.isMapRemoteEnabled
        mapRemoteRules = state.mapRemoteRules
        isProtobufEnabled = state.isProtobufEnabled
        protobufRules = state.protobufRules
        isInletEnabled = state.isInletEnabled
        inletRules = state.inletRules
        isDnsSpoofingEnabled = state.isDnsSpoofingEnabled
        dnsRules = state.dnsRules
        isThrottlingEnabled = state.isThrottlingEnabled
        throttlingRules = state.throttlingRules
        isScriptingEnabled = state.isScriptingEnabled
        scriptRules = state.scriptRules
        isBreakpointEnabled = state.isBreakpointEnabled
        breakpointRules = state.breakpointRules
        isWebSocketScriptingEnabled = state.isWebSocketScriptingEnabled
        webSocketRules = state.webSocketRules
    }

    private func save() {
        guard let persistenceURL else { return }

        // `proxymaxx-cli` writes this same file directly whenever the app is not hosting
        // the engine, so the in-memory copy here can be stale. Overwriting it with that
        // copy is what made a CLI mutation report `ok: true` and then vanish on quit.
        // Adopt the newer revision instead; only a change made in this app since it last
        // read or wrote the file may replace what is there.
        if !hasPendingLocalChanges,
           let onDisk = try? Data(contentsOf: persistenceURL),
           onDisk != lastPersistedBytes {
            loadSavedState(from: persistenceURL)
            return
        }

        // Best-effort: losing one save on a full disk beats throwing inside a Combine
        // sink, and the atomic write keeps a crash from truncating the file.
        guard let data = try? currentRuleFile().encoded() else { return }
        try? FileManager.default.createDirectory(
            at: persistenceURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard (try? data.write(to: persistenceURL, options: .atomic)) != nil else { return }
        lastPersistedBytes = data
        hasPendingLocalChanges = false
    }

    /// A snapshot of everything the store holds, in the on-disk `RuleFile` shape.
    public func currentRuleFile() -> RuleFile {
        RuleFile(
            isSSLProxyingEnabled: isSSLProxyingEnabled,
            sslProxyingPolicy: sslProxyingPolicy,
            isMapLocalEnabled: isMapLocalEnabled,
            mapLocalRules: mapLocalRules,
            mapLocalBundles: mapLocalBundles,
            isBlockListEnabled: isBlockListEnabled,
            blockListRules: blockListRules,
            isAllowListEnabled: isAllowListEnabled,
            allowListRules: allowListRules,
            isMapRemoteEnabled: isMapRemoteEnabled,
            mapRemoteRules: mapRemoteRules,
            isProtobufEnabled: isProtobufEnabled,
            protobufRules: protobufRules,
            isInletEnabled: isInletEnabled,
            inletRules: inletRules,
            isDnsSpoofingEnabled: isDnsSpoofingEnabled,
            dnsRules: dnsRules,
            isThrottlingEnabled: isThrottlingEnabled,
            throttlingRules: throttlingRules,
            isScriptingEnabled: isScriptingEnabled,
            scriptRules: scriptRules,
            isBreakpointEnabled: isBreakpointEnabled,
            breakpointRules: breakpointRules,
            isWebSocketScriptingEnabled: isWebSocketScriptingEnabled,
            webSocketRules: webSocketRules
        )
    }

    /// Write the current state now, instead of waiting for the debounced save.
    /// The app calls this on quit so the last change before ⌘Q is not dropped.
    public func flushRulesToDisk() {
        save()
    }

    public var includeList: [String] { sslProxyingPolicy.include }
    public var excludeList: [String] { sslProxyingPolicy.exclude }

    public func addInclude(_ pattern: String) {
        let pattern = Self.normalizePattern(pattern)
        guard !pattern.isEmpty, !sslProxyingPolicy.include.contains(pattern) else { return }
        sslProxyingPolicy.include.append(pattern)
    }

    public func addExclude(_ pattern: String) {
        let pattern = Self.normalizePattern(pattern)
        guard !pattern.isEmpty, !sslProxyingPolicy.exclude.contains(pattern) else { return }
        sslProxyingPolicy.exclude.append(pattern)
    }

    public func removeInclude(_ pattern: String) {
        sslProxyingPolicy.include.removeAll { $0 == pattern }
    }

    public func removeExclude(_ pattern: String) {
        sslProxyingPolicy.exclude.removeAll { $0 == pattern }
    }

    /// The policy the proxy should apply right now.
    public var effectivePolicy: SSLProxyingPolicy {
        isSSLProxyingEnabled ? sslProxyingPolicy : SSLProxyingPolicy(include: [], exclude: [])
    }

    // MARK: - Map Local

    /// The rules the proxy should apply right now, in evaluation order.
    public var effectiveMapLocalRules: [MapLocalRule] {
        isMapLocalEnabled ? mapLocalRules : []
    }

    public func addMapLocalRule(_ rule: MapLocalRule) {
        mapLocalRules.append(rule)
    }

    public func updateMapLocalRule(_ rule: MapLocalRule) {
        guard let index = mapLocalRules.firstIndex(where: { $0.id == rule.id }) else { return }
        mapLocalRules[index] = rule
    }

    public func removeMapLocalRules(ids: Set<UUID>) {
        mapLocalRules.removeAll { ids.contains($0.id) }
        for index in mapLocalBundles.indices {
            mapLocalBundles[index].ruleIDs.removeAll { ids.contains($0) }
        }
    }

    /// Drop every Map Local rule at once; the switches and SSL policy survive.
    public func clearMapLocalRules() {
        mapLocalRules.removeAll()
        for index in mapLocalBundles.indices { mapLocalBundles[index].ruleIDs.removeAll() }
    }

    // MARK: - Block and Allow lists

    /// Which list a rule belongs to. Both hold the same type; the list is the meaning.
    public enum RuleList: String, Sendable, CaseIterable {
        case block
        case allow
    }

    /// The block rules the proxy should apply right now, in evaluation order.
    public var effectiveBlockListRules: [BlockRule] {
        isBlockListEnabled ? blockListRules : []
    }

    /// The allow rules the proxy should apply right now, in evaluation order.
    public var effectiveAllowListRules: [BlockRule] {
        isAllowListEnabled ? allowListRules : []
    }

    /// The rules of `list`, in evaluation order.
    public func blockRules(_ list: RuleList) -> [BlockRule] {
        list == .block ? blockListRules : allowListRules
    }

    public func addBlockRule(_ rule: BlockRule, to list: RuleList) {
        switch list {
        case .block: blockListRules.append(rule)
        case .allow: allowListRules.append(rule)
        }
    }

    public func updateBlockRule(_ rule: BlockRule, in list: RuleList) {
        switch list {
        case .block:
            guard let index = blockListRules.firstIndex(where: { $0.id == rule.id }) else { return }
            blockListRules[index] = rule
        case .allow:
            guard let index = allowListRules.firstIndex(where: { $0.id == rule.id }) else { return }
            allowListRules[index] = rule
        }
    }

    public func removeBlockRules(ids: Set<UUID>, from list: RuleList) {
        switch list {
        case .block: blockListRules.removeAll { ids.contains($0.id) }
        case .allow: allowListRules.removeAll { ids.contains($0.id) }
        }
    }

    public func clearBlockRules(_ list: RuleList) {
        switch list {
        case .block: blockListRules.removeAll()
        case .allow: allowListRules.removeAll()
        }
    }

    public func setBlockRule(id: UUID, in list: RuleList, enabled: Bool) {
        guard let index = (list == .block ? blockListRules : allowListRules).firstIndex(where: { $0.id == id }) else { return }
        switch list {
        case .block: blockListRules[index].isEnabled = enabled
        case .allow: allowListRules[index].isEnabled = enabled
        }
    }

    public func duplicateBlockRule(id: UUID, in list: RuleList) {
        switch list {
        case .block:
            guard let index = blockListRules.firstIndex(where: { $0.id == id }) else { return }
            var copy = blockListRules[index]
            copy.id = UUID()
            copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
            blockListRules.insert(copy, at: index + 1)
        case .allow:
            guard let index = allowListRules.firstIndex(where: { $0.id == id }) else { return }
            var copy = allowListRules[index]
            copy.id = UUID()
            copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
            allowListRules.insert(copy, at: index + 1)
        }
    }

    /// Reorder a list, since rule order decides which rule wins.
    public func moveBlockRules(_ list: RuleList, from offsets: IndexSet, to destination: Int) {
        var rules = blockRules(list)
        let moved = offsets.sorted().map { rules[$0] }
        for index in offsets.sorted(by: >) { rules.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, rules.count))
        rules.insert(contentsOf: moved, at: insertAt)
        switch list {
        case .block: blockListRules = rules
        case .allow: allowListRules = rules
        }
    }

    public func moveBlockRule(_ list: RuleList, id: UUID, by offset: Int) {
        var rules = blockRules(list)
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard rules.indices.contains(target) else { return }
        rules.swapAt(index, target)
        switch list {
        case .block: blockListRules = rules
        case .allow: allowListRules = rules
        }
    }

    // MARK: - Map Remote

    /// The rules the proxy should apply right now, in evaluation order.
    public var effectiveMapRemoteRules: [MapRemoteRule] {
        isMapRemoteEnabled ? mapRemoteRules : []
    }

    public func addMapRemoteRule(_ rule: MapRemoteRule) {
        mapRemoteRules.append(rule)
    }

    public func updateMapRemoteRule(_ rule: MapRemoteRule) {
        guard let index = mapRemoteRules.firstIndex(where: { $0.id == rule.id }) else { return }
        mapRemoteRules[index] = rule
    }

    public func removeMapRemoteRules(ids: Set<UUID>) {
        mapRemoteRules.removeAll { ids.contains($0.id) }
    }

    public func clearMapRemoteRules() {
        mapRemoteRules.removeAll()
    }

    // MARK: - Reverse Proxy

    /// The entries the engine should serve right now, in list order.
    public var effectiveInletRules: [InletRule] {
        isInletEnabled ? inletRules : []
    }

    public func addInletRule(_ rule: InletRule) {
        inletRules.append(rule)
    }

    public func updateInletRule(_ rule: InletRule) {
        guard let index = inletRules.firstIndex(where: { $0.id == rule.id }) else { return }
        inletRules[index] = rule
    }

    public func removeInletRules(ids: Set<UUID>) {
        inletRules.removeAll { ids.contains($0.id) }
    }

    public func clearInletRules() {
        inletRules.removeAll()
    }

    // MARK: - DNS Spoofing

    /// The rules the proxy should apply right now, in evaluation order.
    public var effectiveDnsRules: [DnsRule] {
        isDnsSpoofingEnabled ? dnsRules : []
    }

    public func addDnsRule(_ rule: DnsRule) {
        dnsRules.append(rule)
    }

    public func updateDnsRule(_ rule: DnsRule) {
        guard let index = dnsRules.firstIndex(where: { $0.id == rule.id }) else { return }
        dnsRules[index] = rule
    }

    public func removeDnsRules(ids: Set<UUID>) {
        dnsRules.removeAll { ids.contains($0.id) }
    }

    public func clearDnsRules() {
        dnsRules.removeAll()
    }

    public func setDnsRule(id: UUID, enabled: Bool) {
        guard let index = dnsRules.firstIndex(where: { $0.id == id }) else { return }
        dnsRules[index].isEnabled = enabled
    }

    public func duplicateDnsRule(id: UUID) {
        guard let index = dnsRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = dnsRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        dnsRules.insert(copy, at: index + 1)
    }

    /// Reorder the list, since rule order decides which rule wins.
    public func moveDnsRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { dnsRules[$0] }
        var remaining = dnsRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        dnsRules = remaining
    }

    public func moveDnsRule(id: UUID, by offset: Int) {
        guard let index = dnsRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard dnsRules.indices.contains(target) else { return }
        dnsRules.swapAt(index, target)
    }

    // MARK: - Network Throttling

    /// The rules the proxy should apply right now, in evaluation order.
    public var effectiveThrottlingRules: [ThrottlingRule] {
        isThrottlingEnabled ? throttlingRules : []
    }

    public func addThrottlingRule(_ rule: ThrottlingRule) {
        throttlingRules.append(rule)
    }

    public func updateThrottlingRule(_ rule: ThrottlingRule) {
        guard let index = throttlingRules.firstIndex(where: { $0.id == rule.id }) else { return }
        throttlingRules[index] = rule
    }

    public func removeThrottlingRules(ids: Set<UUID>) {
        throttlingRules.removeAll { ids.contains($0.id) }
    }

    public func clearThrottlingRules() {
        throttlingRules.removeAll()
    }

    public func setThrottlingRule(id: UUID, enabled: Bool) {
        guard let index = throttlingRules.firstIndex(where: { $0.id == id }) else { return }
        throttlingRules[index].isEnabled = enabled
    }

    public func duplicateThrottlingRule(id: UUID) {
        guard let index = throttlingRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = throttlingRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        throttlingRules.insert(copy, at: index + 1)
    }

    /// Reorder the list, since rule order decides which rule wins.
    public func moveThrottlingRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { throttlingRules[$0] }
        var remaining = throttlingRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        throttlingRules = remaining
    }

    public func moveThrottlingRule(id: UUID, by offset: Int) {
        guard let index = throttlingRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard throttlingRules.indices.contains(target) else { return }
        throttlingRules.swapAt(index, target)
    }

    // MARK: - Scripting

    /// The rules the proxy should run right now, in evaluation order.
    public var effectiveScriptRules: [ScriptRule] {
        isScriptingEnabled ? scriptRules : []
    }

    public func addScriptRule(_ rule: ScriptRule) {
        scriptRules.append(rule)
    }

    public func updateScriptRule(_ rule: ScriptRule) {
        guard let index = scriptRules.firstIndex(where: { $0.id == rule.id }) else { return }
        scriptRules[index] = rule
    }

    public func removeScriptRules(ids: Set<UUID>) {
        scriptRules.removeAll { ids.contains($0.id) }
    }

    public func clearScriptRules() {
        scriptRules.removeAll()
    }

    public func setScriptRule(id: UUID, enabled: Bool) {
        guard let index = scriptRules.firstIndex(where: { $0.id == id }) else { return }
        scriptRules[index].isEnabled = enabled
    }

    public func duplicateScriptRule(id: UUID) {
        guard let index = scriptRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = scriptRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        scriptRules.insert(copy, at: index + 1)
    }

    public func moveScriptRule(id: UUID, by offset: Int) {
        guard let index = scriptRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard scriptRules.indices.contains(target) else { return }
        scriptRules.swapAt(index, target)
    }

    // MARK: - Breakpoints

    /// The breakpoint rules the proxy should evaluate right now, in list order.
    public var effectiveBreakpointRules: [BreakpointRule] {
        isBreakpointEnabled ? breakpointRules : []
    }

    public func addBreakpointRule(_ rule: BreakpointRule) {
        breakpointRules.append(rule)
    }

    public func updateBreakpointRule(_ rule: BreakpointRule) {
        guard let index = breakpointRules.firstIndex(where: { $0.id == rule.id }) else { return }
        breakpointRules[index] = rule
    }

    public func removeBreakpointRules(ids: Set<UUID>) {
        breakpointRules.removeAll { ids.contains($0.id) }
    }

    public func clearBreakpointRules() {
        breakpointRules.removeAll()
    }

    public func setBreakpointRule(id: UUID, enabled: Bool) {
        guard let index = breakpointRules.firstIndex(where: { $0.id == id }) else { return }
        breakpointRules[index].isEnabled = enabled
    }

    public func duplicateBreakpointRule(id: UUID) {
        guard let index = breakpointRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = breakpointRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        breakpointRules.insert(copy, at: index + 1)
    }

    public func moveBreakpointRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { breakpointRules[$0] }
        var remaining = breakpointRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        breakpointRules = remaining
    }

    public func moveBreakpointRule(id: UUID, by offset: Int) {
        guard let index = breakpointRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard breakpointRules.indices.contains(target) else { return }
        breakpointRules.swapAt(index, target)
    }

    // MARK: - WebSocket

    /// The frame rules the proxy should run right now, in evaluation order.
    public var effectiveWebSocketRules: [WebSocketRule] {
        isWebSocketScriptingEnabled ? webSocketRules : []
    }

    public func addWebSocketRule(_ rule: WebSocketRule) {
        webSocketRules.append(rule)
    }

    public func updateWebSocketRule(_ rule: WebSocketRule) {
        guard let index = webSocketRules.firstIndex(where: { $0.id == rule.id }) else { return }
        webSocketRules[index] = rule
    }

    public func removeWebSocketRules(ids: Set<UUID>) {
        webSocketRules.removeAll { ids.contains($0.id) }
    }

    public func clearWebSocketRules() {
        webSocketRules.removeAll()
    }

    public func setWebSocketRule(id: UUID, enabled: Bool) {
        guard let index = webSocketRules.firstIndex(where: { $0.id == id }) else { return }
        webSocketRules[index].isEnabled = enabled
    }

    public func duplicateWebSocketRule(id: UUID) {
        guard let index = webSocketRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = webSocketRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        webSocketRules.insert(copy, at: index + 1)
    }

    public func moveWebSocketRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { webSocketRules[$0] }
        var remaining = webSocketRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        webSocketRules = remaining
    }

    public func moveWebSocketRule(id: UUID, by offset: Int) {
        guard let index = webSocketRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard webSocketRules.indices.contains(target) else { return }
        webSocketRules.swapAt(index, target)
    }

    // MARK: - Protobuf

    /// The rules the proxy should apply right now, in evaluation order.
    public var effectiveProtobufRules: [ProtobufRule] {
        isProtobufEnabled ? protobufRules : []
    }

    public func addProtobufRule(_ rule: ProtobufRule) {
        protobufRules.append(rule)
    }

    public func updateProtobufRule(_ rule: ProtobufRule) {
        guard let index = protobufRules.firstIndex(where: { $0.id == rule.id }) else { return }
        protobufRules[index] = rule
    }

    public func removeProtobufRules(ids: Set<UUID>) {
        protobufRules.removeAll { ids.contains($0.id) }
    }

    public func clearProtobufRules() {
        protobufRules.removeAll()
    }

    public func setProtobufRule(id: UUID, enabled: Bool) {
        guard let index = protobufRules.firstIndex(where: { $0.id == id }) else { return }
        protobufRules[index].isEnabled = enabled
    }

    public func setMapRemoteRule(id: UUID, enabled: Bool) {
        guard let index = mapRemoteRules.firstIndex(where: { $0.id == id }) else { return }
        mapRemoteRules[index].isEnabled = enabled
    }

    public func duplicateMapRemoteRule(id: UUID) {
        guard let index = mapRemoteRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = mapRemoteRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        mapRemoteRules.insert(copy, at: index + 1)
    }

    /// Reorder the list, since rule order decides which rule wins.
    public func moveMapRemoteRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { mapRemoteRules[$0] }
        var remaining = mapRemoteRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        mapRemoteRules = remaining
    }

    public func moveMapRemoteRule(id: UUID, by offset: Int) {
        guard let index = mapRemoteRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard mapRemoteRules.indices.contains(target) else { return }
        mapRemoteRules.swapAt(index, target)
    }

    // MARK: - Bundles

    @discardableResult
    public func importMapLocalBundle(from url: URL, activate: Bool = false) throws -> MapLocalBundle {
        var file = currentRuleFile()
        let bundle = try MapLocalBundleArchive.importBundle(
            from: url, into: &file, storageDirectory: bundleStorageDirectory,
            activate: activate, persistTo: persistenceURL
        )
        applyBundleState(file)
        return bundle
    }

    public func exportMapLocalBundle(id: UUID, to url: URL) throws {
        let file = currentRuleFile()
        let bundle = try MapLocalBundleState.resolve(id.uuidString, in: file)
        try MapLocalBundleArchive.exportBundle(
            rules: MapLocalBundleState.rules(in: bundle, from: file),
            name: bundle.name, id: bundle.id, to: url
        )
    }

    public func exportMapLocalRules(ids: Set<UUID>? = nil, name: String, to url: URL) throws {
        let selected = mapLocalRules.filter { ids?.contains($0.id) ?? true }
        try MapLocalBundleArchive.exportBundle(rules: selected, name: name, to: url)
    }

    @discardableResult
    public func activateMapLocalBundle(id: UUID) throws -> Int {
        var file = currentRuleFile()
        let count = try MapLocalBundleState.activate(id: id, in: &file)
        try persistBundleState(file)
        return count
    }

    @discardableResult
    public func deactivateMapLocalBundle(id: UUID) throws -> Int {
        var file = currentRuleFile()
        let count = try MapLocalBundleState.deactivate(id: id, in: &file)
        try persistBundleState(file)
        return count
    }

    public func removeMapLocalBundle(id: UUID) throws {
        var file = currentRuleFile()
        try MapLocalBundleState.remove(
            id: id, from: &file, storageDirectory: bundleStorageDirectory, persistTo: persistenceURL
        )
        applyBundleState(file)
    }

    public func isMapLocalBundleActive(_ bundle: MapLocalBundle) -> Bool {
        isMapLocalEnabled && MapLocalBundleState.isActive(bundle, in: mapLocalRules)
    }

    private func persistBundleState(_ file: RuleFile) throws {
        if let persistenceURL { try file.write(to: persistenceURL) }
        applyBundleState(file)
    }

    private func applyBundleState(_ file: RuleFile) {
        mapLocalRules = file.mapLocalRules
        mapLocalBundles = file.mapLocalBundles
        isMapLocalEnabled = file.isMapLocalEnabled
    }

    @discardableResult
    public func turnOffMapLocalRules() -> Int {
        var disabled = 0
        for index in mapLocalRules.indices where mapLocalRules[index].isEnabled {
            mapLocalRules[index].isEnabled = false
            disabled += 1
        }
        return disabled
    }


    public func duplicateMapLocalRule(id: UUID) {
        guard let index = mapLocalRules.firstIndex(where: { $0.id == id }) else { return }
        var copy = mapLocalRules[index]
        copy.id = UUID()
        copy.name = copy.name.isEmpty ? "" : "\(copy.name) copy"
        mapLocalRules.insert(copy, at: index + 1)
        if let owner = mapLocalBundles.firstIndex(where: { $0.ruleIDs.contains(id) }) {
            mapLocalBundles[owner].ruleIDs.append(copy.id)
        }
    }

    public func setMapLocalRule(id: UUID, enabled: Bool) {
        guard let index = mapLocalRules.firstIndex(where: { $0.id == id }) else { return }
        mapLocalRules[index].isEnabled = enabled
    }

    /// Reorder the list, since rule order decides which rule wins.
    public func moveMapLocalRules(from offsets: IndexSet, to destination: Int) {
        let moved = offsets.sorted().map { mapLocalRules[$0] }
        var remaining = mapLocalRules
        for index in offsets.sorted(by: >) { remaining.remove(at: index) }
        let insertAt = max(0, min(destination - offsets.filter { $0 < destination }.count, remaining.count))
        remaining.insert(contentsOf: moved, at: insertAt)
        mapLocalRules = remaining
    }

    public func moveMapLocalRule(id: UUID, by offset: Int) {
        guard let index = mapLocalRules.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard mapLocalRules.indices.contains(target) else { return }
        mapLocalRules.swapAt(index, target)
    }

    static func normalizePattern(_ pattern: String) -> String {
        pattern.trimmingCharacters(in: .whitespaces).lowercased()
    }
}
