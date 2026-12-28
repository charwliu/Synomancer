import Foundation
import ImageIO
import Metal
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

struct PDFCopy: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PDFUnsupported("PDF file") }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ViewerRevision: Sendable {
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

    static func load(_ editor: PDFEditingDocument, origins: PDFPageOrigins? = nil) async throws -> Self {
        let id = await editor.revision
        let bytes = await editor.data
        return try await load(editor, id: id, bytes: bytes, reader: PDFReadingDocument(data: bytes), password: nil, origins: origins)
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

    func ocrInput(page: Int, backend: PDFDrawingBackend = .mvg) async throws -> PDFOCRInput {
        guard editor != nil, reader.allowsCopying else { throw PDFUnsupported("OCR permissions") }
        let geometry = try await reader.geometry(page)
        let size = geometry.size
        let width = size.width * min(4, 2600 / max(size.width, size.height))
        let words = try await reader.words(page)
        let bitmap = try await image(page, width: width, annotations: .omitted, backend: backend)
        return PDFOCRInput(page: page, image: bitmap, geometry: geometry, words: words)
    }

    func image(_ number: Int, width: CGFloat, annotations: AnnotationMode = .screen,
               backend: PDFDrawingBackend = .mvg) async throws -> CGImage {
        guard (1...sizes.count).contains(number) else { throw PDFUnsupported("page index") }
        return try await renderer.pageImage(page: number, width: width, size: sizes[number - 1],
                                            annotations: annotations, quartzSource: backend == .quartz ? copy.data : nil)
    }
}

extension PDFMetalDocument {
    func pageImage(page number: Int, width: CGFloat, size: CGSize, annotations: AnnotationMode,
                   quartzSource: Data? = nil) async throws -> CGImage {
        try Task.checkCancellation()
        guard width.isFinite, width > 0 else { throw PDFUnsupported("image width") }
        let scale = min(
            width / size.width, sqrt(12_000_000 / (size.width * size.height)), 8192 / max(size.width, size.height))
        let rounding: FloatingPointRoundingRule = annotations == .print ? .down : .up
        let w = max(1, Int((size.width * scale).rounded(rounding)))
        let h = max(1, Int((size.height * scale).rounded(rounding)))
        if let quartzSource {
            guard let page = document.page(at: number), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: rgb, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                                              CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                throw PDFUnsupported("Quartz bitmap")
            }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: CGFloat(w) / size.width, y: -CGFloat(h) / size.height)
            context.concatenate(try PageGeometry(page).userToPage)
            try drawQuartzPage(number, bytes: quartzSource, document: document, in: context, annotations: annotations)
            try Task.checkCancellation()
            guard let image = context.makeImage() else { throw PDFUnsupported("Quartz pixels") }
            return image
        }
        let tile = try await render(page: number, pixels: CGSize(width: w, height: h),
                                             annotations: annotations)
        try Task.checkCancellation()
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            tile.texture.getBytes(
                raw.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: pixels as CFData), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                space: rgb,
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else {
            throw PDFUnsupported("display pixels")
        }
        return image
    }
}

@MainActor @Observable final class ViewerModel {
    var current: ViewerRevision?
    private var openedFile: URL?
    private var opening = UUID()
    var error: String?
    var unlock: PDFOpenError?
    var selection = [PDFTextFragment]()
    var hits = [PDFTextMatch]()
    var hitIndex = 0
    var operation = false
    var searching = false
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
    var active: (Int, PDFReadingAnnotation)?
    var draft = ""
    var linkBox: (Int, CGRect)?
    var textBox: (Int, CGRect)?
    var note: (Int, CGPoint)?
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
        current = nil
        unlock = nil
        baseline = nil
        writer = nil
        synchronize = nil
        savedEdition = false
        libraryChanges = nil
        canWrite = false
        dirty = false
        active = nil
        note = nil
        linkBox = nil
        textBox = nil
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
            && textBox == nil && (discarding || !dirty)
    }

    /// A confirmation belongs to the revision visible when it was presented.
    /// A failed write or a later edit must leave the viewer open.
    func saveForClose(revision: UUID) async -> Bool {
        guard canClose(revision: revision, discarding: true), dirty, canWrite else { return false }
        await save()
        return canClose(revision: revision, discarding: false) && !canWrite
    }

    func save() async {
        guard !operation, canWrite, let revision = current, let baseline, let writer else { return }
        operation = true
        defer { operation = false }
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

    func change(target: Int? = nil, _ action: @Sendable @escaping (PDFEditingDocument, UUID) async throws -> Void) {
        guard let old = current, let editor = old.editor, !operation else { return }
        cancel()
        operation = true
        Task {
            defer { operation = false }
            do {
                try await action(editor, old.id)
                let updated = try await ViewerRevision.load(editor, origins: old.origins)
                guard current?.id == old.id else { return }
                selection = []
                hits = []
                current = updated
                dirty = true
                canWrite = baseline != nil
                displayPage = min(updated.reader.count, max(1, target ?? displayPage))
                jump = displayPage
            } catch { self.error = String(describing: error) }
        }
    }

    func recognizePage(backend: PDFDrawingBackend = .mvg, using recognize: @escaping PDFViewerRecognition) {
        guard let revision = current else { return }
        let page = displayPage
        change { editor, id in
            let lines = try await recognize(revision.ocrInput(page: page, backend: backend))
            guard !lines.isEmpty else { throw PDFUnsupported("No new text detected") }
            try await editor.addOCR(lines, page: page, expected: id)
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

    func insertImage(_ url: URL, page: Int, signature: Bool) {
        guard let revision = current, revision.canEditPages, revision.sizes.indices.contains(page - 1) else { return }
        let size = revision.sizes[page - 1]
        change(target: page) { editor, id in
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
        guard url.isFileURL, let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...(32 << 20)).contains(count),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw PDFUnsupported("Cannot load image") }
        let scale = min(min(pageSize.width * 0.4, 180) / CGFloat(image.width),
                        min(pageSize.height * 0.3, 120) / CGFloat(image.height))
        let w = CGFloat(image.width) * scale
        let h = CGFloat(image.height) * scale
        let box = CGRect(x: (pageSize.width - w) / 2, y: (pageSize.height - h) / 2, width: w, height: h)
        return (box, try PDFStampImage(image))
    }

    func edit(_ commands: [PDFEdit]) {
        change { editor, id in try await editor.apply(commands, expected: id) }
    }

    func mark(_ style: PDFMarkupStyle) {
        edit(
            selection.map {
                PDFEdit(
                    page: $0.page, action: .markup(style, quads: $0.quads, color: style == .highlight ? .yellow : .red))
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
                let matches = try await current.reader.find(query, ignoreSpaces: true)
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
