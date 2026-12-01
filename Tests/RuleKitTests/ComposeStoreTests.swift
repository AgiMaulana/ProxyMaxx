import XCTest
@testable import RuleKit
import FlowKit

@MainActor
final class ComposeStoreTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var fileURL: URL { directory.appendingPathComponent("compose.json") }

    func testAnInMemoryStoreWritesNothing() {
        let store = ComposeStore()
        store.upsert(ComposeRequest(name: "Health", url: "https://example.com/health"))
        store.flushToDisk()
        XCTAssertEqual(store.requests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testSavedRequestsSurviveAReload() throws {
        let store = ComposeStore(persistenceURL: fileURL)
        let request = ComposeRequest(
            name: "Create user",
            method: "POST",
            url: "https://api.example.com/users",
            headers: [Header(name: "Accept", value: "application/json")],
            body: #"{"name":"a"}"#
        )
        store.upsert(request)
        store.flushToDisk()

        let reloaded = ComposeStore(persistenceURL: fileURL)
        XCTAssertEqual(reloaded.requests, [request])
    }

    func testTheFileIsDeterministicAndVersioned() throws {
        let store = ComposeStore(persistenceURL: fileURL)
        store.upsert(ComposeRequest(name: "a", url: "https://a"))
        store.upsert(ComposeRequest(name: "b", url: "https://b"))
        store.flushToDisk()

        let data = try Data(contentsOf: fileURL)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains("\"apiVersion\" : 1"), text)
        XCTAssertTrue(text.contains("\"requests\""), text)
        // Sorted keys means every object in the file is byte-stable across runs.
        XCTAssertLessThan(
            try XCTUnwrap(text.range(of: "\"body\"")).lowerBound,
            try XCTUnwrap(text.range(of: "\"headers\"")).lowerBound
        )
    }

    func testAnOldFileWithoutTheNewFieldsStillLoads() throws {
        let json = #"{"requests":[{"id":"0A1B2C3D-0000-0000-0000-000000000000","url":"https://x","method":"GET"}]}"#
        try Data(json.utf8).write(to: fileURL)

        let store = ComposeStore(persistenceURL: fileURL)
        XCTAssertEqual(store.requests.count, 1)
        XCTAssertEqual(store.requests.first?.url, "https://x")
        XCTAssertEqual(store.requests.first?.name, "")
    }

    func testUpsertReplacesByIdAndRemoveDeletes() {
        let store = ComposeStore()
        var request = ComposeRequest(name: "one", url: "https://x")
        store.upsert(request)
        request.name = "renamed"
        store.upsert(request)

        XCTAssertEqual(store.requests.count, 1)
        XCTAssertEqual(store.requests.first?.name, "renamed")

        store.remove(id: request.id)
        XCTAssertTrue(store.requests.isEmpty)
    }

    func testLookupBySavedNameAndByFallback() {
        let store = ComposeStore()
        let named = ComposeRequest(name: "Health", url: "https://x/health")
        let unnamed = ComposeRequest(method: "GET", url: "https://x/y")
        store.upsert(named)
        store.upsert(unnamed)

        XCTAssertEqual(store.request(named: "Health")?.id, named.id)
        XCTAssertEqual(store.request(named: "GET https://x/y")?.id, unnamed.id)
        XCTAssertNil(store.request(named: "missing"))
    }

    func testHistoryIsNewestFirstAndCapped() {
        let store = ComposeStore()
        store.historyLimit = 3
        for index in 0..<5 {
            store.record(ComposeHistoryEntry(
                request: ComposeRequest(url: "https://x/\(index)"),
                statusCode: 200
            ))
        }
        XCTAssertEqual(store.history.count, 3)
        XCTAssertEqual(store.history.first?.request.url, "https://x/4")
        XCTAssertEqual(store.history.last?.request.url, "https://x/2")
    }

    func testHistoryRemovalAndClear() {
        let store = ComposeStore()
        let first = ComposeHistoryEntry(request: ComposeRequest(url: "https://a"), statusCode: 200)
        store.record(first)
        store.record(ComposeHistoryEntry(request: ComposeRequest(url: "https://b"), error: "x"))

        store.removeHistory(id: first.id)
        XCTAssertEqual(store.history.map { $0.request.url }, ["https://b"])

        store.clearHistory()
        XCTAssertTrue(store.history.isEmpty)
    }

    func testHistorySurvivesAReloadAndOldFilesStillLoad() throws {
        let store = ComposeStore(persistenceURL: fileURL)
        store.record(ComposeHistoryEntry(request: ComposeRequest(url: "https://kept"), statusCode: 200))
        store.flushToDisk()

        let reloaded = ComposeStore(persistenceURL: fileURL)
        XCTAssertEqual(reloaded.history.count, 1)
        XCTAssertEqual(reloaded.history.first?.request.url, "https://kept")

        // A file written before the history existed must still load its requests.
        try Data(#"{"apiVersion":1,"requests":[]}"#.utf8).write(to: fileURL)
        let legacy = ComposeStore(persistenceURL: fileURL)
        XCTAssertTrue(legacy.history.isEmpty)
        XCTAssertTrue(legacy.requests.isEmpty)
    }

    func testReloadPicksUpAnOutsideWrite() throws {
        let store = ComposeStore(persistenceURL: fileURL)
        store.upsert(ComposeRequest(name: "old", url: "https://old"))
        store.flushToDisk()

        // What `proxymaxx-cli` would write while the window is closed.
        let cli = ComposeFile(requests: [ComposeRequest(name: "from cli", url: "https://cli")])
        try cli.encoded().write(to: fileURL, options: .atomic)

        store.reloadFromDisk()
        XCTAssertEqual(store.requests.map(\.name), ["from cli"])
    }
}
