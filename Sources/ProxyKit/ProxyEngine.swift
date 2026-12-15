import Foundation
import Darwin
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOHTTP2
import NIOHPACK
import NIOSSL
import Logging
import CertKit
import FlowKit
import RuleKit

/// A local HTTP/HTTPS man-in-the-middle proxy.
///
/// The engine listens on a loopback port, terminates TLS for CONNECT tunnels using
/// locally-generated leaf certificates, forwards every request upstream, and reports
/// each transaction as a `Flow` through `onEvent`.
public final class ProxyEngine: @unchecked Sendable {
    enum HandlerName {
        static let decoder = "proxymaxx.http-decoder"
        static let encoder = "proxymaxx.http-encoder"
        static let frontend = "proxymaxx.frontend"
        static let mitmSSL = "proxymaxx.mitm-ssl"
        static let mitmDecoder = "proxymaxx.mitm-decoder"
        static let mitmEncoder = "proxymaxx.mitm-encoder"
        static let mitm = "proxymaxx.mitm"
        static let relay = "proxymaxx.relay"
        static let webSocket = "proxymaxx.websocket"
        static let http2 = "proxymaxx.http2"
        static let http2Windows = "proxymaxx.http2-windows"
        static let h2Preface = "proxymaxx.h2-preface"
        static let h2ClientLeg = "proxymaxx.h2-client-leg"
        static let clientHello = "proxymaxx.client-hello"
        static let alpnObserve = "proxymaxx.alpn-observe"
        static let upstream = "proxymaxx.upstream"
        static let upstreamDecoder = "proxymaxx.upstream-decoder"
        static let upstreamEncoder = "proxymaxx.upstream-encoder"
        static let socks = "proxymaxx.socks5"
        static let inlet = "proxymaxx.inlet"
        static let inletAcceptor = "proxymaxx.inlet-acceptor"
    }

    private let policyLock = NSLock()
    private var _sslProxyingPolicy: SSLProxyingPolicy = .decryptAll

    /// How long the origin side of an undecided tunnel waits, once the origin speaks,
    /// for a client that has sent nothing (#99). Long enough that a busy h2c client is
    /// not mistaken for a banner-first protocol; short enough that a banner-first
    /// tunnel barely notices the hold.
    private static let originReleaseGraceMilliseconds = 250

    /// Decides which hosts are decrypted (MITM'd) and which are tunnelled opaquely.
    /// Safe to mutate from any thread.
    public var sslProxyingPolicy: SSLProxyingPolicy {
        get {
            policyLock.lock(); defer { policyLock.unlock() }
            return _sslProxyingPolicy
        }
        set {
            policyLock.lock()
            _sslProxyingPolicy = newValue
            policyLock.unlock()
        }
    }

    private let mapLocalLock = NSLock()
    private var _mapLocalRules: [MapLocalRule] = []

    /// The Map Local rules to apply, in evaluation order. An empty list disables the tool.
    /// Safe to mutate from any thread.
    public var mapLocalRules: [MapLocalRule] {
        get {
            mapLocalLock.lock(); defer { mapLocalLock.unlock() }
            return _mapLocalRules
        }
        set {
            mapLocalLock.lock()
            _mapLocalRules = newValue
            mapLocalLock.unlock()
        }
    }

    private let blockListLock = NSLock()
    private var _blockListRules: [BlockRule] = []
    private var _allowListRules: [BlockRule] = []

    /// The Block list rules to apply, in evaluation order. An empty list disables the tool.
    /// Safe to mutate from any thread.
    public var blockListRules: [BlockRule] {
        get {
            blockListLock.lock(); defer { blockListLock.unlock() }
            return _blockListRules
        }
        set {
            blockListLock.lock()
            _blockListRules = newValue
            blockListLock.unlock()
        }
    }

    /// The Allow list rules, which exempt a request from the Block list.
    /// Safe to mutate from any thread.
    public var allowListRules: [BlockRule] {
        get {
            blockListLock.lock(); defer { blockListLock.unlock() }
            return _allowListRules
        }
        set {
            blockListLock.lock()
            _allowListRules = newValue
            blockListLock.unlock()
        }
    }

    private let mapRemoteLock = NSLock()
    private var _mapRemoteRules: [MapRemoteRule] = []

    /// The Map Remote rules to apply, in evaluation order. An empty list disables the tool.
    /// Safe to mutate from any thread.
    public var mapRemoteRules: [MapRemoteRule] {
        get {
            mapRemoteLock.lock(); defer { mapRemoteLock.unlock() }
            return _mapRemoteRules
        }
        set {
            mapRemoteLock.lock()
            _mapRemoteRules = newValue
            mapRemoteLock.unlock()
        }
    }

    private let dnsLock = NSLock()
    private var _dnsRules: [DnsRule] = []

    /// The DNS Spoofing rules to apply, in evaluation order. A match changes the address
    /// the proxy dials, nothing else: the captured flow, the `Host` header and TLS SNI all
    /// keep the name the client asked for. Safe to mutate from any thread.
    public var dnsRules: [DnsRule] {
        get { dnsLock.lock(); defer { dnsLock.unlock() }; return _dnsRules }
        set {
            dnsLock.lock()
            _dnsRules = newValue
            dnsLock.unlock()
        }
    }

    /// The first DNS Spoofing rule that applies to a dial to `host`, if any.
    func dnsOverride(for host: String) -> DnsRule? {
        DnsMatcher.override(for: host, rules: dnsRules)
    }

    private let inletLock = NSLock()
    private var _inletRules: [InletRule] = []

    /// The Reverse Proxy entries the engine should serve. Each enabled rule with a
    /// reachable upstream gets its own listener; an empty list closes every one of them.
    /// Safe to mutate from any thread.
    public var inletRules: [InletRule] {
        get { inletLock.lock(); defer { inletLock.unlock() }; return _inletRules }
        set {
            inletLock.lock()
            _inletRules = newValue
            inletLock.unlock()
            syncInlets()
        }
    }

    private let throttlingLock = NSLock()
    private var _throttlingRules: [ThrottlingRule] = []

    /// The Network Throttling rules to apply, in evaluation order. An empty list disables
    /// the tool. Safe to mutate from any thread.
    ///
    /// Throttling is not a verdict: it shapes how fast a forwarded exchange moves and
    /// never decides whether it happens, so it is read here rather than in `resolution`.
    public var throttlingRules: [ThrottlingRule] {
        get {
            throttlingLock.lock(); defer { throttlingLock.unlock() }
            return _throttlingRules
        }
        set {
            throttlingLock.lock()
            _throttlingRules = newValue
            throttlingLock.unlock()
        }
    }

    /// The profile a request should be paced with, or nil for full speed.
    ///
    /// Called once per request, before the dial, so a rule change mid-connection still
    /// takes effect on the next request rather than the current one.
    public func throttleResolution(for request: HTTPRequest) -> ThrottlingResolution? {
        ThrottlingResponder.resolve(request: request, rules: throttlingRules)
    }

    private let scriptLock = NSLock()
    private var _scriptRules: [ScriptRule] = []
    private let scriptRuntime = ScriptRuntime()

    /// The scripting rules to apply, in evaluation order. An empty list disables the tool.
    /// Safe to mutate from any thread.
    public var scriptRules: [ScriptRule] {
        get { scriptLock.lock(); defer { scriptLock.unlock() }; return _scriptRules }
        set {
            scriptLock.lock()
            _scriptRules = newValue
            scriptLock.unlock()
        }
    }

    private let webSocketRuleLock = NSLock()
    private var _webSocketRules: [WebSocketRule] = []

    /// The WebSocket rules to apply, in evaluation order. A connection is only put on the
    /// inspecting path while at least one rule matches its handshake, so the relay stays
    /// the verbatim pipe it is today for every other socket. Safe to mutate from any thread.
    public var webSocketRules: [WebSocketRule] {
        get { webSocketRuleLock.lock(); defer { webSocketRuleLock.unlock() }; return _webSocketRules }
        set {
            webSocketRuleLock.lock()
            _webSocketRules = newValue
            webSocketRuleLock.unlock()
        }
    }

    private let breakpointLock = NSLock()
    private var _breakpointRules: [BreakpointRule] = []
    /// The Breakpoint rules to apply, in evaluation order. An empty list disables pausing.
    /// Safe to mutate from any thread.
    public var breakpointRules: [BreakpointRule] {
        get { breakpointLock.lock(); defer { breakpointLock.unlock() }; return _breakpointRules }
        set {
            breakpointLock.lock()
            _breakpointRules = newValue
            breakpointLock.unlock()
        }
    }

    /// Coordinator holding currently paused breakpoint exchanges across all transport surfaces.
    public let breakpoints = BreakpointController()

    /// First enabled, actionable breakpoint rule matching `request`, if any.
    func breakpointMatch(for request: HTTPRequest) -> BreakpointRule? {
        BreakpointMatcher.firstMatch(in: breakpointRules, request: request)
    }

    /// One scripting rule that matched, with the request it left behind and the answer
    /// it produced, if any.
    struct ScriptDecision: Sendable {
        let rule: ScriptRule
        let request: HTTPRequest
        let answer: HTTPResponse?
    }

    /// Run the matched request script, if any, over `request`.
    ///
    /// Called before `resolution(for:)` so a script can rewrite the URL a Map Local or
    /// Map Remote rule then matches, and so a script's own answer wins when it assigns
    /// `response`. A script that throws is reported and the request is forwarded
    /// unchanged, because a debugging tool must not take the page down with it.
    func scriptRequest(_ request: HTTPRequest) -> ScriptDecision? {
        guard let rule = ScriptRuleMatcher.firstMatch(in: scriptRules, request: request) else { return nil }
        guard rule.hasRequestScript else {
            return ScriptDecision(rule: rule, request: request, answer: nil)
        }
        switch scriptRuntime.runRequest(rule.requestScript, request: request, log: diagnosticLogger) {
        case .success(.forward(let edited)):
            return ScriptDecision(rule: rule, request: edited, answer: nil)
        case .success(.respond(let response)):
            emit(.diagnostic("script \"\(rule.displayName)\" answered \(request.urlString)"))
            return ScriptDecision(rule: rule, request: request, answer: response)
        case .failure(let error):
            emit(.diagnostic("script \"\(rule.displayName)\" request failed: \(error.message)"))
            return ScriptDecision(rule: rule, request: request, answer: nil)
        }
    }

    /// Run `rule`'s response script over the response that came back.
    ///
    /// A throw is reported and the original response is returned, so the client still
    /// sees what the origin sent.
    func scriptResponse(rule: ScriptRule, request: HTTPRequest, response: HTTPResponse) -> HTTPResponse {
        guard rule.hasResponseScript else { return response }
        switch scriptRuntime.runResponse(
            rule.responseScript,
            request: request,
            response: response,
            log: diagnosticLogger
        ) {
        case .success(let edited):
            return edited
        case .failure(let error):
            emit(.diagnostic("script \"\(rule.displayName)\" response failed: \(error.message)"))
            return response
        }
    }

    private var diagnosticLogger: (String) -> Void {
        { [weak self] line in self?.emit(.diagnostic(line)) }
    }

    /// One rule's answer for a request that must not be forwarded as-is.
    ///
    /// `MapLocalOutcome` stays as it is — it is public and well tested — so this wraps it
    /// beside the block verdict rather than growing its cases.
    enum ProxyVerdict: Sendable {
        /// A Map Local rule matched and its content was read.
        case served(MapLocalResolution)
        /// A Map Remote rule matched; the request is dialled against another origin.
        case remapped(MapRemoteResolution)
        /// A Block rule matched and the request is refused.
        case blocked(BlockResolution)
        /// A rule matched but could not be applied; the request is forwarded and the
        /// reason reported, so a missing mapped file does not break the page.
        case unusable(ruleName: String, reason: String)
    }

    /// What the proxy should do with `request` instead of forwarding it.
    ///
    /// Only decrypted requests reach this: a host excluded from SSL Proxying is relayed
    /// opaquely, so its requests are never visible to rewrite.
    ///
    /// Order is Map Local, then Map Remote, then Allow, then Block, then forward. Map Local
    /// answers first so a mocked endpoint keeps winning; Map Remote comes next so a remap
    /// reaches a local stub instead of being refused by a block written against its
    /// original URL; Allow short-circuits Block so an exemption can carve a hole in a
    /// broad block.
    func resolution(for request: HTTPRequest) -> ProxyVerdict? {
        if let outcome = MapLocalResponder.resolve(request: request, rules: mapLocalRules) {
            switch outcome {
            case .served(let resolution): return .served(resolution)
            case .unusable(let ruleName, let reason): return .unusable(ruleName: ruleName, reason: reason)
            }
        }
        if let outcome = MapRemoteResponder.resolve(request: request, rules: mapRemoteRules) {
            switch outcome {
            case .remapped(let resolution): return .remapped(resolution)
            case .unusable(let ruleName, let reason): return .unusable(ruleName: ruleName, reason: reason)
            }
        }
        if let blocked = BlockResponder.resolve(request: request, allow: allowListRules, block: blockListRules) {
            return .blocked(blocked)
        }
        return nil
    }

    /// The next h2 connection number, starting at 1. Safe to call from any thread.
    private func nextHTTP2ConnectionID() -> Int {
        connectionIDLock.lock()
        nextConnectionID += 1
        let id = nextConnectionID
        connectionIDLock.unlock()
        return id
    }

    /// The connection numbers handed to h2 tunnels, guarded by its own lock: tunnels are
    /// wired on their own event loops, so two CONNECTs can reach for a number at once.
    /// Session-local by design — the number exists to group the streams one tunnel
    /// multiplexed, and a restarted engine captures into a new session with new numbers.
    private let connectionIDLock = NSLock()
    private var nextConnectionID = 0

    /// Open WebSocket connections, keyed by the flow that carried the handshake. A push
    /// addresses one of these; a closed leg removes its entry through `onClose`.
    private let liveWebSocketLock = NSLock()
    private var liveWebSockets: [UUID: LiveWebSocketConnection] = [:]

    private let resolverLock = NSLock()
    private var _clientResolver: (any ClientAppResolving)?

    /// Names the process behind each client connection. Without one, flows still carry the
    /// client's socket address but no app. Safe to set from any thread.
    public var clientResolver: (any ClientAppResolving)? {
        get {
            resolverLock.lock(); defer { resolverLock.unlock() }
            return _clientResolver
        }
        set {
            resolverLock.lock()
            _clientResolver = newValue
            resolverLock.unlock()
        }
    }

    public private(set) var configuration: ProxyConfiguration
    /// Receives flow and lifecycle events. Called from arbitrary threads.
    public var onEvent: ((ProxyEvent) -> Void)?

    let group: EventLoopGroup
    let leafCache: LeafCertificateCache
    private let contextCache: MITMContextCache
    private let clientTLSContext: NIOSSLContext
    /// The upstream context used when the client negotiated h2 (#80): it offers `h2`
    /// alongside `http/1.1` so an origin's negotiated choice can be honored. Only the
    /// h2 pass-through dials with it; every HTTP/1.1 dial keeps the original context,
    /// which offers no ALPN at all.
    private let h2ClientTLSContext: NIOSSLContext
    private let logger: Logger
    private var serverChannel: Channel?
    private var socksChannel: Channel?
    /// The Reverse Proxy listeners currently bound, keyed by rule id, with the rule they
    /// were bound for so a changed rule rebinds.
    private var inletChannels: [UUID: (rule: InletRule, channel: Channel)] = [:]
    /// Guards `inletChannels`; `inletRules` is written from arbitrary threads and NIO
    /// channel work must not race a snapshot of it.
    private let inletChannelLock = NSLock()
    private let ownsGroup: Bool
    private var isGroupShutdown = false
    private let groupShutdownLock = NSLock()

    public init(
        configuration: ProxyConfiguration = ProxyConfiguration(),
        authority: CertificateAuthority,
        group: EventLoopGroup? = nil
    ) throws {
        let resolvedGroup: EventLoopGroup
        let owns: Bool
        if let group {
            resolvedGroup = group
            owns = false
        } else {
            resolvedGroup = MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount / 2))
            owns = true
        }

        let leafCache = LeafCertificateCache(authority: authority)

        let clientContext = try Self.upstreamTLSContext(verify: configuration.verifyUpstreamCertificates, offerHTTP2: false)
        let h2ClientContext = try Self.upstreamTLSContext(verify: configuration.verifyUpstreamCertificates, offerHTTP2: true)

        self.configuration = configuration
        self.group = resolvedGroup
        self.ownsGroup = owns
        self.leafCache = leafCache
        self.contextCache = MITMContextCache(leafCache: leafCache)
        self.clientTLSContext = clientContext
        self.h2ClientTLSContext = h2ClientContext
        self.logger = Logger(label: "oss.proxymaxx.proxykit.engine")
    }

    deinit {
        let httpChannel = serverChannel
        let socks = socksChannel
        let group = self.group
        let owns = ownsGroup

        groupShutdownLock.lock()
        let alreadyShutdown = isGroupShutdown
        isGroupShutdown = true
        groupShutdownLock.unlock()

        guard httpChannel != nil || socks != nil || (owns && !alreadyShutdown) else { return }

        // This routinely runs on an event loop: NIO futures and channel callbacks hold the
        // engine, and their last release happens there. Waiting on a channel from inside a
        // loop, or shutting the group down, deadlocks — so the teardown is handed to a queue
        // that can never be one. `stop()` is still the deterministic path; this is only the
        // safety net for an engine that was never stopped.
        DispatchQueue.global().async {
            try? httpChannel?.close().wait()
            try? socks?.close().wait()
            if owns && !alreadyShutdown {
                try? group.syncShutdownGracefully()
            }
        }
    }

    public var isRunning: Bool { serverChannel?.isActive ?? false }

    public var boundPort: Int? { serverChannel?.localAddress?.port }

    /// Port the SOCKS5 listener actually bound, once `start()` has run.
    ///
    /// May differ from `configuration.socksPort`: ProxyMaxx's own SOCKS service carries a
    /// "should auto-select port" flag, and so does this one — a SOCKS port already taken by
    /// a running ProxyMaxx must not stop the HTTP proxy from starting.
    public private(set) var boundSocksPort: Int?

    // MARK: - Lifecycle

    public func start() throws {
        guard serverChannel == nil else { return }
        logger.info(
            "starting proxy",
            metadata: [
                "host": .string(configuration.host),
                "port": .stringConvertible(configuration.port),
                "connect-timeout-seconds": .stringConvertible(configuration.connectTimeoutSeconds),
            ]
        )

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [weak self] channel in
                guard let self else {
                    return channel.eventLoop.makeFailedFuture(ProxyKitError.tlsSetup("engine deallocated"))
                }
                return self.configureClientPipeline(channel)
            }

        let channel = try bootstrap.bind(host: configuration.host, port: configuration.port).wait()
        serverChannel = channel
        if let port = channel.localAddress?.port, port != configuration.port {
            configuration.port = port
        }
        startSOCKS5()
        syncInlets()
        logger.info("proxy listening", metadata: ["host": .string(configuration.host), "port": .stringConvertible(configuration.port)])
        onEvent?(.stateChanged(isRunning: true, port: configuration.port))
    }

    /// Serve the SOCKS5 listener that Android clients reach the proxy through.
    ///
    /// Binding here is deliberately not fatal: a SOCKS port already taken by another proxy
    /// must not stop the HTTP proxy from starting, so the port is re-selected instead.
    private func startSOCKS5() {
        guard let requested = configuration.socksPort else { return }

        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [weak self] channel in
                guard let self else {
                    return channel.eventLoop.makeFailedFuture(ProxyKitError.tlsSetup("engine deallocated"))
                }
                return self.resolveClientApp(for: channel).flatMap { clientApp in
                    channel.pipeline.addHandler(
                        SOCKS5Handler(engine: self, clientApp: clientApp), name: HandlerName.socks
                    )
                }
            }

        let channel: Channel
        do {
            channel = try bootstrap.bind(host: configuration.host, port: requested).wait()
        } catch {
            guard let fallback = try? bootstrap.bind(host: configuration.host, port: 0).wait() else {
                emit(.diagnostic("could not start the SOCKS5 listener on port \(requested): \(error)"))
                return
            }
            emit(.diagnostic("SOCKS5 port \(requested) was in use; listening on \(fallback.localAddress?.port ?? 0) instead"))
            channel = fallback
        }

        socksChannel = channel
        boundSocksPort = channel.localAddress?.port
        logger.info("socks5 listening", metadata: ["port": .stringConvertible(boundSocksPort ?? 0)])
    }

    public func stop() {
        defer { shutdownOwnedGroup() }
        breakpoints.abortAll()
        guard let channel = serverChannel else { return }
        logger.info("stopping proxy", metadata: ["port": .stringConvertible(configuration.port)])
        try? channel.close().wait()
        serverChannel = nil
        if let socksChannel {
            try? socksChannel.close().wait()
        }
        socksChannel = nil
        boundSocksPort = nil
        closeAllInlets()
        liveWebSocketLock.lock()
        liveWebSockets.removeAll()
        liveWebSocketLock.unlock()
        onEvent?(.stateChanged(isRunning: false, port: configuration.port))
    }

    private func shutdownOwnedGroup() {
        guard ownsGroup else { return }
        groupShutdownLock.lock()
        defer { groupShutdownLock.unlock() }
        guard !isGroupShutdown else { return }
        isGroupShutdown = true

        var isInLoop = false
        var iterator = group.makeIterator()
        while let loop = iterator.next() {
            if loop.inEventLoop {
                isInLoop = true
                break
            }
        }
        if isInLoop {
            group.shutdownGracefully { _ in }
        } else {
            try? group.syncShutdownGracefully()
        }
    }

    public func waitUntilClosed() throws {
        try serverChannel?.closeFuture.wait()
    }

    // MARK: - Pipeline

    private func resolveClientApp(for channel: Channel) -> EventLoopFuture<ClientApp?> {
        guard let resolver = clientResolver,
              let client = channel.remoteAddress, let proxy = channel.localAddress,
              let clientAddress = Self.numericAddress(client), let clientPort = client.port,
              let proxyAddress = Self.numericAddress(proxy), let proxyPort = proxy.port
        else { return channel.eventLoop.makeSucceededFuture(nil) }

        let promise = channel.eventLoop.makePromise(of: ClientApp?.self)
        resolver.resolveClientApp(
            clientAddress: clientAddress, clientPort: clientPort,
            proxyAddress: proxyAddress, proxyPort: proxyPort
        ) { promise.succeed($0) }
        return promise.futureResult
    }

    private static func numericAddress(_ address: SocketAddress) -> String? {
        guard let ip = address.ipAddress else { return nil }
        if case .v6(let ipv6) = address, ipv6.address.sin6_scope_id != 0 {
            return "\(ip)%\(ipv6.address.sin6_scope_id)"
        }
        return ip
    }

    private func configureClientPipeline(_ channel: Channel) -> EventLoopFuture<Void> {
        // NIO waits for the child initializer before registering the channel for reads.
        resolveClientApp(for: channel).flatMap { clientApp in
            let handler = HTTPForwardHandler(engine: self, tunnel: nil, clientApp: clientApp)
            return channel.pipeline.addHandler(HTTPResponseEncoder(), name: HandlerName.encoder)
                .flatMap { channel.pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder()), name: HandlerName.decoder) }
                .flatMap { channel.pipeline.addHandler(handler, name: HandlerName.frontend) }
                .flatMap {
                    guard self.configuration.http2ClientLegEnabled else { return channel.eventLoop.makeSucceededVoidFuture() }
                    // The preface sniffer sits at the head (#98): the first bytes decide
                    // whether the connection stays HTTP/1.1 or becomes the H2 server
                    // surface, and until then nothing downstream may see them.
                    return channel.pipeline.addHandler(
                        H2PriorKnowledgeSniffer { [weak self] sniffer in
                            self?.startH2ClientLeg(channel: channel, clientApp: clientApp, sniffer: sniffer)
                        },
                        name: HandlerName.h2Preface,
                        position: .first
                    )
                }
        }
    }

    /// Switch a direct client connection that opened with the h2 preface onto the H2
    /// server surface (#98).
    ///
    /// The switch follows `resumeTunnel`'s discipline: reads stop first, the h2 stack
    /// is installed at the head while the buffered preface bytes are still held, the
    /// plaintext front end comes out, the bytes are replayed into `NIOHTTP2Handler`
    /// (which owns the client's preface and SETTINGS), and only then do reads resume.
    /// Clients that never sent the preface never reach this — the sniffer hands them
    /// back to the untouched HTTP/1.1 codecs on its own.
    private func startH2ClientLeg(channel: Channel, clientApp: ClientApp?, sniffer: H2PriorKnowledgeSniffer) {
        let pipeline = channel.pipeline
        let h2Handler = NIOHTTP2Handler(mode: .server)
        let replenisher = HTTP2WindowReplenisher()
        // Numbered at the switch, like the decoded tunnels (#96): every flow this
        // connection's streams emit shares the number, so client-leg h2 groups in the
        // UI the way intercepted h2 does.
        let connectionID = nextHTTP2ConnectionID()
        let proxyHandler = HTTP2ProxyHandler(engine: self, clientApp: clientApp, connectionID: connectionID)

        let chain = channel.setOption(ChannelOptions.autoRead, value: false)
            .flatMap { pipeline.addHandler(h2Handler, name: HandlerName.http2, position: .first) }
            .flatMap { pipeline.addHandler(replenisher, name: HandlerName.http2Windows, position: .after(h2Handler)) }
            .flatMap { pipeline.addHandler(proxyHandler, name: HandlerName.h2ClientLeg, position: .after(replenisher)) }
            .flatMap { self.removeHandlers([HandlerName.decoder, HandlerName.encoder, HandlerName.frontend], from: channel) }
            .flatMap { Self.replay(sniffer.takeBuffered(), into: channel) }
            .flatMap { pipeline.removeHandler(sniffer) }
            .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("failed to start the h2 client leg: \(error)"))
                channel.close(promise: nil)
            }
        }
    }

    /// Build the upstream TLS context. `offerHTTP2` selects the ALPN-aware variant the
    /// h2 pass-through dials with; every HTTP/1.1 dial keeps a context that offers no
    /// ALPN, exactly as before Phase 1 (#80).
    private static func upstreamTLSContext(verify: Bool, offerHTTP2: Bool) throws -> NIOSSLContext {
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.certificateVerification = verify ? .fullVerification : .none
        if offerHTTP2 {
            tls.applicationProtocols = ["h2", "http/1.1"]
        }
        return try NIOSSLContext(configuration: tls)
    }

    /// Open a connection to an upstream server, optionally wrapped in TLS.
    ///
    /// `offerHTTP2` is honored only when `useTLS` is set; it offers `h2, http/1.1` so the
    /// origin's negotiated choice can be read back and mirrored onto the client leg.
    ///
    /// A DNS Spoofing rule changes only the address this dial reaches. `serverHostname`
    /// — and with it TLS SNI and certificate verification — keeps naming the host the
    /// client asked for, which is why a spoofed HTTPS request to a local build verifies.
    ///
    /// With `configuration.upstreamSOCKS` set, the TCP connection goes to the hop instead
    /// of the origin, the SOCKS5 handshake runs first, and only then are TLS and the
    /// caller's handlers installed — a TLS handler put in earlier would emit its
    /// ClientHello into the hop's greeting.
    ///
    /// `clientIdentity` is presented only to the origin named by this dial. Reverse Proxy
    /// entries pass their own resolved identity; every other caller leaves it nil and keeps
    /// the engine's shared context.
    func connectUpstream(
        host: String,
        port: Int,
        useTLS: Bool,
        serverHostname: String,
        offerHTTP2: Bool = false,
        clientIdentity: UpstreamClientIdentity? = nil,
        initializer: @escaping (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Channel> {
        // A DNS Spoofing match changes the address this dial reaches, in both transports:
        // the direct connect and the SOCKS5 handshake's requested target. `serverHostname`
        // still names the host the client asked for, so TLS SNI and verification do not move.
        let dialHost = dnsOverride(for: host)?.targetHost ?? host
        let install: (Channel) -> EventLoopFuture<Void> = { channel in
            self.installUpstream(
                channel,
                useTLS: useTLS,
                offerHTTP2: offerHTTP2,
                serverHostname: serverHostname,
                clientIdentity: clientIdentity,
                initializer: initializer
            )
        }
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .connectTimeout(.seconds(Int64(configuration.connectTimeoutSeconds)))

        guard let proxy = configuration.upstreamSOCKS else {
            return bootstrap
                .channelInitializer(install)
                .connect(host: dialHost, port: port)
        }

        let promise = group.next().makePromise(of: Channel.self)
        let handshake = SOCKS5ClientHandler(
            targetHost: dialHost,
            targetPort: port,
            timeoutSeconds: configuration.connectTimeoutSeconds
        ) { channel in
            install(channel).map { promise.succeed(channel) }
        }
        bootstrap
            .channelInitializer { channel in channel.pipeline.addHandler(handshake) }
            .connect(host: proxy.host, port: proxy.port)
            .whenComplete { result in
                switch result {
                case .success(let channel):
                    // A hop that closes (or trips its own deadline) before the reply never
                    // reaches `install`, so the dial has to fail here or hang forever.
                    channel.closeFuture.whenComplete { _ in
                        promise.fail(ProxyKitError.upstreamConnect(
                            "SOCKS5 hop \(proxy.description) closed before the tunnel to \(host):\(port) was up"
                        ))
                    }
                case .failure(let error):
                    promise.fail(error)
                }
            }
        return promise.futureResult
    }

    /// The TLS handler, when asked for, and then whatever the caller adds.
    private func installUpstream(
        _ channel: Channel,
        useTLS: Bool,
        offerHTTP2: Bool,
        serverHostname: String,
        clientIdentity: UpstreamClientIdentity?,
        initializer: @escaping (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Void> {
        let tlsFuture: EventLoopFuture<Void>
        if useTLS {
            do {
                let context = clientIdentity?.context(offeringHTTP2: offerHTTP2)
                    ?? (offerHTTP2 ? h2ClientTLSContext : clientTLSContext)
                // SNI must be omitted for IP literals; NIOSSL rejects them outright.
                let sni = Self.isIPAddress(serverHostname) ? nil : serverHostname
                let handler = try NIOSSLClientHandler(context: context, serverHostname: sni)
                tlsFuture = channel.pipeline.addHandler(handler, position: .first)
            } catch {
                return channel.eventLoop.makeFailedFuture(error)
            }
        } else {
            tlsFuture = channel.eventLoop.makeSucceededVoidFuture()
        }
        return tlsFuture.flatMap { initializer(channel) }
    }

    /// The dial the decoded-tunnel capture uses to give one remapped stream its own
    /// upstream. Captures the engine weakly: a tunnel that outlives its engine must not
    /// keep it alive, and a dial after shutdown simply fails.
    static func remapDialer(engine: ProxyEngine) -> (
        _ target: ResolvedTarget,
        _ initializer: @escaping (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Channel> {
        { [weak engine] target, initializer in
            guard let engine else {
                return MultiThreadedEventLoopGroup.singleton.any().makeFailedFuture(
                    ProxyKitError.upstreamConnect("the proxy engine is gone")
                )
            }
            return engine.connectUpstream(
                host: target.host,
                port: target.port,
                useTLS: target.isTLS,
                serverHostname: target.host,
                initializer: initializer
            )
        }
    }

    // MARK: - Tunnel setup

    // MARK: - Reverse Proxy listeners

    /// Bind one listener per enabled Reverse Proxy entry and close the ones that are
    /// gone or changed.
    ///
    /// Called on every `inletRules` write, so the engine serves exactly the list the
    /// front-end holds. A bind failure is reported and skipped — one unreachable upstream
    /// or a taken port must not take the HTTP proxy or the other entries down.
    public func syncInlets() {
        // Before `start()` there is nothing to serve into and the next `start()` calls
        // this again; after `stop()` every listener is already closed.
        guard serverChannel?.isActive == true else { return }
        let desired = inletRules.filter { $0.isEnabled && $0.isActionable }

        inletChannelLock.lock()
        let current = inletChannels
        inletChannelLock.unlock()

        for (id, entry) in current {
            guard let rule = desired.first(where: { $0.id == id }), rule == entry.rule else {
                try? entry.channel.close().wait()
                inletChannelLock.lock()
                inletChannels.removeValue(forKey: id)
                inletChannelLock.unlock()
                continue
            }
        }

        for rule in desired {
            inletChannelLock.lock()
            let alreadyServing = inletChannels[rule.id]?.rule == rule
            inletChannelLock.unlock()
            guard !alreadyServing else { continue }
            do {
                let channel = try bindInlet(rule)
                inletChannelLock.lock()
                inletChannels[rule.id] = (rule: rule, channel: channel)
                inletChannelLock.unlock()
                let port = channel.localAddress?.port ?? rule.localPort
                let moved = rule.localPort == 0 || port == rule.localPort
                    ? "" : " (port \(rule.localPort) was taken)"
                logger.info("reverse proxy listening", metadata: [
                    "entry": .string(rule.displayName),
                    "port": .stringConvertible(port),
                    "upstream": .string(rule.upstreamDescription),
                ])
                emit(.diagnostic("reverse proxy \(rule.displayName) on 127.0.0.1:\(port) → \(rule.upstreamDescription)\(moved)"))
            } catch {
                emit(.diagnostic("reverse proxy \(rule.displayName) could not listen on port \(rule.localPort): \(error)"))
            }
        }
    }

    /// The port each Reverse Proxy entry actually bound, keyed by rule id. Differs from
    /// the rule's `localPort` when the rule asked for any free port.
    public var boundInletPorts: [UUID: Int] {
        inletChannelLock.lock(); defer { inletChannelLock.unlock() }
        return inletChannels.compactMapValues { $0.channel.localAddress?.port }
    }

    /// Resolve the entry's client identity once, before its listener binds.
    ///
    /// A broken identity is a diagnostic, not a bind failure: the entry keeps serving the
    /// client side and dials upstream with the default TLS context, so one bad file cannot
    /// take the listener — or every other entry — down.
    private func resolveInletClientIdentity(for rule: InletRule) -> UpstreamClientIdentity? {
        guard rule.hasClientIdentity else { return nil }
        do {
            return try UpstreamClientIdentityLoader.load(
                for: rule,
                verifyUpstreamCertificates: configuration.verifyUpstreamCertificates
            )
        } catch {
            emit(.diagnostic(
                "reverse proxy \(rule.displayName): client certificate "
                    + "\(rule.clientIdentityName ?? "unknown") unavailable — \(error). "
                    + "Continuing without it."
            ))
            return nil
        }
    }

    private func bindInlet(_ rule: InletRule) throws -> Channel {
        let clientIdentity = resolveInletClientIdentity(for: rule)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [weak self] channel in
                guard let self else {
                    return channel.eventLoop.makeFailedFuture(ProxyKitError.tlsSetup("engine deallocated"))
                }
                return self.resolveClientApp(for: channel).flatMap { clientApp in
                    let binding = InletBinding(
                        rule: rule,
                        localPort: rule.localPort,
                        clientIdentity: clientIdentity
                    )
                    let acceptor = InletAcceptor(engine: self, binding: binding, clientApp: clientApp)
                    return channel.pipeline.addHandler(acceptor, name: HandlerName.inletAcceptor)
                }
            }
        return try bootstrap.bind(host: "127.0.0.1", port: rule.localPort).wait()
    }

    private func closeAllInlets() {
        inletChannelLock.lock()
        let channels = inletChannels
        inletChannels.removeAll()
        inletChannelLock.unlock()
        for entry in channels.values {
            try? entry.channel.close().wait()
        }
    }

    /// Turn a classified Reverse Proxy connection into the forwarding pipeline.
    ///
    /// A reverse-proxy client speaks the origin's protocol directly, so there is no
    /// `CONNECT` and no MITM negotiation to run: a TLS client is terminated with a leaf
    /// certificate named for its SNI (or the local address it dialled, for an IP
    /// literal), a plaintext client is parsed as HTTP/1.1, and both reach the same
    /// `HTTPForwardHandler` that serves proxied traffic — so every rule applies.
    func beginInlet(
        channel: Channel,
        binding: InletBinding,
        clientApp: ClientApp?,
        isTLS: Bool,
        replay: @escaping () -> ByteBuffer?
    ) {
        let pipeline = channel.pipeline
        let frontend = HTTPForwardHandler(engine: self, inlet: binding, clientApp: clientApp)

        guard isTLS else {
            let chain = removeHandlers([HandlerName.inletAcceptor], from: channel)
                .flatMap { pipeline.addHandler(HTTPResponseEncoder(), name: HandlerName.encoder) }
                .flatMap { pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder()), name: HandlerName.decoder) }
                .flatMap { pipeline.addHandler(frontend, name: HandlerName.frontend) }
                .flatMap { Self.replay(replay(), into: channel) }
                .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }
            chain.whenComplete { result in
                switch result {
                case .success:
                    channel.read()
                case .failure(let error):
                    self.emit(.diagnostic("reverse proxy setup failed [\(binding.rule.displayName)]: \(error)"))
                    channel.close(promise: nil)
                }
            }
            return
        }

        // The leaf must be named for what the client verified: the SNI it sent, or the
        // address it dialled when it sent none (a client connecting to an IP literal
        // sends no SNI, and only an IP SAN verifies).
        let fallbackHost = channel.localAddress?.ipAddress ?? "localhost"
        let sniffer = ClientHelloSniffer { [weak self, weak channel] sniffer, outcome in
            guard let self, let channel else { return }
            self.decideInletProtocol(
                channel: channel,
                sniffer: sniffer,
                outcome: outcome,
                binding: binding,
                frontend: frontend,
                clientApp: clientApp,
                fallbackHost: fallbackHost
            )
        }

        let chain = removeHandlers([HandlerName.inletAcceptor], from: channel)
            .flatMap { pipeline.addHandler(sniffer, name: HandlerName.clientHello, position: .first) }
            .flatMap { Self.replay(replay(), into: channel) }
            .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }
        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("reverse proxy setup failed [\(binding.rule.displayName)]: \(error)"))
                channel.close(promise: nil)
            }
        }
    }

    /// Install the TLS handler named for the certificate host, replay the buffered
    /// ClientHello into it, and put the HTTP/1.1 stack behind it.
    private func installInletTLS(
        channel: Channel,
        context: NIOSSLContext,
        sniffer: ClientHelloSniffer,
        frontend: ChannelHandler,
        ruleName: String
    ) {
        let pipeline = channel.pipeline
        let chain = channel.setOption(ChannelOptions.autoRead, value: false)
            .flatMap { pipeline.addHandler(NIOSSLServerHandler(context: context), name: HandlerName.mitmSSL, position: .first) }
            .flatMap { Self.replay(sniffer.takeBuffered(), into: channel) }
            .flatMap { pipeline.removeHandler(sniffer) }
            .flatMap { pipeline.addHandler(frontend, name: HandlerName.frontend) }
            .flatMap { pipeline.addHandler(HTTPResponseEncoder(), name: HandlerName.encoder, position: .before(frontend)) }
            .flatMap { pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder()), name: HandlerName.decoder, position: .before(frontend)) }
            .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("reverse proxy setup failed [\(ruleName)]: \(error)"))
                channel.close(promise: nil)
            }
        }
    }

    /// Choose what a TLS Reverse Proxy listener answers, from the client's offer and
    /// what the entry's upstream can actually speak.
    ///
    /// This mirrors `decideTunnelProtocol`: an h2 offer is answered with h2 only when
    /// the origin negotiates it, so an h1-only upstream keeps the client on HTTP/1.1
    /// and the listener produces no h2 flow. A client that never offered h2, or an
    /// engine with decoding off, keeps the pre-ALPN pipeline untouched.
    private func decideInletProtocol(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        outcome: ClientHello.InspectResult,
        binding: InletBinding,
        frontend: ChannelHandler,
        clientApp: ClientApp?,
        fallbackHost: String
    ) {
        precondition(channel.eventLoop.inEventLoop)
        let serverName: String?
        let protocols: [String]
        switch outcome {
        case .complete(let offered, let name):
            protocols = offered
            serverName = name
        case .needMore, .notAClientHello:
            protocols = []
            serverName = nil
        }

        let certificateHost: String
        if let serverName, !serverName.isEmpty {
            certificateHost = serverName
        } else {
            certificateHost = fallbackHost
        }

        let rule = binding.rule
        guard configuration.http2DecodingEnabled, rule.usesTLS, protocols.contains("h2") else {
            startInletTLS(
                channel: channel,
                sniffer: sniffer,
                frontend: frontend,
                ruleName: rule.displayName,
                certificateHost: certificateHost,
                advertiseHTTP2: false
            )
            return
        }

        startInletHTTP2DecodeRelay(
            channel: channel,
            sniffer: sniffer,
            binding: binding,
            frontend: frontend,
            clientApp: clientApp,
            certificateHost: certificateHost
        )
    }

    /// Build the MITM context off the event loop, then install the HTTP/1.1 inlet
    /// pipeline with it. Used both for clients that never offered h2 and for an h2
    /// client whose origin fell back to HTTP/1.1.
    private func startInletTLS(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        frontend: ChannelHandler,
        ruleName: String,
        certificateHost: String,
        advertiseHTTP2: Bool
    ) {
        Task {
            do {
                let context = try await self.mitmContext(
                    forHost: certificateHost,
                    advertiseHTTP2: advertiseHTTP2
                )
                channel.eventLoop.execute {
                    self.installInletTLS(
                        channel: channel,
                        context: context,
                        sniffer: sniffer,
                        frontend: frontend,
                        ruleName: ruleName
                    )
                }
            } catch {
                self.emit(.diagnostic("reverse proxy TLS setup failed [\(ruleName)]: \(error)"))
                channel.close(promise: nil)
            }
        }
    }

    /// Probe the entry's upstream for h2 and, when it answers h2, install the same
    /// decode stack an intercepted tunnel uses.
    ///
    /// The probe is the origin leg: it is dialled once with `offerHTTP2`, its ALPN
    /// answer is mirrored onto the client leg, and the frames the client sends cross
    /// the middle through `HTTP2FrameRelay` into `HTTP2StreamCapture`.
    private func startInletHTTP2DecodeRelay(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        binding: InletBinding,
        frontend: ChannelHandler,
        clientApp: ClientApp?,
        certificateHost: String
    ) {
        let rule = binding.rule
        let target = (host: rule.upstreamHost, port: rule.upstreamPort)
        let connectionID = nextHTTP2ConnectionID()
        let upstreamAuthority = ResolvedTarget(
            scheme: rule.upstreamScheme,
            host: rule.upstreamHost,
            port: rule.upstreamPort,
            path: "",
            isIntercepted: true
        ).hostHeader
        let transform: ((HTTP2Frame) -> HTTP2Frame)? = rule.keepsClientHost ? nil : { frame in
            guard case .headers(var payload) = frame.payload,
                  payload.headers.contains(name: ":method"),
                  payload.headers.contains(name: ":authority")
            else { return frame }
            // Rebuild in place: `replaceOrAdd` appends, which would move the
            // pseudo-header behind the regular fields and break the h2 framing.
            var headers = HPACKHeaders()
            headers.reserveCapacity(payload.headers.count)
            for header in payload.headers {
                let value = header.name.lowercased() == ":authority" ? upstreamAuthority : header.value
                headers.add(name: header.name, value: value, indexing: header.indexable)
            }
            payload.headers = headers
            return HTTP2Frame(streamID: frame.streamID, payload: .headers(payload))
        }
        let capture = makeHTTP2StreamCapture(
            target: target,
            clientApp: clientApp,
            clientAddress: HTTPForwardHandler.clientAddress(channel),
            connectionID: connectionID,
            inletSource: "\(rule.displayName) → \(rule.upstreamDescription)",
            inletClientIdentity: binding.clientIdentity?.displayName,
            clientFrameTransform: transform
        )
        let originTap = HTTP2FrameRelay(
            onFrame: { [capture] frame in capture.observeOriginFrame(frame) },
            shouldRelay: { [capture] frame in capture.shouldRelayOriginFrame(frame) },
            onEnded: { [capture] in capture.connectionEnded("h2 connection closed before every stream completed") },
            onError: { [capture] error in capture.connectionEnded("h2 connection error: \(error)") }
        )

        probeUpstreamALPN(target: target, clientIdentity: binding.clientIdentity) { upstream in
            upstream.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: HandlerName.http2)
                .flatMap { upstream.pipeline.addHandler(HTTP2WindowReplenisher(), name: HandlerName.http2Windows) }
                .flatMap { upstream.pipeline.addHandler(originTap, name: HandlerName.relay) }
                .flatMap {
                    capture.bindOriginWriter(channel: upstream)
                    return upstream.eventLoop.makeSucceededVoidFuture()
                }
        }.flatMap { probe, negotiated -> EventLoopFuture<Void> in
            guard let probe, negotiated == "h2" else {
                if let probe {
                    probe.close(promise: nil)
                }
                self.startInletTLS(
                    channel: channel,
                    sniffer: sniffer,
                    frontend: frontend,
                    ruleName: rule.displayName,
                    certificateHost: certificateHost,
                    advertiseHTTP2: false
                )
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            return self.wireInletHTTP2DecodeRelay(
                channel: channel,
                sniffer: sniffer,
                probe: probe,
                originTap: originTap,
                capture: capture,
                certificateHost: certificateHost
            )
        }.whenFailure { error in
            self.emit(.diagnostic("reverse proxy TLS setup failed [\(rule.displayName)]: \(error)"))
            channel.close(promise: nil)
        }
    }

    /// Install the MITM TLS handler advertising h2 and wire the inlet's decode stack.
    private func wireInletHTTP2DecodeRelay(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        probe: Channel,
        originTap: HTTP2FrameRelay,
        capture: HTTP2StreamCapture,
        certificateHost: String
    ) -> EventLoopFuture<Void> {
        let h2Context: EventLoopFuture<NIOSSLContext> = {
            let promise = channel.eventLoop.makePromise(of: NIOSSLContext.self)
            Task {
                do {
                    promise.succeed(try await self.mitmContext(forHost: certificateHost, advertiseHTTP2: true))
                } catch {
                    promise.fail(error)
                }
            }
            return promise.futureResult
        }()

        return h2Context.flatMap { context -> EventLoopFuture<Void> in
            let clientTap = HTTP2FrameRelay(
                onFrame: { [capture] frame in capture.observeClientFrame(frame) },
                shouldRelay: { [capture] frame in capture.shouldRelayClientFrame(frame) },
                transform: { [capture] frame in capture.frameForOrigin(frame) },
                onEnded: { [capture] in capture.connectionEnded("h2 connection closed before every stream completed") },
                onError: { [capture] error in capture.connectionEnded("h2 connection error: \(error)") }
            )
            // A client that offered h2 but negotiated anything else would push
            // HTTP/1.1 into an h2-only connection, so it is closed rather than relayed.
            let clientObserver = ALPNObserver { [weak self, weak channel] result in
                guard case .success(let negotiated) = result, negotiated != "h2" else { return }
                self?.emit(.diagnostic(
                    "client negotiated \(negotiated ?? "nothing") on an h2-advertised connection [\(certificateHost)]; closing"
                ))
                channel?.close(promise: nil)
            }

            return self.resumeTunnel(
                channel: channel,
                sniffer: sniffer,
                sslContext: context,
                host: certificateHost
            ) { clientChannel, sslHandler in
                self.installHTTP2DecodeStack(
                    clientChannel: clientChannel,
                    sslHandler: sslHandler,
                    clientObserver: clientObserver,
                    clientTap: clientTap,
                    originTap: originTap,
                    capture: capture,
                    probe: probe,
                    removingFrontend: false
                )
            }
        }
    }

    /// Hand a client channel over to an intercepted tunnel.
    ///
    /// `frontend` is where the decrypted HTTP is delivered and must already be installed.
    /// Whatever plaintext front end was there — the HTTP codecs, or the SOCKS5 handshake
    /// handler — is removed first, so `CONNECT` and SOCKS5 share one sequence and cannot
    /// drift apart.
    /// Returns the reconfiguration, so a caller holding bytes that must reach the new
    /// pipeline can wait for it rather than race it.
    ///
    /// `replay` is asked for its bytes where they are fired, not when the call is made. A
    /// hand-off waits on a certificate, and a caller that is still installed keeps buffering
    /// throughout that wait; reading the buffer at the switch carries the whole prefix
    /// instead of the part that happened to be there when the wait began.
    ///
    /// Before the client handshake is answered, the tunnel bytes are held in a
    /// `ClientHelloSniffer` so the client's ALPN offer can be read (#80): the MITM side
    /// advertises only what the origin can actually speak, which keeps an h2-capable
    /// client's silent HTTP/1.1 fallback on h1-only origins — the Phase 0 baseline —
    /// while letting h2 through when both ends can speak it.
    @discardableResult
    func beginInterceptedTunnel(
        channel: Channel,
        sslContext: NIOSSLContext,
        frontend: ChannelHandler,
        replay: @escaping () -> ByteBuffer? = { nil },
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        let pipeline = channel.pipeline
        // Closures capture the sniffer only through the parameter it passes itself, so
        // the handler never retains the pipeline that holds it.
        let sniffer = ClientHelloSniffer { [weak self, weak channel] sniffer, outcome in
            guard let self, let channel else { return }
            self.decideTunnelProtocol(
                channel: channel,
                sniffer: sniffer,
                outcome: outcome,
                baseContext: sslContext,
                frontend: frontend,
                target: target,
                clientApp: clientApp
            )
        }

        let chain = removePlaintextFrontEnd(from: channel)
            .flatMap { pipeline.addHandler(sniffer, name: HandlerName.clientHello, position: .first) }
            .flatMap { Self.replay(replay(), into: channel) }
            .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("failed to start TLS on client connection [\(target.host)]: \(error)"))
                channel.close(promise: nil)
            }
        }
        return chain
    }

    /// Choose what the client leg speaks, from its offer and what the origin can match.
    ///
    /// The two negotiations are serialized through the sniffed ClientHello, so no
    /// combination can end up with the legs disagreeing: a client that never offered h2
    /// keeps the pre-ALPN pipeline untouched, and one that did is answered with exactly
    /// what the origin negotiated.
    private func decideTunnelProtocol(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        outcome: ClientHello.InspectResult,
        baseContext: NIOSSLContext,
        frontend: ChannelHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) {
        precondition(channel.eventLoop.inEventLoop)
        guard case .complete(let protocols, _) = outcome, protocols.contains("h2") else {
            // The client never offered h2 (or the hello was not recognizable as one).
            // Advertise nothing — byte-for-byte the handshake that existed before this
            // change — and let the HTTP/1.1 pipeline run as always.
            resumeTunnel(channel: channel, sniffer: sniffer, sslContext: baseContext, host: target.host) { clientChannel, _ in
                Self.installClientHTTPCodecs(clientChannel, frontend: frontend)
            }
            return
        }

        // The client can speak h2. Whether the MITM offers it depends on the origin:
        // dial the upstream once, negotiate ALPN, and mirror the answer.
        startHTTP2Tunnel(
            channel: channel,
            sniffer: sniffer,
            baseContext: baseContext,
            frontend: frontend,
            target: target,
            clientApp: clientApp
        ).whenFailure { error in
            self.emit(.diagnostic("failed to start TLS on client connection [\(target.host)]: \(error)"))
            channel.close(promise: nil)
        }
    }

    /// Install the TLS handler with the negotiated advertisement and resume the tunnel.
    ///
    /// Shared tail for every negotiation outcome: reads are paused, the TLS handler goes
    /// in at the head, the buffered ClientHello is replayed into it byte-exact, the
    /// sniffer comes out, and `postTLS` installs whatever decrypts or relays what follows
    /// (it receives the installed SSL handler so its position can be referenced).
    private func resumeTunnel(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        sslContext: NIOSSLContext,
        host: String,
        postTLS: @escaping (Channel, ChannelHandler) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Void> {
        let pipeline = channel.pipeline
        let sslHandler = NIOSSLServerHandler(context: sslContext)
        let chain = channel.setOption(ChannelOptions.autoRead, value: false)
            .flatMap { pipeline.addHandler(sslHandler, name: HandlerName.mitmSSL, position: .first) }
            .flatMap { Self.replay(sniffer.takeBuffered(), into: channel) }
            .flatMap { pipeline.removeHandler(sniffer) }
            .flatMap { postTLS(channel, sslHandler) }
            .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("failed to start TLS on client connection [\(host)]: \(error)"))
                channel.close(promise: nil)
            }
        }
        return chain
    }

    /// The codecs that parse decrypted HTTP/1.1 in front of the tunnel's frontend.
    private static func installClientHTTPCodecs(
        _ channel: Channel,
        frontend: ChannelHandler
    ) -> EventLoopFuture<Void> {
        let pipeline = channel.pipeline
        return pipeline.addHandler(HTTPResponseEncoder(), name: HandlerName.mitmEncoder, position: .before(frontend))
            .flatMap { pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder()), name: HandlerName.mitmDecoder, position: .before(frontend)) }
    }

    /// Dial the origin once, negotiating ALPN, purely to learn what it can speak.
    ///
    /// `appending` installs the handlers that will carry the tunnel's traffic if the
    /// origin speaks h2 — byte relays, or the decode stack when h2 decoding is on (#82) —
    /// before the handshake so nothing the origin sends after completing it, its first
    /// `SETTINGS` typically, is dropped. The ALPN observer goes in directly after the
    /// SSL handler so the handshake event reaches it regardless of what the appended
    /// stack forwards. The returned channel is live and — when h2 was negotiated —
    /// already usable as the tunnel's upstream. A `nil` probe means the dial taught
    /// nothing usable: either the connection never happened or its TLS failed (a failed
    /// handshake closes its own channel), and the caller falls back to the pre-ALPN
    /// advertisement.
    private func probeUpstreamALPN(
        target: (host: String, port: Int),
        clientIdentity: UpstreamClientIdentity? = nil,
        appending: @escaping (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<(probe: Channel?, negotiated: String?)> {
        let negotiated = group.next().makePromise(of: String?.self)
        let observer = ALPNObserver { negotiated.completeWith($0) }
        return connectUpstream(
            host: target.host,
            port: target.port,
            useTLS: true,
            serverHostname: target.host,
            offerHTTP2: true,
            clientIdentity: clientIdentity
        ) { upstream in
            upstream.pipeline.addHandler(observer, name: HandlerName.alpnObserve)
                .flatMap { appending(upstream) }
        }
        .flatMap { upstream -> EventLoopFuture<(probe: Channel?, negotiated: String?)> in
            negotiated.futureResult.map { (upstream, $0) }
        }
        .recover { _ in (probe: nil, negotiated: nil) }
    }

    /// Continue an intercepted tunnel whose client offered h2.
    ///
    /// The origin is dialed once to learn whether it speaks h2; when it does, the client
    /// leg advertises h2 so the client picks it, and the exchange crosses the middle
    /// either as verbatim bytes (decoding off) or as frames observed per stream
    /// (decoding on, #82). When the origin does not speak h2, the client is answered
    /// with the pre-ALPN advertisement and falls back to HTTP/1.1 exactly as it did
    /// before this change — a failed probe falls through the same way and lets the
    /// request-time dial report the real error, as it always has.
    ///
    /// Without frame decoding the exchange is captured only as a connection-level flow
    /// tagged `HTTP/2`, with its bodies opaque. The flow uses the RFC 7540 §3.5
    /// connection preface (`PRI * HTTP/2.0`) as its head: it is the one honest thing the
    /// proxy can name about an unparsed h2 connection.
    private func startHTTP2Tunnel(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        baseContext: NIOSSLContext,
        frontend: ChannelHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        if configuration.http2DecodingEnabled {
            return startHTTP2DecodeRelay(
                channel: channel,
                sniffer: sniffer,
                baseContext: baseContext,
                frontend: frontend,
                target: target,
                clientApp: clientApp
            )
        }
        return startHTTP2BytePassThrough(
            channel: channel,
            sniffer: sniffer,
            baseContext: baseContext,
            frontend: frontend,
            target: target,
            clientApp: clientApp
        )
    }

    private func startHTTP2BytePassThrough(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        baseContext: NIOSSLContext,
        frontend: ChannelHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        let upstreamRelay = TunnelRelayHandler()
        return probeUpstreamALPN(target: target) { upstream in
            upstream.pipeline.addHandler(upstreamRelay, name: HandlerName.relay)
        }.flatMap { probe, negotiated -> EventLoopFuture<Void> in
            guard let probe, negotiated == "h2" else {
                return self.fallbackToHTTP1(
                    channel: channel,
                    sniffer: sniffer,
                    probe: probe,
                    baseContext: baseContext,
                    frontend: frontend,
                    target: target
                )
            }
            return self.wireHTTP2BytePassThrough(
                channel: channel,
                sniffer: sniffer,
                probe: probe,
                upstreamRelay: upstreamRelay,
                target: target,
                clientApp: clientApp
            )
        }
    }

    /// The decode relay (#82): `NIOHTTP2Handler` on each leg observes its peer's
    /// protocol state, and the relays in between carry stream frames while feeding the
    /// capture through their observation hooks.
    private func startHTTP2DecodeRelay(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        baseContext: NIOSSLContext,
        frontend: ChannelHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        // Numbered before the origin probe: a tunnel whose origin falls back to h1 never
        // emits a flow and so wastes the number, but the capture cannot be built without
        // an identifier to tag the flows it will emit.
        let connectionID = nextHTTP2ConnectionID()
        let capture = makeHTTP2StreamCapture(
            target: target,
            clientApp: clientApp,
            clientAddress: HTTPForwardHandler.clientAddress(channel),
            connectionID: connectionID
        )
        let originTap = HTTP2FrameRelay(
            onFrame: { [capture] frame in capture.observeOriginFrame(frame) },
            shouldRelay: { [capture] frame in capture.shouldRelayOriginFrame(frame) },
            onEnded: { [capture] in capture.connectionEnded("h2 connection closed before every stream completed") },
            onError: { [capture] error in capture.connectionEnded("h2 connection error: \(error)") }
        )
        return probeUpstreamALPN(target: target) { upstream in
            upstream.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: HandlerName.http2)
                .flatMap { upstream.pipeline.addHandler(HTTP2WindowReplenisher(), name: HandlerName.http2Windows) }
                .flatMap { upstream.pipeline.addHandler(originTap, name: HandlerName.relay) }
                .flatMap {
                    // Bound before reads resume on the client leg, and an origin cannot
                    // push before some client request exists, so every PUSH_PROMISE
                    // arrives after the writer that refuses it is in place.
                    capture.bindOriginWriter(channel: upstream)
                    return upstream.eventLoop.makeSucceededVoidFuture()
                }
        }.flatMap { probe, negotiated -> EventLoopFuture<Void> in
            guard let probe, negotiated == "h2" else {
                return self.fallbackToHTTP1(
                    channel: channel,
                    sniffer: sniffer,
                    probe: probe,
                    baseContext: baseContext,
                    frontend: frontend,
                    target: target
                )
            }
            return self.wireHTTP2DecodeRelay(
                channel: channel,
                sniffer: sniffer,
                probe: probe,
                originTap: originTap,
                capture: capture,
                target: target
            )
        }
    }

    /// The h1 fallback shared by both relay modes: discard the probe, answer the client
    /// with the pre-ALPN advertisement, and run the HTTP/1.1 pipeline as always.
    private func fallbackToHTTP1(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        probe: Channel?,
        baseContext: NIOSSLContext,
        frontend: ChannelHandler,
        target: (host: String, port: Int)
    ) -> EventLoopFuture<Void> {
        // The origin cannot (or would not) speak h2, so the client is answered with the
        // pre-ALPN advertisement and falls back to HTTP/1.1 exactly as it did before
        // this change. A probe that taught nothing durable is discarded; a failed probe
        // falls through the same way and lets the request-time dial report the real
        // error, as it always has.
        if let probe {
            probe.close(promise: nil)
        }
        return resumeTunnel(channel: channel, sniffer: sniffer, sslContext: baseContext, host: target.host) { clientChannel, _ in
            Self.installClientHTTPCodecs(clientChannel, frontend: frontend)
        }
    }

    /// Wire the h2 pass-through now that both ends have negotiated h2.
    /// Wire the byte pass-through: the two decrypted legs are piped verbatim, the
    /// exchange captured only as a connection-level flow.
    private func wireHTTP2BytePassThrough(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        probe: Channel,
        upstreamRelay: TunnelRelayHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        // Numbered here rather than at the probe: the pass-through flow only exists once
        // both legs committed to h2, and a tunnel that fell back to h1 must not consume
        // a number h2 flows could have carried.
        let connectionID = self.nextHTTP2ConnectionID()
        let h2Context: EventLoopFuture<NIOSSLContext> = {
            let promise = channel.eventLoop.makePromise(of: NIOSSLContext.self)
            Task {
                do {
                    promise.succeed(try await self.mitmContext(forHost: target.host, advertiseHTTP2: true))
                } catch {
                    promise.fail(error)
                }
            }
            return promise.futureResult
        }()

        return h2Context.flatMap { context -> EventLoopFuture<Void> in
            var timing = FlowTiming()
            timing.requestSent = Date()
            let recorder = FlowRecorder(
                flow: Flow(
                    request: HTTPRequest(
                        method: "PRI",
                        scheme: "https",
                        host: target.host,
                        port: target.port,
                        path: "*",
                        httpVersion: "HTTP/2"
                    ),
                    timing: timing,
                    isIntercepted: true,
                    clientApp: clientApp,
                    clientAddress: HTTPForwardHandler.clientAddress(channel),
                    connectionID: connectionID
                ),
                configuration: self.configuration,
                onEmit: { flow in self.emitFlow(flow) }
            )

            let clientRelay = TunnelRelayHandler()
            clientRelay.onClosed = { recorder.complete() }
            let tunnelRequest = HTTPRequest(
                method: "PRI",
                scheme: "https",
                host: target.host,
                port: target.port,
                path: "*",
                httpVersion: "HTTP/2"
            )
            self.applyTunnelBreakpointIfNeeded(
                request: tunnelRequest,
                client: channel,
                upstreamFuture: channel.eventLoop.makeSucceededFuture(probe),
                clientRelay: clientRelay,
                upstreamRelay: upstreamRelay,
                recorder: recorder
            )
            // The observer sits between the SSL handler and the relay only until the
            // handshake reports back. A client that offered h2 but negotiated anything
            // else would push HTTP/1.1 into an h2-only connection, so it is closed
            // rather than relayed.
            let clientObserver = ALPNObserver { [weak self, weak channel] result in
                guard case .success(let negotiated) = result, negotiated != "h2" else { return }
                self?.emit(.diagnostic(
                    "client negotiated \(negotiated ?? "nothing") on an h2-advertised connection [\(target.host)]; closing"
                ))
                channel?.close(promise: nil)
            }

            return self.resumeTunnel(channel: channel, sniffer: sniffer, sslContext: context, host: target.host) { clientChannel, sslHandler in
                let pipeline = clientChannel.pipeline
                return pipeline.removeHandler(name: HandlerName.frontend)
                    .flatMap { pipeline.addHandler(clientRelay, name: HandlerName.relay, position: .after(sslHandler)) }
                    .flatMap {
                        clientRelay.peer = probe
                        upstreamRelay.peer = clientChannel
                        return pipeline.addHandler(clientObserver, name: HandlerName.alpnObserve, position: .before(clientRelay))
                    }
            }
        }
    }

    /// Wire the decode relay (#82): `NIOHTTP2Handler` sits directly behind the MITM
    /// TLS on the client leg and behind the upstream TLS on the origin leg, each owning
    /// its connection's preface, SETTINGS, and HPACK tables; the relays in between
    /// carry stream frames and feed the capture.
    private func wireHTTP2DecodeRelay(
        channel: Channel,
        sniffer: ClientHelloSniffer,
        probe: Channel,
        originTap: HTTP2FrameRelay,
        capture: HTTP2StreamCapture,
        target: (host: String, port: Int)
    ) -> EventLoopFuture<Void> {
        let h2Context: EventLoopFuture<NIOSSLContext> = {
            let promise = channel.eventLoop.makePromise(of: NIOSSLContext.self)
            Task {
                do {
                    promise.succeed(try await self.mitmContext(forHost: target.host, advertiseHTTP2: true))
                } catch {
                    promise.fail(error)
                }
            }
            return promise.futureResult
        }()

        return h2Context.flatMap { context -> EventLoopFuture<Void> in
            let clientTap = HTTP2FrameRelay(
                onFrame: { [capture] frame in capture.observeClientFrame(frame) },
                shouldRelay: { [capture] frame in capture.shouldRelayClientFrame(frame) },
                onEnded: { [capture] in capture.connectionEnded("h2 connection closed before every stream completed") },
                onError: { [capture] error in capture.connectionEnded("h2 connection error: \(error)") }
            )
            // The observer sits between the SSL handler and the decode stack only until
            // the handshake reports back. A client that offered h2 but negotiated
            // anything else would push HTTP/1.1 into an h2-only connection, so it is
            // closed rather than relayed.
            let clientObserver = ALPNObserver { [weak self, weak channel] result in
                guard case .success(let negotiated) = result, negotiated != "h2" else { return }
                self?.emit(.diagnostic(
                    "client negotiated \(negotiated ?? "nothing") on an h2-advertised connection [\(target.host)]; closing"
                ))
                channel?.close(promise: nil)
            }

            return self.resumeTunnel(channel: channel, sniffer: sniffer, sslContext: context, host: target.host) { clientChannel, sslHandler in
                self.installHTTP2DecodeStack(
                    clientChannel: clientChannel,
                    sslHandler: sslHandler,
                    clientObserver: clientObserver,
                    clientTap: clientTap,
                    originTap: originTap,
                    capture: capture,
                    probe: probe,
                    removingFrontend: true
                )
            }
        }
    }

    /// Build the capture shared by every decoded h2 connection.
    private func makeHTTP2StreamCapture(
        target: (host: String, port: Int),
        clientApp: ClientApp?,
        clientAddress: String?,
        connectionID: Int?,
        isIntercepted: Bool = true,
        inletSource: String? = nil,
        inletClientIdentity: String? = nil,
        clientFrameTransform: ((HTTP2Frame) -> HTTP2Frame)? = nil
    ) -> HTTP2StreamCapture {
        HTTP2StreamCapture(
            target: target,
            configuration: configuration,
            clientApp: clientApp,
            clientAddress: clientAddress,
            connectionID: connectionID,
            isIntercepted: isIntercepted,
            inletSource: inletSource,
            inletClientIdentity: inletClientIdentity,
            clientFrameTransform: clientFrameTransform,
            resolution: { [weak self] request in
                guard let self else { return nil }
                return self.resolution(for: request)
            },
            throttle: { [weak self] request in
                guard let self else { return nil }
                return self.throttleResolution(for: request)
            },
            scriptRequest: { [weak self] request in self?.scriptRequest(request) },
            scriptResponse: { [weak self] rule, request, response in
                self?.scriptResponse(rule: rule, request: request, response: response) ?? response
            },
            breakpointMatch: { [weak self] request in self?.breakpointMatch(for: request) },
            breakpoints: breakpoints,
            dialUpstream: Self.remapDialer(engine: self),
            onDiagnostic: { [weak self] message in self?.emit(.diagnostic(message)) },
            onEmit: { [weak self] flow in self?.emitFlow(flow) }
        )
    }

    /// Install the server-side h2 stack behind the MITM TLS handler and wire both
    /// relays to their peers.
    ///
    /// Inbound order is h2 → replenisher → tap: the replenisher answers this leg's own
    /// receive windows, and its `WINDOW_UPDATE` writes ride back through the h2 handler
    /// below it. A tunnel replaces the HTTP/1.1 front end; a Reverse Proxy inlet never
    /// installed one.
    private func installHTTP2DecodeStack(
        clientChannel: Channel,
        sslHandler: ChannelHandler,
        clientObserver: ALPNObserver,
        clientTap: HTTP2FrameRelay,
        originTap: HTTP2FrameRelay,
        capture: HTTP2StreamCapture,
        probe: Channel,
        removingFrontend: Bool
    ) -> EventLoopFuture<Void> {
        let pipeline = clientChannel.pipeline
        let h2Handler = NIOHTTP2Handler(mode: .server)
        let replenisher = HTTP2WindowReplenisher()
        let removal = removingFrontend
            ? pipeline.removeHandler(name: HandlerName.frontend)
            : clientChannel.eventLoop.makeSucceededVoidFuture()
        return removal
            .flatMap { pipeline.addHandler(clientObserver, name: HandlerName.alpnObserve, position: .after(sslHandler)) }
            .flatMap { pipeline.addHandler(h2Handler, name: HandlerName.http2, position: .after(clientObserver)) }
            .flatMap { pipeline.addHandler(replenisher, name: HandlerName.http2Windows, position: .after(h2Handler)) }
            .flatMap { pipeline.addHandler(clientTap, name: HandlerName.relay, position: .after(replenisher)) }
            .flatMap {
                // The writer binds before reads resume, so no request HEADERS can
                // arrive ahead of it and a Map Local match is always servable.
                capture.bindClientWriter(channel: clientChannel)
                clientTap.peer = probe
                originTap.peer = clientChannel
                return clientChannel.eventLoop.makeSucceededVoidFuture()
            }
    }

    /// Hand bytes that were read to classify a connection back to the pipeline.
    ///
    /// This must happen **before** reading resumes. Enabling `autoRead` and issuing a read
    /// happens further along the same chain, so replaying afterwards lets the socket deliver
    /// the rest of the ClientHello first — the head would then reach the TLS stack after the
    /// tail, and a handshake built on a reordered stream is correctly rejected. A client on
    /// this machine usually writes the whole hello in one go and hides the race; a tunnel
    /// relaying an emulator's TCP segments does not, which is where this showed up.
    private static func replay(_ buffer: ByteBuffer?, into channel: Channel) -> EventLoopFuture<Void> {
        if let buffer, buffer.readableBytes > 0 {
            channel.pipeline.fireChannelRead(NIOAny(buffer))
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    /// Take the plaintext front end out of the pipeline before a tunnel replaces it.
    ///
    /// Each removal is awaited rather than assumed. NIO only removes a handler that opts in,
    /// and refuses the rest outright, so a handler left behind would silently swallow every
    /// decrypted byte of the new tunnel.
    private func removePlaintextFrontEnd(from channel: Channel) -> EventLoopFuture<Void> {
        removeHandlers([HandlerName.decoder, HandlerName.encoder, HandlerName.socks], from: channel)
    }

    /// Remove any of `names` that are present, on the channel's event loop.
    ///
    /// `syncOperations` is only valid on the owning loop, and a WebSocket switch touches
    /// two channels that may sit on different loops, so the whole sequence is hopped
    /// onto each channel through `flatSubmit`.
    private func removeHandlers(_ names: [String], from channel: Channel) -> EventLoopFuture<Void> {
        channel.eventLoop.flatSubmit {
            let pipeline = channel.pipeline
            return names.reduce(channel.eventLoop.makeSucceededVoidFuture()) { chain, name in
                guard (try? pipeline.syncOperations.context(name: name)) != nil else { return chain }
                return chain.flatMap { pipeline.removeHandler(name: name) }
            }
        }
    }

    /// Relay the tunnel without decrypting it, for hosts excluded from SSL Proxying and
    /// SOCKS5 targets that did not announce TLS.
    ///
    /// With h2 decoding on, the tunnel is classified first (#99): the client's first
    /// bytes decide between the h2c decode path and the plain relay, per connection,
    /// exactly as the direct listener sniffs for its preface (#98). With decoding off
    /// the relay runs verbatim, as it always has.
    @discardableResult
    func beginOpaqueTunnel(
        channel: Channel,
        target: (host: String, port: Int),
        replay: @escaping () -> ByteBuffer? = { nil },
        clientApp: ClientApp? = nil
    ) -> EventLoopFuture<Void> {
        guard configuration.http2DecodingEnabled else {
            return beginVerbatimOpaqueTunnel(channel: channel, target: target, replay: replay)
        }
        return beginSniffedOpaqueTunnel(channel: channel, target: target, replay: replay, clientApp: clientApp)
    }

    /// The opaque relay as it has always run: both ends piped verbatim, nothing captured.
    private func beginVerbatimOpaqueTunnel(
        channel: Channel,
        target: (host: String, port: Int),
        replay: @escaping () -> ByteBuffer?
    ) -> EventLoopFuture<Void> {
        let pipeline = channel.pipeline
        let clientRelay = TunnelRelayHandler()
        let upstreamRelay = TunnelRelayHandler()

        // Connect first and wire both ends before reading from the client, so the very
        // first TLS bytes are never dropped for want of a peer.
        let dial = removePlaintextFrontEnd(from: channel)
            .flatMap { _ in
                self.connectUpstream(host: target.host, port: target.port, useTLS: false, serverHostname: target.host) { upstream in
                    upstream.pipeline.addHandler(upstreamRelay, name: HandlerName.relay)
                }
            }

        let tunnelRequest = HTTPRequest(
            method: "CONNECT",
            scheme: target.port == 443 ? "https" : "http",
            host: target.host,
            port: target.port,
            path: "/"
        )
        applyTunnelBreakpointIfNeeded(
            request: tunnelRequest,
            client: channel,
            upstreamFuture: dial,
            clientRelay: clientRelay,
            upstreamRelay: upstreamRelay,
            recorder: nil
        )

        let chain = dial
            .flatMap { upstream -> EventLoopFuture<Void> in
                clientRelay.peer = upstream
                upstreamRelay.peer = channel
                return pipeline.addHandler(clientRelay, name: HandlerName.relay, position: .first)
                    .flatMap { Self.replay(replay(), into: channel) }
                    .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }
            }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("opaque tunnel to \(target.host):\(target.port) failed: \(error)"))
                channel.close(promise: nil)
            }
        }
        return chain
    }

    /// The classified opaque tunnel (#99): the client's first bytes decide between the
    /// h2c decode path and the plain relay.
    ///
    /// The client side is wired — and reads resumed — before the origin's bytes can
    /// matter, and the dial runs concurrently with the classification: a prior-knowledge
    /// preface is recognized the moment it arrives, while the dial is still in flight,
    /// so the decision is settled long before an origin that speaks on accept could
    /// send a byte. A client held silent until after the dial — reads pause during
    /// tunnel setup — would otherwise lose that race routinely. A tunnel whose protocol
    /// never gets decided (a client that waits for the origin to speak) keeps working
    /// exactly as the verbatim relay always did.
    ///
    /// What holds the middle together are the two holders: the origin's relay is wired
    /// without a peer, so its bytes are held rather than pushed at a client leg that
    /// may be about to become an h2 endpoint whose handler must not miss a byte, and
    /// the client's bytes are held by the preface sniffer rather than pushed at an
    /// origin that may be about to become one. The holds resolve within the client's
    /// first 24 bytes or the first divergence from the preface; an origin that speaks
    /// while the client has sent nothing settles the tunnel as a plain relay
    /// (`fallbackIfNoClientBytes`), because a prior-knowledge h2c client must send the
    /// preface as its first application bytes — and by the time the origin can speak,
    /// the client has had the whole dial to send it.
    private func beginSniffedOpaqueTunnel(
        channel: Channel,
        target: (host: String, port: Int),
        replay: @escaping () -> ByteBuffer?,
        clientApp: ClientApp?
    ) -> EventLoopFuture<Void> {
        let pipeline = channel.pipeline
        let clientRelay = TunnelRelayHandler()
        let upstreamRelay = TunnelRelayHandler()

        // Dialed before the client stack goes in, so its future exists for a decision
        // that fires while the entry bytes are replayed — SOCKS5 hands its whole buffer
        // over at the switch. The dial cannot complete ahead of the install: connecting
        // takes at least a writability event, the pipeline work below takes none.
        let dial = connectUpstream(
            host: target.host,
            port: target.port,
            useTLS: false,
            serverHostname: target.host
        ) { upstream in
            upstream.pipeline.addHandler(upstreamRelay, name: HandlerName.relay)
        }
        dial.whenSuccess { clientRelay.peer = $0 }
        dial.whenFailure { [weak self] error in
            self?.emit(.diagnostic("opaque tunnel to \(target.host):\(target.port) failed: \(error)"))
            channel.close(promise: nil)
        }

        let sniffer = H2PriorKnowledgeSniffer(
            onHTTP2: { [weak self] sniffer in
                dial.whenSuccess { upstream in
                    self?.startH2CTunnelDecode(
                        client: channel,
                        upstream: upstream,
                        sniffer: sniffer,
                        clientRelay: clientRelay,
                        upstreamRelay: upstreamRelay,
                        target: target,
                        clientApp: clientApp
                    )
                }
            },
            onFallback: { [weak self] in
                let tunnelRequest = HTTPRequest(
                    method: "CONNECT",
                    scheme: target.port == 443 ? "https" : "http",
                    host: target.host,
                    port: target.port,
                    path: "/"
                )
                self?.applyTunnelBreakpointIfNeeded(
                    request: tunnelRequest,
                    client: channel,
                    upstreamFuture: dial,
                    clientRelay: clientRelay,
                    upstreamRelay: upstreamRelay,
                    recorder: nil
                )
                upstreamRelay.peer = channel
            }
        )
        // An origin that speaks while the client has sent nothing cannot be talking to
        // a prior-knowledge h2c client: settle the tunnel as a plain relay instead of
        // holding the origin's bytes until a client byte that will only ever come after
        // them.
        upstreamRelay.onPendingStart = { [weak self] in
            self?.releaseUndecidedTunnel(
                client: channel,
                target: target,
                dial: dial,
                sniffer: sniffer,
                clientRelay: clientRelay,
                upstreamRelay: upstreamRelay
            )
        }

        let chain = removePlaintextFrontEnd(from: channel)
            .flatMap { _ -> EventLoopFuture<Void> in
                pipeline.addHandler(clientRelay, name: HandlerName.relay, position: .first)
                    .flatMap { pipeline.addHandler(sniffer, name: HandlerName.h2Preface, position: .first) }
                    .flatMap { Self.replay(replay(), into: channel) }
                    .flatMap { channel.setOption(ChannelOptions.autoRead, value: true) }
            }

        chain.whenComplete { result in
            switch result {
            case .success:
                channel.read()
            case .failure(let error):
                self.emit(.diagnostic("opaque tunnel to \(target.host):\(target.port) failed: \(error)"))
                channel.close(promise: nil)
            }
        }
        return chain
    }

    /// Release the origin side of a tunnel the origin spoke into first (#99).
    ///
    /// The sniffer owns the one-shot decision, so the settle runs on its event loop: a
    /// client byte arriving meanwhile is owned by exactly one path, whichever settles
    /// first. Only when this call is the one that settled it do the origin's held bytes
    /// go to the client; a sniffer that already decided is running the h2c decode,
    /// which drains the origin side itself.
    ///
    /// The settle is deliberately not immediate. A prior-knowledge h2c origin speaks
    /// first by protocol — its SETTINGS MUST be the opening frame — so "the origin
    /// spoke" alone says nothing about the client; only the client's silence does, and
    /// a busy client can sit a few milliseconds behind a fast origin without being any
    /// less prior-knowledge. A short grace gives such a client its chance to be
    /// captured; a banner-first protocol — the case the release exists for, where the
    /// client will not speak until the greeting arrives — pays that grace once, on a
    /// greeting that was going to wait out a network round trip anyway.
    private func releaseUndecidedTunnel(
        client: Channel,
        target: (host: String, port: Int),
        dial: EventLoopFuture<Channel>,
        sniffer: H2PriorKnowledgeSniffer,
        clientRelay: TunnelRelayHandler,
        upstreamRelay: TunnelRelayHandler
    ) {
        client.eventLoop.scheduleTask(
            in: .milliseconds(Int64(Self.originReleaseGraceMilliseconds))
        ) { [weak self] in
            if sniffer.fallbackIfNoClientBytes() {
                client.pipeline.removeHandler(sniffer, promise: nil)
                let tunnelRequest = HTTPRequest(
                    method: "CONNECT",
                    scheme: target.port == 443 ? "https" : "http",
                    host: target.host,
                    port: target.port,
                    path: "/"
                )
                self?.applyTunnelBreakpointIfNeeded(
                    request: tunnelRequest,
                    client: client,
                    upstreamFuture: dial,
                    clientRelay: clientRelay,
                    upstreamRelay: upstreamRelay,
                    recorder: nil
                )
                upstreamRelay.peer = client
            }
        }
    }

    /// Pause an opaque `TunnelRelayHandler` tunnel when a Breakpoint rule matches it.
    private func applyTunnelBreakpointIfNeeded(
        request: HTTPRequest,
        client: Channel,
        upstreamFuture: EventLoopFuture<Channel>,
        clientRelay: TunnelRelayHandler,
        upstreamRelay: TunnelRelayHandler,
        recorder: FlowRecorder?
    ) {
        guard let bpRule = breakpointMatch(for: request), bpRule.breakOnRequest else { return }
        recorder?.markBreakpointed(bpRule.displayName)
        clientRelay.pause()
        upstreamRelay.pause()
        let pauseID = breakpoints.pauseTunnel(
            flowID: recorder?.id,
            ruleName: bpRule.displayName,
            request: request
        ) { resolution in
            switch resolution {
            case .abort:
                recorder?.fail("Aborted at breakpoint")
                client.close(promise: nil)
                upstreamFuture.whenSuccess { $0.close(promise: nil) }
            default:
                clientRelay.resume()
                upstreamRelay.resume()
            }
        }
        client.closeFuture.whenComplete { [weak self] _ in
            self?.breakpoints.cancel(id: pauseID)
        }
        upstreamFuture.whenFailure { [weak self] _ in
            self?.breakpoints.cancel(id: pauseID)
        }
    }

    /// Build the h2c decode path for a tunnel whose client opened with the
    /// prior-knowledge preface (#99).
    ///
    /// Both legs become h2 endpoints over the cleartext tunnel — the proxy is the h2
    /// server the client speaks to and the h2 client the origin speaks to — which is
    /// the MITM decode relay's structure (#82) with no TLS on either leg, since none
    /// was ever there to unwrap. The bytes each side held while the decision was
    /// pending are replayed into the stack that now owns them, and the capture — tagged
    /// not intercepted, the one thing that separates these flows from the MITM leg's —
    /// observes both directions.
    private func startH2CTunnelDecode(
        client: Channel,
        upstream: Channel,
        sniffer: H2PriorKnowledgeSniffer,
        clientRelay: TunnelRelayHandler,
        upstreamRelay: TunnelRelayHandler,
        target: (host: String, port: Int),
        clientApp: ClientApp?
    ) {
        let connectionID = nextHTTP2ConnectionID()
        let capture = HTTP2StreamCapture(
            target: target,
            configuration: configuration,
            clientApp: clientApp,
            clientAddress: HTTPForwardHandler.clientAddress(client),
            connectionID: connectionID,
            isIntercepted: false,
            resolution: { [weak self] request in
                guard let self else { return nil }
                return self.resolution(for: request)
            },
            throttle: { [weak self] request in
                guard let self else { return nil }
                return self.throttleResolution(for: request)
            },
            scriptRequest: { [weak self] request in self?.scriptRequest(request) },
            scriptResponse: { [weak self] rule, request, response in
                self?.scriptResponse(rule: rule, request: request, response: response) ?? response
            },
            breakpointMatch: { [weak self] request in self?.breakpointMatch(for: request) },
            breakpoints: breakpoints,
            dialUpstream: Self.remapDialer(engine: self),
            onDiagnostic: { [weak self] message in self?.emit(.diagnostic(message)) },
            onEmit: { [weak self] flow in self?.emitFlow(flow) }
        )
        let originTap = HTTP2FrameRelay(
            onFrame: { [capture] frame in capture.observeOriginFrame(frame) },
            shouldRelay: { [capture] frame in capture.shouldRelayOriginFrame(frame) },
            onEnded: { [capture] in capture.connectionEnded("h2c tunnel closed before every stream completed") },
            onError: { [capture] error in capture.connectionEnded("h2c tunnel error: \(error)") }
        )
        let clientTap = HTTP2FrameRelay(
            onFrame: { [capture] frame in capture.observeClientFrame(frame) },
            shouldRelay: { [capture] frame in capture.shouldRelayClientFrame(frame) },
            onEnded: { [capture] in capture.connectionEnded("h2c tunnel closed before every stream completed") },
            onError: { [capture] error in capture.connectionEnded("h2c tunnel error: \(error)") }
        )

        emit(.diagnostic("h2c prior-knowledge detected on plaintext tunnel to \(target.host):\(target.port); decoding streams"))

        // Both legs switch under the startH2ClientLeg discipline (#98): reads stop
        // first, the h2 stacks are installed while the held bytes are still held, the
        // held bytes are replayed into the handler that now owns them, and only then do
        // reads resume. The legs sit on independent event loops, so every step is
        // hopped to the loop of the channel it touches, and the switches run one after
        // the other: while one leg switches, the other's holders keep buffering — the
        // relay holds the origin's bytes, the sniffer holds the client's — so nothing
        // can arrive half-wired. The writers and tap peers bind once both stacks are
        // in place but before anything is replayed, so the first frames that cross do
        // not fall into an unbound tap; relays come out by instance, not by name,
        // because a tap carrying the relay's name coexists with the relay it replaces.
        let h2ClientHandler = NIOHTTP2Handler(mode: .server)
        let clientReplenisher = HTTP2WindowReplenisher()
        let h2OriginHandler = NIOHTTP2Handler(mode: .client)
        let originReplenisher = HTTP2WindowReplenisher()

        let clientInstall = client.eventLoop.flatSubmit {
            client.setOption(ChannelOptions.autoRead, value: false)
                .flatMap { client.pipeline.addHandler(h2ClientHandler, name: HandlerName.http2, position: .first) }
                .flatMap { client.pipeline.addHandler(clientReplenisher, name: HandlerName.http2Windows, position: .after(h2ClientHandler)) }
                .flatMap { client.pipeline.addHandler(clientTap, name: HandlerName.relay, position: .after(clientReplenisher)) }
                .flatMap { client.pipeline.removeHandler(clientRelay) }
        }
        let upstreamInstall = upstream.eventLoop.flatSubmit {
            upstream.setOption(ChannelOptions.autoRead, value: false)
                .flatMap { upstream.pipeline.removeHandler(upstreamRelay) }
                .flatMap { upstream.pipeline.addHandler(h2OriginHandler, name: HandlerName.http2, position: .first) }
                .flatMap { upstream.pipeline.addHandler(originReplenisher, name: HandlerName.http2Windows, position: .after(h2OriginHandler)) }
                .flatMap { upstream.pipeline.addHandler(originTap, name: HandlerName.relay, position: .after(originReplenisher)) }
        }

        clientInstall
            .flatMap { _ in upstreamInstall }
            .flatMap { _ -> EventLoopFuture<Void> in
                capture.bindClientWriter(channel: client)
                capture.bindOriginWriter(channel: upstream)
                clientTap.peer = upstream
                originTap.peer = client
                return client.eventLoop.makeSucceededVoidFuture()
            }
            .flatMap { client.eventLoop.flatSubmit { Self.replay(sniffer.takeBuffered(), into: client) } }
            .flatMap { upstream.eventLoop.flatSubmit { Self.replay(upstreamRelay.takePending(), into: upstream) } }
            .flatMap {
                client.eventLoop.flatSubmit {
                    client.setOption(ChannelOptions.autoRead, value: true).map { client.read() }
                }
            }
            .flatMap {
                upstream.eventLoop.flatSubmit {
                    upstream.setOption(ChannelOptions.autoRead, value: true).map { upstream.read() }
                }
            }
            .whenComplete { result in
                if case .failure(let error) = result {
                    self.emit(.diagnostic("failed to start the h2c tunnel decode [\(target.host):\(target.port)]: \(error)"))
                    client.close(promise: nil)
                    upstream.close(promise: nil)
                }
            }
    }

    // MARK: - WebSocket

    /// Why a push could not be delivered. Every case is reportable: a push that raced a
    /// close or named a flow that never upgraded must say so, not fail silently.
    public enum WebSocketPushError: LocalizedError, Equatable {
        case unknownFlow(UUID)
        case closed(host: String)
        case unsupportedOpcode(String)
        case payloadTooLarge(bytes: Int, limit: Int)
        case controlPayloadTooLarge(opcode: String, bytes: Int)

        public var errorDescription: String? {
            switch self {
            case .unknownFlow(let id):
                return "no open WebSocket connection for flow \(id.uuidString)"
            case .closed(let host):
                return "the WebSocket connection to \(host) is closed"
            case .unsupportedOpcode(let name):
                return "unsupported WebSocket opcode '\(name)'; use text, binary, ping, pong, close or continuation"
            case .payloadTooLarge(let bytes, let limit):
                return "payload of \(bytes) bytes exceeds the \(limit) byte frame limit"
            case .controlPayloadTooLarge(let opcode, let bytes):
                return "\(opcode) payload of \(bytes) bytes exceeds the 125 byte control-frame limit"
            }
        }
    }

    /// Every WebSocket connection currently open, oldest first, so a caller can name the
    /// flow it wants to push into.
    public func liveWebSocketConnections() -> [WebSocketConnectionInfo] {
        liveWebSocketLock.lock()
        let connections = Array(liveWebSockets.values)
        liveWebSocketLock.unlock()
        return connections
            .filter(\.isActive)
            .sorted { $0.openedAt < $1.openedAt }
            .map(\.info)
    }

    /// Push one frame into an open WebSocket connection, addressed by the flow id of its
    /// handshake.
    ///
    /// The direction names the end that produces the frame: `.serverToClient` reaches the
    /// client as a server push, `.clientToServer` reaches the origin as a client frame.
    @discardableResult
    public func pushWebSocketFrame(
        flowID: UUID,
        direction: WebSocketMessage.Direction,
        opcode name: String,
        payload: Data
    ) throws -> WebSocketInjectionReceipt {
        guard let opcode = WebSocketFrame.opcode(forName: name) else {
            throw WebSocketPushError.unsupportedOpcode(name)
        }
        guard payload.count <= WebSocketFrameParser.maximumFrameBytes else {
            throw WebSocketPushError.payloadTooLarge(
                bytes: payload.count, limit: WebSocketFrameParser.maximumFrameBytes
            )
        }
        if opcode >= 0x8, payload.count > 125 {
            throw WebSocketPushError.controlPayloadTooLarge(opcode: name, bytes: payload.count)
        }

        liveWebSocketLock.lock()
        let connection = liveWebSockets[flowID]
        liveWebSocketLock.unlock()

        guard let connection else { throw WebSocketPushError.unknownFlow(flowID) }
        guard connection.push(direction: direction, opcode: opcode, payload: payload) else {
            throw WebSocketPushError.closed(host: connection.host)
        }
        return WebSocketInjectionReceipt(
            flowID: flowID,
            direction: direction,
            opcode: WebSocketFrame.name(forOpcode: opcode),
            bytes: payload.count
        )
    }

    private func registerLiveWebSocket(_ connection: LiveWebSocketConnection) {
        liveWebSocketLock.lock()
        liveWebSockets[connection.flowID] = connection
        liveWebSocketLock.unlock()
        connection.onClose { [weak self] in
            self?.removeLiveWebSocket(flowID: connection.flowID)
        }
        // A leg can close between installation and this call; the close handler would
        // otherwise have fired into nothing and left a dead entry addressable.
        if !connection.isActive {
            removeLiveWebSocket(flowID: connection.flowID)
        }
    }

    private func removeLiveWebSocket(flowID: UUID) {
        liveWebSocketLock.lock()
        liveWebSockets.removeValue(forKey: flowID)
        liveWebSocketLock.unlock()
    }

    /// Continue a decrypted connection as a raw WebSocket relay after `101`.
    ///
    /// HTTP stops applying at the upgrade: the codecs are removed on both ends and the
    /// bytes are piped verbatim, while a parser observes them so the inspector can show
    /// the frames. Reads stay paused until both pipelines are raw, so nothing can reach
    /// an encoder that is about to be removed.
    func beginWebSocketRelay(
        client: Channel,
        upstream: Channel,
        recorder: FlowRecorder,
        host: String
    ) {
        // A rule opts this one connection into the inspecting path. The request is read
        // from the recorder, which has held it since the handshake.
        let matched = WebSocketRuleMatcher.matching(
            in: webSocketRules,
            request: recorder.current.request
        )
        let scripting: (WebSocketMessage.Direction) -> WebSocketScriptContext? = { direction in
            guard !matched.isEmpty else { return nil }
            return WebSocketScriptContext(
                flowID: recorder.id,
                connectionID: recorder.id.uuidString,
                host: host,
                rules: matched,
                // One context per direction: each relay serialises its own queue, and a
                // JavaScriptContext is not safe to touch from two.
                runtime: WebSocketScriptRuntime(),
                onDiagnostic: { [weak self] message in self?.emit(.diagnostic(message)) }
            )
        }

        let clientRelay = WebSocketRelayHandler(
            direction: .clientToServer,
            recorder: recorder,
            scripting: scripting(.clientToServer)
        )
        let upstreamRelay = WebSocketRelayHandler(
            direction: .serverToClient,
            recorder: recorder,
            scripting: scripting(.serverToClient)
        )
        clientRelay.peer = upstream
        upstreamRelay.peer = client

        let clientSwitch = removeHandlers(
            [HandlerName.mitmDecoder, HandlerName.mitmEncoder, HandlerName.decoder, HandlerName.encoder, HandlerName.frontend],
            from: client
        ).flatMap {
            client.pipeline.addHandler(clientRelay, name: HandlerName.webSocket)
        }

        clientSwitch
            .flatMap { self.switchUpstreamToRelay(upstream, relay: upstreamRelay) }
            .flatMap { client.setOption(ChannelOptions.autoRead, value: true) }
            .whenComplete { result in
                switch result {
                case .success:
                    self.registerLiveWebSocket(
                        LiveWebSocketConnection(
                            flowID: recorder.id,
                            host: host,
                            clientToServer: clientRelay,
                            serverToClient: upstreamRelay
                        )
                    )
                    client.read()
                case .failure(let error):
                    self.emit(.diagnostic("WebSocket relay setup failed [\(host)]: \(error)"))
                    client.close(promise: nil)
                    upstream.close(promise: nil)
                }
            }
    }

    /// Replace the upstream HTTP stack with the relay.
    ///
    /// The response decoder stopped parsing at the upgrade, so removing it with
    /// `.forwardBytes` hands any frames it already buffered to the relay instead of
    /// dropping them. The relay must be in place before that removal.
    private func switchUpstreamToRelay(_ upstream: Channel, relay: WebSocketRelayHandler) -> EventLoopFuture<Void> {
        removeHandlers([HandlerName.upstream], from: upstream)
            .flatMap { upstream.pipeline.addHandler(relay, name: HandlerName.webSocket) }
            .flatMap { self.removeHandlers([HandlerName.upstreamDecoder, HandlerName.upstreamEncoder], from: upstream) }
            .flatMap { upstream.setOption(ChannelOptions.autoRead, value: true) }
            .map { upstream.read() }
    }

    // MARK: - Events

    func emit(_ event: ProxyEvent) {
        if case .diagnostic(let message) = event {
            // Diagnostics are the engine's only failure signal outside the event stream,
            // so mirror them into the structured log before the front-end sees them.
            logger.warning("\(message)")
            FileHandle.standardError.write(Data("[diag] \(message)\n".utf8))
        }
        onEvent?(event)
    }

    func emitFlow(_ flow: Flow) {
        onEvent?(.flow(flow))
    }

    /// Build (or reuse) the TLS context that presents a leaf certificate for `host`.
    ///
    /// `advertiseHTTP2` selects the ALPN-aware variant used for the h2 pass-through (#80);
    /// see `MITMContextCache` for what each variant advertises.
    func mitmContext(forHost host: String, advertiseHTTP2: Bool = false) async throws -> NIOSSLContext {
        try await contextCache.context(forHost: host, advertiseHTTP2: advertiseHTTP2)
    }

    /// True when `host` is an IPv4 or IPv6 literal rather than a DNS name.
    static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, host, &v6) == 1
    }
}
