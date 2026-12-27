import PDFPageProgram
import SwiftUI
import UniformTypeIdentifiers

public typealias PDFViewerRecognition = @Sendable (PDFOCRInput) async throws -> [PDFOCRLine]

/// Page numbers here refer to the immutable library edition, starting at one.
/// A nil page means there is no corresponding page in that edition.
@MainActor public struct PDFViewerNavigation {
    let request: String?
    let page: Int?
    let bookmarks: () -> Void
    let report: (Int?, Int, Bool, String?) -> Void

    public init(request: String?, page: Int?, bookmarks: @escaping () -> Void,
                report: @escaping (_ page: Int?, _ count: Int, _ userNavigation: Bool, _ request: String?) -> Void) {
        self.request = request
        self.page = page
        self.bookmarks = bookmarks
        self.report = report
    }
}

/// A standalone viewer exports through the document picker. A host may
/// additionally supply coordinated access for explicit in-place saves.
@MainActor public struct PDFViewer: View {
    let file: URL
    let access: PDFViewerFileAccess?
    let navigation: PDFViewerNavigation?
    @State private var handledRequest: String?
    @State private var awaitingPage: Int?
    let initialPage: Int
    let recognize: PDFViewerRecognition?
    let onPage: (Int, Int) -> Void
    let onClose: (Int) -> Void
    @State private var printAnchor = PrintAnchor()
    @State private var model = ViewerModel()
    @State private var query = ""
    @State private var password = ""
    @State private var unlockTask: Task<Void, Never>?
    @State private var zoom = 1.0
    @State private var tool = ViewerTool.scroll
    @State private var frames = [Int: CGRect]()
    @State private var scope = UUID()
    @State private var exporting = false
    @State private var importingImage = false
    @State private var replyDraft: String?
    @State private var stampTarget: (revision: UUID, page: Int, signature: Bool)?
    @State private var imageTarget: (revision: UUID, page: Int, signature: Bool)?
    @State private var confirming = false
    @State private var confirmingWrite = false
    @State private var showCorrections = false
    @State private var showPages = false
    @State private var showOutline = false
    @State private var showAnnotations = false

    public init(
        file: URL, initialPage: Int = 1, access: PDFViewerFileAccess? = nil,
        navigation: PDFViewerNavigation? = nil, recognize: PDFViewerRecognition? = nil, onPage: @escaping (Int, Int) -> Void = { _, _ in },
        onClose: @escaping (Int) -> Void
    ) {
        self.file = file
        self.access = access
        self.navigation = navigation
        self.recognize = recognize
        self.initialPage = initialPage
        self.onPage = onPage
        self.onClose = onClose
    }

    #if os(macOS)
    private var printKey: WritableKeyPath<FocusedValues, (@MainActor () -> Void)?>?
    private var printActive = true

    /// Share the host's File menu without taking focus from another tab.
    public func printCommand(_ key: WritableKeyPath<FocusedValues, (@MainActor () -> Void)?>, active: Bool) -> Self {
        var viewer = self
        viewer.printKey = key
        viewer.printActive = active
        return viewer
    }
    #endif

    private func printRevision(_ revision: ViewerRevision) {
        guard revision.reader.allowsPrinting, model.current?.id == revision.id, !model.operation else { return }
        model.operation = true
        Task {
            defer { model.operation = false }
            do {
                let pages = try await revision.preparePrint()
                guard model.current?.id == revision.id else { return }
                try await printAnchor.present(pages, title: file.lastPathComponent)
            } catch { model.error = String(describing: error) }
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    if model.dirty { confirming = true } else { onClose(model.displayPage) }
                } label: {
                    Label("Close", systemImage: "xmark")
                }.disabled(model.operation)
                if let revision = model.current {
                    controls(revision).disabled(model.operation)
                    if model.operation { ProgressView().controlSize(.small) }
                }
            }.padding(8)
            Divider()
            if let revision = model.current {
                pages(revision)
                    .id(revision.id)
                    .disabled(model.operation)
                    .fileImporter(isPresented: $importingImage, allowedContentTypes: [.png, .jpeg, .heic, .tiff]) { result in
                        guard let target = imageTarget, target.revision == model.current?.id else { return }
                        imageTarget = nil
                        switch result {
                        case .success(let url):
                            model.insertImage(url, page: target.page, signature: target.signature)
                            tool = .move
                        case .failure(let error): model.error = error.localizedDescription
                        }
                    }
                    .fileExporter(
                        isPresented: $exporting, document: revision.copy, contentType: .pdf,
                        defaultFilename: file.deletingPathExtension().lastPathComponent + "-edited"
                    ) { result in
                        switch result {
                        case .success: if model.current?.id == revision.id { model.dirty = false }
                        case .failure(let e): model.error = e.localizedDescription
                        }
                    }
            } else if let unlock = model.unlock {
                VStack(spacing: 12) {
                    Label("Locked PDF", systemImage: "lock").font(.headline)
                    SecureField("Password", text: $password)
                        .textFieldStyle(.roundedBorder).onSubmit(unlockPDF)
                    if unlock == .incorrectPassword {
                        Text("Incorrect password").foregroundStyle(.red)
                    }
                    Button("Open read-only", action: unlockPDF)
                }.frame(maxWidth: 320).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Cannot open PDF", systemImage: "doc")
            }
        }
        .background {
            PrintAnchorView(anchor: printAnchor).frame(width: 1, height: 1).allowsHitTesting(false)
            #if os(macOS)
            if let printKey, printActive, let revision = model.current, revision.reader.allowsPrinting, !model.operation {
                PrintFocus(key: printKey, owner: scope, revision: revision.id) {
                    printRevision(revision)
                }.equatable()
            }
            #endif
        }
        .onChange(of: model.current?.id, initial: true) {
            guard let revision = model.current else { return }
            awaitingPage = navigation == nil ? nil : model.jump
            if !followRequest(revision) {
                navigation?.report(revision.sourcePage(model.displayPage), revision.sourceCount, false, nil)
            }
        }
        .onChange(of: navigation?.request) {
            if let revision = model.current { _ = followRequest(revision) }
        }
        .task(id: file) {
            handledRequest = nil
            unlockTask?.cancel()
            password = ""
            tool = .scroll
            await model.open(file, initial: initialPage, access: access)
        }
        .onDisappear {
            password = ""
            unlockTask?.cancel()
            model.cancel()
        }
        .confirmationDialog("Replace the PDF file with this version?", isPresented: $confirmingWrite, titleVisibility: .visible) {
            if let access {
                Button("Save PDF") { Task { await model.save(access) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This writes the edited pages to the original file. Library annotations are separate. Earlier content remains recoverable.")
        }
        .confirmationDialog("Close without saving changes?", isPresented: $confirming) {
            Button("Discard edits", role: .destructive) { onClose(model.displayPage) }
            Button("Save a copy") { exporting = true }
        }
        .alert("PDF", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.error ?? "")
        }
        .sheet(
            isPresented: Binding(
                get: { model.linkBox != nil || model.note != nil || model.active != nil || model.textBox != nil || stampTarget != nil },
                set: { if !$0 { closeNote() } })
        ) { notePanel }
        .sheet(isPresented: $showCorrections) {
            if let editor = model.current?.editor {
                ViewerCorrections(model: model, editor: editor, page: model.displayPage)
            }
        }
        .sheet(isPresented: $showPages) {
            if let revision = model.current {
                ViewerPages(revision: revision, current: model.displayPage) { model.jump = $0 }
            }
        }
        .sheet(isPresented: $showOutline) {
            if let revision = model.current {
                ViewerOutline(reader: revision.reader) { model.jump = $0 }
            }
        }
        .sheet(isPresented: $showAnnotations) {
            if let revision = model.current {
                ViewerAnnotations(model: model, revision: revision, page: model.displayPage)
            }
        }
    }

    private func unlockPDF() {
        let input = password
        password = ""
        unlockTask?.cancel()
        unlockTask = Task {
            await model.open(file, initial: initialPage, access: access, password: input)
        }
    }

    private func followRequest(_ revision: ViewerRevision) -> Bool {
        guard let navigation, let request = navigation.request, request != handledRequest else { return false }
        handledRequest = request
        guard let source = navigation.page, let page = revision.physicalPage(source) else {
            navigation.report(nil, revision.sourceCount, false, request)
            model.error = "This page is unavailable in the current PDF."
            return true
        }
        model.displayPage = page
        model.jump = page
        awaitingPage = page
        navigation.report(source, revision.sourceCount, true, request)
        return true
    }

    private func controls(_ revision: ViewerRevision) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                if let navigation {
                    Button(action: navigation.bookmarks) { Label("Bookmarks", systemImage: "bookmark") }
                }
                Button {
                    model.jump = model.displayPage - 1
                } label: {
                    Label("Previous page", systemImage: "chevron.left")
                }
                .disabled(model.displayPage <= 1)
                Button {
                    showPages = true
                } label: {
                    HStack {
                        Image(systemName: "square.grid.2x2")
                        Text(verbatim: revision.numbering.title(model.displayPage) + " / " + String(revision.reader.count))
                            .monospacedDigit().lineLimit(1).frame(maxWidth: 180)
                    }
                }.help("Browse pages or go to a page")
                Button {
                    model.jump = model.displayPage + 1
                } label: {
                    Label("Next page", systemImage: "chevron.right")
                }
                .disabled(model.displayPage == revision.reader.count)
                Button {
                    zoom = max(0.5, zoom - 0.25)
                } label: {
                    Label("Zoom out", systemImage: "minus.magnifyingglass")
                }
                Button {
                    zoom = 1
                } label: {
                    Text("\(Int(zoom*100))%")
                }
                Button {
                    zoom = min(4, zoom + 0.25)
                } label: {
                    Label("Zoom in", systemImage: "plus.magnifyingglass")
                }
                Menu {
                    Picker("Tool", selection: $tool) {
                        ForEach(ViewerTool.allCases.filter {
                            $0 == .scroll || ($0 == .select ? revision.reader.allowsCopying : revision.canEditPages)
                        }, id: \.self) { item in
                            Label(item.title, systemImage: item.rawValue).tag(item)
                        }
                    }
                } label: {
                    Label(tool.title, systemImage: tool.rawValue)
                }
                Menu {
                    if revision.canEditPages {
                        Button("Highlight") { model.mark(.highlight) }
                        Button("Underline") { model.mark(.underline) }
                        Button("Squiggly underline") { model.mark(.squiggly) }
                        Button("Strike through") { model.mark(.strikeOut) }
                    }
                    Button("Copy") {
                        let value = model.selection.map(\.text).joined(separator: "\n")
                        #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(value, forType: .string)
                        #else
                            UIPasteboard.general.string = value
                        #endif
                    }
                } label: {
                    Label("Selection", systemImage: "highlighter")
                }.disabled(model.selection.isEmpty)
                if revision.canEditPages {
                    Menu {
                        Button("Text stamp…") {
                            model.draft = ""
                            stampTarget = (revision.id, model.displayPage, false)
                        }
                        Button("Type signature…") {
                            model.draft = ""
                            stampTarget = (revision.id, model.displayPage, true)
                        }
                        Button("Image stamp…") {
                            imageTarget = (revision.id, model.displayPage, false)
                            importingImage = true
                        }
                        Button("Signature image…") {
                            imageTarget = (revision.id, model.displayPage, true)
                            importingImage = true
                        }
                    } label: {
                        Label("Stamps and signatures", systemImage: "signature")
                    }
                    Button {
                        showCorrections = true
                    } label: {
                        Label("Correct text", systemImage: "character.cursor.ibeam")
                    }
                }
                Button {
                    showOutline = true
                } label: {
                    Label("Contents", systemImage: "list.bullet.indent")
                }
                Button {
                    showAnnotations = true
                } label: {
                    Label("Annotations", systemImage: "list.bullet")
                }
                if revision.reader.allowsPrinting {
                    Button {
                        printRevision(revision)
                    } label: {
                        Label("Print", systemImage: "printer")
                    }
                    #if os(macOS)
                    .keyboardShortcut(printKey == nil ? KeyboardShortcut("p") : nil)
                    #else
                    .keyboardShortcut("p")
                    #endif
                }
                if revision.editor != nil {
                    if revision.canEditPages {
                        Button {
                            model.edit([PDFEdit(page: model.displayPage, action: .rotate(quarterTurns: 1))])
                        } label: {
                            Label("Rotate", systemImage: "rotate.right")
                        }
                        Menu {
                            if let recognize, revision.reader.allowsCopying {
                                Button("Recognize page text", systemImage: "text.viewfinder") {
                                    model.recognizePage(using: recognize)
                                }
                            }
                            Button("Move earlier") { model.organize(.moveEarlier) }.disabled(model.displayPage <= 1)
                            Button("Move later") { model.organize(.moveLater) }.disabled(model.displayPage >= revision.reader.count)
                            Button("Duplicate page") { model.organize(.duplicate) }
                            Button("Insert blank page after") { model.organize(.insertBlank) }
                            Button("Delete page", role: .destructive) { model.organize(.delete) }
                                .disabled(revision.reader.count <= 1)
                        } label: {
                            Label("Organize pages", systemImage: "rectangle.stack")
                        }
                    }
                    Button {
                        model.change { editor, _ in await editor.undo() }
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(!revision.canUndo)
                    Button {
                        model.change { editor, _ in await editor.redo() }
                    } label: {
                        Label("Redo", systemImage: "arrow.uturn.forward")
                    }
                    .disabled(!revision.canRedo)
                    if access != nil {
                        Button {
                            confirmingWrite = true
                        } label: {
                            Label("Save PDF", systemImage: "square.and.arrow.down")
                        }.disabled(!model.canWrite)
                    }
                    Button {
                        exporting = true
                    } label: {
                        Label("Save a copy", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Label("Read-only", systemImage: "lock")
                }
                TextField("Find", text: $query).disabled(!revision.reader.allowsCopying).textFieldStyle(.roundedBorder).frame(width: 150)
                    .onSubmit { model.search(query) }
                if model.searching { ProgressView().controlSize(.small) }
                if !model.hits.isEmpty {
                    Text("\(model.hitIndex+1)/\(model.hits.count)")
                    Button {
                        model.show(model.hitIndex - 1)
                    } label: {
                        Label("Previous match", systemImage: "chevron.up")
                    }
                    Button {
                        model.show(model.hitIndex + 1)
                    } label: {
                        Label("Next match", systemImage: "chevron.down")
                    }
                }
            }.labelStyle(.iconOnly)
        }
    }

    private func pages(_ revision: ViewerRevision) -> some View {
        GeometryReader { proxy in
            let width = max(80, proxy.size.width - 32) * zoom
            ScrollViewReader { scroll in
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(spacing: 12) {
                        ForEach(1...revision.reader.count, id: \.self) { page in
                            ViewerPage(
                                model: model, revision: revision, page: page, width: width, tool: tool, scope: scope
                            )
                            .id(page)
                        }
                    }.padding(12).frame(minWidth: proxy.size.width)
                }
                .coordinateSpace(name: scope)
                .background(.gray.opacity(0.18))
                .onPreferenceChange(ViewerFrames.self) { positions in
                    frames = positions
                    let viewport = CGRect(origin: .zero, size: proxy.size)
                    func area(_ r: CGRect) -> CGFloat {
                        let visible = viewport.intersection(r)
                        return visible.isNull ? 0 : visible.width * visible.height
                    }
                    guard revision.id == model.current?.id else { return }
                    if let target = awaitingPage {
                        guard let frame = positions[target], area(frame) > 0 else { return }
                        awaitingPage = nil
                    }
                    if let best = positions.max(by: { area($0.value) < area($1.value) }), area(best.value) > 0,
                        model.displayPage != best.key, model.jump == nil
                    {
                        model.displayPage = best.key
                        onPage(best.key, revision.reader.count)
                        navigation?.report(revision.sourcePage(best.key), revision.sourceCount, true, nil)
                    }
                }
                .onChange(of: zoom) {
                    scroll.scrollTo(model.displayPage, anchor: .top)
                }
                .onChange(of: model.jump, initial: true) {
                    if let page = model.jump {
                        if navigation != nil {
                            awaitingPage = frames[page]?.intersects(CGRect(origin: .zero, size: proxy.size)) == true ? nil : page
                        }
                        scroll.scrollTo(page, anchor: .top)
                        model.jump = nil
                    }
                }
                .highPriorityGesture(selectionGesture(revision), including: tool == .select ? .gesture : .subviews)
            }
        }
    }

    private func selectionGesture(_ revision: ViewerRevision) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(scope)).onChanged { value in
            guard model.current?.id == revision.id else { return }
            let visible = frames
            func point(_ p: CGPoint) -> (Int, CGPoint)? {
                guard let (n, r) = visible.first(where: { $0.value.contains(p) }),
                    (1...revision.reader.count).contains(n), r.width > 0 else { return nil }
                let k = revision.sizes[n - 1].width / r.width
                return (n, CGPoint(x: (p.x - r.minX) * k, y: (p.y - r.minY) * k))
            }
            guard let a = point(value.startLocation), let b = point(value.location) else { return }
            model.dragTask?.cancel()
            model.dragTask = Task {
                do {
                    let first = try await revision.reader.text(a.0)
                    let last = try await revision.reader.text(b.0)
                    try Task.checkCancellation()
                    guard let start = first.position(at: a.1, tolerance: 15),
                        let end = last.position(at: b.1, tolerance: 30)
                    else {
                        model.selection = []
                        return
                    }
                    let items: [PDFTextFragment]
                    if start == end, let word = try await revision.reader.word(at: start) {
                        items = [word]
                    } else {
                        items = try await revision.reader.selection(from: start, to: end)
                    }
                    try Task.checkCancellation()
                    model.selection = items
                } catch is CancellationError {} catch { model.error = String(describing: error) }
            }
        }
    }

    private func closeNote() {
        replyDraft = nil
        model.active = nil
        model.note = nil
        model.linkBox = nil
        model.textBox = nil
        stampTarget = nil
    }
    private var notePanel: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            if let (page, item) = model.active {
                Text(item.kind).font(.headline)
                if item.kind == "Link" {
                    ViewerLink(model: model, page: page, box: item.bounds, existing: item, close: closeNote)
                } else if model.current?.editor == nil {
                    Text(item.field?.password == true ? "••••" : item.field?.value ?? item.contents ?? "")
                        .textSelection(.disabled)
                } else if let field = item.field {
                    Text(field.name)
                    let writable = model.current?.editor?.formInputs?.contains(field.name) ?? !field.readOnly
                    if field.type == "Tx", !field.password, writable {
                        TextEditor(text: $model.draft).frame(minHeight: 100)
                        Button("Update field") {
                            model.edit([.init(page: page, action: .setText(index: item.id, value: model.draft))])
                            closeNote()
                        }
                    } else if field.isCheckbox, !field.readOnly {
                        let checked = field.value != nil && field.value != "Off"
                        Button(checked ? "Uncheck" : "Check") {
                            model.edit([.init(page: page, action: .setChecked(index: item.id, value: !checked))])
                            closeNote()
                        }
                    } else {
                        Text(field.password ? "••••" : field.value ?? "").textSelection(.enabled)
                    }
                } else if replyDraft != nil {
                    Text(item.contents ?? "").lineLimit(3)
                    TextEditor(text: Binding(get: { replyDraft ?? "" }, set: { replyDraft = $0 }))
                        .frame(minHeight: 100)
                    HStack {
                        Button("Cancel") { replyDraft = nil }
                        Spacer()
                        Button("Add reply") {
                            model.edit([.init(page: page, action: .reply(index: item.id, text: replyDraft ?? "", author: ""))])
                            closeNote()
                        }.disabled((replyDraft ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                   || (replyDraft ?? "").utf8.count > 32768)
                    }
                } else if item.supportsEditing, model.current?.canEditPages == true {
                    TextEditor(text: $model.draft).frame(minHeight: 100)
                    HStack {
                        Button("Delete", role: .destructive) {
                            model.edit([.init(page: page, action: .remove(index: item.id))])
                            closeNote()
                        }
                        Spacer()
                        Button("Reply") { replyDraft = "" }.disabled(model.draft != (item.contents ?? ""))
                        Button("Update") {
                            model.edit([.init(page: page, action: .comment(index: item.id, text: model.draft))])
                            closeNote()
                        }
                    }
                } else {
                    Text(item.contents ?? "")
                }
            } else if let (page, box) = model.linkBox {
                ViewerLink(model: model, page: page, box: box, existing: nil, close: closeNote)
            } else if let target = stampTarget, let revision = model.current, revision.id == target.revision,
                      revision.sizes.indices.contains(target.page - 1) {
                Text(target.signature ? "Type signature" : "Text stamp").font(.headline)
                TextField("Text", text: $model.draft)
                Button("Add") {
                    do {
                        let size = revision.sizes[target.page - 1]
                        let w = min(180, size.width * 0.45), h = min(48, size.height * 0.2)
                        let box = CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
                        let stamp = try PDFVectorStamp(name: target.signature ? "Signature" : "Custom", label: model.draft,
                            color: target.signature ? PDFInkColor(red: 0.07, green: 0.07, blue: 0.07) : .red)
                        model.edit([.init(page: target.page, action: .vectorStamp(in: box, stamp: stamp))])
                        tool = .move
                        closeNote()
                    } catch {
                        closeNote()
                        model.error = String(describing: error)
                    }
                }.disabled(model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           model.draft.utf8.count > 1024)
            } else if let (page, box) = model.textBox, let revision = model.current,
                      revision.sizes.indices.contains(page - 1) {
                ViewerTextBox(model: model, page: page, box: box, size: revision.sizes[page - 1], close: closeNote)
            } else if let (page, point) = model.note {
                Text("Note").font(.headline)
                TextEditor(text: $model.draft).frame(minHeight: 100)
                Button("Add") {
                    model.edit([.init(page: page, action: .note(at: point, text: model.draft, color: .yellow))])
                    closeNote()
                }.disabled(model.draft.isEmpty)
            }
            Button("Close") { closeNote() }
        }.padding().frame(minWidth: 280, idealWidth: 420, idealHeight: model.textBox == nil ? 260 : 460)
    }
}

private struct ViewerTextBox: View {
    let model: ViewerModel
    let page: Int
    let box: CGRect
    let size: CGSize
    let close: () -> Void
    @State private var fontSize = 12
    @State private var angle = 0
    @State private var highlight = false
    @State private var colored = false
    @State private var callout = false
    @State private var dashed = false
    @State private var closed = false

    private var leader: [CGPoint] {
        let left = box.minX >= size.width - box.maxX
        let space = left ? box.minX : size.width - box.maxX
        guard space >= 24, box.minX >= 2, box.minY >= 2, box.maxX <= size.width - 2, box.maxY <= size.height - 2 else {
            return []
        }
        let x = left ? box.minX : box.maxX
        let dx = min(60, space - 6) * (left ? -1 : 1)
        let dy = min(30, abs(dx) / 2) * (box.midY < size.height / 2 ? 1 : -1)
        return [CGPoint(x: x + dx, y: min(max(6, box.midY + dy), size.height - 6)),
                CGPoint(x: x + dx / 2, y: box.midY), CGPoint(x: x, y: box.midY)]
    }

    var body: some View {
        @Bindable var model = model
        Text("Text box").font(.headline)
        TextEditor(text: $model.draft).frame(minHeight: 72)
        Stepper("Size \(fontSize) pt", value: $fontSize, in: 4...144)
        Picker("Rotation", selection: $angle) {
            ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
        }.pickerStyle(.segmented)
        HStack {
            Toggle("Red text", isOn: $colored)
            Toggle("Yellow background", isOn: $highlight)
        }
        Toggle("Callout", isOn: $callout).disabled(leader.isEmpty)
        if callout {
            HStack {
                Toggle("Dashed line", isOn: $dashed)
                Toggle("Filled arrow", isOn: $closed)
            }
        }
        Button("Add") {
            do {
                let ink = colored ? PDFInkColor.red : .init(red: 0, green: 0, blue: 0)
                let style = try PDFTextBoxStyle(size: CGFloat(fontSize), rotation: angle, ink: .init(ink),
                    paper: highlight ? .init(.yellow, alpha: 0.35) : nil,
                    points: callout ? leader : [], ending: closed ? .closed : .open,
                    dash: callout && dashed ? [4, 3] : [])
                model.edit([.init(page: page, action: .styledText(in: box, text: model.draft, style: style))])
                close()
            } catch {
                close()
                model.error = String(describing: error)
            }
        }.disabled(model.draft.isEmpty || model.draft.utf8.count > 8192)
    }
}

private struct ViewerAnnotations: View {
    let model: ViewerModel
    let revision: ViewerRevision
    let page: Int
    @State private var items = [PDFReadingAnnotation]()
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack {
            Text("Page \(page)").font(.headline)
            List(items) { item in
                Button {
                    dismiss()
                    model.draft = item.field?.value ?? item.contents ?? ""
                    model.active = (page, item)
                } label: {
                    VStack(alignment: .leading) {
                        if let id = item.replyTo, let parent = items.first(where: { $0.id == id }) {
                            Label(parent.contents ?? parent.kind, systemImage: "arrowshape.turn.up.left")
                                .font(.caption).lineLimit(1)
                        }
                        Text((item.author?.isEmpty == false ? item.author : nil) ?? item.kind)
                            .font(.caption)
                        Text(item.field?.name ?? item.contents ?? item.kind)
                    }
                }
            }
            Button("Close") { dismiss() }
        }.padding().frame(minWidth: 280, minHeight: 250)
            .task {
                do { items = try await revision.reader.annotations(page) } catch {
                    model.error = String(describing: error)
                }
            }
    }
}

private struct ViewerOutline: View {
    let reader: PDFReadingDocument
    let jump: (Int) -> Void
    @State private var entries: [PDFOutlineEntry]?
    @State private var error: String?
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack {
            Text("Contents").font(.headline)
            if let error {
                Text(error)
            } else if let entries {
                if entries.isEmpty {
                    Text("No table of contents")
                } else {
                    List(entries) { item in
                        Group {
                            switch item.link {
                            case .page(let number):
                                Button {
                                    dismiss()
                                    jump(number)
                                } label: {
                                    HStack {
                                        Text(item.title)
                                        Spacer()
                                        Text(verbatim: String(number)).foregroundStyle(.secondary)
                                    }
                                }
                            case .web(let url):
                                Link(item.title, destination: url)
                            case nil:
                                Text(item.title)
                            }
                        }.padding(.leading, CGFloat(min(10, item.level)) * 12)
                    }
                }
            } else {
                ProgressView()
            }
            Button("Close") { dismiss() }
        }.padding().frame(minWidth: 300, idealWidth: 440, minHeight: 280, idealHeight: 480)
            .task {
                do { entries = try await reader.outline() }
                catch is CancellationError {} catch { self.error = String(describing: error) }
            }
    }
}

private struct ViewerCorrections: View {
    let model: ViewerModel
    let editor: PDFEditingDocument
    let page: Int
    @Environment(\.dismiss) var dismiss
    @State private var items: [PDFBodyRun]?
    @State private var selected: PDFBodyRun?
    @State private var draft = ""
    @State private var filter = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading) {
            Text("Correct text on page \(page)").font(.headline)
            Text("Keep the same number of characters and glyph widths. Saved copies retain previous content. Do not use for redaction.")
                .font(.callout).foregroundStyle(.secondary)
            if let error {
                Text(error)
            } else if let items {
                if items.isEmpty {
                    Text("No editable text runs on this page.")
                } else {
                    TextField("Find a text run", text: $filter)
                    List(items.filter { filter.isEmpty || $0.text.localizedCaseInsensitiveContains(filter) }) { item in
                        Button {
                            selected = item
                            draft = item.text
                        } label: {
                            HStack {
                                Text(verbatim: item.text)
                                Spacer()
                                Text(verbatim: "(\(Int(item.bounds.minX)), \(Int(item.bounds.minY)))")
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    if let selected {
                        Text(verbatim: selected.text).lineLimit(3)
                        TextField("Replacement", text: $draft)
                        Button("Replace text") {
                            let replacement = draft
                            dismiss()
                            model.change { editor, _ in try await editor.correct(selected, text: replacement) }
                        }.disabled(draft == selected.text || draft.count != selected.text.count)
                    }
                }
            } else {
                ProgressView()
            }
            Button("Close") { dismiss() }
        }.padding().frame(minWidth: 300, idealWidth: 480, minHeight: 350, idealHeight: 540)
            .task {
                do { items = try await editor.bodyRuns(page: page) }
                catch is CancellationError {} catch { self.error = String(describing: error) }
            }
    }
}
