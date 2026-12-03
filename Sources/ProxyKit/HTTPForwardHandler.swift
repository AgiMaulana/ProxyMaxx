import Foundation
import NIOCore
import NIOHTTP1
import NIOSSL
import FlowKit
import RuleKit

/// Pipes raw bytes between the client and upstream sides of an opaque (non-decrypted) tunnel.
///
/// Inbound bytes are consumed here and never propagated down the pipeline, so the stale
/// HTTP handler that follows it never sees them.
///
/// A relay whose peer is withheld buffers instead of forwarding. The h2c tunnel (#99)
/// uses that as its origin-side holding pen: the peer is wired only when the tunnel's
/// protocol is decided, and until then the origin's first bytes tell the engine whether
/// a client that has sent nothing is ever going to.
final class TunnelRelayHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer

    private let lock = NSLock()
    private var peerChannel: Channel?
    /// When true, incoming bytes are held in `pending` until `resume()` is called.
    private var paused = false
    /// Bytes that arrived before the peer was wired up (or while paused), flushed when ready.
    private var pending: [ByteBuffer] = []
    private var reportedClosed = false
    /// Invoked at most once, when this side of the relay sees the connection end. The
    /// h2 pass-through uses it to close the tunnel's connection-level flow.
    var onClosed: (() -> Void)?
    /// Invoked at most once, when the first byte is buffered for want of a peer — the
    /// moment an origin speaks before the tunnel's protocol is decided (#99). Fires on
    /// this channel's event loop.
    var onPendingStart: (() -> Void)?
    private var reportedPendingStart = false

    var peer: Channel? {
        get {
            lock.lock(); defer { lock.unlock() }
            return peerChannel
        }
        set {
            lock.lock()
            peerChannel = newValue
            let buffered: [ByteBuffer]
            if newValue != nil && !paused {
                buffered = pending
                pending.removeAll()
            } else {
                buffered = []
            }
            lock.unlock()
            guard let newValue else { return }
            for buffer in buffered {
                newValue.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
            }
        }
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return paused
    }

    /// Hold incoming bytes instead of forwarding them to `peer`.
    func pause() {
        lock.lock()
        paused = true
        lock.unlock()
    }

    /// Resume forwarding and flush any bytes buffered while paused.
    func resume() {
        lock.lock()
        paused = false
        let peer = peerChannel
        let buffered: [ByteBuffer]
        if peer != nil {
            buffered = pending
            pending.removeAll()
        } else {
            buffered = []
        }
        lock.unlock()
        guard let peer else { return }
        for buffer in buffered {
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        lock.lock()
        if let peer = peerChannel, !paused {
            lock.unlock()
            peer.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
        } else {
            let firstPending = !reportedPendingStart
            reportedPendingStart = true
            pending.append(buffer)
            lock.unlock()
            if firstPending {
                onPendingStart?()
            }
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        reportClosed()
        peer?.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        reportClosed()
        peer?.close(promise: nil)
        context.close(promise: nil)
    }

    /// Everything buffered for the peer so far, handed over and forgotten.
    ///
    /// The h2c tunnel asks for this at the moment it replaces the relay with the origin
    /// leg's h2 stack, so bytes the origin sent while the protocol was undecided are
    /// replayed into that stack rather than stranded here (#99).
    func takePending() -> ByteBuffer? {
        lock.lock()
        let buffered = pending
        pending.removeAll()
        lock.unlock()
        guard !buffered.isEmpty else { return nil }
        var combined = buffered[0]
        for buffer in buffered.dropFirst() {
            var chunk = buffer
            combined.writeBuffer(&chunk)
        }
        return combined
    }

    /// Buffered bytes are handed over by `takePending` before the removal is over, so
    /// the pipeline can let this handler go as soon as it is asked to.
    func removeHandler(
        context: ChannelHandlerContext,
        removalToken: ChannelHandlerContext.RemovalToken
    ) {
        context.leavePipeline(removalToken: removalToken)
    }

    private func reportClosed() {
        lock.lock()
        let alreadyReported = reportedClosed
        reportedClosed = true
        let hook = onClosed
        lock.unlock()
        if !alreadyReported {
            hook?()
        }
    }
}

/// Handles HTTP on a client-facing connection, forwarding each request upstream.
///
/// One instance handles either plain proxied requests (`tunnel == nil`) or requests
/// arriving inside a decrypted CONNECT tunnel (`tunnel != nil`).
final class HTTPForwardHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// Held weakly on purpose. A handler lives in a child channel's pipeline, which is owned
    /// by an event loop; holding the engine strongly would let the loop become the engine's
    /// last owner and destroy it *on* the loop, where its blocking shutdown traps. The app
    /// owns the engine, and a handler simply stops working if it goes away.
    private weak var engine: ProxyEngine?
    private var tunnel: (host: String, port: Int)?
    /// Set when this connection came in through a Reverse Proxy listener: the target is
    /// the entry's upstream, not anything the request itself names.
    private let inlet: InletBinding?
    /// True when that listener terminated TLS, which only labels the captured flow.
    private let inletIsTLS: Bool
    private var requestHead: HTTPRequestHead?
    private var bodyBuffer: ByteBuffer?
    private var bodyBytes = 0
    /// Retains delayed Map Local writes: a `Scheduled` cancels itself on deinit, so without
    /// a reference the response would never be sent. Kept per connection, because a
    /// keep-alive client can have more than one delayed response in flight.
    private var pendingWrites: [PendingLocalWrite] = []
    /// Paused breakpoint IDs belonging to this connection, cancelled if the client drops.
    private var activeBreakpointIDs: Set<UUID> = []

    private let clientApp: ClientApp?

    /// `inlet` is set only for a Reverse Proxy connection, where every request is
    /// forwarded to the entry's upstream whatever authority it names.
    init(
        engine: ProxyEngine,
        tunnel: (host: String, port: Int)? = nil,
        inlet: InletBinding? = nil,
        clientApp: ClientApp?
    ) {
        self.inlet = inlet
        self.inletIsTLS = inlet?.rule.usesTLS ?? false
        self.engine = engine
        self.tunnel = tunnel
        self.clientApp = clientApp
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard let engine else {
            context.close(promise: nil)
            return
        }
        switch unwrapInboundIn(data) {
        case .head(let head):
            requestHead = head
            bodyBuffer = context.channel.allocator.buffer(capacity: 0)
            bodyBytes = 0

        case .body(var buffer):
            bodyBytes += buffer.readableBytes
            guard bodyBytes <= engine.configuration.maxRequestBodyBytes else {
                respond(on: context.channel, status: .payloadTooLarge, message: "Request body exceeds the configured limit")
                return
            }
            bodyBuffer?.writeBuffer(&buffer)

        case .end:
            guard let head = requestHead else { return }
            let body = bodyBuffer.map { Data($0.readableBytesView) } ?? Data()
            requestHead = nil
            bodyBuffer = nil
            if head.method == .CONNECT, tunnel == nil {
                handleConnect(context: context, head: head)
            } else {
                forward(context: context, head: head, body: body)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        engine?.emit(.diagnostic("client connection error [\(tunnel?.host ?? "-")]: \(error)"))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        // A delayed write has nobody left to serve once the client is gone.
        pendingWrites.removeAll()
        if let engine {
            for id in activeBreakpointIDs {
                engine.breakpoints.cancel(id: id)
            }
        }
        activeBreakpointIDs.removeAll()
        context.fireChannelInactive()
    }

    // MARK: - CONNECT / MITM

    private func handleConnect(context: ChannelHandlerContext, head: HTTPRequestHead) {
        guard let target = TargetParser.resolveConnectTarget(head.uri) else {
            respond(on: context.channel, status: .badRequest, message: "Invalid CONNECT target: \(head.uri)")
            return
        }
        guard let engine else {
            context.close(promise: nil)
            return
        }
        let channel = context.channel
        let decrypt = engine.sslProxyingPolicy.shouldDecrypt(host: target.host)

        // Stop reading so the client's TLS ClientHello cannot be consumed by the HTTP codec.
        channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }

        // Acknowledge the tunnel through the HTTP encoder. `Content-Length: 0` stops the
        // encoder from framing the 200 as chunked, which would otherwise leak a chunk
        // terminator into the byte stream ahead of the TLS handshake.
        var responseHead = HTTPResponseHead(
            version: .http1_1,
            status: .custom(code: 200, reasonPhrase: "Connection Established")
        )
        responseHead.headers.add(name: "Content-Length", value: "0")
        context.write(wrapOutboundOut(.head(responseHead)), promise: nil)

        let flushed = context.writeAndFlush(wrapOutboundOut(.end(nil)))
        let prepared: EventLoopFuture<NIOSSLContext?>
        if decrypt {
            prepared = flushed.flatMap { _ -> EventLoopFuture<NIOSSLContext?> in
                let promise = channel.eventLoop.makePromise(of: NIOSSLContext?.self)
                Task {
                    do {
                        promise.succeed(try await engine.mitmContext(forHost: target.host))
                    } catch {
                        promise.fail(error)
                    }
                }
                return promise.futureResult
            }
        } else {
            prepared = flushed.map { _ -> NIOSSLContext? in nil }
        }

        prepared.whenComplete { result in
            switch result {
            case .success(let sslContext):
                // Reconfigure once this callback has unwound. NIO's request decoder stops
                // parsing for good after a CONNECT (it treats it as an upgrade), so the
                // codec is replaced; this handler stays put and switches into tunnel mode.
                channel.eventLoop.execute {
                    if let sslContext {
                        self.tunnel = target
                        engine.beginInterceptedTunnel(
                            channel: channel,
                            sslContext: sslContext,
                            frontend: self,
                            target: target,
                            clientApp: self.clientApp
                        )
                    } else {
                        engine.beginOpaqueTunnel(channel: channel, target: target, clientApp: self.clientApp)
                    }
                }
            case .failure(let error):
                engine.emit(.diagnostic("MITM setup failed for \(target.host): \(error)"))
                channel.close(promise: nil)
            }
        }
    }

    // MARK: - Forwarding

    private func forward(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
        guard let engine else {
            context.close(promise: nil)
            return
        }
        let channel = context.channel

        // What the client asked for. On a Reverse Proxy listener that is the local
        // address it dialled, taken from the `Host` header; the upstream is a separate
        // target, so the captured flow still describes the request the app made.
        let resolved: ResolvedTarget
        if let inlet {
            let scheme = inletIsTLS ? "https" : "http"
            let hostHeader = head.headers.first(name: "Host") ?? ""
            let (host, port) = TargetParser.parseHostPort(
                hostHeader.isEmpty ? "127.0.0.1:\(inlet.localPort)" : hostHeader,
                defaultPort: inletIsTLS ? 443 : 80
            )
            resolved = ResolvedTarget(
                scheme: scheme,
                host: host,
                port: port,
                path: head.uri.isEmpty ? "/" : head.uri,
                isIntercepted: inletIsTLS
            )
        } else if let tunnel {
            resolved = ResolvedTarget(scheme: "https", host: tunnel.host, port: tunnel.port, path: head.uri, isIntercepted: true)
        } else if let target = TargetParser.resolveProxyTarget(head) {
            resolved = target
        } else {
            respond(on: channel, status: .badRequest, message: "Cannot determine the target host for \(head.uri)")
            return
        }

        var headers = FlowKit.HTTPHeaders(nio: head.headers)
        headers.remove(name: "Proxy-Connection")
        headers["Host"] = resolved.hostHeader

        // The recorder caps what it captures, so the request keeps its whole body: a
        // script may edit it, and the dial must send every byte the client sent.
        let isRequestTruncated: Bool? = body.count > engine.configuration.maxCapturedRequestBodyBytes ? true : nil

        var timing = FlowTiming()
        timing.requestSent = Date()
        var request = HTTPRequest(
            method: head.method.rawValue,
            scheme: resolved.scheme,
            host: resolved.host,
            port: resolved.port,
            path: resolved.path,
            httpVersion: head.version.flowString,
            headers: headers,
            body: body
        )

        // Scripting runs before any rule: a script can rewrite the URL the rules match,
        // and a script that assigns `response` answers the exchange without a dial.
        // A throw is reported by the engine and leaves the request as it arrived.
        let scriptDecision = engine.scriptRequest(request)
        if let scriptDecision { request = scriptDecision.request }

        let recorder = FlowRecorder(
            flow: Flow(
                request: request,
                timing: timing,
                isIntercepted: resolved.isIntercepted,
                clientApp: clientApp,
                clientAddress: Self.clientAddress(channel),
                requestBodyTruncated: isRequestTruncated
            ),
            configuration: engine.configuration,
            onEmit: { flow in engine.emitFlow(flow) }
        )
        if let scriptDecision {
            recorder.markScripted(scriptDecision.rule.displayName)
            if let answer = scriptDecision.answer {
                recorder.recordScripted(answer, source: scriptDecision.rule.displayName)
                writeResponse(answer, on: channel, keepAlive: head.isKeepAlive, suppressBody: head.method == .HEAD)
                return
            }
        }

        // Request breakpoint runs before Map Local / Map Remote / Block / Upstream so an
        // edited request can change routing or headers, or answer immediately with a mock.
        let bpRule = engine.breakpointMatch(for: request)
        if let bpRule, bpRule.breakOnRequest {
            recorder.markBreakpointed(bpRule.displayName)
            let pauseID = UUID()
            activeBreakpointIDs.insert(pauseID)
            engine.breakpoints.pauseRequest(
                id: pauseID,
                flowID: recorder.id,
                ruleName: bpRule.displayName,
                request: request
            ) { [weak self] resolution in
                guard let self else { return }
                channel.eventLoop.execute {
                    self.activeBreakpointIDs.remove(pauseID)
                    switch resolution {
                    case .resumeRequest(let edited):
                        if edited != request {
                            recorder.replaceRequest(edited)
                        }
                        self.continueForwarding(
                            channel: channel,
                            head: head,
                            request: edited,
                            originalResolved: resolved,
                            scriptDecision: scriptDecision,
                            recorder: recorder,
                            engine: engine
                        )
                    case .respond(let mock):
                        recorder.recordBreakpointedResponse(mock, source: bpRule.displayName)
                        self.writeResponse(mock, on: channel, keepAlive: head.isKeepAlive, suppressBody: head.method == .HEAD)
                    case .abort:
                        recorder.fail("Aborted at breakpoint")
                        self.respond(on: channel, status: .badGateway, message: "Aborted at breakpoint")
                    default:
                        self.continueForwarding(
                            channel: channel,
                            head: head,
                            request: request,
                            originalResolved: resolved,
                            scriptDecision: scriptDecision,
                            recorder: recorder,
                            engine: engine
                        )
                    }
                }
            }
            return
        }

        continueForwarding(
            channel: channel,
            head: head,
            request: request,
            originalResolved: resolved,
            scriptDecision: scriptDecision,
            recorder: recorder,
            engine: engine
        )
    }

    private func continueForwarding(
        channel: Channel,
        head: HTTPRequestHead,
        request: HTTPRequest,
        originalResolved: ResolvedTarget,
        scriptDecision: ProxyEngine.ScriptDecision?,
        recorder: FlowRecorder,
        engine: ProxyEngine
    ) {
        let effectiveTarget = ResolvedTarget(
            scheme: request.scheme,
            host: request.host,
            port: request.port,
            path: request.path,
            isIntercepted: originalResolved.isIntercepted
        )

        // Throttling is orthogonal to the verdict chain below: a matched rule shapes how
        // fast the forwarded exchange moves, not whether it is forwarded. Resolved here so
        // a rule added mid-connection takes effect on the next request.
        let throttle = engine.throttleResolution(for: request)

        // A rule answers before we ever dial upstream. A rule whose content cannot be read
        // is reported and then ignored, so the request falls through to the remote server,
        // which is the behaviour ProxyMaxx documents for a missing directory.
        //
        // A Map Remote match does not answer the request: it swaps the origin the dial
        // below reaches, so the same exchange is made against another host.
        var dialTarget = effectiveTarget
        // A Reverse Proxy request is dialled against the entry's upstream, whatever
        // authority the client used. Map Remote can still send it somewhere else.
        var keepsOriginalHost = false
        var clientIdentity = inlet?.clientIdentity
        if let inlet {
            let rule = inlet.rule
            dialTarget = ResolvedTarget(
                scheme: rule.upstreamScheme,
                host: rule.upstreamHost,
                port: rule.upstreamPort,
                path: request.path,
                isIntercepted: originalResolved.isIntercepted
            )
            keepsOriginalHost = rule.keepsClientHost
            recorder.markInlet(
                "\(rule.displayName) → \(rule.upstreamDescription)",
                clientIdentity: inlet.clientIdentity?.displayName
            )
        }
        if let verdict = engine.resolution(for: request) {
            switch verdict {
            case .served(let resolution):
                serveLocal(resolution, on: channel, keepAlive: head.isKeepAlive, suppressBody: head.method == .HEAD, recorder: recorder)
                return
            case .remapped(let resolution):
                recorder.markRemapped(resolution)
                dialTarget = Self.remappedTarget(resolution, fallback: effectiveTarget)
                keepsOriginalHost = resolution.keepsOriginalHost
                // The identity belongs to the entry's own upstream. A Map Remote can point
                // the same traffic at another origin, and presenting the certificate there
                // would hand it to a host the entry never named.
                if clientIdentity != nil {
                    clientIdentity = nil
                    recorder.markInletClientIdentity(nil)
                }
            case .blocked(let resolution):
                writeBlockedResponse(resolution, on: channel, keepAlive: head.isKeepAlive, suppressBody: head.method == .HEAD, recorder: recorder)
                return
            case .unusable(let ruleName, let reason):
                engine.emit(.diagnostic("rule \"\(ruleName)\" skipped: \(reason)"))
            }
        }

        // The upstream request carries the remapped origin, while the captured request
        // still describes what the client asked for: the inspector shows the URL the app
        // called, and the remap is named beside it. A rule that keeps the original host
        // leaves `Host` as the client sent it, so an origin routing on vhosts still
        // recognises the site.
        let method = HTTPMethod(rawValue: request.method)
        var upstreamHead = HTTPRequestHead(version: head.version, method: method, uri: dialTarget.path)
        var upstreamHeaders = request.headers
        if !keepsOriginalHost {
            if upstreamHeaders["Host"] == nil
                || dialTarget.host != originalResolved.host
                || dialTarget.port != originalResolved.port
                || upstreamHeaders["Host"] == originalResolved.hostHeader
            {
                upstreamHeaders["Host"] = dialTarget.hostHeader
            }
        }
        let outgoingBody = request.body
        if !outgoingBody.isEmpty || upstreamHeaders["Content-Length"] != nil {
            upstreamHeaders.remove(name: "Transfer-Encoding")
            upstreamHeaders["Content-Length"] = "\(outgoingBody.count)"
        }
        upstreamHead.headers = upstreamHeaders.nio

        // A DNS Spoofing match changes only the address the dial reaches; the captured
        // request, the `Host` header and TLS SNI keep naming the original host.
        if let spoof = engine.dnsOverride(for: dialTarget.host), spoof.isActionable {
            recorder.markDNSSpoofed(rule: spoof.displayName, target: spoof.targetHost)
        }

        let responseBreakpointRule = engine.breakpointMatch(for: request)

        engine.connectUpstream(
            host: dialTarget.host,
            port: dialTarget.port,
            useTLS: dialTarget.isTLS,
            serverHostname: dialTarget.host,
            clientIdentity: clientIdentity
        ) { upstreamChannel in
            // A response script sees the whole response, so the upstream handler holds
            // its parts until the exchange ends and then writes the edited result.
            let transform: ((HTTPResponse) -> HTTPResponse)?
            if let rule = scriptDecision?.rule, rule.hasResponseScript {
                let scriptedRequest = request
                transform = { response in
                    engine.scriptResponse(rule: rule, request: scriptedRequest, response: response)
                }
            } else {
                transform = nil
            }
            let upstream = UpstreamHandler(
                clientChannel: channel,
                recorder: recorder,
                engine: engine,
                clientKeepAlive: head.isKeepAlive,
                host: dialTarget.host,
                throttle: throttle,
                transform: transform,
                responseBreakpointRule: responseBreakpointRule,
                requestForBreakpoint: request
            )
            return upstreamChannel.pipeline.addHandler(HTTPRequestEncoder(), name: ProxyEngine.HandlerName.upstreamEncoder)
                // `.forwardBytes` is what makes a WebSocket work: after a `101` the
                // decoder stops parsing and hands whatever it buffered to the relay.
                .flatMap {
                    upstreamChannel.pipeline.addHandler(
                        ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)),
                        name: ProxyEngine.HandlerName.upstreamDecoder
                    )
                }
                .flatMap { upstreamChannel.pipeline.addHandler(upstream, name: ProxyEngine.HandlerName.upstream) }
        }.flatMap { upstreamChannel -> EventLoopFuture<Void> in
            // A throttled upload is paced chunk by chunk; an unthrottled one goes in one
            // write, which is what every request did before Network Throttling existed.
            if let profile = throttle?.profile, !profile.isPassthrough {
                var buffer = upstreamChannel.allocator.buffer(capacity: outgoingBody.count)
                buffer.writeBytes(outgoingBody)
                return RequestBodyPacer.write(
                    head: upstreamHead,
                    body: buffer,
                    profile: profile,
                    to: upstreamChannel
                )
            }
            upstreamChannel.write(NIOAny(HTTPClientRequestPart.head(upstreamHead)), promise: nil)
            if outgoingBody.isEmpty {
                return upstreamChannel.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)))
            }
            var buffer = upstreamChannel.allocator.buffer(capacity: outgoingBody.count)
            buffer.writeBytes(outgoingBody)
            upstreamChannel.write(NIOAny(HTTPClientRequestPart.body(.byteBuffer(buffer))), promise: nil)
            return upstreamChannel.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)))
        }.whenFailure { error in
            engine.emit(.diagnostic("upstream connect failed [\(dialTarget.host):\(dialTarget.port)]: \(error)"))
            recorder.fail("\(error)")
            self.respond(on: channel, status: .badGateway, message: "Upstream error: \(error)")
        }
    }

    /// The dial target a Map Remote resolution names, in the engine's own target shape.
    ///
    /// The captured request stays as the client sent it; only the dial and the upstream
    /// `Host`/path follow the rule.
    static func remappedTarget(_ resolution: MapRemoteResolution, fallback: ResolvedTarget) -> ResolvedTarget {
        ResolvedTarget(
            scheme: resolution.targetScheme,
            host: resolution.targetHost,
            port: resolution.targetPort,
            path: resolution.targetPath,
            isIntercepted: fallback.isIntercepted
        )
    }

    // MARK: - Map Local

    /// Answer a request from a Map Local rule.
    ///
    /// A configured delay holds the write back without blocking the event loop; the
    /// scheduled task is retained because NIO cancels an unreferenced one on deinit.
    private func serveLocal(
        _ resolution: MapLocalResolution,
        on channel: Channel,
        keepAlive: Bool,
        suppressBody: Bool,
        recorder: FlowRecorder
    ) {
        let write = { [weak self] in
            guard let self else { return }
            self.writeLocalResponse(
                resolution,
                on: channel,
                keepAlive: keepAlive,
                suppressBody: suppressBody,
                recorder: recorder
            )
        }
        if resolution.delay > 0 {
            // Drop what has already run, then hold this one until it does.
            pendingWrites.removeAll { $0.isDone }
            let pending = PendingLocalWrite()
            pending.scheduled = channel.eventLoop.scheduleTask(in: .milliseconds(Int64(resolution.delay * 1000))) { [weak pending] in
                pending?.isDone = true
                write()
            }
            pendingWrites.append(pending)
        } else {
            write()
        }
    }

    private func writeLocalResponse(
        _ resolution: MapLocalResolution,
        on channel: Channel,
        keepAlive: Bool,
        suppressBody: Bool,
        recorder: FlowRecorder
    ) {
        recorder.serveLocal(resolution.response, source: resolution.sourceDescription, delay: resolution.delay)
        writeResponse(resolution.response, on: channel, keepAlive: keepAlive, suppressBody: suppressBody)
    }

    /// Refuse a request a Block rule matched. No delay: a refusal is immediate, and the
    /// flow is recorded as blocked rather than served so the inspector names the rule.
    private func writeBlockedResponse(
        _ resolution: BlockResolution,
        on channel: Channel,
        keepAlive: Bool,
        suppressBody: Bool,
        recorder: FlowRecorder
    ) {
        recorder.recordBlocked(resolution.response, source: resolution.sourceDescription)
        writeResponse(resolution.response, on: channel, keepAlive: keepAlive, suppressBody: suppressBody)
    }

    /// Write one synthesized response onto the client connection.
    private func writeResponse(
        _ response: HTTPResponse,
        on channel: Channel,
        keepAlive: Bool,
        suppressBody: Bool
    ) {
        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)

        var headers = response.headers.nio
        // The proxy frames the body itself, so any framing the file carried is discarded
        // and replaced with an explicit length. Mirrors what the upstream relay relies on.
        headers.remove(name: "Transfer-Encoding")
        if forbidsBody {
            headers.remove(name: "Content-Length")
        } else {
            headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
        }

        let head = HTTPResponseHead(
            version: .http1_1,
            status: HTTPResponseStatus(statusCode: response.statusCode),
            headers: headers
        )
        channel.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        if !response.body.isEmpty, !forbidsBody, !suppressBody {
            var buffer = channel.allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            channel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
        }
        channel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).whenComplete { _ in
            if !keepAlive { channel.close(promise: nil) }
        }
    }

    /// Send a plain-text error response and close the client connection.
    ///
    /// Safe to call from any thread: upstream failures are reported from the upstream
    /// channel's event loop, so the write is hopped onto the client channel's loop.
    private func respond(on channel: Channel, status: HTTPResponseStatus, message: String) {
        let write = {
            var headers = NIOHTTP1.HTTPHeaders()
            headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
            headers.add(name: "Connection", value: "close")
            let bytes = Array(message.utf8)
            headers.add(name: "Content-Length", value: "\(bytes.count)")
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            var buffer = channel.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            channel.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
            channel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            channel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
        if channel.eventLoop.inEventLoop {
            write()
        } else {
            channel.eventLoop.execute(write)
        }
    }

    static func clientAddress(_ channel: Channel) -> String? {
        guard let remote = channel.remoteAddress else { return nil }
        let ip = remote.ipAddress ?? "?"
        let port = remote.port.map(String.init) ?? "?"
        return "\(ip):\(port)"
    }
}

/// Holds one delayed Map Local write.
///
/// The handler keeps these alive so the scheduled task is not cancelled before it runs;
/// `isDone` lets the next request on the same connection drop the ones that have fired.
private final class PendingLocalWrite {
    var scheduled: Scheduled<Void>?
    var isDone = false
}
