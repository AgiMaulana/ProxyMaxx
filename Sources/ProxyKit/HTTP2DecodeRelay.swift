import Foundation
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOHPACK
import FlowKit
import RuleKit

/// Per-connection capture state: one `FlowRecorder` per stream, keyed by stream ID.
///
/// Frames from different streams interleave on one connection, so the key — not the
/// arrival order — decides which flow a frame belongs to, and each stream keeps its own
/// request/response sequencing. Header blocks arrive HPACK-decoded (`HTTP2FrameRelay`'s
/// `onFrame` hook hands them over); the pseudo-headers become the request/response
/// fields here, and bodies are capped by the same configuration the HTTP/1.1 capture
/// uses.
///
/// With a Map Local resolver bound (#83), a stream whose request HEADERS match a rule
/// is answered locally: the relay is told to keep that stream's frames from ever
/// reaching the origin, and a synthesized response — correct h2 framing, a
/// `Content-Length` that matches the DATA the proxy actually sends — is written onto
/// the client leg after the rule's delay.
///
/// Hardening (#84): GOAWAY closes out the streams the sender refused instead of leaving
/// them hanging until the connection dies; a server push is refused on the origin leg
/// (`RST_STREAM` for the promised stream) and its frames never reach the client leg,
/// which never saw the `PUSH_PROMISE`; and a stream is dropped from the dictionary the
/// moment it completes, so a long-lived connection does not accumulate one recorder per
/// request it ever carried. The recorders are what hold bodies, and the flows they
/// emitted are already out of this object.
final class HTTP2StreamCapture: @unchecked Sendable {
    private struct Stream {
        let recorder: FlowRecorder
        var sawRequestHeaders = false
        var sawResponseHeaders = false
        var isComplete = false
        /// The request matched a Map Local rule; its frames stay on this side of the
        /// middle and the response is written by `serveLocally`.
        var isLocallyServed = false
        /// A Map Remote rule matched: this stream is answered by its own upstream dial
        /// to the rule's destination instead of the tunnel's origin. Its frames stay off
        /// the tunnel's origin leg entirely.
        var isRemapped = false
        /// The origin a remapped stream dials, consumed when the dial starts.
        var remapTarget: ResolvedTarget?
        /// The rule keeps the client's `Host`, so the destination is not named upstream.
        var keepsOriginalHost = false
        /// The request body bytes seen so far, held only on a remapped stream: its own
        /// dial needs the whole request before it can be replayed upstream.
        var body = Data()
        /// The remapped stream's upstream channel, closed when the stream ends.
        var upstream: Channel?
        /// The Network Throttling profile that matched this stream, applied by its
        /// upstream relay. Only meaningful on a remapped stream.
        var throttle: ThrottlingResolution?
        /// The scripting rule this stream matched, if any. Its request script already ran;
        /// its response script runs once the origin's response is complete.
        var scriptRule: ScriptRule?
        /// The breakpoint rule this stream matched, if any.
        var breakpointRule: BreakpointRule?
        /// Active breakpoint pause ID for this stream, cancelled on reset/close.
        var activeBreakpointID: UUID?
        /// True while the stream is buffering request frames for a request breakpoint.
        var isBreakpointedRequest = false
        var bufferedRequestFrames: [HTTP2Frame] = []
        /// A response script or response breakpoint matched: the origin's frames are held
        /// here instead of being relayed, and the edited response is written when ready.
        var holdsResponse = false
        var heldStatus: Int?
        var heldHeaders = FlowKit.HTTPHeaders()
        var heldBody = Data()
    }

    private let lock = NSLock()
    private var streams: [HTTP2StreamID: Stream] = [:]
    /// Streams this connection answered from a Map Local rule, kept after completion:
    /// a late reset the client sends for such a stream must never reach the origin,
    /// which never saw the stream at all. Client stream IDs only grow, so the set stays
    /// small on any real connection and is cleared when the connection ends.
    private var locallyServedStreamIDs: Set<HTTP2StreamID> = []
    /// Streams a Map Remote rule redirected to their own upstream. Kept for the same
    /// reason as `locallyServedStreamIDs`: their frames stay off the tunnel's origin leg
    /// even after the entry is retired.
    private var swallowsRemappedStreams: Set<HTTP2StreamID> = []
    /// Set once a server push has been refused; the diagnostic names the first one only,
    /// so a push-happy origin cannot flood the log.
    private var hasRefusedPush = false
    private let target: (host: String, port: Int)
    private let configuration: ProxyConfiguration
    private let clientApp: ClientApp?
    private let clientAddress: String?
    /// Whether the traffic was TLS-intercepted. False marks the h2c tunnel (#99): its
    /// streams are decoded in full visibility, but no TLS was ever terminated — the
    /// capture tag that separates them from the MITM leg's flows.
    private let isIntercepted: Bool
    /// Set for a Reverse Proxy listener, so every stream is tagged with the entry that
    /// served it exactly as the HTTP/1.1 inlet path tags its flows.
    private let inletSource: String?
    /// The client certificate the entry presented on the origin leg, named by file.
    private let inletClientIdentity: String?
    /// Rewrites a client frame on its way to the origin. The Reverse Proxy inlet uses
    /// it to name the upstream authority when the entry does not preserve the client's
    /// `Host`, mirroring the HTTP/1.1 path.
    private let clientFrameTransform: ((HTTP2Frame) -> HTTP2Frame)?
    /// The engine's number for the tunnel this capture observes. Every flow the capture
    /// emits carries it, so the streams one connection multiplexed group together in the
    /// UI (#96). Nil in fixtures and decoders that never knew the tunnel's number.
    private let connectionID: Int?
    private let resolution: ((HTTPRequest) -> ProxyEngine.ProxyVerdict?)?
    /// Runs the matched request script before any rule, exactly as the HTTP/1.1 path does.
    private let scriptRequest: ((HTTPRequest) -> ProxyEngine.ScriptDecision?)?
    /// Runs the matched response script over the whole response.
    private let scriptResponse: ((ScriptRule, HTTPRequest, HTTPResponse) -> HTTPResponse)?
    /// Matches a breakpoint rule for a request, if breakpoints are active.
    private let breakpointMatch: ((HTTPRequest) -> BreakpointRule?)?
    private let breakpoints: BreakpointController?
    /// Highest client stream ID already forwarded onto the origin h2 leg, used to avoid
    /// violating RFC 7540 ascending stream-ID order when resuming a paused stream.
    private var highestOriginStreamID: HTTP2StreamID = 0
    private let onDiagnostic: ((String) -> Void)?
    /// Resolves the Network Throttling profile for a stream's request. Only the remapped
    /// path can act on it here: those streams relay through an h1 upstream, where their
    /// bytes can be paced. A plain tunnel stream is relayed frame-for-frame between two h2
    /// legs with no byte-level seam to pace, so it is left unpaced (a documented gap, see
    /// the Network Throttling section of the README).
    private let throttle: ((HTTPRequest) -> ThrottlingResolution?)?
    private let onEmit: (Flow) -> Void
    /// Dials the remapped stream's own upstream. Supplied by the engine, because the
    /// capture has no event-loop group of its own. Nil disables Map Remote on this
    /// segment: a match then reports itself as unsupported instead of dialling.
    private let dialUpstream: ((
        _ target: ResolvedTarget,
        _ initializer: @escaping (Channel) -> EventLoopFuture<Void>
    ) -> EventLoopFuture<Channel>)?
    /// Bound once the client leg's pipeline is live; frames written here are encoded
    /// by the leg's `NIOHTTP2Handler`. Guarded by `lock`.
    private var sendToClient: ((HTTP2Frame) -> Void)?
    /// Bound once the origin leg is live; used to refuse server pushes on the leg that
    /// received them. Guarded by `lock`.
    private var sendToOrigin: ((HTTP2Frame) -> Void)?
    private var clientEventLoop: EventLoop?
    /// The client leg's channel, bound with the writer. A remapped stream writes its
    /// frames to the client through it and dials its own upstream from its loop.
    private var clientChannel: Channel?

    private let allocator = ByteBufferAllocator()

    /// How many streams the capture currently holds state for. Exposure is for the
    /// hardening fixtures (#84): the promise they pin is that a completed stream leaves
    /// no recorder behind.
    var trackedStreamCount: Int {
        lock.lock(); defer { lock.unlock() }
        return streams.count
    }

    init(
        target: (host: String, port: Int),
        configuration: ProxyConfiguration,
        clientApp: ClientApp?,
        clientAddress: String?,
        connectionID: Int? = nil,
        isIntercepted: Bool = true,
        inletSource: String? = nil,
        inletClientIdentity: String? = nil,
        clientFrameTransform: ((HTTP2Frame) -> HTTP2Frame)? = nil,
        resolution: ((HTTPRequest) -> ProxyEngine.ProxyVerdict?)? = nil,
        throttle: ((HTTPRequest) -> ThrottlingResolution?)? = nil,
        scriptRequest: ((HTTPRequest) -> ProxyEngine.ScriptDecision?)? = nil,
        scriptResponse: ((ScriptRule, HTTPRequest, HTTPResponse) -> HTTPResponse)? = nil,
        breakpointMatch: ((HTTPRequest) -> BreakpointRule?)? = nil,
        breakpoints: BreakpointController? = nil,
        dialUpstream: ((
            _ target: ResolvedTarget,
            _ initializer: @escaping (Channel) -> EventLoopFuture<Void>
        ) -> EventLoopFuture<Channel>)? = nil,
        onDiagnostic: ((String) -> Void)? = nil,
        onEmit: @escaping (Flow) -> Void
    ) {
        self.target = target
        self.configuration = configuration
        self.clientApp = clientApp
        self.clientAddress = clientAddress
        self.connectionID = connectionID
        self.isIntercepted = isIntercepted
        self.inletSource = inletSource
        self.inletClientIdentity = inletClientIdentity
        self.clientFrameTransform = clientFrameTransform
        self.resolution = resolution
        self.throttle = throttle
        self.scriptRequest = scriptRequest
        self.scriptResponse = scriptResponse
        self.breakpointMatch = breakpointMatch
        self.breakpoints = breakpoints
        self.dialUpstream = dialUpstream
        self.onDiagnostic = onDiagnostic
        self.onEmit = onEmit
    }

    /// Bind the client leg once its pipeline is live.
    ///
    /// `resumeTunnel` installs the decode stack before reads resume, so every request
    /// HEADERS this capture sees arrives after the writer exists.
    func bindClientWriter(channel: Channel) {
        lock.lock(); defer { lock.unlock() }
        sendToClient = { frame in channel.writeAndFlush(NIOAny(frame), promise: nil) }
        clientEventLoop = channel.eventLoop
        clientChannel = channel
    }

    /// Bind the origin leg so a refused server push can be answered with an
    /// `RST_STREAM` on the leg that received it. Binding happens before reads resume on
    /// the client leg, and an origin cannot push before some client request exists, so
    /// every `PUSH_PROMISE` arrives after this is set.
    func bindOriginWriter(channel: Channel) {
        lock.lock(); defer { lock.unlock() }
        let transform = clientFrameTransform
        sendToOrigin = { frame in
            channel.writeAndFlush(NIOAny(transform?(frame) ?? frame), promise: nil)
        }
    }

    /// The frame as the origin leg must see it. The relay applies this before writing
    /// to its peer; the breakpoint path writes through `sendToOrigin`, which applies
    /// the same rewrite.
    func frameForOrigin(_ frame: HTTP2Frame) -> HTTP2Frame {
        clientFrameTransform?(frame) ?? frame
    }

    // MARK: - Frame observation

    /// A frame decoded from the client leg: request heads, bodies, trailers, resets.
    func observeClientFrame(_ frame: HTTP2Frame) {
        switch frame.payload {
        case .headers(let headers):
            observeClientHeaders(frame.streamID, headers)
        case .data(let data):
            let bytes = Self.bodyBytes(data.data)
            lock.lock()
            withOpenStream(frame.streamID) { stream in
                stream.recorder.appendRequestBody(bytes)
                // A remapped or breakpointed stream keeps its body so it can be edited
                // or replayed on its own upstream dial.
                if stream.isRemapped || stream.isBreakpointedRequest {
                    stream.body.append(bytes)
                }
                if stream.isBreakpointedRequest {
                    stream.bufferedRequestFrames.append(frame)
                }
            }
            let fireBreakpoint = data.endStream && streams[frame.streamID]?.isBreakpointedRequest == true
            let fire = data.endStream && streams[frame.streamID]?.isRemapped == true && !fireBreakpoint
            lock.unlock()
            if fireBreakpoint {
                pauseRequestBreakpoint(frame.streamID)
            }
            if fire {
                startRemappedUpstream(frame.streamID)
            }
        case .rstStream:
            lock.lock()
            let pauseID = streams[frame.streamID]?.activeBreakpointID
            withOpenStream(frame.streamID) { stream in
                stream.recorder.fail("h2 stream reset by client")
                stream.isComplete = true
                stream.upstream?.close(promise: nil)
            }
            evictIfComplete(frame.streamID)
            lock.unlock()
            if let pauseID {
                breakpoints?.cancel(id: pauseID)
            }
        case .goAway(let goAway):
            // The client is shutting down the connection: it will not process anything
            // above `lastStreamID`. Those streams can never finish now, so they are
            // closed out immediately instead of hanging until the sockets die.
            failStreamsAbove(goAway.lastStreamID, reason: "h2 GOAWAY from client (\(goAway.errorCode)): stream not processed")
        default:
            break
        }
    }

    /// A frame decoded from the origin leg: response heads, bodies, trailers, resets.
    func observeOriginFrame(_ frame: HTTP2Frame) {
        switch frame.payload {
        case .headers(let headers):
            observeOriginHeaders(frame.streamID, headers)
        case .data(let data):
            var finishScripted = false
            lock.lock()
            if streams[frame.streamID]?.holdsResponse == true {
                streams[frame.streamID]?.heldBody.append(Self.bodyBytes(data.data))
                if data.endStream {
                    finishScripted = true
                }
                lock.unlock()
                if finishScripted { finishHeldResponse(frame.streamID) }
                return
            }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.appendResponseBody(Self.bodyBytes(data.data))
                if data.endStream {
                    stream.recorder.complete()
                    stream.isComplete = true
                }
            }
            lock.unlock()
            if data.endStream {
                evictIfComplete(frame.streamID)
            }
        case .rstStream:
            lock.lock(); defer { lock.unlock() }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.fail("h2 stream reset by origin")
                stream.isComplete = true
            }
            evictIfComplete(frame.streamID)
        case .goAway(let goAway):
            failStreamsAbove(goAway.lastStreamID, reason: "h2 GOAWAY from origin (\(goAway.errorCode)): stream not processed")
        case .pushPromise(let pushPromise):
            refusePush(pushPromise.pushedStreamID)
        default:
            break
        }
    }

    /// Every stream that never saw its response end is closed out as failed.
    ///
    /// Cleanly finished streams are untouched, so a tunnel that ends after a whole
    /// exchange does not grow a spurious error.
    func connectionEnded(_ reason: String) {
        lock.lock()
        var pauseIDs: [UUID] = []
        for (_, stream) in streams where !stream.isComplete {
            stream.recorder.fail(reason)
            if let pauseID = stream.activeBreakpointID {
                pauseIDs.append(pauseID)
            }
        }
        for (_, stream) in streams {
            stream.upstream?.close(promise: nil)
        }
        streams.removeAll()
        locallyServedStreamIDs.removeAll()
        swallowsRemappedStreams.removeAll()
        lock.unlock()
        for pauseID in pauseIDs {
            breakpoints?.cancel(id: pauseID)
        }
    }

    // MARK: - Stream bookkeeping

    /// Fail every tracked stream above `lastStreamID` and drop it — a stream the
    /// GOAWAY sender refuses can neither finish nor carry more traffic, and keeping its
    /// recorder alive would only leak it until the connection dies.
    private func failStreamsAbove(_ lastStreamID: HTTP2StreamID, reason: String) {
        lock.lock()
        var pauseIDs: [UUID] = []
        for (streamID, stream) in streams where streamID > lastStreamID {
            stream.recorder.fail(reason)
            stream.upstream?.close(promise: nil)
            if let pauseID = stream.activeBreakpointID {
                pauseIDs.append(pauseID)
            }
            streams.removeValue(forKey: streamID)
        }
        lock.unlock()
        for pauseID in pauseIDs {
            breakpoints?.cancel(id: pauseID)
        }
    }

    /// A completed stream leaves the dictionary: what it captured was emitted already,
    /// and a connection that lives for hours (a browser session, a gRPC channel)
    /// otherwise accumulates one recorder per request it ever carried (#84). Locally
    /// served and remapped streams leave their ID behind instead, so a late client reset
    /// for a stream the origin never saw is swallowed rather than relayed into a
    /// protocol error there.
    private func evictIfComplete(_ streamID: HTTP2StreamID) {
        guard let stream = streams[streamID], stream.isComplete else { return }
        if stream.isLocallyServed {
            locallyServedStreamIDs.insert(streamID)
        }
        if stream.isRemapped {
            swallowsRemappedStreams.insert(streamID)
            stream.upstream?.close(promise: nil)
        }
        streams.removeValue(forKey: streamID)
    }

    /// Refuse a server push: the promised stream gets an `RST_STREAM` on the origin leg
    /// so the origin stops encoding it, and every frame for it is consumed at the
    /// origin relay (the relay drops server-initiated stream frames outright). Nothing
    /// about the push ever reaches the client leg, whose handler never saw the
    /// `PUSH_PROMISE` — the one way a push would break the connection (#84).
    private func refusePush(_ pushedStreamID: HTTP2StreamID) {
        lock.lock()
        let send = sendToOrigin
        let announce = !hasRefusedPush
        hasRefusedPush = true
        lock.unlock()
        send?(HTTP2Frame(streamID: pushedStreamID, payload: .rstStream(.refusedStream)))
        if announce {
            onDiagnostic?("h2 server push from origin refused (stream \(pushedStreamID)); connection preserved")
        }
    }

    private func observeClientHeaders(_ streamID: HTTP2StreamID, _ headers: HTTP2Frame.FramePayload.Headers) {
        lock.lock()

        if var stream = streams[streamID], stream.sawRequestHeaders {
            // Trailers: fold into the captured request headers.
            stream.recorder.appendRequestTrailers(FlowKit.HTTPHeaders(hpack: headers.headers))
            if stream.isBreakpointedRequest {
                stream.bufferedRequestFrames.append(HTTP2Frame(streamID: streamID, payload: .headers(headers)))
            }
            let fireBreakpoint = headers.endStream && stream.isBreakpointedRequest
            streams[streamID] = stream
            lock.unlock()
            if fireBreakpoint {
                pauseRequestBreakpoint(streamID)
            }
            return
        }

        var pauseAtEnd = false
        if streams[streamID] == nil {
            let request = Self.makeRequest(from: headers.headers, target: target)
            var timing = FlowTiming()
            timing.requestSent = Date()
            let recorder = FlowRecorder(
                flow: Flow(
                    request: request,
                    timing: timing,
                    isIntercepted: isIntercepted,
                    clientApp: clientApp,
                    clientAddress: clientAddress,
                    connectionID: connectionID
                ),
                configuration: configuration,
                onEmit: onEmit
            )
            if let inletSource {
                recorder.markInlet(inletSource, clientIdentity: inletClientIdentity)
            }
            var stream = Stream(recorder: recorder)
            // Throttling is resolved beside the verdict, so a locally served or blocked
            // stream is never paced and a remapped one carries its profile to its relay.
            stream.throttle = throttle?(request)
            // Scripting first, before any rule, matching the HTTP/1.1 precedence.
            var effectiveRequest = request
            if let decision = scriptRequest?(request) {
                stream.scriptRule = decision.rule
                recorder.markScripted(decision.rule.displayName)
                if let answer = decision.answer {
                    stream.isLocallyServed = true
                    if sendToClient != nil, clientEventLoop != nil {
                        scheduleScriptedServe(
                            streamID,
                            response: answer,
                            source: decision.rule.displayName,
                            recorder: recorder
                        )
                    } else {
                        onDiagnostic?(
                            "script \"\(decision.rule.displayName)\" answered before the client writer existed"
                        )
                    }
                } else if decision.request != request {
                    // The stream's frames cross verbatim, so a rewritten request cannot be
                    // put back on the wire without re-encoding its HEADERS block. The
                    // original request is forwarded and the gap is named, never hidden.
                    onDiagnostic?(
                        "script \"\(decision.rule.displayName)\" rewrote a request on an HTTP/2 stream; "
                        + "request rewriting applies to HTTP/1.1 traffic, the original request was forwarded"
                    )
                } else {
                    effectiveRequest = decision.request
                }
            }
            if stream.isLocallyServed {
                // The scheduled write finishes the stream; marking it complete here would
                // make that write skip its own response.
                stream.sawRequestHeaders = true
                streams[streamID] = stream
                lock.unlock()
                return
            }

            // Breakpoint evaluation: if request breakpoint is armed, buffer frames and
            // defer verdict resolution until the breakpoint resumes.
            let bpRule = breakpointMatch?(effectiveRequest)
            stream.breakpointRule = bpRule
            if let bpRule, bpRule.breakOnRequest, breakpoints != nil {
                stream.isBreakpointedRequest = true
                stream.bufferedRequestFrames.append(HTTP2Frame(streamID: streamID, payload: .headers(headers)))
                stream.sawRequestHeaders = true
                streams[streamID] = stream
                pauseAtEnd = headers.endStream
                lock.unlock()
                if pauseAtEnd {
                    pauseRequestBreakpoint(streamID)
                }
                return
            }

            if let verdict = resolution?(effectiveRequest) {
                switch verdict {
                case .served(let resolution):
                    // Answering locally: the relay keeps this stream's frames from the
                    // origin, and the synthesized response goes onto the client leg.
                    if sendToClient != nil, clientEventLoop != nil {
                        stream.isLocallyServed = true
                        scheduleLocalServe(streamID, response: resolution.response, source: resolution.sourceDescription, delay: resolution.delay)
                    } else {
                        onDiagnostic?("Map Local rule \"\(resolution.ruleName)\" skipped: no client writer yet")
                    }
                case .blocked(let resolution):
                    // Same discipline as a served stream, and for the same reason: the
                    // origin must never see a request that was refused here.
                    if sendToClient != nil, clientEventLoop != nil {
                        stream.isLocallyServed = true
                        scheduleBlockedServe(streamID, response: resolution.response, source: resolution.sourceDescription)
                    } else {
                        onDiagnostic?("Block rule \"\(resolution.ruleName)\" skipped: no client writer yet")
                    }
                case .remapped(let resolution):
                    // A remap cannot ride the tunnel's own upstream, which was dialled
                    // before this request existed. The stream gets its own dial to the
                    // rule's destination; its frames are kept off the origin leg.
                    if dialUpstream != nil, sendToClient != nil, clientEventLoop != nil {
                        recorder.markRemapped(resolution)
                        // The dial target keeps the client's path unless the rule
                        // replaced it, and rides the same TLS state as the tunnel.
                        stream.isRemapped = true
                        stream.keepsOriginalHost = resolution.keepsOriginalHost
                        stream.remapTarget = ResolvedTarget(
                            scheme: resolution.targetScheme,
                            host: resolution.targetHost,
                            port: resolution.targetPort,
                            path: resolution.targetPath,
                            isIntercepted: isIntercepted
                        )
                    } else {
                        onDiagnostic?("Map Remote rule \"\(resolution.ruleName)\" unsupported on this segment")
                    }
                case .unusable(let ruleName, let reason):
                    onDiagnostic?("rule \"\(ruleName)\" skipped: \(reason)")
                }
            }
            if !stream.isLocallyServed && !stream.isRemapped {
                highestOriginStreamID = max(highestOriginStreamID, streamID)
            }
            streams[streamID] = stream
        }

        if var stream = streams[streamID] {
            stream.sawRequestHeaders = true
            streams[streamID] = stream
        }

        // A request that carries its whole body in HEADERS (the common GET) has nothing
        // to wait for; a remapped stream dials now that its headers are known. A request
        // with DATA waits for END_STREAM, which `observeClientFrame` fires.
        let shouldStartRemap = headers.endStream && streams[streamID]?.isRemapped == true
        lock.unlock()
        if shouldStartRemap {
            startRemappedUpstreamLocked(streamID)
        }
    }

    /// Whether a client-leg frame crosses to the origin. The frames of a locally
    /// served, remapped, or breakpoint-paused stream stay on this side.
    func shouldRelayClientFrame(_ frame: HTTP2Frame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if locallyServedStreamIDs.contains(frame.streamID) { return false }
        if swallowsRemappedStreams.contains(frame.streamID) { return false }
        guard let stream = streams[frame.streamID] else { return true }
        return !stream.isLocallyServed && !stream.isRemapped && !stream.isBreakpointedRequest
    }

    /// Whether an origin-leg frame crosses to the client. Server-initiated streams
    /// exist only as pushes (PUSH_PROMISE reserves an even ID the client leg has never
    /// heard of), and this relay does not honor pushes (#84): their frames are consumed
    /// here instead of crashing the client leg's handler with traffic for an unknown
    /// stream. Everything else crosses.
    func shouldRelayOriginFrame(_ frame: HTTP2Frame) -> Bool {
        guard !frame.streamID.isServerInitiated else { return false }
        lock.lock(); defer { lock.unlock() }
        // A held response never reaches the client; the edited one is written instead.
        return streams[frame.streamID]?.holdsResponse != true
    }

    /// Finalize a held response (scripted and/or breakpointed) and write the result onto
    /// the client stream, then retire the stream.
    private func finishHeldResponse(_ streamID: HTTP2StreamID) {
        lock.lock()
        guard let stream = streams[streamID], let status = stream.heldStatus else {
            lock.unlock()
            return
        }
        let scriptRule = stream.scriptRule
        let bpRule = stream.breakpointRule
        let request = stream.recorder.current.request
        var response = HTTPResponse(
            statusCode: status,
            httpVersion: "HTTP/2",
            headers: stream.heldHeaders,
            body: stream.heldBody
        )
        let recorder = stream.recorder
        let hasScript = (scriptRule?.hasResponseScript == true) && (scriptResponse != nil)
        let hasBreakpoint = (bpRule?.breakOnResponse == true) && (breakpoints != nil)

        if !hasBreakpoint {
            streams.removeValue(forKey: streamID)
            locallyServedStreamIDs.insert(streamID)
        }
        lock.unlock()

        if hasScript, let scriptRule, let transform = scriptResponse {
            response = transform(scriptRule, request, response)
        }

        if hasBreakpoint, let bpRule, let breakpoints {
            recorder.markBreakpointed(bpRule.displayName)
            let pauseID = breakpoints.pauseResponse(
                flowID: recorder.id,
                ruleName: bpRule.displayName,
                request: request,
                response: response
            ) { [weak self] resolution in
                guard let self else { return }
                let deliver = {
                    self.lock.lock()
                    guard self.streams.removeValue(forKey: streamID) != nil else {
                        self.lock.unlock()
                        return
                    }
                    self.locallyServedStreamIDs.insert(streamID)
                    let send = self.sendToClient
                    self.lock.unlock()
                    switch resolution {
                    case .abort:
                        recorder.fail("Aborted at breakpoint")
                        send?(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel)))
                    case .resumeResponse(let edited), .respond(let edited):
                        recorder.replaceResponse(edited)
                        recorder.complete()
                        self.writeHeldResponse(
                            streamID,
                            response: edited,
                            suppressBody: request.method.caseInsensitiveCompare("HEAD") == .orderedSame
                        )
                    default:
                        recorder.replaceResponse(response)
                        recorder.complete()
                        self.writeHeldResponse(
                            streamID,
                            response: response,
                            suppressBody: request.method.caseInsensitiveCompare("HEAD") == .orderedSame
                        )
                    }
                }
                if let loop = self.clientEventLoop {
                    loop.execute(deliver)
                } else {
                    deliver()
                }
            }
            lock.lock()
            if var live = streams[streamID], !live.isComplete {
                live.activeBreakpointID = pauseID
                streams[streamID] = live
                lock.unlock()
            } else {
                lock.unlock()
                breakpoints.cancel(id: pauseID)
            }
            return
        }

        recorder.replaceResponse(response)
        recorder.complete()
        writeHeldResponse(
            streamID,
            response: response,
            suppressBody: request.method.caseInsensitiveCompare("HEAD") == .orderedSame
        )
    }

    /// Pause a request whose frames were buffered off the origin leg, and either replay
    /// them to the origin, dial an edited/remapped upstream, serve a mock, or abort.
    private func pauseRequestBreakpoint(_ streamID: HTTP2StreamID) {
        lock.lock()
        guard let stream = streams[streamID], !stream.isComplete,
              let bpRule = stream.breakpointRule, let breakpoints
        else {
            lock.unlock()
            return
        }
        var fullRequest = stream.recorder.current.request
        fullRequest.body = stream.body
        let recorder = stream.recorder
        lock.unlock()

        recorder.markBreakpointed(bpRule.displayName)
        let pauseID = breakpoints.pauseRequest(
            flowID: recorder.id,
            ruleName: bpRule.displayName,
            request: fullRequest
        ) { [weak self] resolution in
            guard let self else { return }
            let apply = {
                self.resolveRequestBreakpoint(
                    streamID: streamID,
                    originalRequest: fullRequest,
                    bpRule: bpRule,
                    resolution: resolution
                )
            }
            if let loop = self.clientEventLoop {
                loop.execute(apply)
            } else {
                apply()
            }
        }

        lock.lock()
        if var live = streams[streamID], !live.isComplete {
            live.activeBreakpointID = pauseID
            streams[streamID] = live
            lock.unlock()
        } else {
            lock.unlock()
            breakpoints.cancel(id: pauseID)
        }
    }

    private func resolveRequestBreakpoint(
        streamID: HTTP2StreamID,
        originalRequest: HTTPRequest,
        bpRule: BreakpointRule,
        resolution: BreakpointResolution
    ) {
        lock.lock()
        guard var stream = streams[streamID], !stream.isComplete else {
            lock.unlock()
            return
        }
        stream.activeBreakpointID = nil
        let recorder = stream.recorder

        switch resolution {
        case .abort:
            streams.removeValue(forKey: streamID)
            locallyServedStreamIDs.insert(streamID)
            let send = sendToClient
            lock.unlock()
            recorder.fail("Aborted at breakpoint")
            send?(HTTP2Frame(streamID: streamID, payload: .rstStream(.cancel)))

        case .respond(let mock):
            stream.isBreakpointedRequest = false
            stream.isLocallyServed = true
            stream.bufferedRequestFrames.removeAll()
            streams[streamID] = stream
            lock.unlock()
            recorder.recordBreakpointedResponse(mock, source: bpRule.displayName)
            writeSynthesizedResponse(
                streamID,
                response: mock,
                source: bpRule.displayName,
                delay: 0,
                blocked: false,
                recordsLocally: false,
                send: { [weak self] frame in self?.sendToClient?(frame) }
            )

        case .resumeRequest(let edited):
            let wasEdited = edited != originalRequest
            stream.isBreakpointedRequest = false
            let buffered = stream.bufferedRequestFrames
            stream.bufferedRequestFrames.removeAll()
            if wasEdited {
                stream.body = edited.body
            }
            streams[streamID] = stream
            lock.unlock()

            if wasEdited {
                recorder.replaceRequest(edited)
            }

            // Re-evaluate verdicts against the (possibly edited) request.
            if let verdict = self.resolution?(edited) {
                switch verdict {
                case .served(let res):
                    lock.lock()
                    streams[streamID]?.isLocallyServed = true
                    lock.unlock()
                    scheduleLocalServe(streamID, response: res.response, source: res.sourceDescription, delay: res.delay)
                    return
                case .blocked(let res):
                    lock.lock()
                    streams[streamID]?.isLocallyServed = true
                    lock.unlock()
                    scheduleBlockedServe(streamID, response: res.response, source: res.sourceDescription)
                    return
                case .remapped(let res):
                    if dialUpstream != nil, sendToClient != nil, clientEventLoop != nil {
                        recorder.markRemapped(res)
                        lock.lock()
                        streams[streamID]?.isRemapped = true
                        streams[streamID]?.keepsOriginalHost = res.keepsOriginalHost
                        streams[streamID]?.breakpointRule = breakpointMatch?(edited) ?? bpRule
                        streams[streamID]?.remapTarget = ResolvedTarget(
                            scheme: res.targetScheme,
                            host: res.targetHost,
                            port: res.targetPort,
                            path: res.targetPath,
                            isIntercepted: isIntercepted
                        )
                        lock.unlock()
                        startRemappedUpstream(streamID)
                        return
                    }
                case .unusable(let ruleName, let reason):
                    onDiagnostic?("rule \"\(ruleName)\" skipped: \(reason)")
                }
            }

            lock.lock()
            let updatedRule = breakpointMatch?(edited) ?? bpRule
            streams[streamID]?.breakpointRule = updatedRule
            let canRelayNative = !wasEdited && streamID > highestOriginStreamID && sendToOrigin != nil
            if canRelayNative {
                highestOriginStreamID = streamID
                let originSend = sendToOrigin
                lock.unlock()
                for frame in buffered {
                    originSend?(frame)
                }
            } else if dialUpstream != nil, sendToClient != nil, clientEventLoop != nil {
                streams[streamID]?.isRemapped = true
                streams[streamID]?.keepsOriginalHost = true
                streams[streamID]?.remapTarget = ResolvedTarget(
                    scheme: edited.scheme,
                    host: edited.host,
                    port: edited.port,
                    path: edited.path,
                    isIntercepted: isIntercepted
                )
                lock.unlock()
                startRemappedUpstream(streamID)
            } else {
                let originSend = sendToOrigin
                lock.unlock()
                for frame in buffered {
                    originSend?(frame)
                }
            }

        default:
            stream.isBreakpointedRequest = false
            let buffered = stream.bufferedRequestFrames
            stream.bufferedRequestFrames.removeAll()
            streams[streamID] = stream
            let originSend = sendToOrigin
            lock.unlock()
            for frame in buffered {
                originSend?(frame)
            }
        }
    }

    private func observeOriginHeaders(_ streamID: HTTP2StreamID, _ headers: HTTP2Frame.FramePayload.Headers) {
        lock.lock()
        guard var stream = streams[streamID], !stream.isComplete else {
            lock.unlock()
            return
        }

        let hasScript = (stream.scriptRule?.hasResponseScript == true) && (scriptResponse != nil)
        let hasBreakpoint = (stream.breakpointRule?.breakOnResponse == true) && (breakpoints != nil)
        if (hasScript || hasBreakpoint), !stream.sawResponseHeaders {
            guard let statusCode = Self.status(from: headers.headers) else {
                stream.recorder.fail("h2 response without a :status pseudo-header")
                stream.isComplete = true
                streams[streamID] = stream
                lock.unlock()
                return
            }
            stream.holdsResponse = true
            stream.heldStatus = statusCode
            stream.heldHeaders = FlowKit.HTTPHeaders(hpack: headers.headers)
            stream.sawResponseHeaders = true
            streams[streamID] = stream
            let ended = headers.endStream
            lock.unlock()
            if ended { finishHeldResponse(streamID) }
            return
        }

        if stream.sawResponseHeaders {
            // Trailers: gRPC-style closures land in the captured header list.
            stream.recorder.appendResponseTrailers(FlowKit.HTTPHeaders(hpack: headers.headers))
        } else {
            guard let statusCode = Self.status(from: headers.headers) else {
                stream.recorder.fail("h2 response without a :status pseudo-header")
                stream.isComplete = true
                streams[streamID] = stream
                lock.unlock()
                return
            }
            stream.recorder.responseHead(HTTPResponse(
                statusCode: statusCode,
                httpVersion: "HTTP/2",
                headers: FlowKit.HTTPHeaders(hpack: headers.headers),
                body: Data()
            ))
        }
        stream.sawResponseHeaders = true
        if headers.endStream {
            stream.recorder.complete()
            stream.isComplete = true
        }
        streams[streamID] = stream
        lock.unlock()
        if headers.endStream {
            evictIfComplete(streamID)
        }
    }

    /// Run `body` only for a stream that is open, keeping the completion flag in sync.
    private func withOpenStream(_ streamID: HTTP2StreamID, _ body: (inout Stream) -> Void) {
        guard var stream = streams[streamID], !stream.isComplete else { return }
        body(&stream)
        streams[streamID] = stream
    }

    // MARK: - Scripting (response phase)

    /// Write a script's response onto the client stream.
    ///
    /// Unlike `writeSynthesizedResponse`, the stream is already out of the capture, so
    /// this only frames the message: the proxy decides the length, because the script may
    /// have replaced the body the origin framed.
    private func writeHeldResponse(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        suppressBody: Bool
    ) {
        guard let send = sendToClient else { return }
        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)
        let headers = HPACKHeaders(
            statusCode: response.statusCode,
            headers: response.headers,
            contentLength: forbidsBody ? nil : response.body.count
        )
        send(HTTP2Frame(
            streamID: streamID,
            payload: .headers(.init(headers: headers, endStream: suppressBody || forbidsBody))
        ))
        if !suppressBody, !forbidsBody, !response.body.isEmpty {
            var buffer = allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            send(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(buffer), endStream: true))))
        }
    }

    // MARK: - Map Local (#83)

    /// Write the mapped response onto the client stream after the rule's delay.
    ///
    /// The delay holds the write back on the client leg's event loop without blocking
    /// it, exactly as the HTTP/1.1 path does. Every write is dispatched onto the event
    /// loop — a zero-delay serve must not run inline, because callers hold the capture
    /// lock and the write takes it. A stream the client reset while the delay ran is
    /// left alone: its flow already carries the reset.
    private func scheduleLocalServe(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        delay: TimeInterval
    ) {
        guard let send = sendToClient, let loop = clientEventLoop else { return }
        let write: @Sendable () -> Void = { [weak self] in
            self?.writeSynthesizedResponse(streamID, response: response, source: source, delay: delay, blocked: false, send: send)
        }
        if delay > 0 {
            loop.scheduleTask(
                in: .milliseconds(Int64(delay * 1000)),
                write
            )
        } else {
            loop.execute(write)
        }
    }

    /// Answer a request a scripting rule answered itself.
    private func scheduleScriptedServe(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        recorder: FlowRecorder
    ) {
        guard let loop = clientEventLoop else { return }
        loop.execute { [weak self] in
            self?.writeScriptedResponse(streamID, response: response, source: source)
        }
    }

    private func writeScriptedResponse(_ streamID: HTTP2StreamID, response: HTTPResponse, source: String) {
        lock.lock()
        guard let stream = streams[streamID], !stream.isComplete else {
            lock.unlock()
            return
        }
        let recorder = stream.recorder
        lock.unlock()
        recorder.recordScripted(response, source: source)
        writeSynthesizedResponse(
            streamID,
            response: response,
            source: source,
            delay: 0,
            blocked: false,
            recordsLocally: false,
            send: { [weak self] frame in self?.sendToClient?(frame) }
        )
    }

    /// Refuse a request a Block rule matched. No delay, and the flow is recorded as
    /// blocked so the inspector names the rule.
    private func scheduleBlockedServe(_ streamID: HTTP2StreamID, response: HTTPResponse, source: String) {
        guard let send = sendToClient, let loop = clientEventLoop else { return }
        loop.execute { [weak self] in
            self?.writeSynthesizedResponse(streamID, response: response, source: source, delay: 0, blocked: true, send: send)
        }
    }

    private func writeSynthesizedResponse(
        _ streamID: HTTP2StreamID,
        response: HTTPResponse,
        source: String,
        delay: TimeInterval,
        blocked: Bool,
        recordsLocally: Bool = true,
        send: (HTTP2Frame) -> Void
    ) {
        lock.lock()
        guard let stream = streams[streamID], !stream.isComplete else {
            lock.unlock()
            return
        }
        let method = stream.recorder.current.request.method
        let recorder = stream.recorder
        streams[streamID]?.isComplete = true
        lock.unlock()

        // The proxy frames the body itself, so framing headers the mapped file carried
        // are discarded and replaced with a length matching the DATA actually sent —
        // the same normalization the HTTP/1.1 path applies before writing.
        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)
        let suppressBody = method.caseInsensitiveCompare("HEAD") == .orderedSame

        let headers = HPACKHeaders(
            statusCode: response.statusCode,
            headers: response.headers,
            contentLength: forbidsBody ? nil : response.body.count
        )
        send(HTTP2Frame(
            streamID: streamID,
            payload: .headers(.init(headers: headers, endStream: suppressBody || forbidsBody))
        ))

        if !suppressBody, !forbidsBody, !response.body.isEmpty {
            var buffer = allocator.buffer(capacity: response.body.count)
            buffer.writeBytes(response.body)
            send(HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(buffer), endStream: true))
            ))
        }

        // The capture records what the client saw, and the client saw h2: the mapped
        // response is tagged `HTTP/2` the way origin responses are (#82), whatever
        // version the mapped file itself carried. A scripting caller has already recorded
        // its own flow, so it asks for the write alone.
        if recordsLocally {
            var recorded = response
            recorded.httpVersion = "HTTP/2"
            if blocked {
                recorder.recordBlocked(recorded, source: source)
            } else {
                recorder.serveLocal(recorded, source: source, delay: delay)
            }
        }

        // The stream is done; drop the recorder and keep only the ID that tells the
        // relay this stream's late frames stay on this side of the middle.
        lock.lock()
        evictIfComplete(streamID)
        lock.unlock()
    }

    // MARK: - Map Remote (decoded tunnel)

    /// Dial a remapped stream's own upstream, called with the capture lock held.
    ///
    /// The dial is dispatched off the lock because `connectUpstream` hands back a future
    /// whose completion would otherwise be able to re-enter this object.
    private func startRemappedUpstreamLocked(_ streamID: HTTP2StreamID) {
        let loop = clientEventLoop
        loop?.execute { [weak self] in self?.startRemappedUpstream(streamID) }
    }

    /// Dial a remapped stream's own upstream and replay its whole request.
    ///
    /// Runs on the client leg's event loop. The exchange is an ordinary HTTP/1.1 request
    /// to the rule's destination, mapped back onto the h2 stream by `UpstreamH1ToH2Relay`
    /// — the same bridge the h2 client leg uses — so a remapped stream is wire-indistinct
    /// from one the client leg dialled itself.
    private func startRemappedUpstream(_ streamID: HTTP2StreamID) {
        lock.lock()
        guard var stream = streams[streamID], !stream.isComplete,
              let target = stream.remapTarget, let dial = dialUpstream
        else {
            lock.unlock()
            return
        }
        // Drop the target so a re-entrant frame cannot start a second dial for this
        // stream; the flag that keeps its frames off the origin leg is the upstream
        // handle itself, published below.
        stream.remapTarget = nil
        let body = stream.body
        stream.body = Data()
        let keepsOriginalHost = stream.keepsOriginalHost
        let recorder = stream.recorder
        let request = recorder.current.request
        let throttle = stream.throttle
        let breakpointRule = stream.breakpointRule
        let clientChannel = self.clientChannel
        streams[streamID] = stream
        lock.unlock()

        guard let clientChannel else { return }

        var head = HTTPRequestHead(
            version: .http1_1,
            method: HTTPMethod(rawValue: request.method),
            uri: target.path
        )
        var headers = request.headers
        headers.remove(name: "Proxy-Connection")
        if !keepsOriginalHost { headers["Host"] = target.hostHeader }
        if !body.isEmpty || headers["Content-Length"] != nil {
            headers.remove(name: "Transfer-Encoding")
            headers["Content-Length"] = "\(body.count)"
        }
        head.headers = headers.nio

        dial(target) { upstreamChannel in
            upstreamChannel.pipeline.addHandler(
                HTTPRequestEncoder(), name: ProxyEngine.HandlerName.upstreamEncoder
            )
            .flatMap {
                upstreamChannel.pipeline.addHandler(
                    ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes)),
                    name: ProxyEngine.HandlerName.upstreamDecoder
                )
            }
            .flatMap {
                upstreamChannel.pipeline.addHandler(
                    UpstreamH1ToH2Relay(
                        clientChannel: clientChannel,
                        streamID: streamID,
                        recorder: recorder,
                        engine: nil,
                        host: target.host,
                        throttle: throttle,
                        breakpointRule: breakpointRule,
                        requestForBreakpoint: request,
                        breakpoints: self.breakpoints,
                        onEnded: { [weak self] in
                            clientChannel.eventLoop.execute { self?.retireRemapped(streamID) }
                        }
                    ),
                    name: ProxyEngine.HandlerName.upstream
                )
            }
        }.flatMap { upstreamChannel -> EventLoopFuture<Void> in
            clientChannel.eventLoop.submit {
                guard var stream = self.streams[streamID], !stream.isComplete else { return false }
                stream.upstream = upstreamChannel
                self.swallowsRemappedStreams.insert(streamID)
                self.streams[streamID] = stream
                return true
            }.flatMap { alive -> EventLoopFuture<Void> in
                guard alive else {
                    upstreamChannel.close(promise: nil)
                    return clientChannel.eventLoop.makeSucceededVoidFuture()
                }
                upstreamChannel.write(NIOAny(HTTPClientRequestPart.head(head)), promise: nil)
                if !body.isEmpty {
                    var buffer = upstreamChannel.allocator.buffer(capacity: body.count)
                    buffer.writeBytes(body)
                    upstreamChannel.write(NIOAny(HTTPClientRequestPart.body(.byteBuffer(buffer))), promise: nil)
                }
                return upstreamChannel.writeAndFlush(NIOAny(HTTPClientRequestPart.end(nil)))
            }
        }.whenFailure { [weak self] error in
            self?.onDiagnostic?("Map Remote dial failed [\(target.host):\(target.port)]: \(error)")
            recorder.fail("\(error)")
            self?.resetRemappedStream(streamID, reason: "remap upstream failed: \(error)")
        }
    }

    /// Retire a remapped stream once its relay has finished, closing its upstream.
    private func retireRemapped(_ streamID: HTTP2StreamID) {
        lock.lock()
        let stream = streams.removeValue(forKey: streamID)
        // Keep the ID behind so a late reset the client sends stays on this side: the
        // tunnel's origin never saw the stream, and forwarding the reset there would be
        // a protocol error.
        swallowsRemappedStreams.insert(streamID)
        lock.unlock()
        stream?.upstream?.close(promise: nil)
    }

    /// Reset a remapped stream on the client leg, then retire it.
    private func resetRemappedStream(_ streamID: HTTP2StreamID, reason: String) {
        guard let loop = clientEventLoop else { return }
        loop.execute { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stream = self.streams.removeValue(forKey: streamID)
            self.swallowsRemappedStreams.insert(streamID)
            let send = self.sendToClient
            self.lock.unlock()
            stream?.upstream?.close(promise: nil)
            send?(HTTP2Frame(streamID: streamID, payload: .rstStream(.internalError)))
            self.onDiagnostic?("Map Remote stream \(streamID) reset: \(reason)")
        }
    }

    // MARK: - Message mapping

    /// Pseudo-headers become the request fields; the authority (with optional port)
    /// names the host, falling back to the tunnel's CONNECT target.
    private static func makeRequest(from hpack: HPACKHeaders, target: (host: String, port: Int)) -> HTTPRequest {
        let method = hpack[":method"].first ?? "GET"
        let scheme = hpack[":scheme"].first ?? "https"
        let authority = hpack[":authority"].first.map(parseAuthority) ?? (host: target.host, port: target.port)
        let path = hpack[":path"].first ?? "/"
        return HTTPRequest(
            method: method,
            scheme: scheme,
            host: authority.host,
            port: authority.port,
            path: path,
            httpVersion: "HTTP/2",
            headers: FlowKit.HTTPHeaders(hpack: hpack),
            body: Data()
        )
    }

    /// `host` or `host:port`, bracketed IPv6 understood.
    private static func parseAuthority(_ authority: String) -> (host: String, port: Int) {
        if let colon = authority.lastIndex(of: ":") {
            let portPart = authority[authority.index(after: colon)...]
            if !portPart.isEmpty, portPart.allSatisfy(\.isNumber), let port = Int(portPart) {
                return (host: String(authority[..<colon]), port: port)
            }
        }
        return (host: authority, port: 443)
    }

    private static func status(from hpack: HPACKHeaders) -> Int? {
        hpack[":status"].first.flatMap(Int.init)
    }

    private static func bodyBytes(_ data: IOData) -> Data {
        guard case .byteBuffer(let buffer) = data else { return Data() }
        return buffer.data
    }
}
