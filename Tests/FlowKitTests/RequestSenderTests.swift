import XCTest
@testable import FlowKit

final class RequestSenderTests: XCTestCase {
    struct StubResponse {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var error: Error?
    }

    /// Echoes the request it saw, so a test can assert what URLSession was handed.
    private class StubProtocol: URLProtocol {
        static var handler: ((URLRequest) -> StubResponse)?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler, let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            let stub = handler(request)
            if let error = stub.error {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty { client?.urlProtocol(self, didLoad: stub.body) }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func request(
        method: String = "GET",
        url: String = "https://example.com/x",
        headers: [(String, String)] = [],
        body: String = ""
    ) -> HTTPRequest {
        var value = HTTPHeaders()
        for header in headers { value.add(name: header.0, value: header.1) }
        return HTTPRequest(
            urlString: url, method: method, headers: value, body: Data(body.utf8)
        )!
    }

    override func tearDown() {
        StubProtocol.handler = nil
        super.tearDown()
    }

    func testSuccessfulExchangeBecomesAFlow() async {
        StubProtocol.handler = { _ in
            StubResponse(
                status: 201,
                headers: ["Content-Type": "application/json", "X-Trace": "abc"],
                body: Data(#"{"ok":true}"#.utf8)
            )
        }

        let flow = await RequestSender.send(request(), session: session())

        XCTAssertNil(flow.error)
        XCTAssertEqual(flow.statusCode, 201)
        XCTAssertEqual(flow.response?.body, Data(#"{"ok":true}"#.utf8))
        XCTAssertEqual(flow.response?.headers["X-Trace"], "abc")
        XCTAssertEqual(flow.response?.headers["Content-Length"], "11")
        XCTAssertTrue(flow.isIntercepted)
        XCTAssertNotNil(flow.timing.total)
        XCTAssertNotNil(flow.timing.latency)
        XCTAssertEqual(flow.state, .completed)
    }

    func testInflationHeadersAreDroppedAndTheLengthIsTheReceivedBytes() async {
        // URLSession inflates gzip itself; a handed-back `Content-Encoding` would make
        // the inspector inflate the already-decoded body a second time.
        StubProtocol.handler = { _ in
            StubResponse(
                headers: ["Content-Encoding": "gzip", "Transfer-Encoding": "chunked"],
                body: Data("decoded".utf8)
            )
        }

        let flow = await RequestSender.send(request(), session: session())

        XCTAssertNil(flow.response?.headers["Content-Encoding"])
        XCTAssertNil(flow.response?.headers["Transfer-Encoding"])
        XCTAssertEqual(flow.response?.headers["Content-Length"], "7")
        XCTAssertEqual(flow.response?.decodedBody, Data("decoded".utf8))
    }

    func testTransportFailureBecomesAFlowErrorNotAThrow() async {
        StubProtocol.handler = { _ in StubResponse(error: URLError(.cannotConnectToHost)) }

        let flow = await RequestSender.send(request(), session: session())

        XCTAssertTrue(flow.error?.hasPrefix("Send failed:") == true, "got \(flow.error ?? "nil")")
        XCTAssertNil(flow.response)
        XCTAssertEqual(flow.state, .failed)
    }

    func testURLSessionOwnedHeadersAreNotForwarded() async {
        var seen: URLRequest?
        StubProtocol.handler = { request in
            seen = request
            return StubResponse()
        }

        _ = await RequestSender.send(
            request(headers: [
                ("Content-Length", "999"),
                ("Host", "evil.example"),
                ("Connection", "close"),
                ("X-Keep", "yes")
            ]),
            session: session()
        )

        XCTAssertEqual(seen?.value(forHTTPHeaderField: "X-Keep"), "yes")
        XCTAssertNil(seen?.value(forHTTPHeaderField: "Host"))
        XCTAssertNil(seen?.value(forHTTPHeaderField: "Connection"))
    }

    func testBodyIsSentForNonGETMethodsOnly() async {
        var seen: URLRequest?
        StubProtocol.handler = { request in
            seen = request
            return StubResponse()
        }

        _ = await RequestSender.send(request(method: "POST", body: "hello"), session: session())
        // URLSession moves an httpBody into a stream, which is what it actually sends.
        let sent = seen.flatMap { $0.httpBody }
            ?? seen?.httpBodyStream.flatMap { stream -> Data? in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 64)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return data
            }
        XCTAssertEqual(sent, Data("hello".utf8))
    }

    func testZeroTimeoutMeansNoDeadlineAndRedirectsDefaultToFollow() {
        let unlimited = RequestSenderConfiguration(timeout: 0).sessionConfiguration()
        XCTAssertGreaterThan(unlimited.timeoutIntervalForRequest, 60 * 60 * 24)
        XCTAssertGreaterThan(unlimited.timeoutIntervalForResource, 60 * 60 * 24)

        let bounded = RequestSenderConfiguration(timeout: 15).sessionConfiguration()
        XCTAssertEqual(bounded.timeoutIntervalForRequest, 15)

        XCTAssertTrue(RequestSenderConfiguration().followRedirects)
        XCTAssertFalse(RequestSenderConfiguration(followRedirects: false).followRedirects)
    }

    func testDirectAvoidsTheSystemProxyAndViaProxyPointsAtTheEngine() {
        let direct = RequestSenderConfiguration(route: .direct).sessionConfiguration()
        XCTAssertEqual(direct.connectionProxyDictionary?.isEmpty ?? true, true)

        let proxied = RequestSenderConfiguration(
            route: .viaProxy, proxyHost: "127.0.0.1", proxyPort: 9091
        ).sessionConfiguration()
        XCTAssertEqual(proxied.connectionProxyDictionary?["HTTPEnable"] as? Int, 1)
        XCTAssertEqual(proxied.connectionProxyDictionary?["HTTPPort"] as? Int, 9091)
        XCTAssertEqual(proxied.connectionProxyDictionary?["HTTPSPort"] as? Int, 9091)
        XCTAssertEqual(proxied.connectionProxyDictionary?["HTTPProxy"] as? String, "127.0.0.1")
    }
}
