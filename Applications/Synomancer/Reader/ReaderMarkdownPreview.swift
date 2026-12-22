import EBookLayout
import CoreText
import ImageIO
import Observation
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

@MainActor
@Observable
final class ReaderNoteNarration {
    let id = UUID()
    var error: String?
}

struct ReaderMarkdownPreview: View {
    private struct MermaidRequest: Equatable {
        let sources: [Data]
        let dark: Bool
    }

    struct ProseEditing {
        let selection: Binding<[NSRange]>
        let undo: UndoManager
        let commit: (ReaderMarkdownDocument.ProseEdit) -> Bool
    }

    #if os(iOS)
    private struct TableCellEdit: Identifiable {
        let id = UUID()
        let table: ReaderMarkdownTable
        let source: String
        let row: Int
        let column: Int
    }
    #endif

    let markdown: String
    let narration: ReaderNoteNarration
    var passage: ReaderCitedNote? = nil
    var passageReady: (() -> Void)? = nil
    var shouldRevealPassage = true
    var noteImages: [UUID: URL] = [:]
    var openNoteLink: ((ReaderNoteWikiLink.Match, String) -> Void)? = nil
    var previewNoteLink: ((ReaderNoteWikiLink.Match, String) -> ReaderNoteLinkPreviewPresentation?)? = nil
    var embeds: ReaderNoteEmbedEnvironment? = nil
    var aiCitationRevision: ReaderNoteRevision? = nil
    var openAICitation: ((ReaderAINoteInlineCitations.Link, String) -> Void)? = nil
    var toggleTask: ((ReaderMarkdownDocument.TaskMarker, String) -> Void)? = nil
    var editBlock: ((ReaderMarkdownDocument.EditableBlock, String) -> Void)? = nil
    var proseEditing: ProseEditing? = nil
    var noteViewport: ReaderNoteViewport? = nil
    var viewportRestoration: ReaderNoteViewport.Restoration? = nil
    var focusChanged: ((Bool) -> Void)? = nil
    var publishesReadingCommands = false

    @ObservedObject private var speech = SpeechSynthesizer.shared
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17
    @Environment(\.colorScheme) private var colorScheme
    @State private var document = ReaderMarkdownDocument("")
    @State private var selection = NSRange(location: 0, length: 0)
    @State private var viewport = ReaderMarkdownViewport()
    @State private var translationText = ""
    @State private var showingTranslation = false
    @State private var readingRetryMessage: String?
    @State private var overlayFrames: [Int: CGRect] = [:]
    @State private var mermaidImages: [Data: CGImage] = [:]
    @State private var failedMermaid: Set<Data> = []
    @State private var mermaidDark: Bool?
    @State private var codeColors: [ReaderCodeSnippet: [ReaderCodeToken]] = [:]
    @State private var isEditingProse = false
    @State private var proseProjectionTask: Task<Void, Never>?
    #if os(iOS)
    @State private var tableCellEdit: TableCellEdit?
    #endif

    var body: some View {
        let narrationMessage = narration.error ?? readingRetryMessage
        let noteLinks = openNoteLink == nil ? [] : document.previewWikiLinks()
        let displayedSource = document.source
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if proseEditing != nil {
                    Button(isEditingProse ? "Done Editing" : "Edit",
                           systemImage: isEditingProse ? "checkmark" : "pencil") {
                        setProseEditing(!isEditingProse)
                    }
                    .accessibilityIdentifier("LivePreviewEditMode")
                }
                Button("Translate Selection", systemImage: "translate") { translate(selection) }
                    .disabled(document.validRange(selection) == nil)
                readingMenu
                if let openAICitation, let citation = document.aiCitation(at: selection.location) {
                    Button("Open Citation", systemImage: "link") { openAICitation(citation, displayedSource) }
                } else if let openNoteLink, let link = noteLinks.first(where: { NSLocationInRange(selection.location, $0.display) }) {
                    Button("Open Linked Note", systemImage: "link") { openNoteLink(link, displayedSource) }
                }
                if isEditingProse, let editBlock {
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
                }, passageFocus: passageFocus, passageReady: passageReady, shouldRevealPassage: shouldRevealPassage,
                                       noteImages: noteImages,
                                       useComputerModern: true,
                                       noteLinks: noteLinks, openNoteLink: openNoteLink, makeNoteLinkPreview: previewNoteLink,
                                       openAICitation: openAICitation,
                                       toggleTask: isEditingProse ? toggleTask : nil,
                                       editBlockAt: !isEditingProse || editBlock == nil ? nil : { offset in
                    guard let block = document.editableBlock(at: offset), let editBlock else { return false }
                    editBlock(block, document.source)
                    return true
                }, prose: proseEditing.map { editor in
                    ReaderMarkdownTextView.Prose(selection: editor.selection, undo: editor.undo,
                                                 isEditing: isEditingProse, setEditing: setProseEditing,
                                                 editingEnded: finishEditingProse, moveCaret: moveActiveProse, edit: commitProse,
                                                 focusChanged: focusChanged)
                }, overlayFramesChanged: { frames in
                    if overlayFrames != frames { overlayFrames = frames }
                }, mermaidImages: mermaidImages, codeColors: codeColors,
                                       noteViewport: noteViewport, viewportRestoration: viewportRestoration)
                .overlay(alignment: .topLeading) { inlineOverlays(in: size.size) }
                .clipped()
            }
        }
        .preference(key: ReaderBookCommandsPreference.self, value: bookCommands)
        .onChange(of: Data(markdown.utf8), initial: true) { _, _ in
            guard !markdown.utf8.elementsEqual(document.source.utf8) else { return }
            proseProjectionTask?.cancel()
            document = proseProjection(markdown)
            selection = proseEditing?.selection.wrappedValue.first.flatMap(document.displaySelectionForModeSwitch)
                ?? NSRange(location: 0, length: 0)
            showingTranslation = false
            translationText = ""
        }
        .onChange(of: aiCitationRevision?.id) { _, _ in refreshProseProjection() }
        .onDisappear { proseProjectionTask?.cancel() }
        .task(id: mermaidRequest) { [request = mermaidRequest] in await renderMermaid(request) }
        .task(id: codeSnippets) { [snippets = codeSnippets] in
            let colors = await ReaderCodeHighlighter.shared.colors(for: snippets)
            guard !Task.isCancelled, snippets == codeSnippets else { return }
            codeColors = colors
        }
        .translationPresentation(isPresented: $showingTranslation, text: translationText, attachmentAnchor: .point(.top))
        .onChange(of: showingTranslation) { _, visible in if !visible { translationText = "" } }
        .onChange(of: speech.readingError(for: speechID)) { _, error in readingRetryMessage = error }
        .alert("Read Aloud", isPresented: Binding(get: { narrationMessage != nil }, set: { visible in
            if !visible {
                narration.error = nil
                readingRetryMessage = nil
            }
        })) {
            if readingRetryMessage != nil {
                Button("Try Again") { speech.retryReading(for: speechID) }
            }
            Button("OK", role: .cancel) {}
        } message: { Text(narrationMessage ?? "") }
        #if os(iOS)
        .sheet(item: $tableCellEdit) { cell in
            ReaderMarkdownTableCellEditor(markdown: cell.table.cellSource(row: cell.row, column: cell.column, in: cell.source)) { value in
                changeTable(cell.table, .cell(row: cell.row, column: cell.column, value: value), in: cell.source)
            }
        }
        #endif
    }

    private var passageFocus: ReaderMarkdownTextView.PassageFocus? {
        guard let passage, passage.revision.source.elementsEqual(document.source.utf8),
              let raw = passage.sourceRange, let visible = document.visibleRange(overlapping: raw) else { return nil }
        return .init(access: passage.id, range: visible)
    }

    private func parseNote(_ source: String) -> ReaderMarkdownDocument {
        ReaderMarkdownDocument(source, inlineNoteImages: true, inlineTables: proseEditing != nil,
                               inlineEmbeds: embeds != nil,
                               renderedMermaid: proseEditing == nil ? nil : Set(mermaidImages.keys),
                               aiCitationRevision: aiCitationRevision)
    }

    private var mermaidRequest: MermaidRequest {
        MermaidRequest(sources: document.blocks.compactMap(\.mermaid?.source), dark: colorScheme == .dark)
    }

    private var codeSnippets: [ReaderCodeSnippet] {
        document.blocks.compactMap(\.code?.snippet)
    }

    private func renderMermaid(_ request: MermaidRequest) async {
        guard !Task.isCancelled else { return }
        let sources = Set(request.sources)
        if mermaidDark != request.dark {
            mermaidDark = request.dark
            let hadImages = !mermaidImages.isEmpty
            mermaidImages = [:]
            failedMermaid = []
            if hadImages { refreshProseProjection() }
        }
        mermaidImages = mermaidImages.filter { sources.contains($0.key) }
        failedMermaid.formIntersection(sources)
        var pending = sources.subtracting(mermaidImages.keys).subtracting(failedMermaid)
        guard !pending.isEmpty, let renderer = ReaderMermaidRenderer() else { return }
        var images: [Data: CGImage] = [:]
        var failures = Set<Data>()
        for source in request.sources where pending.remove(source) != nil {
            let image = await renderer.image(for: source, dark: request.dark)
            guard !Task.isCancelled, request == mermaidRequest else { return }
            if let image { images[source] = image }
            else { failures.insert(source) }
        }
        failedMermaid.formUnion(failures)
        guard !images.isEmpty else { return }
        mermaidImages.merge(images) { _, new in new }
        refreshProseProjection()
    }

    private func refreshProseProjection() {
        document = proseProjection(document.source)
        if let range = proseEditing?.selection.wrappedValue.first.flatMap(document.displaySelectionForModeSwitch) {
            selection = range
        }
    }

    private func proseProjection(_ source: String) -> ReaderMarkdownDocument {
        let projection = parseNote(source)
        guard isEditingProse, let caret = proseEditing?.selection.wrappedValue.first?.location else { return projection }
        return projection.revealingProse(at: caret)
    }

    private func setProseEditing(_ enabled: Bool) {
        guard let proseEditing, enabled != isEditingProse else { return }
        noteViewport?.commitMarkedText?()
        proseProjectionTask?.cancel()
        if enabled, let range = proseEditing.selection.wrappedValue.first {
            proseEditing.selection.wrappedValue = [NSRange(location: range.location, length: 0)]
        }
        isEditingProse = enabled
        let projection = proseProjection(document.source)
        document = projection
        if let range = proseEditing.selection.wrappedValue.first.flatMap(projection.displaySelectionForModeSwitch) {
            selection = range
        }
    }

    private func inlineOverlays(in size: CGSize) -> some View {
        let bounds = CGRect(origin: .zero, size: size)
        return ZStack(alignment: .topLeading) {
            if let embeds {
                ForEach(document.blocks.compactMap(\.embed)) { embed in
                    if let frame = overlayFrames[embed.id], bounds.intersects(frame) {
                        ReaderNoteEmbedView(embed: embed, origin: embeds.revision, source: document.source,
                                            trail: [embeds.revision.noteID], environment: embeds)
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
            }
            ForEach(document.blocks.compactMap(\.table)) { table in
                if let frame = overlayFrames[table.id], bounds.intersects(frame) {
                    let source = document.source
                    let markers = openAICitation == nil ? [] : document.aiCitationMarkers(in: table.sourceRange)
                    ReaderMarkdownTableGrid(table: table, source: source, bodySize: bodySize,
                                            citationCells: table.citationCells(in: source, markers: markers),
                                            openCitation: { openAICitation?($0, source) },
                                            allowsEdits: isEditingProse,
                                            editCell: tableCellEditor(for: table, source: source)) { mutation in
                        changeTable(table, mutation, in: source)
                    }
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                }
            }
        }
    }

    private func tableCellEditor(for table: ReaderMarkdownTable, source: String) -> ((Int, Int) -> Void)? {
        #if os(iOS)
        return { row, column in
            tableCellEdit = .init(table: table, source: source, row: row, column: column)
        }
        #else
        return nil
        #endif
    }

    private func changeTable(_ table: ReaderMarkdownTable, _ mutation: ReaderMarkdownTable.Mutation, in source: String) -> Bool {
        guard let proseEditing, let markdown = table.changed(mutation, in: source) else { return false }
        let updated = parseNote(markdown)
        var caret = table.id
        if case .cell(let row, let column, _) = mutation,
           let updatedTable = updated.blocks.lazy.compactMap(\.table).first(where: { $0.id == table.id }),
           updatedTable.rows.indices.contains(row), updatedTable.rows[row].contents.indices.contains(column) {
            caret = updatedTable.rows[row].contents[column].location
        }
        let edit = ReaderMarkdownDocument.ProseEdit(original: source, markdown: markdown, caret: caret)
        guard proseEditing.commit(edit) else { return false }
        document = updated
        return true
    }

    private func commitProse(_ edit: ReaderMarkdownDocument.ProseEdit) -> ReaderMarkdownDocument? {
        guard isEditingProse, let proseEditing, proseEditing.commit(edit) else { return nil }
        proseProjectionTask?.cancel()
        let projection = parseNote(edit.markdown).revealingProse(at: edit.caret)
        document = projection
        return projection
    }

    private func moveActiveProse(to caret: Int) {
        guard isEditingProse else { return }
        proseProjectionTask?.cancel()
        let revealed = document.revealedSource
        if let revealed, (revealed.location...NSMaxRange(revealed)).contains(caret) { return }
        let source = document.source
        proseProjectionTask = Task { @MainActor in
            guard !Task.isCancelled, isEditingProse, proseEditing?.selection.wrappedValue == [NSRange(location: caret, length: 0)],
                  document.source.utf8.elementsEqual(source.utf8), document.revealedSource == revealed else { return }
            document = parseNote(source).revealingProse(at: caret)
        }
    }

    private func finishEditingProse() {
        proseProjectionTask?.cancel()
        guard let revealed = document.revealedSource else { return }
        let source = document.source
        proseProjectionTask = Task { @MainActor in
            guard !Task.isCancelled, document.revealedSource == revealed,
                  document.source.utf8.elementsEqual(source.utf8) else { return }
            document = parseNote(source)
        }
    }

    private var speechID: UUID { narration.id }

    private var readingActions: ReaderSpeechActions {
        var actions = ReaderSpeechActions(sessionID: speechID, readHere: readFromViewport)
        if document.validRange(selection) != nil { actions.readSelection = { readSelection(selection) } }
        return actions
    }

    private var bookCommands: ReaderCommandActions? {
        guard publishesReadingCommands else { return nil }
        var commands = ReaderCommandActions(owner: speechID, exportTitle: "Export")
        commands.reading = readingActions
        return commands
    }

    private var readingMenu: some View {
        let reading = speech.isReading(for: speechID)
        return Menu("Read Aloud", systemImage: reading ? "speaker.wave.2.fill" : "speaker.wave.2") {
            ReaderSpeechMenuItems(actions: readingActions)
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

    private func readFromViewport() {
        guard let start = document.validRange(selection)?.lowerBound ?? viewport.firstVisible?(document) else {
            speech.stopReading(for: speechID)
            narration.error = String(appLocalized: "There is no readable text at this position.")
            return
        }
        read(from: start)
    }

    private func read(from start: Int, to end: Int? = nil) {
        narration.error = nil
        let empty = String(appLocalized: "There is no readable text at this position.")
        do {
            try speech.read(document.narration(from: document.characterStart(at: start) ?? start, to: end), for: speechID, onEmpty: { [weak narration] in
                narration?.error = empty
            }, onInterrupted: { [weak narration] message in
                narration?.error = message ?? String(appLocalized: "Reading was interrupted. Choose a position and start reading again.")
            })
        } catch { narration.error = error.localizedDescription }
    }
}

struct ReaderCitedNoteView: View {
    let passage: ReaderCitedNote
    @Environment(\.dismiss) private var dismiss
    @State private var narration = ReaderNoteNarration()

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
                    PassagePreview(passage: passage, narration: narration)
                        .id(passage.id)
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
        .onDisappear { SpeechSynthesizer.shared.stopReading(for: narration.id) }
    }

    private struct PassagePreview: View {
        let passage: ReaderCitedNote
        let narration: ReaderNoteNarration
        @State private var ready = false

        var body: some View {
            ReaderMarkdownPreview(markdown: passage.revision.markdown, narration: narration,
                                  passage: passage, passageReady: { ready = true })
                .padding(16)
                .opacity(ready ? 1 : 0)
                .accessibilityHidden(!ready)
                .overlay {
                    if !ready { ProgressView("Locating Original Passage") }
                }
        }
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
    var firstVisible: ((ReaderMarkdownDocument) -> Int?)?
}

@MainActor
private struct ReaderMarkdownTextView {
    struct PassageFocus: Equatable {
        let access: UUID
        let range: NSRange
    }

    struct Prose {
        let selection: Binding<[NSRange]>
        let undo: UndoManager
        let isEditing: Bool
        let setEditing: (Bool) -> Void
        let editingEnded: () -> Void
        let moveCaret: (Int) -> Void
        let edit: (ReaderMarkdownDocument.ProseEdit) -> ReaderMarkdownDocument?
        let focusChanged: ((Bool) -> Void)?
    }

    enum BrowseMotion: String, CaseIterable {
        case left = "h", down = "j", up = "k", right = "l"

        init?(key: String) {
            guard let motion = Self(rawValue: key) ?? Self.allCases.first(where: { $0.arrowKey == key }) else {
                return nil
            }
            self = motion
        }

        var arrowKey: String {
            #if os(macOS)
            switch self {
            case .left: String(UnicodeScalar(NSLeftArrowFunctionKey)!)
            case .down: String(UnicodeScalar(NSDownArrowFunctionKey)!)
            case .up: String(UnicodeScalar(NSUpArrowFunctionKey)!)
            case .right: String(UnicodeScalar(NSRightArrowFunctionKey)!)
            }
            #else
            switch self {
            case .left: UIKeyCommand.inputLeftArrow
            case .down: UIKeyCommand.inputDownArrow
            case .up: UIKeyCommand.inputUpArrow
            case .right: UIKeyCommand.inputRightArrow
            }
            #endif
        }

        func horizontalTarget(from selection: NSRange, in text: NSString) -> Int? {
            guard selection.location <= text.length else { return nil }
            if selection.length > 0 { return self == .left ? selection.location : NSMaxRange(selection) }
            if self == .left, selection.location > 0 {
                return text.rangeOfComposedCharacterSequence(at: selection.location - 1).location
            }
            if self == .right, selection.location < text.length {
                return NSMaxRange(text.rangeOfComposedCharacterSequence(at: selection.location))
            }
            return nil
        }

        func adjacentLine(from character: Int, in text: String,
                          layout: NSLayoutManager, container: NSTextContainer) -> CGRect? {
            guard !text.isEmpty else { return nil }
            layout.ensureLayout(for: container)
            let end = text.utf16.count
            let glyph = layout.glyphIndexForCharacter(at: min(character, end - 1))
            var line = NSRange()
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
            let extra = layout.extraLineFragmentTextContainer === container && text.last?.isNewline == true
            let down = self == .down
            if character == end && extra { return down ? nil : fragment }
            if down && NSMaxRange(line) == layout.numberOfGlyphs && extra { return layout.extraLineFragmentRect }
            let next = down ? NSMaxRange(line) : line.location - 1
            guard (0..<layout.numberOfGlyphs).contains(next) else { return nil }
            return layout.lineFragmentRect(forGlyphAt: next, effectiveRange: nil)
        }
    }

    struct InputChange {
        let range: NSRange
        let replacement: String
        var isReturnKey = false

        func matches(_ prior: String, revised: String) -> Bool {
            guard let source = Range(range, in: prior) else { return false }
            return prior.replacingCharacters(in: source, with: replacement).utf8.elementsEqual(revised.utf8)
        }

        static func difference(from previous: String, to revised: String) -> Self? {
            // Compare whole graphemes so an input-method commit cannot split an existing character.
            let left = Array(previous)
            let right = Array(revised)
            let limit = min(left.count, right.count)
            var prefix = 0
            while prefix < limit, String(left[prefix]).utf8.elementsEqual(String(right[prefix]).utf8) { prefix += 1 }
            if prefix == left.count && prefix == right.count { return nil }
            var suffix = 0
            while suffix < limit - prefix, String(left[left.count - suffix - 1]).utf8.elementsEqual(String(right[right.count - suffix - 1]).utf8) {
                suffix += 1
            }
            let start = previous.index(previous.startIndex, offsetBy: prefix)
            let end = previous.index(previous.endIndex, offsetBy: -suffix)
            return Self(range: NSRange(start..<end, in: previous), replacement: String(right[prefix..<(right.count - suffix)]))
        }
    }

    var document: ReaderMarkdownDocument
    let bodySize: CGFloat
    let width: CGFloat
    let colorScheme: ColorScheme
    let viewport: ReaderMarkdownViewport?
    let selectionChanged: ((NSRange) -> Void)?
    let perform: ((ReaderMarkdownCommand) -> Void)?
    var passageFocus: PassageFocus? = nil
    var passageReady: (() -> Void)? = nil
    var shouldRevealPassage = true
    var noteImages: [UUID: URL] = [:]
    var useComputerModern = false
    var noteLinks: [ReaderNoteWikiLink.Match] = []
    var openNoteLink: ((ReaderNoteWikiLink.Match, String) -> Void)? = nil
    var makeNoteLinkPreview: ((ReaderNoteWikiLink.Match, String) -> ReaderNoteLinkPreviewPresentation?)? = nil
    var openAICitation: ((ReaderAINoteInlineCitations.Link, String) -> Void)? = nil
    var toggleTask: ((ReaderMarkdownDocument.TaskMarker, String) -> Void)? = nil
    var editBlockAt: ((Int) -> Bool)? = nil
    var prose: Prose? = nil
    var overlayFramesChanged: (([Int: CGRect]) -> Void)? = nil
    var mermaidImages: [Data: CGImage] = [:]
    var codeColors: [ReaderCodeSnippet: [ReaderCodeToken]] = [:]
    var noteViewport: ReaderNoteViewport? = nil
    var viewportRestoration: ReaderNoteViewport.Restoration? = nil

    private var hasOverlays: Bool { document.blocks.contains { $0.table != nil || $0.embed != nil } }

    private func tableSize(_ table: ReaderMarkdownTable) -> CGSize {
        CGSize(width: max(1, width - 24), height: ReaderMarkdownTableGrid.height(for: table, bodySize: bodySize))
    }

    private func embedSize(_ embed: ReaderNoteEmbed) -> CGSize {
        let available = max(1, width - 28)
        return CGSize(width: available, height: ReaderNoteEmbedView.height(for: embed, width: available))
    }

    private func overlayFrames(rect: (NSRange) -> CGRect?) -> [Int: CGRect] {
        var frames: [Int: CGRect] = [:]
        for block in document.blocks {
            guard block.table != nil || block.embed != nil,
                  let glyph = rect(NSRange(block.range)), !glyph.isEmpty else { continue }
            if let table = block.table { frames[table.id] = CGRect(origin: glyph.origin, size: tableSize(table)) }
            if let embed = block.embed { frames[embed.id] = CGRect(origin: glyph.origin, size: embedSize(embed)) }
        }
        return frames
    }

    private func applyNativeText(_ text: String, proposed: InputChange?) -> (ReaderMarkdownDocument, Int)? {
        guard let prose, prose.isEditing else { return nil }
        let accepted = proposed.flatMap { $0.matches(document.text, revised: text) ? $0 : nil }
        guard let change = accepted ?? InputChange.difference(from: document.text, to: text),
              let edit = document.editingProse(in: change.range, replacement: change.replacement,
                                               addingHTMLBreakAtLineEdge: change.isReturnKey),
              let result = prose.edit(edit) else { return nil }
        return (result, result.displayCaret(for: edit.caret) ?? result.displayViewportOffset(at: edit.caret))
    }

    private func reportSelection(_ range: NSRange, editing: Bool = false) {
        selectionChanged?(range)
        guard let prose, let mapped = document.sourceSelectionForModeSwitch(range) else { return }
        if prose.selection.wrappedValue != [mapped] { prose.selection.wrappedValue = [mapped] }
        guard editing, prose.isEditing, mapped.length == 0 else { return }
        if document.sourceSelection(for: range) == mapped { prose.moveCaret(mapped.location) }
        else { prose.editingEnded() }
    }

    private func beginProseEditing(at caret: NSRange) {
        guard let prose, !prose.isEditing, caret.length == 0,
              document.sourceSelection(for: caret) != nil else { return }
        reportSelection(caret)
        prose.setEditing(true)
    }

    private func restoredSelection(fallback: NSRange) -> NSRange {
        guard let target = prose?.selection.wrappedValue.first,
              let range = document.displaySelectionForModeSwitch(target) else { return fallback }
        return range
    }

    private func noteSourceAnchor(in view: ReaderNoteNativeTextView) -> ReaderNoteViewport.Anchor? {
        guard view.noteViewportText.utf8.elementsEqual(document.text.utf8),
              let anchor = view.captureNoteViewport() else { return nil }
        return anchor.at(document.sourceViewportOffset(at: anchor.offset))
    }

    private func restoreViewport(in view: ReaderNoteNativeTextView, source: Data,
                                 passageViewport: ReaderNoteViewport) -> Bool {
        let restoringMode = noteViewport?.restore(viewportRestoration, source: source) { [weak view, document] anchor in
            view?.restoreNoteViewport(anchor.at(document.displayViewportOffset(at: anchor.offset))) ?? false
        } ?? false
        if restoringMode {
            passageViewport.cancelPending()
            return true
        }
        let request = (shouldRevealPassage ? passageFocus : nil).map {
            ReaderNoteViewport.Restoration(id: $0.access, source: source,
                                           anchor: .init(offset: $0.range.location, lineFraction: 0))
        }
        return passageViewport.restore(request, source: source) { [weak view, text = document.text] anchor in
            guard let view, view.noteViewportText.utf8.elementsEqual(text.utf8),
                  view.revealNotePassage(at: anchor) else { return false }
            passageReady?()
            return true
        }
    }

    private static let taskTag = "synomancer-note-task"

    private func task(at offset: Int) -> ReaderMarkdownDocument.TaskMarker? {
        document.blocks.first { $0.task?.displayOffset == offset }?.task
    }

    private func tapTask(at offset: Int) -> Bool {
        guard let task = task(at: offset), let toggleTask else { return false }
        toggleTask(task, document.source)
        return true
    }

    private mutating func updateProjection(_ projection: ReaderMarkdownDocument) {
        document = projection
        noteLinks = openNoteLink == nil ? [] : projection.previewWikiLinks()
    }

    private func tapCitation(at offset: Int, url: URL? = nil) -> Bool {
        guard let citation = document.aiCitation(at: offset, url: url), let openAICitation else { return false }
        openAICitation(citation, document.source)
        return true
    }

    private func tapNoteLink(at offset: Int) -> Bool {
        guard let target = noteLink(at: offset), let openNoteLink else { return false }
        openNoteLink(target, document.source)
        return true
    }

    private func noteLink(at offset: Int) -> ReaderNoteWikiLink.Match? {
        noteLinks.first(where: { NSLocationInRange(offset, $0.display) })
    }

    private func acceptsLinkHit(_ hit: ReaderNoteLinkHit) -> Bool {
        hit.source.elementsEqual(document.source.utf8) && noteLinks.contains(hit.match)
    }

    private func linkHit(at point: CGPoint, in text: NSString, layout: NSLayoutManager,
                         container: NSTextContainer, origin: CGPoint) -> ReaderNoteLinkHit? {
        let local = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        guard let offset = Self.character(at: local, in: text, layout: layout, container: container),
              let link = noteLink(at: offset) else { return nil }
        let cluster = text.rangeOfComposedCharacterSequence(at: offset)
        let glyphs = layout.glyphRange(forCharacterRange: cluster, actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
        return .init(match: link, source: Data(document.source.utf8), rect: rect)
    }

    private static func character(at point: CGPoint, in text: NSString, layout: NSLayoutManager,
                                  container: NSTextContainer) -> Int? {
        let offset = layout.characterIndex(for: point, in: container, fractionOfDistanceBetweenInsertionPoints: nil)
        guard offset != NSNotFound else { return nil }
        for candidate in [offset, offset - 1] where (0..<text.length).contains(candidate) {
            let cluster = text.rangeOfComposedCharacterSequence(at: candidate)
            let glyphs = layout.glyphRange(forCharacterRange: cluster, actualCharacterRange: nil)
            if layout.boundingRect(forGlyphRange: glyphs, in: container).contains(point) { return cluster.location }
        }
        return nil
    }

    private func renderedText() -> NSAttributedString {
        let result = NSMutableAttributedString(string: document.text)
        #if os(macOS)
        let foreground = PreviewColor.labelColor
        #else
        let foreground = PreviewColor.label
        #endif
        for block in document.blocks {
            if let size = block.table.map(tableSize) ?? block.embed.map(embedSize) {
                let attachment = NSTextAttachment()
                #if os(macOS)
                attachment.image = NSImage(size: NSSize(width: 1, height: 1))
                #else
                attachment.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
                #endif
                attachment.bounds = CGRect(origin: .zero, size: size)
                result.addAttribute(.attachment, value: attachment, range: NSRange(block.range))
                continue
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 7
            if block.quoted { paragraph.headIndent = 16; paragraph.firstLineHeadIndent = 16 }
            if let diagram = block.mermaid, diagram.rendered, let image = mermaidImages[diagram.source] {
                let scale = min(0.5, max(1, width - 24 - paragraph.headIndent) / CGFloat(image.width))
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                let attachment = NSTextAttachment()
                #if os(macOS)
                attachment.image = NSImage(cgImage: image, size: size)
                attachment.image?.accessibilityDescription = String(appLocalized: "Mermaid Diagram")
                #else
                attachment.image = UIImage(cgImage: image, scale: 2, orientation: .up)
                attachment.image?.accessibilityLabel = String(appLocalized: "Mermaid Diagram")
                #endif
                attachment.bounds = CGRect(origin: .zero, size: size)
                result.addAttribute(.attachment, value: attachment, range: NSRange(block.range))
                result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(block.displayRange))
                continue
            }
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
            paragraph.lineSpacing = ReaderWebAppearance.LineSpacing.relaxed.additionalLeading(at: size)
            result.addAttributes([.font: font(size: size, weight: weight, code: code, italic: false),
                                  .foregroundColor: foreground,
                                  .paragraphStyle: paragraph], range: NSRange(block.displayRange))
            if block.kind == .thematicBreak {
                result.addAttribute(.attachment, value: ReaderMarkdownRuleAttachment.make(), range: NSRange(block.range))
                continue
            }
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
                if let link = run.link,
                   ReaderExternalLink.isWebURL(link) || (openAICitation != nil && document.aiCitation(for: run) != nil) {
                    result.addAttribute(.link, value: link, range: range)
                }
                if let image = run.noteImage {
                    result.addAttribute(.attachment, value: noteImageAttachment(image), range: range)
                }
                if let formula = run.formula, let expression = formula.expression {
                    let native = font(size: size, weight: strong, code: false, italic: false)
                    let attachment = mathAttachment(expression, font: native, bold: strong == .semibold,
                                                    displayFractions: formula.usesDisplayFractionSize)
                    result.addAttribute(.attachment, value: attachment, range: range)
                    if formula.display {
                        let display = paragraph.mutableCopy() as! NSMutableParagraphStyle
                        display.alignment = .center
                        result.addAttribute(.paragraphStyle, value: display, range: range)
                    }
                }
            }
        }
        if let passageFocus {
            result.addAttribute(.backgroundColor, value: PreviewColor.systemYellow.withAlphaComponent(0.34), range: passageFocus.range)
        }
        #if os(macOS)
        let linkColor = PreviewColor.linkColor
        #else
        let linkColor = PreviewColor.tintColor
        #endif
        for link in noteLinks {
            result.addAttributes([.foregroundColor: linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue],
                                 range: link.display)
        }
        colorCode(in: result)
        return result
    }

    private func colorCode(in storage: NSMutableAttributedString) {
        #if os(macOS)
        let base = PreviewColor.labelColor
        #else
        let base = PreviewColor.label
        #endif
        storage.beginEditing()
        defer { storage.endEditing() }
        for block in document.blocks {
            guard let snippet = block.code?.snippet else { continue }
            storage.addAttribute(.foregroundColor, value: base, range: NSRange(block.range))
            for token in codeColors[snippet] ?? [] {
                let range = NSRange(location: block.range.lowerBound + token.range.lowerBound, length: token.range.count)
                storage.addAttribute(.foregroundColor, value: token.kind.foreground, range: range)
            }
        }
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

    private func mathAttachment(_ expression: EBookMathExpression, font: PreviewFont, bold: Bool,
                                displayFractions: Bool) -> NSTextAttachment {
        let textFont = CTFontCreateWithName(font.fontName as CFString, font.pointSize, nil)
        let color = colorScheme == .dark ? PreviewColor.white : PreviewColor.black
        let fonts = useComputerModern ? ReaderNoteMathFonts.bundled : nil
        let tokenFont = fonts.map { faces -> EBookMathLayout.TokenFont in
            { text, style, size in faces.font(for: text, style: style, size: size, bold: bold) }
        }
        let layout = EBookMathLayout(expression, font: textFont, color: color.cgColor,
                                          display: displayFractions, tokenFont: tokenFont)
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
        return passageFocus != previous.passageFocus
            || document.revealedSource != previous.document.revealedSource
            || useComputerModern != previous.useComputerModern
            || !document.hasSameAICitations(as: previous.document)
            || (openAICitation == nil) != (previous.openAICitation == nil)
            || noteLinks != previous.noteLinks
            || (toggleTask == nil) != (previous.toggleTask == nil)
            || noteImages != previous.noteImages || bodySize != previous.bodySize
            || ((document.hasRenderedMath || !noteImages.isEmpty || hasOverlays || !mermaidImages.isEmpty)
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

private final class ReaderMarkdownRuleAttachment: NSTextAttachment {
    @MainActor
    static func make() -> NSTextAttachment {
        let attachment = ReaderMarkdownRuleAttachment()
        let size = CGSize(width: 1, height: 1)
        let color = PreviewColor.gray.withAlphaComponent(0.45)
        #if os(macOS)
        attachment.image = NSImage(size: size, flipped: true) { rect in
            color.setFill()
            rect.fill()
            return true
        }
        #else
        attachment.image = UIGraphicsImageRenderer(size: size).image { context in
            context.cgContext.setFillColor(color.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: size))
        }
        #endif
        return attachment
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment fragment: CGRect,
                                   glyphPosition position: CGPoint, characterIndex: Int) -> CGRect {
        ruleBounds(width: fragment.width - 2 * (textContainer?.lineFragmentPadding ?? 0))
    }

    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                   textContainer: NSTextContainer?, proposedLineFragment fragment: CGRect,
                                   position: CGPoint) -> CGRect {
        ruleBounds(width: fragment.width)
    }

    private func ruleBounds(width: CGFloat) -> CGRect {
        CGRect(x: 0, y: 4, width: max(1, width), height: 1)
    }
}

#if os(macOS)
extension ReaderMarkdownTextView: NSViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var settings: ReaderMarkdownTextView?
        let passageViewport = ReaderNoteViewport()
        var source: Data?
        var codeColors: [ReaderCodeSnippet: [ReaderCodeToken]] = [:]
        var sizingContainer: NSTextContainer?
        private var proposed: InputChange?
        private var overlayLayoutPending = false

        func scheduleOverlays(in view: TextView) {
            guard settings?.overlayFramesChanged != nil, !overlayLayoutPending else { return }
            overlayLayoutPending = true
            Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                overlayLayoutPending = false
                guard let view, let settings, let publish = settings.overlayFramesChanged,
                      let clip = view.enclosingScrollView?.contentView,
                      let layout = view.layoutManager, let container = view.textContainer else { return }
                publish(settings.overlayFrames { range in
                    let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                        .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
                    let box = clip.convert(rect, from: view)
                    let y = clip.isFlipped ? box.minY - clip.bounds.minY : clip.bounds.maxY - box.maxY
                    return CGRect(x: box.minX - clip.bounds.minX, y: y, width: box.width, height: box.height)
                })
            }
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            proposed = replacementString.map { InputChange(range: range, replacement: $0) }
            return true
        }

        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? TextView { commit(view) }
        }

        func commit(_ view: TextView) {
            guard var settings, settings.prose?.isEditing == true, !view.hasMarkedText(),
                  !settings.document.text.utf8.elementsEqual(view.string.utf8) else { return }
            let change = proposed
            let result = settings.applyNativeText(view.string, proposed: change)
            proposed = nil
            let selection: NSRange
            if let (projection, caret) = result {
                settings.updateProjection(projection)
                selection = NSRange(location: caret, length: 0)
                source = Data(projection.source.utf8)
                self.settings = settings
            } else {
                let location = min(change?.range.location ?? view.selectedRange().location, settings.document.text.utf16.count)
                selection = settings.restoredSelection(fallback: NSRange(location: location, length: 0))
            }
            let clip = view.enclosingScrollView?.contentView
            let origin = clip?.bounds.origin
            view.delegate = nil
            view.textStorage?.setAttributedString(settings.renderedText())
            view.setSelectedRange(selection)
            view.delegate = self
            if let origin, let clip {
                clip.scroll(to: origin)
                view.enclosingScrollView?.reflectScrolledClipView(clip)
            }
            view.scrollRangeToVisible(selection)
            settings.reportSelection(selection)
        }

        func textDidBeginEditing(_ notification: Notification) { settings?.prose?.focusChanged?(true) }

        func textDidEndEditing(_ notification: Notification) {
            settings?.prose?.focusChanged?(false)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? TextView, !view.trackingMouseSelection else { return }
            selectionChanged(in: view)
        }

        func selectionChanged(in view: NSTextView) {
            guard let settings,
                  !view.hasMarkedText(), view.string.utf8.elementsEqual(settings.document.text.utf8) else { return }
            if settings.prose?.isEditing == false { view.needsDisplay = true }
            settings.reportSelection(view.selectedRange(), editing: view.window?.firstResponder === view)
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            if url.scheme == ReaderAINoteInlineCitations.scheme {
                if let settings, !textView.hasMarkedText(), textView.string.utf8.elementsEqual(settings.document.text.utf8) {
                    _ = settings.tapCitation(at: charIndex, url: url)
                }
                return true
            }
            guard url.scheme == ReaderMarkdownTextView.taskTag else { return false }
            if let settings, let task = settings.task(at: charIndex) {
                settings.toggleTask?(task, settings.document.source)
            }
            return true
        }
    }

    private final class TableScrollView: NSScrollView {
        override func reflectScrolledClipView(_ clip: NSClipView) {
            super.reflectScrolledClipView(clip)
            if let textView = documentView as? TextView { textView.coordinator?.scheduleOverlays(in: textView) }
        }
    }

    final class TextView: NSTextView {
        override func layout() {
            super.layout()
            coordinator?.scheduleOverlays(in: self)
            coordinator?.settings?.noteViewport?.layoutChanged()
            coordinator?.passageViewport.layoutChanged()
        }

        var perform: ((ReaderMarkdownCommand) -> Void)?
        var copyFormula: ((NSRange) -> String?)?
        var chineseWord: ((Int) -> NSRange?)?
        var editBlockAt: ((Int) -> Bool)?
        var tapTaskAt: ((Int) -> Bool)?
        var tapNoteLinkAt: ((Int) -> Bool)?
        weak var coordinator: Coordinator?
        weak var proseUndo: UndoManager?
        private var noteLinkHover: ReaderNoteLinkHover?
        private var doubleClickCharacter: Int?
        private var browseColumn: CGFloat?
        private(set) var trackingMouseSelection = false

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { needsDisplay = true }
            if accepted, coordinator?.settings?.prose != nil {
                Task { @MainActor [weak self] in
                    guard let self, !trackingMouseSelection else { return }
                    coordinator?.selectionChanged(in: self)
                }
            }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            if accepted { needsDisplay = true }
            return accepted
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard coordinator?.settings?.prose?.isEditing == false,
                  window?.firstResponder === self, selectedRange().length == 0,
                  let caret = browseCaretRect(), dirtyRect.intersects(caret) else { return }
            insertionPointColor.setFill()
            NSBezierPath(rect: caret).fill()
        }

        private func browseCaretRect() -> NSRect? {
            guard let window else { return nil }
            let range = NSRange(location: selectedRange().location, length: 0)
            let screen = firstRect(forCharacterRange: range, actualRange: nil)
            guard screen.height > 0 else { return nil }
            var caret = convert(window.convertFromScreen(screen), from: nil)
            caret.size.width = 2
            return caret
        }

        override func unmarkText() {
            super.unmarkText()
            coordinator?.commit(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            noteLinkHover?.observeWindow(window)
            if window != nil { coordinator?.passageViewport.layoutChanged() }
        }

        func configureNoteLinkPreview(enabled: Bool, changed: Bool) {
            if !enabled {
                noteLinkHover?.observeWindow(nil)
                noteLinkHover = nil
                return
            }
            if let noteLinkHover {
                if changed { noteLinkHover.invalidate() }
                return
            }
            let hover = ReaderNoteLinkHover()
            hover.view = self
            hover.linkAt = { [weak self] point in
                guard let self, let layoutManager, let textContainer else { return nil }
                return coordinator?.settings?.linkHit(at: point, in: string as NSString, layout: layoutManager,
                                                      container: textContainer, origin: textContainerOrigin)
            }
            hover.preview = { [weak self] hit in
                guard let settings = self?.coordinator?.settings, settings.acceptsLinkHit(hit) else { return nil }
                return settings.makeNoteLinkPreview?(hit.match, settings.document.source)
            }
            noteLinkHover = hover
            hover.observeWindow(window)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if modifiers.isEmpty, let settings = coordinator?.settings, let prose = settings.prose {
                let key = event.charactersIgnoringModifiers ?? ""
                if prose.isEditing ? event.keyCode == 53 : key == "i" {
                    browseColumn = nil
                    if !hasMarkedText() { settings.reportSelection(selectedRange()) }
                    prose.setEditing(!prose.isEditing)
                    return
                }
                if !prose.isEditing, let motion = BrowseMotion(key: key) {
                    moveBrowseCaret(motion)
                    return
                }
            }
            if let proseUndo, event.charactersIgnoringModifiers?.lowercased() == "z" {
                if modifiers == .command { proseUndo.undo(); return }
                if modifiers == [.command, .shift] { proseUndo.redo(); return }
            }
            super.keyDown(with: event)
        }

        private func moveBrowseCaret(_ motion: BrowseMotion) {
            let selected = selectedRange()
            let target: Int?
            switch motion {
            case .left, .right:
                browseColumn = nil
                target = motion.horizontalTarget(from: selected, in: string as NSString)
            case .up, .down:
                guard let layoutManager, let textContainer, let caret = browseCaretRect(),
                      let line = motion.adjacentLine(from: selected.location, in: string,
                                                     layout: layoutManager, container: textContainer) else { return }
                let x = browseColumn ?? caret.minX
                browseColumn = x
                target = characterIndexForInsertion(at: NSPoint(x: x, y: line.midY + textContainerOrigin.y))
            }
            guard let target, (0...string.utf16.count).contains(target) else { return }
            let range = NSRange(location: target, length: 0)
            setSelectedRange(range)
            scrollRangeToVisible(range)
            coordinator?.selectionChanged(in: self)
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            browseColumn = nil
            if let offset = character(at: point) {
                if event.clickCount == 1, tapNoteLinkAt?(offset) == true || tapTaskAt?(offset) == true { return }
                if event.clickCount == 2, editBlockAt?(offset) == true { return }
                if event.clickCount == 2, let settings = coordinator?.settings, settings.prose?.isEditing == false,
                   event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
                    let caret = NSRange(location: characterIndexForInsertion(at: point), length: 0)
                    if settings.document.sourceSelection(for: caret) != nil {
                        setSelectedRange(caret)
                        settings.beginProseEditing(at: caret)
                        return
                    }
                }
            }
            doubleClickCharacter = event.clickCount == 2 ? character(at: point) : nil
            trackingMouseSelection = true
            super.mouseDown(with: event)
            trackingMouseSelection = false
            doubleClickCharacter = nil
            if event.clickCount == 1, selectedRange().length == 0,
               coordinator?.settings?.prose?.isEditing == false,
               event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty {
                let location = characterIndexForInsertion(at: point)
                if location <= string.utf16.count { setSelectedRange(NSRange(location: location, length: 0)) }
            }
            coordinator?.selectionChanged(in: self)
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
                add(String(appLocalized: "Translate Selection"), .translate(range), to: menu)
                add(String(appLocalized: "Read Selection"), .readSelection(range), to: menu)
            }
            add(String(appLocalized: "Read from Here"), .readFromHere(inside ? range.location : character), to: menu)
            return menu
        }

        private func character(at point: CGPoint) -> Int? {
            guard let layoutManager, let textContainer else { return nil }
            let local = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            return ReaderMarkdownTextView.character(at: local, in: string as NSString, layout: layoutManager,
                                                    container: textContainer)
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
        view.isEditable = prose?.isEditing == true
        view.isSelectable = true
        view.coordinator = context.coordinator
        if prose != nil {
            view.setAccessibilityIdentifier("MarkdownLivePreview")
            view.allowsUndo = false
            view.isRichText = false
            view.importsGraphics = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.smartInsertDeleteEnabled = false
        }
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
        let scroll = TableScrollView()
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

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.passageViewport.cancelPending()
    }

    func updateNSView(_ root: NSView, context: Context) {
        guard let view = (root as? NSScrollView)?.documentView as? TextView ?? root as? TextView else { return }
        let coordinator = context.coordinator
        let previous = coordinator.settings
        let needsRerender = needsRerender(from: previous)
        let passageChanged = passageFocus?.access != previous?.passageFocus?.access
        coordinator.settings = self
        view.configureNoteLinkPreview(enabled: makeNoteLinkPreview != nil && !noteLinks.isEmpty,
                                      changed: noteLinks != previous?.noteLinks || !document.source.utf8.elementsEqual(previous?.document.source.utf8 ?? "".utf8))
        view.perform = perform
        view.copyFormula = document.copyWithFormulas(in:)
        view.chineseWord = document.chineseWord(at:)
        view.editBlockAt = editBlockAt
        if noteLinks.isEmpty && openAICitation == nil {
            view.tapNoteLinkAt = nil
        } else {
            view.tapNoteLinkAt = { [weak view, weak coordinator] offset in
                guard let view, let settings = coordinator?.settings,
                      !view.hasMarkedText(), view.string.utf8.elementsEqual(settings.document.text.utf8) else { return false }
                return settings.tapCitation(at: offset) || settings.tapNoteLink(at: offset)
            }
        }
        if prose != nil {
            view.tapTaskAt = { [weak coordinator] offset in coordinator?.settings?.tapTask(at: offset) ?? false }
        } else {
            view.tapTaskAt = nil
        }
        view.proseUndo = prose?.isEditing == true ? prose?.undo : nil
        let mode = prose?.isEditing
        if previous?.prose?.isEditing != mode {
            Task { @MainActor [weak view, weak coordinator] in
                guard let view, let settings = coordinator?.settings, settings.prose?.isEditing == mode else { return }
                view.isEditable = mode == true
                view.needsDisplay = true
                guard mode != nil, let window = view.window else { return }
                if previous == nil, (window.firstResponder as? NSTextView)?.isFieldEditor == true { return }
                if window.firstResponder !== view { window.makeFirstResponder(view) }
                if mode == true { view.scrollRangeToVisible(view.selectedRange()) }
            }
        }
        guard !view.hasMarkedText() else { return }
        viewport?.firstVisible = { [weak view] document in
            guard let view, view.noteViewportText.utf8.elementsEqual(document.text.utf8) else { return nil }
            return view.firstVisibleNoteCharacter(accepts: document.isReadableNarrationCharacter)
        }
        noteViewport?.capture = { [weak view, weak coordinator] in
            guard let view, let settings = coordinator?.settings, let anchor = settings.noteSourceAnchor(in: view)
            else { return nil }
            return (Data(settings.document.source.utf8), anchor)
        }
        noteViewport?.commitMarkedText = { [weak view] in
            if let view, view.hasMarkedText() { view.unmarkText() }
        }
        let source = Data(document.source.utf8)
        let sameSource = coordinator.source == source
        if sameSource, !needsRerender, view.string == document.text {
            if coordinator.codeColors != codeColors, let storage = view.textStorage {
                colorCode(in: storage)
                coordinator.codeColors = codeColors
            }
            _ = restoreViewport(in: view, source: source, passageViewport: coordinator.passageViewport)
            return
        }
        let carried = sameSource && !passageChanged && noteViewport != nil ? previous?.noteSourceAnchor(in: view) : nil
        coordinator.source = source
        coordinator.codeColors = codeColors
        let fallback = sameSource ? view.selectedRange() : NSRange(location: 0, length: 0)
        let selection = restoredSelection(fallback: fallback)
        view.delegate = nil
        view.textStorage?.setAttributedString(renderedText())
        view.setSelectedRange(selection)
        view.delegate = coordinator
        coordinator.scheduleOverlays(in: view)
        if restoreViewport(in: view, source: source, passageViewport: coordinator.passageViewport) { return }
        if let carried {
            _ = view.restoreNoteViewport(carried.at(document.displayViewportOffset(at: carried.offset)))
            if document.revealedSource != nil, document.revealedSource != previous?.document.revealedSource,
               view.window?.firstResponder === view { view.scrollRangeToVisible(selection) }
        }
    }
}
#else
extension ReaderMarkdownTextView: UIViewRepresentable {
    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UITextPasteDelegate {
        var settings: ReaderMarkdownTextView?
        let passageViewport = ReaderNoteViewport()
        var source: Data?
        var codeColors: [ReaderCodeSnippet: [ReaderCodeToken]] = [:]
        private var proposed: InputChange?
        private var viewportBeforeReturn: CGPoint?
        private var pastedLineBreak: NSRange?
        private var overlayLayoutPending = false

        func scheduleOverlays(in view: UITextView) {
            guard settings?.overlayFramesChanged != nil, !overlayLayoutPending else { return }
            overlayLayoutPending = true
            Task { @MainActor [weak self, weak view] in
                guard let self else { return }
                overlayLayoutPending = false
                guard let view, let settings, let publish = settings.overlayFramesChanged else { return }
                publish(settings.overlayFrames { range in
                    guard let start = view.position(from: view.beginningOfDocument, offset: range.location),
                          let end = view.position(from: start, offset: range.length),
                          let textRange = view.textRange(from: start, to: end) else { return nil }
                    return view.firstRect(for: textRange).offsetBy(dx: -view.bounds.minX, dy: -view.bounds.minY)
                })
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if let view = scrollView as? UITextView { scheduleOverlays(in: view) }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            let isLineBreak = text.count == 1 && text.first?.isNewline == true
            proposed = InputChange(range: range, replacement: text, isReturnKey: isLineBreak && pastedLineBreak != range)
            viewportBeforeReturn = isLineBreak ? textView.contentOffset : nil
            pastedLineBreak = nil
            return true
        }

        func textPasteConfigurationSupporting(_ supporting: any UITextPasteConfigurationSupporting,
                                               combineItemAttributedStrings items: [NSAttributedString],
                                               for textRange: UITextRange) -> NSAttributedString {
            let combined = NSMutableAttributedString(string: "")
            for item in items { combined.append(item) }
            if let view = supporting as? UITextView, combined.string.count == 1, combined.string.first?.isNewline == true {
                let start = view.offset(from: view.beginningOfDocument, to: textRange.start)
                let end = view.offset(from: view.beginningOfDocument, to: textRange.end)
                let range = NSRange(start..<end)
                pastedLineBreak = range
                Task { @MainActor [weak self] in
                    if self?.pastedLineBreak == range { self?.pastedLineBreak = nil }
                }
            }
            return combined
        }

        func textViewDidChange(_ textView: UITextView) {
            if let view = textView as? TextView { commit(view) }
        }

        func commit(_ view: TextView) {
            guard var settings, settings.prose?.isEditing == true, view.markedTextRange == nil,
                  !settings.document.text.utf8.elementsEqual(view.text.utf8) else { return }
            view.clearPressedSelection()
            let change = proposed
            let returnOrigin = viewportBeforeReturn
            let result = settings.applyNativeText(view.text, proposed: change)
            proposed = nil
            viewportBeforeReturn = nil
            let selection: NSRange
            if let (projection, caret) = result {
                settings.updateProjection(projection)
                selection = NSRange(location: caret, length: 0)
                source = Data(projection.source.utf8)
                self.settings = settings
            } else {
                let location = min(change?.range.location ?? view.selectedRange.location, settings.document.text.utf16.count)
                selection = settings.restoredSelection(fallback: NSRange(location: location, length: 0))
            }
            let origin = returnOrigin ?? view.contentOffset
            view.delegate = nil
            view.attributedText = settings.renderedText()
            view.selectedRange = selection
            view.delegate = self
            if returnOrigin != nil { view.layoutManager.ensureLayout(for: view.textContainer) }
            view.setContentOffset(origin, animated: false)
            view.scrollRangeToVisible(selection)
            settings.reportSelection(selection)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            settings?.prose?.focusChanged?(true)
            selectionChanged(in: textView)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            settings?.prose?.focusChanged?(false)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            (textView as? TextView)?.updatePressedSelection()
            (textView as? TextView)?.updateBrowseCaret()
            selectionChanged(in: textView)
        }

        private func selectionChanged(in textView: UITextView) {
            guard let settings, textView.markedTextRange == nil,
                  textView.text.utf8.elementsEqual(settings.document.text.utf8) else { return }
            let selection = (textView as? TextView)?.noteSelection ?? textView.selectedRange
            settings.reportSelection(selection, editing: textView.isFirstResponder)
        }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content, url.scheme == ReaderAINoteInlineCitations.scheme {
                return citationAction(for: textItem, url: url, in: textView)
            }
            guard case .tag(ReaderMarkdownTextView.taskTag) = textItem.content else { return defaultAction }
            return taskAction(at: textItem.range.location)
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                      defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            if case .link(let url) = textItem.content, url.scheme == ReaderAINoteInlineCitations.scheme {
                guard let action = citationAction(for: textItem, url: url, in: textView) else { return nil }
                return .init(preview: nil, menu: UIMenu(children: [action]))
            }
            guard case .tag(ReaderMarkdownTextView.taskTag) = textItem.content else { return .init(menu: defaultMenu) }
            guard let action = taskAction(at: textItem.range.location) else { return nil }
            return .init(preview: nil, menu: UIMenu(children: [action]))
        }

        private func citationAction(for item: UITextItem, url: URL, in view: UITextView) -> UIAction? {
            let offset = item.range.location
            guard settings?.document.aiCitation(at: offset, url: url) != nil else { return nil }
            return UIAction(title: String(appLocalized: "Open Citation"), image: UIImage(systemName: "link")) { [weak self, weak view] _ in
                guard let view, let settings = self?.settings, view.markedTextRange == nil,
                      view.text.utf8.elementsEqual(settings.document.text.utf8) else { return }
                _ = settings.tapCitation(at: offset, url: url)
            }
        }

        private func taskAction(at offset: Int) -> UIAction? {
            guard let settings, let task = settings.task(at: offset), let toggle = settings.toggleTask else { return nil }
            let title = task.isChecked ? String(appLocalized: "Mark Incomplete") : String(appLocalized: "Mark Complete")
            return UIAction(title: title) { _ in toggle(task, settings.document.source) }
        }

        func textView(_ textView: UITextView, editMenuForTextInRanges ranges: [NSValue],
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let settings, let perform = settings.perform, ranges.count == 1, let range = ranges.first?.rangeValue,
                  let selection = settings.document.validRange(range) else { return nil }
            let commands = [
                UIAction(title: String(appLocalized: "Translate Selection"), image: UIImage(systemName: "translate")) { _ in
                    perform(.translate(range))
                },
                UIAction(title: String(appLocalized: "Read Selection"), image: UIImage(systemName: "text.cursor")) { _ in
                    perform(.readSelection(range))
                },
                UIAction(title: String(appLocalized: "Read from Here"), image: UIImage(systemName: "play")) { [weak textView] _ in
                    let start = (textView as? TextView)?.narrationPress?.start(in: selection) ?? selection.lowerBound
                    perform(.readFromHere(start))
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
        override func layoutSubviews() {
            super.layoutSubviews()
            updateBrowseCaret()
            coordinator?.scheduleOverlays(in: self)
            coordinator?.settings?.noteViewport?.layoutChanged()
            coordinator?.passageViewport.layoutChanged()
        }

        var copyFormula: ((NSRange) -> String?)?
        var chineseWord: ((Int) -> NSRange?)?
        var editBlockAt: ((Int) -> Bool)?
        var tapTaskAt: ((Int) -> Bool)?
        var tapNoteLinkAt: ((Int) -> Bool)?
        weak var coordinator: Coordinator?
        weak var proseUndo: UndoManager?
        private var pressedWord: NSRange?
        private var pressOrigin: CGPoint?
        private var selectionBeforePress: NSRange?
        private weak var wordPress: UILongPressGestureRecognizer?
        private(set) var narrationPress: ReaderNoteNarrationPress?
        private weak var blockTap: UITapGestureRecognizer?
        private weak var editTap: UITapGestureRecognizer?
        private var noteLinkTouch: ReaderNoteLinkTouch?
        private let browsingInputView = UIView(frame: .zero)
        private let browsingCaret = CALayer()
        private var browseOffset: Int?
        private var browseColumn: CGFloat?

        var noteSelection: NSRange {
            if coordinator?.settings?.prose?.isEditing == false, let browseOffset {
                return NSRange(location: browseOffset, length: 0)
            }
            return selectedRange
        }

        override var undoManager: UndoManager? { proseUndo == nil ? super.undoManager : nil }
        override var canBecomeFirstResponder: Bool { coordinator?.settings?.prose != nil || super.canBecomeFirstResponder }
        override var inputView: UIView? {
            get { coordinator?.settings?.prose?.isEditing == false ? browsingInputView : super.inputView }
            set { super.inputView = newValue }
        }

        override var keyCommands: [UIKeyCommand]? {
            guard let prose = coordinator?.settings?.prose else { return super.keyCommands }
            let mode = UIKeyCommand(input: prose.isEditing ? UIKeyCommand.inputEscape : "i",
                                    modifierFlags: [], action: #selector(changeProseMode(_:)))
            mode.wantsPriorityOverSystemBehavior = true
            var commands = [mode] + (super.keyCommands ?? []).filter {
                $0.input != mode.input || !$0.modifierFlags.isEmpty
            }
            if prose.isEditing {
                commands += [
                    UIKeyCommand(input: "z", modifierFlags: .command, action: #selector(undoProse)),
                    UIKeyCommand(input: "z", modifierFlags: [.command, .shift], action: #selector(redoProse))
                ]
            } else {
                for motion in BrowseMotion.allCases {
                    for input in [motion.rawValue, motion.arrowKey] {
                        let command = UIKeyCommand(input: input, modifierFlags: [], action: #selector(moveBrowseCaret(_:)))
                        command.wantsPriorityOverSystemBehavior = true
                        commands.append(command)
                    }
                }
            }
            return commands
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.count == 1, let key = presses.first?.key, key.keyCode == .keyboardEscape,
               key.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty,
               coordinator?.settings?.prose?.isEditing == true {
                setProseMode(editing: false)
                return
            }
            super.pressesBegan(presses, with: event)
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            updateBrowseCaret()
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let accepted = super.resignFirstResponder()
            updateBrowseCaret()
            return accepted
        }

        func updateBrowseCaret() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard coordinator?.settings?.prose?.isEditing == false,
                  let browseOffset, let position = position(from: beginningOfDocument, offset: browseOffset) else {
                browsingCaret.isHidden = true
                return
            }
            var frame = caretRect(for: position)
            guard frame.height > 0, !frame.isNull, !frame.isInfinite else {
                browsingCaret.isHidden = true
                return
            }
            frame.size.width = 2
            browsingCaret.frame = frame
            browsingCaret.backgroundColor = tintColor.cgColor
            browsingCaret.isHidden = false
        }

        override func caretRect(for position: UITextPosition) -> CGRect {
            var frame = super.caretRect(for: position)
            guard coordinator?.settings?.prose != nil, frame.height > 0, !frame.isNull, !frame.isInfinite else { return frame }

            let character = offset(from: beginningOfDocument, to: position)
            let layout = layoutManager
            let y = frame.midY - textContainerInset.top
            if let line = caretLine(at: character, near: y) {
                let range = layout.characterRange(forGlyphRange: line.glyphs, actualGlyphRange: nil)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                textStorage.enumerateAttribute(.font, in: range) { value, _, _ in
                    guard let font = value as? UIFont else { return }
                    ascent = max(ascent, font.ascender)
                    descent = min(descent, font.descender)
                }
                if ascent > 0 {
                    let baseline = textContainerInset.top + line.rect.minY + layout.location(forGlyphAt: line.glyphs.location).y
                    frame.origin.y = baseline - ascent
                    frame.size.height = ascent - descent
                    return frame
                }
            }
            let font = (typingAttributes[.font] as? UIFont) ?? font ?? UIFont.preferredFont(forTextStyle: .body)
            let height = font.ascender - font.descender
            frame.origin.y = frame.midY - height / 2
            frame.size.height = height
            return frame
        }

        private func caretLine(at character: Int, near y: CGFloat) -> (rect: CGRect, glyphs: NSRange)? {
            let layout = layoutManager
            // An insertion point at a wrap can belong to either adjacent line. Use the native caret's vertical position.
            if character == textStorage.length, layout.extraLineFragmentTextContainer === textContainer {
                let extra = layout.extraLineFragmentRect
                if (extra.minY..<extra.maxY).contains(y) { return nil }
            }
            var closest: (rect: CGRect, glyphs: NSRange)?
            var distance = CGFloat.infinity
            for index in [character - 1, character] where (0..<textStorage.length).contains(index) {
                let glyph = layout.glyphIndexForCharacter(at: index)
                guard glyph < layout.numberOfGlyphs else { continue }
                var glyphs = NSRange()
                let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &glyphs)
                let gap = max(rect.minY - y, y - rect.maxY, 0)
                if gap < distance {
                    closest = (rect, glyphs)
                    distance = gap
                }
            }
            return closest
        }

        func restoreBrowseCaret(at selection: NSRange, reset: Bool, show: Bool = false) {
            if reset || coordinator?.settings?.prose?.isEditing != false {
                browseOffset = nil
            } else if (show || browseOffset != nil), selection.length == 0 {
                browseOffset = selection.location
            }
            updateBrowseCaret()
        }

        private func setBrowseCaret(at offset: Int) {
            browseOffset = offset
            let selection = NSRange(location: offset, length: 0)
            selectedRange = selection
            coordinator?.settings?.reportSelection(selection)
            updateBrowseCaret()
        }

        @objc private func moveBrowseCaret(_ command: UIKeyCommand) {
            guard let settings = coordinator?.settings, settings.prose?.isEditing == false,
                  let key = command.input, let motion = BrowseMotion(key: key) else { return }
            let selected = noteSelection
            let target: Int?
            switch motion {
            case .left, .right:
                browseColumn = nil
                target = motion.horizontalTarget(from: selected, in: text as NSString)
            case .up, .down:
                guard let start = position(from: beginningOfDocument, offset: selected.location),
                      let line = motion.adjacentLine(from: selected.location, in: text,
                                                     layout: layoutManager, container: textContainer) else { return }
                let x = browseColumn ?? caretRect(for: start).minX
                browseColumn = x
                target = closestPosition(to: CGPoint(x: x, y: line.midY + textContainerInset.top))
                    .map { offset(from: beginningOfDocument, to: $0) }
            }
            guard let target, (0...text.utf16.count).contains(target) else { return }
            setBrowseCaret(at: target)
            scrollRangeToVisible(noteSelection)
        }

        override func unmarkText() {
            super.unmarkText()
            coordinator?.commit(self)
        }

        @objc private func undoProse() { proseUndo?.undo() }
        @objc private func redoProse() { proseUndo?.redo() }

        @objc private func changeProseMode(_ command: UIKeyCommand) {
            guard let prose = coordinator?.settings?.prose,
                  command.input == (prose.isEditing ? UIKeyCommand.inputEscape : "i") else { return }
            setProseMode(editing: !prose.isEditing)
        }

        private func setProseMode(editing: Bool) {
            if !editing, markedTextRange != nil { unmarkText() }
            guard let settings = coordinator?.settings, let prose = settings.prose, prose.isEditing != editing else { return }
            browseColumn = nil
            if markedTextRange == nil { settings.reportSelection(noteSelection) }
            prose.setEditing(editing)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { noteLinkTouch?.invalidate() }
            else { coordinator?.passageViewport.layoutChanged() }
        }

        func installWordSelection(offersLinkPreview: Bool) {
            browsingCaret.isHidden = true
            browsingCaret.zPosition = 1
            layer.addSublayer(browsingCaret)
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleWordPress(_:)))
            press.cancelsTouchesInView = false
            press.delegate = self
            addGestureRecognizer(press)
            wordPress = press
            let tap = UITapGestureRecognizer(target: self, action: #selector(editTappedBlock(_:)))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            addGestureRecognizer(tap)
            blockTap = tap
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(editDoubleTappedLine(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.delegate = self
            addGestureRecognizer(doubleTap)
            editTap = doubleTap
            if offersLinkPreview {
                let touch = ReaderNoteLinkTouch()
                touch.linkAt = { [weak self] point in self?.noteLinkHit(at: point) }
                touch.preview = { [weak self] hit in
                    guard let settings = self?.coordinator?.settings, settings.acceptsLinkHit(hit) else { return nil }
                    return settings.makeNoteLinkPreview?(hit.match, settings.document.source)
                }
                touch.open = { [weak self] hit in
                    guard let settings = self?.coordinator?.settings, settings.acceptsLinkHit(hit) else { return }
                    settings.openNoteLink?(hit.match, settings.document.source)
                }
                touch.install(on: self, tap: tap)
                noteLinkTouch = touch
            }
        }

        func configureNoteLinkPreview(enabled: Bool, changed: Bool) {
            noteLinkTouch?.enable(enabled)
            if changed { noteLinkTouch?.invalidate() }
        }

        private func noteLinkHit(at point: CGPoint) -> ReaderNoteLinkHit? {
            let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
            return coordinator?.settings?.linkHit(at: point, in: text as NSString, layout: layoutManager,
                                                  container: textContainer, origin: origin)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === editTap || other === editTap {
                return gestureRecognizer === blockTap || other === blockTap
            }
            guard let blockTap, blockTap.cancelsTouchesInView else { return true }
            return gestureRecognizer !== blockTap && other !== blockTap
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gestureRecognizer === editTap {
                return coordinator?.settings?.prose?.isEditing == false && noteLinkHit(at: touch.location(in: self)) == nil
            }
            if let blockTap, gestureRecognizer === blockTap {
                blockTap.cancelsTouchesInView = markedTextRange == nil && noteLinkHit(at: touch.location(in: self)) != nil
            }
            if gestureRecognizer === wordPress {
                selectionBeforePress = selectedRange
                narrationPress = nil
            }
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === editTap { return coordinator?.settings?.prose?.isEditing == false }
            if gestureRecognizer === blockTap {
                return editBlockAt != nil || tapTaskAt != nil || tapNoteLinkAt != nil
                    || coordinator?.settings?.prose?.isEditing == false
            }
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }

        func updatePressedSelection() {
            if let pressedWord, selectedRange != pressedWord { selectedRange = pressedWord }
            if pressOrigin == nil, narrationPress?.word != selectedRange { narrationPress = nil }
        }

        func clearPressedSelection() {
            pressedWord = nil
            pressOrigin = nil
            narrationPress = nil
        }

        @objc private func editTappedBlock(_ tap: UITapGestureRecognizer) {
            let point = tap.location(in: self)
            if isEditable, let settings = coordinator?.settings, markedTextRange == nil,
               text.utf8.elementsEqual(settings.document.text.utf8), let character = characterRange(at: point),
               selectionRects(for: character).contains(where: { $0.rect.contains(point) }),
               settings.tapCitation(at: offset(from: beginningOfDocument, to: character.start)) { return }
            let local = CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top)
            if let offset = ReaderMarkdownTextView.character(at: local, in: text as NSString, layout: layoutManager,
                                                               container: textContainer),
               tapNoteLinkAt?(offset) == true || tapTaskAt?(offset) == true || editBlockAt?(offset) == true {
                return
            }
            _ = placeBrowseCaret(at: point)
        }

        @objc private func editDoubleTappedLine(_ tap: UITapGestureRecognizer) {
            guard placeBrowseCaret(at: tap.location(in: self)) else { return }
            coordinator?.settings?.beginProseEditing(at: noteSelection)
        }

        @discardableResult
        private func placeBrowseCaret(at point: CGPoint) -> Bool {
            guard let settings = coordinator?.settings, settings.prose?.isEditing == false,
                  text.utf8.elementsEqual(settings.document.text.utf8),
                  let position = closestPosition(to: point) else { return false }
            browseColumn = nil
            let offset = offset(from: beginningOfDocument, to: position)
            if !isFirstResponder { becomeFirstResponder() }
            setBrowseCaret(at: offset)
            return true
        }

        @objc private func handleWordPress(_ press: UILongPressGestureRecognizer) {
            let location = press.location(in: self)
            switch press.state {
            case .began:
                let local = CGPoint(x: location.x - textContainerInset.left, y: location.y - textContainerInset.top)
                guard noteLinkHit(at: location) == nil, let settings = coordinator?.settings,
                      text.utf8.elementsEqual(settings.document.text.utf8),
                      let offset = ReaderMarkdownTextView.character(at: local, in: text as NSString,
                                                                    layout: layoutManager, container: textContainer),
                      let word = settings.document.narrationWord(at: offset), let before = selectionBeforePress,
                      let anchor = ReaderNoteNarrationPress(character: offset, word: word, previousSelection: before) else { return }
                browseOffset = nil
                updateBrowseCaret()
                pressOrigin = location
                narrationPress = anchor
                if attributedText.attribute(.link, at: offset, effectiveRange: nil) == nil {
                    pressedWord = chineseWord?(offset)
                    updatePressedSelection()
                }
            case .changed:
                if let pressOrigin, hypot(location.x - pressOrigin.x, location.y - pressOrigin.y) > press.allowableMovement {
                    pressedWord = nil
                    narrationPress = nil
                }
            case .ended:
                pressedWord = nil
                pressOrigin = nil
            case .failed, .cancelled:
                clearPressedSelection()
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
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        // Use the designated initializer so UIKit initializes the subclass's caret and input view.
        let view = TextView(frame: .zero, textContainer: container)
        view.installWordSelection(offersLinkPreview: makeNoteLinkPreview != nil)
        view.isEditable = prose?.isEditing == true
        view.isSelectable = true
        view.coordinator = context.coordinator
        if prose != nil {
            view.accessibilityIdentifier = "MarkdownLivePreview"
            view.smartQuotesType = .no
            view.smartDashesType = .no
            view.smartInsertDeleteType = .no
        }
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        view.pasteDelegate = context.coordinator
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

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        coordinator.passageViewport.cancelPending()
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.settings
        let needsRerender = needsRerender(from: previous)
        let passageChanged = passageFocus?.access != previous?.passageFocus?.access
        coordinator.settings = self
        if let view = view as? TextView {
            view.configureNoteLinkPreview(enabled: makeNoteLinkPreview != nil && !noteLinks.isEmpty,
                                          changed: noteLinks != previous?.noteLinks || !document.source.utf8.elementsEqual(previous?.document.source.utf8 ?? "".utf8))
            view.copyFormula = document.copyWithFormulas(in:)
            view.chineseWord = document.chineseWord(at:)
            view.editBlockAt = editBlockAt
            if noteLinks.isEmpty {
                view.tapNoteLinkAt = nil
            } else {
                view.tapNoteLinkAt = { [weak view, weak coordinator] offset in
                    guard let view, let settings = coordinator?.settings, view.markedTextRange == nil,
                          view.text.utf8.elementsEqual(settings.document.text.utf8),
                          let link = settings.noteLink(at: offset), let open = settings.openNoteLink else { return false }
                    view.resignFirstResponder()
                    open(link, settings.document.source)
                    return true
                }
            }
            if prose != nil {
                view.tapTaskAt = { [weak coordinator] offset in coordinator?.settings?.tapTask(at: offset) ?? false }
            } else {
                view.tapTaskAt = nil
            }
            view.proseUndo = prose?.isEditing == true ? prose?.undo : nil
        }
        let mode = prose?.isEditing
        let returningToBrowse = mode == false && previous?.prose?.isEditing == true
        if previous?.prose?.isEditing != mode {
            Task { @MainActor [weak view, weak coordinator] in
                guard let view, let settings = coordinator?.settings, settings.prose?.isEditing == mode else { return }
                view.isEditable = mode == true
                guard mode != nil, view.window != nil else { return }
                if view.isFirstResponder { view.reloadInputViews() }
                else { view.becomeFirstResponder() }
                let selection = settings.restoredSelection(fallback: view.selectedRange)
                (view as? TextView)?.restoreBrowseCaret(at: selection, reset: false, show: returningToBrowse)
                if mode == true { view.scrollRangeToVisible(view.selectedRange) }
            }
        }
        guard view.markedTextRange == nil else { return }
        viewport?.firstVisible = { [weak view] document in
            guard let view, view.noteViewportText.utf8.elementsEqual(document.text.utf8) else { return nil }
            return view.firstVisibleNoteCharacter(accepts: document.isReadableNarrationCharacter)
        }
        noteViewport?.capture = { [weak view, weak coordinator] in
            guard let view, let settings = coordinator?.settings, let anchor = settings.noteSourceAnchor(in: view)
            else { return nil }
            return (Data(settings.document.source.utf8), anchor)
        }
        noteViewport?.commitMarkedText = { [weak view] in
            if let view, view.markedTextRange != nil { view.unmarkText() }
        }
        let source = Data(document.source.utf8)
        let sameSource = coordinator.source == source
        if sameSource, !needsRerender, view.text == document.text {
            if coordinator.codeColors != codeColors {
                colorCode(in: view.textStorage)
                coordinator.codeColors = codeColors
            }
            _ = restoreViewport(in: view, source: source, passageViewport: coordinator.passageViewport)
            return
        }
        let carried = sameSource && !passageChanged && noteViewport != nil ? previous?.noteSourceAnchor(in: view) : nil
        coordinator.source = source
        coordinator.codeColors = codeColors
        let textView = view as? TextView
        let fallback = sameSource ? (textView?.noteSelection ?? view.selectedRange) : NSRange(location: 0, length: 0)
        let selection = restoredSelection(fallback: fallback)
        if !sameSource || !view.text.utf8.elementsEqual(document.text.utf8) { (view as? TextView)?.clearPressedSelection() }
        view.delegate = nil
        view.attributedText = renderedText()
        view.selectedRange = selection
        view.delegate = coordinator
        textView?.restoreBrowseCaret(at: selection, reset: !sameSource)
        coordinator.scheduleOverlays(in: view)
        if restoreViewport(in: view, source: source, passageViewport: coordinator.passageViewport) { return }
        if let carried {
            _ = view.restoreNoteViewport(carried.at(document.displayViewportOffset(at: carried.offset)))
            if document.revealedSource != nil, document.revealedSource != previous?.document.revealedSource,
               view.isFirstResponder { view.scrollRangeToVisible(selection) }
        }
    }
}
#endif
