import XCTest
@testable import FlowKit

final class FlowDiffTests: XCTestCase {
    private func flow(
        method: String = "GET",
        path: String = "/users",
        status: Int? = 200,
        requestBody: String = "",
        responseBody: String = "",
        requestHeaders: [(String, String)] = [],
        responseHeaders: [(String, String)] = [],
        contentType: String? = "application/json"
    ) -> Flow {
        var requestHeadersValue = HTTPHeaders()
        for header in requestHeaders { requestHeadersValue.add(name: header.0, value: header.1) }
        var responseHeadersValue = HTTPHeaders()
        if let contentType { responseHeadersValue.add(name: "Content-Type", value: contentType) }
        for header in responseHeaders { responseHeadersValue.add(name: header.0, value: header.1) }

        return Flow(
            request: HTTPRequest(
                method: method,
                scheme: "https",
                host: "api.example.com",
                port: 443,
                path: path,
                headers: requestHeadersValue,
                body: Data(requestBody.utf8)
            ),
            response: status.map {
                HTTPResponse(
                    statusCode: $0,
                    headers: responseHeadersValue,
                    body: Data(responseBody.utf8)
                )
            }
        )
    }

    // MARK: - Identity

    func testIdenticalFlowsAreIdentical() {
        let left = flow(responseBody: "{\"a\":1}")
        let right = flow(responseBody: "{\"a\":1}")

        let diff = FlowDiffEngine.compare(left, right)

        XCTAssertTrue(diff.isIdentical)
        XCTAssertFalse(diff.methodChanged)
        XCTAssertFalse(diff.urlChanged)
        XCTAssertFalse(diff.statusChanged)
        XCTAssertEqual(diff.request.body, .identical)
        XCTAssertEqual(diff.response?.body, .identical)
        XCTAssertEqual(diff.request.byteDelta, 0)
    }

    // MARK: - Lines

    func testAddedLineAppearsOnTheRightOnly() {
        let left = flow(responseBody: "first\nsecond", contentType: "text/plain")
        let right = flow(responseBody: "first\nsecond\nthird", contentType: "text/plain")

        guard case .text(let lines, _) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a text diff")
        }

        let added = lines.filter { $0.kind == .added }
        XCTAssertEqual(added.map(\.text), ["third"])
        XCTAssertNil(added.first?.leftNumber, "an added line exists only on the right")
        XCTAssertEqual(added.first?.rightNumber, 3)
        XCTAssertEqual(lines.filter { $0.kind == .equal }.count, 2)
    }

    func testRemovedLineAppearsOnTheLeftOnly() {
        let left = flow(responseBody: "one\ntwo\nthree", contentType: "text/plain")
        let right = flow(responseBody: "one\nthree", contentType: "text/plain")

        guard case .text(let lines, _) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a text diff")
        }

        let removed = lines.filter { $0.kind == .removed }
        XCTAssertEqual(removed.map(\.text), ["two"])
        XCTAssertNil(removed.first?.rightNumber)
        XCTAssertEqual(removed.first?.leftNumber, 2)
    }

    func testChangedLineIsAPairedRemovalAndAddition() {
        let left = flow(responseBody: "alpha\nbeta", contentType: "text/plain")
        let right = flow(responseBody: "alpha\ngamma", contentType: "text/plain")

        guard case .text(let lines, _) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a text diff")
        }

        XCTAssertTrue(lines.contains { $0.kind == .added && $0.text == "gamma" })
        XCTAssertTrue(lines.contains { $0.kind == .removed && $0.text == "beta" })
    }

    func testLineNumbersFollowEachSide() {
        let left = flow(responseBody: "a\nb\nc", contentType: "text/plain")
        let right = flow(responseBody: "a\nc", contentType: "text/plain")

        guard case .text(let lines, _) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a text diff")
        }

        let firstEqual = lines.first { $0.kind == .equal }
        XCTAssertEqual(firstEqual?.leftNumber, 1)
        XCTAssertEqual(firstEqual?.rightNumber, 1)

        let lastEqual = lines.last { $0.kind == .equal }
        XCTAssertEqual(lastEqual?.leftNumber, 3)
        XCTAssertEqual(lastEqual?.rightNumber, 2)
    }

    func testLineCapMarksTheDiffTruncated() {
        let body = (0..<50).map { "line \($0)" }.joined(separator: "\n")
        let left = flow(responseBody: body)
        let right = flow(responseBody: body + "\nextra")

        let diff = FlowDiffEngine.compare(left, right, limits: DiffLimits(maxBodyBytes: 1 << 20, maxLines: 10))

        guard case .text(let lines, let truncated) = diff.response?.body else {
            return XCTFail("expected a text diff")
        }
        XCTAssertLessThanOrEqual(lines.count, 10)
        XCTAssertTrue(truncated)
    }

    // MARK: - Headers

    func testHeaderChangeDetectsChangedValue() {
        let left = flow(responseHeaders: [("X-Trace", "one")])
        let right = flow(responseHeaders: [("X-Trace", "two")])

        let changes = FlowDiffEngine.compare(left, right).response?.headers ?? []

        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.name, "X-Trace")
        XCTAssertEqual(changes.first?.left, "one")
        XCTAssertEqual(changes.first?.right, "two")
        XCTAssertEqual(changes.first?.isChange, true)
    }

    func testHeaderAddedAndRemoved() {
        let left = flow(responseHeaders: [("X-Only-Left", "a")])
        let right = flow(responseHeaders: [("X-Only-Right", "b")])

        let changes = FlowDiffEngine.compare(left, right).response?.headers ?? []
        let names = Set(changes.map(\.name))

        XCTAssertEqual(names, ["X-Only-Left", "X-Only-Right"])
        XCTAssertEqual(changes.first { $0.name == "X-Only-Left" }?.isRemoval, true)
        XCTAssertEqual(changes.first { $0.name == "X-Only-Right" }?.isAddition, true)
    }

    func testHeaderNamesCompareCaseInsensitively() {
        let left = flow(responseHeaders: [("X-Trace", "same")])
        let right = flow(responseHeaders: [("x-trace", "same")])

        XCTAssertEqual(FlowDiffEngine.compare(left, right).response?.headers.count, 0)
    }

    // MARK: - Bodies

    func testBinaryBodiesCompareByBytes() {
        let left = flow(responseBody: "\u{0}\u{1}", contentType: "image/png")
        let right = flow(responseBody: "\u{0}\u{2}", contentType: "image/png")

        guard case .binary(let leftBytes, let rightBytes, let isIdentical) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a binary diff")
        }
        XCTAssertFalse(isIdentical)
        XCTAssertEqual(leftBytes, 2)
        XCTAssertEqual(rightBytes, 2)
    }

    func testBinaryIdenticalBodies() {
        let left = flow(responseBody: "abcd", contentType: "image/png")
        let right = flow(responseBody: "abcd", contentType: "image/png")

        guard case .binary(_, _, let isIdentical) = FlowDiffEngine.compare(left, right).response?.body else {
            return XCTFail("expected a binary diff")
        }
        XCTAssertTrue(isIdentical)
    }

    func testOneSidedResponseBody() {
        let left = flow(status: nil, responseBody: "")
        let right = flow(status: 200, responseBody: "hi")

        let diff = FlowDiffEngine.compare(left, right)

        XCTAssertEqual(diff.response?.body, .onlyOneSide("right"))
        XCTAssertEqual(diff.response?.byteDelta, 2)
    }

    // MARK: - Metadata

    func testByteDeltaIsRightMinusLeft() {
        let left = flow(responseBody: "12345")
        let right = flow(responseBody: "12")

        XCTAssertEqual(FlowDiffEngine.compare(left, right).response?.byteDelta, -3)
    }

    func testStatusAndMethodAndURLAreCompared() {
        let left = flow(method: "GET", path: "/users", status: 200)
        let right = flow(method: "POST", path: "/users/1", status: 404)

        let diff = FlowDiffEngine.compare(left, right)

        XCTAssertTrue(diff.methodChanged)
        XCTAssertTrue(diff.urlChanged)
        XCTAssertTrue(diff.statusChanged)
        XCTAssertEqual(diff.leftStatus, 200)
        XCTAssertEqual(diff.rightStatus, 404)
        XCTAssertFalse(diff.sameEndpoint)
    }

    func testLabelNamesMethodPathAndStatus() {
        let value = flow(method: "POST", path: "/orders?x=1", status: 201)
        XCTAssertEqual(FlowDiffEngine.label(for: value), "POST /orders?x=1 · 201")
    }
}
