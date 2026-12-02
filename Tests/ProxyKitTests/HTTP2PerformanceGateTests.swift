import XCTest
import Foundation
@testable import ProxyKit
import CertKit
import FlowKit

/// HTTP/2 Phase 5 performance gates (#84) — the h2 decode relay must hold the same
/// capture discipline the HTTP/1.1 acceptance gates pin (`MJPEGStreamingIntegrationTests`,
/// `CaptureCapIntegrationTests`): the client always receives every byte, capture stays
/// under the configured caps whatever the wire carries, and the engine's snapshot
/// emissions stay bounded so the UI cannot be flooded by a long-lived stream.
///
/// Every gate asserts hard numeric thresholds, in the style of the capture performance
/// phases (`docs/capture-performance.md`). These gates ran before the decode flag was
/// flipped to default-on; `swift test --filter HTTP2PerformanceGateTests` re-runs them.
final class HTTP2PerformanceGateTests: XCTestCase {
    private let captureCap = 8 * 1024 * 1024
    private let streamingCap = 256 * 1024

    // MARK: - Gates

    /// A long-lived video stream over h2 DATA frames: the client receives every byte,
    /// capture switches to the streaming cap (256 KiB), and body-driven emissions stop
    /// once the cap is hit — the h2 twin of the MJPEG gate.
    func testStreamingH2VideoResponseReceivesAllBytesWhileCaptureStaysCapped() throws {
        let bodySize = 4 * 1024 * 1024
        let harness = try makeHarness(body: String(repeating: "v", count: bodySize), contentType: "video/mp4")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/stream")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, bodySize, "the client must receive the whole stream")

        guard let flow = harness.waitForTerminalH2Flow(timeout: 5) else {
            return XCTFail("the streamed exchange never completed")
        }
        XCTAssertEqual(flow.isStreamingResponse, true, "an unterminated video response is streaming media")
        XCTAssertLessThanOrEqual(
            flow.response?.body.count ?? .max,
            streamingCap,
            "streaming capture must stay under the streaming cap"
        )
        XCTAssertEqual(flow.responseBodyTruncated, true, "the stream was truncated in capture, not in transit")
        XCTAssertLessThanOrEqual(
            harness.counter.emits(for: flow),
            10,
            "a capped stream must not flood the UI with snapshots"
        )
    }

    /// A large non-streaming h2 response: capture truncates at the configured cap while
    /// the client still gets all bytes — the h2 DATA path honors the same capture
    /// parity FlowStore enforces for HTTP/1.1.
    func testLargeH2ResponseBodyTruncatesCaptureButDeliversEverything() throws {
        let bodySize = 9 * 1024 * 1024
        let harness = try makeHarness(body: String(repeating: "j", count: bodySize), contentType: "application/json")
        defer { harness.stop() }

        let result = try harness.curl(["--http2"], path: "/large")
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, bodySize, "truncation is capture-only")

        guard let flow = harness.waitForTerminalH2Flow(timeout: 5) else {
            return XCTFail("the large exchange never completed")
        }
        XCTAssertEqual(flow.response?.body.count, captureCap, "capture holds exactly the cap")
        XCTAssertEqual(flow.responseBodyTruncated, true)
        XCTAssertLessThanOrEqual(harness.counter.emits(for: flow), 40, "emissions stay bounded even past the cap")
    }

    /// A large h2 request upload: DATA frames arrive one by one, the captured request
    /// stays whole (under the 8 MiB cap), and the per-frame emit throttle keeps the
    /// snapshot count flat instead of one per frame.
    func testLargeH2RequestBodyIsCapturedWholeWithBoundedEmits() throws {
        let bodySize = 2 * 1024 * 1024
        let harness = try makeHarness(body: "upload-ack", contentType: "application/json")
        defer { harness.stop() }

        let result = try harness.curl([
            "--http2", "--request", "POST", "--header", "content-type: text/plain",
            "--data-binary", "@" + Self.writeTemporaryFile("upload", bytes: bodySize).path,
        ], path: "/upload")
        XCTAssertEqual(result.status, 0, result.output)

        guard let flow = harness.waitForTerminalH2Flow(timeout: 5) else {
            return XCTFail("the upload never completed — flow control stalled")
        }
        XCTAssertEqual(flow.request.body.count, bodySize, "the upload is captured whole below the cap")
        XCTAssertTrue(flow.requestBodyTruncated != true, "the upload was not truncated")
        XCTAssertLessThanOrEqual(
            harness.counter.emits(for: flow),
            12,
            "request DATA frames ride the emit throttle, not one snapshot per frame"
        )
    }

    /// Sixteen streams multiplexed on one tunnel: all complete without error, and the
    /// engine's total snapshot count stays within a per-stream budget.
    func testMultiplexedStreamBurstCompletesWithBoundedEmitBudget() throws {
        let harness = try makeHarness(body: "{\"burst\":true}", contentType: "application/json")
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let streamCount = 16
        let arguments: [String] = [
            "-sS", "--max-time", "30", "--http2", "--parallel",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
        ] + (0..<streamCount).map { "https://127.0.0.1:\(port)/burst-\($0)" }
        let result = try HTTP2PerformanceGateTests.runCurl(arguments)
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(result.output.utf8.count, streamCount * "{\"burst\":true}".utf8.count, "every stream answered")

        let flows = harness.waitForTerminalH2Flows(streamCount, timeout: 5)
        XCTAssertEqual(flows.count, streamCount, "one flow per stream")
        for flow in flows {
            XCTAssertNil(flow.error, "no stuck or failed stream: \(flow.request.path)")
            XCTAssertNotNil(flow.timing.end)
        }
        XCTAssertLessThanOrEqual(
            harness.counter.totalEmits,
            streamCount * 8,
            "a multiplexed burst must stay within the per-stream snapshot budget"
        )
    }

    /// Thirty sequential requests reusing one tunnel — the long-lived-connection shape:
    /// every request completes cleanly and nothing is left stuck, because completed
    /// streams release their capture state as they finish (#84).
    func testSequentialRequestsOnOneTunnelLeaveNoStuckStreams() throws {
        let harness = try makeHarness(body: "{\"keepalive\":true}", contentType: "application/json")
        defer { harness.stop() }

        let port = harness.originPort
        let proxyPort = harness.engine.boundPort!
        let requestCount = 30
        let arguments: [String] = [
            "-sS", "--max-time", "30", "--http2",
            "--proxy", "http://127.0.0.1:\(proxyPort)",
            "--cacert", harness.caURL.path,
        ] + (0..<requestCount).map { "https://127.0.0.1:\(port)/keepalive-\($0)" }
        let result = try HTTP2PerformanceGateTests.runCurl(arguments)
        XCTAssertEqual(result.status, 0, result.output)

        let flows = harness.waitForTerminalH2Flows(requestCount, timeout: 5)
        XCTAssertEqual(flows.count, requestCount, "one flow per request")
        for flow in flows {
            XCTAssertNil(flow.error)
            XCTAssertEqual(flow.response?.statusCode, 200)
            XCTAssertNotNil(flow.timing.end)
        }
    }

    // MARK: - Harness

    /// Counts engine flow emissions per flow ID — the metric the capture gates bound.
    private final class EmitCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [UUID: Int] = [:]
        private var flows: [UUID: Flow] = [:]
        private var order: [UUID] = []

        func handle(_ event: ProxyEvent) {
            guard case .flow(let flow) = event else { return }
            lock.lock()
            if flows[flow.id] == nil { order.append(flow.id) }
            counts[flow.id, default: 0] += 1
            flows[flow.id] = flow
            lock.unlock()
        }

        var totalEmits: Int {
            lock.lock(); defer { lock.unlock() }
            return counts.values.reduce(0, +)
        }

        func emits(for flow: Flow) -> Int {
            lock.lock(); defer { lock.unlock() }
            return counts[flow.id] ?? 0
        }

        var all: [Flow] {
            lock.lock(); defer { lock.unlock() }
            return order.compactMap { flows[$0] }
        }
    }

    private struct Harness {
        let engine: ProxyEngine
        let counter: EmitCounter
        let originPort: Int
        let caURL: URL
        let stop: () -> Void

        func curl(_ options: [String], path: String) throws -> CurlResult {
            var arguments: [String] = ["-sS", "--max-time", "60"]
            arguments.append(contentsOf: options)
            arguments.append(contentsOf: [
                "--proxy", "http://127.0.0.1:\(engine.boundPort!)",
                "--cacert", caURL.path,
                "https://127.0.0.1:\(originPort)\(path)",
            ])
            return try HTTP2PerformanceGateTests.runCurl(arguments)
        }

        /// One decoded, fully terminal h2 flow.
        func waitForTerminalH2Flow(timeout: TimeInterval) -> Flow? {
            waitForTerminalH2Flows(1, timeout: timeout).first
        }

        /// Wait until `count` decoded h2 flows are terminal (response seen and closed).
        func waitForTerminalH2Flows(_ count: Int, timeout: TimeInterval) -> [Flow] {
            let deadline = Date().addingTimeInterval(timeout)
            var terminal: [Flow] = []
            while Date() < deadline {
                terminal = counter.all.filter { $0.request.httpVersion == "HTTP/2" && $0.response != nil && $0.timing.end != nil }
                if terminal.count >= count { return terminal }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return terminal
        }
    }

    private func makeHarness(body: String, contentType: String) throws -> Harness {
        let originCA = try CertificateAuthority(commonName: "ProxyKit Gate Origin CA")
        let originLeaf = try originCA.makeLeafCertificate(forHost: "127.0.0.1")
        let origin = try H2TestServer(
            alpn: .h2Only,
            certificatePEM: originLeaf.certificatePEM,
            privateKeyPEM: originLeaf.privateKeyPEM,
            body: body,
            contentType: contentType
        )
        let originPort = try origin.start()

        let engineCA = try CertificateAuthority(commonName: "ProxyKit Gate CA")
        let engine = try ProxyEngine(
            configuration: ProxyConfiguration(host: "127.0.0.1", port: 0, socksPort: nil),
            authority: engineCA
        )
        let counter = EmitCounter()
        engine.onEvent = { counter.handle($0) }
        try engine.start()

        let caURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-gate-\(UUID().uuidString).pem")
        try engineCA.certificatePEM.write(to: caURL, atomically: true, encoding: .utf8)

        return Harness(
            engine: engine,
            counter: counter,
            originPort: originPort,
            caURL: caURL,
            stop: {
                engine.stop()
                origin.stop()
                try? FileManager.default.removeItem(at: caURL)
            }
        )
    }

    private static func writeTemporaryFile(_ name: String, bytes: Int) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxymaxx-gate-\(name)-\(UUID().uuidString).bin")
        let data = Data(repeating: UInt8(ascii: "u"), count: bytes)
        try? data.write(to: url)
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
