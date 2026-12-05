import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A plain-text editor for authoring Markdown without automatic punctuation or spacing.
@MainActor
struct ReaderRawMarkdownEditor {
    @Binding var text: String
    let identifier: String
}

#if os(macOS)
extension ReaderRawMarkdownEditor: NSViewRepresentable {
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            text.wrappedValue = editor.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.importsGraphics = false
        editor.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.allowsUndo = true
        editor.setAccessibilityIdentifier(identifier)
        editor.string = text
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let editor = scroll.documentView as? NSTextView, !editor.hasMarkedText(),
              !editor.string.utf8.elementsEqual(text.utf8) else { return }
        editor.string = text
    }
}
#else
extension ReaderRawMarkdownEditor: UIViewRepresentable {
    final class Coordinator: NSObject, UITextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textViewDidChange(_ editor: UITextView) { text.wrappedValue = editor.text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextView {
        let editor = UITextView()
        editor.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        editor.adjustsFontForContentSizeCategory = true
        editor.autocapitalizationType = .none
        editor.autocorrectionType = .no
        editor.spellCheckingType = .no
        editor.smartQuotesType = .no
        editor.smartDashesType = .no
        editor.smartInsertDeleteType = .no
        editor.accessibilityIdentifier = identifier
        editor.text = text
        editor.delegate = context.coordinator
        return editor
    }

    func updateUIView(_ editor: UITextView, context: Context) {
        context.coordinator.text = $text
        guard editor.markedTextRange == nil, !editor.text.utf8.elementsEqual(text.utf8) else { return }
        editor.text = text
    }
}
#endif
