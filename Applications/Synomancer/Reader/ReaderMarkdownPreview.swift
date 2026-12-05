import CoreText
import ImageIO
import SwiftUI
import Translation
#if os(macOS)
import AppKit
private typealias PreviewFont = NSFont
private typealias PreviewColor = NSColor
#else
import UIKit
private typealias PreviewFont = UIFont
private typealias PreviewColor = UIColor
#endif

struct ReaderMarkdownPreview: View {
    let markdown: String
    let speechID: UUID
    var sourceFocus: NSRange? = nil
    var noteImages: [UUID: URL] = [:]
    var toggleTask: ((ReaderMarkdownDocument.TaskMarker, String) -> Void)? = nil
    var editBlock: ((ReaderMarkdownDocument.EditableBlock, String) -> Void)? = nil

    @ObservedObject private var speech = SpeechSynthesizer.shared
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @Environment(\.colorScheme) private var colorScheme
    @State private var document = ReaderMarkdownDocument("")
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var viewport = ReaderMarkdownViewport()
    @State private var translationText = ""
    @State private var showingTranslation = false
    @State private var speechError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Translate Selection", systemImage: "translate") { translate(selection) }
                    .disabled(document.validRange(selection) == nil)
                readingMenu
                if let editBlock {
                    Button("Edit Block Source", systemImage: "chevron.left.forwardslash.chevron.right") {
                        if let block = document.editableBlock(at: selection.location) { editBlock(block, document.source) }
                    }
                    .disabled(document.editableBlock(at: selection.location) == nil)
                }
            }
            .buttonStyle(.borderless)
            GeometryReader { size in
                ReaderMarkdownTextView(document: document, bodySize: bodySize, width: size.size.width,
                                       colorScheme: colorScheme, viewport: viewport,
                                       selectionChanged: { selection = $0 },
                                       perform: { [displayedSource = document.source] command in
                    guard displayedSource.utf8.elementsEqual(document.source.utf8) else { return }
                    perform(command)
                }, focus: sourceFocus.flatMap { document.visibleRange(overlapping: $0) }, noteImages: noteImages,
                                       toggleTask: toggleTask, editBlockAt: editBlock == nil ? nil : { offset in
                    guard let block = document.editableBlock(at: offset), let editBlock else { return false }
                    editBlock(block, document.source)
                    return true
                })
            }
        }
        .onChange(of: Data(markdown.utf8), initial: true) { _, _ in
            document = ReaderMarkdownDocument(markdown, inlineNoteImages: true)
            selection = NSRange(location: 0, length: 0)
            showingTranslation = false
            translationText = ""
        }
        .translationPresentation(isPresented: $showingTranslation, text: translationText, attachmentAnchor: .point(.top))
        .onChange(of: showingTranslation) { _, visible in if !visible { translationText = "" } }
        .alert("Read Aloud", isPresented: Binding(get: { speechError != nil }, set: { if !$0 { speechError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(speechError ?? "") }
    }

    private var readingMenu: some View {
        let reading = speech.isReading(for: speechID)
        return Menu("Read Aloud", systemImage: reading ? "speaker.wave.2.fill" : "speaker.wave.2") {
            Button("Read from Here") { read(from: document.validRange(selection)?.lowerBound ?? viewport.firstVisible?() ?? 0) }
            Button("Read Selection") { readSelection(selection) }
                .disabled(document.validRange(selection) == nil)
            if reading {
                Divider()
                if speech.isReaderPaused {
                    Button("Resume") { speech.continueReading(for: speechID) }
                } else {
                    Button("Pause") { speech.pauseReading(for: speechID) }
                }
                Button("Stop Reading") { speech.stopReading(for: speechID) }
            }
        }
    }

    private func perform(_ command: ReaderMarkdownCommand) {
        switch command {
        case .translate(let range): translate(range)
        case .readSelection(let range): readSelection(range)
        case .readFromHere(let offset): read(from: offset)
        }
    }

    private func translate(_ range: NSRange) {
        let value = document.translation(in: range)
        guard !value.isEmpty else { return }
        translationText = value
        showingTranslation = true
    }

    private func readSelection(_ range: NSRange) {
        guard let range = document.validRange(range) else { return }
        read(from: range.lowerBound, to: range.upperBound)
    }

    private func read(from start: Int, to end: Int? = nil) {
        let empty = String(localized: "There is no readable text at this position.")
        do {
            try speech.read(document.narration(from: document.characterStart(at: start) ?? start, to: end), for: speechID, onEmpty: {
                speechError = empty
            }, onInterrupted: {
                speechError = String(localized: "Reading was interrupted. Choose a position and start reading again.")
            })
        } catch { speechError = error.localizedDescription }
    }
}

struct ReaderCitedNoteView: View {
    let passage: ReaderCitedNote
    @Environment(\.dismiss) private var dismiss
    @State private var speechID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text(passage.revision.title).font(.headline)
                    Text("Version \(passage.revision.id.uuidString.prefix(8)) · Read Only")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            if let span = passage.sourceRange {
                let markdown = passage.revision.markdown
                if ReaderMarkdownDocument(markdown).visibleRange(overlapping: span) != nil {
                    ReaderMarkdownPreview(markdown: markdown, speechID: speechID, sourceFocus: span)
                        .padding(16)
                } else {
                    ScrollView {
                        Text((markdown as NSString).substring(with: span))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 760, minHeight: 420, idealHeight: 680)
        #endif
        .onDisappear { SpeechSynthesizer.shared.stopReading(for: speechID) }
    }
}

/// The surrounding conversation owns scrolling. A completed answer uses the
/// same selectable text and equation attachments as the note preview.
struct ReaderMarkdownAnswerView: View {
    let document: ReaderMarkdownDocument

    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @Environment(\.colorScheme) private var colorScheme
    @State private var width: CGFloat = 320

    var body: some View {
        ReaderMarkdownTextView(document: document, bodySize: bodySize, width: width,
                               colorScheme: colorScheme, viewport: nil, selectionChanged: nil, perform: nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width.rounded(.down) }) { width in
                if width > 0 { self.width = width }
            }
    }
}

private enum ReaderMarkdownCommand {
    case translate(NSRange), readSelection(NSRange), readFromHere(Int)
}

@MainActor
private final class ReaderMarkdownViewport {
    var firstVisible: (() -> Int?)?
}

@MainActor
private struct ReaderMarkdownTextView {
    let document: ReaderMarkdownDocument
    let bodySize: CGFloat
    let width: CGFloat
    let colorScheme: ColorScheme
    let viewport: ReaderMarkdownViewport?
    let selectionChanged: ((NSRange) -> Void)?
    let perform: ((ReaderMarkdownCommand) -> Void)?
    var focus: NSRange? = nil
    var noteImages: [UUID: URL] = [:]
    var toggleTask: ((ReaderMarkdownDocument.TaskMarker, String) -> Void)? = nil
    var editBlockAt: ((Int) -> Bool)? = nil

    private static let taskTag = "synomancer-note-task"

    private func task(at offset: Int) -> ReaderMarkdownDocument.TaskMarker? {
        document.blocks.first { $0.task?.displayOffset == offset }?.task
    }

    private func renderedText() -> NSAttributedString {
        let result = NSMutableAttributedString(string: document.text)
        #if os(macOS)
        let foreground = PreviewColor.labelColor
        #else
        let foreground = PreviewColor.label
        #endif
        for block in document.blocks {
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 7
            if block.quoted { paragraph.headIndent = 16; paragraph.firstLineHeadIndent = 16 }
            let size: CGFloat
            let weight: PreviewFont.Weight
            let code: Bool
            switch block.kind {
            case .header(let level):
                size = bodySize * (level == 1 ? 1.55 : level == 2 ? 1.3 : 1.15)
                weight = .semibold
                code = false
                paragraph.paragraphSpacingBefore = 6
            case .codeBlock:
                size = bodySize * 0.9
                weight = .regular
                code = true
            default:
                size = bodySize
                weight = block.kind == .tableHeaderRow ? .semibold : .regular
                code = false
            }
            result.addAttributes([.font: font(size: size, weight: weight, code: code, italic: false),
                                  .foregroundColor: foreground,
                                  .paragraphStyle: paragraph], range: NSRange(block.displayRange))
            if let task = block.task, toggleTask != nil {
                let range = NSRange(location: task.displayOffset, length: 1)
                #if os(macOS)
                result.addAttribute(.link, value: URL(string: "\(Self.taskTag):toggle")!, range: range)
                #else
                result.addAttribute(.textItemTag, value: Self.taskTag, range: range)
                result.addAttribute(.foregroundColor, value: UIColor.tintColor, range: range)
                #endif
            }
            for run in block.runs {
                let range = NSRange(run.range)
                let emphatic = run.style.contains(.emphasized)
                let strong: PreviewFont.Weight = run.style.contains(.stronglyEmphasized) ? .semibold : weight
                result.addAttribute(.font, value: font(size: size, weight: strong, code: code || run.style.contains(.code),
                                                       italic: emphatic), range: range)
                if run.style.contains(.strikethrough) {
                    result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
                }
                if let link = run.link, ReaderExternalLink.isWebURL(link) {
                    result.addAttribute(.link, value: link, range: range)
                }
                if let image = run.noteImage {
                    result.addAttribute(.attachment, value: noteImageAttachment(image), range: range)
                }
                if let formula = run.formula, let expression = formula.expression {
                    let native = font(size: size, weight: strong, code: false, italic: false)
                    result.addAttribute(.attachment, value: mathAttachment(expression, font: native, display: formula.display), range: range)
                    if formula.display {
                        let display = paragraph.mutableCopy() as! NSMutableParagraphStyle
                        display.alignment = .center
                        result.addAttribute(.paragraphStyle, value: display, range: range)
                    }
                }
            }
        }
        if let focus {
            result.addAttribute(.backgroundColor, value: PreviewColor.systemYellow.withAlphaComponent(0.34), range: focus)
        }
        return result
    }

    private func noteImageAttachment(_ reference: ReaderNoteAttachmentReference) -> NSTextAttachment {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1_200] as CFDictionary
        let thumbnail = noteImages[reference.id].flatMap { url -> CGImage? in
            guard url.lastPathComponent == reference.filename, let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        }
        let attachment = NSTextAttachment()
        if let thumbnail {
            let w = CGFloat(thumbnail.width)
            let h = CGFloat(thumbnail.height)
            let scale = min(1, max(1, width - 40) / w, 470 / h)
            let size = CGSize(width: w * scale, height: h * scale)
            attachment.bounds = CGRect(origin: .zero, size: size)
            #if os(macOS)
            attachment.image = NSImage(cgImage: thumbnail, size: size)
            #else
            attachment.image = UIImage(cgImage: thumbnail)
            #endif
        } else {
            attachment.bounds = CGRect(x: 0, y: -2, width: bodySize, height: bodySize)
            #if os(macOS)
            attachment.image = NSImage(systemSymbolName: "photo", accessibilityDescription: reference.filename)
            #else
            attachment.image = UIImage(systemName: "photo")
            #endif
        }
        return attachment
    }

    private func mathAttachment(_ expression: ReaderEPUBMathExpression, font: PreviewFont, display: Bool) -> NSTextAttachment {
        let textFont = CTFontCreateWithName(font.fontName as CFString, font.pointSize, nil)
        let color = colorScheme == .dark ? PreviewColor.white : PreviewColor.black
        let layout = ReaderEPUBMathLayout(expression, font: textFont, color: color.cgColor, display: display)
        let height = layout.ascent + layout.descent
        let scale = min(1, max(1, width - 38) / layout.width, 480 / height)
        let size = CGSize(width: ceil(layout.width * scale), height: ceil(height * scale))
        let baseline = CGPoint(x: 0, y: size.height - layout.descent * scale)
        let attachment = NSTextAttachment()
        attachment.bounds = CGRect(x: 0, y: -layout.descent * scale, width: size.width, height: size.height)
        #if os(macOS)
        attachment.image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            layout.draw(in: context, baseline: baseline, scale: scale)
            return true
        }
        #else
        attachment.image = UIGraphicsImageRenderer(size: size).image { context in
            layout.draw(in: context.cgContext, baseline: baseline, scale: scale)
        }
        #endif
        return attachment
    }

    private func needsRerender(from previous: ReaderMarkdownTextView?) -> Bool {
        guard let previous else { return true }
        return focus != previous.focus || (toggleTask == nil) != (previous.toggleTask == nil)
            || noteImages != previous.noteImages || bodySize != previous.bodySize || ((document.hasRenderedMath || !noteImages.isEmpty)
            && (width.rounded(.down) != previous.width.rounded(.down) || colorScheme != previous.colorScheme))
    }

    private func font(size: CGFloat, weight: PreviewFont.Weight, code: Bool, italic: Bool) -> PreviewFont {
        let native = code ? PreviewFont.monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        guard italic else { return native }
        #if os(macOS)
        return NSFontManager.shared.convert(native, toHaveTrait: .italicFontMask)
        #else
        let descriptor = native.fontDescriptor
        return PreviewFont(descriptor: descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) ?? descriptor,
                           size: size)
        #endif
    }
}

#if os(macOS)
extension ReaderMarkdownTextView: NSViewRepresentable {
    final class Coordinator: NSObject, NSTextViewDelegate {
        var settings: ReaderMarkdownTextView?
        var source: Data?
        var sizingContainer: NSTextContainer?

        func textViewDidChangeSelection(_ notification: Notification) {
            if let view = notification.object as? NSTextView { settings?.selectionChanged?(view.selectedRange()) }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == ReaderMarkdownTextView.taskTag else { return false }
            if let settings, let task = settings.task(at: charIndex) {
                settings.toggleTask?(task, settings.document.source)
            }
            return true
        }
    }

    final class TextView: NSTextView {
        var perform: ((ReaderMarkdownCommand) -> Void)?
        var copyFormula: ((NSRange) -> String?)?
        var chineseWord: ((Int) -> NSRange?)?
        var editBlockAt: ((Int) -> Bool)?
        private var doubleClickCharacter: Int?

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            if event.clickCount == 2, let offset = character(at: point), editBlockAt?(offset) == true { return }
            doubleClickCharacter = event.clickCount == 2 ? character(at: point) : nil
            defer { doubleClickCharacter = nil }
            super.mouseDown(with: event)
        }

        override func selectionRange(forProposedRange range: NSRange, granularity: NSSelectionGranularity) -> NSRange {
            if granularity == .selectByWord {
                if let clicked = doubleClickCharacter {
                    doubleClickCharacter = nil
                    if let word = chineseWord?(clicked) { return word }
                }
                if range.length == 0, let word = chineseWord?(range.location) { return word }
                if range.length > 0 {
                    let first = chineseWord?(range.location)
                    let last = chineseWord?(NSMaxRange(range) - 1)
                    if first != nil || last != nil {
                        let native = super.selectionRange(forProposedRange: range, granularity: granularity)
                        let lower = first?.location ?? native.location
                        let upper = last.map(NSMaxRange) ?? NSMaxRange(native)
                        if upper >= lower { return NSRange(lower..<upper) }
                    }
                }
            }
            return super.selectionRange(forProposedRange: range, granularity: granularity)
        }

        override func copy(_ sender: Any?) {
            guard let text = copyFormula?(selectedRange()) else { super.copy(sender); return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard perform != nil else { return super.menu(for: event) }
            let position = convert(event.locationInWindow, from: nil)
            let range = selectedRange()
            let menu = super.menu(for: event) ?? NSMenu()
            guard let character = character(at: position) else { return menu.items.isEmpty ? nil : menu }
            let inside = NSLocationInRange(character, range)
            if inside {
                for item in menu.items where ReaderPDFTranslation.isSystemTranslationTitle(item.title) { menu.removeItem(item) }
                add(String(localized: "Translate Selection"), .translate(range), to: menu)
                add(String(localized: "Read Selection"), .readSelection(range), to: menu)
            }
            add(String(localized: "Read from Here"), .readFromHere(inside ? range.location : character), to: menu)
            return menu
        }

        private func character(at point: CGPoint) -> Int? {
            guard let layoutManager, let textContainer else { return nil }
            let local = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let offset = layoutManager.characterIndex(for: local, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
            let source = string as NSString
            guard offset != NSNotFound else { return nil }
            for candidate in [offset, offset - 1] where (0..<source.length).contains(candidate) {
                let cluster = source.rangeOfComposedCharacterSequence(at: candidate)
                let glyphs = layoutManager.glyphRange(forCharacterRange: cluster, actualCharacterRange: nil)
                if layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer).contains(local) { return cluster.location }
            }
            return nil
        }

        private func add(_ title: String, _ command: ReaderMarkdownCommand, to menu: NSMenu) {
            let item = menu.addItem(withTitle: title, action: #selector(runCommand(_:)), keyEquivalent: "")
            item.target = self
            let action: () -> Void = { [perform] in perform?(command) }
            item.representedObject = action
        }

        @objc private func runCommand(_ item: NSMenuItem) {
            (item.representedObject as? () -> Void)?()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = TextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        guard viewport != nil else {
            view.textContainer?.lineFragmentPadding = 0
            // SwiftUI may measure more than one candidate width. Keep those
            // measurements off the layout manager that presents the answer.
            let sizing = NSTextContainer()
            sizing.lineFragmentPadding = 0
            let manager = NSLayoutManager()
            manager.addTextContainer(sizing)
            view.textStorage?.addLayoutManager(manager)
            context.coordinator.sizingContainer = sizing
            return view
        }
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = view
        return scroll
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let container = context.coordinator.sizingContainer, let manager = container.layoutManager else { return nil }
        let size = CGSize(width: width, height: .greatestFiniteMagnitude)
        if container.containerSize != size { container.containerSize = size }
        manager.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(manager.usedRect(for: container).maxY))
    }

    func updateNSView(_ root: NSView, context: Context) {
        guard let view = (root as? NSScrollView)?.documentView as? TextView ?? root as? TextView else { return }
        let coordinator = context.coordinator
        let needsRerender = needsRerender(from: coordinator.settings)
        let focusChanged = focus != coordinator.settings?.focus
        coordinator.settings = self
        view.perform = perform
        view.copyFormula = document.copyWithFormulas(in:)
        view.chineseWord = document.chineseWord(at:)
        view.editBlockAt = editBlockAt
        viewport?.firstVisible = { [weak view] in
            guard let view else { return nil }
            let rect = view.visibleRect
            return view.characterIndexForInsertion(at: CGPoint(x: rect.minX, y: rect.minY + view.textContainerInset.height))
        }
        let source = Data(document.source.utf8)
        let sameSource = coordinator.source == source
        guard !sameSource || needsRerender else { return }
        coordinator.source = source
        let selection = sameSource ? view.selectedRange() : NSRange(location: 0, length: 0)
        view.delegate = nil
        view.textStorage?.setAttributedString(renderedText())
        view.setSelectedRange(selection)
        view.delegate = coordinator
        if let focus, focusChanged || !sameSource {
            Task { @MainActor [weak view] in
                guard coordinator.source == source, coordinator.settings?.focus == focus else { return }
                view?.scrollRangeToVisible(focus)
            }
        }
    }
}
#else
extension ReaderMarkdownTextView: UIViewRepresentable {
    final class Coordinator: NSObject, UITextViewDelegate {
        var settings: ReaderMarkdownTextView?
        var source: Data?

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? TextView)?.applyPressedWord()
            settings?.selectionChanged?(textView.selectedRange)
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .tag(ReaderMarkdownTextView.taskTag) = textItem.content else { return defaultAction }
            return taskAction(at: textItem.range.location)
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                      defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            guard case .tag(ReaderMarkdownTextView.taskTag) = textItem.content else { return .init(menu: defaultMenu) }
            guard let action = taskAction(at: textItem.range.location) else { return nil }
            return .init(preview: nil, menu: UIMenu(children: [action]))
        }

        private func taskAction(at offset: Int) -> UIAction? {
            guard let settings, let task = settings.task(at: offset), let toggle = settings.toggleTask else { return nil }
            let title = task.isChecked ? String(localized: "Mark Incomplete") : String(localized: "Mark Complete")
            return UIAction(title: title) { _ in toggle(task, settings.document.source) }
        }

        func textView(_ textView: UITextView, editMenuForTextInRanges ranges: [NSValue],
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let settings, let perform = settings.perform, ranges.count == 1, let range = ranges.first?.rangeValue,
                  let selection = settings.document.validRange(range) else { return nil }
            let commands = [
                UIAction(title: String(localized: "Translate Selection"), image: UIImage(systemName: "translate")) { _ in
                    perform(.translate(range))
                },
                UIAction(title: String(localized: "Read Selection"), image: UIImage(systemName: "text.cursor")) { _ in
                    perform(.readSelection(range))
                },
                UIAction(title: String(localized: "Read from Here"), image: UIImage(systemName: "play")) { _ in
                    perform(.readFromHere(selection.lowerBound))
                }
            ]
            return UIMenu(children: withoutSystemTranslation(suggestedActions) + commands)
        }

        private func withoutSystemTranslation(_ actions: [UIMenuElement]) -> [UIMenuElement] {
            actions.compactMap { action in
                if ReaderPDFTranslation.isSystemTranslationTitle(action.title) { return nil }
                if let menu = action as? UIMenu {
                    let children = withoutSystemTranslation(menu.children)
                    return children.isEmpty ? nil : menu.replacingChildren(children)
                }
                return action
            }
        }
    }

    final class TextView: UITextView, UIGestureRecognizerDelegate {
        var copyFormula: ((NSRange) -> String?)?
        var chineseWord: ((Int) -> NSRange?)?
        var editBlockAt: ((Int) -> Bool)?
        private var pressedWord: NSRange?
        private var pressOrigin: CGPoint?

        func installWordSelection() {
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleWordPress(_:)))
            press.cancelsTouchesInView = false
            press.delegate = self
            addGestureRecognizer(press)
            let tap = UITapGestureRecognizer(target: self, action: #selector(editTappedBlock(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            addGestureRecognizer(tap)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer.delegate === self, gestureRecognizer is UITapGestureRecognizer, editBlockAt == nil {
                return false
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func applyPressedWord() {
            if let pressedWord, selectedRange != pressedWord { selectedRange = pressedWord }
        }

        @objc private func editTappedBlock(_ tap: UITapGestureRecognizer) {
            guard let editBlockAt else { return }
            let point = tap.location(in: self)
            guard let character = characterRange(at: point), firstRect(for: character).contains(point) else { return }
            _ = editBlockAt(offset(from: beginningOfDocument, to: character.start))
        }

        @objc private func handleWordPress(_ press: UILongPressGestureRecognizer) {
            let location = press.location(in: self)
            switch press.state {
            case .began:
                guard let character = characterRange(at: location) else { return }
                let offset = offset(from: beginningOfDocument, to: character.start)
                guard let word = chineseWord?(offset),
                      attributedText.attribute(.link, at: offset, effectiveRange: nil) == nil else { return }
                pressOrigin = location
                pressedWord = word
                applyPressedWord()
            case .changed:
                if let pressOrigin, hypot(location.x - pressOrigin.x, location.y - pressOrigin.y) > press.allowableMovement {
                    pressedWord = nil
                }
            case .ended, .failed, .cancelled:
                pressedWord = nil
                pressOrigin = nil
            default:
                break
            }
        }

        override func select(_ sender: Any?) {
            if selectedRange.length == 0, let word = chineseWord?(selectedRange.location) {
                selectedRange = word
            } else {
                super.select(sender)
            }
        }

        override func copy(_ sender: Any?) {
            guard let text = copyFormula?(selectedRange) else { super.copy(sender); return }
            UIPasteboard.general.string = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = TextView()
        view.installWordSelection()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        if viewport == nil {
            view.isScrollEnabled = false
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
        }
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard viewport == nil, let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: ceil(size.height))
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        let needsRerender = needsRerender(from: coordinator.settings)
        let focusChanged = focus != coordinator.settings?.focus
        coordinator.settings = self
        if let view = view as? TextView {
            view.copyFormula = document.copyWithFormulas(in:)
            view.chineseWord = document.chineseWord(at:)
            view.editBlockAt = editBlockAt
        }
        viewport?.firstVisible = { [weak view] in
            guard let view else { return nil }
            let point = CGPoint(x: view.contentOffset.x + view.textContainerInset.left,
                                y: view.contentOffset.y + view.textContainerInset.top)
            guard let position = view.closestPosition(to: point) else { return nil }
            return view.offset(from: view.beginningOfDocument, to: position)
        }
        let source = Data(document.source.utf8)
        let sameSource = coordinator.source == source
        guard !sameSource || needsRerender else { return }
        coordinator.source = source
        let selection = sameSource ? view.selectedRange : NSRange(location: 0, length: 0)
        view.delegate = nil
        view.attributedText = renderedText()
        view.selectedRange = selection
        view.delegate = coordinator
        if let focus, focusChanged || !sameSource {
            Task { @MainActor [weak view] in
                guard let view, coordinator.source == source, coordinator.settings?.focus == focus else { return }
                view.layoutIfNeeded()
                view.scrollRangeToVisible(focus)
            }
        }
    }
}
#endif
