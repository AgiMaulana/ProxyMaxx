import Foundation
import NIOCore
import NIOHTTP2
import NIOHPACK
import FlowKit

/// Relays HTTP/2 frames between the two decrypted legs of an intercepted tunnel and
/// records each stream as a Flow (#82).
///
/// One tap sits above each leg's `NIOHTTP2Handler`: frames decoded on one leg are
/// observed by the capture and re-encoded on the other. The HPACK dynamic tables stay
/// per connection — `NIOHTTP2Handler` decodes and re-encodes every header block, so raw
/// header bytes never cross the middle (#85's highest-risk item is delegated to the
/// library). Connection-management frames are consumed by each leg's own handler and
/// deliberately not relayed: the two connections negotiate SETTINGS and flow control
/// independently, and `NIOHTTP2Handler` buffers outbound DATA against each peer's
/// windows, so the middle answers `WINDOW_UPDATE` on both sides on its own behalf.
///
/// A stream the origin refuses (`SETTINGS_MAX_CONCURRENT_STREAMS`) comes back as
/// `RST_STREAM`, which is relayed and marks that flow failed; the client retries on a
/// fresh connection as it would with any refusing server.
final class HTTP2FrameTap: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    /// Which leg this tap watches; determines the capture direction.
    enum Leg {
        case clientToOrigin
        case originToClient
    }

    private let leg: Leg
    private let capture: HTTP2StreamCapture
    private let lock = NSLock()
    private var peerChannel: Channel?

    /// The opposite leg, written with the frames this tap relays.
    var peer: Channel? {
        get {
            lock.lock(); defer { lock.unlock() }
            return peerChannel
        }
        set {
            lock.lock()
            peerChannel = newValue
            lock.unlock()
        }
    }

    init(leg: Leg, capture: HTTP2StreamCapture) {
        self.leg = leg
        self.capture = capture
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch leg {
        case .clientToOrigin: capture.observeClientFrame(frame)
        case .originToClient: capture.observeOriginFrame(frame)
        }
        if Self.isRelayable(frame.payload), let peer = peerChannel {
            peer.writeAndFlush(NIOAny(frame), promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        capture.connectionEnded("h2 connection error: \(error)")
        peer?.close(promise: nil)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        capture.connectionEnded("h2 connection closed before every stream completed")
        peer?.close(promise: nil)
    }

    /// Frames that belong to a stream (or tear one down) cross the middle; everything
    /// connection-level stays between each leg and its own peer.
    private static func isRelayable(_ payload: HTTP2Frame.FramePayload) -> Bool {
        switch payload {
        case .headers, .data, .rstStream, .goAway: return true
        default: return false
        }
    }
}

/// Per-connection capture state: one `FlowRecorder` per stream, keyed by stream ID.
///
/// Frames from different streams interleave on one connection, so the key — not the
/// arrival order — decides which flow a frame belongs to, and each stream keeps its own
/// request/response sequencing. Header blocks arrive HPACK-decoded; the pseudo-headers
/// become the request/response fields here, and bodies are capped by the same
/// configuration the HTTP/1.1 capture uses.
final class HTTP2StreamCapture {
    private struct Stream {
        let recorder: FlowRecorder
        var sawRequestHeaders = false
        var sawResponseHeaders = false
        var isComplete = false
    }

    private let lock = NSLock()
    private var streams: [HTTP2StreamID: Stream] = [:]
    private let target: (host: String, port: Int)
    private let configuration: ProxyConfiguration
    private let clientApp: ClientApp?
    private let clientAddress: String?
    private let onEmit: (Flow) -> Void

    init(
        target: (host: String, port: Int),
        configuration: ProxyConfiguration,
        clientApp: ClientApp?,
        clientAddress: String?,
        onEmit: @escaping (Flow) -> Void
    ) {
        self.target = target
        self.configuration = configuration
        self.clientApp = clientApp
        self.clientAddress = clientAddress
        self.onEmit = onEmit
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
            streams[streamID] = Stream(recorder: recorder)
        }

        if var stream = streams[streamID] {
            stream.sawRequestHeaders = true
            streams[streamID] = stream
        }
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
