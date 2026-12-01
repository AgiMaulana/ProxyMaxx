import Foundation
import FlowKit

/// Turns HAR entries into `Flow` values.
///
/// A `.har` file is a capture that happened somewhere else — a browser devtools export, a
/// colleague's run, a CI artefact. Converting an entry into the same `Flow` the proxy
/// records lets everything downstream treat a file exactly like live traffic: the Diff
/// window compares the two shapes with one engine, and `proxymaxx-cli flows diff` reads
/// either source.
public enum HARFlowBridge {
    /// Convert every entry that names a request. A HAR entry without one carries nothing
    /// to compare, so it is skipped rather than failing the whole document.
    public static func flows(from entries: [HAREntry]) -> [Flow] {
        entries.compactMap(flow(from:))
    }

    /// Parse a HAR document and convert its entries.
    public static func flows(fromDocument data: Data) throws -> [Flow] {
        flows(from: try HARImporter.parse(data))
    }

    /// "GET https://api.example.com/users · 200" — what the entry picker shows, so two
    /// entries in one archive stay distinguishable.
    public static func label(for entry: HAREntry) -> String {
        let method = entry.request?.method ?? "?"
        let url = entry.request?.url ?? ""
        let status = entry.response?.status.map(String.init) ?? "no response"
        return "\(method) \(url) · \(status)"
    }

    public static func flow(from entry: HAREntry) -> Flow? {
        guard let request = entry.request else { return nil }

        let parsed = URLComponents(string: request.url ?? "")
        let scheme = parsed?.scheme ?? "https"
        let host = parsed?.host ?? ""
        let isHTTPS = scheme.caseInsensitiveCompare("https") == .orderedSame
        let port = parsed?.port ?? (isHTTPS ? 443 : 80)
        var path = parsed?.path ?? "/"
        if path.isEmpty { path = "/" }
        if let query = parsed?.query, !query.isEmpty { path += "?" + query }

        let requestHeaders = headers(request.headers)
        let requestBody = HARImporter.bodyData(for: HARContent(
            size: nil,
            mimeType: request.postData?.mimeType,
            text: request.postData?.text,
            encoding: request.postData?.encoding
        ))

        var response: HTTPResponse?
        if let harResponse = entry.response {
            response = HTTPResponse(
                statusCode: harResponse.status ?? 0,
                httpVersion: harResponse.httpVersion ?? "HTTP/1.1",
                headers: headers(harResponse.headers),
                body: HARImporter.bodyData(for: harResponse.content) ?? Data()
            )
        }

        let start = entry.startedDateTime.flatMap(ISO8601DateFormatter().date(from:)) ?? Date()
        var timing = FlowTiming(start: start)
        if let milliseconds = entry.time {
            timing.end = start.addingTimeInterval(milliseconds / 1000)
        }

        return Flow(
            request: HTTPRequest(
                method: request.method ?? "GET",
                scheme: scheme,
                host: host,
                port: port,
                path: path,
                httpVersion: request.httpVersion ?? "HTTP/1.1",
                headers: requestHeaders,
                body: requestBody ?? Data()
            ),
            response: response,
            timing: timing,
            isIntercepted: isHTTPS
        )
    }

    private static func headers(_ pairs: [HARNameValue]?) -> HTTPHeaders {
        var headers = HTTPHeaders()
        for pair in pairs ?? [] {
            guard let name = pair.name else { continue }
            headers.add(name: name, value: pair.value ?? "")
        }
        return headers
    }
}
