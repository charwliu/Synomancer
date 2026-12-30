#if canImport(PDFRenderer)
    import MetalKit
    import PDFCore
    import PDFViewer
    @_spi(PDFReplay) import PDFRenderer
    import SwiftUI

    /// Keep PDFView's layout, navigation and hit testing. Only the visible base
    /// pages are replaced. Publish the whole viewport in one Metal command buffer.
    struct ReaderPDFReplay: View {
        let reader: PDFView
        let source: URL?
        let marks: (PDFPage) -> [PDFAnnotation]
        @Environment(\.displayScale) private var scale
        @State private var renderer: PDFMetalDocument?
        @State private var frame: Frame?
        @State private var failure: String?

        fileprivate struct Placement: Equatable {
            let page: Int
            let rotation: Int32
            let pixels: CGSize
            let region: CGRect
            let origin: CGPoint
        }
        fileprivate struct Request: Equatable {
            let size: CGSize
            let box: PDFDisplayBox
            let pages: [Placement]

            // Movement within the same high-zoom grid must not cancel in-flight tiles.
            var renderKey: Request {
                Request(size: .zero, box: box, pages: pages.map { p in
                    let region = PDFMetalDocument.usesViewportGrid(pixels: p.pixels, visible: p.region)
                        ? PDFMetalDocument.viewportCoverage(pixels: p.pixels, visible: p.region) : p.region
                    return Placement(page: p.page, rotation: p.rotation, pixels: p.pixels,
                                     region: region, origin: .zero)
                })
            }
        }
        fileprivate struct Frame {
            let request: Request
            let windows: [PDFMetalDocument.Viewport]
        }

        private func topLeft(_ rect: CGRect) -> CGRect {
            var r = rect.offsetBy(dx: -reader.bounds.minX, dy: -reader.bounds.minY)
            #if os(macOS)
                if !reader.isFlipped { r.origin.y = reader.bounds.height - r.maxY }
            #endif
            return r
        }

        private func viewport(_ size: CGSize) -> Request {
            let bounds = CGRect(
                x: 0, y: 0, width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            let box = reader.displayBox
            let pages = reader.visiblePages.compactMap { page -> Placement? in
                guard let doc = reader.document, page.document === doc else { return nil }
                let rect = topLeft(reader.convert(page.bounds(for: box), from: page).standardized)
                let pixels = CGRect(
                    x: (rect.minX * scale).rounded(), y: (rect.minY * scale).rounded(),
                    width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
                let visible = pixels.intersection(bounds)
                guard !visible.isEmpty else { return nil }
                return Placement(
                    page: doc.index(for: page) + 1, rotation: Int32(clamping: page.rotation), pixels: pixels.size,
                    region: visible.offsetBy(dx: -pixels.minX, dy: -pixels.minY), origin: visible.origin)
            }
            return Request(size: bounds.size, box: box, pages: pages)
        }

        private func reusable(_ request: Request) -> Frame? {
            guard let frame, frame.request.box == request.box, frame.request.pages.count == request.pages.count else {
                return nil
            }
            for (old, new) in zip(frame.request.pages, request.pages) {
                guard old.page == new.page, old.rotation == new.rotation, old.pixels == new.pixels,
                    old.region.contains(new.region)
                else { return nil }
            }
            return frame
        }

        private func draw(_ request: Request) async {
            guard !request.pages.isEmpty, failure == nil, reusable(request) == nil else { return }
            var page = request.pages[0].page
            do {
                guard let source else { throw PDFUnsupported("no file revision") }
                if renderer == nil {
                    let document = try await Task.detached(priority: .userInitiated) {
                        try PDFMetalDocument(data: Data(contentsOf: source, options: .mappedIfSafe))
                    }.value
                    try Task.checkCancellation()
                    renderer = document
                }
                guard let renderer else { return }
                let box: PDFDisplayBox
                switch request.box {
                case .cropBox: box = .cropBox
                case .mediaBox: box = .mediaBox
                case .trimBox: box = .trimBox
                case .bleedBox: box = .bleedBox
                case .artBox: box = .artBox
                @unknown default: throw PDFUnsupported("display box")
                }
                var windows = [PDFMetalDocument.Viewport]()
                var expanded = [Placement]()
                let previous = frame
                for p in request.pages {
                    page = p.page
                    let old = previous?.request.pages.firstIndex { $0.page == p.page }
                    let window = try await renderer.renderViewport(
                        page: p.page, box: box, rotation: p.rotation, pixels: p.pixels,
                        visible: p.region, previous: old.flatMap { previous?.windows[$0] })
                    windows.append(window)
                    expanded.append(Placement(page: p.page, rotation: p.rotation, pixels: p.pixels,
                                              region: window.coverage, origin: p.origin))
                }
                try Task.checkCancellation()
                frame = Frame(request: Request(size: request.size, box: request.box, pages: expanded), windows: windows)
            } catch {
                if !Task.isCancelled { failure = "MVG · \(page) · \(error)" }
            }
        }

        // Only live Reader markup is drawn above the immutable page texture.
        // The interpreter rejects unsupported embedded annotation appearances.
        private func marksLayer(_ request: Request) -> some View {
            Canvas { context, _ in
                for entry in request.pages {
                    guard let page = reader.document?.page(at: entry.page - 1), page.displaysAnnotations else {
                        continue
                    }
                    let annotations = marks(page)
                    guard !annotations.isEmpty else { continue }
                    let rect = topLeft(reader.convert(page.bounds(for: request.box), from: page))
                    let size = page.bounds(for: request.box).size
                    let rotated = !page.rotation.isMultiple(of: 180)
                    context.withCGContext { cg in
                        cg.saveGState()
                        defer { cg.restoreGState() }
                        cg.clip(to: rect)
                        cg.translateBy(x: rect.minX, y: rect.maxY)
                        cg.scaleBy(
                            x: rect.width / (rotated ? size.height : size.width),
                            y: -rect.height / (rotated ? size.width : size.height))
                        for annotation in annotations {
                            cg.saveGState()
                            if annotation.page == nil { page.transform(cg, for: request.box) }
                            annotation.draw(with: request.box, in: cg)
                            cg.restoreGState()
                        }
                    }
                }
            }
        }

        var body: some View {
            GeometryReader { proxy in
                TimelineView(.animation(minimumInterval: 1 / 30, paused: failure != nil)) { _ in
                    let request = viewport(proxy.size)
                    let ready = reusable(request)
                    ZStack {
                        Color(white: 0.42)
                        if let frame = ready {
                            Surface(frame: frame, request: request) { failure = "MVG · Metal presentation" }
                            marksLayer(request)
                            if let selection = reader.currentSelection {
                                Path { path in
                                    for page in reader.visiblePages {
                                        for line in selection.selectionsByLine() where line.pages.contains(page) {
                                            path.addRect(topLeft(reader.convert(line.bounds(for: page), from: page)))
                                        }
                                    }
                                }.fill(.blue.opacity(0.23))
                            }
                        }
                    }
                    .allowsHitTesting(false)
                    // A previous grid can cover only part of a resized grid.
                    // Restart when panning past its edge even if the grid key is unchanged.
                    .task(id: ready == nil ? request.renderKey : nil) {
                        if ready == nil { await draw(request) }
                    }
                }
                if let failure {
                    VStack {
                        Text(verbatim: failure)
                    }.padding().background(.regularMaterial).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }

        @MainActor fileprivate struct Surface {
            let frame: Frame
            let request: Request
            let failed: @MainActor @Sendable () -> Void

            func make() -> MTKView {
                let view = MTKView(frame: .zero, device: frame.windows.first?.tiles.first?.texture.device)
                view.isPaused = true
                view.enableSetNeedsDisplay = true
                view.autoResizeDrawable = false
                view.framebufferOnly = false
                view.colorPixelFormat = .bgra8Unorm
                #if os(iOS)
                (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                #else
                view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
                #endif
                view.clearColor = MTLClearColorMake(0.42, 0.42, 0.42, 1)
                return view
            }

            @MainActor final class Coordinator: NSObject, MTKViewDelegate {
                var surface: Surface?
                func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
                func draw(in view: MTKView) { surface?.present(view, self) }
                var queue: MTLCommandQueue?
                var previous: Request?
            }
            func makeCoordinator() -> Coordinator { Coordinator() }

            func update(_ view: MTKView, _ owner: Coordinator) {
                guard owner.previous != request else { return }
                owner.previous = request
                owner.surface = self
                view.delegate = owner
                view.drawableSize = request.size
                #if os(macOS)
                    view.needsDisplay = true
                #else
                    view.setNeedsDisplay()
                #endif
            }

            func present(_ view: MTKView, _ owner: Coordinator) {
                guard view.window != nil else { return }
                if owner.queue == nil { owner.queue = view.device?.makeCommandQueue() }
                guard let buffer = owner.queue?.makeCommandBuffer(),
                    let drawable = view.currentDrawable,
                    drawable.texture.width == Int(request.size.width),
                    drawable.texture.height == Int(request.size.height)
                else {
                    Task { @MainActor in failed() }
                    return
                }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = drawable.texture
                pass.colorAttachments[0].clearColor = view.clearColor
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                guard let clear = buffer.makeRenderCommandEncoder(descriptor: pass) else {
                    Task { @MainActor in failed() }
                    return
                }
                clear.endEncoding()
                guard let blit = buffer.makeBlitCommandEncoder() else {
                    Task { @MainActor in failed() }
                    return
                }
                for (index, p) in request.pages.enumerated() {
                    frame.windows[index].copies(in: p.region, origin: p.origin) { tile, src, dst in
                        blit.copy(
                            from: tile.texture, sourceSlice: 0, sourceLevel: 0,
                            sourceOrigin: MTLOrigin(x: Int(src.minX), y: Int(src.minY), z: 0),
                            sourceSize: MTLSize(width: Int(src.width), height: Int(src.height), depth: 1),
                            to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                            destinationOrigin: MTLOrigin(x: Int(dst.x), y: Int(dst.y), z: 0))
                    }
                }
                blit.endEncoding()
                let onFailure = failed
                buffer.addCompletedHandler { command in
                    if command.status == .error { Task { @MainActor in onFailure() } }
                }
                buffer.present(drawable)
                buffer.commit()
            }
        }
    }
    #if os(macOS)
        extension ReaderPDFReplay.Surface: NSViewRepresentable {
            func makeNSView(context: Context) -> MTKView { make() }
            func updateNSView(_ view: MTKView, context: Context) { update(view, context.coordinator) }
        }
    #else
        extension ReaderPDFReplay.Surface: UIViewRepresentable {
            func makeUIView(context: Context) -> MTKView { make() }
            func updateUIView(_ view: MTKView, context: Context) { update(view, context.coordinator) }
        }
    #endif
#endif
