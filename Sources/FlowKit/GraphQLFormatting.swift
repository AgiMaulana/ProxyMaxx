import Foundation

/// Renders a GraphQL request: the operation header a reader needs, the variables, and
/// the document itself.
///
/// There is no GraphQL parser here on purpose. The document is shown verbatim, and the
/// only text read out of it is the first operation keyword and its name, found by a
/// scanner that steps over comments and string literals. A response body is not
/// touched at all: `data`, `errors` and `extensions` are ordinary JSON, and the existing
/// pretty-printer already lays them out.
public enum GraphQLFormatting {
    /// Render `data` when it is a GraphQL request, otherwise nil.
    ///
    /// The JSON envelope is only parsed when the body could be one: a `"query"` key is
    /// looked for first, so an ordinary JSON body is not deserialised twice — once here
    /// and once by the pretty printer that ends up rendering it.
    public static func rendered(_ data: Data, contentType: MIMEType?) -> String? {
        guard !data.isEmpty else { return nil }
        let declared = contentType?.isGraphQL == true
        guard declared || data.range(of: queryKey) != nil else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
           let document = object as? [String: Any] {
            guard let query = document["query"] as? String else { return nil }
            return rendered(query: query, document: document)
        }
        // `application/graphql` carries the bare document instead of the JSON envelope.
        guard declared, let query = String(data: data, encoding: .utf8) else { return nil }
        return rendered(query: query, document: nil)
    }

    private static let queryKey = Data("\"query\"".utf8)

    private static func rendered(query rawQuery: String, document: [String: Any]?) -> String? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        // A plain search API sends `{"query":"pizza"}` and must keep the JSON view, so a
        // request body is only claimed when its document looks like GraphQL.
        guard let operation = operation(in: query) else { return nil }
        var lines = ["operation: \(operation.type)\(operation.name.map { " \($0)" } ?? "")"]
        if let name = document?["operationName"] as? String, !name.isEmpty {
            lines.append("operationName: \(name)")
        }
        if let variables = document?["variables"], let text = prettyJSON(variables) {
            lines.append("variables:")
            lines.append(text)
        }
        lines.append("query:")
        lines.append(query)
        return lines.joined(separator: "\n")
    }

    private static func prettyJSON(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The first operation in the document: its keyword and optional name.
    ///
    /// Skips whitespace, commas, `#` comments and string literals — including block
    /// strings, which precede a document only in schema SDL — so a comment mentioning
    /// `mutation` is not mistaken for the operation. A document with no operation
    /// keyword is a shorthand query, which is named after nothing.
    private static func operation(in query: String) -> (type: String, name: String?)? {
        let characters = Array(query)
        var index = 0
        while index < characters.count {
            guard let next = skipTrivia(characters, from: index) else { return nil }
            guard next < characters.count else { return nil }
            index = next
            let character = characters[index]
            if character == "{" { return ("query", nil) }
            guard isNameStart(character) else {
                index += 1
                continue
            }
            var end = index
            while end < characters.count, isNameCharacter(characters[end]) { end += 1 }
            let word = String(characters[index..<end])
            guard ["query", "mutation", "subscription", "fragment"].contains(word) else {
                return nil
            }
            return (word, name(after: end, in: characters))
        }
        return nil
    }

    /// Index of the first character at or after `start` that is neither whitespace nor
    /// part of a comment or string literal, or nil when a literal is left unclosed.
    private static func skipTrivia(_ characters: [Character], from start: Int) -> Int? {
        var index = start
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace || character == "," {
                index += 1
            } else if character == "#" {
                while index < characters.count, characters[index] != "\n" { index += 1 }
            } else if character == "\"" {
                guard let next = endOfString(characters, at: index) else { return nil }
                index = next
            } else {
                return index
            }
        }
        return index
    }

    /// The operation name that follows a keyword, if one does.
    private static func name(after index: Int, in characters: [Character]) -> String? {
        var cursor = index
        while cursor < characters.count, characters[cursor].isWhitespace || characters[cursor] == "," {
            cursor += 1
        }
        let start = cursor
        while cursor < characters.count, isNameCharacter(characters[cursor]) { cursor += 1 }
        return cursor > start ? String(characters[start..<cursor]) : nil
    }

    private static func isNameStart(_ character: Character) -> Bool {
        character.isLetter || character == "_"
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    /// Index just past the string literal that starts at `start`, or nil when unclosed.
    private static func endOfString(_ characters: [Character], at start: Int) -> Int? {
        let isBlock = start + 2 < characters.count
            && characters[start + 1] == "\""
            && characters[start + 2] == "\""
        if isBlock { return endOfBlockString(characters, at: start + 3) }
        var index = start + 1
        while index < characters.count {
            if characters[index] == "\\" { index += 2; continue }
            if characters[index] == "\"" { return index + 1 }
            index += 1
        }
        return nil
    }

    private static func endOfBlockString(_ characters: [Character], at start: Int) -> Int? {
        var index = start
        while index + 2 < characters.count {
            if characters[index] == "\\" { index += 2; continue }
            if characters[index] == "\"",
               characters[index + 1] == "\"",
               characters[index + 2] == "\"" {
                return index + 3
            }
            index += 1
        }
        return nil
    }
}
