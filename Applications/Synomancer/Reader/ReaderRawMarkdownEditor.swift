import SwiftUI
#if os(macOS)
import AppKit
private typealias MarkdownSyntaxColor = NSColor
#else
import UIKit
private typealias MarkdownSyntaxColor = UIColor
#endif

/// A plain-text editor for authoring Markdown without automatic punctuation or spacing.
@MainActor
struct ReaderRawMarkdownEditor {
    @Binding var text: String
    let identifier: String
    var selection: Binding<[NSRange]>? = nil
    var undo: UndoManager? = nil
    var editable = true
    var visible = true
    var accessibilityName: String? = nil

    private func highlight(_ layout: NSLayoutManager?, text: String) {
        guard selection != nil, let layout else { return }
        let whole = NSRange(location: 0, length: text.utf16.count)
        #if os(macOS)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        #else
        guard let storage = layout.textStorage else { return }
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.addAttribute(.foregroundColor, value: UIColor.label, range: whole)
        #endif
        for span in ReaderMarkdownSyntax.spans(in: text) where span.range.length > 0 {
            let color: MarkdownSyntaxColor
            switch span.kind {
            case .heading: color = .systemBlue
            case .marker:
                #if os(macOS)
                color = .secondaryLabelColor
                #else
                color = .secondaryLabel
                #endif
            case .emphasis: color = .systemPurple
            case .code: color = .systemTeal
            case .link: color = .systemIndigo
            case .formula: color = .systemOrange
            }
            #if os(macOS)
            layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span.range)
            #else
            storage.addAttribute(.foregroundColor, value: color, range: span.range)
            #endif
        }
    }

    private func validSelection(in text: String, fallback: [NSRange]) -> [NSRange] {
        let ranges = selection?.wrappedValue ?? fallback
        let valid = ranges.filter { Range($0, in: text) != nil }
        return valid.isEmpty ? [NSRange(location: text.utf16.count, length: 0)] : valid
    }
}

#if os(macOS)
extension ReaderRawMarkdownEditor: NSViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ReaderRawMarkdownEditor
        var applyingUpdate = false
        var displayedSource: String

        init(_ parent: ReaderRawMarkdownEditor) {
            self.parent = parent
            displayedSource = parent.text
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            commit(editor)
        }

        func commit(_ editor: NSTextView) {
            guard !applyingUpdate, !editor.hasMarkedText(),
                  !displayedSource.utf8.elementsEqual(editor.string.utf8) else { return }
            guard displayedSource.utf8.elementsEqual(parent.text.utf8) else {
                applyingUpdate = true
                editor.string = parent.text
                displayedSource = parent.text
                parent.highlight(editor.layoutManager, text: displayedSource)
                applyingUpdate = false
                return
            }
            displayedSource = editor.string
            parent.text = displayedSource
            parent.highlight(editor.layoutManager, text: displayedSource)
            if let selection = parent.selection { selection.wrappedValue = editor.selectedRanges.map(\.rangeValue) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !applyingUpdate, !editor.hasMarkedText(),
                  let selection = parent.selection else { return }
            let ranges = editor.selectedRanges.map(\.rangeValue)
            if selection.wrappedValue != ranges { selection.wrappedValue = ranges }
        }
    }

    private final class TextView: NSTextView {
        weak var noteUndo: UndoManager?
        weak var sourceCoordinator: Coordinator?

        override func unmarkText() {
            super.unmarkText()
            sourceCoordinator?.commit(self)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if let noteUndo, event.charactersIgnoringModifiers == "z" || event.charactersIgnoringModifiers == "Z" {
                if modifiers == .command { noteUndo.undo(); return }
                if modifiers == [.command, .shift] { noteUndo.redo(); return }
            }
            super.keyDown(with: event)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let editor = TextView(frame: scroll.contentView.bounds, textContainer: container)
        scroll.hasVerticalScroller = true
        scroll.documentView = editor
        editor.autoresizingMask = [.width]
        editor.isVerticallyResizable = true
        editor.textContainerInset = NSSize(width: 0, height: 6)
        editor.sourceCoordinator = context.coordinator
        editor.noteUndo = undo
        editor.drawsBackground = false
        scroll.drawsBackground = false
        scroll.isHidden = !visible
        editor.isEditable = editable
        editor.isRichText = false
        editor.importsGraphics = false
        editor.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.allowsUndo = undo == nil
        editor.setAccessibilityIdentifier(identifier)
        editor.setAccessibilityLabel(accessibilityName)
        editor.string = text
        highlight(editor.layoutManager, text: text)
        editor.selectedRanges = validSelection(in: text, fallback: [editor.selectedRange()]).map(NSValue.init(range:))
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let editor = scroll.documentView as? TextView else { return }
        editor.noteUndo = undo
        if editor.isEditable != editable || scroll.isHidden == visible {
            Task { @MainActor [weak scroll, weak editor, weak coordinator] in
                guard let scroll, let editor, let parent = coordinator?.parent else { return }
                if !parent.editable, editor.window?.firstResponder === editor { editor.window?.makeFirstResponder(nil) }
                editor.isEditable = parent.editable
                scroll.isHidden = !parent.visible
            }
        }
        guard !editor.hasMarkedText() else { return }
        let ranges = validSelection(in: text, fallback: editor.selectedRanges.map(\.rangeValue)).map(NSValue.init(range:))
        coordinator.applyingUpdate = true
        defer { coordinator.applyingUpdate = false }
        if !editor.string.utf8.elementsEqual(text.utf8) {
            editor.string = text
            coordinator.displayedSource = text
            highlight(editor.layoutManager, text: text)
        }
        if editor.selectedRanges != ranges { editor.selectedRanges = ranges }
    }
}
#else
extension ReaderRawMarkdownEditor: UIViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ReaderRawMarkdownEditor
        var applyingUpdate = false
        var displayedSource: String

        init(_ parent: ReaderRawMarkdownEditor) {
            self.parent = parent
            displayedSource = parent.text
        }

        func textViewDidChange(_ editor: UITextView) { commit(editor) }

        func commit(_ editor: UITextView) {
            guard !applyingUpdate, editor.markedTextRange == nil,
                  !displayedSource.utf8.elementsEqual(editor.text.utf8) else { return }
            guard displayedSource.utf8.elementsEqual(parent.text.utf8) else {
                applyingUpdate = true
                editor.text = parent.text
                displayedSource = parent.text
                parent.highlight(editor.layoutManager, text: displayedSource)
                applyingUpdate = false
                return
            }
            displayedSource = editor.text
            parent.text = displayedSource
            applyingUpdate = true
            let range = editor.selectedRange
            parent.highlight(editor.layoutManager, text: displayedSource)
            if editor.selectedRange != range { editor.selectedRange = range }
            applyingUpdate = false
            textViewDidChangeSelection(editor)
        }

        func textViewDidChangeSelection(_ editor: UITextView) {
            guard !applyingUpdate, editor.markedTextRange == nil, let selection = parent.selection else { return }
            let ranges = [editor.selectedRange]
            if selection.wrappedValue != ranges { selection.wrappedValue = ranges }
        }
    }

    private final class TextView: UITextView {
        weak var noteUndo: UndoManager?
        weak var sourceCoordinator: Coordinator?

        override func unmarkText() {
            super.unmarkText()
            sourceCoordinator?.commit(self)
        }

        override var undoManager: UndoManager? { noteUndo == nil ? super.undoManager : nil }

        override var keyCommands: [UIKeyCommand]? {
            guard noteUndo != nil else { return super.keyCommands }
            return (super.keyCommands ?? []) + [
                UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoNote)),
                UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoNote))
            ]
        }

        @objc private func undoNote() { noteUndo?.undo() }
        @objc private func redoNote() { noteUndo?.redo() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let editor = TextView(usingTextLayoutManager: false)
        editor.sourceCoordinator = context.coordinator
        editor.noteUndo = undo
        editor.isEditable = editable
        editor.isHidden = !visible
        editor.isAccessibilityElement = visible
        editor.accessibilityElementsHidden = !visible
        editor.backgroundColor = .clear
        editor.font = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        editor.adjustsFontForContentSizeCategory = true
        editor.autocapitalizationType = .none
        editor.autocorrectionType = .no
        editor.spellCheckingType = .no
        editor.smartQuotesType = .no
        editor.smartDashesType = .no
        editor.smartInsertDeleteType = .no
        editor.accessibilityIdentifier = visible ? identifier : nil
        editor.accessibilityLabel = visible ? accessibilityName : nil
        editor.text = text
        highlight(editor.layoutManager, text: text)
        editor.selectedRange = validSelection(in: text, fallback: [editor.selectedRange])[0]
        editor.delegate = context.coordinator
        return editor
    }

    func updateUIView(_ editor: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let editor = editor as? TextView else { return }
        editor.noteUndo = undo
        if editor.isEditable != editable || editor.isHidden == visible {
            // The responder handoff can query the SwiftUI graph. Finish its update first.
            Task { @MainActor [weak editor, weak coordinator] in
                guard let editor, let parent = coordinator?.parent else { return }
                if !parent.editable, editor.isFirstResponder { editor.resignFirstResponder() }
                editor.isEditable = parent.editable
                editor.isHidden = !parent.visible
                editor.isAccessibilityElement = parent.visible
                editor.accessibilityElementsHidden = !parent.visible
                editor.accessibilityIdentifier = parent.visible ? parent.identifier : nil
                editor.accessibilityLabel = parent.visible ? parent.accessibilityName : nil
            }
        }
        guard editor.markedTextRange == nil else { return }
        let range = validSelection(in: text, fallback: [editor.selectedRange])[0]
        coordinator.applyingUpdate = true
        defer { coordinator.applyingUpdate = false }
        if !editor.text.utf8.elementsEqual(text.utf8) {
            editor.text = text
            coordinator.displayedSource = text
            highlight(editor.layoutManager, text: text)
        }
        if editor.selectedRange != range { editor.selectedRange = range }
    }
}
#endif
