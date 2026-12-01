import Foundation

/// One aligned row of a side-by-side body comparison.
public enum DiffLineKind: String, Sendable, Equatable {
    /// Present, unchanged, on both sides.
    case equal
    /// Present on the right only.
    case added
    /// Present on the left only.
    case removed
}

/// One row of the diff, carrying both line numbers so each column can show its own
/// gutter. A removed line has no right number and an added line has no left number,
/// which is what lets the two columns stay aligned while only one holds text.
public struct DiffLine: Sendable, Equatable {
    public var kind: DiffLineKind
    public var leftNumber: Int?
    public var rightNumber: Int?
    public var text: String

    public init(kind: DiffLineKind, leftNumber: Int?, rightNumber: Int?, text: String) {
        self.kind = kind
        self.leftNumber = leftNumber
        self.rightNumber = rightNumber
        self.text = text
    }
}

/// How one header differs between the two sides. `nil` on a side means the header was
/// absent there, which is the difference between an added header and a changed one.
public struct HeaderChange: Sendable, Equatable {
    public var name: String
    public var left: String?
    public var right: String?

    public init(name: String, left: String?, right: String?) {
        self.name = name
        self.left = left
        self.right = right
    }

    public var isAddition: Bool { left == nil && right != nil }
    public var isRemoval: Bool { left != nil && right == nil }
    public var isChange: Bool { left != nil && right != nil }
}

/// The comparison of one body: identical, a line diff, an opaque binary pair, a body
/// on one side only, or something the diff cannot present as text.
public enum BodyDiff: Sendable, Equatable {
    case identical
    case text(lines: [DiffLine], truncated: Bool)
    case binary(leftBytes: Int, rightBytes: Int, isIdentical: Bool)
    case onlyOneSide(String)
    case unavailable

    /// True when the two bodies carry the same bytes, whatever the presentation.
    public var isIdentical: Bool {
        switch self {
        case .identical: return true
        case .text(let lines, _): return lines.allSatisfy { $0.kind == .equal }
        case .binary(_, _, let isIdentical): return isIdentical
        case .onlyOneSide, .unavailable: return false
        }
    }

    /// The aligned rows to show, empty for anything that is not a text diff.
    public var lines: [DiffLine] {
        if case .text(let lines, _) = self { return lines }
        return []
    }

    /// True when the text diff stopped at the line cap.
    public var isTruncated: Bool {
        if case .text(_, let truncated) = self { return truncated }
        return false
    }
}

/// The comparison of one message — its headers and its body.
public struct MessageDiff: Sendable, Equatable {
    public var headers: [HeaderChange]
    public var body: BodyDiff
    /// Right body bytes minus left body bytes. Positive means the right side is larger.
    public var byteDelta: Int

    public init(headers: [HeaderChange], body: BodyDiff, byteDelta: Int) {
        self.headers = headers
        self.body = body
        self.byteDelta = byteDelta
    }

    /// True when nothing about this message differs.
    public var isIdentical: Bool {
        headers.isEmpty && body.isIdentical
    }
}

/// The comparison of two captured exchanges, ready to render.
public struct FlowDiff: Sendable, Equatable {
    public var leftLabel: String
    public var rightLabel: String
    public var leftStatus: Int?
    public var rightStatus: Int?
    public var methodChanged: Bool
    public var urlChanged: Bool
    public var request: MessageDiff
    /// Nil when the right side has no response at all.
    public var response: MessageDiff?

    public init(
        leftLabel: String,
        rightLabel: String,
        leftStatus: Int?,
        rightStatus: Int?,
        methodChanged: Bool,
        urlChanged: Bool,
        request: MessageDiff,
        response: MessageDiff?
    ) {
        self.leftLabel = leftLabel
        self.rightLabel = rightLabel
        self.leftStatus = leftStatus
        self.rightStatus = rightStatus
        self.methodChanged = methodChanged
        self.urlChanged = urlChanged
        self.request = request
        self.response = response
    }

    public var statusChanged: Bool { leftStatus != rightStatus }

    /// True when the endpoint, method and status all agree, so the comparison is about
    /// what came back rather than which request was made.
    public var sameEndpoint: Bool { !methodChanged && !urlChanged }

    /// True when neither side differs anywhere.
    public var isIdentical: Bool {
        !methodChanged && !urlChanged && !statusChanged
            && request.isIdentical && (response?.isIdentical ?? true)
    }
}

/// Caps that keep a large capture from stalling the UI or the CLI.
public struct DiffLimits: Sendable {
    /// Bytes taken from each body before rendering. Matches the inspector's preview cap.
    public var maxBodyBytes: Int
    /// Rows emitted before the comparison is marked truncated.
    public var maxLines: Int

    public init(maxBodyBytes: Int = 2 * 1024 * 1024, maxLines: Int = 20_000) {
        self.maxBodyBytes = maxBodyBytes
        self.maxLines = maxLines
    }
}

/// Compares two captured exchanges.
///
/// Pure and free of UI: the app's Diff window and `proxymaxx-cli flows diff` both call
/// this, so a comparison made from a window and one made from a shell agree line for
/// line. Line diffing uses the standard library's `CollectionDifference`.
public enum FlowDiffEngine {
    public static func compare(_ left: Flow, _ right: Flow, limits: DiffLimits = DiffLimits()) -> FlowDiff {
        FlowDiff(
            leftLabel: label(for: left),
            rightLabel: label(for: right),
            leftStatus: left.statusCode,
            rightStatus: right.statusCode,
            methodChanged: !left.method.elementsEqual(right.method, by: { $0.lowercased() == $1.lowercased() }),
            urlChanged: left.url != right.url,
            request: message(
                leftHeaders: left.request.headers,
                rightHeaders: right.request.headers,
                leftBody: left.request.body,
                rightBody: right.request.body,
                leftContentType: left.request.contentType,
                rightContentType: right.request.contentType,
                limits: limits
            ),
            response: responseComparison(left, right, limits: limits)
        )
    }

    /// "GET /users · 200" — the shape the window and the picker both show.
    public static func label(for flow: Flow) -> String {
        let status = flow.error != nil ? "error" : (flow.statusCode.map(String.init) ?? "no response")
        return "\(flow.method) \(flow.path) · \(status)"
    }

    private static func responseComparison(_ left: Flow, _ right: Flow, limits: DiffLimits) -> MessageDiff? {
        switch (left.response, right.response) {
        case (nil, nil):
            return nil
        case (let leftResponse?, let rightResponse?):
            return message(
                leftHeaders: leftResponse.headers,
                rightHeaders: rightResponse.headers,
                leftBody: leftResponse.body,
                rightBody: rightResponse.body,
                leftContentType: leftResponse.contentType,
                rightContentType: rightResponse.contentType,
                limits: limits
            )
        case (nil, let rightResponse?):
            return MessageDiff(
                headers: headerChanges(HTTPHeaders(), rightResponse.headers),
                body: .onlyOneSide("right"),
                byteDelta: rightResponse.decodedBody.count
            )
        case (let leftResponse?, nil):
            return MessageDiff(
                headers: headerChanges(leftResponse.headers, HTTPHeaders()),
                body: .onlyOneSide("left"),
                byteDelta: -leftResponse.decodedBody.count
            )
        }
    }

    private static func message(
        leftHeaders: HTTPHeaders,
        rightHeaders: HTTPHeaders,
        leftBody: Data,
        rightBody: Data,
        leftContentType: MIMEType?,
        rightContentType: MIMEType?,
        limits: DiffLimits
    ) -> MessageDiff {
        MessageDiff(
            headers: headerChanges(leftHeaders, rightHeaders),
            body: bodyDiff(
                left: leftBody,
                right: rightBody,
                leftContentType: leftContentType,
                rightContentType: rightContentType,
                limits: limits
            ),
            byteDelta: rightBody.count - leftBody.count
        )
    }

    // MARK: - Headers

    /// Every header that differs, in left-side order then right-side-only additions.
    /// Names compare case-insensitively, as HTTP requires; the left side's spelling is
    /// what the row displays.
    static func headerChanges(_ left: HTTPHeaders, _ right: HTTPHeaders) -> [HeaderChange] {
        var changes: [HeaderChange] = []
        var matchedRightIndices = Set<Int>()
        let rightEntries = right.entries

        for entry in left.entries {
            let index = rightEntries.firstIndex { $0.name.caseInsensitiveCompare(entry.name) == .orderedSame }
            if let index {
                matchedRightIndices.insert(index)
                let rightValue = rightEntries[index].value
                if rightValue != entry.value {
                    changes.append(HeaderChange(name: entry.name, left: entry.value, right: rightValue))
                }
            } else {
                changes.append(HeaderChange(name: entry.name, left: entry.value, right: nil))
            }
        }

        for (index, entry) in rightEntries.enumerated() where !matchedRightIndices.contains(index) {
            changes.append(HeaderChange(name: entry.name, left: nil, right: entry.value))
        }

        return changes
    }

    // MARK: - Bodies

    static func bodyDiff(
        left: Data,
        right: Data,
        leftContentType: MIMEType?,
        rightContentType: MIMEType?,
        limits: DiffLimits
    ) -> BodyDiff {
        if left.isEmpty && right.isEmpty { return .identical }

        let leftIsText = leftContentType?.isText ?? true
        let rightIsText = rightContentType?.isText ?? true

        if !leftIsText && !rightIsText {
            return .binary(leftBytes: left.count, rightBytes: right.count, isIdentical: left == right)
        }

        guard leftIsText && rightIsText else { return .unavailable }

        let leftText = BodyFormatting.rendered(
            data: left, contentType: leftContentType, mode: .pretty, limit: limits.maxBodyBytes
        )
        let rightText = BodyFormatting.rendered(
            data: right, contentType: rightContentType, mode: .pretty, limit: limits.maxBodyBytes
        )
        if leftText == rightText { return .identical }

        let (lines, truncated) = lineDiff(leftText, rightText, maxLines: limits.maxLines)
        return .text(lines: lines, truncated: truncated)
    }

    /// Align two texts line by line, left being the older side and right the newer one.
    ///
    /// `x.difference(from: y)` returns the edits that turn `y` into `x`: its `.remove`
    /// offsets index `y` and its `.insert` offsets index `x`. Asking the right side to
    /// become the left therefore makes a `.remove` a line only the left carries and an
    /// `.insert` a line only the right carries.
    static func lineDiff(_ left: String, _ right: String, maxLines: Int) -> ([DiffLine], Bool) {
        let leftLines = left.components(separatedBy: "\n")
        let rightLines = right.components(separatedBy: "\n")
        let difference = rightLines.difference(from: leftLines)

        var removedAtLeft: [Int: String] = [:]
        var addedAtRight: [Int: String] = [:]
        for change in difference {
            switch change {
            case .remove(let offset, let element, _):
                removedAtLeft[offset] = element
            case .insert(let offset, let element, _):
                addedAtRight[offset] = element
            }
        }

        var rows: [DiffLine] = []
        rows.reserveCapacity(leftLines.count + rightLines.count)
        var leftIndex = 0
        var rightIndex = 0
        var truncated = false

        // Checking the removal before the addition at the same position pairs a changed
        // line as a delete followed by an add, and walking each side by its own index
        // keeps every unchanged line on one row carrying both line numbers.
        while leftIndex < leftLines.count || rightIndex < rightLines.count {
            if rows.count >= maxLines {
                truncated = true
                break
            }

            if let removed = removedAtLeft[leftIndex] {
                rows.append(DiffLine(kind: .removed, leftNumber: leftIndex + 1, rightNumber: nil, text: removed))
                leftIndex += 1
                continue
            }

            if let added = addedAtRight[rightIndex] {
                rows.append(DiffLine(kind: .added, leftNumber: nil, rightNumber: rightIndex + 1, text: added))
                rightIndex += 1
                continue
            }

            guard leftIndex < leftLines.count, rightIndex < rightLines.count else { break }
            rows.append(DiffLine(
                kind: .equal,
                leftNumber: leftIndex + 1,
                rightNumber: rightIndex + 1,
                text: rightLines[rightIndex]
            ))
            leftIndex += 1
            rightIndex += 1
        }

        if !truncated, leftIndex < leftLines.count || rightIndex < rightLines.count {
            truncated = true
        }

        return (rows, truncated)
    }
}
