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
    @Environment(\.displayScale) private var displayScale
    @State private var viewport: CGFloat = 0
    @State private var zoom: CGFloat = 1
    @State private var customDPI = ""
    @State private var result: PDFRedactedCopy?
    @State private var renderer: PDFMetalDocument?
    @State private var preview: CGImage?
    @State private var index = 0
    @State private var exporting = false
    @State private var failure: String?
    private var pages: [Int] { Set(selection.map(\.page)).sorted() }

    private var customResolution: PDFRedactedCopy.Resolution? {
        guard let dpi = Int(customDPI), dpi > 0 else { return nil }
        return .init(rawValue: dpi)
    }

    private var pixelWidth: CGFloat { ceil(viewport * zoom * displayScale) }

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
            HStack {
                Picker("Resolution", selection: $resolution) {
                    Text("Native").tag(PDFRedactedCopy.Resolution.native)
                    ForEach([300, 600, 1200], id: \.self) { dpi in
                        Text("\(dpi) DPI").tag(PDFRedactedCopy.Resolution(rawValue: dpi)!)
                    }
                    if ![0, 300, 600, 1200].contains(resolution.rawValue) {
                        Text("\(resolution.rawValue) DPI").tag(resolution)
                    }
                }.pickerStyle(.menu).labelsHidden()
                TextField("Custom DPI", text: $customDPI)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 120)
                Button("Apply") {
                    if let customResolution { resolution = customResolution }
                }.disabled(customResolution == nil)
            }
            Group {
                if resolution == .native {
                    Text("Check the preview. Native output converts text to outlines, removes whole glyphs touching a mark and preserves image resolution. Links and editable annotations are removed. If unsupported, choose a DPI setting.")
                } else {
                    Text("Check the masked areas before exporting. The copy turns every page into an image. Text, links and editable annotations are removed. The original file is unchanged.")
                }
            }.font(.callout)
            Picker("Preview zoom", selection: $zoom) {
                Text("Fit Width").tag(CGFloat(1))
                Text("2×").tag(CGFloat(2))
                Text("4×").tag(CGFloat(4))
            }.pickerStyle(.segmented)
            GeometryReader { geometry in
                Group {
                    if let failure {
                        ContentUnavailableView("Cannot prepare copy", systemImage: "exclamationmark.triangle",
                                               description: Text(verbatim: failure))
                    } else if let preview {
                        ScrollView([.horizontal, .vertical]) {
                            Image(decorative: preview, scale: displayScale)
                                .resizable().frame(width: viewport * zoom,
                                    height: viewport * zoom * CGFloat(preview.height) / CGFloat(preview.width))
                                .overlay {
                                    if let renderer, let result, pages.indices.contains(index),
                                       pixelWidth > CGFloat(preview.width) {
                                        let page = pages[index]
                                        RedactionDetail(renderer: renderer, page: page, size: revision.sizes[page - 1],
                                            width: pixelWidth, viewport: geometry.size,
                                            quartzSource: backend == .quartz ? result.data : nil, failure: $failure)
                                            .id(PreviewKey(document: ObjectIdentifier(renderer), index: index, width: pixelWidth))
                                    }
                                }
                        }
                    } else {
                        ProgressView("Preparing copy…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: geometry.size.width, initial: true) { _, width in viewport = width }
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
        .task(id: PreviewKey(document: renderer.map(ObjectIdentifier.init), index: index, width: pixelWidth)) {
            preview = nil
            guard pixelWidth > 0, let renderer, let result, pages.indices.contains(index) else { return }
            failure = nil
            let page = pages[index]
            do {
                let image = try await renderer.pageImage(page: page, width: pixelWidth, size: revision.sizes[page - 1],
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

    private struct PreviewKey: Hashable {
        let document: ObjectIdentifier?
        let index: Int
        let width: CGFloat
    }
}

// Keep the whole-page image visible while scrolling. Repaint only the visible area at display scale.
private struct RedactionDetail: View {
    let renderer: PDFMetalDocument
    let page: Int
    let size: CGSize
    let width: CGFloat
    let viewport: CGSize
    let quartzSource: Data?
    @Binding var failure: String?
    @State private var tiles: [Tile] = []

    private struct Tile {
        let rect: CGRect
        let image: CGImage
    }

    var body: some View {
        GeometryReader { proxy in
            let full = CGSize(width: width, height: ceil(width * size.height / size.width))
            let sx = full.width / proxy.size.width
            let sy = full.height / proxy.size.height
            let frame = proxy.frame(in: .scrollView)
            let visible = CGRect(origin: CGPoint(x: -frame.minX, y: -frame.minY), size: viewport)
                .applying(CGAffineTransform(scaleX: sx, y: sy)).integral
                .intersection(CGRect(origin: .zero, size: full))
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(tiles.indices, id: \.self) { index in
                    let tile = tiles[index]
                    Image(decorative: tile.image, scale: 1).resizable()
                        .frame(width: tile.rect.width / sx, height: tile.rect.height / sy)
                        .offset(x: tile.rect.minX / sx, y: tile.rect.minY / sy)
                }
            }
            .task(id: visible) {
                guard !visible.isEmpty else { return }
                do {
                    try await Task.sleep(for: .milliseconds(75))
                    tiles = []
                    for y in stride(from: visible.minY, to: visible.maxY, by: 2048) {
                        for x in stride(from: visible.minX, to: visible.maxX, by: 2048) {
                            let rect = CGRect(x: x, y: y, width: 2048, height: 2048).intersection(visible)
                            let image = try await renderer.pageRegion(page: page, size: size, pixels: full,
                                region: rect, annotations: .omitted, quartzSource: quartzSource)
                            try Task.checkCancellation()
                            tiles.append(Tile(rect: rect, image: image))
                        }
                    }
                } catch {
                    if !Task.isCancelled { failure = String(describing: error) }
                }
            }
        }.allowsHitTesting(false)
    }
}
