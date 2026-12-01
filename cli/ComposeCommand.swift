import Foundation
import FlowKit
import RuleKit

/// `proxymaxx-cli compose`: send an ad-hoc request, or run one from the saved collection.
///
/// No relay path: `RequestSender` dials with `URLSession` and the exchange comes back as an
/// ordinary `Flow`, printed with the same `FlowFormat` that `flows` emits so an agent parses
/// one shape. The collection is `compose.json`, read and written directly — saved requests
/// never reach the engine, so there is no IPC operation and no `FlowStore` write.
@MainActor
enum ComposeCommand {
    static func run(_ arguments: Arguments) async throws {
        switch arguments.positional.first {
        case "list": return try list(arguments.after("list"))
        case "save": return try save(arguments.after("save"))
        case "delete": return try delete(arguments.after("delete"))
        default: return try await send(arguments)
        }
    }

    // MARK: - Send

    private static func send(_ arguments: Arguments) async throws {
        let draft: ComposeRequest
        if arguments.has("saved") {
            // `--saved` is a bare switch so `flows --saved` keeps meaning what it means;
            // the name follows it positionally.
            let saved = arguments.value("saved") ?? ""
            let name = saved.isEmpty ? (arguments.positional.first ?? "") : saved
            guard !name.isEmpty else {
                fail("--saved needs the name of a saved request", usage: true)
            }
            guard let request = store().request(named: name) else {
                throw CLIError("no saved compose request named '\(name)'", hint: "run `proxymaxx-cli compose list`")
            }
            draft = request
        } else {
            draft = try adHocDraft(arguments)
        }

        guard let request = draft.makeRequest() else {
            throw CLIError(
                "cannot parse URL '\(draft.url)'",
                hint: "include a scheme, e.g. https://api.example.com/users"
            )
        }

        let format = try parseFormat(arguments)
        var configuration = RequestSenderConfiguration(timeout: try timeout(arguments))
        if arguments.has("via-proxy") {
            configuration.route = .viaProxy
            configuration.proxyPort = try proxyPort(arguments)
        }

        let flow = await RequestSender.send(request, configuration: configuration)
        if format == "text" {
            print(FlowFormat.text(flow))
        } else {
            FlowFormat.emit(flow, mode: format == "full" ? "full" : "summary")
        }
        if flow.error != nil { exit(ExitCode.failure) }
    }

    /// The draft the flags describe. A body is UTF-8 text, or base64 when the file it came
    /// from is not text, so a payload that is not valid UTF-8 still goes out byte for byte.
    private static func adHocDraft(_ arguments: Arguments) throws -> ComposeRequest {
        guard let rawURL = arguments.value("url"), !rawURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            fail("compose needs --url URL, or --saved NAME", usage: true)
        }
        let bodyFields = try payload(arguments)
        return ComposeRequest(
            method: arguments.value("method") ?? "GET",
            url: rawURL,
            headers: try headers(arguments.allValues("H")),
            body: bodyFields.body,
            isBodyBase64: bodyFields.isBase64
        )
    }

    /// The body flags, shared by `compose` and `compose save`.
    ///
    /// A file that is not valid UTF-8 is carried as base64 rather than lossily decoded, so
    /// a typed path to a binary payload still goes out byte for byte.
    private static func payload(_ arguments: Arguments) throws -> (body: String, isBase64: Bool) {
        guard !(arguments.value("body") != nil && arguments.value("body-file") != nil) else {
            throw CLIError("--body and --body-file both name the payload; choose one")
        }
        guard let path = arguments.value("body-file"), !path.isEmpty else {
            return (arguments.value("body") ?? "", false)
        }
        let data: Data
        if path == "-" {
            data = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            let fileURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let read = try? Data(contentsOf: fileURL) else {
                throw CLIError("cannot read body file at \(fileURL.path)")
            }
            data = read
        }
        if let text = String(data: data, encoding: .utf8) { return (text, false) }
        return (data.base64EncodedString(), true)
    }

    /// `-H "Name: value"`, repeatable; every occurrence is kept in order.
    private static func headers(_ raw: [String]) throws -> [Header] {
        try raw.map { line in
            guard let colon = line.firstIndex(of: ":") else {
                throw CLIError("header '\(line)' has no colon", hint: "write -H \"Name: value\" once per header")
            }
            let name = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                throw CLIError("header '\(line)' has an empty name")
            }
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            return Header(name: name, value: value)
        }
    }

    /// `--port` when given, else the running engine's port, else the 9090 default.
    private static func proxyPort(_ arguments: Arguments) throws -> Int {
        if let raw = arguments.value("port"), !raw.isEmpty {
            guard let port = Int(raw), (1...65_535).contains(port) else {
                throw CLIError("--port must be between 1 and 65535")
            }
            return port
        }
        return ProxyRegistry.read()?.httpPort ?? RequestSenderConfiguration().proxyPort
    }

    private static func timeout(_ arguments: Arguments) throws -> TimeInterval {
        guard let raw = arguments.value("timeout"), !raw.isEmpty else { return 60 }
        guard let value = Double(raw), value >= 0 else {
            throw CLIError("--timeout must be a number of seconds")
        }
        return value
    }

    private static func parseFormat(_ arguments: Arguments) throws -> String {
        guard let format = arguments.value("format"), !format.isEmpty else { return "json" }
        guard ["text", "json", "full"].contains(format) else {
            throw CLIError("--format must be text, json or full")
        }
        return format
    }

    // MARK: - Saved collection

    private static func store() -> ComposeStore {
        ComposeStore(persistenceURL: ComposeStore.defaultPersistenceURL)
    }

    private static func list(_ arguments: Arguments) throws {
        let requests = store().requests
        if arguments.has("json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(requests)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return
        }
        for request in requests {
            print("\(request.name)\t\(request.method) \(request.url)")
        }
    }

    private static func save(_ arguments: Arguments) throws {
        guard let name = arguments.value("name")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            throw CLIError("compose save needs --name NAME")
        }
        guard let rawURL = arguments.value("url"), !rawURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw CLIError("compose save needs --url URL")
        }
        let bodyFields = try payload(arguments)
        let model = store()
        var request = ComposeRequest(
            name: name,
            method: arguments.value("method") ?? "GET",
            url: rawURL,
            headers: try headers(arguments.allValues("H")),
            body: bodyFields.body,
            isBodyBase64: bodyFields.isBase64
        )
        // Saving the same name again replaces it in place instead of piling up copies.
        if let existing = model.request(named: name) { request.id = existing.id }
        model.upsert(request)
        model.flushToDisk()
        note("saved '\(name)'")
    }

    private static func delete(_ arguments: Arguments) throws {
        guard let name = arguments.value("name")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            throw CLIError("compose delete needs --name NAME")
        }
        let model = store()
        guard let request = model.request(named: name) else {
            throw CLIError("no saved compose request named '\(name)'", hint: "run `proxymaxx-cli compose list`")
        }
        model.remove(id: request.id)
        model.flushToDisk()
        note("deleted '\(name)'")
    }
}
