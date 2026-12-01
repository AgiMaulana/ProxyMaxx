import SwiftUI
import AppKit
import RuleKit

// MARK: - Mock response text view

/// A find jump: select and reveal one match inside the text editor.
/// `id` makes each request unique so repeat jumps to the same range still fire.
struct MockResponseFindJump: Equatable {
    let id = UUID()
    let range: NSRange
}

/// `NSTextView`-backed replacement for `TextEditor` over a text payload.
/// SwiftUI's `findNavigator` is macOS 26+ and `TextEditor` exposes no selection control,
/// so the editor is backed by AppKit to let the find bar select and scroll to matches.
///
/// Lifted out of `MapLocalView` unchanged so the Map Local editor and Compose share one
/// editor instead of two copies drifting apart.
struct MockResponseTextView: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    let findJump: MockResponseFindJump?
    let issue: MapLocalResponseValidator.Issue?

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>
        var lastJumpID: UUID?
        weak var textView: NSTextView?

        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.backgroundColor = .textBackgroundColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        // Keep JSON / HTTP message content pristine: no smart quotes, dashes, or completions.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.minSize = .zero
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.textView = textView
        // Push external content changes (template insert, file selection) without
        // clobbering the caret while the user is typing in the text view itself.
        if textView.string != text {
            textView.string = text
        }
        textView.isEditable = isEditable
        applyIssueHighlight(to: textView)
        if let jump = findJump, jump.id != context.coordinator.lastJumpID {
            context.coordinator.lastJumpID = jump.id
            textView.selectedRange = jump.range
            textView.scrollRangeToVisible(jump.range)
        }
    }

    /// Underline the mistake without touching the document text, so the content the user
    /// saves stays exactly what they typed.
    private func applyIssueHighlight(to textView: NSTextView) {
        guard let layoutManager = textView.layoutManager else { return }
        let full = NSRange(location: 0, length: (textView.string as NSString).length)
        let keys: [NSAttributedString.Key] = [.underlineStyle, .underlineColor, .backgroundColor, .toolTip]
        for key in keys {
            layoutManager.removeTemporaryAttribute(key, forCharacterRange: full)
        }
        guard let issue, full.length > 0 else { return }
        let start = min(max(0, issue.utf16Offset), full.length - 1)
        let length = min(max(1, issue.utf16Length), full.length - start)
        let range = NSRange(location: start, length: length)
        layoutManager.addTemporaryAttribute(
            .underlineStyle,
            value: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
            forCharacterRange: range
        )
        layoutManager.addTemporaryAttribute(.underlineColor, value: NSColor.systemRed, forCharacterRange: range)
        layoutManager.addTemporaryAttribute(
            .backgroundColor,
            value: NSColor.systemRed.withAlphaComponent(0.12),
            forCharacterRange: range
        )
        layoutManager.addTemporaryAttribute(.toolTip, value: issue.message, forCharacterRange: range)
    }
}
