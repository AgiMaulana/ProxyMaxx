import Foundation

/// Parses a `curl` command into a `ComposeRequest`.
///
/// Compose accepts a pasted cURL command in the URL field, which is the fastest way to
/// move a request from a terminal, a bug report or an issue into the editor.
///
/// Deliberately a small, forgiving parser over the flags that change a request:
/// method, URL, headers and a text body. It is not a shell: quoting is handled, but a
/// command this cannot read returns nil so the caller can keep the text as typed.
public enum CURLRequestParser {
    public static func request(from command: String) -> ComposeRequest? {
        let tokens = tokenize(command)
        guard let first = tokens.first, first.hasSuffix("curl") else { return nil }

        var method: String?
        var url: String?
        var headers: [Header] = []
        var body: String?
        var isHead = false

        var index = 1
        while index < tokens.count {
            let token = tokens[index]
            switch token {
            case "-X", "--request":
                method = tokens[safe: index + 1]?.uppercased()
                index += 2
            case "-H", "--header":
                if let raw = tokens[safe: index + 1], let parsed = header(raw) { headers.append(parsed) }
                index += 2
            case "-d", "--data", "--data-raw", "--data-binary", "--data-ascii":
                body = tokens[safe: index + 1]
                index += 2
            case "--data-urlencode":
                if let raw = tokens[safe: index + 1] {
                    body = [body, raw].compactMap { $0 }.joined(separator: "&")
                }
                index += 2
            case "-I", "--head":
                isHead = true
                index += 1
            case "-G", "--get":
                method = "GET"
                index += 1
            case "--url":
                url = tokens[safe: index + 1]
                index += 2
            case "-b", "--cookie", "-A", "--user-agent", "-e", "--referer", "-u", "--user":
                // Documented but not modelled as rows here: a cookie is replayable through
                // the Cookie header, and the rest are noise the user can add by hand.
                index += 2
            default:
                if token.hasPrefix("-") {
                    index += 1
                } else {
                    if url == nil { url = token }
                    index += 1
                }
            }
        }

        guard let url, !url.isEmpty else { return nil }
        let resolvedMethod = method ?? (isHead ? "HEAD" : (body == nil ? "GET" : "POST"))
        return ComposeRequest(
            method: resolvedMethod,
            url: url,
            headers: headers,
            body: body ?? ""
        )
    }

    /// Split on whitespace, honouring single quotes, double quotes and backslash escapes,
    /// which is what a command copied out of a shell looks like.
    static func tokenize(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var hasToken = false
        var escaped = false

        for character in command {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                hasToken = true
                continue
            }
            if let active = quote {
                if character == active {
                    quote = nil
                } else {
                    current.append(character)
                }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                hasToken = true
                continue
            }
            if character.isWhitespace {
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
                continue
            }
            current.append(character)
            hasToken = true
        }
        if hasToken { tokens.append(current) }
        return tokens
    }

    private static func header(_ raw: String) -> Header? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let name = String(raw[raw.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
        let value = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return Header(name: name, value: value)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
