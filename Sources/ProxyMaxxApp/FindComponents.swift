import AppKit
import SwiftUI

/// One find jump: select and reveal a match inside a body text view.
/// `id` makes each request unique so repeating a jump to the same range still fires.
struct FindMatchJump: Equatable {
    let id = UUID()
    let range: NSRange
}

/// Case-insensitive match sweep shared by the inspector body and the mock response editor.
/// Bounded so a huge payload cannot stall the UI thread.
enum FindMatches {
    static func ranges(in text: String, query: String, limit: Int = 10_000) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let content = text as NSString
        var ranges: [NSRange] = []
        var searchRange = NSRange(location: 0, length: content.length)
        while searchRange.location < content.length, ranges.count < limit {
            let found = content.range(of: query, options: .caseInsensitive, range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            let next = found.location + found.length
            searchRange = NSRange(location: next, length: content.length - next)
        }
        return ranges
    }
}

/// Inline find bar: query field, match counter, previous/next, close.
///
/// Matches macOS's find affordances without `findNavigator` (macOS 26+) so the
/// inspector keeps working on the 14.0 deployment target.
struct FindBarView: View {
    @Binding var query: String
    let matchIndex: Int
    let matchCount: Int
    @FocusState.Binding var isFocused: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(L10n.string("find.placeholder"), text: $query)
                .textFieldStyle(.plain)
                .frame(width: 140)
                .focused($isFocused)
                .onSubmit { onNext() }
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }
            countLabel
            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
            }
            .disabled(matchCount == 0)
            .accessibilityLabel(Text(L10n.string("find.previous")))
            Button(action: onNext) {
                Image(systemName: "chevron.down")
            }
            .disabled(matchCount == 0)
            .accessibilityLabel(Text(L10n.string("find.next")))
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(L10n.string("find.close")))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var countLabel: some View {
        if matchCount == 0 {
            if !query.isEmpty {
                Text("find.noMatches")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(L10n.format("find.matchCount", matchIndex + 1, matchCount))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

/// Read-only AppKit text view for captured bodies.
///
/// `Text` offers selection but no way to select or scroll to a range, so the body is
/// rendered by `NSTextView`: the find bar can jump between matches, and the view's
/// context menu carries Find, Copy, and Select All. The view sizes itself to its
/// content so the inspector keeps scrolling as one surface instead of nesting scroll views.
struct FindableTextView: NSViewRepresentable {
    let text: String
    let jump: FindMatchJump?
    let onFind: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onFind: onFind) }

    final class Coordinator: NSObject {
        var onFind: () -> Void
        var lastJumpID: UUID?

        init(onFind: @escaping () -> Void) {
            self.onFind = onFind
        }

        @objc func find(_ sender: Any?) {
            onFind()
        }
    }

    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textColor = .labelColor
        textView.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        // Body bytes are data, not prose: no substitutions or spell checking.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.menu = makeMenu(coordinator: context.coordinator)
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        context.coordinator.onFind = onFind
        if textView.string != text {
            textView.string = text
        }
        updateContainerWidth(for: textView)
        if let jump, jump.id != context.coordinator.lastJumpID {
            context.coordinator.lastJumpID = jump.id
            textView.selectedRange = jump.range
            textView.scrollRangeToVisible(jump.range)
            textView.showFindIndicator(for: jump.range)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0,
              let container = textView.textContainer,
              let layoutManager = textView.layoutManager else { return nil }
        let inset = textView.textContainerInset
        container.containerSize = NSSize(
            width: max(width - inset.width * 2, 1),
            height: CGFloat.greatestFiniteMagnitude
        )
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        return CGSize(width: width, height: ceil(used.height + inset.height * 2))
    }

    private func updateContainerWidth(for textView: NSTextView) {
        guard let container = textView.textContainer else { return }
        let width = textView.bounds.width - textView.textContainerInset.width * 2
        guard width > 0 else { return }
        container.widthTracksTextView = false
        if container.containerSize.width != width {
            container.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    private func makeMenu(coordinator: Coordinator) -> NSMenu {
        let menu = NSMenu()
        let findItem = NSMenuItem(
            title: L10n.string("common.find"),
            action: #selector(Coordinator.find(_:)),
            keyEquivalent: "f"
        )
        findItem.target = coordinator
        menu.addItem(findItem)
        menu.addItem(.separator())

        let copyItem = NSMenuItem(
            title: L10n.string("common.copy"),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        copyItem.target = nil
        menu.addItem(copyItem)

        let selectAllItem = NSMenuItem(
            title: L10n.string("common.selectAll"),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        selectAllItem.target = nil
        menu.addItem(selectAllItem)
        return menu
    }
}
