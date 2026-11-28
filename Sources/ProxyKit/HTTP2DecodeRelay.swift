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
    private let target: (host: String, port: Int)
    private let configuration: ProxyConfiguration
    private let clientApp: ClientApp?
    private let clientAddress: String?
    private let localResolution: ((HTTPRequest) -> MapLocalOutcome?)?
    private let onDiagnostic: ((String) -> Void)?
    private let onEmit: (Flow) -> Void
    /// Bound once the client leg's pipeline is live; frames written here are encoded
    /// by the leg's `NIOHTTP2Handler`. Guarded by `lock`.
    private var sendToClient: ((HTTP2Frame) -> Void)?
    private var clientEventLoop: EventLoop?

    private let allocator = ByteBufferAllocator()

    init(
        target: (host: String, port: Int),
        configuration: ProxyConfiguration,
        clientApp: ClientApp?,
        clientAddress: String?,
        localResolution: ((HTTPRequest) -> MapLocalOutcome?)? = nil,
        onDiagnostic: ((String) -> Void)? = nil,
        onEmit: @escaping (Flow) -> Void
    ) {
        self.target = target
        self.configuration = configuration
        self.clientApp = clientApp
        self.clientAddress = clientAddress
        self.localResolution = localResolution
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
        case .rstStream:
            lock.lock(); defer { lock.unlock() }
            withOpenStream(frame.streamID) { stream in
                stream.recorder.fail("h2 stream reset by origin")
                stream.isComplete = true
            }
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
    }

    // MARK: - Stream bookkeeping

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
                    isIntercepted: true,
                    clientApp: clientApp,
                    clientAddress: clientAddress
                ),
                configuration: configuration,
                onEmit: onEmit
            )
            var stream = Stream(recorder: recorder)
            if let outcome = localResolution?(request) {
                switch outcome {
                case .served(let resolution):
                    // Answering locally: the relay keeps this stream's frames from the
                    // origin, and the synthesized response goes onto the client leg.
                    if sendToClient != nil, clientEventLoop != nil {
                        stream.isLocallyServed = true
                        scheduleLocalServe(streamID, resolution)
                    } else {
                        onDiagnostic?("Map Local rule \"\(resolution.ruleName)\" skipped: no client writer yet")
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
    /// served stream stay on this side — the request must never reach the origin.
    func shouldRelayClientFrame(_ frame: HTTP2Frame) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let stream = streams[frame.streamID] else { return true }
        return !stream.isLocallyServed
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
    private func scheduleLocalServe(_ streamID: HTTP2StreamID, _ resolution: MapLocalResolution) {
        guard let send = sendToClient, let loop = clientEventLoop else { return }
        let write: @Sendable () -> Void = { [weak self] in
            self?.writeLocalResponse(streamID, resolution: resolution, send: send)
        }
        if resolution.delay > 0 {
            loop.scheduleTask(
                in: .milliseconds(Int64(resolution.delay * 1000)),
                write
            )
        } else {
            loop.execute(write)
        }
    }

    private func writeLocalResponse(
        _ streamID: HTTP2StreamID,
        resolution: MapLocalResolution,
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

        let response = resolution.response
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
        recorder.serveLocal(recorded, source: resolution.sourceDescription, delay: resolution.delay)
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
