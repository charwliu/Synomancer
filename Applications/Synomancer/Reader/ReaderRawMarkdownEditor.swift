import SwiftUI
#if os(macOS)
import AppKit
private typealias MarkdownSyntaxColor = NSColor
private typealias MarkdownNativeTextView = NSTextView
#else
import UIKit
private typealias MarkdownSyntaxColor = UIColor
private typealias MarkdownNativeTextView = UITextView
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
    var highlightsMarkdown = false
    var viewport: ReaderNoteViewport? = nil
    var viewportRestoration: ReaderNoteViewport.Restoration? = nil
    var focusChanged: ((Bool) -> Void)? = nil
    var commitEdit: ((String, String, [NSRange]) -> Void)? = nil

    private var usesHighlighting: Bool { selection != nil || highlightsMarkdown }

    nonisolated static func backwardCRLFRange(in text: NSString, at selection: NSRange) -> NSRange? {
        let caret = selection.location
        guard selection.length == 0, caret > 0, caret <= text.length else { return nil }
        if caret >= 2, text.character(at: caret - 2) == 13, text.character(at: caret - 1) == 10 {
            return NSRange(location: caret - 2, length: 2)
        }
        if caret < text.length, text.character(at: caret - 1) == 13, text.character(at: caret) == 10 {
            return NSRange(location: caret - 1, length: 2)
        }
        return nil
    }

    private func publishEdit(_ value: String, replacing previous: String, selection ranges: [NSRange]) {
        if let commitEdit {
            commitEdit(value, previous, ranges)
        } else {
            text = value
            selection?.wrappedValue = ranges
        }
    }

    private func validSelection(in text: String, fallback: [NSRange]) -> [NSRange] {
        let ranges = selection?.wrappedValue ?? fallback
        let valid = ranges.filter { Range($0, in: text) != nil }
        return valid.isEmpty ? [NSRange(location: text.utf16.count, length: 0)] : valid
    }

    @MainActor
    fileprivate final class Highlighting {
        private var pending: Task<Void, Never>?

        func update(_ editor: MarkdownNativeTextView, text: String, enabled: Bool) {
            pending?.cancel()
            let layout: NSLayoutManager? = editor.layoutManager
            guard enabled, let layout else { return }
            let styles = MarkdownSyntax.spans(in: text).compactMap { span in
                Self.markdownColor(span.kind).map { (span.range, $0) }
            }
            Self.apply(styles, layout: layout, resetLength: text.utf16.count)
            pending = Task { [weak editor, weak layout] in
                let colors = await ReaderCodeHighlighter.shared.colors(inMarkdown: text)
                guard !Task.isCancelled, let editor, let layout,
                      layout.textStorage?.string.utf8.elementsEqual(text.utf8) == true else { return }
                #if os(macOS)
                guard !editor.hasMarkedText() else { return }
                let base = MarkdownSyntaxColor.labelColor
                #else
                guard editor.markedTextRange == nil else { return }
                let base = MarkdownSyntaxColor.label
                let selection = editor.selectedRange
                #endif
                let code = colors.codeRanges.map { (NSRange($0), base) }
                let tokens = colors.tokens.map { (NSRange($0.range), $0.kind.foreground) }
                Self.apply(code + tokens, layout: layout)
                #if !os(macOS)
                if editor.selectedRange != selection { editor.selectedRange = selection }
                #endif
            }
        }

        private static func markdownColor(_ kind: MarkdownSyntax.Kind) -> MarkdownSyntaxColor? {
            switch kind {
            case .heading: .systemBlue
            case .marker: CodeToken.Kind.comment.foreground
            case .emphasis: .systemPurple
            case .code: .systemTeal
            case .fencedCode: nil
            case .link: .systemIndigo
            case .formula: .systemOrange
            }
        }

        private static func apply(_ styles: [(NSRange, MarkdownSyntaxColor)], layout: NSLayoutManager,
                                  resetLength: Int? = nil) {
            #if os(macOS)
            if let resetLength {
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(0..<resetLength))
            }
            for (range, color) in styles where range.length > 0 {
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
            }
            #else
            guard let storage = layout.textStorage else { return }
            storage.beginEditing()
            defer { storage.endEditing() }
            if let resetLength {
                storage.addAttribute(.foregroundColor, value: UIColor.label, range: NSRange(0..<resetLength))
            }
            for (range, color) in styles where range.length > 0 {
                storage.addAttribute(.foregroundColor, value: color, range: range)
            }
            #endif
        }
    }
}

#if os(macOS)
extension ReaderRawMarkdownEditor: NSViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ReaderRawMarkdownEditor
        var applyingUpdate = false
        var displayedSource: String
        fileprivate let highlighting = Highlighting()

        init(_ parent: ReaderRawMarkdownEditor) {
            self.parent = parent
            displayedSource = parent.text
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            commit(editor)
        }

        func textDidBeginEditing(_ notification: Notification) { parent.focusChanged?(true) }

        func textDidEndEditing(_ notification: Notification) { parent.focusChanged?(false) }

        func commit(_ editor: NSTextView) {
            guard !applyingUpdate, !editor.hasMarkedText(),
                  !displayedSource.utf8.elementsEqual(editor.string.utf8) else { return }
            guard displayedSource.utf8.elementsEqual(parent.text.utf8) else {
                applyingUpdate = true
                editor.string = parent.text
                displayedSource = parent.text
                highlighting.update(editor, text: displayedSource, enabled: parent.usesHighlighting)
                applyingUpdate = false
                return
            }
            let previous = displayedSource
            displayedSource = editor.string
            parent.publishEdit(displayedSource, replacing: previous, selection: editor.selectedRanges.map(\.rangeValue))
            highlighting.update(editor, text: displayedSource, enabled: parent.usesHighlighting)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, parent.visible, !applyingUpdate, !editor.hasMarkedText(),
                  displayedSource.utf8.elementsEqual(editor.string.utf8),
                  let selection = parent.selection else { return }
            let ranges = editor.selectedRanges.map(\.rangeValue)
            if selection.wrappedValue != ranges { selection.wrappedValue = ranges }
        }
    }

    final class TextView: NSTextView {
        weak var noteUndo: UndoManager?
        weak var sourceCoordinator: Coordinator?

        override func layout() {
            super.layout()
            sourceCoordinator?.parent.viewport?.layoutChanged()
        }

        override func unmarkText() {
            super.unmarkText()
            sourceCoordinator?.commit(self)
        }

        override func deleteBackward(_ sender: Any?) {
            guard isEditable, !hasMarkedText(), selectedRanges.count == 1,
                  let range = ReaderRawMarkdownEditor.backwardCRLFRange(in: string as NSString, at: selectedRange()) else {
                super.deleteBackward(sender)
                return
            }
            insertText("", replacementRange: range)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if let noteUndo, event.charactersIgnoringModifiers == "z" || event.charactersIgnoringModifiers == "Z" {
                if modifiers == .command { noteUndo.undo(); return }
                if modifiers == [.command, .shift] { noteUndo.redo(); return }
            }
            super.keyDown(with: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
            else { return super.performKeyEquivalent(with: event) }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c" where selectedRanges.contains(where: { $0.rangeValue.length > 0 }):
                copy(nil)
                return true
            case "v" where isEditable:
                paste(nil)
                return true
            default:
                return super.performKeyEquivalent(with: event)
            }
        }

        override func paste(_ sender: Any?) {
            guard isEditable else { return }
            pasteAsPlainText(sender)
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
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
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
        context.coordinator.highlighting.update(editor, text: text, enabled: usesHighlighting)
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
                if parent.visible { parent.viewport?.layoutChanged() }
            }
        }
        guard !editor.hasMarkedText() else { return }
        let ranges = validSelection(in: text, fallback: editor.selectedRanges.map(\.rangeValue)).map(NSValue.init(range:))
        coordinator.applyingUpdate = true
        defer { coordinator.applyingUpdate = false }
        if !editor.string.utf8.elementsEqual(text.utf8) {
            editor.string = text
            coordinator.displayedSource = text
            context.coordinator.highlighting.update(editor, text: text, enabled: usesHighlighting)
        }
        if editor.selectedRanges != ranges { editor.selectedRanges = ranges }
        if let viewport {
            viewport.capture = { [weak editor] in
                guard let editor, let anchor = editor.captureNoteViewport() else { return nil }
                return (Data(editor.string.utf8), anchor)
            }
            viewport.commitMarkedText = { [weak editor] in
                if let editor, editor.hasMarkedText() { editor.unmarkText() }
            }
            viewport.restore(viewportRestoration, source: Data(text.utf8)) { [weak editor] anchor in
                editor?.restoreNoteViewport(anchor) ?? false
            }
        }
    }
}
#else
extension ReaderRawMarkdownEditor: UIViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ReaderRawMarkdownEditor
        var applyingUpdate = false
        var displayedSource: String
        fileprivate let highlighting = Highlighting()

        init(_ parent: ReaderRawMarkdownEditor) {
            self.parent = parent
            displayedSource = parent.text
        }

        func textViewDidChange(_ editor: UITextView) { commit(editor) }

        func textViewDidBeginEditing(_ editor: UITextView) { parent.focusChanged?(true) }

        func textViewDidEndEditing(_ editor: UITextView) { parent.focusChanged?(false) }

        func commit(_ editor: UITextView) {
            guard !applyingUpdate, editor.markedTextRange == nil,
                  !displayedSource.utf8.elementsEqual(editor.text.utf8) else { return }
            guard displayedSource.utf8.elementsEqual(parent.text.utf8) else {
                applyingUpdate = true
                editor.text = parent.text
                displayedSource = parent.text
                highlighting.update(editor, text: displayedSource, enabled: parent.usesHighlighting)
                applyingUpdate = false
                return
            }
            let previous = displayedSource
            displayedSource = editor.text
            let range = editor.selectedRange
            parent.publishEdit(displayedSource, replacing: previous, selection: [range])
            applyingUpdate = true
            highlighting.update(editor, text: displayedSource, enabled: parent.usesHighlighting)
            if editor.selectedRange != range { editor.selectedRange = range }
            applyingUpdate = false
        }

        func textViewDidChangeSelection(_ editor: UITextView) {
            guard parent.visible, !applyingUpdate, editor.markedTextRange == nil,
                  (editor as? TextView)?.expandingDeletionSelection != true,
                  displayedSource.utf8.elementsEqual(editor.text.utf8), let selection = parent.selection else { return }
            let ranges = [editor.selectedRange]
            if selection.wrappedValue != ranges { selection.wrappedValue = ranges }
        }
    }

    private final class TextView: UITextView {
        weak var noteUndo: UndoManager?
        weak var sourceCoordinator: Coordinator?
        private(set) var expandingDeletionSelection = false

        override func layoutSubviews() {
            super.layoutSubviews()
            sourceCoordinator?.parent.viewport?.layoutChanged()
        }

        override func unmarkText() {
            super.unmarkText()
            sourceCoordinator?.commit(self)
        }

        override func deleteBackward() {
            if isEditable, markedTextRange == nil,
               let range = ReaderRawMarkdownEditor.backwardCRLFRange(in: text as NSString, at: selectedRange) {
                expandingDeletionSelection = true
                selectedRange = range
                expandingDeletionSelection = false
            }
            super.deleteBackward()
        }

        override var undoManager: UndoManager? { noteUndo == nil ? super.undoManager : nil }

        override var keyCommands: [UIKeyCommand]? {
            var commands = super.keyCommands ?? []
            if noteUndo != nil {
                commands += [
                    UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoNote)),
                    UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoNote))
                ]
            }
            let copy = UIKeyCommand(input: "c", modifierFlags: .command, action: #selector(copy(_:)))
            copy.wantsPriorityOverSystemBehavior = true
            commands.append(copy)
            if isEditable {
                let paste = UIKeyCommand(input: "v", modifierFlags: .command, action: #selector(paste(_:)))
                paste.wantsPriorityOverSystemBehavior = true
                commands.append(paste)
            }
            return commands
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
        editor.allowsEditingTextAttributes = false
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
        context.coordinator.highlighting.update(editor, text: text, enabled: usesHighlighting)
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
                if parent.visible { parent.viewport?.layoutChanged() }
            }
        }
        guard editor.markedTextRange == nil else { return }
        let range = validSelection(in: text, fallback: [editor.selectedRange])[0]
        coordinator.applyingUpdate = true
        defer { coordinator.applyingUpdate = false }
        if !editor.text.utf8.elementsEqual(text.utf8) {
            editor.text = text
            coordinator.displayedSource = text
            context.coordinator.highlighting.update(editor, text: text, enabled: usesHighlighting)
        }
        if editor.selectedRange != range { editor.selectedRange = range }
        if let viewport {
            viewport.capture = { [weak editor] in
                guard let editor, let anchor = editor.captureNoteViewport() else { return nil }
                return (Data(editor.text.utf8), anchor)
            }
            viewport.commitMarkedText = { [weak editor] in
                if let editor, editor.markedTextRange != nil { editor.unmarkText() }
            }
            viewport.restore(viewportRestoration, source: Data(text.utf8)) { [weak editor] anchor in
                editor?.restoreNoteViewport(anchor) ?? false
            }
        }
    }
}
#endif
