import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOSSL

/// A minimal origin server used by the integration tests. It answers every request
/// with a fixed body so the proxy can be exercised end to end.
final class OriginServer {
    private let group: MultiThreadedEventLoopGroup
    private var channel: Channel?
    private let body: String
    private let contentType: String
    private let tlsContext: NIOSSLContext?
    /// Every request the origin actually received, as `METHOD path`. A test that asserts a
    /// blocked or mapped request never reached the origin reads this, which is the only
    /// way to tell "refused here" from "forwarded and answered 403 upstream".
    private let receivedLock = NSLock()
    private var received: [String] = []

    init(
        tls: Bool,
        certificatePEM: String? = nil,
        privateKeyPEM: String? = nil,
        clientCertificateAuthorityPEM: String? = nil,
        body: String,
        contentType: String = "application/json"
    ) throws {
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.body = body
        self.contentType = contentType
        if tls, let certificatePEM, let privateKeyPEM {
            let certificates = try NIOSSLCertificate.fromPEMBytes(Array(certificatePEM.utf8))
            let key = try NIOSSLPrivateKey(bytes: Array(privateKeyPEM.utf8), format: .pem)
            var configuration = TLSConfiguration.makeServerConfiguration(
                certificateChain: certificates.map { .certificate($0) },
                privateKey: .privateKey(key)
            )
            configuration.minimumTLSVersion = .tlsv12
            if let clientCertificateAuthorityPEM {
                // A client certificate has no server hostname to match; verify the chain
                // and require the certificate, but do not apply hostname verification.
                configuration.certificateVerification = .noHostnameVerification
                configuration.trustRoots = .certificates(
                    try NIOSSLCertificate.fromPEMBytes(Array(clientCertificateAuthorityPEM.utf8))
                )
            }
            self.tlsContext = try NIOSSLContext(configuration: configuration)
        } else {
            self.tlsContext = nil
        }
    }

    /// The requests the origin received so far, in arrival order.
    var receivedRequests: [String] {
        receivedLock.lock(); defer { receivedLock.unlock() }
        return received
    }

    private let headersLock = NSLock()
    private var hosts: [String] = []

    /// The `Host` header of every request the origin received, in arrival order.
    var receivedHosts: [String] {
        headersLock.lock(); defer { headersLock.unlock() }
        return hosts
    }

    private var headerSnapshots: [[String: String]] = []

    /// Every request's headers as a name→value map, in arrival order. Used by the
    /// scripting tests, which assert what the origin actually saw after a rewrite.
    var receivedHeaders: [[String: String]] {
        headersLock.lock(); defer { headersLock.unlock() }
        return headerSnapshots
    }

    /// Bind on an ephemeral loopback port and return it.
    func start() throws -> Int {
        let body = self.body
        let contentType = self.contentType
        let tlsContext = self.tlsContext
        let onRequest: (String) -> Void = { [weak self] line in
            guard let self else { return }
            self.receivedLock.lock()
            self.received.append(line)
            self.receivedLock.unlock()
        }
        let onHeaders: ([String: String]) -> Void = { [weak self] headers in
            guard let self else { return }
            self.headersLock.lock()
            self.headerSnapshots.append(headers)
            if let host = headers.first(where: { $0.key.caseInsensitiveCompare("Host") == .orderedSame })?.value {
                self.hosts.append(host)
            }
            self.headersLock.unlock()
        }
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                var future = channel.eventLoop.makeSucceededVoidFuture()
                if let tlsContext {
                    future = future.flatMap { channel.pipeline.addHandler(NIOSSLServerHandler(context: tlsContext), position: .first) }
                }
                return future
                    .flatMap { channel.pipeline.addHandler(HTTPResponseEncoder()) }
                    .flatMap { channel.pipeline.addHandler(ByteToMessageHandler(HTTPRequestDecoder())) }
                    .flatMap {
                        channel.pipeline.addHandler(
                            OriginHandler(
                                body: body,
                                contentType: contentType,
                                onRequest: onRequest,
                                onHeaders: onHeaders
                            ),
                            name: "origin-handler"
                        )
                    }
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

private final class OriginHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let body: String
    private let contentType: String
    private let onRequest: (String) -> Void
    private let onHeaders: ([String: String]) -> Void
    private var requestMethod: String?
    private var requestURI: String?

    init(
        body: String,
        contentType: String,
        onRequest: @escaping (String) -> Void,
        onHeaders: @escaping ([String: String]) -> Void
    ) {
        self.body = body
        self.contentType = contentType
        self.onRequest = onRequest
        self.onHeaders = onHeaders
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            requestMethod = head.method.rawValue
            requestURI = head.uri
            onHeaders(Dictionary(head.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first }))
            return
        case .end:
            if let method = requestMethod, let uri = requestURI {
                onRequest("\(method) \(uri)")
            }
        case .body:
            return
        }
        var headers = NIOHTTP1.HTTPHeaders()
        headers.add(name: "Content-Type", value: contentType)
        headers.add(name: "Content-Length", value: "\(body.utf8.count)")
        let head = HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)
        var buffer = context.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}

/// The environment a `curl` in an integration test must run under.
///
/// The tests point curl at a loopback proxy, and a developer machine (or CI image) that
/// exports `no_proxy=127.0.0.1,localhost` would make curl skip that proxy entirely and
/// reach the origin directly — every assertion in these tests then reads `from-origin`
/// while the proxy sees nothing. The proxy is chosen explicitly with `--proxy`, so the
/// bypass variables are removed rather than inherited.
func curlEnvironment() -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    for key in ["no_proxy", "NO_PROXY", "ALL_PROXY", "all_proxy"] {
        environment.removeValue(forKey: key)
    }
    return environment
}
