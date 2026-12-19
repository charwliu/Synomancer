import SwiftUI
#if os(macOS)
import AppKit
private typealias StickyFont = NSFont
private typealias StickyColor = NSColor
private typealias StickyTextView = NSTextView
#else
import UIKit
private typealias StickyFont = UIFont
private typealias StickyColor = UIColor
private typealias StickyTextView = UITextView
#endif

/// Keep the note's portable source separate from the text being composed by the input method.
@MainActor
final class ReaderStickyTextController: NSObject {
    fileprivate weak var view: StickyTextView?
    fileprivate var source = ""
    fileprivate var publish: (String) -> Void = { _ in }
    fileprivate var focusChanged: (Bool) -> Void = { _ in }
    private var applying = false
    private var previousText = ""

    private static let strong = try! NSRegularExpression(pattern: #"\*\*([^\r\n]+?)\*\*"#)
    private static let bullets = try! NSRegularExpression(pattern: #"(?m)^([ \t]*)[-+*](?=[ \t])"#)
    private static let attributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        return [.font: StickyFont.systemFont(ofSize: 14), .foregroundColor: StickyColor.black.withAlphaComponent(0.86),
                .paragraphStyle: paragraph]
    }()

    static func display(_ source: String) -> NSAttributedString {
        let visible = bullets.stringByReplacingMatches(in: source, range: NSRange(source.startIndex..., in: source),
                                                       withTemplate: "$1•")
        let result = NSMutableAttributedString(string: visible, attributes: attributes)
        for match in strong.matches(in: visible, range: NSRange(location: 0, length: result.length)).reversed() {
            let inner = match.range(at: 1)
            result.deleteCharacters(in: NSRange(location: NSMaxRange(inner), length: 2))
            result.addAttribute(.font, value: StickyFont.boldSystemFont(ofSize: 14), range: inner)
            result.deleteCharacters(in: NSRange(location: match.range.location, length: 2))
        }
        return result
    }

    private static func isBold(_ font: Any?) -> Bool {
        guard let font = font as? StickyFont else { return false }
        #if os(macOS)
        return font.fontDescriptor.symbolicTraits.contains(.bold)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.traitBold)
        #endif
    }

    static func encode(_ text: NSAttributedString) -> String {
        let plain = text.string as NSString
        var bold = IndexSet()
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { font, range, _ in
            if isBold(font) { bold.insert(integersIn: range.location..<NSMaxRange(range)) }
        }
        let result = NSMutableString(string: text.string)
        // Each line must round-trip on its own, including when a selection spans a newline.
        for range in bold.rangeView.reversed() {
            let run = plain.substring(with: NSRange(range))
            let marked = run.replacingOccurrences(of: #"[^\r\n]+"#, with: "**$0**", options: .regularExpression)
            result.replaceCharacters(in: NSRange(range), with: marked)
        }
        return result as String
    }

    private var storage: NSTextStorage? { view?.textStorage }
    private var composing: Bool {
        #if os(macOS)
        view?.hasMarkedText() == true
        #else
        view?.markedTextRange != nil
        #endif
    }

    private var selected: NSRange {
        get {
            #if os(macOS)
            view?.selectedRange() ?? NSRange()
            #else
            view?.selectedRange ?? NSRange()
            #endif
        }
        set {
            #if os(macOS)
            view?.setSelectedRange(newValue)
            #else
            view?.selectedRange = newValue
            #endif
        }
    }

    func focus() {
        guard let view else { return }
        #if os(macOS)
        view.window?.makeFirstResponder(view)
        #else
        view.becomeFirstResponder()
        #endif
    }

    fileprivate func update(_ editor: ReaderStickyTextEditor, initial: Bool = false) {
        let binding = editor.$text
        publish = { binding.wrappedValue = $0 }
        focusChanged = editor.focusChanged
        let value = editor.text
        guard !composing, !applying, let storage, initial || value != source else { return }
        applying = true
        defer { applying = false }
        let previous = selected
        source = value
        storage.setAttributedString(Self.display(value))
        previousText = storage.string
        selected = NSRange(location: initial ? storage.length : min(previous.location, storage.length), length: 0)
        if storage.length == 0 { view?.typingAttributes = Self.attributes }
    }

    fileprivate func commit() {
        guard !composing, !applying, let storage else { return }
        if previousText != storage.string {
            applying = true
            if let range = ReaderMarkdownFormatting.renumberStickyList(storage, previous: previousText, selection: selected) {
                selected = range
            }
            previousText = storage.string
            applying = false
        }
        let value = Self.encode(storage)
        guard value != source else { return }
        source = value
        publish(value)
    }

    fileprivate func handleListReturn() -> Bool {
        guard !composing, let view, let storage,
              let edit = ReaderMarkdownFormatting.stickyReturn(in: storage.string, selection: selected) else { return false }
        #if os(macOS)
        view.insertText(NSAttributedString(string: edit.replacement, attributes: Self.attributes),
                        replacementRange: edit.range)
        #else
        view.selectedRange = edit.range
        view.typingAttributes = Self.attributes
        if edit.replacement.isEmpty {
            view.deleteBackward()
        } else {
            view.insertText(edit.replacement)
        }
        #endif
        return true
    }

    func format(_ style: ReaderMarkdownFormatting) {
        guard !composing, let view, let storage else { return }
        focus()
        let range = selected
        guard Range(range, in: storage.string) != nil else { return }
        if style == .bold && range.length == 0 {
            var attributes = view.typingAttributes
            attributes[.font] = Self.isBold(attributes[.font]) ? StickyFont.systemFont(ofSize: 14) : StickyFont.boldSystemFont(ofSize: 14)
            view.typingAttributes = attributes
            return
        }
        let updated = NSMutableAttributedString(attributedString: storage)
        let next: NSRange
        if style == .bold {
            var allBold = true
            storage.enumerateAttribute(.font, in: range) { font, _, _ in
                if !Self.isBold(font) { allBold = false }
            }
            let font = allBold ? StickyFont.systemFont(ofSize: 14) : StickyFont.boldSystemFont(ofSize: 14)
            updated.addAttribute(.font, value: font, range: range)
            next = range
        } else {
            guard let result = style.applyList(to: updated, selection: range, attributes: Self.attributes) else { return }
            next = result
        }
        applying = true
        #if os(macOS)
        guard view.shouldChangeText(in: NSRange(location: 0, length: storage.length), replacementString: updated.string)
        else { applying = false; return }
        #endif
        storage.setAttributedString(updated)
        selected = next
        #if os(macOS)
        view.didChangeText()
        #endif
        applying = false
        commit()
    }
}

struct ReaderStickyTextEditor {
    @Binding var text: String
    let controller: ReaderStickyTextController
    let focusChanged: (Bool) -> Void

    func makeCoordinator() -> ReaderStickyTextController { controller }
}

#if os(macOS)
extension ReaderStickyTextController: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) { commit() }
    func textDidBeginEditing(_ notification: Notification) {
        focusChanged(true)
        // AppKit can undo the original edit without sending textDidChange for the updated suffix.
        guard let manager = view?.undoManager else { return }
        for name in [Notification.Name.NSUndoManagerDidUndoChange, Notification.Name.NSUndoManagerDidRedoChange] {
            NotificationCenter.default.removeObserver(self, name: name, object: manager)
            NotificationCenter.default.addObserver(self, selector: #selector(historyChanged(_:)), name: name, object: manager)
        }
    }

    @objc private func historyChanged(_ notification: Notification) { commit() }

    func textDidEndEditing(_ notification: Notification) { commit(); focusChanged(false) }
}

extension ReaderStickyTextEditor: NSViewRepresentable {
    private final class Editor: NSTextView {
        override func insertNewline(_ sender: Any?) {
            if (delegate as? ReaderStickyTextController)?.handleListReturn() == true { return }
            super.insertNewline(sender)
        }

        override func unmarkText() {
            super.unmarkText()
            (delegate as? ReaderStickyTextController)?.commit()
        }

        override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = Editor(frame: scroll.contentView.bounds)
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize.height = CGFloat.greatestFiniteMagnitude
        view.drawsBackground = false
        view.isRichText = true
        view.importsGraphics = false
        view.allowsUndo = true
        view.insertionPointColor = .black
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.setAccessibilityLabel("即时贴")
        scroll.documentView = view
        controller.view = view
        controller.update(self, initial: true)
        view.delegate = controller
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { controller.update(self) }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ReaderStickyTextController) {
        coordinator.publish = { _ in }
        coordinator.focusChanged = { _ in }
    }
}
#else
extension ReaderStickyTextController: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) { commit() }
    func textViewDidBeginEditing(_ textView: UITextView) { focusChanged(true) }
    func textViewDidEndEditing(_ textView: UITextView) { commit(); focusChanged(false) }
}

extension ReaderStickyTextEditor: UIViewRepresentable {
    private final class Editor: UITextView {
        override func insertText(_ text: String) {
            if text == "\n", (delegate as? ReaderStickyTextController)?.handleListReturn() == true { return }
            super.insertText(text)
        }

        override func unmarkText() {
            super.unmarkText()
            (delegate as? ReaderStickyTextController)?.commit()
        }
    }

    func makeUIView(context: Context) -> UITextView {
        let view = Editor()
        view.backgroundColor = .clear
        view.tintColor = .black
        view.accessibilityLabel = "即时贴"
        controller.view = view
        controller.update(self, initial: true)
        view.delegate = controller
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) { controller.update(self) }

    static func dismantleUIView(_ view: UITextView, coordinator: ReaderStickyTextController) {
        coordinator.publish = { _ in }
        coordinator.focusChanged = { _ in }
    }
}
#endif
