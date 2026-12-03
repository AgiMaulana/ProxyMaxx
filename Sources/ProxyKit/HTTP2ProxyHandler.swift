import Foundation
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOHPACK
import FlowKit
import RuleKit

/// The proxy as an HTTP/2 server to the local client (#98).
///
/// This is the direct-leg counterpart of the decode relay (#82): where an intercepted
/// tunnel's client leg speaks h2 for a fixed CONNECT target, a client that connects to
/// the listener itself speaking the h2c prior-knowledge preface gets this handler, and
/// `:authority` — not the tunnel — names the upstream for each stream.
///
/// Per stream the handler maps the client's request onto an HTTP/1.1 upstream dial (the
/// same forwarding the HTTP/1.1 direct path does: the whole request buffered first, one
/// upstream per request, closed after the response), maps the upstream response back
/// into HEADERS/DATA/trailers, applies Map Local rules before dialing, and captures a
/// flow tagged `HTTP/2` with `isIntercepted` false. Outbound DATA is written straight
/// through: `NIOHTTP2Handler` buffers against the client's flow-control windows, and
/// `HTTP2WindowReplenisher` keeps the inbound ones open, so bodies of any size cross
/// without this handler managing a window itself.
///
/// Lifecycle mirrors the h1 path where h2 has an analog: a client `RST_STREAM` fails
/// the flow and tears down its upstream; a client GOAWAY fails the streams the client
/// refused; the connection's end fails whatever is still in flight. CONNECT (RFC 7540
/// §8.3) is answered with a DATA-relayed tunnel for hosts outside the decryption
/// policy; a tunnel to a decryption-enabled host is refused with `501` — decryption
/// would have to run a TLS handshake inside the stream's DATA frames, and no client
/// that needs it is known (#98). Extended CONNECT (RFC 8441, #97) and a WebSocket
/// upgrade seen from an h1 upstream are refused the same way: h2 has no `101`.
///
/// Writes to the client channel from the upstream relays are whole-frame writes through
/// thread-safe `Channel` methods with contained failure (NIOHTTP2Handler reports an
/// unsent frame on the write promise, never the pipeline), so a response racing the
/// client's cancel must not take the whole h2 leg down. The per-stream table is touched
/// only on the client channel's event loop; the relays hand their completion back with
/// closures hopped there.
final class HTTP2ProxyHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private struct Stream {
        // A CONNECT tunnel carries no capture and no per-request target of its own.
        let recorder: FlowRecorder?
        /// The origin this stream is dialled against. A Map Remote match replaces it
        /// with the rule's destination; the captured request keeps the client's URL.
        var resolved: ResolvedTarget?
        /// A remapped stream whose rule keeps the client's `Host`, so the upstream is
        /// not told the destination's authority.
        var keepsOriginalHost = false

        var body = Data()
        var sawRequestEnd = false
        /// A trailer HEADERS arrived; folded into the captured request headers only.
        var sawTrailers = false
        var isTunnel = false
        var isLocallyServed = false
        /// Answered with an error (or reset): this stream's remaining frames are
        /// swallowed instead of parsed or relayed.
        var isDead = false
        var upstream: Channel?
        /// The raw TCP target a CONNECT tunnel dials; nil for request streams.
        var tunnelTarget: (host: String, port: Int)?
        /// The Network Throttling profile that matched this stream, if any. Applied by
        /// `UpstreamH1ToH2Relay` as it turns the h1 response into DATA frames.
        var throttle: ThrottlingResolution?
        /// The breakpoint rule that matched this stream, if any.
        var breakpointRule: BreakpointRule?
        /// Active breakpoint pause ID, cancelled if the stream resets or closes.
        var activeBreakpointID: UUID?
        var didPassRequestBreakpoint = false

        init(recorder: FlowRecorder?, resolved: ResolvedTarget?) {
            self.recorder = recorder
            self.resolved = resolved
        }

        static func tunnel(to target: (host: String, port: Int)) -> Stream {
            var stream = Stream(recorder: nil, resolved: nil)
            stream.isTunnel = true
            stream.tunnelTarget = target
            return stream
        }
    }

    private weak var engine: ProxyEngine?
    private let clientApp: ClientApp?
    /// The engine's number for this client-leg h2 connection (#96): every flow the
    /// streams emit carries it, so the connection's requests group together in the UI.
    private let connectionID: Int?
    /// Set once, in `handlerAdded`, before any read reaches this handler.
    private var clientChannel: Channel?
    private var streams: [HTTP2StreamID: Stream] = [:]
    private var connectionEnded = false

    init(engine: ProxyEngine, clientApp: ClientApp?, connectionID: Int? = nil) {
        self.engine = engine
        self.clientApp = clientApp
        self.connectionID = connectionID
    }

    func handlerAdded(context: ChannelHandlerContext) {
        clientChannel = context.channel
    }

    // MARK: - Inbound frames (client)

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.payload {
        case .headers(let headers):
            handleHeaders(context: context, streamID: frame.streamID, headers: headers)
        case .data(let payload):
            handleData(context: context, streamID: frame.streamID, payload: payload)
        case .rstStream:
            clientResetStream(frame.streamID)
        case .goAway(let goAway):
            failStreamsAbove(goAway.lastStreamID, reason: "h2 GOAWAY from client (\(goAway.errorCode)): stream not processed")
        default:
            // SETTINGS, PING, WINDOW_UPDATE and the rest belong to the connection's
            // `NIOHTTP2Handler`.
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        engine?.emit(.diagnostic("h2 client leg error: \(error)"))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        endConnection("h2 client connection closed before every stream completed")
    }

    private func handleHeaders(context: ChannelHandlerContext, streamID: HTTP2StreamID, headers: HTTP2Frame.FramePayload.Headers) {
        if var stream = streams[streamID] {
            // Trailer HEADERS: the capture folds them into the request headers, which
            // is where a replay needs them; the upstream h1 request was framed without
            // them, and HTTP/1.1 has no way to carry them once framed.
            if let recorder = stream.recorder {
                recorder.appendRequestTrailers(FlowKit.HTTPHeaders(hpack: headers.headers))
                stream.sawTrailers = true
                streams[streamID] = stream
            }
            return
        }

        let stream = openStream(context: context, streamID: streamID, headers: headers)
        // A refusal leaves a dead stream in the table (so its remaining frames are
        // swallowed) and `openStream` returns nil for it.
        if let stream {
            streams[streamID] = stream
        }

        guard var stream else { return }
        if stream.isTunnel {
            if headers.endStream {
                // A tunnel the client opened and closed in one breath carries nothing.
                resetStream(streamID, reason: "CONNECT tunnel with no payload", errorCode: .cancel, notify: true)
            } else {
                establishTunnel(streamID: streamID)
            }
            return
        }
        if headers.endStream, !stream.isDead, !stream.isLocallyServed {
            stream.sawRequestEnd = true
            streams[streamID] = stream
            forwardRequest(streamID: streamID)
        }
    }

    private func handleData(context: ChannelHandlerContext, streamID: HTTP2StreamID, payload: HTTP2Frame.FramePayload.Data) {
        guard var stream = streams[streamID], !stream.isDead else { return }

        if stream.isTunnel {
            // Tunnel bytes cross verbatim (RFC 7540 §8.3): DATA on the stream is the
            // tunnel's payload, destined for the raw upstream channel. END_STREAM is
            // the client closing its half, which closes the tunnel as the h1 path
            // closes a tunnel when the client goes away.
            if case .byteBuffer(let buffer) = payload.data, let upstream = stream.upstream {
                upstream.writeAndFlush(NIOAny(IOData.byteBuffer(buffer)), promise: nil)
            }
            if payload.endStream {
                stream.upstream?.close(promise: nil)
            }
            return
        }

        guard let recorder = stream.recorder, let engine else { return }
        if case .byteBuffer(let buffer) = payload.data {
            let bytes = buffer.data
            if stream.body.count + bytes.count > engine.configuration.maxRequestBodyBytes {
                // Same limit and outcome as the HTTP/1.1 direct path: refuse, tell the
                // client to stop sending, and record why.
                recorder.fail("Request body exceeds the configured limit")
                respondError(streamID, status: .payloadTooLarge, message: "Request body exceeds the configured limit", reset: true)
                return
            }
            stream.body.append(bytes)
            recorder.appendRequestBody(bytes)
            streams[streamID] = stream
        }
        if payload.endStream, !stream.isLocallyServed {
            stream.sawRequestEnd = true
            streams[streamID] = stream
            forwardRequest(streamID: streamID)
        }
    }

    // MARK: - Request streams

    /// Map one request HEADERS onto its stream state, its capture, and — when a rule
    /// matches — a Map Local answer instead of an upstream dial.
    ///
    /// A refused request gets an error response, a `RST_STREAM` to stop the client
    /// sending more, and a dead entry in the stream table; the return is nil for it.
    private func openStream(
        context: ChannelHandlerContext,
        streamID: HTTP2StreamID,
        headers: HTTP2Frame.FramePayload.Headers
    ) -> Stream? {
        guard let engine else {
            context.close(promise: nil)
            return nil
        }

        let method = headers.headers[":method"].first ?? ""
        guard !method.isEmpty else {
            return refuseStream(streamID, status: .badRequest, reason: "h2 request without a :method pseudo-header")
        }

        // RFC 8441 extended CONNECT is #97 and stays deferred: nothing advertises
        // SETTINGS_ENABLE_CONNECT_PROTOCOL, so NIOHTTP2Handler answers an extended
        // CONNECT with a stream-scoped RST_STREAM(PROTOCOL_ERROR) before this handler
        // ever sees it — that fallback is pinned by the #97 fixture. This branch is
        // the belt-and-braces underneath: if a future engine change ever delivers an
        // extended CONNECT here, it is refused with a clean reason instead of crashing.
        if headers.headers[":protocol"].first != nil {
            return refuseStream(streamID, status: .notImplemented, reason: "extended CONNECT (RFC 8441) is not supported on the h2 client leg", diagnostic: "extended CONNECT (RFC 8441, #97) refused on stream \(streamID)")
        }

        if method == "CONNECT" {
            return openTunnel(streamID: streamID, headers: headers, engine: engine)
        }

        guard let scheme = headers.headers[":scheme"].first,
              let authority = headers.headers[":authority"].first, !authority.isEmpty,
              let path = headers.headers[":path"].first
        else {
            return refuseStream(streamID, status: .badRequest, reason: "h2 request is missing :scheme, :path or :authority")
        }
        guard scheme.caseInsensitiveCompare("http") == .orderedSame
            || scheme.caseInsensitiveCompare("https") == .orderedSame
        else {
            let detail = scheme.caseInsensitiveCompare("ws") == .orderedSame
                || scheme.caseInsensitiveCompare("wss") == .orderedSame
                ? "the \(scheme) scheme needs extended CONNECT (RFC 8441), which is not supported"
                : "the \(scheme) scheme is not supported on the h2 client leg"
            return refuseStream(streamID, status: .badRequest, reason: detail)
        }

        let defaultPort = scheme.caseInsensitiveCompare("https") == .orderedSame ? 443 : 80
        let (host, port) = TargetParser.parseHostPort(authority, defaultPort: defaultPort)
        guard !host.isEmpty else {
            return refuseStream(streamID, status: .badRequest, reason: "h2 request with an empty :authority")
        }
        let resolved = ResolvedTarget(scheme: scheme.lowercased(), host: host, port: port, path: path, isIntercepted: false)

        var requestHeaders = FlowKit.HTTPHeaders(hpack: headers.headers)
        // h2 requests carry no Host header; the h1 upstream needs one naming :authority.
        requestHeaders["Host"] = resolved.hostHeader

        var timing = FlowTiming()
        timing.requestSent = Date()
        let request = HTTPRequest(
            method: method,
            scheme: resolved.scheme,
            host: resolved.host,
            port: resolved.port,
            path: resolved.path,
            httpVersion: "HTTP/2",
            headers: requestHeaders,
            body: Data()
        )
        let recorder = FlowRecorder(
            flow: Flow(
                request: request,
                timing: timing,
                isIntercepted: false,
                clientApp: clientApp,
                clientAddress: HTTPForwardHandler.clientAddress(context.channel),
                connectionID: connectionID
            ),
            configuration: engine.configuration,
            onEmit: { [weak engine] flow in engine?.emitFlow(flow) }
        )

        var stream = Stream(recorder: recorder, resolved: resolved)
        // Throttling is orthogonal to the verdict: it is resolved beside it, so a locally
        // served or blocked answer is never paced and a forwarded one always is.
        stream.throttle = engine.throttleResolution(for: request)
        let bpRule = engine.breakpointMatch(for: request)
        stream.breakpointRule = bpRule
        if bpRule?.breakOnRequest != true {
            if let verdict = engine.resolution(for: request) {
                switch verdict {
                case .served(let resolution):
                    stream.isLocallyServed = true
                    scheduleLocalServe(streamID, response: resolution.response, source: resolution.sourceDescription, delay: resolution.delay, recorder: recorder)
                case .remapped(let resolution):
                    recorder.markRemapped(resolution)
                    stream.resolved = HTTPForwardHandler.remappedTarget(resolution, fallback: resolved)
                    stream.keepsOriginalHost = resolution.keepsOriginalHost
                case .blocked(let resolution):
                    stream.isLocallyServed = true
                    scheduleBlockedServe(streamID, response: resolution.response, source: resolution.sourceDescription, recorder: recorder)
                case .unusable(let ruleName, let reason):
                    engine.emit(.diagnostic("rule \"\(ruleName)\" skipped: \(reason)"))
                }
            }
        }
        return stream
    }

    /// Dial the upstream for a completed request and hand the exchange to the relay.
    ///
    /// Called once per stream, when request HEADERS carried END_STREAM or the last DATA
    /// frame did — the whole request is buffered first, exactly as the HTTP/1.1 direct
    /// path buffers before dialing.
    private func forwardRequest(streamID: HTTP2StreamID) {
        guard let engine, let channel = clientChannel,
              var stream = streams[streamID], !stream.isDead, !stream.isLocallyServed, !stream.isTunnel,
              stream.sawRequestEnd,
              let resolved = stream.resolved, let recorder = stream.recorder
        else { return }

        if let bpRule = stream.breakpointRule, bpRule.breakOnRequest, !stream.didPassRequestBreakpoint {
            var fullRequest = recorder.current.request
            fullRequest.body = stream.body
            recorder.markBreakpointed(bpRule.displayName)
            let pauseID = engine.breakpoints.pauseRequest(
                flowID: recorder.id,
                ruleName: bpRule.displayName,
                request: fullRequest
            ) { [weak self] resolution in
                guard let self else { return }
                channel.eventLoop.execute {
                    self.resolveRequestBreakpoint(
                        streamID: streamID,
                        originalRequest: fullRequest,
                        bpRule: bpRule,
                        resolution: resolution
                    )
                }
            }
            stream.activeBreakpointID = pauseID
            streams[streamID] = stream
            return
        }

        let request = recorder.current.request
        var upstreamHead = HTTPRequestHead(version: .http1_1, method: HTTPMethod(rawValue: request.method), uri: resolved.path)
        // The captured request keeps the client's URL; only the wire follows a remap, so
        // the upstream is told which host it is actually serving — unless the rule keeps
        // the client's `Host` on purpose.
        var upstreamHeaders = request.headers
        if !stream.keepsOriginalHost { upstreamHeaders["Host"] = resolved.hostHeader }
        let body = stream.body
        if !body.isEmpty || upstreamHeaders["Content-Length"] != nil {
            upstreamHeaders.remove(name: "Transfer-Encoding")
            upstreamHeaders["Content-Length"] = "\(body.count)"
        }
        upstreamHead.headers = upstreamHeaders.nio

        // A DNS Spoofing match changes only the dial address; SNI and the captured
        // request keep naming the host the client asked for.
        if let spoof = engine.dnsOverride(for: resolved.host), spoof.isActionable {
            recorder.markDNSSpoofed(rule: spoof.displayName, target: spoof.targetHost)
        }

        engine.connectUpstream(
            host: resolved.host,
            port: resolved.port,
            useTLS: resolved.isTLS,
            serverHostname: resolved.host
        ) { upstreamChannel in
            upstreamChannel.pipeline.addHandler(HTTPRequestEncoder(), name: ProxyEngine.HandlerName.upstreamEncoder)
                .flatMap {
                    // No `.forwardBytes`: a `101` cannot be relayed onto an h2 stream
                    // (the relay refuses it), so there is nothing to hand forward.
                    upstreamChannel.pipeline.addHandler(
                        ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes)),
                        name: ProxyEngine.HandlerName.upstreamDecoder
                    )
                }
                .flatMap {
                    upstreamChannel.pipeline.addHandler(
                        UpstreamH1ToH2Relay(
                            clientChannel: channel,
                            streamID: streamID,
                            recorder: recorder,
                            engine: engine,
                            host: resolved.host,
                            throttle: stream.throttle,
                            breakpointRule: stream.breakpointRule,
                            requestForBreakpoint: request,
                            breakpoints: engine.breakpoints,
                            onEnded: { [weak self] in
                                channel.eventLoop.execute { self?.completeStream(streamID) }
                            }
                        ),
                        name: ProxyEngine.HandlerName.upstream
                    )
                }
        }.flatMap { upstreamChannel -> EventLoopFuture<Void> in
            // The dial completes on the upstream channel's loop; the stream table is
            // touched only on the client channel's. A stream that vanished in between
            // (the client reset it) gets its dial closed instead of a response nobody
            // will read.
            channel.eventLoop.submit {
                guard let stream = self.streams[streamID], !stream.isDead else { return false }
                self.streams[streamID]?.upstream = upstreamChannel
                return true
            }.flatMap { alive -> EventLoopFuture<Void> in
                guard alive else {
                    upstreamChannel.close(promise: nil)
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                upstreamChannel.write(NIOAny(HTTPClientRequestPart.head(upstreamHead)), promise: nil)
                if !body.isEmpty {
                    var buffer = upstreamChannel.allocator.buffer(capacity: body.count)
                    buffer.writeBytes(body)
                    upstreamChannel.write(NIOAny(HTTPClientRequestPart.body(.byteBuffer(buffer))), promise: nil)
                }
                return upstreamChannel.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)))
            }
        }.whenFailure { error in
            engine.emit(.diagnostic("upstream connect failed [\(resolved.host):\(resolved.port)]: \(error)"))
            recorder.fail("\(error)")
            self.respondError(streamID, status: .badGateway, message: "Upstream error: \(error)", reset: false)
        }
    }

    private func resolveRequestBreakpoint(
        streamID: HTTP2StreamID,
        originalRequest: HTTPRequest,
        bpRule: BreakpointRule,
        resolution: BreakpointResolution
    ) {
        guard let engine, var stream = streams[streamID], !stream.isDead, let recorder = stream.recorder else { return }
        stream.activeBreakpointID = nil

        switch resolution {
        case .abort:
            streams[streamID] = stream
            resetStream(streamID, reason: "Aborted at breakpoint", errorCode: .cancel, notify: true)

        case .respond(let mock):
            stream.isLocallyServed = true
            streams[streamID] = stream
            recorder.recordBreakpointedResponse(mock, source: bpRule.displayName)
            writeSynthesizedResponse(
                streamID,
                response: mock,
                source: bpRule.displayName,
                delay: 0,
                blocked: false,
                recordsLocally: false,
                recorder: recorder
            )

        case .resumeRequest(let edited):
            stream.didPassRequestBreakpoint = true
            stream.body = edited.body
            if edited != originalRequest {
                recorder.replaceRequest(edited)
                stream.resolved = ResolvedTarget(
                    scheme: edited.scheme,
                    host: edited.host,
                    port: edited.port,
                    path: edited.path,
                    isIntercepted: false
                )
                stream.throttle = engine.throttleResolution(for: edited)
                stream.breakpointRule = engine.breakpointMatch(for: edited) ?? bpRule
            }
            if let verdict = engine.resolution(for: edited) {
                switch verdict {
                case .served(let res):
                    stream.isLocallyServed = true
                    streams[streamID] = stream
                    scheduleLocalServe(streamID, response: res.response, source: res.sourceDescription, delay: res.delay, recorder: recorder)
                    return
                case .blocked(let res):
                    stream.isLocallyServed = true
                    streams[streamID] = stream
                    scheduleBlockedServe(streamID, response: res.response, source: res.sourceDescription, recorder: recorder)
                    return
                case .remapped(let res):
                    recorder.markRemapped(res)
                    stream.resolved = HTTPForwardHandler.remappedTarget(res, fallback: stream.resolved!)
                    stream.keepsOriginalHost = res.keepsOriginalHost
                case .unusable(let ruleName, let reason):
                    engine.emit(.diagnostic("rule \"\(ruleName)\" skipped: \(reason)"))
                }
            }
            streams[streamID] = stream
            forwardRequest(streamID: streamID)

        default:
            stream.didPassRequestBreakpoint = true
            streams[streamID] = stream
            forwardRequest(streamID: streamID)
        }
    }

    // MARK: - CONNECT tunnels (RFC 7540 §8.3)

    private func openTunnel(streamID: HTTP2StreamID, headers: HTTP2Frame.FramePayload.Headers, engine: ProxyEngine) -> Stream? {
        let authority = headers.headers[":authority"].first
        guard let authority, let target = TargetParser.resolveConnectTarget(authority), !target.host.isEmpty else {
            return refuseStream(streamID, status: .badRequest, reason: "Invalid CONNECT target: \(authority ?? "")")
        }

        if engine.sslProxyingPolicy.shouldDecrypt(host: target.host) {
            // Decryption would mean running a TLS handshake inside this stream's DATA
            // frames. No known client needs CONNECT over h2c (#98), so the tunnel is
            // refused with the reason rather than half-supported silently.
            engine.emit(.diagnostic("CONNECT over h2 to \(target.host):\(target.port) refused: the host is decryption-enabled and the h2 client leg cannot MITM inside a DATA stream (#98)"))
            return refuseStream(streamID, status: .notImplemented, reason: "CONNECT over h2 is not supported for decryption-enabled hosts")
        }
        return .tunnel(to: target)
    }

    /// Open the raw upstream side of a CONNECT tunnel and answer the stream with the
    /// h2 `200` that starts it. From here the stream's DATA frames and the upstream's
    /// bytes cross verbatim, in both directions.
    private func establishTunnel(streamID: HTTP2StreamID) {
        guard let engine, let channel = clientChannel, let target = streams[streamID]?.tunnelTarget else { return }

        engine.connectUpstream(
            host: target.host,
            port: target.port,
            useTLS: false,
            serverHostname: target.host
        ) { upstreamChannel in
            upstreamChannel.pipeline.addHandler(
                TunnelDataRelay(
                    clientChannel: channel,
                    streamID: streamID,
                    onClosed: { [weak self] in
                        // The tunnel's upstream end is the tunnel's end: reset the
                        // stream so the client stops waiting on it.
                        channel.eventLoop.execute {
                            self?.resetStream(streamID, reason: "tunnel upstream closed", errorCode: .connectError, notify: true)
                        }
                    }
                ),
                name: ProxyEngine.HandlerName.relay
            )
        }.flatMap { upstreamChannel -> EventLoopFuture<Void> in
            channel.eventLoop.submit {
                guard let stream = self.streams[streamID], !stream.isDead else { return false }
                self.streams[streamID]?.upstream = upstreamChannel
                return true
            }.flatMap { alive -> EventLoopFuture<Void> in
                guard alive else {
                    upstreamChannel.close(promise: nil)
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                // The tunnel is open: h2 CONNECT answers with a bare `200`, and the
                // DATA frames that follow are the tunnel's bytes both ways.
                let promise = channel.eventLoop.makePromise(of: Void.self)
                promise.futureResult.whenFailure { error in
                    engine.emit(.diagnostic("h2 client leg dropped the CONNECT answer for stream \(streamID): \(error)"))
                }
                channel.writeAndFlush(NIOAny(HTTP2Frame(
                    streamID: streamID,
                    payload: .headers(.init(headers: Self.responseHead(statusCode: 200), endStream: false))
                )), promise: promise)
                return promise.futureResult
            }
        }.whenFailure { error in
            engine.emit(.diagnostic("CONNECT over h2 to \(target.host):\(target.port) failed: \(error)"))
            channel.eventLoop.execute {
                self.resetStream(streamID, reason: "tunnel upstream connect failed: \(error)", errorCode: .connectError, notify: true)
            }
        }
    }

    // MARK: - Map Local

    /// Schedule a synthesized response, after the rule's delay, mirroring the decode
    /// relay's synthesis (#83): correct h2 framing with a `Content-Length` that matches
    /// the DATA actually sent.
    ///
    /// The write is always dispatched, never run inline: `openStream` is in the middle of
    /// building the stream, and a zero-delay serve must not write under it — the same
    /// discipline the decode relay's `scheduleLocalServe` follows.
    private func scheduleLocalServe(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        delay: TimeInterval,
        recorder: FlowRecorder
    ) {
        guard let channel = clientChannel else { return }
        let write: @Sendable () -> Void = { [weak self] in
            self?.writeSynthesizedResponse(streamID, response: response, source: source, delay: delay, blocked: false, recorder: recorder)
        }
        if delay > 0 {
            channel.eventLoop.scheduleTask(in: .milliseconds(Int64(delay * 1000)), write)
        } else {
            channel.eventLoop.execute(write)
        }
    }

    /// Refuse a request a Block rule matched. No delay, and the flow is recorded as
    /// blocked so the inspector names the rule rather than showing a bare 403.
    private func scheduleBlockedServe(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        recorder: FlowRecorder
    ) {
        guard let channel = clientChannel else { return }
        channel.eventLoop.execute { [weak self] in
            self?.writeSynthesizedResponse(streamID, response: response, source: source, delay: 0, blocked: true, recorder: recorder)
        }
    }

    private func writeSynthesizedResponse(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        delay: TimeInterval,
        blocked: Bool,
        recordsLocally: Bool = true,
        recorder: FlowRecorder
    ) {
        guard let stream = streams[streamID], !stream.isDead else { return }
        let method = recorder.current.request.method
        streams[streamID]?.isDead = true

        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)
        let suppressBody = method.caseInsensitiveCompare("HEAD") == .orderedSame

        let headers = HPACKHeaders(
            statusCode: response.statusCode,
            headers: response.headers,
            contentLength: forbidsBody ? nil : response.body.count
        )
        writeFrame(HTTP2Frame(
            streamID: streamID,
            payload: .headers(.init(headers: headers, endStream: suppressBody || forbidsBody))
        ))
        if !suppressBody, !forbidsBody, !response.body.isEmpty {
            var buffer = ByteBufferAllocator().buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            writeFrame(HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(buffer), endStream: true))
            ))
        }

        // The capture records what the client saw, and the client saw h2: the mapped
        // response is tagged `HTTP/2` the way origin responses are (#82), whatever
        // version the mapped file itself carried.
        if recordsLocally {
            var recorded = response
            recorded.httpVersion = "HTTP/2"
            if blocked {
                recorder.recordBlocked(recorded, source: source)
            } else {
                recorder.serveLocal(recorded, source: source, delay: delay)
            }
        }

        streams.removeValue(forKey: streamID)
    }

    // MARK: - Stream lifecycle

    /// The client reset the stream: the flow fails, the upstream goes away, and no
    /// response is ever written for it.
    private func clientResetStream(_ streamID: HTTP2StreamID) {
        guard let stream = streams.removeValue(forKey: streamID) else { return }
        if let pauseID = stream.activeBreakpointID {
            engine?.breakpoints.cancel(id: pauseID)
        }
        stream.recorder?.fail("h2 stream reset by client")
        stream.upstream?.close(promise: nil)
    }

    /// Reset a stream on the client's behalf — its upstream ended, its tunnel failed,
    /// or its request was refused — and retire it.
    private func resetStream(_ streamID: HTTP2StreamID, reason: String, errorCode: HTTP2ErrorCode, notify: Bool) {
        guard let stream = streams.removeValue(forKey: streamID) else { return }
        if let pauseID = stream.activeBreakpointID {
            engine?.breakpoints.cancel(id: pauseID)
        }
        stream.recorder?.fail(reason)
        stream.upstream?.close(promise: nil)
        if notify {
            writeFrame(HTTP2Frame(streamID: streamID, payload: .rstStream(errorCode)))
        }
    }

    /// The upstream relay finished the exchange; nothing more can happen on the stream.
    private func completeStream(_ streamID: HTTP2StreamID) {
        guard let stream = streams.removeValue(forKey: streamID) else { return }
        // The relay closed its own channel; a late RST from the client for a stream no
        // longer in the table is swallowed like any other frame for a dead stream.
        stream.upstream?.close(promise: nil)
    }

    private func failStreamsAbove(_ lastStreamID: HTTP2StreamID, reason: String) {
        // The client is shutting down the connection: it will not process anything
        // above `lastStreamID`, so those streams can never finish now.
        let refused = streams.filter { $0.key > lastStreamID }.map(\.key)
        for streamID in refused {
            guard let stream = streams.removeValue(forKey: streamID) else { continue }
            if let pauseID = stream.activeBreakpointID {
                engine?.breakpoints.cancel(id: pauseID)
            }
            stream.recorder?.fail(reason)
            stream.upstream?.close(promise: nil)
        }
    }

    private func endConnection(_ reason: String) {
        guard !connectionEnded else { return }
        connectionEnded = true
        for (_, stream) in streams {
            if let pauseID = stream.activeBreakpointID {
                engine?.breakpoints.cancel(id: pauseID)
            }
            if !stream.isDead {
                stream.recorder?.fail(reason)
            }
            stream.upstream?.close(promise: nil)
        }
        streams.removeAll()
    }

    // MARK: - Error responses

    /// Refuse a request: an error response on the stream, a `RST_STREAM` to stop the
    /// client sending more, and a dead table entry so the remaining frames are
    /// swallowed. Returns nil — the refusal supplies the stream state itself.
    private func refuseStream(_ streamID: HTTP2StreamID, status: HTTPResponseStatus, reason: String, diagnostic: String? = nil) -> Stream? {
        if let diagnostic {
            engine?.emit(.diagnostic(diagnostic))
        }
        respondError(streamID, status: status, message: reason, reset: true)
        return nil
    }

    /// Answer a stream with a plain-text error. Safe from any thread; marks the stream
    /// dead so neither a duplicate answer nor the rest of a rejected upload is parsed.
    private func respondError(_ streamID: HTTP2StreamID, status: HTTPResponseStatus, message: String, reset: Bool) {
        guard let channel = clientChannel else { return }
        let write: @Sendable () -> Void = { [weak self] in
            self?.writeErrorResponse(streamID, status: status, message: message, reset: reset)
        }
        if channel.eventLoop.inEventLoop {
            write()
        } else {
            channel.eventLoop.execute(write)
        }
    }

    private func writeErrorResponse(_ streamID: HTTP2StreamID, status: HTTPResponseStatus, message: String, reset: Bool) {
        if let stream = streams[streamID] {
            guard !stream.isDead else { return }
            streams[streamID]?.isDead = true
        } else {
            var dead = Stream(recorder: nil, resolved: nil)
            dead.isDead = true
            streams[streamID] = dead
        }

        let text = message + "\n"
        var headers = HPACKHeaders()
        headers.add(name: ":status", value: "\(status.code)")
        headers.add(name: "content-type", value: "text/plain; charset=utf-8")
        headers.add(name: "content-length", value: "\(text.utf8.count)")
        writeFrame(HTTP2Frame(streamID: streamID, payload: .headers(.init(headers: headers, endStream: false))))

        var buffer = ByteBufferAllocator().buffer(capacity: text.utf8.count)
        buffer.writeString(text)
        writeFrame(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(buffer), endStream: true))))

        // After END_STREAM a reset is the "stop sending" the oversized-upload case
        // needs; for a client that already finished its request it is a no-op.
        if reset {
            writeFrame(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel)))
        }
    }

    // MARK: - Frame writes

    private static func responseHead(statusCode: Int) -> HPACKHeaders {
        var headers = HPACKHeaders()
        headers.add(name: ":status", value: "\(statusCode)")
        return headers
    }

    /// Write an h2 frame to the client with the failure contained: a frame racing the
    /// client's cancel is reported as a diagnostic, never as a pipeline error that
    /// would tear the whole connection down.
    private func writeFrame(_ frame: HTTP2Frame) {
        guard let channel = clientChannel else { return }
        let promise = channel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { [weak self] error in
            self?.engine?.emit(.diagnostic("h2 client leg dropped a frame for stream \(frame.streamID): \(error)"))
        }
        channel.writeAndFlush(NIOAny(frame), promise: promise)
    }
}

/// Relays one upstream HTTP/1.1 response back onto its h2 stream (#98).
///
/// Lives on the upstream channel (one per request), maps the response parts into
/// HEADERS/DATA/trailer frames written through thread-safe `Channel` methods, and
/// closes the upstream once the response ends — the same per-request upstream
/// discipline as the HTTP/1.1 direct path. A failure resets its stream, never the
/// client connection.
///
/// Shared with the decoded-tunnel Map Remote path, which gives one remapped stream its
/// own upstream dial on an otherwise pass-through connection.
final class UpstreamH1ToH2Relay: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart

    private let clientChannel: Channel
    private let streamID: HTTP2StreamID
    private let recorder: FlowRecorder
    private weak var engine: ProxyEngine?
    private let host: String
    /// Hops the stream's retirement back to the client leg's handler.
    private let onEnded: () -> Void
    private var finished = false
    /// The throttling profile that matched this stream, if any. Pacing happens on the
    /// client leg's loop, where the DATA frames are written and the bucket lives.
    private let throttle: ThrottlingResolution?
    /// The bucket's rate state. Only touched on the client leg's loop.
    private var bucket: TokenBucket?
    /// The latency hold is paid once, on the head, so a slow link's delay is not charged
    /// again for every frame.
    private var latencyApplied = false
    /// Frames that arrived while a paced write was in flight, oldest first.
    private var pending: [HTTP2Frame.FramePayload] = []
    private var isPacingPending = false
    /// The pending wake-up for a paced write, cancelled if the stream dies first.
    private var scheduledWrite: Scheduled<Void>?
    /// Response breakpoint state: when set, the response is buffered until `.end` and
    /// paused before writing HPACK frames to `clientChannel`.
    private let breakpointRule: BreakpointRule?
    private let requestForBreakpoint: HTTPRequest?
    private weak var breakpoints: BreakpointController?
    private var heldResponseHead: HTTPResponseHead?
    private var heldResponseBody = Data()

    init(
        clientChannel: Channel,
        streamID: HTTP2StreamID,
        recorder: FlowRecorder,
        engine: ProxyEngine?,
        host: String,
        throttle: ThrottlingResolution? = nil,
        breakpointRule: BreakpointRule? = nil,
        requestForBreakpoint: HTTPRequest? = nil,
        breakpoints: BreakpointController? = nil,
        onEnded: @escaping () -> Void
    ) {
        self.clientChannel = clientChannel
        self.streamID = streamID
        self.recorder = recorder
        self.engine = engine
        self.host = host
        self.throttle = throttle
        self.breakpointRule = breakpointRule
        self.requestForBreakpoint = requestForBreakpoint
        self.breakpoints = breakpoints
        self.onEnded = onEnded
    }

    private var holdsResponseForBreakpoint: Bool {
        breakpointRule?.breakOnResponse == true && breakpoints != nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            if head.status.code == 101 {
                // h2 has no `101`: an upgrade seen from the h1 upstream cannot be
                // relayed onto an h2 stream (RFC 8441 is #97 and stays deferred).
                fail("WebSocket upgrades cannot be relayed onto an h2 client leg (#98)")
                context.close(promise: nil)
                return
            }
            recorder.responseHead(HTTPResponse(
                statusCode: Int(head.status.code),
                httpVersion: "HTTP/2",
                headers: FlowKit.HTTPHeaders(nio: head.headers),
                body: Data()
            ))
            if holdsResponseForBreakpoint,
               !FlowRecorder.isStreamingResponse(headers: FlowKit.HTTPHeaders(nio: head.headers)) {
                heldResponseHead = head
                return
            }
            // Connection-scoped h1 framing fields have no place in an h2 header block
            // (RFC 7540 §8.1.2.2); everything else crosses with its h1 spelling
            // lowercased, `Content-Length` included when the upstream declared one.
            var block = HPACKHeaders()
            block.add(name: ":status", value: "\(head.status.code)")
            for header in head.headers {
                let name = header.name.lowercased()
                if HTTP2ForbiddenHeaders.contains(name) { continue }
                block.add(name: name, value: header.value)
            }
            enqueue(.headers(.init(headers: block, endStream: false)))

        case .body(let buffer):
            recorder.appendResponseBody(buffer.data)
            if heldResponseHead != nil {
                heldResponseBody.append(buffer.data)
                return
            }
            enqueue(.data(.init(data: .byteBuffer(buffer), endStream: false)))

        case .end(let trailers):
            guard !finished else { return }
            finished = true
            if let heldResponseHead, let bpRule = breakpointRule, bpRule.breakOnResponse, let breakpoints {
                context.close(promise: nil)
                let response = HTTPResponse(
                    statusCode: Int(heldResponseHead.status.code),
                    httpVersion: "HTTP/2",
                    headers: FlowKit.HTTPHeaders(nio: heldResponseHead.headers),
                    body: heldResponseBody
                )
                recorder.markBreakpointed(bpRule.displayName)
                let req = requestForBreakpoint ?? recorder.current.request
                let clientChannel = self.clientChannel
                let streamID = self.streamID
                let recorder = self.recorder
                let engine = self.engine
                let host = self.host
                let onEnded = self.onEnded
                let pauseID = breakpoints.pauseResponse(
                    flowID: recorder.id,
                    ruleName: bpRule.displayName,
                    request: req,
                    response: response
                ) { resolution in
                    clientChannel.eventLoop.execute {
                        switch resolution {
                        case .abort:
                            recorder.fail("Aborted at breakpoint")
                            let promise = clientChannel.eventLoop.makePromise(of: Void.self)
                            promise.futureResult.whenFailure { _ in }
                            clientChannel.writeAndFlush(
                                NIOAny(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel))),
                                promise: promise
                            )
                            onEnded()
                        case .resumeResponse(let edited), .respond(let edited):
                            recorder.replaceResponse(edited)
                            recorder.complete()
                            Self.writeHeldH2Response(
                                edited,
                                to: clientChannel,
                                streamID: streamID,
                                suppressBody: req.method.caseInsensitiveCompare("HEAD") == .orderedSame,
                                engine: engine,
                                host: host
                            )
                            onEnded()
                        default:
                            recorder.replaceResponse(response)
                            recorder.complete()
                            Self.writeHeldH2Response(
                                response,
                                to: clientChannel,
                                streamID: streamID,
                                suppressBody: req.method.caseInsensitiveCompare("HEAD") == .orderedSame,
                                engine: engine,
                                host: host
                            )
                            onEnded()
                        }
                    }
                }
                clientChannel.closeFuture.whenComplete { [weak breakpoints] _ in
                    breakpoints?.cancel(id: pauseID)
                }
                return
            }
            var finalPayload: HTTP2Frame.FramePayload
            if let trailers, trailers.count > 0 {
                var block = HPACKHeaders()
                for header in trailers {
                    let name = header.name.lowercased()
                    if HTTP2ForbiddenHeaders.contains(name) { continue }
                    block.add(name: name, value: header.value)
                }
                recorder.appendResponseTrailers(FlowKit.HTTPHeaders(nio: trailers))
                finalPayload = .headers(.init(headers: block, endStream: true))
            } else {
                // An empty DATA frame with END_STREAM closes the stream cleanly for
                // every response shape, including 204 and HEAD.
                finalPayload = .data(.init(data: .byteBuffer(clientChannel.allocator.buffer(capacity: 0)), endStream: true))
            }
            recorder.complete()
            if throttleApplies {
                // The end frame and the drain bookkeeping must be queued together: if the
                // frame drained first the queue would look empty with nothing left to
                // signal the close. `onEnded`, the stream retirement and the upstream
                // close all wait until the last frame is out.
                clientChannel.eventLoop.execute {
                    self.awaitingDrain = true
                    self.pendingContext = context
                    self.pending.append(finalPayload)
                    self.drainOnClientLoop()
                }
            } else {
                enqueue(finalPayload)
                onEnded()
                context.close(promise: nil)
            }
        }
    }

    /// True once the response's end has been read but its last frame has not yet gone.
    private var awaitingDrain = false
    /// The upstream context to close once the last frame is out.
    private var pendingContext: ChannelHandlerContext?

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        guard !finished else {
            context.close(promise: nil)
            return
        }
        finished = true
        engine?.emit(.diagnostic("upstream error [\(host)]: \(error)"))
        fail("\(error)")
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        // Whatever the pacing queue still holds belongs to a stream that will never be
        // read from again; drop it and its pending wake-up so nothing fires on a loop
        // that is shutting down.
        clientChannel.eventLoop.execute {
            self.scheduledWrite?.cancel()
            self.scheduledWrite = nil
            self.pending.removeAll()
        }
        guard !finished else { return }
        finished = true
        fail("upstream closed before the response completed")
    }

    // MARK: - Pacing

    /// Hand a frame to the pacing queue. Without a profile it goes out at once; with one
    /// it waits its turn behind the frames before it.
    ///
    /// The queue and the bucket live on the client leg's loop, so every frame — paced or
    /// not — is enqueued there. The handler itself runs on the upstream's loop and never
    /// touches the queue from it.
    private func enqueue(_ payload: HTTP2Frame.FramePayload) {
        guard throttleApplies else {
            // No profile: write straight through on the caller's loop, as before.
            write(payload)
            return
        }
        clientChannel.eventLoop.execute {
            self.pending.append(payload)
            self.drainOnClientLoop()
        }
    }

    private var throttleApplies: Bool {
        guard let throttle else { return false }
        return !throttle.profile.isPassthrough
    }

    /// Runs on the client leg's loop, where the bucket and the queue live.
    private func drainOnClientLoop() {
        guard !isPacingPending else { return }
        guard let throttle else {
            // No profile: every queued frame goes out at once, then the end bookkeeping.
            let all = pending
            pending.removeAll()
            for payload in all { write(payload) }
            deliverEndIfReady()
            return
        }
        guard !pending.isEmpty else {
            deliverEndIfReady()
            return
        }

        if bucket == nil {
            bucket = TokenBucket(
                downBytesPerSecond: throttle.profile.downBytesPerSecond,
                upBytesPerSecond: throttle.profile.upBytesPerSecond,
                eventLoop: clientChannel.eventLoop
            )
        }

        // The latency hold is paid once, before the head goes out.
        if !latencyApplied && throttle.profile.hasLatency {
            latencyApplied = true
            isPacingPending = true
            scheduledWrite = clientChannel.eventLoop.scheduleTask(
                in: .milliseconds(Int64(throttle.profile.latencyMilliseconds))
            ) {
                self.bucket?.resetClock()
                self.isPacingPending = false
                self.drainOnClientLoop()
            }
            return
        }

        let payload = pending.removeFirst()
        // Only DATA frames carry a body; a header block or an empty end frame costs
        // nothing and should not wait for tokens the way a body legitimately does.
        var bytes = 0
        if case .data(let data) = payload, case .byteBuffer(let buffer) = data.data {
            bytes = buffer.readableBytes
        }
        let delay = bucket?.delayForWriting(bytes, direction: .download) ?? .nanoseconds(0)

        if delay.nanoseconds > 0 {
            isPacingPending = true
            scheduledWrite = clientChannel.eventLoop.scheduleTask(in: delay) {
                self.isPacingPending = false
                self.write(payload)
                self.drainOnClientLoop()
            }
        } else {
            write(payload)
            drainOnClientLoop()
        }
    }

    /// Close the upstream once the response's last frame is out.
    private func deliverEndIfReady() {
        guard awaitingDrain else { return }
        awaitingDrain = false
        onEnded()
        // `pendingContext` belongs to the upstream channel, whose loop is not this one;
        // closing it must hop back there rather than touch it from the client leg.
        if let context = pendingContext {
            context.eventLoop.execute { context.close(promise: nil) }
        }
        pendingContext = nil
    }

    // MARK: - Lifetime

    private func fail(_ message: String) {
        recorder.fail(message)
        // The queue, the bucket and the scheduled wake-up all live on the client leg's
        // loop; tearing them down from the upstream's loop would race them.
        clientChannel.eventLoop.execute { self.reset() }
    }

    private func reset() {
        scheduledWrite?.cancel()
        scheduledWrite = nil
        pending.removeAll()
        awaitingDrain = false
        pendingContext = nil
        let promise = clientChannel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { _ in }
        clientChannel.writeAndFlush(NIOAny(HTTP2Frame(streamID: streamID, payload: .rstStream(.internalError))), promise: promise)
        onEnded()
    }

    /// Write one frame to the client leg. Safe from either loop: NIO's `write` is
    /// thread-safe, and the promise is only used for diagnostics.
    private func write(_ payload: HTTP2Frame.FramePayload) {
        let promise = clientChannel.eventLoop.makePromise(of: Void.self)
        // A response racing the client's cancel is contained here — NIOHTTP2Handler
        // reports an unsent frame on the write promise, never the pipeline.
        promise.futureResult.whenFailure { [weak self] error in
            self?.engine?.emit(.diagnostic("h2 client leg dropped a response frame [\(self?.host ?? "-")]: \(error)"))
        }
        clientChannel.writeAndFlush(NIOAny(HTTP2Frame(streamID: streamID, payload: payload)), promise: promise)
    }

    private static func writeHeldH2Response(
        _ response: HTTPResponse,
        to clientChannel: Channel,
        streamID: HTTP2StreamID,
        suppressBody: Bool,
        engine: ProxyEngine?,
        host: String
    ) {
        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)
        let headers = HPACKHeaders(
            statusCode: response.statusCode,
            headers: response.headers,
            contentLength: forbidsBody ? nil : response.body.count
        )
        let writeFrame: (HTTP2Frame.FramePayload) -> Void = { payload in
            let promise = clientChannel.eventLoop.makePromise(of: Void.self)
            promise.futureResult.whenFailure { [weak engine] error in
                engine?.emit(.diagnostic("h2 client leg dropped a response frame [\(host)]: \(error)"))
            }
            clientChannel.writeAndFlush(NIOAny(HTTP2Frame(streamID: streamID, payload: payload)), promise: promise)
        }
        writeFrame(.headers(.init(headers: headers, endStream: suppressBody || forbidsBody)))
        if !suppressBody, !forbidsBody, !response.body.isEmpty {
            var buffer = clientChannel.allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            writeFrame(.data(.init(data: .byteBuffer(buffer), endStream: true)))
        }
    }
}

/// Relays one direction of a CONNECT-over-h2 tunnel: the upstream's raw bytes become
/// DATA frames on the tunnel stream (#98).
///
/// The other direction is `HTTP2ProxyHandler` itself, which forwards the stream's DATA
/// frames to the upstream channel. When the upstream ends, the tunnel does too: the
/// client's stream is reset and the handler retires it.
private final class TunnelDataRelay: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let clientChannel: Channel
    private let streamID: HTTP2StreamID
    private let onClosed: () -> Void
    private var closed = false

    init(clientChannel: Channel, streamID: HTTP2StreamID, onClosed: @escaping () -> Void) {
        self.clientChannel = clientChannel
        self.streamID = streamID
        self.onClosed = onClosed
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        let promise = clientChannel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { _ in }
        clientChannel.writeAndFlush(NIOAny(HTTP2Frame(
            streamID: streamID,
            payload: .data(.init(data: .byteBuffer(buffer), endStream: false))
        )), promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
        reportClosed()
    }

    func channelInactive(context: ChannelHandlerContext) {
        reportClosed()
    }

    private func reportClosed() {
        guard !closed else { return }
        closed = true
        let promise = clientChannel.eventLoop.makePromise(of: Void.self)
        promise.futureResult.whenFailure { _ in }
        clientChannel.writeAndFlush(NIOAny(HTTP2Frame(streamID: streamID, payload: .rstStream(.connectError))), promise: promise)
        onClosed()
    }
}
