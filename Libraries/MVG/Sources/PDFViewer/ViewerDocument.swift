import PDFRenderer
import Foundation
@_spi(PDFRendering) import PDFCore
import SwiftUI
import UniformTypeIdentifiers

/// The host coordinates writes and verifies that the current file still
/// matches the bytes which were opened (or most recently saved).
public struct PDFViewerFileAccess: Sendable {
    public typealias Writer = @Sendable (_ previous: Data, _ edited: Data, _ pages: Int) async throws -> Void

    /// Library annotations can already be present in the displayed bytes
    /// before the user writes them to disk. Keep the disk baseline separate.
    public struct Snapshot: Sendable {
        let data: Data
        let prefix: Int?
        let diskLength: Int
        let readOnly: Bool
        let warning: String?
        let write: Writer?
        let synchronize: (@Sendable (Data) async throws -> Int)?

        public init(data: Data, prefix: Int?, diskLength: Int, warning: String? = nil, readOnly: Bool = false,
                    synchronize: (@Sendable (Data) async throws -> Int)? = nil, write: Writer?) {
            self.readOnly = readOnly
            self.synchronize = readOnly ? nil : synchronize
            self.data = data
            self.prefix = prefix
            self.diskLength = diskLength
            self.warning = warning
            self.write = readOnly ? nil : write
        }
    }

    let read: @Sendable () async throws -> Snapshot

    public init(snapshot: @escaping @Sendable () async throws -> Snapshot) {
        self.read = snapshot
    }

    public init(read: @escaping @Sendable () async throws -> Data, write: @escaping Writer) {
        self.init(readEdition: { (try await read(), nil) }, write: write)
    }

    /// Return the length of the verified immutable edition at the beginning
    /// of the file. A rewritten file without that prefix has no safe anchors.
    public init(readEdition: @escaping @Sendable () async throws -> (Data, Int?), write: @escaping Writer) {
        self.read = {
            let (data, prefix) = try await readEdition()
            return Snapshot(data: data, prefix: prefix, diskLength: data.count, write: write)
        }
    }
}

public struct PDFCopy: FileDocument {
    public static var readableContentTypes: [UTType] { [.pdf] }
    let data: Data
    private var filename: String?
    public init(_ data: Data, filename: String? = nil) {
        self.data = data
        self.filename = filename
    }
    public init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PDFUnsupported("PDF file") }
        data = bytes
    }
    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        if let filename { wrapper.preferredFilename = filename }
        return wrapper
    }
}

struct ViewerRevision: Sendable {
    struct OverlayUpdate: Sendable {
        let previous: UUID
        let current: UUID
        let slots: Set<Int>
    }
    var bodyID = UUID()
    var overlays: [Int: OverlayUpdate] = [:]

    let id: UUID
    let reader: PDFReadingDocument
    let editor: PDFEditingDocument?
    let renderer: PDFMetalDocument
    let sizes: [CGSize]
    let geometries: [PageGeometry]
    let numbering: ViewerNumbering
    let origins: PDFPageOrigins?
    let sourceCount: Int
    let sourcePages: [Int?]

    func sourcePage(_ page: Int) -> Int? {
        guard page > 0, page <= sourcePages.count else { return nil }
        return sourcePages[page - 1]
    }

    func physicalPage(_ source: Int) -> Int? {
        sourcePages.firstIndex(of: source).map { $0 + 1 }
    }
    let copy: PDFCopy
    let canUndo, canRedo: Bool
    var canEditPages: Bool { editor != nil && editor?.formInputs == nil }

    // Work from the immutable edition, never the disk URL or a live writer.
    // The viewer may include projected library marks and unsaved page edits.
    func flattenedCopy() async throws -> PDFCopy {
        try Task.checkCancellation()
        guard canEditPages, let source = PDFDocument(data: copy.data),
              let bytes = source.dataRepresentation(options: [PDFDocumentWriteOption.burnInAnnotationsOption: true]),
              let reopened = PDFDocument(data: bytes), reopened.pageCount == reader.count else {
            throw PDFUnsupported("flattened PDF export")
        }
        try Task.checkCancellation()
        return PDFCopy(bytes)
    }

    static func open(_ file: URL, access: PDFViewerFileAccess? = nil, password: String? = nil) async throws -> Self {
        try await open(file, snapshot: access?.read(), password: password)
    }

    static func open(_ file: URL, snapshot: PDFViewerFileAccess.Snapshot?, password: String?) async throws -> Self {
        let data = try snapshot?.data ?? Data(contentsOf: file)
        let length = snapshot?.prefix
        var origins: PDFPageOrigins?
        if let length, length > 0, length <= data.count {
            origins = try? PDFPageOrigins(data.prefix(length))
        }
        let reader = try PDFReadingDocument(data: data, password: password)
        let editor: PDFEditingDocument?
        do { editor = reader.isEncrypted || snapshot?.readOnly == true ? nil : try PDFEditingDocument(data: data) }
        catch is PDFReadOnly { editor = nil }
        return try await load(editor, id: await editor?.revision ?? UUID(), bytes: data, reader: reader, password: password,
                              origins: origins, exactEdition: length == data.count)
    }

    static func load(_ editor: PDFEditingDocument, origins: PDFPageOrigins? = nil,
                     reusingLayoutOf previous: Self? = nil) async throws -> Self {
        let id = await editor.revision
        let bytes = await editor.data
        let reader = try PDFReadingDocument(data: bytes)
        // Annotation edits cannot change the page tree, crop boxes or labels.
        // Avoid walking the entire book again for a single stroke.
        if let previous, previous.editor === editor, previous.sizes.count == reader.count {
            let renderer = try PDFMetalDocument(viewerData: bytes, password: nil)
            let canUndo = await editor.canUndo
            let canRedo = await editor.canRedo
            guard id == (await editor.revision) else { throw PDFUnsupported("stale revision") }
            return Self(bodyID: previous.bodyID, overlays: previous.overlays, id: id, reader: reader,
                        editor: editor, renderer: renderer, sizes: previous.sizes, geometries: previous.geometries,
                        numbering: previous.numbering, origins: previous.origins, sourceCount: previous.sourceCount,
                        sourcePages: previous.sourcePages, copy: PDFCopy(bytes), canUndo: canUndo, canRedo: canRedo)
        }
        return try await load(editor, id: id, bytes: bytes, reader: reader, password: nil, origins: origins)
    }

    private static func load(_ editor: PDFEditingDocument?, id: UUID, bytes: Data, reader: PDFReadingDocument,
                             password: String?, origins: PDFPageOrigins?, exactEdition: Bool = false) async throws -> Self {
        let renderer = try PDFMetalDocument(viewerData: bytes, password: password)
        guard reader.count <= 100_000 else { throw PDFUnsupported("viewer page count") }
        var geometries = [PageGeometry]()
        for n in 1...reader.count {
            try Task.checkCancellation()
            geometries.append(try await reader.geometry(n))
        }
        let canUndo = await editor?.canUndo ?? false
        let canRedo = await editor?.canRedo ?? false
        if let editor, id != (await editor.revision) { throw PDFUnsupported("stale revision") }
        let order: [Int?]
        if exactEdition {
            order = (1...reader.count).map { $0 }
        } else if let origins, let mapped = try? origins.order(in: bytes), mapped.count == reader.count {
            order = mapped
        } else { order = [] }
        return Self(
            id: id, reader: reader, editor: editor, renderer: renderer, sizes: geometries.map(\.size), geometries: geometries,
            numbering: ViewerNumbering(count: reader.count, labels: await reader.pageLabels()),
            origins: origins, sourceCount: exactEdition ? reader.count : origins?.count ?? 0, sourcePages: order,
            copy: PDFCopy(bytes), canUndo: canUndo, canRedo: canRedo)
    }

    func ocrInput(page: Int) async throws -> PDFOCRInput {
        guard editor != nil, reader.allowsCopying else { throw PDFUnsupported("OCR permissions") }
        let geometry = try await reader.geometry(page)
        let size = geometry.size
        let width = size.width * min(4, 2600 / max(size.width, size.height))
        let words = try await reader.words(page)
        let bitmap = try await image(page, width: width, annotations: .omitted)
        return PDFOCRInput(page: page, image: bitmap, geometry: geometry, words: words)
    }

    func displayImage(_ number: Int, width: CGFloat, displayScale: CGFloat = 1) async throws -> CGImage {
        try Task.checkCancellation()
        guard number > 0, number <= sizes.count, width.isFinite, width > 0, displayScale.isFinite, displayScale > 0 else {
            throw PDFUnsupported("display page or width")
        }
        let page = try await image(number, width: width, displayScale: displayScale)
        try Task.checkCancellation()
        return page
    }

    func image(_ number: Int, width: CGFloat, annotations: AnnotationMode = .screen,
               displayScale: CGFloat? = nil) async throws -> CGImage {
        guard (1...sizes.count).contains(number) else { throw PDFUnsupported("page index") }
        return try await renderer.pageImage(page: number, width: width, size: sizes[number - 1],
                                            annotations: annotations,
                                            displayScale: displayScale)
    }
}

@MainActor @Observable final class ViewerModel {
    var current: ViewerRevision? {
        didSet {
            if oldValue?.id != current?.id { previews.removeAll() }
        }
    }
    struct Preview {
        let page: Int
        let body: PDFMetalDocument.DisplayFrame
        let annotations: PDFMetalDocument.AnnotationLayer
    }
    @ObservationIgnored private(set) var previews = [Preview]()

    func remember(_ preview: Preview, revision: UUID) {
        guard current?.id == revision else { return }
        previews.removeAll { $0.page == preview.page }
        previews.insert(preview, at: 0)
        if previews.count > 2 { previews.removeLast() }
    }
    private var openedFile: URL?
    private var opening = UUID()
    var error: String?
    var unlock: PDFOpenError?
    var selection = [PDFTextFragment]()
    var hits = [PDFTextMatch]()
    var hitIndex = 0
    var operation = false
    var choosingSaveDestination = false
    var canSaveInPlace: Bool { writer != nil && baseline != nil }
    @ObservationIgnored private var editTask: Task<Void, Never>?
    @ObservationIgnored private var preparingSave = false

    // A draft goes through the same editor transaction as Done. Wait for
    // that exact transaction and suppress its implicit write during Save As.
    func prepareSave(_ finish: () -> Void) async -> ViewerRevision? {
        guard !operation, !preparingSave, let revision = current else { return nil }
        preparingSave = true
        defer { preparingSave = false }
        finish()
        if let editTask {
            await editTask.value
            guard current?.id != revision.id else { return nil }
        } else if !canClose(revision: revision.id, discarding: true) {
            return nil
        }
        return current
    }
    struct StylePreview {
        let id = UUID()
        let revision: UUID
        let page, slot: Int
        let renderer: PDFMetalDocument
    }
    private(set) var stylePreview: StylePreview?
    private(set) var retainedSelection: UUID?
    @ObservationIgnored private var nextPreview: PDFEdit?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var styleTask: Task<Void, Never>?

    func cancelStyle() {
        styleTask?.cancel()
        styleTask = nil
        previewTask?.cancel()
        previewTask = nil
        nextPreview = nil
        stylePreview = nil
    }

    // An isolated renderer previews only the annotation layer. A burst of
    // slider events generates one journal entry and one coordinated write.
    func scheduleStyle(_ command: PDFEdit?, page: Int, slot: Int) {
        styleTask?.cancel()
        guard let command, let revision = current, let editor = revision.editor, !operation else {
            cancelStyle()
            return
        }
        // Throttle instead of debouncing preview frames. Never have more
        // than one preview in flight and drop superseded intermediate values.
        nextPreview = command
        if previewTask == nil {
            previewTask = Task {
                defer { if !Task.isCancelled { previewTask = nil } }
                while let command = nextPreview, !Task.isCancelled {
                    nextPreview = nil
                    do {
                        let renderer = try await Self.previewRenderer(command, editor: editor, revision: revision)
                        guard !Task.isCancelled, current?.id == revision.id, active?.0 == page, active?.1.id == slot else { return }
                        stylePreview = StylePreview(revision: revision.id, page: page, slot: slot, renderer: renderer)
                    } catch {
                        // The final transaction reports validation errors.
                        if Task.isCancelled { return }
                    }
                    try? await Task.sleep(for: .milliseconds(40))
                }
            }
        }
        styleTask = Task {
            do { try await Task.sleep(for: .milliseconds(380)) } catch { return }
            guard !choosingSaveDestination, current?.id == revision.id, active?.0 == page, active?.1.id == slot else { return }
            commitStyle(command, page: page, slot: slot)
        }
    }

    nonisolated private static func previewRenderer(_ command: PDFEdit, editor: PDFEditingDocument,
                                                   revision: ViewerRevision) async throws -> PDFMetalDocument {
        let data = try await editor.previewAnnotation(command, expected: revision.id)
        try Task.checkCancellation()
        let renderer = try PDFMetalDocument(viewerData: data, password: nil)
        await renderer.shareDisplayDriver(with: revision.renderer)
        return renderer
    }

    func commitStyle(_ command: PDFEdit, page: Int, slot: Int, retain: Bool = true) {
        styleTask?.cancel()
        styleTask = nil
        previewTask?.cancel()
        change(damage: .annotations([page: [slot]]), styleTarget: (page, slot, retain)) { editor, id in
            try await editor.apply([command], expected: id)
        }
    }
    var searching = false
    private(set) var layerWidth: CGFloat?

    func updateLayerWidth(_ width: CGFloat?, query: String) {
        guard width != layerWidth else { return }
        let refresh = searching || !hits.isEmpty
        cancel()
        layerWidth = width
        hits = []
        selection = []
        if refresh, !query.isEmpty { search(query) }
    }

    var dirty = false
    private var baseline: Data?
    private var writer: PDFViewerFileAccess.Writer?
    private var synchronize: (@Sendable (Data) async throws -> Int)?
    private var savedEdition = false
    var supportsLibraryUpdates: Bool { synchronize != nil }
    var canUpdateLibrary: Bool { supportsLibraryUpdates && savedEdition && !operation && !dirty && !canWrite }
    var libraryChanges: Int?
    private(set) var canWrite = false
    var jump: Int? { didSet { jumpPoint = nil } }
    private(set) var jumpPoint: CGPoint?

    func navigate(to page: Int, point: CGPoint?) {
        jump = page
        jumpPoint = point
    }

    var displayPage = 1
    var inlineText = false
    var movingAnnotation = false

    // A repeated page tap should reveal the same row again. Refreshing
    // the annotation after an autosave must not trigger another scroll.
    var annotationTap = 0
    var selectedAnnotationID: String? {
        if let draft = inlineEdit.draft {
            return draft.original.map { "\(draft.page):\($0.id)" }
        }
        guard let (page, item) = active, item.field == nil, item.kind != "Link" else { return nil }
        return "\(page):\(item.id)"
    }

    var active: (Int, PDFReadingAnnotation)? {
        didSet { if active == nil { inlineText = false } }
    }
    var draft = ""
    var linkBox: (Int, CGRect)?
    let inlineEdit = ViewerTextEditing()
    var textBox: (Int, CGRect)?
    var note: (Int, CGPoint)?
    var noteColor: PDFInkColor?
    var searchTask: Task<Void, Never>?
    var dragTask: Task<Void, Never>?

    func cancel() {
        searchTask?.cancel()
        dragTask?.cancel()
        searching = false
    }

    func open(_ url: URL, initial: Int, access: PDFViewerFileAccess? = nil, password: String? = nil) async {
        // SwiftUI may restart the task after a tab switch. Retain the
        // editor, undo history and saved baseline for the same file.
        if openedFile == url, current != nil { return }
        let request = UUID()
        opening = request
        cancel()
        cancelStyle()
        current = nil
        undoDamage.removeAll()
        redoDamage.removeAll()
        unlock = nil
        baseline = nil
        writer = nil
        synchronize = nil
        savedEdition = false
        libraryChanges = nil
        canWrite = false
        dirty = false
        active = nil
        movingAnnotation = false
        note = nil
        linkBox = nil
        textBox = nil
        inlineEdit.cancel()
        inlineEdit.bodyMode = false
        selection = []
        hits = []
        error = nil
        do {
            let snapshot = try await access?.read()
            let loaded = try await ViewerRevision.open(url, snapshot: snapshot, password: password)
            try Task.checkCancellation()
            guard request == opening else { return }
            openedFile = url
            current = loaded
            if let snapshot, let write = snapshot.write, loaded.editor != nil {
                guard snapshot.diskLength > 0, snapshot.diskLength <= snapshot.data.count else {
                    throw PDFUnsupported("invalid save baseline")
                }
                baseline = snapshot.data.prefix(snapshot.diskLength)
                writer = write
                synchronize = snapshot.synchronize
                savedEdition = snapshot.prefix.map { $0 < snapshot.diskLength } ?? false
                canWrite = snapshot.diskLength != snapshot.data.count
            }
            error = snapshot?.warning
            displayPage = loaded.physicalPage(initial) ?? min(max(1, initial), loaded.reader.count)
            jump = displayPage
        } catch let reason as PDFOpenError {
            if !Task.isCancelled && request == opening { unlock = reason }
        } catch is CancellationError {} catch {
            if !Task.isCancelled && request == opening { self.error = String(describing: error) }
        }
    }

    func canClose(revision: UUID, discarding: Bool) -> Bool {
        current?.id == revision && !operation && active == nil && note == nil && linkBox == nil
            && inlineEdit.draft == nil && textBox == nil && (discarding || !dirty)
    }

    /// A confirmation belongs to the revision visible when it was presented.
    /// A failed write or a later edit must leave the viewer open.
    func saveForClose(revision: UUID) async -> Bool {
        guard canClose(revision: revision, discarding: true), dirty, canWrite else { return false }
        await save()
        return canClose(revision: revision, discarding: false) && !canWrite
    }

    func prepareFlattenedCopy(revision id: UUID) async -> PDFCopy? {
        guard let revision = current, revision.canEditPages, canClose(revision: id, discarding: true) else { return nil }
        operation = true
        defer { operation = false }
        do {
            let copy = try await revision.flattenedCopy()
            guard !Task.isCancelled, current?.id == id else { return nil }
            return copy
        } catch {
            if !Task.isCancelled, current?.id == id {
                self.error = String(localized: "Could not flatten this PDF. Save an editable copy instead.")
            }
            return nil
        }
    }

    func save() async {
        guard !operation else { return }
        operation = true
        defer { operation = false }
        await writeCurrent()
    }

    private func writeCurrent() async {
        guard canWrite, let revision = current, let baseline, let writer else { return }
        do {
            try await writer(baseline, revision.copy.data, revision.reader.count)
            guard current?.id == revision.id else { return }
            self.baseline = revision.copy.data
            savedEdition = true
            canWrite = false
            dirty = false
        } catch {
            if current?.id == revision.id { self.error = error.localizedDescription }
        }
    }

    func updateLibrary(_ access: PDFViewerFileAccess) async {
        guard canUpdateLibrary, let sync = synchronize, let revision = current, let baseline else { return }
        operation = true
        defer { operation = false }
        do {
            let changed = try await sync(baseline)
            guard current?.id == revision.id else { return }
            libraryChanges = changed
            guard changed > 0 else { return }
            // The writer captures annotation versions. Never use the old ones
            // again, even if another window changes the book during refresh.
            writer = nil
            synchronize = nil
            self.baseline = nil
            let refreshed = try await access.read()
            guard current?.id == revision.id else { return }
            guard refreshed.data == baseline, refreshed.diskLength == baseline.count,
                  let write = refreshed.write else { throw PDFUnsupported("Reopen the updated library edition.") }
            writer = write
            synchronize = refreshed.synchronize
            self.baseline = baseline
        } catch {
            if current?.id == revision.id {
                libraryChanges = nil
                self.error = error.localizedDescription
            }
        }
    }

    enum Damage {
        case document
        case annotations([Int: Set<Int>])
    }
    enum Direction { case edit, undo, redo }

    // Mirror only the damage descriptors, never the document or its GPU resources.
    private var undoDamage = [Damage]()
    private var redoDamage = [Damage]()

    func undo() { change(direction: .undo) { editor, _ in await editor.undo() } }
    func redo() { change(direction: .redo) { editor, _ in await editor.redo() } }

    func change(target: Int? = nil, damage: Damage = .document, direction: Direction = .edit,
                styleTarget: (page: Int, slot: Int, retain: Bool)? = nil, autosave: Bool = false,
                _ action: @Sendable @escaping (PDFEditingDocument, UUID) async throws -> Void) {
        guard let old = current, let editor = old.editor, !operation else { return }
        cancel()
        operation = true
        let writeAfterEdit = !preparingSave && (styleTarget != nil || autosave)
        editTask = Task {
            defer { operation = false; editTask = nil }
            do {
                try await action(editor, old.id)
                let change: Damage = switch direction {
                case .edit: damage
                case .undo: undoDamage.last ?? .document
                case .redo: redoDamage.last ?? .document
                }
                let reusable: ViewerRevision?
                if case .annotations = change { reusable = old } else { reusable = nil }
                var updated = try await ViewerRevision.load(editor, origins: old.origins, reusingLayoutOf: reusable)
                guard current?.id == old.id else { return }
                guard updated.id != old.id else {
                    if styleTarget != nil { cancelStyle() }
                    return
                }
                await updated.renderer.shareDisplayDriver(with: old.renderer)
                guard current?.id == old.id else { return }
                switch direction {
                case .edit:
                    undoDamage.append(change)
                    if undoDamage.count > 64 { undoDamage.removeFirst() }
                    redoDamage.removeAll()
                case .undo:
                    _ = undoDamage.popLast()
                    redoDamage.append(change)
                case .redo:
                    _ = redoDamage.popLast()
                    undoDamage.append(change)
                }
                if case .annotations(let pages) = change, old.bodyID == updated.bodyID {
                    for (page, slots) in pages {
                        let previous = old.overlays[page]?.current ?? old.bodyID
                        updated.overlays[page] = .init(previous: previous, current: updated.id, slots: slots)
                    }
                }
                retainedSelection = nil
                if let target = styleTarget, target.retain,
                   let items = try? await updated.reader.annotations(target.page, displayWidth: layerWidth),
                   let item = items.first(where: { $0.id == target.slot }) {
                    guard current?.id == old.id else { return }
                    if inlineEdit.draft?.page == target.page, inlineEdit.draft?.original?.id == target.slot {
                        inlineEdit.accept(item)
                        retainedSelection = updated.id
                    } else if active?.0 == target.page, active?.1.id == target.slot {
                        active = (target.page, item)
                        retainedSelection = updated.id
                    }
                }
                guard current?.id == old.id else { return }
                cancelStyle()
                selection = []
                hits = []
                current = updated
                dirty = true
                canWrite = baseline != nil
                displayPage = min(updated.reader.count, max(1, target ?? displayPage))
                if updated.bodyID != old.bodyID || target != nil { jump = displayPage }
                if writeAfterEdit {
                    if writer != nil && canWrite { await writeCurrent() }
                    else { error = String(localized: "This PDF cannot be saved in place. Save a copy to keep your changes.") }
                }
            } catch {
                cancelStyle()
                self.error = String(describing: error)
            }
        }
    }

    func recognizePage(using recognize: @escaping PDFViewerRecognition) {
        guard let revision = current else { return }
        let page = displayPage
        change { editor, id in
            let lines = try await recognize(revision.ocrInput(page: page))
            guard !lines.isEmpty else { throw PDFUnsupported("No new text detected") }
            try await editor.addOCR(lines, page: page, expected: id)
        }
    }

    func organize(_ operation: PDFPageBatchOperation, pages: Set<Int>, revision: UUID) {
        guard let current, current.id == revision, current.canEditPages, let first = pages.min() else { return }
        let target: Int
        switch operation {
        case .move(let start):
            if start == first, pages.max() == first + pages.count - 1 { return }
            target = start
        case .delete:
            target = displayPage - pages.filter { $0 < displayPage }.count
        case .rotateClockwise, .rotateCounterclockwise:
            target = first
        }
        change(target: target) { editor, id in
            try await editor.organize(operation, pages: pages, expected: id)
        }
    }

    func organize(_ operation: PDFPageOperation) {
        let page = displayPage
        let target = switch operation {
        case .moveEarlier: page - 1
        case .moveLater, .insertBlank, .duplicate: page + 1
        case .delete: page
        }
        change(target: target) { editor, id in
            try await editor.organize(operation, page: page, expected: id)
        }
    }

    func insertPDF(_ url: URL, after page: Int, revision: UUID) {
        guard let current, current.id == revision, current.canEditPages,
              page > 0, page <= current.reader.count else { return }
        change(target: page + 1) { editor, id in
            let bytes = try Self.readPDF(url)
            try await editor.insertPages(from: bytes, after: page, expected: id)
        }
    }

    nonisolated private static func readPDF(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw PDFUnsupported("PDF file") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        return try Data(contentsOf: url)
    }

    func insertImage(_ url: URL, page: Int, signature: Bool) {
        guard let revision = current, revision.canEditPages, revision.sizes.indices.contains(page - 1) else { return }
        let size = revision.sizes[page - 1]
        change(damage: .annotations([page: []])) { editor, id in
            let action = try Self.imageAction(url, pageSize: size, signature: signature)
            try await editor.apply([.init(page: page, action: action)], expected: id)
        }
    }

    nonisolated static func imageAction(_ url: URL, pageSize: CGSize, signature: Bool) throws -> PDFPageEdit {
        let (box, image) = try importImage(url, pageSize: pageSize)
        return .imageStamp(in: box, image: image, signature: signature, rotation: 0)
    }

    nonisolated static func importImage(_ url: URL, pageSize: CGSize) throws -> (CGRect, PDFStampImage) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let limit = 32 << 20
        guard url.isFileURL, let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...limit).contains(count) else { throw PDFUnsupported("Cannot load image") }
        try Task.checkCancellation()
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: limit + 1), data.count == count else {
            throw PDFUnsupported("Cannot load image")
        }
        let (image, size) = try PDFStampImage.decode(data)
        let scale = min(min(pageSize.width * 0.4, 180) / size.width,
                        min(pageSize.height * 0.3, 120) / size.height)
        let w = size.width * scale
        let h = size.height * scale
        let box = CGRect(x: (pageSize.width - w) / 2, y: (pageSize.height - h) / 2, width: w, height: h)
        return (box, image)
    }

    func edit(_ commands: [PDFEdit], autosave: Bool = false) {
        var pages = [Int: Set<Int>]()
        for command in commands {
            guard let damage = command.annotationDamage else {
                change(autosave: autosave) { editor, id in try await editor.apply(commands, expected: id) }
                return
            }
            if let slot = damage.slot { pages[damage.page, default: []].insert(slot) }
            else if pages[damage.page] == nil { pages[damage.page] = [] }
        }
        change(damage: .annotations(pages), autosave: autosave) { editor, id in try await editor.apply(commands, expected: id) }
    }

    func mark(_ style: PDFMarkupStyle, color: PDFInkColor?) {
        let fragments = selection.filter { !$0.quads.isEmpty }
        guard !fragments.isEmpty else { return }
        edit(
            fragments.map {
                PDFEdit(
                    page: $0.page, action: .markup(style, quads: style == .highlight ? $0.highlightBands : $0.quads,
                                                   color: color ?? style.defaultColor))
            })
    }

    func search(_ query: String) {
        guard let current else { return }
        cancel()
        hits = []
        selection = []
        searching = true
        searchTask = Task {
            do {
                let matches = try await current.reader.find(query, ignoreSpaces: true, displayWidth: layerWidth)
                try Task.checkCancellation()
                hits = matches
                searching = false
                if matches.isEmpty { error = String(localized: "No matches") } else { show(0) }
            } catch is CancellationError {} catch {
                self.error = String(describing: error)
                searching = false
            }
        }
    }

    func show(_ index: Int) {
        guard let current, !hits.isEmpty else { return }
        hitIndex = (index + hits.count) % hits.count
        let match = hits[hitIndex]
        jump = match.start.page
        select(current.reader, from: match.start, to: match.end)
    }

    func select(_ reader: PDFReadingDocument, from start: PDFTextPosition, to end: PDFTextPosition) {
        dragTask?.cancel()
        dragTask = Task {
            do {
                let result = try await reader.selection(from: start, to: end)
                try Task.checkCancellation()
                selection = result
            } catch is CancellationError {} catch { self.error = String(describing: error) }
        }
    }
}
