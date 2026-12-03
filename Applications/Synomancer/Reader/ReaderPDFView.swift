import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct ReaderPDFView: View {
    let file: URL
    let book: ReaderBook
    let jump: ReaderBookmark?
    let library: ReaderLibrary
    let onLocation: (ReaderLocation, Bool, Bool) -> Void
    var initialLocation: ReaderLocation? = nil
    var bookmarkPanel: ReaderBookmarkPanel? = nil
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerControls) private var controls
    @Environment(\.readerPDFRevisionWrites) private var revisionWrites
    #if os(macOS)
    @Environment(\.readerPDFPane) private var pane
    @State private var navigationInput = ReaderPDFNavigationInput()
    @State private var reportedPageID: String?
    #endif
    @State private var pdfView = ReaderPDFNavigationView()
    @State private var document: PDFDocument?
    @State private var pageIndex = 0
    @State private var password = ""
    @State private var locked = false
    @State private var invalidPassword = false
    @State private var hasSignatureFields = false
    @State private var query = ""
    @State private var matches: [PDFSelection] = []
    @State private var isSearching = false
    @State private var textIndex = ReaderSearchSession()
    @State private var sidebarSection: ReaderSidebarSection?
    @State private var tools = ToolMode.read
    @State private var showingPageJump = false
    @State private var jumpHistory = ReaderPDFJumpHistory()
    @State private var mode = PDFDisplayMode.singlePageContinuous
    @State private var restoring = false
    @State private var marks: [ReaderPDFMark] = []
    @State private var renderedMarks: [String: PDFAnnotation] = [:]
    @State private var showingNote = false
    @State private var noteText = ""
    @State private var noteToEdit: ReaderPDFMark?
    @State private var textBoxDraft: ReaderPDFMark?
    @State private var drawTool: ReaderPDFDrawingTool?
    @State private var drawColor: ReaderPDFMark.Color = .blue
    @State private var drawingSamples: [CGPoint] = []
    @State private var pencilPagePoints: [CGPoint] = []
    @State private var drawingPage: String?
    @State private var signaturePaths: [[CGPoint]] = []
    @State private var showingSignature = false
    @State private var writingMarks = false
    @State private var queuedMarkAdds: [[ReaderPDFMarkEdit]] = []
    @State private var markUndo: [[ReaderPDFMarkEdit]] = []
    @State private var markRedo: [[ReaderPDFMarkEdit]] = []
    @State private var markFilter: ReaderPDFMark.Kind?
    @State private var selectedText = false
    @State private var exporting = false
    @State private var exportDocument: ReaderPDFExport?
    @State private var preparingPrint: Task<Void, Never>?
    @State private var presentingPrint = false
    @State private var exportingNotes = false
    @State private var notesExport: ReaderMarkdownNotes?
    @State private var operationError: String?
    @State private var revision: ReaderPDFRevision?
    @State private var revisions: [ReaderPDFRevision] = []
    @State private var pageIDs: [String] = []
    @State private var selectedPageIDs: Set<String> = []
    @State private var activePageID: String?
    @State private var savingRevision = false
    @State private var undoRevisions: [String?] = []
    @State private var redoRevisions: [String?] = []
    @State private var importingPDF = false
    @State private var splitExports: [ReaderPDFExport] = []
    @State private var exportingSplit = false
    @State private var hasForms = false
    @State private var recognizedLines: [ReaderPDFRecognizedLine] = []
    @State private var latestRecognition: [Int: [ReaderPDFRecognizedLine]] = [:]
    @State private var preparingSearchablePDF = false
    @State private var ocrTask: Task<Void, Never>?
    @State private var ocrProgress: Double?
    @State private var ocrQuery = ""
    @State private var choosingOCRRegion = false
    @State private var regionStart: CGPoint?
    @State private var regionEnd: CGPoint?

    private enum ToolMode: String, CaseIterable, Identifiable {
        case read, annotate, edit, fillAndSign, export
        var id: Self { self }
        var title: String {
            switch self {
            case .read: String(localized: "Read")
            case .annotate: String(localized: "Annotate")
            case .edit: String(localized: "Edit PDF")
            case .fillAndSign: String(localized: "Fill & Sign")
            case .export: String(localized: "Export")
            }
        }
    }

    private var documentFingerprint: String { revision?.file.fingerprint ?? book.id }

    private var canRecognize: Bool {
        document?.allowsCopying == true && document?.isEncrypted == false && !locked
    }

    private var canManagePages: Bool {
        !locked && !hasSignatureFields && document?.isEncrypted == false && document?.allowsDocumentAssembly == true
    }

    private var canAnnotate: Bool {
        !locked && !hasSignatureFields && document?.isEncrypted == false && document?.allowsCommenting == true
    }

    private var canPrint: Bool {
        isTabActive && !locked && !revisionIsBusy && !writingMarks && preparingPrint == nil && !presentingPrint
            && ReaderPDFPrintJob.isAvailable && document.map(ReaderPDFPrintJob.canPrint) == true
    }

    private var revisionIsBusy: Bool { savingRevision || revisionWrites?.contains(book.id) == true }

    #if os(macOS)
    private var printCommand: ReaderPrintKey.Value? {
        guard canPrint else { return nil }
        return { printPDF() }
    }
    #endif

    private var presentedDocument: some View {
        ReaderSidebarLayout(section: $sidebarSection, sections: sidebarSections) {
            documentView
        } panel: { section, didNavigate in
            sidebar(section, didNavigate: didNavigate)
        }
        .accessibilityAction(named: Text("Show or Hide Reading Controls")) {
            if isTabActive { controls?.toggle() }
        }
        #if os(macOS)
        .focusedSceneValue(\.readerPrint, printCommand)
        #endif
        .toolbar { readerToolbar }
        .sheet(isPresented: $showingPageJump) {
            if let document {
                let labels = (0..<document.pageCount).map { document.page(at: $0)?.label }
                ReaderPDFPageJumpView(labels: labels) { go(to: $0) }
                    .id(documentFingerprint)
            }
        }
        .sheet(isPresented: $showingSignature) {
            ReaderPDFSignatureView { paths in
                signaturePaths = paths
                beginDrawing(.signature)
            }
        }
        .alert(textBoxDraft != nil || noteToEdit?.kind == .textBox ? "Text Box" : "PDF Note", isPresented: $showingNote) {
            TextField("Note", text: $noteText)
            Button("Cancel", role: .cancel) { textBoxDraft = nil; noteToEdit = nil }
            Button("Save", action: saveNote)
        }
        .alert("PDF", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
            Button("OK", role: .cancel) { operationError = nil }
        } message: {
            Text(operationError ?? "")
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .pdf,
                      defaultFilename: book.title) { result in
            exportDocument = nil
            if case .failure(let error) = result { operationError = error.localizedDescription }
        }
        .fileExporter(isPresented: $exportingSplit, documents: splitExports, contentType: .pdf) { result in
            splitExports.removeAll()
            if case .failure(let error) = result { operationError = error.localizedDescription }
        }
        .fileExporter(isPresented: $exportingNotes, document: notesExport, contentType: ReaderMarkdownNotes.contentType,
                      defaultFilename: String(localized: "\(book.title) Notes.md")) { result in
            notesExport = nil
            if case .failure(let error) = result { operationError = error.localizedDescription }
        }
        .fileImporter(isPresented: $importingPDF, allowedContentTypes: [.pdf]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let data = try Data(contentsOf: url)
                guard let source = PDFDocument(data: data), let activePageID else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                performEdit(.insert(source, after: activePageID))
            } catch { operationError = error.localizedDescription }
        }
    }

    var body: some View {
        presentedDocument
        .task(id: book.pdfRevisionID) {
            let preferred = document == nil ? (initialLocation ?? book.location) : nil
            if document == nil { load() }
            if revision?.id != book.pdfRevisionID, !savingRevision {
                await reloadRevision(book.pdfRevisionID, keeping: preferred)
            }
            await refreshRevisions()
            await loadMarks()
            await loadRecognition()
        }
        .onChange(of: mode) { _, value in
            changePageLayout(to: value)
        }
        .onChange(of: jump) { _, value in
            if let position = value?.location { go(to: position) }
        }
        .onChange(of: isTabActive) { _, active in
            if !active {
                preparingPrint?.cancel()
                showingPageJump = false
                #if os(macOS)
                if let responder = pdfView.window?.firstResponder as? NSView, responder.isDescendant(of: pdfView) {
                    _ = pdfView.window?.makeFirstResponder(nil)
                }
                #else
                pdfView.endEditing(true)
                #endif
            }
            #if os(macOS)
            if active, pane != nil, let window = pdfView.window, window.isKeyWindow {
                let responder = window.firstResponder as? NSView
                if responder?.isDescendant(of: pdfView) != true { _ = window.makeFirstResponder(pdfView) }
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged, object: pdfView)) { _ in
            storeCurrentPage()
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewSelectionChanged, object: pdfView)) { _ in
            selectedText = !(pdfView.currentSelection?.string?.isEmpty ?? true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerPDFMarksChanged)) { event in
            if event.object as? String == book.id { Task { await loadMarks() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await loadMarks() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFDocumentDidFindMatch)) { event in
            guard event.object as? PDFDocument === document,
                  let result = event.userInfo?[PDFDocumentFoundSelectionKey] as? PDFSelection else { return }
            matches.append(result)
        }
        .onReceive(NotificationCenter.default.publisher(for: .PDFDocumentDidEndFind)) { event in
            if event.object as? PDFDocument === document { isSearching = false }
        }
        .onDisappear {
            document?.cancelFindString()
            textIndex.stop()
            ocrTask?.cancel()
            preparingPrint?.cancel()
        }
    }

    private var documentView: some View {
        Group {
            if locked {
                ContentUnavailableView {
                    Label("Password Required", systemImage: "lock")
                } actions: {
                    VStack {
                        SecureField("PDF password", text: $password)
                            .frame(maxWidth: 240)
                            .onSubmit(unlock)
                        Button("Unlock", action: unlock).disabled(password.isEmpty)
                        if invalidPassword { Text("Incorrect password").foregroundStyle(.red) }
                    }
                }
            } else if document == nil {
                ContentUnavailableView("Could Not Read PDF", systemImage: "doc")
            } else {
                platformPDFView.overlay { editingOverlay }
            }
        }
    }

    private var platformPDFView: ReaderPDFPlatformView {
        let toggleControls: (() -> Void)? = if isTabActive && drawTool == nil && !choosingOCRRegion, let controls {
            { [weak controls] in controls?.toggle() }
        } else { nil }
        #if os(macOS)
        return ReaderPDFPlatformView(view: pdfView, followLink: followInternalLink, toggleControls: toggleControls, pane: pane) {
            navigationInput.lastAction = .now
        }
        #else
        let receiver: ((ReaderPDFPencilEvent) -> Void)?
        if drawTool == .pencil { receiver = { event in pencilStroke(event) } }
        else { receiver = nil }
        return ReaderPDFPlatformView(view: pdfView, followLink: followInternalLink, toggleControls: toggleControls, onPencil: receiver)
        #endif
    }

    private var sidebarSections: [ReaderSidebarSection] {
        bookmarkPanel == nil ? [.contents, .annotations, .pages, .search] : ReaderSidebarSection.allCases
    }

    @ViewBuilder
    private func sidebar(_ section: ReaderSidebarSection, didNavigate: @escaping () -> Void) -> some View {
        switch section {
        case .contents: outline(didNavigate: didNavigate)
        case .bookmarks: bookmarkPanel?.content(afterSelection: didNavigate)
        case .annotations: marksPanel(didNavigate: didNavigate)
        case .pages:
            if let document {
                ReaderPDFPagesView(document: document, pageIDs: pageIDs, currentID: activePageID,
                                   canEdit: canManagePages, isSaving: revisionIsBusy, selection: $selectedPageIDs,
                                   open: { id in go(toID: id); didNavigate() },
                                   change: { performEdit($0) }, extract: extractPages)
                    .id(revision?.id)
            }
        case .search: searchPanel(didNavigate: didNavigate)
        }
    }

    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        if isTabActive, let document, !locked, controls?.hidden != true {
            ToolbarItem(placement: .principal) {
                Picker("PDF Tool Mode", selection: $tools) {
                    ForEach(ToolMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("PDFToolMode")
            }
            ToolbarItemGroup {
                ReaderSidebarToggle(section: $sidebarSection)
                Button("Search PDF", systemImage: "magnifyingglass") {
                    sidebarSection = sidebarSection == .search ? nil : .search
                }.keyboardShortcut("f")
                switch tools {
                case .read:
                    historyMenu
                    displayMenu
                case .annotate:
                    annotationMenu
                case .edit:
                    editingMenu
                    if canRecognize { ocrMenu }
                case .fillAndSign:
                    signMenu(document)
                case .export:
                    exportMenu(document)
                }
                Button("Previous Page", systemImage: "chevron.left") { navigate { pdfView.goToPreviousPage(nil) } }
                    .disabled(!pdfView.canGoToPreviousPage)
                Button("\(document.page(at: pageIndex)?.label ?? String(pageIndex + 1)) / \(document.pageCount)") {
                    showingPageJump = true
                }
                .accessibilityLabel("Go to page")
                Button("Next Page", systemImage: "chevron.right") { navigate { pdfView.goToNextPage(nil) } }
                    .disabled(!pdfView.canGoToNextPage)
            }
        }
    }

    private var historyMenu: some View {
        Menu("Jump History", systemImage: "arrow.turn.up.left") {
            Button("Go Back", systemImage: "arrow.left") { goThroughHistory(back: true) }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!jumpHistory.canGoBack)
            Button("Go Forward", systemImage: "arrow.right") { goThroughHistory(back: false) }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!jumpHistory.canGoForward)
        }
        .disabled(!jumpHistory.canGoBack && !jumpHistory.canGoForward)
    }

    private var displayMenu: some View {
        Menu("Page Display", systemImage: "rectangle.split.2x1") {
            Picker("Layout", selection: $mode) {
                Text("Single Page").tag(PDFDisplayMode.singlePage)
                Text("Continuous").tag(PDFDisplayMode.singlePageContinuous)
                Text("Two Pages").tag(PDFDisplayMode.twoUp)
            }
            Button("Fit Page") { changeZoom { pdfView.autoScales = true } }
            Button("Zoom In") { changeZoom { pdfView.zoomIn(nil) } }
            Button("Zoom Out") { changeZoom { pdfView.zoomOut(nil) } }
        }
    }

    private var annotationMenu: some View {
        Menu("Annotation Tools", systemImage: "highlighter") {
            Button("Show Annotations") { sidebarSection = .annotations }
            if canAnnotate {
                ForEach([ReaderPDFMark.Kind.highlight, .underline, .strikeOut, .note]) { kind in
                    Button(kind.name) { addMark(kind) }
                        .disabled(writingMarks || (kind != .note && !selectedText))
                }
                Menu("Drawing Tools") {
                    #if os(iOS)
                    Button(ReaderPDFDrawingTool.pencil.name) { beginDrawing(.pencil) }
                    #endif
                    ForEach([ReaderPDFDrawingTool.freehand, .rectangle, .ellipse, .arrow, .textBox]) { tool in
                        Button(tool.name) { beginDrawing(tool) }
                    }
                    Picker("Color", selection: $drawColor) {
                        ForEach(ReaderPDFMark.Color.allCases) { color in Text(color.name).tag(color) }
                    }
                }
                Button("Undo Annotation") { restoreMarkHistory(undo: true) }
                    .disabled(writingMarks || markUndo.isEmpty)
                Button("Redo Annotation") { restoreMarkHistory(undo: false) }
                    .disabled(writingMarks || markRedo.isEmpty)
            }
        }
    }

    private var editingMenu: some View {
        Menu("Page Editing", systemImage: "doc.on.doc") {
            Button("Page Thumbnails", systemImage: "rectangle.grid.2x2") { sidebarSection = .pages }
            if canManagePages {
                #if os(macOS)
                Button("Insert Pages from PDF") { importingPDF = true }.disabled(revisionIsBusy)
                Button("Split Before Current Page") { splitAtCurrentPage() }
                    .disabled(revisionIsBusy || pageIndex == 0)
                #endif
                Button("Undo PDF Edit") { selectHistory(undo: true) }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(undoRevisions.isEmpty || revisionIsBusy)
                Button("Redo PDF Edit") { selectHistory(undo: false) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(redoRevisions.isEmpty || revisionIsBusy)
            }
            if !revisions.isEmpty {
                Menu("Revisions") {
                    Button("Open Original") { selectRevision(nil) }
                        .disabled(revision == nil && book.pdfRevisionID == nil)
                    ForEach(revisions) { entry in
                        Button {
                            selectRevision(entry.id)
                        } label: {
                            Text(entry.createdAt, format: .dateTime.month().day().hour().minute().second())
                        }.disabled(entry.id == revision?.id)
                    }
                }.disabled(revisionIsBusy)
            }
        }
    }

    private func signMenu(_ document: PDFDocument) -> some View {
        Menu("Form and Signature Tools", systemImage: "signature") {
            Button("Save Form Changes") { performEdit(nil) }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!hasForms || !document.allowsFormFieldEntry || document.isEncrypted || hasSignatureFields || revisionIsBusy)
            Button("Add Handwritten Signature") { showingSignature = true }
                .disabled(!canAnnotate)
        }
    }

    private func exportMenu(_ document: PDFDocument) -> some View {
        Menu("Export and Print", systemImage: "square.and.arrow.up") {
            if preparingPrint != nil {
                Button("Cancel Preparing to Print", systemImage: "xmark") { preparingPrint?.cancel() }
            } else {
                Button("Print…", systemImage: "printer", action: printPDF).disabled(!canPrint)
            }
            Divider()
            Button("Export Original PDF") { exportOriginal() }
            if !document.isEncrypted && !hasSignatureFields {
                Button("Export PDF Copy") { prepareExport() }
                Button("Export Flattened Copy") { prepareExport(flattened: true) }
            }
            Button("Export Notes as Markdown") { exportNotes() }.disabled(marks.isEmpty)
        }
    }

    private func outline(didNavigate: @escaping () -> Void) -> some View {
        List {
            if let root = document?.outlineRoot {
                ForEach(0..<root.numberOfChildren, id: \.self) { index in
                    if let child = root.child(at: index) {
                        ReaderPDFOutlineItem(item: child) { target in
                            navigate(recordingJump: true) { pdfView.go(to: target) }
                            didNavigate()
                        }
                    }
                }
            } else {
                Text("This PDF has no table of contents.").foregroundStyle(.secondary)
            }
        }
    }

    private func searchPanel(didNavigate: @escaping () -> Void) -> some View {
        VStack {
            HStack {
                TextField("Search in PDF", text: $query).onSubmit(search)
                if isSearching || textIndex.isWorking {
                    Button("Cancel") {
                        document?.cancelFindString()
                        isSearching = false
                        textIndex.cancel()
                    }
                }
                Button("Search", action: search)
            }
            ReaderSearchStatus(session: textIndex)
            List {
                ForEach(textIndex.matches) { match in
                    Button {
                        revealSearchHit(match)
                        didNavigate()
                    } label: {
                        VStack(alignment: .leading) {
                            Text(match.excerpt).lineLimit(3)
                            if let label = document?.page(at: match.unit)?.label {
                                Text(label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                ForEach(Array(matches.enumerated()), id: \.offset) { _, match in
                    Button {
                        navigate(recordingJump: true) {
                            pdfView.setCurrentSelection(match, animate: false)
                            pdfView.go(to: match)
                        }
                        didNavigate()
                    } label: {
                        VStack(alignment: .leading) {
                            Text(match.string ?? String(localized: "Match")).lineLimit(2)
                            if let page = match.pages.first, let label = page.label {
                                Text(label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                let recognized = recognizedLines.filter { ReaderPDFRecognition.matches($0, query: ocrQuery) }
                if !recognized.isEmpty {
                    Section("Scan Recognition") {
                        ForEach(recognized.prefix(500)) { line in
                            ocrResult(line, navigate: didNavigate)
                        }
                    }
                }
            }
        }
        .padding()
    }

    private var ocrMenu: some View {
        Menu("Scan Recognition", systemImage: "text.viewfinder") {
            if let fraction = ocrProgress {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                Button("Cancel Recognition", role: .cancel) { ocrTask?.cancel() }
            } else {
                Button("Recognize Current Page") {
                    if let activePageID { recognize([activePageID]) }
                }.disabled(activePageID == nil)
                Button("Recognize Selected Pages") {
                    recognize(selectedPageIDs)
                }.disabled(selectedPageIDs.isEmpty)
                Button("Recognize Page Region") {
                    choosingOCRRegion = true
                    regionStart = nil
                    regionEnd = nil
                }.disabled(activePageID == nil)
                Button("Recognize Entire PDF") { recognize(Set(pageIDs)) }
            }
            Button("View Recognized Text", action: openRecognizedText).disabled(recognizedLines.isEmpty)
            if !hasSignatureFields {
                Button("Export Last Recognition as Searchable PDF") { prepareSearchableExport() }
                    .disabled(latestRecognition.isEmpty || ocrTask != nil || preparingSearchablePDF)
            }
        }
    }

    private func openRecognizedText() {
        document?.cancelFindString()
        isSearching = false
        query = ""
        ocrQuery = ""
        matches.removeAll()
        textIndex.search("")
        sidebarSection = .search
    }

    private func ocrResult(_ line: ReaderPDFRecognizedLine, navigate onNavigate: @escaping () -> Void) -> some View {
        Button {
            guard let index = pageIDs.firstIndex(of: line.pageID), let page = document?.page(at: index) else { return }
            navigate(recordingJump: true) { pdfView.go(to: line.bounds, on: page) }
            onNavigate()
        } label: {
            VStack(alignment: .leading) {
                Text(line.text).lineLimit(3)
                if let index = pageIDs.firstIndex(of: line.pageID) {
                    Text("OCR · Page \(index + 1)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .contextMenu {
            Button("Copy Text") {
                #if os(macOS)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(line.text, forType: .string)
                #else
                UIPasteboard.general.string = line.text
                #endif
            }
            if document?.allowsCommenting == true && !hasSignatureFields {
                Button("Highlight Text") {
                    guard let index = pageIDs.firstIndex(of: line.pageID) else { return }
                    persist([ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: line.pageID,
                                           bounds: line.bounds, kind: .highlight, contents: line.text)])
                }
            }
        }
    }

    private var ocrRegionPicker: some View {
        GeometryReader { _ in
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.16)
                    .contentShape(.rect)
                    .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .local)
                        .onChanged { event in
                            regionStart = event.startLocation
                            regionEnd = event.location
                        }.onEnded { event in
                            chooseRegion(from: event.startLocation, to: event.location)
                        })
                if let regionStart, let regionEnd {
                    let rect = rectangle(from: regionStart, to: regionEnd)
                    Rectangle().stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
                Button("Cancel Region Selection") { choosingOCRRegion = false }
                    .buttonStyle(.borderedProminent).padding()
            }
        }
    }

    @ViewBuilder
    private var editingOverlay: some View {
        if choosingOCRRegion {
            ocrRegionPicker
        } else if let drawTool {
            let color: Color = switch drawColor {
            case .black: .black
            case .blue: .blue
            case .red: .red
            case .green: .green
            }
            ReaderPDFDrawingView(tool: drawTool, color: drawTool == .signature ? .black : color,
                                 samples: drawingSamples, update: appendDrawingPoint,
                                 finish: { point in appendDrawingPoint(point); submitDrawing() }, cancel: endDrawing)
        }
    }

    private func marksPanel(didNavigate: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("Annotation Type", selection: $markFilter) {
                Text("All Annotations").tag(nil as ReaderPDFMark.Kind?)
                ForEach(ReaderPDFMark.Kind.allCases.filter { kind in marks.contains { $0.kind == kind } }) { kind in
                    Text(kind.name).tag(Optional(kind))
                }
            }.padding([.top, .horizontal], 10)
            List(marks.filter { markFilter == nil || $0.kind == markFilter }
                .sorted { ($0.pageIndex, $0.createdAt) < ($1.pageIndex, $1.createdAt) }) { mark in
                Button {
                    if let index = ReaderPDFAnchor.index(in: pageIDs, id: mark.pageID, legacyIndex: mark.pageIndex) {
                        go(to: index)
                        didNavigate()
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(mark.contents.isEmpty ? mark.kind.name : mark.contents).lineLimit(3)
                        if let index = ReaderPDFAnchor.index(in: pageIDs, id: mark.pageID, legacyIndex: mark.pageIndex) {
                            Text("Page \(index + 1) · \(mark.kind.name)")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Page Removed").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .contextMenu {
                    if mark.kind.hasEditableText {
                        Button("Edit Annotation Text") {
                            noteToEdit = mark
                            noteText = mark.contents
                            didNavigate()
                            showingNote = true
                        }
                        .disabled(writingMarks)
                    }
                    if mark.kind != .signature {
                        Menu("Color") {
                            ForEach(ReaderPDFMark.Color.allCases) { color in
                                Button(color.name) {
                                    var updated = mark
                                    updated.color = color
                                    persist([updated], replacing: mark)
                                }
                            }
                        }
                        .disabled(writingMarks)
                    }
                    Button("Remove Annotation", role: .destructive) {
                        commitMarkEdits([ReaderPDFMarkEdit(before: mark, after: nil)])
                    }.disabled(writingMarks)
                }
            }
        }
    }

    private func load() {
        guard let value = PDFDocument(url: file) else { return }
        document = value
        locked = value.isLocked
        if !locked { showDocument(value, source: file, revision: nil, preferred: initialLocation ?? book.location) }
    }

    private func unlock() {
        guard let document else { return }
        let success = document.unlock(withPassword: password)
        password = ""
        invalidPassword = !success
        if success {
            locked = false
            showDocument(document, source: file, revision: nil, preferred: initialLocation ?? book.location)
        }
    }

    private func showDocument(_ document: PDFDocument, source: URL, revision: ReaderPDFRevision?,
                              preferred: ReaderLocation?) {
        endDrawing()
        restoring = true
        let scale = pdfView.document != nil && !pdfView.autoScales ? pdfView.scaleFactor : nil
        #if os(macOS)
        navigationInput.lastAction = nil
        reportedPageID = nil
        #endif
        self.document?.cancelFindString()
        self.revision = revision
        self.document = document
        pageIDs = revision?.pages ?? ReaderPDFAnchor.originalPages(count: document.pageCount)
        jumpHistory.retainPages(pageIDs)
        selectedPageIDs.formIntersection(Set(pageIDs))
        renderedMarks.removeAll()
        marks.removeAll()
        matches.removeAll()
        isSearching = false
        if !document.isEncrypted && document.allowsCopying {
            let pages = ReaderPDFSearchPages(file: source)
            let corpus = ReaderSearchDocument(bookID: book.id, fingerprint: documentFingerprint, format: .pdf,
                                              generation: book.generation.number)
            textIndex.open(.init(document: corpus, unitCount: document.pageCount, library: library) { index in
                try await pages.passages(on: index)
            })
        } else {
            textIndex.stop()
        }
        ocrTask?.cancel()
        recognizedLines.removeAll()
        latestRecognition.removeAll()
        hasSignatureFields = ReaderPDFEditing.isProtected(document)
        hasForms = (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains {
                $0.widgetFieldType == .text || $0.widgetFieldType == .choice || $0.widgetFieldType == .button
            } ?? false
        }
        pdfView.prepareNavigation {
            pdfView.applyReaderPageLayout(mode)
            pdfView.document = document
            if let scale {
                pdfView.autoScales = false
                pdfView.scaleFactor = min(pdfView.maxScaleFactor, max(pdfView.minScaleFactor, scale))
            } else {
                pdfView.autoScales = true
            }
        }
        let index = preferred.flatMap {
            ReaderPDFAnchor.index(in: pageIDs, id: $0.pdfPageID, legacyIndex: $0.pageIndex)
        }
        go(to: index ?? preferred?.pageIndex ?? 0)
        storeCurrentPage()
        restoring = false
    }

    private func changePageLayout(to layout: PDFDisplayMode) {
        restoring = true
        defer { restoring = false }
        #if os(macOS)
        navigationInput.lastAction = nil
        #endif
        pdfView.prepareNavigation { pdfView.applyReaderPageLayout(layout) }
        storeCurrentPage()
    }

    private func changeZoom(_ action: () -> Void) {
        restoring = true
        defer { restoring = false }
        #if os(macOS)
        navigationInput.lastAction = nil
        #endif
        pdfView.prepareNavigation(action)
        storeCurrentPage()
    }

    private func navigate(recordingJump: Bool = false, _ action: () -> Void) {
        let origin = recordingJump && !restoring ? currentViewport() : nil
        #if os(macOS)
        if !restoring { navigationInput.lastAction = .now }
        #endif
        pdfView.prepareNavigation(action)
        storeCurrentPage()
        if let origin, let destination = currentViewport() {
            jumpHistory.record(from: origin, to: destination)
        }
    }

    private func go(to index: Int) {
        guard let document, document.pageCount > 0,
              let page = document.page(at: min(max(index, 0), document.pageCount - 1)) else { return }
        navigate(recordingJump: true) { pdfView.go(to: page) }
    }

    private func followInternalLink(_ destination: PDFDestination) {
        navigate(recordingJump: true) { pdfView.go(to: destination) }
    }

    private func currentViewport() -> ReaderPDFJumpHistory.Viewport? {
        let destination = pdfView.currentDestination
        guard let page = pdfView.currentPage, let document else { return nil }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return nil }
        let point = destination?.page === page ? destination?.point : nil
        let knownPoint = point.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil }
        return .init(pageID: pageIDs[index], point: knownPoint, scroll: pdfView.scrollPosition(fingerprint: documentFingerprint))
    }

    private func goThroughHistory(back: Bool) {
        guard let current = currentViewport() else { return }
        let target = back ? jumpHistory.goBack(from: current) : jumpHistory.goForward(from: current)
        guard let target, let index = pageIDs.firstIndex(of: target.pageID), let page = document?.page(at: index)
        else { return }
        navigate {
            if let scroll = target.scroll, pdfView.restoreScroll(scroll, fingerprint: documentFingerprint) { return }
            if let point = target.point {
                let bounds = page.bounds(for: pdfView.displayBox)
                let clamped = CGPoint(x: min(max(point.x, bounds.minX), bounds.maxX),
                                      y: min(max(point.y, bounds.minY), bounds.maxY))
                pdfView.go(to: PDFDestination(page: page, at: clamped))
            }
            if target.point == nil || pdfView.currentPage !== page { pdfView.go(to: page) }
        }
    }

    private func go(toID id: String) {
        if let index = pageIDs.firstIndex(of: id) { go(to: index) }
    }

    private func go(to position: ReaderLocation) {
        guard let index = ReaderPDFAnchor.index(in: pageIDs, id: position.pdfPageID, legacyIndex: position.pageIndex)
        else {
            operationError = String(localized: "That page was removed from the current PDF revision.")
            return
        }
        go(to: index)
    }

    private func storeCurrentPage() {
        guard let document, let page = pdfView.currentPage else { return }
        let index = document.index(for: page)
        guard pageIDs.indices.contains(index) else { return }
        pageIndex = index
        activePageID = pageIDs[index]
        let fraction = Double(index + 1) / Double(max(document.pageCount, 1))
        var userNavigation = !restoring
        #if os(macOS)
        let changed = reportedPageID != pageIDs[index]
        reportedPageID = pageIDs[index]
        if pane != nil {
            let isRecentInput = navigationInput.lastAction.map { $0.duration(to: .now) < .milliseconds(500) } ?? false
            userNavigation = userNavigation && changed && isRecentInput
        }
        #endif
        onLocation(ReaderLocation(pageIndex: index, pdfPageID: pageIDs[index], progression: fraction),
                   index + 1 == document.pageCount, userNavigation)
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        ocrQuery = text
        document?.cancelFindString()
        matches.removeAll()
        if textIndex.unitCount > 0 {
            isSearching = false
            textIndex.search(text)
        } else {
            isSearching = !text.isEmpty
            if !text.isEmpty { document?.beginFindString(text, withOptions: [.caseInsensitive]) }
        }
    }

    private func revealSearchHit(_ match: ReaderSearchHit) {
        guard let page = document?.page(at: match.unit) else { return }
        let range = match.range
        let selection = range.location >= 0 && range.length > 0 && NSMaxRange(range) <= page.numberOfCharacters
            ? page.selection(for: range) : nil
        navigate(recordingJump: true) {
            if let selection, let text = selection.string,
               ReaderSearchText.normalize(text) == ReaderSearchText.normalize(match.match) {
                pdfView.setCurrentSelection(selection, animate: false)
                pdfView.go(to: selection)
            } else {
                pdfView.go(to: page)
            }
        }
    }

    private func rectangle(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
    }

    private func chooseRegion(from start: CGPoint, to end: CGPoint) {
        choosingOCRRegion = false
        defer { regionStart = nil; regionEnd = nil }
        guard let activePageID, let page = pdfView.currentPage else { return }
        let region = pdfView.convert(rectangle(from: viewPoint(start), to: viewPoint(end)), to: page)
            .intersection(page.bounds(for: .cropBox))
        if !region.isNull && !region.isEmpty { recognize([activePageID], region: region) }
    }

    private func viewPoint(_ point: CGPoint) -> CGPoint {
        #if os(macOS)
        return pdfView.isFlipped ? point : CGPoint(x: point.x, y: pdfView.bounds.height - point.y)
        #else
        return point
        #endif
    }

    private func loadRecognition() async {
        guard canRecognize else { return }
        let fingerprint = documentFingerprint
        do {
            let lines = try await library.cachedPDFRecognition(fingerprint)
            guard fingerprint == documentFingerprint, !Task.isCancelled else { return }
            recognizedLines = lines
        } catch { operationError = error.localizedDescription }
    }

    private func recognize(_ ids: Set<String>, region: CGRect? = nil) {
        guard canRecognize, ocrTask == nil else { return }
        let targets = pageIDs.enumerated().compactMap { index, id in
            ids.contains(id) ? ReaderPDFRecognitionTarget(pageID: id, index: index, region: region) : nil
        }
        guard !targets.isEmpty else { return }
        let fingerprint = documentFingerprint
        let revision = self.revision
        ocrProgress = 0
        ocrTask = Task {
            defer { ocrTask = nil; ocrProgress = nil }
            do {
                var batch: [Int: [ReaderPDFRecognizedLine]] = [:]
                let source: URL
                if let revision { source = try await library.file(for: revision) }
                else { source = file }
                for (index, target) in targets.enumerated() {
                    try Task.checkCancellation()
                    let worker = Task.detached(priority: .userInitiated) {
                        try ReaderPDFRecognition.recognize(
                            source: source, target: target, languages: ReaderPDFRecognition.preferredLanguages)
                    }
                    let lines = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: { worker.cancel() }
                    guard fingerprint == documentFingerprint else { return }
                    try Task.checkCancellation()
                    recognizedLines = try await library.savePDFRecognition(lines, fingerprint: fingerprint)
                    if !lines.isEmpty { batch[target.index] = lines }
                    ocrProgress = Double(index + 1) / Double(targets.count)
                }
                latestRecognition = batch
                if !recognizedLines.isEmpty { openRecognizedText() }
            } catch is CancellationError {
                return
            } catch { operationError = error.localizedDescription }
        }
    }

    private func beginDrawing(_ tool: ReaderPDFDrawingTool) {
        guard canAnnotate else { return }
        clearDrawingSamples()
        choosingOCRRegion = false
        drawTool = tool
        if tool != .signature { signaturePaths.removeAll() }
        pdfView.clearSelection()
    }

    private func endDrawing() {
        drawTool = nil
        signaturePaths.removeAll()
        clearDrawingSamples()
    }

    private func clearDrawingSamples() {
        drawingPage = nil
        drawingSamples.removeAll(keepingCapacity: true)
        pencilPagePoints.removeAll(keepingCapacity: true)
    }

    private func appendDrawingPoint(_ point: CGPoint) {
        guard let document else { return }
        if drawingPage == nil {
            guard let page = pdfView.page(for: viewPoint(point), nearest: false) else { return }
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { return }
            drawingPage = pageIDs[index]
        }
        if drawingSamples.count >= ReaderPDFMark.maximumPathPoints {
            drawingSamples = ReaderPDFStrokeGeometry.sampled(drawingSamples, maximum: 1_024)
        }
        if drawingSamples.last != point { drawingSamples.append(point) }
    }

    #if os(iOS)
    private func pencilStroke(_ event: ReaderPDFPencilEvent) {
        guard drawTool == .pencil else { return }
        let points: [CGPoint]
        let finished: Bool
        switch event {
        case .sample(let positions): points = positions; finished = false
        case .end(let positions): points = positions; finished = true
        case .cancel: clearDrawingSamples(); return
        }
        for point in points {
            appendDrawingPoint(point)
            guard let drawingPage, let index = pageIDs.firstIndex(of: drawingPage),
                  let page = document?.page(at: index) else { continue }
            let pagePoint = pdfView.convert(point, to: page)
            if pencilPagePoints.count >= ReaderPDFMark.maximumPathPoints {
                pencilPagePoints = ReaderPDFStrokeGeometry.sampled(pencilPagePoints, maximum: 1_024)
            }
            if pencilPagePoints.last != pagePoint { pencilPagePoints.append(pagePoint) }
        }
        if finished { submitDrawing() }
    }
    #endif

    private func submitDrawing() {
        defer { clearDrawingSamples() }
        guard canAnnotate, let drawTool, let drawingPage,
              let index = pageIDs.firstIndex(of: drawingPage), let page = document?.page(at: index),
              let start = drawingSamples.first, let end = drawingSamples.last else { return }
        let crop = page.bounds(for: .cropBox)
        let viewBounds = rectangle(from: start, to: end)
        let pageBounds = pdfView.convert(rectangle(from: viewPoint(start), to: viewPoint(end)), to: page)
        let paths: [[CGPoint]]?
        let bounds: CGRect
        func clamped(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(max(point.x, crop.minX), crop.maxX), y: min(max(point.y, crop.minY), crop.maxY))
        }
        switch drawTool {
        case .pencil, .freehand, .arrow, .signature:
            let rawPaths: [[CGPoint]]
            switch drawTool {
            case .pencil: rawPaths = [pencilPagePoints]
            case .freehand: rawPaths = [drawingSamples.map { pdfView.convert(viewPoint($0), to: page) }]
            case .arrow: rawPaths = [[pdfView.convert(viewPoint(start), to: page),
                                      pdfView.convert(viewPoint(end), to: page)]]
            case .signature:
                guard viewBounds.width >= 12, viewBounds.height >= 8,
                      let fitted = ReaderPDFStrokeGeometry.fit(signaturePaths, inside: viewBounds) else { return }
                rawPaths = fitted.map { $0.map { pdfView.convert(viewPoint($0), to: page) } }
            default: return
            }
            let strokes = rawPaths.map { $0.map(clamped) }
            let trace = ReaderPDFStrokeGeometry.bounds(of: strokes)
            guard !trace.isNull, max(trace.width, trace.height) >= 0.5 else { return }
            let padding: CGFloat = drawTool == .arrow ? 10 : 3
            bounds = trace.insetBy(dx: -padding, dy: -padding).intersection(crop)
            paths = strokes
        case .rectangle, .ellipse, .textBox:
            bounds = pageBounds.intersection(crop)
            guard bounds.width >= 4, bounds.height >= 4 else { return }
            if drawTool == .textBox, (bounds.width < 16 || bounds.height < 14) { return }
            paths = nil
        }
        let mark = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: drawingPage, bounds: bounds,
                                 kind: drawTool.kind, contents: "", color: drawTool == .signature ? .black : drawColor,
                                 paths: paths)
        guard mark.hasValidGeometry else { return }
        if drawTool == .textBox {
            endDrawing()
            noteToEdit = nil
            textBoxDraft = mark
            noteText = ""
            showingNote = true
        } else {
            if drawTool != .pencil && drawTool != .freehand { endDrawing() }
            persist([mark])
        }
    }

    private func addMark(_ kind: ReaderPDFMark.Kind) {
        guard let document, canAnnotate else { return }
        endDrawing()
        if kind == .note {
            textBoxDraft = nil
            noteToEdit = nil
            noteText = ""
            showingNote = true
            return
        }
        guard let selection = pdfView.currentSelection else { return }
        let new = selection.selectionsByLine().flatMap { line in
            line.pages.compactMap { page -> ReaderPDFMark? in
                let bounds = line.bounds(for: page)
                let index = document.index(for: page)
                guard pageIDs.indices.contains(index), !bounds.isNull, !bounds.isEmpty else { return nil }
                return ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index], bounds: bounds, kind: kind,
                                     contents: line.string ?? "")
            }
        }
        persist(new)
        pdfView.clearSelection()
    }

    private func saveNote() {
        let text = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { noteToEdit = nil; textBoxDraft = nil }
        guard !text.isEmpty, canAnnotate else { return }
        let contents = String(text.prefix(4_000))
        let existing = noteToEdit ?? textBoxDraft
        let fontSize: CGFloat?
        if let existing, existing.kind == .textBox {
            guard let size = ReaderPDFAnnotations.textSize(for: contents, in: existing.bounds) else {
                operationError = ReaderFailure.pdfTextBoxOverflow.localizedDescription
                return
            }
            fontSize = size
        } else { fontSize = nil }
        if let original = noteToEdit {
            var note = original
            note.contents = contents
            note.fontSize = fontSize
            persist([note], replacing: original)
        } else if var draft = textBoxDraft {
            draft.contents = contents
            draft.fontSize = fontSize
            persist([draft])
        } else {
            guard let page = pdfView.currentPage, let document else { return }
            let pageBounds = page.bounds(for: .cropBox)
            let noteBounds = CGRect(x: pageBounds.midX - 12, y: pageBounds.midY - 12, width: 24, height: 24)
            let index = document.index(for: page)
            guard pageIDs.indices.contains(index) else { return }
            let note = ReaderPDFMark(bookID: book.id, pageIndex: index, pageID: pageIDs[index],
                                     bounds: noteBounds, kind: .note, contents: contents)
            persist([note])
        }
    }

    private func persist(_ changes: [ReaderPDFMark], replacing original: ReaderPDFMark? = nil) {
        commitMarkEdits(changes.map { ReaderPDFMarkEdit(before: original, after: $0) })
    }

    private func commitMarkEdits(_ edits: [ReaderPDFMarkEdit], fromHistory undo: Bool? = nil) {
        guard canAnnotate, !edits.isEmpty else { return }
        if writingMarks {
            if undo == nil, edits.allSatisfy({ $0.before == nil }) { queuedMarkAdds.append(edits) }
            return
        }
        writingMarks = true
        Task {
            defer {
                writingMarks = false
                if !queuedMarkAdds.isEmpty {
                    let next = queuedMarkAdds.removeFirst()
                    commitMarkEdits(next)
                }
            }
            do {
                try await library.applyPDFMarkEdits(edits, for: book.id, expectedGeneration: book.generation.number)
                switch undo {
                case true?:
                    if let saved = markUndo.popLast() { markRedo.append(saved) }
                case false?:
                    if let saved = markRedo.popLast() { markUndo.append(saved) }
                case nil:
                    if markUndo.count == 100 { markUndo.removeFirst() }
                    markUndo.append(edits)
                    markRedo.removeAll()
                }
                await loadMarks()
                announceMarks()
            } catch {
                if case ReaderFailure.pdfMarkChanged = error {
                    if undo == true { markUndo.removeLast() }
                    if undo == false { markRedo.removeLast() }
                    await loadMarks()
                }
                operationError = error.localizedDescription
            }
        }
    }

    private func restoreMarkHistory(undo: Bool) {
        guard let edits = (undo ? markUndo : markRedo).last else { return }
        commitMarkEdits(undo ? edits.reversed().map(\.inverse) : edits, fromHistory: undo)
    }

    private func announceMarks() {
        NotificationCenter.default.post(name: .readerPDFMarksChanged, object: book.id)
        ReaderCloudController.shared.requestSync()
    }

    private func loadMarks() async {
        guard let document, !document.isEncrypted else { return }
        do {
            let updated = try await library.pdfMarks(for: book.id)
            guard self.document === document, marks != updated else { return }
            for (_, annotation) in renderedMarks { annotation.page?.removeAnnotation(annotation) }
            renderedMarks.removeAll()
            marks = updated
            if let markFilter, !marks.contains(where: { $0.kind == markFilter }) { self.markFilter = nil }
            for mark in marks {
                guard let index = ReaderPDFAnchor.index(in: pageIDs, id: mark.pageID, legacyIndex: mark.pageIndex),
                      let page = document.page(at: index),
                      let annotation = ReaderPDFAnnotations.annotation(for: mark) else { continue }
                page.addAnnotation(annotation)
                renderedMarks[mark.id] = annotation
            }
        } catch { operationError = error.localizedDescription }
    }

    private func prepareExport(flattened: Bool = false) {
        guard let document, !document.isEncrypted, !hasSignatureFields,
              let representation = document.dataRepresentation(
                options: flattened ? [PDFDocumentWriteOption.burnInAnnotationsOption: true] : [:]) else {
            operationError = String(localized: "Could not prepare a valid PDF copy.")
            return
        }
        let bytes = ReaderPDFExportData.normalized(representation)
        guard PDFDocument(data: bytes)?.pageCount == document.pageCount else {
            operationError = String(localized: "Could not prepare a valid PDF copy.")
            return
        }
        exportDocument = ReaderPDFExport(data: bytes)
        exporting = true
    }

    private func printPDF() {
        guard canPrint, let document else { return }
        finishFormEditing()
        preparingPrint = Task {
            defer { preparingPrint = nil }
            do {
                await loadMarks()
                try Task.checkCancellation()
                guard self.document === document else { throw ReaderFailure.pdfRevisionChanged }
                let job = try ReaderPDFPrintJob(title: book.title)
                try await job.prepare(document)
                guard self.document === document, !revisionIsBusy, !writingMarks else {
                    throw ReaderFailure.pdfRevisionChanged
                }
                try Task.checkCancellation()
                presentingPrint = true
                try job.present(from: pdfView) { error in
                    presentingPrint = false
                    if let error { operationError = error.localizedDescription }
                }
            } catch is CancellationError {
                return
            } catch {
                presentingPrint = false
                operationError = error.localizedDescription
            }
        }
    }

    private func exportOriginal() {
        do {
            exportDocument = ReaderPDFExport(data: try Data(contentsOf: file, options: .mappedIfSafe))
            exporting = true
        } catch { operationError = error.localizedDescription }
    }

    private func exportNotes() {
        let entries = marks.sorted { ($0.pageIndex, $0.createdAt, $0.id) < ($1.pageIndex, $1.createdAt, $1.id) }
            .map { mark in
                let index = ReaderPDFAnchor.index(in: pageIDs, id: mark.pageID, legacyIndex: mark.pageIndex)
                let reference = if let index {
                    String(localized: "Page \(index + 1) · \(mark.kind.name)")
                } else {
                    String(localized: "Page Removed · \(mark.kind.name)")
                }
                return ReaderMarkdownNotes.Entry(reference: reference,
                                                 quote: mark.kind.hasEditableText ? nil : mark.contents,
                                                 note: mark.kind.hasEditableText ? mark.contents : nil)
            }
        notesExport = ReaderMarkdownNotes(title: book.title, entries: entries)
        exportingNotes = true
    }

    private func prepareSearchableExport() {
        guard canRecognize, !hasSignatureFields, !latestRecognition.isEmpty,
              !preparingSearchablePDF, let pageCount = document?.pageCount else { return }
        let fingerprint = documentFingerprint
        let revision = self.revision
        let batch = latestRecognition
        preparingSearchablePDF = true
        Task {
            defer { preparingSearchablePDF = false }
            do {
                let source: URL
                if let revision { source = try await library.file(for: revision) }
                else { source = file }
                let bytes = try await Task.detached(priority: .userInitiated) {
                    let input = try Data(contentsOf: source, options: .mappedIfSafe)
                    let output = try ReaderPDFTextLayer.write(into: input, lines: batch)
                    guard PDFDocument(data: output)?.pageCount == pageCount else {
                        throw ReaderFailure.unsupportedPDFEdit
                    }
                    return output
                }.value
                guard fingerprint == documentFingerprint else { return }
                exportDocument = ReaderPDFExport(data: bytes)
                exporting = true
            } catch { operationError = error.localizedDescription }
        }
    }

    private func currentLocation() -> ReaderLocation {
        ReaderLocation(pageIndex: pageIndex, pdfPageID: activePageID)
    }

    private func refreshRevisions() async {
        do { revisions = try await library.pdfRevisions(for: book.id) }
        catch { operationError = error.localizedDescription }
    }

    private func reloadRevision(_ id: String?, keeping location: ReaderLocation? = nil) async {
        let preferred = location ?? currentLocation()
        do {
            if let id {
                guard let item = try await library.pdfRevision(id, for: book.id) else {
                    throw ReaderFailure.cloudFileNotReady
                }
                let url = try await ReaderCloudController.shared.file(for: item, library: library)
                try Task.checkCancellation()
                guard let source = PDFDocument(url: url), source.pageCount == item.pages.count,
                      !source.isEncrypted else { throw ReaderFailure.invalidCloudData }
                showDocument(source, source: url, revision: item, preferred: preferred)
            } else if let original = PDFDocument(url: file) {
                guard !original.isLocked else { throw ReaderFailure.unsupportedPDFEdit }
                showDocument(original, source: file, revision: nil, preferred: preferred)
            }
            await loadMarks()
            await loadRecognition()
        } catch is CancellationError {
            return
        } catch { operationError = error.localizedDescription }
    }

    private func finishFormEditing() {
        #if os(macOS)
        _ = pdfView.window?.makeFirstResponder(pdfView)
        #else
        pdfView.endEditing(true)
        #endif
    }

    private func copyWithoutManagedMarks(_ document: PDFDocument) throws -> PDFDocument {
        // A revision stores the PDF structure and form values. The sidecar remains authoritative for reader marks.
        let detached = renderedMarks.values.compactMap { annotation in annotation.page.map { ($0, annotation) } }
        for (page, annotation) in detached { page.removeAnnotation(annotation) }
        defer {
            for (page, annotation) in detached { page.addAnnotation(annotation) }
        }
        guard let data = document.dataRepresentation(), let copy = PDFDocument(data: data),
              !copy.isEncrypted, copy.pageCount == document.pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return copy
    }

    private func performEdit(_ change: ReaderPDFEditing.Change?) {
        guard !revisionIsBusy, let document, !locked, !hasSignatureFields,
              !document.isEncrypted, pageIDs.count == document.pageCount,
              change != nil ? canManagePages : document.allowsFormFieldEntry else { return }
        let writes = revisionWrites
        guard writes?.begin(book.id) != false else { return }
        finishFormEditing()
        let expected = revision?.id
        let pageIDs = self.pageIDs
        let location = currentLocation()
        savingRevision = true
        Task {
            defer { savingRevision = false; writes?.end(book.id) }
            let stage = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: stage) }
            do {
                let copy = try copyWithoutManagedMarks(document)
                let resultingPages = if let change {
                    try ReaderPDFEditing.apply(change, document: copy, pageIDs: pageIDs)
                } else {
                    pageIDs
                }
                guard copy.write(to: stage) else { throw ReaderFailure.unsupportedPDFEdit }
                let saved = try await library.savePDFRevision(
                    from: stage, bookID: book.id, expectedParent: expected, pages: resultingPages,
                    expectedGeneration: book.generation.number)
                let managed = try await library.file(for: saved)
                guard let reopened = PDFDocument(url: managed), reopened.pageCount == resultingPages.count else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                undoRevisions.append(expected)
                redoRevisions.removeAll()
                showDocument(reopened, source: managed, revision: saved, preferred: location)
                await refreshRevisions()
                await loadMarks()
                await loadRecognition()
                announceRevision()
            } catch ReaderFailure.pdfRevisionChanged {
                if let latest = (try? await library.snapshot())?.books.first(where: { $0.id == book.id }) {
                    await reloadRevision(latest.pdfRevisionID)
                }
                operationError = ReaderFailure.pdfRevisionChanged.localizedDescription
            } catch { operationError = error.localizedDescription }
        }
    }

    private func selectHistory(undo: Bool) {
        let stack = undo ? undoRevisions : redoRevisions
        guard let target = stack.last else { return }
        selectRevision(target, historyDirection: undo)
    }

    private func selectRevision(_ id: String?, historyDirection: Bool? = nil) {
        guard !revisionIsBusy else { return }
        let writes = revisionWrites
        guard writes?.begin(book.id) != false else { return }
        let previous = revision?.id ?? book.pdfRevisionID
        savingRevision = true
        Task {
            defer { savingRevision = false; writes?.end(book.id) }
            do {
                if let id {
                    guard let item = try await library.pdfRevision(id, for: book.id) else {
                        throw ReaderFailure.missingBook
                    }
                    _ = try await ReaderCloudController.shared.file(for: item, library: library)
                }
                try await library.choosePDFRevision(id, for: book.id, expected: previous,
                                                    expectedGeneration: book.generation.number)
                if historyDirection == true {
                    _ = undoRevisions.popLast()
                    redoRevisions.append(previous)
                } else if historyDirection == false {
                    _ = redoRevisions.popLast()
                    undoRevisions.append(previous)
                } else {
                    undoRevisions.append(previous)
                    redoRevisions.removeAll()
                }
                await reloadRevision(id)
                announceRevision()
            } catch { operationError = error.localizedDescription }
        }
    }

    private func announceRevision() {
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        ReaderCloudController.shared.requestSync()
    }

    private func extractPages(_ ids: Set<String>) {
        do {
            exportDocument = try exportPageSubset(ids)
            exporting = true
        } catch { operationError = error.localizedDescription }
    }

    private func splitAtCurrentPage() {
        guard pageIndex > 0, pageIndex < pageIDs.count else { return }
        do {
            splitExports = [
                try exportPageSubset(Set(pageIDs[..<pageIndex]), filename: "Pages 1-\(pageIndex).pdf"),
                try exportPageSubset(Set(pageIDs[pageIndex...]), filename: "Pages \(pageIndex + 1)-\(pageIDs.count).pdf"),
            ]
            exportingSplit = true
        } catch { operationError = error.localizedDescription }
    }

    private func exportPageSubset(_ ids: Set<String>, filename: String? = nil) throws -> ReaderPDFExport {
        guard canManagePages, let document, let source = document.dataRepresentation(),
              let copy = PDFDocument(data: source) else { throw ReaderFailure.unsupportedPDFEdit }
        let selected = try ReaderPDFEditing.apply(.retain(ids), document: copy, pageIDs: pageIDs)
        guard let representation = copy.dataRepresentation() else { throw ReaderFailure.unsupportedPDFEdit }
        let output = ReaderPDFExportData.normalized(representation)
        guard PDFDocument(data: output)?.pageCount == selected.count
        else { throw ReaderFailure.unsupportedPDFEdit }
        return ReaderPDFExport(data: output, filename: filename)
    }
}

private struct ReaderPDFExport: FileDocument {
    static let readableContentTypes: [UTType] = [.pdf]
    let data: Data
    let filename: String?

    init(data: Data, filename: String? = nil) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
        filename = nil
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = filename
        return wrapper
    }
}

private extension Notification.Name {
    static let readerPDFMarksChanged = Self("Synomancer.readerPDFMarksChanged")
}

private struct ReaderPDFOutlineItem: View {
    let item: PDFOutline
    let navigate: (PDFDestination) -> Void

    var body: some View {
        if item.numberOfChildren == 0 {
            button
        } else {
            DisclosureGroup {
                if item.destination != nil { button }
                ForEach(0..<item.numberOfChildren, id: \.self) { index in
                    if let child = item.child(at: index) {
                        ReaderPDFOutlineItem(item: child, navigate: navigate)
                    }
                }
            } label: {
                Text(item.label ?? String(localized: "Section"))
            }
        }
    }

    private var button: some View {
        Button(item.label ?? String(localized: "Section")) {
            if let destination = item.destination { navigate(destination) }
        }
        .disabled(item.destination == nil)
    }
}

private extension PDFView {
    func canToggleReadingControls(at point: CGPoint) -> Bool {
        guard currentSelection?.string?.isEmpty != false else { return false }
        if let page = page(for: point, nearest: false), page.annotation(at: convert(point, to: page)) != nil { return false }
        return true
    }
}

#if os(macOS)
@MainActor
private final class ReaderPDFNavigationInput {
    var lastAction: ContinuousClock.Instant?
}

private struct ReaderPDFPlatformView: NSViewRepresentable {
    let view: ReaderPDFNavigationView
    let followLink: (PDFDestination) -> Void
    let toggleControls: (() -> Void)?
    let pane: ReaderPDFPaneContext?
    let didNavigate: () -> Void

    @MainActor
    final class Coordinator {
        weak var view: PDFView?
        var pane: ReaderPDFPaneContext?
        var didNavigate: (() -> Void)?
        var toggleControls: (() -> Void)?
        private var monitor: Any?
        private var clickOrigin: CGPoint?
        private var clickTime: TimeInterval?
        private var pendingToggle: Task<Void, Never>?

        func update(view: PDFView, pane: ReaderPDFPaneContext?, didNavigate: @escaping () -> Void,
                    toggleControls: (() -> Void)?) {
            self.view = view
            self.pane = pane
            self.didNavigate = didNavigate
            self.toggleControls = toggleControls
            if pane?.isVisible != true && toggleControls == nil {
                stop()
            } else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown,
                                                                      .scrollWheel, .keyDown, .magnify]) { [weak self] event in
                    self?.receive(event)
                    return event
                }
            }
        }

        func stop() {
            pendingToggle?.cancel()
            pendingToggle = nil
            clickOrigin = nil
            clickTime = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func receive(_ event: NSEvent) {
            guard let view, let window = view.window, event.window === window,
                  !view.isHiddenOrHasHiddenAncestor else { return }
            if event.type == .keyDown {
                let keys: [KeyEquivalent] = [.space, .leftArrow, .rightArrow, .upArrow, .downArrow, .pageUp, .pageDown, .home, .end]
                guard let responder = window.firstResponder as? NSView, responder.isDescendant(of: view),
                      keys.contains(where: { String($0.character) == event.charactersIgnoringModifiers }) else { return }
                pane?.activate()
                didNavigate?()
                return
            }
            let point = view.convert(event.locationInWindow, from: nil)
            guard view.bounds.contains(point) else {
                if event.type == .leftMouseUp { clickOrigin = nil; clickTime = nil }
                return
            }
            switch event.type {
            case .leftMouseDown:
                pendingToggle?.cancel()
                let plainClick = event.clickCount == 1 && event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
                let canToggle = plainClick && pane?.isReading != false && toggleControls != nil
                    && view.canToggleReadingControls(at: point)
                clickOrigin = canToggle ? point : nil
                clickTime = canToggle ? event.timestamp : nil
                pane?.activate()
                didNavigate?()
            case .leftMouseUp:
                if pane?.isReading == true { didNavigate?() }
                defer { clickOrigin = nil; clickTime = nil }
                guard let origin = clickOrigin, let time = clickTime, hypot(point.x - origin.x, point.y - origin.y) < 6,
                      event.timestamp - time < 0.5, view.canToggleReadingControls(at: point) else { return }
                pendingToggle = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
                    self?.toggleControls?()
                }
            case .scrollWheel:
                pendingToggle?.cancel()
                if event.momentumPhase.isEmpty { pane?.activate() }
                if pane?.isReading == true && !event.modifierFlags.contains(.command) { didNavigate?() }
            case .rightMouseDown, .magnify:
                pendingToggle?.cancel()
                pane?.activate()
            default: break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> ReaderPDFNavigationView { view }
    func updateNSView(_ view: ReaderPDFNavigationView, context: Context) {
        view.followInternalLink = followLink
        context.coordinator.update(view: view, pane: pane, didNavigate: didNavigate, toggleControls: toggleControls)
    }

    static func dismantleNSView(_ view: ReaderPDFNavigationView, coordinator: Coordinator) {
        view.followInternalLink = nil
        coordinator.stop()
    }
}
#else
enum ReaderPDFPencilEvent {
    case sample([CGPoint])
    case end([CGPoint])
    case cancel
}

private final class ReaderPDFPencilGesture: UIGestureRecognizer {
    var receive: ((ReaderPDFPencilEvent) -> Void)?

    init() {
        super.init(target: nil, action: nil)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        requiresExclusiveTouchType = true
        isEnabled = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        state = .began
        receive?(.sample([touch.location(in: view)]))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        state = .changed
        receive?(.sample(positions(for: touch, in: event)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        state = .ended
        receive?(.end(positions(for: touch, in: event)))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .cancelled
        receive?(.cancel)
    }

    private func positions(for touch: UITouch, in event: UIEvent) -> [CGPoint] {
        (event.coalescedTouches(for: touch) ?? [touch]).map { $0.location(in: view) }
    }
}

private struct ReaderPDFPlatformView: UIViewRepresentable {
    let view: ReaderPDFNavigationView
    let followLink: (PDFDestination) -> Void
    let toggleControls: (() -> Void)?
    let onPencil: ((ReaderPDFPencilEvent) -> Void)?

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let pencil = ReaderPDFPencilGesture()
        let tap = UITapGestureRecognizer()
        var toggleControls: (() -> Void)?

        override init() {
            super.init()
            tap.addTarget(self, action: #selector(didTap))
            tap.delegate = self
            tap.cancelsTouchesInView = false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard toggleControls != nil, touch.type != .pencil, let view = tap.view as? PDFView,
                  view.canToggleReadingControls(at: touch.location(in: view)) else { return false }
            var target = touch.view
            while let node = target, node !== view {
                if node is UIControl || node is UITextView { return false }
                target = node.superview
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            (otherGestureRecognizer as? UITapGestureRecognizer)?.numberOfTapsRequired ?? 1 > 1
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func didTap() { toggleControls?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ReaderPDFNavigationView {
        view.addGestureRecognizer(context.coordinator.pencil)
        view.addGestureRecognizer(context.coordinator.tap)
        return view
    }

    func updateUIView(_ view: ReaderPDFNavigationView, context: Context) {
        view.followInternalLink = followLink
        context.coordinator.pencil.receive = onPencil
        context.coordinator.pencil.isEnabled = onPencil != nil
        context.coordinator.toggleControls = toggleControls
    }

    static func dismantleUIView(_ view: ReaderPDFNavigationView, coordinator: Coordinator) {
        view.followInternalLink = nil
        view.removeGestureRecognizer(coordinator.tap)
        view.removeGestureRecognizer(coordinator.pencil)
    }
}
#endif
