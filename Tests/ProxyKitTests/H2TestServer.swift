import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOHTTP2
import NIOHPACK
@testable import ProxyKit

/// A minimal HTTP/2 origin server for the Phase 0 fixtures (#79).
///
/// The integration suite's `OriginServer` speaks HTTP/1.1 only; the fixtures that pin
/// h2 behavior need a peer that genuinely speaks HTTP/2 over TLS with a configurable
/// ALPN offer. It answers every request with a fixed body, either as a plain response
/// or as a gRPC-style exchange that closes with `grpc-status` trailers, so the sample
/// traffic from the issue's test matrix can be exercised end to end.
final class H2TestServer {
    /// What the TLS handshake offers. `.none` configures no ALPN at all, matching the
    /// engine's own TLS contexts today.
    enum ALPNConfiguration {
        case h2Only
        case none
    }

    /// Response shape: a plain h2 response, a gRPC-style one that carries the body as a
    /// DATA frame and closes with `grpc-status` trailers, a streamed gRPC-style one
    /// split across several DATA frames before the trailers, an origin that refuses
    /// every request after the first with GOAWAY, or a server push alongside the first
    /// response.
    enum ResponseMode {
        case plain
        case grpc
        case grpcStream
        case goAwayRefusal
        case push
        /// Answers nothing; every stream is reset the moment its request arrives,
        /// which is what a canceled or over-capacity call looks like to the middle.
        case rstInsteadOfResponse
    }

    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private let tlsContext: NIOSSLContext
    private let body: String
    private let contentType: String
    private let mode: ResponseMode
    /// `METHOD path` of every request this origin actually received, so a fixture can
    /// tell "answered here" from "the proxy routed it elsewhere".
    private let receivedLock = NSLock()
    private var received: [String] = []

    /// The requests the origin received so far, in arrival order.
    var receivedRequests: [String] {
        receivedLock.lock(); defer { receivedLock.unlock() }
        return received
    }

    init(
        alpn: ALPNConfiguration,
        mode: ResponseMode = .plain,
        certificatePEM: String,
        privateKeyPEM: String,
        clientCertificateAuthorityPEM: String? = nil,
        body: String,
        contentType: String = "application/json"
    ) throws {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.body = body
        self.contentType = contentType
        self.mode = mode

        let certificates = try NIOSSLCertificate.fromPEMBytes(Array(certificatePEM.utf8))
        let key = try NIOSSLPrivateKey(bytes: Array(privateKeyPEM.utf8), format: .pem)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) },
            privateKey: .privateKey(key)
        )
        configuration.minimumTLSVersion = .tlsv12
        if let clientCertificateAuthorityPEM {
            // A client certificate has no server hostname; require the certificate and
            // verify its chain without the hostname check.
            configuration.certificateVerification = .noHostnameVerification
            configuration.trustRoots = .certificates(
                try NIOSSLCertificate.fromPEMBytes(Array(clientCertificateAuthorityPEM.utf8))
            )
        }
        switch alpn {
        case .h2Only:
            configuration.applicationProtocols = ["h2"]
        case .none:
            configuration.applicationProtocols = []
        }
        self.tlsContext = try NIOSSLContext(configuration: configuration)
    }

    /// Bind on an ephemeral loopback port and return it.
    func start() throws -> Int {
        let tlsContext = self.tlsContext
        let body = self.body
        let contentType = self.contentType
        let mode = self.mode
        let onRequest: (String) -> Void = { [weak self] line in
            guard let self else { return }
            self.receivedLock.lock()
            self.received.append(line)
            self.receivedLock.unlock()
        }
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(NIOSSLServerHandler(context: tlsContext), position: .first)
                    .flatMap { channel.pipeline.addHandler(NIOHTTP2Handler(mode: .server)) }
                    // The bare inline handler never replenishes its own receive windows
                    // (that is the stream multiplexer's job, which this fixture does not
                    // use) — without this, uploads past the default 65535-byte window
                    // stall forever.
                    .flatMap { channel.pipeline.addHandler(HTTP2WindowReplenisher(), name: "h2-windows") }
                    .flatMap { channel.pipeline.addHandler(H2OriginHandler(body: body, contentType: contentType, mode: mode, onRequest: onRequest), name: "h2-origin") }
            }
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        self.channel = channel
        return channel.localAddress?.port ?? 0
    }

    func stop() {
        try? channel?.close().wait()
        channel = nil
        try? group.syncShutdownGracefully()
    }
}

/// Answers each complete h2 request stream with the server's fixed response.
///
/// The request is not inspected: the fixtures assert on what the *proxy* does with
/// the connection, not on what the origin received. Frames that are not headers or
/// data (settings, ping, window updates) are left to `NIOHTTP2Handler`.
private final class H2OriginHandler: ChannelInboundHandler {
    typealias InboundIn = HTTP2Frame

    private let body: String
    private let contentType: String
    private let mode: H2TestServer.ResponseMode
    /// Reports `METHOD path` for each request stream, so a fixture can assert what the
    /// origin was asked for.
    private let onRequest: (String) -> Void
    /// Streams whose request headers have been seen; gRPC responses may arrive split
    /// across a DATA frame and the trailers, so completion is tracked per stream.
    private var awaitingBody: Set<HTTP2StreamID> = []
    /// The stream the refusal modes answered first; everything after it is refused.
    private var firstRespondedStreamID: HTTP2StreamID?
    /// Set once the push mode has pushed, so one connection pushes exactly once.
    private var hasPushed = false
    /// The `:method`/`:path` of each stream, reported once its request completes.
    private var pending: [HTTP2StreamID: String] = [:]

    init(body: String, contentType: String, mode: H2TestServer.ResponseMode, onRequest: @escaping (String) -> Void) {
        self.body = body
        self.contentType = contentType
        self.mode = mode
        self.onRequest = onRequest
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.payload {
        case .headers(let payload):
            if let method = payload.headers[":method"].first, let path = payload.headers[":path"].first {
                pending[frame.streamID] = "\(method) \(path)"
            }
            guard payload.endStream else { return }
            report(frame.streamID)
            respond(context: context, streamID: frame.streamID)
        case .data(let payload):
            guard payload.endStream else { return }
            report(frame.streamID)
            respond(context: context, streamID: frame.streamID)
        default:
            break
        }
    }

    /// Report the stream's request line once, when its request has fully arrived.
    private func report(_ streamID: HTTP2StreamID) {
        if let line = pending.removeValue(forKey: streamID) { onRequest(line) }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private func respond(context: ChannelHandlerContext, streamID: HTTP2StreamID) {
        let channel = context.channel

        if mode == .rstInsteadOfResponse {
            channel.writeAndFlush(HTTP2Frame(
                streamID: streamID,
                payload: .rstStream(.cancel)
            ), promise: nil)
            return
        }
        if mode == .goAwayRefusal, let served = firstRespondedStreamID, streamID != served {
            // Simulate an origin that is draining: it refuses anything it has not
            // already promised to process, and never answers the later stream. GOAWAY
            // goes out before the reset so the middle's capture sees the refusal
            // reason first.
            channel.writeAndFlush(HTTP2Frame(
                streamID: .rootStream,
                payload: .goAway(lastStreamID: served, errorCode: .noError, opaqueData: nil)
            ), promise: nil)
            channel.writeAndFlush(HTTP2Frame(
                streamID: streamID,
                payload: .rstStream(.refusedStream)
            ), promise: nil)
            return
        }
        if firstRespondedStreamID == nil {
            firstRespondedStreamID = streamID
        }

        var headers = HPACKHeaders()
        headers.add(name: ":status", value: "200")
        headers.add(name: "content-type", value: contentType)
        let headFrame = HTTP2Frame(
            streamID: streamID,
            payload: .headers(.init(headers: headers, endStream: false))
        )
        channel.write(headFrame, promise: nil)

        var buffer = channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        switch mode {
        case .plain, .goAwayRefusal, .rstInsteadOfResponse:
            let dataFrame = HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(buffer), endStream: true))
            )
            channel.writeAndFlush(dataFrame, promise: nil)
        case .grpc:
            // gRPC frames the payload as a compressed-flag byte plus a four-byte big-endian
            // length, then closes the stream with status trailers.
            var grpcFrame = channel.allocator.buffer(capacity: body.utf8.count + 5)
            grpcFrame.writeInteger(UInt8(0))
            grpcFrame.writeInteger(UInt32(body.utf8.count))
            grpcFrame.writeBytes(body.utf8)
            let dataFrame = HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(grpcFrame), endStream: false))
            )
            channel.write(dataFrame, promise: nil)

            var trailers = HPACKHeaders()
            trailers.add(name: "grpc-status", value: "0")
            let trailerFrame = HTTP2Frame(
                streamID: streamID,
                payload: .headers(.init(headers: trailers, endStream: true))
            )
            channel.writeAndFlush(trailerFrame, promise: nil)
        case .grpcStream:
            // A streaming call: the message stream is split across several DATA frames
            // before the trailers close it.
            let bytes = Array(body.utf8)
            let chunkCount = 3
            let chunkSize = max(1, bytes.count / chunkCount)
            var offset = 0
            for index in 0..<chunkCount {
                let end = index == chunkCount - 1 ? bytes.count : min(bytes.count, offset + chunkSize)
                var chunk = channel.allocator.buffer(capacity: max(1, end - offset))
                chunk.writeBytes(bytes[offset..<end])
                offset = end
                let dataFrame = HTTP2Frame(
                    streamID: streamID,
                    payload: .data(.init(data: .byteBuffer(chunk), endStream: false))
                )
                channel.write(dataFrame, promise: nil)
            }

            var trailers = HPACKHeaders()
            trailers.add(name: "grpc-status", value: "0")
            trailers.add(name: "grpc-message", value: "streamed")
            let trailerFrame = HTTP2Frame(
                streamID: streamID,
                payload: .headers(.init(headers: trailers, endStream: true))
            )
            channel.writeAndFlush(trailerFrame, promise: nil)
        case .push:
            // RFC 7540 § 6.6: PUSH_PROMISE may only be sent while the request stream
            // is open or half-closed (remote), so the push goes out before the DATA
            // frame that closes the stream.
            let openBody = HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(buffer), endStream: false))
            )
            channel.write(openBody, promise: nil)
            pushOnce(context: context, onStream: streamID)
            let closing = channel.allocator.buffer(capacity: 0)
            let closeFrame = HTTP2Frame(
                streamID: streamID,
                payload: .data(.init(data: .byteBuffer(closing), endStream: true))
            )
            channel.writeAndFlush(closeFrame, promise: nil)
        }
    }

    /// One server push per connection: `PUSH_PROMISE` on the request stream, then the
    /// pushed response on the promised (even) stream. Whether the peer honors the push
    /// is the caller's business — the fixture only guarantees a real push was offered.
    private func pushOnce(context: ChannelHandlerContext, onStream streamID: HTTP2StreamID) {
        guard !hasPushed else { return }
        hasPushed = true
        let channel = context.channel
        let promisedStreamID: HTTP2StreamID = streamID.isClientInitiated ? streamID.advanced(by: 1) : streamID.advanced(by: 2)

        var promisedRequest = HPACKHeaders()
        promisedRequest.add(name: ":method", value: "GET")
        promisedRequest.add(name: ":scheme", value: "https")
        promisedRequest.add(name: ":authority", value: "127.0.0.1")
        promisedRequest.add(name: ":path", value: "/pushed-resource")
        let pushPromise = HTTP2Frame(
            streamID: streamID,
            payload: .pushPromise(.init(pushedStreamID: promisedStreamID, headers: promisedRequest))
        )
        channel.write(pushPromise, promise: nil)

        var pushedHeaders = HPACKHeaders()
        pushedHeaders.add(name: ":status", value: "200")
        pushedHeaders.add(name: "content-type", value: "text/plain")
        channel.write(HTTP2Frame(
            streamID: promisedStreamID,
            payload: .headers(.init(headers: pushedHeaders, endStream: false))
        ), promise: nil)
        var pushedBody = channel.allocator.buffer(capacity: body.utf8.count)
        pushedBody.writeString("pushed")
        channel.writeAndFlush(HTTP2Frame(
            streamID: promisedStreamID,
            payload: .data(.init(data: .byteBuffer(pushedBody), endStream: true))
        ), promise: nil)
    }
}
