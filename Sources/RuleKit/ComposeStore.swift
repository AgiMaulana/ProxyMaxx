import Foundation
import Combine
import Branding
import FlowKit

/// The on-disk shape of the saved collection.
///
/// Both front ends write this same JSON, so a request saved by `proxymaxx-cli` shows up
/// in the window without a restart. Every field added after the first release decodes
/// with a default, so an older file still loads whole.
public struct ComposeFile: Codable, Equatable, Sendable {
    public var apiVersion: Int
    public var requests: [ComposeRequest]
    /// Newest first. Optional on disk: a file written before the history existed
    /// decodes with an empty log rather than failing whole.
    public var history: [ComposeHistoryEntry]

    public init(
        apiVersion: Int = 1,
        requests: [ComposeRequest] = [],
        history: [ComposeHistoryEntry] = []
    ) {
        self.apiVersion = apiVersion
        self.requests = requests
        self.history = history
    }

    private enum CodingKeys: String, CodingKey {
        case apiVersion, requests, history
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        apiVersion = try container.decodeIfPresent(Int.self, forKey: .apiVersion) ?? 1
        requests = try container.decodeIfPresent([ComposeRequest].self, forKey: .requests) ?? []
        history = try container.decodeIfPresent([ComposeHistoryEntry].self, forKey: .history) ?? []
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Observable collection of saved compose requests, persisted to disk.
///
/// Follows `RuleStore`: load once at init, debounce a save after each change, offer an
/// explicit flush for the quit path. The collection is plain state, never engine state,
/// so there is no `CommandIPC.Operation` and `reloadFromDisk()` is the whole sync story
/// with the CLI.
@MainActor
public final class ComposeStore: ObservableObject {
    @Published public private(set) var requests: [ComposeRequest] = []
    /// Newest first, capped by `historyLimit`. A log, not a collection: it survives
    /// relaunches but is never what Save writes.
    @Published public private(set) var history: [ComposeHistoryEntry] = []

    /// How many exchanges the log keeps. Old entries fall off the end.
    public var historyLimit = 100

    /// Where the collection lives; `nil` keeps the store in memory only, which is what
    /// tests want so they never read each other's leftovers.
    private let persistenceURL: URL?
    private var cancellables = Set<AnyCancellable>()

    public static var defaultPersistenceURL: URL {
        Brand.supportDirectory.appendingPathComponent("compose.json")
    }

    public init(persistenceURL: URL? = nil) {
        self.persistenceURL = persistenceURL
        if let persistenceURL { loadSavedState(from: persistenceURL) }
        objectWillChange
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.save() }
            .store(in: &cancellables)
    }

    private func loadSavedState(from url: URL) {
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ComposeFile.self, from: data) else { return }
        requests = file.requests
        history = file.history
    }

    /// Re-read the file. The window calls this when it opens so a CLI write is picked up
    /// without restarting the app.
    public func reloadFromDisk() {
        guard let persistenceURL else { return }
        loadSavedState(from: persistenceURL)
    }

    private func save() {
        guard let persistenceURL else { return }
        guard let data = try? ComposeFile(requests: requests, history: history).encoded() else { return }
        try? FileManager.default.createDirectory(
            at: persistenceURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: persistenceURL, options: .atomic)
    }

    /// Write the current collection now instead of waiting out the debounce.
    public func flushToDisk() {
        save()
    }

    public func currentFile() -> ComposeFile {
        ComposeFile(requests: requests, history: history)
    }

    // MARK: - Mutation

    /// Insert a new request, or replace the one with the same id in place.
    public func upsert(_ request: ComposeRequest) {
        if let index = requests.firstIndex(where: { $0.id == request.id }) {
            requests[index] = request
        } else {
            requests.append(request)
        }
    }

    public func remove(id: UUID) {
        requests.removeAll { $0.id == id }
    }

    // MARK: - History

    /// Log a finished exchange. Newest first, trimmed to `historyLimit`.
    public func record(_ entry: ComposeHistoryEntry) {
        history.insert(entry, at: 0)
        if history.count > historyLimit {
            history.removeLast(history.count - historyLimit)
        }
    }

    public func removeHistory(id: UUID) {
        history.removeAll { $0.id == id }
    }

    public func clearHistory() {
        history.removeAll()
    }

    /// A saved request by name, or by its `METHOD url` fallback.
    public func request(named name: String) -> ComposeRequest? {
        requests.first { $0.name == name }
            ?? requests.first { $0.displayName == name }
    }
}
