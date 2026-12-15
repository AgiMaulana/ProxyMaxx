import Foundation
import ProxyKit
import FlowKit
import RuleKit
import CertKit
import SystemKit
import ClientKit

enum ServeCommand {
    /// Maximum number of queued events held in the stream buffer.
    /// Bounds CLI memory under heavy streaming traffic (e.g. CCTV / MJPEG).
    public static let streamCapacity = 1_000

    /// Events the CLI main loop reacts to: the proxy's own event, or a stop signal.
    enum CLIEvent: Sendable {
        case proxy(ProxyEvent)
        case interrupted
    }

    static func run(_ arguments: Arguments) async throws {
        // Detect the GUI app or another serve before binding anything, mirroring
        // ProxyMaxx's model where the CLI attaches to an engine rather than running
        // its own. A live registry entry (pid liveness included) is decisive; the
        // successful-bind path below catches engines whose writer left no record.
        if let owner = ProxyRegistry.read() {
            note("proxy already running: owner=\(owner.owner.rawValue) pid=\(owner.pid) http=\(owner.httpPort)\(owner.socksPort.map { " socks=\($0)" } ?? "")")
            note("attach instead: `proxymaxx-cli rule …` applies live; `proxymaxx-cli status` shows owner; point clients at 127.0.0.1:\(owner.httpPort)")
            exit(ExitCode.proxyAlreadyRunning)
        }
        // `--detach` hands the run to a background copy of this same command and returns,
        // so an agent gets fire-and-forget without a second verb that starts the engine.
        // The child is marked in its environment, which is how it avoids re-detaching.
        if arguments.has("detach"), ProcessInfo.processInfo.environment["PROXYMAXX_DETACHED"] == nil {
            try DetachedServe.launch()
            return
        }
        let port = arguments.value("port").flatMap(Int.init) ?? 9090
        guard (1...65535).contains(port) else {
            throw CLIError("--port must be 1–65535")
        }
        let socksPort = arguments.value("socks-port").flatMap(Int.init)
        if let socksPort, !(1...65535).contains(socksPort) {
            throw CLIError("--socks-port must be 1–65535")
        }
        // Tunnel every upstream dial through another SOCKS5 proxy. The value takes
        // `host:port`, or a bare host meaning 1080. DNS stays on the hop.
        let upstreamSOCKS: UpstreamSOCKS5?
        if let value = arguments.value("upstream-socks") {
            guard let proxy = UpstreamSOCKS5(hostPort: value) else {
                throw CLIError("--upstream-socks must be host:port, e.g. 127.0.0.1:1080")
            }
            upstreamSOCKS = proxy
        } else {
            upstreamSOCKS = nil
        }
        let flowMode = arguments.value("flow-mode") ?? "summary"
        guard flowMode == "summary" || flowMode == "full" else {
            throw CLIError("--flow-mode must be summary or full")
        }
        // HTTP/2 stream decoding is on by default since the Phase 5 rollout (#84).
        // `--no-http2` restores the opaque byte relay of the earlier phases; `--http2`
        // is accepted so scripts can state the choice explicitly.
        if arguments.has("http2") && arguments.has("no-http2") {
            throw CLIError("--http2 and --no-http2 are mutually exclusive")
        }
        let http2Decoding = !arguments.has("no-http2")
        // Client-leg h2 (#98) stays off by default: the recorded decision on #83 is that
        // no client is known to refuse HTTP/1.1 toward proxies. `--client-h2` makes the
        // listener serve HTTP/2 to clients speaking the h2c prior-knowledge preface;
        // HTTP/1.1 remains the per-connection fallback either way.
        if arguments.has("client-h2") && arguments.has("no-client-h2") {
            throw CLIError("--client-h2 and --no-client-h2 are mutually exclusive")
        }
        let http2ClientLeg = arguments.has("client-h2")
        let rulesFile = RuleCommand.resolveRulesFile(arguments)

        // Rule file and rules this proxy serves. Defaults stand in for a missing file,
        // which is what the app does on a first run too.
        let ruleFile = RuleFile.load(from: rulesFile)
        if !FileManager.default.fileExists(atPath: rulesFile.path) {
            note("no rule file at \(rulesFile.path) yet — Map Local stays empty until something is added")
        }

        let authority = try CertificateStorage.loadOrCreate()
        let isTrusted = CertificateTrust.isInstalled(commonName: authority.commonName)
        if isTrusted {
            note("root CA trusted (\(authority.commonName)) — HTTPS can be decrypted")
        } else {
            note("warning: root CA is NOT trusted; HTTPS flows will fail. Run: proxymaxx-cli cert install")
        }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(
                host: "127.0.0.1",
                port: port,
                socksPort: socksPort,
                upstreamSOCKS: upstreamSOCKS,
                http2DecodingEnabled: http2Decoding,
                http2ClientLegEnabled: http2ClientLeg
            ),
            authority: authority
        )
        engine.clientResolver = ClientAppResolver()
        apply(ruleFile, to: engine)
        if !http2Decoding {
            note("http2 decoding disabled — h2 tunnels stay opaque connection-level flows")
        }
        if http2ClientLeg {
            note("client-leg h2 enabled — clients may speak h2c (prior knowledge) to the listener directly")
        }

        // The protocol with the rest of the program: funnel proxy callbacks (arbitrary
        // threads) and terminal signals into one ordered stream the main loop awaits.
        // Bounded stream: caps buffering to avoid unbounded memory growth during
        // streaming responses (such as CCTV / MJPEG).
        let events = AsyncStream<CLIEvent>(bufferingPolicy: .bufferingNewest(streamCapacity)) { continuation in
            engine.onEvent = { event in
                guard !isInterrupted else { return }
                continuation.yield(.proxy(event))
            }
            installSignalHandlers {
                setInterrupted()
                continuation.yield(.interrupted)
            }
        }

        // Publish captured flows for the other front-end (the GUI window attached to
        // this engine) and clear anything a previous run left behind before the first
        // snapshot lands.
        let spool = FlowSpool.Writer()

        // The durable, multi-reader session log. Unlike the spool it is never cleared by
        // a reader and survives this process, so `proxymaxx-cli flows` can read the session
        // long after the engine stops. A new run starts a fresh session.
        let sessionLog = SessionLog.Writer(url: sessionLogURL(arguments))

        let persistence = FlowPersistence(spool: spool, sessionLog: sessionLog)
        await persistence.reset()

        try engine.start()
        // The port the engine actually bound. `start()` rewrites `configuration.port` when
        // the OS hands back a different one, so the two agree here either way.
        let boundPort = engine.boundPort ?? engine.configuration.port
        // Publish this engine so the GUI app (and any later command) can see the owner.
        try ProxyRegistry.write(
            ProxyRegistryEntry(
                owner: .cli,
                pid: Int(ProcessInfo.processInfo.processIdentifier),
                httpPort: boundPort,
                socksPort: engine.boundSocksPort
            )
        )
        defer { ProxyRegistry.clear() }
        defer { persistence.clearSynchronously() }
        // The browser companion reads the proxy's port from the bridge file and nowhere
        // else, so a CLI-owned engine has to publish it too. With no app running, the
        // extension would otherwise keep pointing the browser at whatever port the last
        // app run left behind, and every request in that browser would fail. `running` in
        // the contract means an engine is listening — this app's or the CLI's — so it is
        // retired on the way out, never left claiming a listener that has gone.
        publishBrowserBridgeState(
            httpPort: boundPort,
            socksPort: engine.boundSocksPort,
            running: true,
            caTrusted: isTrusted
        )
        defer {
            publishBrowserBridgeState(
                httpPort: boundPort,
                socksPort: nil,
                running: false,
                caTrusted: isTrusted
            )
        }
        note("listening on 127.0.0.1:\(boundPort) [\(flowMode) flow lines]" + (socksPort == nil ? "" : ", socks \(engine.boundSocksPort ?? socksPort!)"))
        if let upstreamSOCKS {
            note("upstream: every origin dial goes through SOCKS5 \(upstreamSOCKS.description)")
        }
        note("rules: \(engine.mapLocalRules.count) map local, \(engine.mapRemoteRules.count) map remote, \(engine.inletRules.count) reverse proxy from \(rulesFile.path) (watching for changes)")
        note(
            "rules: \(engine.mapLocalRules.count) map local, \(engine.mapRemoteRules.count) map remote, "
            + "\(engine.inletRules.count) reverse proxy, \(engine.scriptRules.count) scripting, "
            + "\(engine.breakpointRules.count) breakpoint, \(engine.webSocketRules.count) websocket "
            + "from \(rulesFile.path) (watching for changes)"
        )
        note("session log: \(sessionLog.url.path) (read it with `proxymaxx-cli flows`)")
        note("set http_proxy/https_proxy (or a device) to 127.0.0.1:\(boundPort); SIGINT stops")

        // Keep the rule file fresh in the live engine so `proxymaxx-cli rule add` from a
        // second shell takes effect without restarting the proxy.
        let watcher = Task { @MainActor in
            var lastModified: Date?
            while !Task.isCancelled {
                if let stamp = modified(at: rulesFile), stamp != lastModified, lastModified != nil {
                    let fresh = RuleFile.load(from: rulesFile)
                    apply(fresh, to: engine)
                    note(
                        "rules reloaded: \(fresh.mapLocalRules.count) map local, "
                        + "\(fresh.mapRemoteRules.count) map remote, \(fresh.inletRules.count) reverse proxy, "
                        + "\(fresh.scriptRules.count) scripting, \(fresh.breakpointRules.count) breakpoint, "
                        + "\(fresh.webSocketRules.count) websocket"
                    )
                }
                lastModified = modified(at: rulesFile)
                consumeBreakpointIPC(engine: engine)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { watcher.cancel() }

        var summaryCount = 0
        for await event in events {
            switch event {
            case .proxy(.flow(let flow)):
                FlowFormat.emit(flow, mode: flowMode)
                await persistence.persist(flow)
                summaryCount += 1
            case .proxy(.stateChanged(isRunning: false, port: _)):
                break
            case .proxy(.stateChanged(isRunning: true, port: _)):
                break
            case .proxy(.diagnostic):
                // The engine already writes these to stderr; nothing extra here.
                break
            case .interrupted:
                note("stopping on signal; \(summaryCount) flows streamed")
                engine.stop()
                break
            }
            if isInterrupted || isShutdownEvent(event) { break }
        }

        engine.stop()
        await persistence.flush()
        await persistence.clear()
    }

    /// Push the whole rule file into the engine, honouring the master switches.
    private static func apply(_ file: RuleFile, to engine: ProxyEngine) {
        engine.sslProxyingPolicy = file.isSSLProxyingEnabled ? file.sslProxyingPolicy : SSLProxyingPolicy(include: [], exclude: [])
        engine.mapLocalRules = file.isMapLocalEnabled ? file.mapLocalRules : []
        engine.mapRemoteRules = file.isMapRemoteEnabled ? file.mapRemoteRules : []
        engine.blockListRules = file.isBlockListEnabled ? file.blockListRules : []
        engine.allowListRules = file.isAllowListEnabled ? file.allowListRules : []
        engine.inletRules = file.isInletEnabled ? file.inletRules : []
        engine.dnsRules = file.isDnsSpoofingEnabled ? file.dnsRules : []
        engine.scriptRules = file.isScriptingEnabled ? file.scriptRules : []
        engine.webSocketRules = file.isWebSocketScriptingEnabled ? file.webSocketRules : []
        engine.breakpointRules = file.isBreakpointEnabled ? file.breakpointRules : []
    }

    private static func consumeBreakpointIPC(engine: ProxyEngine) {
        for (url, message) in CommandIPC.pendingMessages() {
            let result: CommandIPC.Result?
            switch message.op {
            case .breakpointList:
                result = CommandIPC.Result(
                    id: message.id, ok: true,
                    breakpointPauses: engine.breakpoints.pendingSnapshots()
                )
            case .breakpointGet:
                if let targetID = message.targetID, let id = UUID(uuidString: targetID),
                   let snapshot = engine.breakpoints.snapshot(id: id) {
                    result = CommandIPC.Result(id: message.id, ok: true, breakpointPause: snapshot)
                } else {
                    result = CommandIPC.Result(id: message.id, ok: false, error: "no paused exchange with that id")
                }
            case .breakpointResume:
                if let targetID = message.targetID, let id = UUID(uuidString: targetID),
                   engine.breakpoints.resume(id: id, editedRequest: message.editedRequest, editedResponse: message.editedResponse) {
                    result = CommandIPC.Result(id: message.id, ok: true)
                } else {
                    result = CommandIPC.Result(id: message.id, ok: false, error: "no paused exchange with that id")
                }
            case .breakpointRespond:
                if let targetID = message.targetID, let id = UUID(uuidString: targetID),
                   let response = message.editedResponse,
                   engine.breakpoints.respond(id: id, with: response) {
                    result = CommandIPC.Result(id: message.id, ok: true)
                } else {
                    result = CommandIPC.Result(id: message.id, ok: false, error: "no paused exchange or missing response")
                }
            case .breakpointAbort:
                if let targetID = message.targetID, let id = UUID(uuidString: targetID),
                   engine.breakpoints.abort(id: id) {
                    result = CommandIPC.Result(id: message.id, ok: true)
                } else {
                    result = CommandIPC.Result(id: message.id, ok: false, error: "no paused exchange with that id")
                }
            case .webSocketList:
                result = CommandIPC.Result(
                    id: message.id, ok: true,
                    webSockets: engine.liveWebSocketConnections()
                )
            case .webSocketPush:
                do {
                    guard let targetID = message.targetID, let flowID = UUID(uuidString: targetID) else {
                        throw WebSocketPushFailure("webSocketPush needs a valid flow id")
                    }
                    guard let side = message.frameDirection,
                          let direction = WebSocketMessage.Direction.fromSide(side) else {
                        throw WebSocketPushFailure("webSocketPush needs --direction client or server")
                    }
                    guard let opcode = message.frameOpcode else {
                        throw WebSocketPushFailure("webSocketPush needs --opcode")
                    }
                    guard let encoded = message.framePayload, let payload = Data(base64Encoded: encoded) else {
                        throw WebSocketPushFailure("webSocketPush needs a base64 frame payload")
                    }
                    let receipt = try engine.pushWebSocketFrame(
                        flowID: flowID, direction: direction, opcode: opcode, payload: payload
                    )
                    result = CommandIPC.Result(id: message.id, ok: true, webSocketReceipt: receipt)
                } catch {
                    result = CommandIPC.Result(id: message.id, ok: false, error: error.localizedDescription)
                }
            default:
                result = nil
            }
            if let result {
                try? CommandIPC.respond(result)
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Publish the engine's state for the browser companion, mirroring
    /// `AppModel.publishBrowserBridgeState`.
    ///
    /// The native messaging host is stateless and answers from this file alone, so whoever
    /// owns the engine has to write it. This is the same contract the app honours; without
    /// it, a proxy running under `serve` leaves the extension pointed at the previous app
    /// run's port.
    private static func publishBrowserBridgeState(
        httpPort: Int,
        socksPort: Int?,
        running: Bool,
        caTrusted: Bool
    ) {
        BrowserBridge.publish(
            BrowserBridge.State(
                httpPort: httpPort,
                socksPort: socksPort,
                running: running,
                caTrusted: caTrusted,
                systemProxy: SystemProxy.isEnabled(host: "127.0.0.1", port: httpPort)
            )
        )
    }

    private static func modified(at url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static let interruptLock = NSLock()
    private static var _interrupted = false
    private static var isInterrupted: Bool {
        interruptLock.lock(); defer { interruptLock.unlock() }
        return _interrupted
    }
    private static func setInterrupted() {
        interruptLock.lock()
        _interrupted = true
        interruptLock.unlock()
    }

    /// Signal sources must outlive `run()` — see `installSignalHandlers`.
    private static var signalSources: [DispatchSourceSignal] = []

    private static func installSignalHandlers(_ handler: @escaping @Sendable () -> Void) {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        // Not the main queue, and retained for the process lifetime: a scope-local
        // DispatchSourceSignal is released immediately after resume(), so the handler
        // never fires and every signal is swallowed by the SIG_IGN above. The loop
        // itself calls `engine.stop()` on the yielded event, so this handler only has
        // to deliver the signal.
        for name in [SIGINT, SIGTERM] {
            let source = DispatchSource.makeSignalSource(signal: name, queue: .global())
            source.setEventHandler(handler: handler)
            source.resume()
            signalSources.append(source)
        }
    }

    /// Whether the received event means the main loop should exit. Diagnostics and flow
    /// lines continue; only a stop request or the proxy genuinely going down exits.
    private static func isShutdownEvent(_ event: CLIEvent) -> Bool {
        switch event {
        case .interrupted: return true
        case .proxy(.stateChanged(isRunning: false, _)): return true
        default: return false
        }
    }
}

/// A push request the IPC consumer cannot carry out, reported back to the CLI as the
/// reason rather than as a generic failure.
struct WebSocketPushFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
