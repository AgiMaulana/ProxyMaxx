import Foundation
import NIOCore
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
    }

    private let lock = NSLock()
    private var streams: [HTTP2StreamID: Stream] = [:]
    /// Streams this connection answered from a Map Local rule, kept after completion:
    /// a late reset the client sends for such a stream must never reach the origin,
    /// which never saw the stream at all. Client stream IDs only grow, so the set stays
    /// small on any real connection and is cleared when the connection ends.
    private var locallyServedStreamIDs: Set<HTTP2StreamID> = []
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
    /// The engine's number for the tunnel this capture observes. Every flow the capture
    /// emits carries it, so the streams one connection multiplexed group together in the
    /// UI (#96). Nil in fixtures and decoders that never knew the tunnel's number.
    private let connectionID: Int?
    private let resolution: ((HTTPRequest) -> ProxyEngine.ProxyVerdict?)?
    private let onDiagnostic: ((String) -> Void)?
    private let onEmit: (Flow) -> Void
    /// Bound once the client leg's pipeline is live; frames written here are encoded
    /// by the leg's `NIOHTTP2Handler`. Guarded by `lock`.
    private var sendToClient: ((HTTP2Frame) -> Void)?
    /// Bound once the origin leg is live; used to refuse server pushes on the leg that
    /// received them. Guarded by `lock`.
    private var sendToOrigin: ((HTTP2Frame) -> Void)?
    private var clientEventLoop: EventLoop?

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
        resolution: ((HTTPRequest) -> ProxyEngine.ProxyVerdict?)? = nil,
        onDiagnostic: ((String) -> Void)? = nil,
        onEmit: @escaping (Flow) -> Void
    ) {
        self.target = target
        self.configuration = configuration
        self.clientApp = clientApp
        self.clientAddress = clientAddress
        self.connectionID = connectionID
        self.isIntercepted = isIntercepted
        self.resolution = resolution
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
    }

    /// Bind the origin leg so a refused server push can be answered with an
    /// `RST_STREAM` on the leg that received it. Binding happens before reads resume on
    /// the client leg, and an origin cannot push before some client request exists, so
    /// every `PUSH_PROMISE` arrives after this is set.
    func bindOriginWriter(channel: Channel) {
        lock.lock(); defer { lock.unlock() }
        sendToOrigin = { frame in channel.writeAndFlush(NIOAny(frame), promise: nil) }
    }

    // MARK: - Frame observation

    /// A frame decoded from the client leg: request heads, bodies, trailers, resets.
    func observeClientFrame(_ frame: HTTP2Frame) {
        switch frame.payload {
        case .headers(let headers):
            observeClientHeaders(frame.streamID, headers)
        case .data(let data):
            lock.lock(); defer { lock.unlock() }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.appendRequestBody(Self.bodyBytes(data.data))
            }
        case .rstStream:
            lock.lock(); defer { lock.unlock() }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.fail("h2 stream reset by client")
                stream.isComplete = true
            }
            evictIfComplete(frame.streamID)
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
            lock.lock(); defer { lock.unlock() }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.appendResponseBody(Self.bodyBytes(data.data))
                if data.endStream {
                    stream.recorder.complete()
                    stream.isComplete = true
                }
            }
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
        lock.lock(); defer { lock.unlock() }
        for (_, stream) in streams where !stream.isComplete {
            stream.recorder.fail(reason)
        }
        streams.removeAll()
        locallyServedStreamIDs.removeAll()
    }

    // MARK: - Stream bookkeeping

    /// Fail every tracked stream above `lastStreamID` and drop it — a stream the
    /// GOAWAY sender refuses can neither finish nor carry more traffic, and keeping its
    /// recorder alive would only leak it until the connection dies.
    private func failStreamsAbove(_ lastStreamID: HTTP2StreamID, reason: String) {
        lock.lock(); defer { lock.unlock() }
        for (streamID, stream) in streams where streamID > lastStreamID {
            stream.recorder.fail(reason)
            streams.removeValue(forKey: streamID)
        }
    }

    /// A completed stream leaves the dictionary: what it captured was emitted already,
    /// and a connection that lives for hours (a browser session, a gRPC channel)
    /// otherwise accumulates one recorder per request it ever carried (#84). Locally
    /// served streams leave their ID behind instead, so a late client reset for a
    /// stream the origin never saw is swallowed rather than relayed into a protocol
    /// error there.
    private func evictIfComplete(_ streamID: HTTP2StreamID) {
        guard let stream = streams[streamID], stream.isComplete else { return }
        if stream.isLocallyServed {
            locallyServedStreamIDs.insert(streamID)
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
        lock.lock(); defer { lock.unlock() }

        if var stream = streams[streamID], stream.sawRequestHeaders {
            // Trailers: fold into the captured request headers.
            stream.recorder.appendRequestTrailers(FlowKit.HTTPHeaders(hpack: headers.headers))
            streams[streamID] = stream
            return
        }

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
            var stream = Stream(recorder: recorder)
            if let verdict = resolution?(request) {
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
                case .unusable(let ruleName, let reason):
                    onDiagnostic?("Map Local rule \"\(ruleName)\" skipped: \(reason)")
                }
            }
            streams[streamID] = stream
        }

        if var stream = streams[streamID] {
            stream.sawRequestHeaders = true
            streams[streamID] = stream
        }
    }

    /// Whether a client-leg frame crosses to the origin. The frames of a locally
    /// served stream stay on this side — the request must never reach the origin — both
    /// while the stream is live and after it completed, when the entry itself is gone.
    func shouldRelayClientFrame(_ frame: HTTP2Frame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if locallyServedStreamIDs.contains(frame.streamID) { return false }
        guard let stream = streams[frame.streamID] else { return true }
        return !stream.isLocallyServed
    }

    /// Whether an origin-leg frame crosses to the client. Server-initiated streams
    /// exist only as pushes (PUSH_PROMISE reserves an even ID the client leg has never
    /// heard of), and this relay does not honor pushes (#84): their frames are consumed
    /// here instead of crashing the client leg's handler with traffic for an unknown
    /// stream. Everything else crosses.
    func shouldRelayOriginFrame(_ frame: HTTP2Frame) -> Bool {
        !frame.streamID.isServerInitiated
    }

    private func observeOriginHeaders(_ streamID: HTTP2StreamID, _ headers: HTTP2Frame.FramePayload.Headers) {
        lock.lock(); defer { lock.unlock() }
        guard var stream = streams[streamID], !stream.isComplete else { return }

        if stream.sawResponseHeaders {
            // Trailers: gRPC-style closures land in the captured header list.
            stream.recorder.appendResponseTrailers(FlowKit.HTTPHeaders(hpack: headers.headers))
        } else {
            guard let statusCode = Self.status(from: headers.headers) else {
                stream.recorder.fail("h2 response without a :status pseudo-header")
                stream.isComplete = true
                streams[streamID] = stream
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
        // version the mapped file itself carried.
        var recorded = response
        recorded.httpVersion = "HTTP/2"
        if blocked {
            recorder.recordBlocked(recorded, source: source)
        } else {
            recorder.serveLocal(recorded, source: source, delay: delay)
        }

        // The stream is done; drop the recorder and keep only the ID that tells the
        // relay this stream's late frames stay on this side of the middle.
        lock.lock()
        evictIfComplete(streamID)
        lock.unlock()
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
