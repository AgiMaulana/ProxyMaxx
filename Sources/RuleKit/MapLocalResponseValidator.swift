import Foundation

/// Live syntax validation for the mock response editor.
///
/// The editor holds either a raw body or a full HTTP/1.x message, so a JSON body inside
/// a message is validated on its own while reported offsets stay relative to the whole
/// document (what `NSTextView` needs to highlight the mistake).
public enum MapLocalResponseValidator {
    /// The first mistake found in the JSON, positioned in the full editor content.
    public struct Issue: Equatable, Sendable {
        /// Human-readable reason from `JSONSerialization`, without its own line/column suffix.
        public let message: String
        /// UTF-16 offset into the full content.
        public let utf16Offset: Int
        /// UTF-16 length to highlight; always at least one character.
        public let utf16Length: Int
        /// 1-based line in the full content.
        public let line: Int
        /// 1-based column in the full content.
        public let column: Int
    }

    public enum Result: Equatable, Sendable {
        /// The content is not JSON (for example an HTML body), so there is nothing to report.
        case notJSON
        case valid
        case invalid(Issue)

        public var issue: Issue? {
            if case .invalid(let issue) = self { return issue }
            return nil
        }

        public var isValid: Bool { self == .valid }
    }

    /// Content above this size is not parsed on every keystroke.
    private static let maxValidatedUTF16Length = 1_000_000

    public static func validate(_ content: String) -> Result {
        let text = content as NSString
        guard text.length > 0, text.length <= maxValidatedUTF16Length else { return .notJSON }

        // A raw JSON document wins over HTTP framing: a blank line inside a string value
        // must not be mistaken for the end of the headers.
        if let candidate = jsonCandidate(in: text, range: NSRange(location: 0, length: text.length)) {
            return validate(candidate, in: text)
        }
        guard let separator = blankLineRange(in: text) else { return .notJSON }
        let bodyStart = separator.location + separator.length
        let bodyRange = NSRange(location: bodyStart, length: text.length - bodyStart)
        guard let candidate = jsonCandidate(in: text, range: bodyRange) else { return .notJSON }
        return validate(candidate, in: text)
    }

    private static func validate(_ candidate: NSRange, in text: NSString) -> Result {
        let json = text.substring(with: candidate)
        do {
            _ = try JSONSerialization.jsonObject(with: Data(json.utf8))
            return .valid
        } catch let error as NSError {
            let rawIndex = error.userInfo["NSJSONSerializationErrorIndex"] as? Int ?? 0
            // JSONSerialization reports a UTF-8 byte offset; NSTextView ranges are UTF-16.
            let byteCount = min(max(0, rawIndex), json.utf8.count)
            let utf16InCandidate = String(decoding: json.utf8.prefix(byteCount), as: UTF8.self).utf16.count
            let offset = min(candidate.location + utf16InCandidate, text.length - 1)
            let (line, column) = lineColumn(in: text, offset: offset)
            return .invalid(Issue(
                message: cleanMessage(
                    error.userInfo["NSDebugDescription"] as? String,
                    fallback: error.localizedDescription
                ),
                utf16Offset: offset,
                utf16Length: highlightLength(in: text, offset: offset),
                line: line,
                column: column
            ))
        }
    }

    /// The trimmed span of `range` when it starts with an object or array, otherwise nil.
    private static func jsonCandidate(in text: NSString, range: NSRange) -> NSRange? {
        guard range.length > 0 else { return nil }
        let inverted = CharacterSet.whitespacesAndNewlines.inverted
        let first = text.rangeOfCharacter(from: inverted, options: [], range: range)
        guard first.location != NSNotFound else { return nil }
        let last = text.rangeOfCharacter(from: inverted, options: [.backwards], range: range)
        guard last.location != NSNotFound else { return nil }
        let candidate = NSRange(location: first.location, length: last.location + last.length - first.location)
        let opening = text.substring(with: NSRange(location: candidate.location, length: 1))
        guard opening == "{" || opening == "[" else { return nil }
        return candidate
    }

    private static func blankLineRange(in text: NSString) -> NSRange? {
        for separator in ["\r\n\r\n", "\n\n"] {
            let found = text.range(of: separator)
            if found.location != NSNotFound { return found }
        }
        return nil
    }

    private static func lineColumn(in text: NSString, offset: Int) -> (line: Int, column: Int) {
        let prefix = text.substring(to: offset) as NSString
        var line = 1
        var lastBreak = -1
        for index in 0..<prefix.length where prefix.character(at: index) == 0x0A {
            line += 1
            lastBreak = index
        }
        return (line, offset - lastBreak)
    }

    private static func highlightLength(in text: NSString, offset: Int) -> Int {
        let lineRange = text.lineRange(for: NSRange(location: offset, length: 0))
        var end = lineRange.location + lineRange.length
        while end > offset, text.character(at: end - 1) == 0x0A || text.character(at: end - 1) == 0x0D {
            end -= 1
        }
        return max(1, end - offset)
    }

    private static func cleanMessage(_ debug: String?, fallback: String) -> String {
        guard var message = debug, !message.isEmpty else { return fallback }
        if let suffix = message.range(of: " around line ") {
            message = String(message[..<suffix.lowerBound])
        }
        return message
    }
}
