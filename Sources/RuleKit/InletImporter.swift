import Foundation

public enum InletImportError: LocalizedError {
    case unrecognized(String)
    case invalidEntry(String)

    public var errorDescription: String? {
        switch self {
        case .unrecognized(let reason): return "Unrecognized reverse-proxy settings: \(reason)"
        case .invalidEntry(let reason): return "Invalid reverse-proxy entry: \(reason)"
        }
    }
}

public enum InletImporter {
    public static func parseProxyman(_ data: Data) throws -> [InletRule] {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw InletImportError.unrecognized("invalid JSON (\(error.localizedDescription))")
        }
        var records: [[String: Any]] = []
        collectJSONEntries(in: json, into: &records)
        guard !records.isEmpty else {
            throw InletImportError.unrecognized("no entries with localPort, remoteHost and remotePort found")
        }
        return try records.enumerated().map { index, record in
            try makeRule(
                name: string(record["name"]),
                localPort: integer(record["localPort"]),
                host: string(record["remoteHost"]),
                remotePort: integer(record["remotePort"]),
                keepsClientHost: boolean(record["preserveHostInHeader"]) ?? false,
                forceTLS: boolean(record["isForceUsingSSL"]) ?? false,
                source: "Proxyman entry \(index + 1)"
            )
        }
    }

    public static func parseCharles(_ data: Data) throws -> [InletRule] {
        let delegate = CharlesReverseProxyXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else {
            let reason = parser.parserError?.localizedDescription ?? "parse failed"
            throw InletImportError.unrecognized("invalid Charles settings XML (\(reason))")
        }
        guard !delegate.entries.isEmpty else {
            throw InletImportError.unrecognized("no reverseProxy config entries found")
        }
        return try delegate.entries.enumerated().map { index, record in
            try makeRule(
                name: record["name"],
                localPort: integer(record["localport"]),
                host: record["host"] ?? record["remotehost"],
                remotePort: integer(record["port"] ?? record["remoteport"]),
                keepsClientHost: boolean(record["preservehostinheader"]) ?? false,
                forceTLS: boolean(
                    record["ssl"] ?? record["usessl"] ?? record["isssl"] ?? record["isforceusingssl"]
                ) ?? false,
                source: "Charles reverseProxy entry \(index + 1)"
            )
        }
    }

    public static func resolvingPortConflicts(
        in imported: [InletRule], against existing: [InletRule]
    ) -> [(rule: InletRule, portConflict: Bool)] {
        var claimed = Set(existing.filter { $0.isEnabled && $0.localPort != 0 }.map(\.localPort))
        return imported.map { rule in
            var resolved = rule
            let conflict = rule.isEnabled && rule.localPort != 0 && claimed.contains(rule.localPort)
            if conflict { resolved.localPort = 0 }
            if resolved.isEnabled && resolved.localPort != 0 { claimed.insert(resolved.localPort) }
            return (resolved, conflict)
        }
    }

    private static func collectJSONEntries(in value: Any, into records: inout [[String: Any]]) {
        if let object = value as? [String: Any] {
            if object["localPort"] != nil, object["remoteHost"] != nil, object["remotePort"] != nil {
                records.append(object)
            } else {
                for child in object.values { collectJSONEntries(in: child, into: &records) }
            }
        } else if let array = value as? [Any] {
            for child in array { collectJSONEntries(in: child, into: &records) }
        }
    }

    private static func makeRule(
        name: String?, localPort: Int?, host: String?, remotePort: Int?,
        keepsClientHost: Bool, forceTLS: Bool, source: String
    ) throws -> InletRule {
        guard let localPort, localPort == 0 || (1024...65535).contains(localPort) else {
            throw InletImportError.invalidEntry("\(source) has an invalid local port")
        }
        guard let host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw InletImportError.invalidEntry("\(source) has no remote host")
        }
        guard let remotePort, (1...65535).contains(remotePort) else {
            throw InletImportError.invalidEntry("\(source) has an invalid remote port")
        }
        let scheme = forceTLS || remotePort == 443 ? "https" : "http"
        return InletRule(
            name: name ?? "",
            localPort: localPort,
            upstreamHost: host.trimmingCharacters(in: .whitespacesAndNewlines),
            upstreamPort: remotePort,
            upstreamScheme: scheme,
            keepsClientHost: keepsClientHost
        )
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        return value as? String
    }

    private static func boolean(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = value as? String {
            switch value.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }
        return nil
    }
}

private final class CharlesReverseProxyXMLParser: NSObject, XMLParserDelegate {
    private let entryNames: Set<String> = ["reverseproxy", "reverseproxymapping", "reverseproxyentry"]
    private var elementStack: [String] = []
    private var entryDepth: Int?
    private var currentField: String?
    private var currentText = ""
    private var currentEntry: [String: String]?
    private(set) var entries: [[String: String]] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        elementStack.append(name)
        if currentEntry == nil, entryNames.contains(name) {
            currentEntry = [:]
            entryDepth = elementStack.count
        } else if let entryDepth, elementStack.count == entryDepth + 1 {
            currentField = name
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentField != nil { currentText += string }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = elementName.lowercased()
        if let currentField, currentField == name, elementStack.count == (entryDepth ?? 0) + 1 {
            self.currentEntry?[name] = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            self.currentField = nil
            currentText = ""
        }
        if entryDepth == elementStack.count {
            if let currentEntry,
               currentEntry["localport"] != nil || currentEntry["host"] != nil || currentEntry["remotehost"] != nil {
                entries.append(currentEntry)
            }
            currentEntry = nil
            entryDepth = nil
        }
        if !elementStack.isEmpty { elementStack.removeLast() }
    }
}
