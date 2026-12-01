import Foundation

public extension HTTPRequest {
    /// Builds a request from a user-typed URL.
    ///
    /// Compose and the editor need the same decomposition the proxy does, so it lives
    /// here instead of being rewritten per front end. A missing scheme defaults to
    /// `https`, which is what someone pasting `example.com/api` means.
    init?(
        urlString: String,
        method: String = "GET",
        headers: HTTPHeaders = HTTPHeaders(),
        body: Data = Data()
    ) {
        var text = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            // `mailto:a@b.c` names a scheme, not a host; only a bare `host:port` is a URL
            // to complete. Anything else without `://` gets https.
            if let colon = text.firstIndex(of: ":"),
               text[text.startIndex..<colon].allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }),
               let digit = text[text.index(after: colon)...].first, !digit.isNumber {
                return nil
            }
            text = "https://" + text
        }

        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return nil }

        var path = components.percentEncodedPath
        if path.isEmpty { path = "/" }
        if let query = components.percentEncodedQuery, !query.isEmpty { path += "?" + query }

        self.init(
            method: method,
            scheme: scheme,
            host: host,
            port: components.port ?? (scheme == "https" ? 443 : 80),
            path: path,
            headers: headers,
            body: body
        )
    }
}
