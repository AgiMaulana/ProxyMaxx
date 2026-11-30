import Foundation

/// Whitespace-only formatting for mock response content the user typed in the editor.
///
/// The response file is either a full HTTP/1.x message or a raw body, so both shapes are
/// handled: a JSON body inside a message is prettified while the status line, headers and
/// blank-line separator stay byte-for-byte intact.
public enum MapLocalResponseFormatting {
    public enum Result: Equatable {
        /// The content was valid JSON and this is the reformatted text.
        case formatted(String)
        /// No JSON object, array, or fragment was found in the content.
        case notJSON
        /// There was nothing but whitespace to format.
        case empty
    }

    /// Prettify the JSON in `content`, preserving key order, number spelling and the
    /// original bytes of every string. Only whitespace between tokens changes.
    public static func prettify(_ content: String) -> Result {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .empty
        }

        // Raw body or a complete JSON document: format the whole thing.
        if let formatted = prettyPrintedJSON(content) {
            return .formatted(formatted)
        }

        // Full HTTP message: keep everything through the blank line, format the body.
        guard let (head, separator, body) = splitHTTPMessage(content),
              let formattedBody = prettyPrintedJSON(body) else {
            return .notJSON
        }
        return .formatted(head + separator + formattedBody)
    }

    /// Returns the reformatted JSON when `text` is valid JSON, otherwise nil.
    static func prettyPrintedJSON(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              (try? JSONSerialization.jsonObject(
                  with: Data(trimmed.utf8),
                  options: [.fragmentsAllowed]
              )) != nil else {
            return nil
        }
        return reformat(trimmed)
    }

    /// Split at the first blank line, accepting both CRLF and LF message framing.
    private static func splitHTTPMessage(_ content: String) -> (head: String, separator: String, body: String)? {
        if let range = content.range(of: "\r\n\r\n") {
            return (String(content[..<range.lowerBound]), "\r\n\r\n", String(content[range.upperBound...]))
        }
        if let range = content.range(of: "\n\n") {
            return (String(content[..<range.lowerBound]), "\n\n", String(content[range.upperBound...]))
        }
        return nil
    }

    /// Re-indents valid JSON without reserializing it, so key order and literal spellings
    /// survive the round trip (JSONSerialization reorders dictionaries and rewrites numbers).
    private static func reformat(_ json: String) -> String {
        let characters = Array(json)
        let indentUnit = "  "
        var output = ""
        output.reserveCapacity(json.count + json.count / 4)
        var indent = 0
        var inString = false
        var escaped = false

        func appendNewline(at level: Int) {
            output += "\n"
            output += String(repeating: indentUnit, count: max(0, level))
        }

        func previousNonSpace(before index: Int) -> Character? {
            var cursor = index - 1
            while cursor >= 0, characters[cursor].isWhitespace { cursor -= 1 }
            return cursor >= 0 ? characters[cursor] : nil
        }

        func nextNonSpace(after index: Int) -> Character? {
            var cursor = index + 1
            while cursor < characters.count, characters[cursor].isWhitespace { cursor += 1 }
            return cursor < characters.count ? characters[cursor] : nil
        }

        for (index, character) in characters.enumerated() {
            if inString {
                output.append(character)
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }

            switch character {
            case "\"":
                inString = true
                output.append(character)
            case "{", "[":
                output.append(character)
                let closer: Character = character == "{" ? "}" : "]"
                if nextNonSpace(after: index) != closer {
                    indent += 1
                    appendNewline(at: indent)
                }
            case "}", "]":
                let opener: Character = character == "}" ? "{" : "["
                if previousNonSpace(before: index) != opener {
                    indent -= 1
                    appendNewline(at: indent)
                }
                output.append(character)
            case ",":
                output.append(character)
                appendNewline(at: indent)
            case ":":
                output += ": "
            case " ", "\t", "\n", "\r":
                continue
            default:
                output.append(character)
            }
        }
        return output
    }
}
