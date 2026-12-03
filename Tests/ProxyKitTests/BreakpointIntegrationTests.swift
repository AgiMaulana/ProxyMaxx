import XCTest
import Foundation
import NIOCore
import NIOPosix
import NIOEmbedded
import NIOHTTP1
import NIOHTTP2
import NIOHPACK
@testable import ProxyKit
import CertKit
import FlowKit
import RuleKit

/// End-to-end Breakpoint tests across all four transport surfaces:
/// 1. `HTTPForwardHandler` (+ `UpstreamHandler`)
/// 2. `HTTP2FrameRelay` / `HTTP2DecodeRelay`
/// 3. `HTTP2ProxyHandler` (+ `UpstreamH1ToH2Relay`)
/// 4. `TunnelRelayHandler`
final class BreakpointIntegrationTests: XCTestCase {

    // MARK: - 1. HTTPForwardHandler (HTTP/1.1, HTTPS MITM, Reverse Proxy)

    func testHTTP1RequestBreakpointEditsAndResumes() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.breakpointRules = [
            BreakpointRule(name: "pause-req", url: "/pause", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        proxy.engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                proxy.engine,
                url: "http://127.0.0.1:\(proxy.originPort)/pause",
                extraArguments: ["-X", "POST", "-d", "orig-body"]
            )
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first, "request must pause at breakpoint")
        XCTAssertEqual(hit.phase, .request)
        XCTAssertEqual(hit.ruleName, "pause-req")
        XCTAssertEqual(String(data: hit.request.body, encoding: .utf8), "orig-body")
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty, "origin must not be dialled while paused")

        var edited = hit.request
        edited.path = "/rewritten"
        edited.headers.set(name: "X-Edited", value: "yes")
        edited.body = Data("edited-body".utf8)
        XCTAssertTrue(proxy.engine.breakpoints.resume(id: hit.id, editedRequest: edited))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(responseBox.get()?.output, "from-origin")
        XCTAssertEqual(proxy.origin.receivedRequests, ["POST /rewritten"])
        XCTAssertTrue(proxy.origin.receivedHeaders.contains { $0["X-Edited"] == "yes" })

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.breakpointedBy, "pause-req")
        XCTAssertEqual(flow.request.path, "/rewritten")
    }

    func testHTTP1RequestBreakpointCanRespondWithoutOrigin() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.breakpointRules = [
            BreakpointRule(name: "mock-at-bp", url: "/pause", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        proxy.engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                proxy.engine,
                url: "http://127.0.0.1:\(proxy.originPort)/pause",
                extraArguments: ["-i"]
            )
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        let mock = HTTPResponse(
            statusCode: 418,
            headers: FlowKit.HTTPHeaders([Header(name: "X-BP-Mock", value: "1")]),
            body: Data("teapot-bp".utf8)
        )
        XCTAssertTrue(proxy.engine.breakpoints.respond(id: hit.id, with: mock))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let output = responseBox.get()?.output ?? ""
        XCTAssertTrue(output.contains("418"), output)
        XCTAssertTrue(output.lowercased().contains("x-bp-mock: 1"), output)
        XCTAssertTrue(output.hasSuffix("teapot-bp"), output)
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty, "mocked request must never dial origin")

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.response?.statusCode, 418)
        XCTAssertEqual(flow.breakpointedBy, "mock-at-bp")
    }

    func testHTTP1RequestBreakpointAbortFailsFlow() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.stop() }

        proxy.engine.breakpointRules = [
            BreakpointRule(name: "abort-req", url: "/pause", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        proxy.engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                proxy.engine,
                url: "http://127.0.0.1:\(proxy.originPort)/pause",
                extraArguments: ["-i"]
            )
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertTrue(proxy.engine.breakpoints.abort(id: hit.id))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let output = responseBox.get()?.output ?? ""
        XCTAssertTrue(output.contains("502"), output)
        XCTAssertTrue(proxy.origin.receivedRequests.isEmpty)

        let flow = try XCTUnwrap(proxy.collector.waitFor(timeout: 5) { $0.error != nil })
        XCTAssertNotNil(flow.error)
    }

    func testHTTP1ResponseBreakpointEditsAndReframesBody() throws {
        let proxy = try startPlainProxy(originBody: "a-much-longer-origin-response-body")
        defer { proxy.stop() }

        proxy.engine.breakpointRules = [
            BreakpointRule(name: "pause-resp", url: "/pause", matchStyle: .contains, breakOnRequest: false, breakOnResponse: true)
        ]

        let paused = PauseBox()
        proxy.engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                proxy.engine,
                url: "http://127.0.0.1:\(proxy.originPort)/pause",
                extraArguments: ["-i"]
            )
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertEqual(hit.phase, .response)
        XCTAssertEqual(hit.response?.statusCode, 200)
        XCTAssertEqual(String(data: hit.response?.body ?? Data(), encoding: .utf8), "a-much-longer-origin-response-body")

        var edited = try XCTUnwrap(hit.response)
        edited.statusCode = 201
        edited.headers.set(name: "X-Resp-BP", value: "edited")
        edited.body = Data("ok".utf8)
        XCTAssertTrue(proxy.engine.breakpoints.resume(id: hit.id, editedResponse: edited))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        let output = responseBox.get()?.output ?? ""
        XCTAssertTrue(output.contains("201"), output)
        XCTAssertTrue(output.lowercased().contains("x-resp-bp: edited"), output)
        XCTAssertTrue(output.hasSuffix("ok"), output)

        let flow = try XCTUnwrap(proxy.collector.waitForCompletedFlow(timeout: 5))
        XCTAssertEqual(flow.breakpointedBy, "pause-resp")
        XCTAssertEqual(flow.response?.statusCode, 201)
        XCTAssertEqual(flow.response?.body, Data("ok".utf8))
    }

    func testHTTPSMITMBreakpointRequestAndResponse() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit Breakpoint Test CA")
        let caURL = FileManager.default.temporaryDirectory.appendingPathComponent("bp-ca-\(UUID().uuidString).pem")
        try authority.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: caURL) }

        let leaf = try authority.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try OriginServer(tls: true, certificatePEM: leaf.certificatePEM, privateKeyPEM: leaf.privateKeyPEM, body: "tls-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }

        engine.breakpointRules = [
            BreakpointRule(name: "mitm-both", url: "/secret", matchStyle: .contains, breakOnRequest: true, breakOnResponse: true)
        ]

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                engine,
                url: "https://127.0.0.1:\(originPort)/secret",
                extraArguments: ["--cacert", caURL.path]
            )
            responseBox.set(res)
            group.leave()
        }

        let reqHit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertEqual(reqHit.phase, .request)
        var editedReq = reqHit.request
        editedReq.path = "/secret-edited"
        XCTAssertTrue(engine.breakpoints.resume(id: reqHit.id, editedRequest: editedReq))

        let allHits = paused.waitFor(count: 2, timeout: 5)
        XCTAssertEqual(allHits.count, 2)
        let respHit = allHits[1]
        XCTAssertEqual(respHit.phase, .response)
        var editedResp = try XCTUnwrap(respHit.response)
        editedResp.body = Data("tls-edited".utf8)
        XCTAssertTrue(engine.breakpoints.resume(id: respHit.id, editedResponse: editedResp))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(responseBox.get()?.output, "tls-edited")
        XCTAssertEqual(origin.receivedRequests, ["GET /secret-edited"])
    }

    func testReverseProxyBreakpointWorks() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit Inlet BP CA")
        let origin = try OriginServer(tls: false, body: "inlet-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        let inlet = InletRule(
            name: "local-inlet",
            localPort: 0,
            upstreamHost: "127.0.0.1",
            upstreamPort: originPort,
            upstreamScheme: "http"
        )
        engine.inletRules = [inlet]
        engine.breakpointRules = [
            BreakpointRule(name: "inlet-bp", url: "/api", matchStyle: .contains, breakOnRequest: false, breakOnResponse: true)
        ]
        try engine.start()
        defer { engine.stop() }

        let inletPort = try XCTUnwrap(engine.boundInletPorts[inlet.id])
        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.runCurl(arguments: ["-sS", "--max-time", "10", "http://127.0.0.1:\(inletPort)/api"])
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertEqual(hit.phase, .response)
        var edited = try XCTUnwrap(hit.response)
        edited.body = Data("inlet-bp-edited".utf8)
        XCTAssertTrue(engine.breakpoints.resume(id: hit.id, editedResponse: edited))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(responseBox.get()?.output, "inlet-bp-edited")
    }

    // MARK: - 2. HTTP2FrameRelay / HTTP2DecodeRelay

    func testH2DecodeRelayRequestAndResponseBreakpoints() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit H2 BP CA")
        let caURL = FileManager.default.temporaryDirectory.appendingPathComponent("h2bp-ca-\(UUID().uuidString).pem")
        try authority.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: caURL) }

        let h2Leaf = try authority.makeLeafCertificate(forHost: "127.0.0.1")
        let h2Origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: h2Leaf.certificatePEM,
            privateKeyPEM: h2Leaf.privateKeyPEM,
            body: "h2-origin-body"
        )
        let h2Port = try h2Origin.start()
        defer { h2Origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }

        engine.breakpointRules = [
            BreakpointRule(name: "h2-both", url: "/h2bp", matchStyle: .contains, breakOnRequest: true, breakOnResponse: true)
        ]

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                engine,
                url: "https://127.0.0.1:\(h2Port)/h2bp",
                extraArguments: ["--http2", "--cacert", caURL.path]
            )
            responseBox.set(res)
            group.leave()
        }

        let reqHit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertEqual(reqHit.phase, .request)
        XCTAssertTrue(h2Origin.receivedRequests.isEmpty, "origin must not receive paused h2 stream")
        XCTAssertTrue(engine.breakpoints.resume(id: reqHit.id, editedRequest: reqHit.request))

        let allHits = paused.waitFor(count: 2, timeout: 5)
        XCTAssertEqual(allHits.count, 2)
        let respHit = allHits[1]
        XCTAssertEqual(respHit.phase, .response)
        var editedResp = try XCTUnwrap(respHit.response)
        editedResp.body = Data("h2-edited-body".utf8)
        XCTAssertTrue(engine.breakpoints.resume(id: respHit.id, editedResponse: editedResp))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(responseBox.get()?.output, "h2-edited-body")
        XCTAssertEqual(h2Origin.receivedRequests, ["GET /h2bp"])
    }

    func testH2DecodeRelayUnmatchedStreamContinuesWhileAnotherIsPaused() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit H2 Concurrent BP CA")
        let caURL = FileManager.default.temporaryDirectory.appendingPathComponent("h2conc-ca-\(UUID().uuidString).pem")
        try authority.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: caURL) }

        let h2Leaf = try authority.makeLeafCertificate(forHost: "127.0.0.1")
        let h2Origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: h2Leaf.certificatePEM,
            privateKeyPEM: h2Leaf.privateKeyPEM,
            body: "h2-origin-body"
        )
        let h2Port = try h2Origin.start()
        defer { h2Origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }

        engine.breakpointRules = [
            BreakpointRule(name: "h2-only-slow", url: "/paused", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let pausedResult = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                engine,
                url: "https://127.0.0.1:\(h2Port)/paused",
                extraArguments: ["--http2", "--cacert", caURL.path]
            )
            pausedResult.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)

        // While /paused is held, an unmatched h2 request completes immediately.
        let fast = try curlThroughProxy(
            engine,
            url: "https://127.0.0.1:\(h2Port)/fast",
            extraArguments: ["--http2", "--cacert", caURL.path]
        )
        XCTAssertEqual(fast.output, "h2-origin-body")

        // Now abort the paused stream cleanly.
        XCTAssertTrue(engine.breakpoints.abort(id: hit.id))
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    func testHTTP2FrameRelayPauseAndResumeBuffersFrames() throws {
        let clientChannel = EmbeddedChannel()
        let peerChannel = EmbeddedChannel()
        defer {
            _ = try? clientChannel.finish()
            _ = try? peerChannel.finish()
        }

        let relay = HTTP2FrameRelay()
        relay.peer = peerChannel
        try clientChannel.pipeline.addHandler(relay).wait()

        relay.pause()
        XCTAssertTrue(relay.isPaused)

        var headers = HPACKHeaders()
        headers.add(name: ":method", value: "GET")
        headers.add(name: ":path", value: "/")
        let frame = HTTP2Frame(streamID: HTTP2StreamID(1), payload: .headers(.init(headers: headers, endStream: true)))
        try clientChannel.writeInbound(frame)

        XCTAssertNil(try peerChannel.readOutbound(as: HTTP2Frame.self), "paused relay must hold frames")

        relay.resume()
        XCTAssertFalse(relay.isPaused)
        let relayed = try peerChannel.readOutbound(as: HTTP2Frame.self)
        XCTAssertEqual(relayed?.streamID, HTTP2StreamID(1))
    }

    // MARK: - 3. HTTP2ProxyHandler (Direct H2 Client Leg)

    func testH2ClientLegRequestEditAndResponseBreakpoint() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit H2 Leg BP CA")
        let origin = try OriginServer(tls: false, body: "h2leg-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2ClientLegEnabled: true),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        defer { engine.stop() }

        engine.breakpointRules = [
            BreakpointRule(name: "h2leg-both", url: "/item", matchStyle: .contains, breakOnRequest: true, breakOnResponse: true)
        ]

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let client = try DirectH2Client(proxyPort: try XCTUnwrap(engine.boundPort))
        defer { client.close() }

        let streamID = try client.request(
            method: "POST",
            scheme: "http",
            authority: "127.0.0.1:\(originPort)",
            path: "/item",
            body: Data("req-1".utf8)
        )

        let reqHit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertEqual(reqHit.phase, .request)
        var editedReq = reqHit.request
        editedReq.path = "/item-edited"
        XCTAssertTrue(engine.breakpoints.resume(id: reqHit.id, editedRequest: editedReq))

        let allHits = paused.waitFor(count: 2, timeout: 5)
        XCTAssertEqual(allHits.count, 2)
        let respHit = allHits[1]
        XCTAssertEqual(respHit.phase, .response)
        var editedResp = try XCTUnwrap(respHit.response)
        editedResp.statusCode = 202
        editedResp.body = Data("h2leg-resp-edited".utf8)
        XCTAssertTrue(engine.breakpoints.resume(id: respHit.id, editedResponse: editedResp))

        let statuses = client.waitForStatuses(count: 1, on: streamID, timeout: 5)
        XCTAssertEqual(statuses, [202])
        let body = client.waitForBody(on: streamID, timeout: 5)
        XCTAssertEqual(String(data: body, encoding: .utf8), "h2leg-resp-edited")
        XCTAssertEqual(origin.receivedRequests, ["POST /item-edited"])
    }

    func testH2ClientLegMockRespondAndAbort() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit H2 Leg Mock CA")
        let origin = try OriginServer(tls: false, body: "h2leg-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2ClientLegEnabled: true),
            authority: authority
        )
        try engine.start()
        defer { engine.stop() }

        engine.breakpointRules = [
            BreakpointRule(name: "h2leg-req", url: "/item", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let client = try DirectH2Client(proxyPort: try XCTUnwrap(engine.boundPort))
        defer { client.close() }

        let s1 = try client.request(scheme: "http", authority: "127.0.0.1:\(originPort)", path: "/item/1")
        let hit1 = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        XCTAssertTrue(engine.breakpoints.respond(id: hit1.id, with: HTTPResponse(statusCode: 418, body: Data("h2-mock".utf8))))

        XCTAssertEqual(client.waitForStatuses(count: 1, on: s1, timeout: 5), [418])
        XCTAssertEqual(String(data: client.waitForBody(on: s1, timeout: 5), encoding: .utf8), "h2-mock")

        let s2 = try client.request(scheme: "http", authority: "127.0.0.1:\(originPort)", path: "/item/2")
        let hits = paused.waitFor(count: 2, timeout: 5)
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(engine.breakpoints.abort(id: hits[1].id))
        XCTAssertTrue(client.waitForRst(on: s2, timeout: 5), "aborted h2 stream must emit RST_STREAM")
        XCTAssertTrue(origin.receivedRequests.isEmpty)
    }

    // MARK: - 4. TunnelRelayHandler (Opaque Tunnels)

    func testTunnelRelayHandlerPauseAndResumeBuffersBytes() throws {
        let clientChannel = EmbeddedChannel()
        let peerChannel = EmbeddedChannel()
        defer {
            _ = try? clientChannel.finish()
            _ = try? peerChannel.finish()
        }

        let relay = TunnelRelayHandler()
        relay.peer = peerChannel
        try clientChannel.pipeline.addHandler(relay).wait()

        relay.pause()
        XCTAssertTrue(relay.isPaused)

        var buf = clientChannel.allocator.buffer(capacity: 8)
        buf.writeString("hello")
        try clientChannel.writeInbound(buf)

        XCTAssertNil(try peerChannel.readOutbound(as: IOData.self), "paused TunnelRelayHandler must hold bytes")

        relay.resume()
        XCTAssertFalse(relay.isPaused)
        let flushed = try peerChannel.readOutbound(as: IOData.self)
        if case .byteBuffer(let out) = flushed {
            XCTAssertEqual(out.getString(at: out.readerIndex, length: out.readableBytes), "hello")
        } else {
            XCTFail("expected byteBuffer flush on resume")
        }
    }

    func testOpaqueTunnelBreakpointPausesAndResumesEndToEnd() throws {
        let authority = try CertificateAuthority(commonName: "ProxyKit Tunnel BP CA")
        let leaf = try authority.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try OriginServer(tls: true, certificatePEM: leaf.certificatePEM, privateKeyPEM: leaf.privateKeyPEM, body: "opaque-origin")
        let originPort = try origin.start()
        defer { origin.stop() }

        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil, http2DecodingEnabled: false),
            authority: authority
        )
        engine.sslProxyingPolicy = SSLProxyingPolicy(include: [], exclude: ["127.0.0.1"])
        engine.breakpointRules = [
            BreakpointRule(name: "opaque-bp", url: "127.0.0.1", matchStyle: .contains, includePath: false, breakOnRequest: true, breakOnResponse: false)
        ]
        try engine.start()
        defer { engine.stop() }

        let paused = PauseBox()
        engine.breakpoints.onPause = { paused.record($0) }

        let responseBox = ResultBox<CurlResult>()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let res = try? self.curlThroughProxy(
                engine,
                url: "https://127.0.0.1:\(originPort)/opaque",
                extraArguments: ["-k"]
            )
            responseBox.set(res)
            group.leave()
        }

        let hit = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first, "opaque tunnel must pause at breakpoint")
        XCTAssertEqual(hit.phase, .tunnel)
        XCTAssertTrue(origin.receivedRequests.isEmpty, "tunnel bytes must stay held while paused")
        XCTAssertTrue(engine.breakpoints.resume(id: hit.id))

        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(responseBox.get()?.output, "opaque-origin")
        XCTAssertEqual(origin.receivedRequests, ["GET /opaque"])
    }

    func testEngineStopAbortsPendingBreakpoints() throws {
        let proxy = try startPlainProxy(originBody: "from-origin")
        defer { proxy.origin.stop() }

        proxy.engine.breakpointRules = [
            BreakpointRule(name: "pause", url: "/pause", matchStyle: .contains, breakOnRequest: true, breakOnResponse: false)
        ]

        let paused = PauseBox()
        proxy.engine.breakpoints.onPause = { paused.record($0) }

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            _ = try? self.curlThroughProxy(proxy.engine, url: "http://127.0.0.1:\(proxy.originPort)/pause")
            group.leave()
        }

        _ = try XCTUnwrap(paused.waitFor(count: 1, timeout: 5).first)
        proxy.engine.stop()

        XCTAssertTrue(proxy.engine.breakpoints.pendingSnapshots().isEmpty)
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
    }

    // MARK: - Helpers

    private struct PlainProxy {
        let engine: ProxyEngine
        let origin: OriginServer
        let originPort: Int
        let collector: MapLocalCollector

        func stop() {
            engine.stop()
            origin.stop()
        }
    }

    private func startPlainProxy(originBody: String) throws -> PlainProxy {
        let authority = try CertificateAuthority(commonName: "ProxyKit Test CA")
        let origin = try OriginServer(tls: false, body: originBody)
        let originPort = try origin.start()
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: authority
        )
        let collector = MapLocalCollector()
        engine.onEvent = { collector.handle($0) }
        try engine.start()
        return PlainProxy(engine: engine, origin: origin, originPort: originPort, collector: collector)
    }

    private struct CurlResult {
        let status: Int32
        let output: String
    }

    private func curlThroughProxy(
        _ engine: ProxyEngine,
        url: String,
        extraArguments: [String] = []
    ) throws -> CurlResult {
        guard let port = engine.boundPort else { throw XCTSkip("proxy did not bind") }
        var arguments = ["-sS", "--max-time", "15", "--proxy", "http://127.0.0.1:\(port)"]
        arguments.append(contentsOf: extraArguments)
        arguments.append(url)
        return try runCurl(arguments: arguments)
    }

    private func runCurl(arguments: [String]) throws -> CurlResult {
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
        return CurlResult(status: process.terminationStatus, output: String(bytes: data, encoding: .utf8) ?? "")
    }
}

private final class PauseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var hits: [BreakpointPauseSnapshot] = []

    func record(_ hit: BreakpointPauseSnapshot) {
        lock.lock()
        hits.append(hit)
        lock.unlock()
    }

    func waitFor(count: Int, timeout: TimeInterval) -> [BreakpointPauseSnapshot] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let current = hits
            lock.unlock()
            if current.count >= count { return current }
            Thread.sleep(forTimeInterval: 0.02)
        }
        lock.lock(); defer { lock.unlock() }
        return hits
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ value: T?) {
        lock.lock(); self.value = value; lock.unlock()
    }
    func get() -> T? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

private final class DirectH2Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTP2Frame
    private let lock = NSLock()
    private var frames: [(HTTP2StreamID, HTTP2Frame.FramePayload)] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        lock.lock()
        frames.append((frame.streamID, frame.payload))
        lock.unlock()
    }

    func payloads(on streamID: HTTP2StreamID) -> [HTTP2Frame.FramePayload] {
        lock.lock(); defer { lock.unlock() }
        return frames.filter { $0.0 == streamID }.map(\.1)
    }

    func data(on streamID: HTTP2StreamID) -> Data {
        lock.lock(); defer { lock.unlock() }
        var body = Data()
        for (id, payload) in frames where id == streamID {
            if case .data(let data) = payload, case .byteBuffer(let buffer) = data.data {
                body.append(Data(buffer.readableBytesView))
            }
        }
        return body
    }
}

private final class DirectH2Client {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let collector = DirectH2Collector()
    private let channel: Channel
    private var nextStreamID: Int = 1

    init(proxyPort: Int) throws {
        channel = try ClientBootstrap(group: group)
            .connect(host: "127.0.0.1", port: proxyPort)
            .wait()
        try channel.pipeline.addHandler(NIOHTTP2Handler(mode: .client), name: "h2-client").wait()
        try channel.pipeline.addHandler(collector, name: "h2-collector").wait()
    }

    func close() {
        try? channel.close().wait()
        try? group.syncShutdownGracefully()
    }

    func request(
        method: String = "GET",
        scheme: String,
        authority: String,
        path: String,
        body: Data? = nil
    ) throws -> HTTP2StreamID {
        let streamID = HTTP2StreamID(nextStreamID)
        nextStreamID += 2
        var block = HPACKHeaders()
        block.add(name: ":method", value: method)
        block.add(name: ":scheme", value: scheme)
        block.add(name: ":authority", value: authority)
        block.add(name: ":path", value: path)
        channel.writeAndFlush(
            NIOAny(HTTP2Frame(streamID: streamID, payload: .headers(.init(headers: block, endStream: body == nil)))),
            promise: nil
        )
        if let body {
            var buffer = channel.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            channel.writeAndFlush(
                NIOAny(HTTP2Frame(streamID: streamID, payload: .data(.init(data: .byteBuffer(buffer), endStream: true)))),
                promise: nil
            )
        }
        return streamID
    }

    func waitForStatuses(count: Int, on streamID: HTTP2StreamID, timeout: TimeInterval) -> [Int] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let statuses = collector.payloads(on: streamID).compactMap { payload -> Int? in
                if case .headers(let headers) = payload, let status = headers.headers[":status"].first {
                    return Int(status)
                }
                return nil
            }
            if statuses.count >= count { return statuses }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return []
    }

    func waitForBody(on streamID: HTTP2StreamID, timeout: TimeInterval) -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let payloads = collector.payloads(on: streamID)
            if let last = payloads.last, case .data(let data) = last, data.endStream {
                return collector.data(on: streamID)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return collector.data(on: streamID)
    }

    func waitForRst(on streamID: HTTP2StreamID, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if collector.payloads(on: streamID).contains(where: { if case .rstStream = $0 { return true }; return false }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }
}
