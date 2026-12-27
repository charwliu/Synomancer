import Foundation
import Metal
import PDFPageProgram
import SwiftUI
import UniformTypeIdentifiers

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
    let editor: PDFEditingDocument
    let renderer: PDFMetalDocument
    let sizes: [CGSize]
    let copy: PDFCopy
    let canUndo, canRedo: Bool

    static func open(_ file: URL) async throws -> Self {
        let data = try Data(contentsOf: file)
        return try await load(PDFEditingDocument(data: data))
    }

    static func load(_ editor: PDFEditingDocument) async throws -> Self {
        let id = await editor.revision
        let bytes = await editor.data
        let reader = try PDFReadingDocument(data: bytes)
        let renderer = try PDFMetalDocument(data: bytes)
        guard reader.count <= 100_000 else { throw PDFUnsupported("viewer page count") }
        var sizes = [CGSize]()
        for n in 1...reader.count {
            try Task.checkCancellation()
            sizes.append(try await reader.geometry(n).size)
        }
        guard id == (await editor.revision) else { throw PDFUnsupported("stale revision") }
        return Self(
            id: id, reader: reader, editor: editor, renderer: renderer, sizes: sizes,
            copy: PDFCopy(bytes), canUndo: await editor.canUndo, canRedo: await editor.canRedo)
    }

    // A presentation copy of the completed MVG texture. The page never goes
    // through a system PDF drawing context, including on unsupported content.
    func image(_ number: Int, width: CGFloat) async throws -> CGImage {
        let size = sizes[number - 1]
        let scale = min(
            width / size.width, sqrt(12_000_000 / (size.width * size.height)), 8192 / max(size.width, size.height))
        let w = max(1, Int(ceil(size.width * scale)))
        let h = max(1, Int(ceil(size.height * scale)))
        let tile = try await renderer.render(page: number, pixels: CGSize(width: w, height: h))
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
    var error: String?
    var selection = [PDFTextFragment]()
    var hits = [PDFTextMatch]()
    var hitIndex = 0
    var operation = false
    var searching = false
    var dirty = false
    var jump: Int?
    var displayPage = 1
    var active: (Int, PDFReadingAnnotation)?
    var draft = ""
    var textBox: (Int, CGRect)?
    var note: (Int, CGPoint)?
    var searchTask: Task<Void, Never>?
    var dragTask: Task<Void, Never>?

    func cancel() {
        searchTask?.cancel()
        dragTask?.cancel()
        searching = false
    }

    func open(_ url: URL, initial: Int) async {
        cancel()
        current = nil
        dirty = false
        active = nil
        note = nil
        textBox = nil
        selection = []
        hits = []
        error = nil
        do {
            let loaded = try await ViewerRevision.open(url)
            try Task.checkCancellation()
            current = loaded
            displayPage = min(max(1, initial), loaded.reader.count)
            jump = displayPage
        } catch is CancellationError {} catch { self.error = String(describing: error) }
    }

    func change(target: Int? = nil, _ action: @Sendable @escaping (ViewerRevision) async throws -> Void) {
        guard let old = current, !operation else { return }
        cancel()
        operation = true
        Task {
            defer { operation = false }
            do {
                try await action(old)
                let updated = try await ViewerRevision.load(old.editor)
                guard current?.id == old.id else { return }
                selection = []
                hits = []
                current = updated
                dirty = true
                displayPage = min(updated.reader.count, max(1, target ?? displayPage))
                jump = displayPage
            } catch { self.error = String(describing: error) }
        }
    }

    func organize(_ operation: PDFPageOperation) {
        let page = displayPage
        let target = switch operation {
        case .moveEarlier: page - 1
        case .moveLater, .insertBlank, .duplicate: page + 1
        case .delete: page
        }
        change(target: target) { revision in
            try await revision.editor.organize(operation, page: page, expected: revision.id)
        }
    }

    func edit(_ commands: [PDFEdit]) {
        change { revision in try await revision.editor.apply(commands, expected: revision.id) }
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
