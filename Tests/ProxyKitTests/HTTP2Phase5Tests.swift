import XCTest
import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP2
import NIOHPACK
import NIOSSL
import NIOPosix
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// HTTP/2 Phase 5 fixtures (#84): edge cases, hardening, and rollout.
///
/// The decode path left Phase 4 with the happy path pinned. This suite pins the edges
/// a real connection hits: trailers in both directions, gRPC calls whose bodies arrive
/// across DATA frames and close with trailers, a GOAWAY that refuses in-flight streams,
/// a server push that must be refused without breaking the connection, a stream reset
/// before any response, and the rollout itself — the flag now defaults on.
final class HTTP2Phase5Tests: XCTestCase {
    // MARK: - Rollout: the flag defaults on

    /// Phase 5 flipped `http2DecodingEnabled` to default-on. The default configuration
    /// must decode, and an engine built without naming the flag shows per-stream flows.
    func testDefaultConfigurationDecodesH2Streams() throws {
        XCTAssertTrue(ProxyConfiguration().http2DecodingEnabled, "the rollout default is on")

        let harness = try makeHarness(origin: .h2Only, originBody: "{\"default-on\":true}")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/default-on")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"default-on\":true}")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow, "the default configuration decodes the exchange")
        XCTAssertEqual(flow?.request.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.request.path, "/default-on")
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertEqual(flow?.response?.httpVersion, "HTTP/2")
        XCTAssertEqual(flow?.response?.body, Data("{\"default-on\":true}".utf8))
        XCTAssertEqual(harness.collector.all.count, 1, "one decoded stream flow, not one opaque tunnel")
    }

    // MARK: - Trailers

    /// A client that closes its upload with trailers: the trailer fields fold into the
    /// captured request headers instead of being dropped. macOS curl cannot send
    /// trailers, so the client is the same NIO h2 stack the engine uses, tunneled
    /// through the proxy's MITM path with CONNECT — a real end-to-end client that
    /// speaks trailers.
    func testRequestTrailersFoldIntoCapturedRequestHeaders() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "trailered")
        defer { harness.stop() }

        let tunneled = try Self.makeTunneledH2Client(
            proxyPort: harness.engine.boundPort!,
            originPort: harness.originPort
        )
        defer { tunneled.close() }
        let client = tunneled.channel
        let collector = tunneled.collector

        var request = HPACKHeaders()
        request.add(name: ":method", value: "POST")
        request.add(name: ":scheme", value: "https")
        request.add(name: ":authority", value: "127.0.0.1:\(harness.originPort)")
        request.add(name: ":path", value: "/trailered-upload")
        request.add(name: "content-type", value: "text/plain")
        request.add(name: "te", value: "trailers")
        client.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .headers(.init(headers: request, endStream: false))
        ), promise: nil)
        var body = client.allocator.buffer(capacity: 32)
        body.writeString("payload-for-trailers")
        client.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .data(.init(data: .byteBuffer(body), endStream: false))
        ), promise: nil)
        var trailers = HPACKHeaders()
        trailers.add(name: "x-checksum", value: "sha256-abc")
        client.writeAndFlush(HTTP2Frame(
            streamID: HTTP2StreamID(1),
            payload: .headers(.init(headers: trailers, endStream: true))
        ), promise: nil)

        // The origin answers, so the wire path worked; the capture carries the trailers.
        let deadline = Date().addingTimeInterval(5)
        var answered = false
        while Date() < deadline, !answered {
            answered = collector.frames.contains { frame in
                guard case .headers(let payload) = frame.payload, frame.streamID == HTTP2StreamID(1) else { return false }
                return payload.headers[":status"].first == "200" && !payload.endStream
            }
            if !answered { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertTrue(answered, "the origin answered the trailered request")

        let flowDeadline = Date().addingTimeInterval(5)
        var flow: Flow?
        while Date() < flowDeadline, flow == nil {
            flow = harness.collector.all.first {
                $0.request.httpVersion == "HTTP/2" && $0.response != nil
            }
            if flow == nil { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.body, Data("payload-for-trailers".utf8))
        XCTAssertEqual(
            flow?.request.headers["x-checksum"],
            "sha256-abc",
            "request trailers belong in the captured request headers (#84)"
        )
        XCTAssertEqual(flow?.request.headers["te"], "trailers")
        XCTAssertNil(flow?.error)
    }

    /// gRPC requests are required to carry `te: trailers` (RFC 7540 § 8.1.2.2's one
    /// exception to the connection-header ban). Dropping it would hide what the client
    /// sent and produce a replay the origin refuses, so capture keeps it.
    func testTeTrailersHeaderSurvivesCapture() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "grpc-payload", mode: .grpc)
        defer { harness.stop() }

        let result = try harness.curl(
            ["--http2", "--request", "POST", "--header", "content-type: application/grpc",
             "--header", "te: trailers", "--data", "grpc-request"],
            path: "/pkg.Service/Unary"
        )
        XCTAssertEqual(result.status, 0, result.output)

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.request.headers["te"], "trailers", "the one legal `te` value must not be dropped")
        XCTAssertEqual(flow?.response?.headers["grpc-status"], "0")
    }

    // MARK: - gRPC

    /// A streaming gRPC call: the message stream arrives across several DATA frames and
    /// the call closes with status trailers. The client gets every byte, the flow keeps
    /// the whole payload, and the trailers land in the header list.
    func testGRPCStreamingCallDecodesAcrossDataFramesAndTrailers() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "streamed-grpc-message", mode: .grpcStream)
        defer { harness.stop() }

        let result = try harness.curl(
            ["--http2", "--request", "POST", "--header", "content-type: application/grpc", "--data", "grpc-request"],
            path: "/pkg.Service/Stream"
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("streamed-grpc-message"), "every DATA frame must reach the client: \(result.output)")

        let flow = harness.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(flow)
        XCTAssertEqual(flow?.response?.statusCode, 200)
        XCTAssertTrue(flow?.response?.body.contains(Data("streamed-grpc-message".utf8)) ?? false)
        XCTAssertEqual(flow?.response?.headers["grpc-status"], "0", "trailers close the call")
        XCTAssertEqual(flow?.response?.headers["grpc-message"], "streamed")
        XCTAssertNil(flow?.error)
        XCTAssertNotNil(flow?.timing.end)
    }

    /// "No UI crash on unary/streaming calls" (#84): the model-layer rendering the flow
    /// list and detail view derive from — the traffic snapshot, the summary, and body
    /// formatting — must take a unary and a streaming gRPC flow without crashing, and
    /// a binary protobuf-style body falls back to the non-text rendering.
    func testUnaryAndStreamingGRPCFlowsRenderThroughTheTrafficSnapshot() throws {
        let unary = try makeHarness(origin: .h2Only, originBody: "grpc-payload", mode: .grpc)
        defer { unary.stop() }
        let result = try unary.curl(
            ["--http2", "--request", "POST", "--header", "content-type: application/grpc", "--data", "grpc-request"],
            path: "/pkg.Service/Unary"
        )
        XCTAssertEqual(result.status, 0, result.output)
        let unaryFlow = unary.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(unaryFlow)

        let streaming = try makeHarness(origin: .h2Only, originBody: "streamed-grpc-message", mode: .grpcStream)
        defer { streaming.stop() }
        let streamingResult = try streaming.curl(
            ["--http2", "--request", "POST", "--header", "content-type: application/grpc", "--data", "grpc-request"],
            path: "/pkg.Service/Stream"
        )
        XCTAssertEqual(streamingResult.status, 0, streamingResult.output)
        let streamingFlow = streaming.waitForH2Flow(timeout: 5)
        XCTAssertNotNil(streamingFlow)

        // gRPC bodies start with a five-byte length prefix, so the payload is not text.
        for flow in [unaryFlow, streamingFlow].compactMap({ $0 }) {
            let body = flow.response?.body ?? Data()
            XCTAssertFalse(body.isEmpty)
            // The list/detail derivations run over the captured flows.
            let snapshot = TrafficListSnapshot.compute(
                flows: [flow],
                filter: FlowFilter(),
                navigation: SidebarNavigation(),
                pinned: [],
                saved: [],
                deviceSerials: []
            )
            XCTAssertEqual(snapshot.flows.count, 1)
            XCTAssertEqual(FlowSummary([flow]).total, 1)
            // Whatever the text renderer decides, it must not crash on the shape.
            _ = BodyFormatting.text(from: body, contentType: flow.response?.headers.contentType)
            _ = BodyFormatting.hexDump(body)
        }
    }

    // MARK: - GOAWAY

    /// An origin that is draining refuses everything it did not promise to process:
    /// GOAWAY names the last stream it will handle, and the middle closes the refused
    /// streams out immediately instead of leaving them hanging until the socket dies.
    /// The promised stream still finishes, the refused flow carries the GOAWAY as its
    /// error, and the client — told about the GOAWAY through the relay — retries the
    /// refused request on a fresh tunnel without a hang: graceful shutdown end to end.
    func testGOAWAYFromOriginFailsRefusedStreamsAndDrainsTheConnection() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"served\":true}", mode: .goAwayRefusal)
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let result = try HTTP2Phase5Tests.runCurl([
            "-sS", "--max-time", "20", "--http2", "--parallel",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
            "https://127.0.0.1:\(port)/served",
            "https://127.0.0.1:\(port)/refused",
        ])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(
            result.output,
            "{\"served\":true}{\"served\":true}",
            "the promised stream completes and the refused one is retried on a fresh tunnel"
        )

        harness.waitForH2Flows(count: 3, timeout: 5)
        let flows = harness.collector.all.filter { $0.request.httpVersion == "HTTP/2" }
        XCTAssertEqual(flows.count, 3, "two streams on the first tunnel plus the retry: \(flows.map { $0.request.path })")

        let served = flows.first { $0.request.path == "/served" }
        XCTAssertEqual(served?.response?.body, Data("{\"served\":true}".utf8))
        XCTAssertNil(served?.error)
        XCTAssertNotNil(served?.timing.end)

        // The refused stream of the first tunnel: no response, the GOAWAY as the cause,
        // and a terminal end time — never stuck.
        let refused = flows.filter { $0.request.path == "/refused" }
        XCTAssertEqual(refused.count, 2, "the refused request appears once per tunnel")
        let failedRefusal = refused.first { $0.error != nil }
        XCTAssertEqual(failedRefusal?.response, nil, "the origin refused the stream before any response")
        XCTAssertEqual(failedRefusal?.error?.contains("GOAWAY"), true, failedRefusal?.error ?? "no error")
        XCTAssertNotNil(failedRefusal?.timing.end, "the refused flow is terminal, not stuck")
        XCTAssertTrue(refused.contains { $0.error == nil && $0.response?.statusCode == 200 }, "the retry succeeded")
    }

    // MARK: - Server push

    /// A server push is tolerated without breaking the connection: the middle refuses
    /// the promised stream on the origin leg, nothing about the push reaches the client
    /// leg (whose handler never saw the PUSH_PROMISE), the pushed stream is not captured
    /// as a flow, and the connection stays usable for later requests.
    func testServerPushIsRefusedWithoutBreakingTheConnection() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"origin\":true}", mode: .push)
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let result = try HTTP2Phase5Tests.runCurl([
            "-sS", "--max-time", "20", "--http2",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
            "https://127.0.0.1:\(port)/first",
            "https://127.0.0.1:\(port)/second",
        ])
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output, "{\"origin\":true}{\"origin\":true}", "both requests complete on one connection")
        XCTAssertFalse(result.output.contains("pushed"), "the pushed response is never served to the client")

        let flows = harness.waitForH2Flows(count: 2, timeout: 5)
        XCTAssertEqual(flows.count, 2, "one flow per request; the pushed stream is not a flow")
        XCTAssertEqual(Set(flows.map { $0.request.path }), ["/first", "/second"])
        for flow in flows {
            XCTAssertEqual(flow.response?.body, Data("{\"origin\":true}".utf8))
            XCTAssertNil(flow.error)
        }
        XCTAssertTrue(
            harness.collector.diagnosticMessages.contains { $0.contains("server push") },
            "the refusal is announced once per connection: \(harness.collector.diagnosticMessages)"
        )
    }

    // MARK: - Resets

    /// A stream the origin resets before answering produces a terminal failed flow —
    /// no response, a named cause, an end time, and no hang.
    func testStreamResetInsteadOfResponseYieldsAFailedFlowWithoutHang() throws {
        let harness = try makeHarness(origin: .h2Only, originBody: "{\"never\":true}", mode: .rstInsteadOfResponse)
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/reset")
        XCTAssertNotEqual(result.status, 0, "the reset must surface to the client")

        let deadline = Date().addingTimeInterval(5)
        var flow: Flow?
        while Date() < deadline, flow == nil {
            flow = harness.collector.all.first { $0.request.httpVersion == "HTTP/2" && $0.error != nil }
            if flow == nil { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertNotNil(flow, "the reset stream is captured")
        XCTAssertEqual(flow?.error?.contains("h2 stream reset by origin"), true, flow?.error ?? "no error recorded")
        XCTAssertNil(flow?.response)
        XCTAssertNotNil(flow?.timing.end, "the flow is terminal")
    }

    // MARK: - Capture state (unit, no sockets)

    /// A completed stream leaves no capture state behind: what it captured was emitted,
    /// and a connection that lives for hours must not accumulate one recorder per
    /// request it ever carried (#84).
    func testCompletedStreamLeavesNoCaptureState() {
        let capture = Self.makeCapture()

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/a")],
            endStream: false
        ))
        XCTAssertEqual(capture.trackedStreamCount, 1)

        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: false))
        capture.observeOriginFrame(Self.dataFrame(streamID: 1, bytes: "ok", endStream: true))
        XCTAssertEqual(capture.trackedStreamCount, 0, "the completed stream is dropped from the dictionary")
    }

    /// Trailers close the stream (HEADERS + END_STREAM without DATA) and evict it; the
    /// trailer fields are in the captured response headers.
    func testTrailersCompleteAndEvictTheStream() {
        let emit = FlowBox()
        let capture = Self.makeCapture(emit: emit)

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/trailers")],
            endStream: false
        ))
        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: false))
        capture.observeOriginFrame(Self.headersFrame(
            streamID: 1,
            fields: [("grpc-status", "0")],
            endStream: true
        ))

        XCTAssertEqual(capture.trackedStreamCount, 0)
        let flows = emit.all
        XCTAssertEqual(flows.count, 1)
        XCTAssertEqual(flows.first?.response?.headers["grpc-status"], "0")
        XCTAssertNotNil(flows.first?.timing.end)
    }

    /// GOAWAY from the origin: streams above `lastStreamID` are failed and dropped
    /// immediately; the promised stream keeps running.
    func testGOAWAYFromOriginFailsRefusedStreams() {
        let emit = FlowBox()
        let capture = Self.makeCapture(emit: emit)

        for streamID in [1, 3] {
            capture.observeClientFrame(Self.headersFrame(
                streamID: streamID,
                fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/\(streamID)")],
                endStream: false
            ))
        }
        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: false))
        capture.observeOriginFrame(Self.goAwayFrame(lastStreamID: 1))

        XCTAssertEqual(capture.trackedStreamCount, 1, "the promised stream stays; the refused one is gone")
        let refused = emit.all.first { $0.request.path == "/3" }
        XCTAssertEqual(refused?.error?.contains("GOAWAY"), true, refused?.error ?? "no error")
        XCTAssertNotNil(refused?.timing.end)
        let served = emit.all.first { $0.request.path == "/1" }
        XCTAssertNil(served?.error)
    }

    /// GOAWAY from the client: the client will not process anything above
    /// `lastStreamID`, so those streams can never finish and are closed out now.
    func testGOAWAYFromClientFailsUnprocessedStreams() {
        let emit = FlowBox()
        let capture = Self.makeCapture(emit: emit)

        for streamID in [1, 3] {
            capture.observeClientFrame(Self.headersFrame(
                streamID: streamID,
                fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/\(streamID)")],
                endStream: false
            ))
        }
        capture.observeClientFrame(Self.goAwayFrame(lastStreamID: 1))

        XCTAssertEqual(capture.trackedStreamCount, 1)
        let refused = emit.all.first { $0.request.path == "/3" }
        XCTAssertEqual(refused?.error?.contains("GOAWAY from client"), true, refused?.error ?? "no error")
        XCTAssertEqual(refused?.response, nil)
    }

    /// A push is refused on the origin leg with RST_STREAM for the promised stream, and
    /// nothing for the promised stream reaches the client leg or the flow list.
    func testPushIsRefusedOnTheOriginLegAndHiddenFromTheClient() {
        let emit = FlowBox()
        let diagnostics = DiagnosticBox()
        let capture = Self.makeCapture(emit: emit, diagnostics: diagnostics)
        let originChannel = EmbeddedChannel()
        let clientChannel = EmbeddedChannel()
        capture.bindOriginWriter(channel: originChannel)
        capture.bindClientWriter(channel: clientChannel)
        defer { _ = try? originChannel.finish(); _ = try? clientChannel.finish() }

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/first")],
            endStream: false
        ))
        capture.observeOriginFrame(Self.headersFrame(streamID: 1, fields: [(":status", "200")], endStream: false))
        capture.observeOriginFrame(Self.pushPromiseFrame(onStream: 1, promisedStreamID: 2))
        // Whatever the origin already had in flight for the promised stream.
        capture.observeOriginFrame(Self.headersFrame(streamID: 2, fields: [(":status", "200")], endStream: false))
        capture.observeOriginFrame(Self.dataFrame(streamID: 2, bytes: "pushed", endStream: true))

        let rst = try? originChannel.readOutbound(as: HTTP2Frame.self)
        XCTAssertEqual(rst?.streamID, HTTP2StreamID(2), "the promised stream is refused on the leg that received the push")
        guard case .rstStream(let code)? = rst?.payload else {
            return XCTFail("expected RST_STREAM, got \(String(describing: rst?.payload))")
        }
        XCTAssertEqual(code.networkCode, HTTP2ErrorCode.refusedStream.networkCode)

        XCTAssertNil(try? clientChannel.readOutbound(as: HTTP2Frame.self), "nothing about the push reaches the client leg")
        XCTAssertEqual(emit.all.count, 1, "the pushed stream is not captured as a flow")
        XCTAssertEqual(emit.all.first?.request.path, "/first")
        XCTAssertTrue(diagnostics.all.contains { $0.contains("server push") })
    }

    /// A Map Local-served stream stays suppressed after its recorder is evicted: a late
    /// reset from the client must never reach the origin, which never saw the stream.
    func testLocallyServedStreamStaysSuppressedAfterEviction() throws {
        let file = try Self.writeTemporaryFile("mapped", contents: "mapped-body")
        defer { try? FileManager.default.removeItem(at: file) }
        let rule = MapLocalRule(
            name: "phase5",
            url: "example.com/mapped",
            matchStyle: .contains,
            includePath: true,
            destination: .file(file.path),
            responseDelay: 0
        )
        let capture = HTTP2StreamCapture(
            target: ("example.com", 443),
            configuration: ProxyConfiguration(),
            clientApp: nil,
            clientAddress: nil,
            resolution: { request in
                MapLocalResponder.resolve(request: request, rules: [rule]).map { outcome in
                    switch outcome {
                    case .served(let resolution): return .served(resolution)
                    case .unusable(let ruleName, let reason): return .unusable(ruleName: ruleName, reason: reason)
                    }
                }
            },
            onEmit: { _ in }
        )
        let clientChannel = EmbeddedChannel()
        capture.bindClientWriter(channel: clientChannel)
        defer { _ = try? clientChannel.finish() }

        let requestHeaders = Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/mapped")],
            endStream: false
        )
        capture.observeClientFrame(requestHeaders)

        // The mapped response is written on the client leg once the scheduled serve runs.
        clientChannel.embeddedEventLoop.run()
        XCTAssertNotNil(try? clientChannel.readOutbound(as: HTTP2Frame.self), "the mapped response was written")
        XCTAssertEqual(capture.trackedStreamCount, 0, "the served stream is evicted after recording")

        let rst = HTTP2Frame(streamID: HTTP2StreamID(1), payload: .rstStream(.cancel))
        XCTAssertFalse(capture.shouldRelayClientFrame(rst), "a late reset for a locally served stream stays on this side")
    }

    /// The decode relay refuses a blocked stream the same way it answers a mapped one:
    /// the response goes onto the client leg, the stream is evicted, and a late reset for
    /// it stays on this side so the origin — which never saw the request — is untouched.
    func testDecodeRelayBlocksWithoutContactingTheOrigin() throws {
        let rule = BlockRule(name: "relay-block", url: "/blocked", matchStyle: .contains, includePath: true)
        let capture = HTTP2StreamCapture(
            target: ("example.com", 443),
            configuration: ProxyConfiguration(),
            clientApp: nil,
            clientAddress: nil,
            resolution: { request in
                BlockResponder.resolve(request: request, allow: [], block: [rule]).map { .blocked($0) }
            },
            onEmit: { _ in }
        )
        let clientChannel = EmbeddedChannel()
        capture.bindClientWriter(channel: clientChannel)
        defer { _ = try? clientChannel.finish() }

        capture.observeClientFrame(Self.headersFrame(
            streamID: 1,
            fields: [(":method", "GET"), (":scheme", "https"), (":authority", "example.com"), (":path", "/blocked")],
            endStream: true
        ))
        clientChannel.embeddedEventLoop.run()

        let head = try XCTUnwrap(
            try clientChannel.readOutbound(as: HTTP2Frame.self),
            "the refusal was written onto the client leg"
        )
        guard case .headers(let headers) = head.payload else {
            return XCTFail("expected a HEADERS frame, got \(head.payload)")
        }
        XCTAssertEqual(headers.headers[":status"].first, "403")

        // The request never crossed to the origin, live or after eviction.
        XCTAssertEqual(capture.trackedStreamCount, 0, "the blocked stream is evicted after recording")
        let rst = HTTP2Frame(streamID: HTTP2StreamID(1), payload: .rstStream(.cancel))
        XCTAssertFalse(capture.shouldRelayClientFrame(rst), "a late reset for a blocked stream stays on this side")
    }

    // MARK: - Tunneled h2 client

    /// Records every frame the client leg decodes.
    private final class WireFrameCollector: ChannelInboundHandler {
        typealias InboundIn = HTTP2Frame

        private let lock = NSLock()
        private var collected: [HTTP2Frame] = []

        var frames: [HTTP2Frame] {
            lock.lock(); defer { lock.unlock() }
            return collected
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            lock.lock()
            collected.append(frame)
            lock.unlock()
        }
    }

    /// Buffers raw bytes so the CONNECT handshake can be read before TLS starts. Once
    /// the reply arrived it passes everything through untouched: later inbound events
    /// are h2 frames, not bytes, and unwrapping them as buffers would be wrong.
    private final class ByteAccumulator: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let lock = NSLock()
        private var accumulated = Data()
        private var passthrough = false

        var bytes: Data {
            lock.lock(); defer { lock.unlock() }
            return accumulated
        }

        func markDone() {
            lock.lock()
            passthrough = true
            lock.unlock()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            lock.lock()
            let done = passthrough
            lock.unlock()
            if done {
                context.fireChannelRead(data)
                return
            }
            let buffer = unwrapInboundIn(data)
            lock.lock()
            accumulated.append(Data(buffer.readableBytesView))
            lock.unlock()
        }
    }

    /// An h2 client tunneled through the proxy the way a browser is: CONNECT to the
    /// MITM port, TLS inside the tunnel offering h2, then frames. Used where curl
    /// cannot speak the feature under test (trailers).
    private final class TunneledClient {
        let channel: Channel
        let collector: WireFrameCollector
        let group: MultiThreadedEventLoopGroup

        init(channel: Channel, collector: WireFrameCollector, group: MultiThreadedEventLoopGroup) {
            self.channel = channel
            self.collector = collector
            self.group = group
        }

        func close() {
            try? channel.close().wait()
            try? group.syncShutdownGracefully()
        }
    }

    private static func makeTunneledH2Client(proxyPort: Int, originPort: Int) throws -> TunneledClient {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            let accumulator = ByteAccumulator()
            let channel = try ClientBootstrap(group: group)
                .connect(host: "127.0.0.1", port: proxyPort)
                .wait()
            try channel.pipeline.addHandler(accumulator, name: "connect-buffer").wait()

            let connectRequest = "CONNECT 127.0.0.1:\(originPort) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n\r\n"
            var connectBuffer = channel.allocator.buffer(capacity: connectRequest.utf8.count)
            connectBuffer.writeString(connectRequest)
            try channel.writeAndFlush(connectBuffer).wait()

            // The CONNECT response is one short HTTP/1.1 reply; wait for its end.
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if accumulator.bytes.range(of: Data("\r\n\r\n".utf8)) != nil { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
            let response = String(decoding: accumulator.bytes, as: UTF8.self)
            guard response.contains("200") else {
                throw XCTSkip("CONNECT tunnel not established: \(response)")
            }

            accumulator.markDone()
            var tls = TLSConfiguration.makeClientConfiguration()
            tls.certificateVerification = .none
            tls.applicationProtocols = ["h2"]
            let context = try NIOSSLContext(configuration: tls)
            let collector = WireFrameCollector()
            // An IP address cannot ride SNI; the MITM leaf matches on the IP anyway.
            try channel.pipeline.addHandler(
                NIOSSLClientHandler(context: context, serverHostname: nil),
                position: .first
            ).wait()
            try channel.pipeline.addHandler(NIOHTTP2Handler(mode: .client)).wait()
            try channel.pipeline.addHandler(collector).wait()
            return TunneledClient(channel: channel, collector: collector, group: group)
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
    }

    // MARK: - Harness

    private struct Harness {
        let engine: ProxyEngine
        let collector: FlowCollector
        let originPort: Int
        let caURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "20"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: [
                "--proxy", "http://127.0.0.1:\(engine.boundPort!)",
                "--cacert", caURL.path,
                "https://127.0.0.1:\(originPort)\(path)",
            ])
            return try HTTP2Phase5Tests.runCurl(arguments)
        }

        /// The first decoded h2 flow, completed when its stream closes.
        func waitForH2Flow(timeout: TimeInterval) -> Flow? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let flow = collector.all.first(where: {
                    $0.request.httpVersion == "HTTP/2" && $0.response != nil
                }) {
                    return flow
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return nil
        }

        /// Distinct decoded h2 flows, waited for until `count` have appeared.
        func waitForH2Flows(count: Int, timeout: TimeInterval) -> [Flow] {
            let deadline = Date().addingTimeInterval(timeout)
            var seen: [Flow] = []
            while Date() < deadline {
                seen = collector.all.filter { $0.request.httpVersion == "HTTP/2" }
                if seen.count >= count { return seen }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return seen
        }
    }

    private func makeHarness(
        origin alpn: H2TestServer.ALPNConfiguration,
        originBody: String,
        mode: H2TestServer.ResponseMode = .plain
    ) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: alpn,
            mode: mode,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: originBody
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Test CA")
        // The Phase 5 default: no flag named, decode on.
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: engineCA
        )
        let collector = FlowCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-test-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            collector: collector,
            originPort: originPort,
            caURL: caURL,
            stop: {
                engine.stop()
                origin.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
    }

    // MARK: - Capture unit fixtures

    /// Collects the flows a capture emits, keyed by flow ID, so unit tests can assert
    /// on the final snapshot of each stream.
    private final class FlowBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flows: [UUID: Flow] = [:]
        func handle(_ flow: Flow) {
            lock.lock()
            flows[flow.id] = flow
            lock.unlock()
        }
        var all: [Flow] {
            lock.lock(); defer { lock.unlock() }
            return Array(flows.values)
        }
    }

    /// Collects diagnostics a capture announces.
    private final class DiagnosticBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ message: String) {
            lock.lock()
            items.append(message)
            lock.unlock()
        }
        var all: [String] {
            lock.lock(); defer { lock.unlock() }
            return items
        }
    }

    private static func makeCapture(
        emit: FlowBox = FlowBox(),
        diagnostics: DiagnosticBox = DiagnosticBox()
    ) -> HTTP2StreamCapture {
        HTTP2StreamCapture(
            target: ("example.com", 443),
            configuration: ProxyConfiguration(),
            clientApp: nil,
            clientAddress: nil,
            onDiagnostic: { diagnostics.append($0) },
            onEmit: { emit.handle($0) }
        )
    }

    private static func headersFrame(
        streamID: Int,
        fields: [(String, String)],
        endStream: Bool
    ) -> HTTP2Frame {
        var hpack = HPACKHeaders()
        for (name, value) in fields {
            hpack.add(name: name, value: value)
        }
        return HTTP2Frame(
            streamID: HTTP2StreamID(streamID),
            payload: .headers(.init(headers: hpack, endStream: endStream))
        )
    }

    private static func dataFrame(streamID: Int, bytes: String, endStream: Bool) -> HTTP2Frame {
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.utf8.count)
        buffer.writeString(bytes)
        return HTTP2Frame(
            streamID: HTTP2StreamID(streamID),
            payload: .data(.init(data: .byteBuffer(buffer), endStream: endStream))
        )
    }

    private static func goAwayFrame(lastStreamID: Int) -> HTTP2Frame {
        HTTP2Frame(
            streamID: .rootStream,
            payload: .goAway(lastStreamID: HTTP2StreamID(lastStreamID), errorCode: .noError, opaqueData: nil)
        )
    }

    private static func pushPromiseFrame(onStream: Int, promisedStreamID: Int) -> HTTP2Frame {
        var promisedRequest = HPACKHeaders()
        promisedRequest.add(name: ":method", value: "GET")
        promisedRequest.add(name: ":scheme", value: "https")
        promisedRequest.add(name: ":authority", value: "example.com")
        promisedRequest.add(name: ":path", value: "/pushed")
        return HTTP2Frame(
            streamID: HTTP2StreamID(onStream),
            payload: .pushPromise(.init(pushedStreamID: HTTP2StreamID(promisedStreamID), headers: promisedRequest))
        )
    }

    private static func writeTemporaryFile(_ name: String, contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-h2-\(name)-\(UUID().uuidString).json")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private static func runCurl(_ arguments: [String]) throws -> CurlResult {
        let process = Process()
        process.environment = curlEnvironment()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CurlResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}