import Foundation
import NIOCore
import NIOHTTP1
import FlowKit
import RuleKit

/// Relays the upstream response back to the client while recording it into a flow.
///
/// When the request matched a Network Throttling rule, the response is handed to a
/// `ThrottlePacer` instead of written straight to the client: the head waits out the
/// profile's latency, and each body chunk is written only once the download bucket has
/// the tokens for it. Everything paced runs on the client channel's event loop, so the
/// handler keeps no lock and no pacer outlives the exchange.
///
/// When the request matched a Scripting rule with a response script, the response parts
/// are held until `.end` instead: the script sees the whole exchange and the edited
/// response is framed and written in one go. The two never both apply, because a scripted
/// response is a rewrite rather than a pacing decision.
///
/// A WebSocket upgrade is never paced and never scripted. After a `101` the connection
/// stops being request/response, and holding the handshake back would break the protocol
/// rather than simulate a slow link.
final class UpstreamHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let clientChannel: Channel
    private let recorder: FlowRecorder
    /// Weak: the channel holds the pipeline and the pipeline holds this handler; holding the
    /// engine strongly would prevent deinit while any upstream connection is open or idle.
    private weak var engine: ProxyEngine?
    private let clientKeepAlive: Bool
    private let host: String
    private var finished = false
    private var isWebSocketUpgrade = false
    /// The profile this exchange is paced with, resolved from the rules before the dial.
    private let throttle: ThrottlingResolution?
    /// Built on first use, from `serverContext`'s event loop, which is the loop every
    /// paced write happens on.
    private var pacer: ThrottlePacer?
    /// Saved in `handlerAdded` so the paced callbacks never have to capture a context.
    private var serverContext: ChannelHandlerContext?

    /// Upstream parts waiting behind a paced write: the origin may send more while the
    /// client is still absorbing the last chunk, and those bytes must not overtake it.
    private var pendingParts: [HTTPClientResponsePart] = []
    /// True while a paced write is in flight, which is when `channelRead` must queue.
    private var isPacingPending = false
    /// True once the head has been held for the profile's latency, so a second head (a
    /// `1xx` before the real one, say) does not pay it again.
    private var latencyApplied = false

    /// Applies the matched rule's response script to the whole response before it is
    /// written. Nil forwards every part as it arrives, which is the no-script path.
    private let transform: ((HTTPResponse) -> HTTPResponse)?
    /// When set with `breakOnResponse == true`, holds the whole response and pauses at
    /// a breakpoint before delivering it to the client.
    private let responseBreakpointRule: BreakpointRule?
    private let requestForBreakpoint: HTTPRequest?
    /// Held only when `holdsFullResponse` is true: a response script or response
    /// breakpoint sees the whole exchange, so the parts are buffered until `.end`.
    private var heldHead: HTTPResponseHead?
    private var heldBody = Data()

    init(
        clientChannel: Channel,
        recorder: FlowRecorder,
        engine: ProxyEngine,
        clientKeepAlive: Bool,
        host: String,
        throttle: ThrottlingResolution? = nil,
        transform: ((HTTPResponse) -> HTTPResponse)? = nil,
        responseBreakpointRule: BreakpointRule? = nil,
        requestForBreakpoint: HTTPRequest? = nil
    ) {
        self.clientChannel = clientChannel
        self.recorder = recorder
        self.engine = engine
        self.clientKeepAlive = clientKeepAlive
        self.host = host
        self.throttle = throttle
        self.transform = transform
        self.responseBreakpointRule = responseBreakpointRule
        self.requestForBreakpoint = requestForBreakpoint
    }

    private var holdsFullResponse: Bool {
        transform != nil || responseBreakpointRule?.breakOnResponse == true
    }

    func handlerAdded(context: ChannelHandlerContext) {
        serverContext = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        serverContext = nil
        pacer?.cancel()
    }

    /// The pacer for this exchange, or nil when nothing is being paced. Built lazily so a
    /// WebSocket upgrade — which only becomes known at the response head — never pays for
    /// one.
    private var activePacer: ThrottlePacer? {
        guard let throttle, !throttle.profile.isPassthrough, !isWebSocketUpgrade, !holdsFullResponse else {
            return nil
        }
        if let pacer { return pacer }
        let made = ThrottlePacer(
            profile: throttle.profile,
            ruleName: throttle.ruleName,
            eventLoop: clientChannel.eventLoop
        )
        pacer = made
        return made
    }

    // MARK: - Inbound

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        // A paced write in flight means the client has not taken the last chunk yet;
        // queue what arrives so bytes keep their order and the rate stays the pacer's.
        if isPacingPending {
            pendingParts.append(part)
            return
        }
        handle(part)
    }

    private func handle(_ part: HTTPClientResponsePart) {
        switch part {
        case .head(let responseHead):
            recorder.responseHead(responseHead)
            isWebSocketUpgrade = responseHead.status.code == 101
            if isWebSocketUpgrade {
                // Close the tap on both directions before the pipelines are rebuilt:
                // the codecs are about to be replaced by raw relays, and a frame that
                // arrives in between would be parsed as an HTTP message.
                clientChannel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
                serverContext?.channel.setOption(ChannelOptions.autoRead, value: false).whenFailure { _ in }
            }
            let serverHead = HTTPResponseHead(
                version: responseHead.version,
                status: responseHead.status,
                headers: responseHead.headers
            )
            // A response script or response breakpoint sees the whole exchange, so its head
            // is held until the body has been collected. A streaming response is never held:
            // buffering an endless body would hang the client.
            if holdsFullResponse, !isWebSocketUpgrade,
               !FlowRecorder.isStreamingResponse(headers: FlowKit.HTTPHeaders(nio: responseHead.headers)) {
                heldHead = serverHead
                return
            }
            if let pacer = activePacer, !latencyApplied {
                // The delay a throttled link shows is paid before its first byte, and the
                // head is that byte: hold it for the profile's latency, then pace it.
                latencyApplied = true
                holdForLatency(pacer, head: serverHead)
                return
            }
            clientChannel.write(NIOAny(HTTPServerResponsePart.head(serverHead)), promise: nil)

        case .body(let buffer):
            recorder.appendResponseBody(buffer.data)
            if heldHead != nil {
                heldBody.append(buffer.data)
                return
            }
            if activePacer != nil {
                pace([.body(.byteBuffer(buffer))]) { [weak self] in self?.resumePending() }
                return
            }
            clientChannel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)

        case .end(let trailers):
            guard !finished else { return }
            finished = true
            if holdsFullResponse, let heldHead {
                finishHeldResponse(heldHead)
                return
            }
            recorder.complete()
            if let pacer = activePacer {
                pace([.end(trailers)]) { [weak self] in
                    guard let self else { return }
                    pacer.cancel()
                    self.finishUpstream(afterPacing: true)
                }
                return
            }
            finishUpstream(afterPacing: false)
        }
    }

    // MARK: - Scripting & Breakpoint (response phase)

    /// Finalize a held response: run any response script, then pause at any response
    /// breakpoint before framing and writing what the client receives.
    private func finishHeldResponse(_ heldHead: HTTPResponseHead) {
        let upstreamChannel = serverContext?.channel
        var response = HTTPResponse(
            statusCode: Int(heldHead.status.code),
            httpVersion: heldHead.version.flowString,
            headers: FlowKit.HTTPHeaders(nio: heldHead.headers),
            body: heldBody
        )
        if let transform {
            response = transform(response)
        }
        if let bpRule = responseBreakpointRule, bpRule.breakOnResponse, let engine {
            upstreamChannel?.close(promise: nil)
            recorder.markBreakpointed(bpRule.displayName)
            let req = requestForBreakpoint ?? recorder.current.request
            let clientChannel = self.clientChannel
            let recorder = self.recorder
            let clientKeepAlive = self.clientKeepAlive
            let pauseID = engine.breakpoints.pauseResponse(
                flowID: recorder.id,
                ruleName: bpRule.displayName,
                request: req,
                response: response
            ) { resolution in
                clientChannel.eventLoop.execute {
                    switch resolution {
                    case .resumeResponse(let edited), .respond(let edited):
                        recorder.replaceResponse(edited)
                        recorder.complete()
                        Self.writeHeldResponse(
                            edited,
                            to: clientChannel,
                            clientKeepAlive: clientKeepAlive,
                            upstreamChannel: nil
                        )
                    case .abort:
                        recorder.fail("Aborted at breakpoint")
                        Self.writeAbortError(to: clientChannel)
                    default:
                        recorder.replaceResponse(response)
                        recorder.complete()
                        Self.writeHeldResponse(
                            response,
                            to: clientChannel,
                            clientKeepAlive: clientKeepAlive,
                            upstreamChannel: nil
                        )
                    }
                }
            }
            clientChannel.closeFuture.whenComplete { [weak engine] _ in
                engine?.breakpoints.cancel(id: pauseID)
            }
            return
        }
        recorder.replaceResponse(response)
        recorder.complete()
        Self.writeHeldResponse(
            response,
            to: clientChannel,
            clientKeepAlive: clientKeepAlive,
            upstreamChannel: upstreamChannel
        )
    }

    private static func writeHeldResponse(
        _ edited: HTTPResponse,
        to clientChannel: Channel,
        clientKeepAlive: Bool,
        upstreamChannel: Channel?
    ) {
        let head = HTTPResponseHead(
            version: .http1_1,
            status: HTTPResponseStatus(statusCode: edited.statusCode),
            headers: headers(for: edited)
        )
        clientChannel.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        let forbidsBody = edited.statusCode == 204
            || edited.statusCode == 304
            || (100..<200).contains(edited.statusCode)
        if !edited.body.isEmpty, !forbidsBody {
            var buffer = clientChannel.allocator.buffer(capacity: edited.body.count)
            buffer.writeBytes(edited.body)
            clientChannel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
        }
        clientChannel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).whenComplete { result in
            if case .failure = result {
                upstreamChannel?.close(promise: nil)
                clientChannel.close(promise: nil)
                return
            }
            upstreamChannel?.close(promise: nil)
            if !clientKeepAlive {
                clientChannel.close(promise: nil)
            }
        }
    }

    private static func writeAbortError(to clientChannel: Channel) {
        let message = "Aborted at breakpoint"
        let bytes = Array(message.utf8)
        var headers = NIOHTTP1.HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/plain; charset=utf-8")
        headers.add(name: "Connection", value: "close")
        headers.add(name: "Content-Length", value: "\(bytes.count)")
        let head = HTTPResponseHead(version: .http1_1, status: .badGateway, headers: headers)
        var buffer = clientChannel.allocator.buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        clientChannel.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        clientChannel.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
        clientChannel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil))).whenComplete { _ in
            clientChannel.close(promise: nil)
        }
    }

    // MARK: - Pacing

    /// Hop to the client channel's loop, where the pacer lives, run `work` there, and come
    /// back to this handler's own loop when it completes. The handler's state is only ever
    /// touched on its own (upstream) loop, so no lock is needed despite the two channels
    /// living on different threads.
    private func onClientLoop(
        _ work: @escaping (ThrottlePacer) -> EventLoopFuture<Void>,
        then done: @escaping () -> Void
    ) {
        guard let pacer = activePacer, let upstreamLoop = serverContext?.eventLoop else {
            done()
            return
        }
        clientChannel.eventLoop.execute {
            work(pacer).whenComplete { _ in
                upstreamLoop.execute(done)
            }
        }
    }

    /// Hold this exchange for the profile's latency, then write the head.
    private func holdForLatency(_ pacer: ThrottlePacer, head: HTTPResponseHead) {
        isPacingPending = true
        let upstreamLoop = serverContext?.eventLoop
        pacer.applyLatency(to: clientChannel) { [weak self] in
            guard let self else { return }
            self.clientChannel.eventLoop.execute {
                guard !pacer.isCancelled else {
                    upstreamLoop?.execute { self.isPacingPending = false; self.resumePending() }
                    return
                }
                pacer.write([.head(head)], direction: .download, to: self.clientChannel).whenComplete { _ in
                    upstreamLoop?.execute {
                        self.isPacingPending = false
                        self.resumePending()
                    }
                }
            }
        }
    }

    /// Write `parts` through the pacer and resume the queue once they are out.
    private func pace(_ parts: [HTTPServerResponsePart], then done: @escaping () -> Void) {
        guard activePacer != nil else {
            done()
            return
        }
        isPacingPending = true
        onClientLoop({ pacer in
            pacer.write(parts, direction: .download, to: self.clientChannel)
        }, then: { [weak self] in
            guard let self else { return }
            self.isPacingPending = false
            done()
        })
    }

    /// Write whatever arrived while a paced write was in flight, oldest first.
    private func resumePending() {
        while !pendingParts.isEmpty, !isPacingPending, !finished {
            handle(pendingParts.removeFirst())
        }
    }

    // MARK: - Completion

    /// Finish the response. `afterPacing` is true when the paced end has already been
    /// written by the pacer, which also flushed it; otherwise the end is written here.
    ///
    /// The upstream channel is read exactly once, while still on the upstream loop, and
    /// carried across: a paced end completes on the *client* loop, where this handler's
    /// context belongs to a different channel's pipeline and must not be touched.
    private func finishUpstream(afterPacing: Bool) {
        let upstreamChannel = serverContext?.channel
        let switchingProtocols = isWebSocketUpgrade
        let host = self.host
        let flush: EventLoopFuture<Void>
        if afterPacing {
            // Already written and flushed by the pacer.
            flush = clientChannel.eventLoop.makeSucceededVoidFuture()
        } else {
            flush = clientChannel.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)))
        }
        flush.whenComplete { result in
            switch result {
            case .success where switchingProtocols:
                guard let upstreamChannel else { return }
                self.engine?.beginWebSocketRelay(
                    client: self.clientChannel,
                    upstream: upstreamChannel,
                    recorder: self.recorder,
                    host: host
                )
            case .success:
                upstreamChannel?.close(promise: nil)
                if !self.clientKeepAlive {
                    self.clientChannel.close(promise: nil)
                }
            case .failure:
                upstreamChannel?.close(promise: nil)
                self.clientChannel.close(promise: nil)
            }
        }
    }

    /// The edited response's headers, framed by the proxy itself.
    ///
    /// Any length or chunked framing the origin carried describes the bytes the script
    /// may have replaced, so it is dropped and a `Content-Length` for the body actually
    /// written is added instead.
    private static func headers(for response: HTTPResponse) -> NIOHTTP1.HTTPHeaders {
        var headers = response.headers.nio
        headers.remove(name: "Transfer-Encoding")
        let forbidsBody = response.statusCode == 204
            || response.statusCode == 304
            || (100..<200).contains(response.statusCode)
        if forbidsBody {
            headers.remove(name: "Content-Length")
        } else {
            headers.replaceOrAdd(name: "Content-Length", value: "\(response.body.count)")
        }
        return headers
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        guard !finished else { return }
        finished = true
        pacer?.cancel()
        engine?.emit(.diagnostic("upstream error: \(error)"))
        recorder.fail("\(error)")
        clientChannel.close(promise: nil)
        context.close(promise: nil)
    }
}
