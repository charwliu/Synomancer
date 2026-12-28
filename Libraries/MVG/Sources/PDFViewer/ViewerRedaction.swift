import PDFRenderer
@_spi(PDFRendering) import PDFCore
import SwiftUI
import UniformTypeIdentifiers

extension ViewerRevision {
    func redactedCopy(_ selection: [PDFTextFragment], style: PDFRedactedCopy.Style,
                      resolution: PDFRedactedCopy.Resolution = .native) async throws -> PDFRedactedCopy {
        guard canEditPages, reader.allowsCopying else { throw PDFUnsupported("Redaction is unavailable for this document") }
        var regions = [Int: [CGRect]]()
        var budget = 10_000
        for fragment in selection {
            try Task.checkCancellation()
            guard fragment.page > 0, fragment.page <= geometries.count,
                  !fragment.quads.isEmpty, fragment.quads.count <= budget else {
                throw PDFUnsupported("Invalid or oversized redaction selection")
            }
            budget -= fragment.quads.count
            let inverse = geometries[fragment.page - 1].userToPage.inverted()
            for quad in fragment.quads {
                var bounds = CGRect.null
                for point in quad.points {
                    let user = point.applying(inverse)
                    guard user.x.isFinite, user.y.isFinite else { throw PDFUnsupported("Invalid selection") }
                    bounds = bounds.union(CGRect(origin: user, size: .zero))
                }
                regions[fragment.page, default: []].append(bounds)
            }
        }
        return try PDFRedactedCopy(source: copy.data, pageCount: reader.count, regions: regions, style: style, resolution: resolution)
    }
}

struct ViewerRedaction: View {
    let revision: ViewerRevision
    let selection: [PDFTextFragment]
    let backend: PDFDrawingBackend
    @Environment(\.dismiss) private var dismiss
    @State private var style = PDFRedactedCopy.Style.blackout
    @State private var resolution = PDFRedactedCopy.Resolution.native
    @State private var result: PDFRedactedCopy?
    @State private var renderer: PDFMetalDocument?
    @State private var preview: CGImage?
    @State private var index = 0
    @State private var exporting = false
    @State private var failure: String?
    private var pages: [Int] { Set(selection.map(\.page)).sorted() }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Close") { dismiss() }
                Spacer()
                Button("Export Copy…") { exporting = true }
                    .disabled(result == nil || preview == nil || failure != nil)
            }
            Picker("Redaction", selection: $style) {
                Text("Blackout").tag(PDFRedactedCopy.Style.blackout)
                Text("Erase").tag(PDFRedactedCopy.Style.erase)
            }.pickerStyle(.segmented)
            Picker("Resolution", selection: $resolution) {
                Text("Native").tag(PDFRedactedCopy.Resolution.native)
                Text("300 DPI").tag(PDFRedactedCopy.Resolution.dpi300)
                Text("600 DPI").tag(PDFRedactedCopy.Resolution.dpi600)
            }.pickerStyle(.segmented)
            Group {
                if resolution == .native {
                    Text("Check the preview. Native output converts text to outlines, removes whole glyphs touching a mark and preserves image resolution. Links and editable annotations are removed. If unsupported, choose a DPI setting.")
                } else {
                    Text("Check the masked areas before exporting. The copy turns every page into an image. Text, links and editable annotations are removed. The original file is unchanged.")
                }
            }.font(.callout)
            if let failure {
                ContentUnavailableView("Cannot prepare copy", systemImage: "exclamationmark.triangle",
                                       description: Text(verbatim: failure))
            } else if let preview {
                ScrollView([.horizontal, .vertical]) {
                    Image(decorative: preview, scale: 2)
                }
            } else {
                Spacer()
                ProgressView("Preparing copy…")
                Spacer()
            }
            if pages.indices.contains(index) {
                HStack {
                    Button("Previous") { index -= 1 }.disabled(index == 0)
                    Spacer()
                    Text("Page \(pages[index]) · \(index + 1) of \(pages.count)")
                    Spacer()
                    Button("Next") { index += 1 }.disabled(index + 1 >= pages.count)
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 720, minHeight: 460, idealHeight: 820)
        #endif
        .task(id: ExportKey(style: style, resolution: resolution)) {
            result = nil
            renderer = nil
            preview = nil
            failure = nil
            do {
                let copy = try await revision.redactedCopy(selection, style: style, resolution: resolution)
                let document = try PDFMetalDocument(viewerData: copy.data, password: nil)
                try Task.checkCancellation()
                result = copy
                renderer = document
            } catch {
                if !Task.isCancelled { failure = String(describing: error) }
            }
        }
        .task(id: PreviewKey(document: renderer.map(ObjectIdentifier.init), index: index)) {
            preview = nil
            guard let renderer, let result, pages.indices.contains(index) else { return }
            failure = nil
            let page = pages[index]
            do {
                let image = try await renderer.pageImage(page: page, width: 1600, size: revision.sizes[page - 1],
                    annotations: .omitted, quartzSource: backend == .quartz ? result.data : nil)
                try Task.checkCancellation()
                preview = image
            } catch {
                if !Task.isCancelled { failure = String(describing: error) }
            }
        }
        .fileExporter(isPresented: $exporting, document: result.map { PDFCopy($0.data) },
                      contentType: .pdf, defaultFilename: "Redacted") { outcome in
            switch outcome {
            case .success: dismiss()
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    private struct ExportKey: Equatable {
        let style: PDFRedactedCopy.Style
        let resolution: PDFRedactedCopy.Resolution
    }

    private struct PreviewKey: Equatable {
        let document: ObjectIdentifier?
        let index: Int
    }
}
