import PDFKit
import QuartzCore

/// Raster coordinates are in backing pixels, with the origin at the top left.
private struct ReaderPDFLegacyRaster: Equatable, Sendable {
    let index: Int
    let box: Int
    let rotation: Int
    let size: CGSize
    let region: CGRect
}

private struct ReaderPDFSheet: Sendable {
    let pages: [ReaderPDFLegacyRaster]
    let images: [CGImage]
    var bytes: Int { images.reduce(0) { $0 + $1.bytesPerRow * $1.height } }
}

/// Never use the live PDFKit document on a rendering thread. A renderer owns
/// its own file handle and serializes draws, including the two halves of a spread.
private actor ReaderPDFRenderer {
    let url: URL
    private var document: CGPDFDocument?

    init(url: URL) { self.url = url }

    func draw(_ pages: [ReaderPDFLegacyRaster]) -> ReaderPDFSheet? {
        guard !Task.isCancelled else { return nil }
        if document == nil { document = CGPDFDocument(url as CFURL) }
        guard let document, document.isUnlocked else { return nil }
        var images: [CGImage] = []
        for spec in pages {
            guard !Task.isCancelled, let page = document.page(at: spec.index + 1),
                  let box = CGPDFBox(rawValue: Int32(spec.box)) else { return nil }
            let region = spec.region
            guard let context = CGContext(data: nil, width: Int(region.width), height: Int(region.height),
                                          bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.saveGState()
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(origin: .zero, size: region.size))
            context.restoreGState()
            context.translateBy(x: -region.minX, y: region.maxY - spec.size.height)
            let rotation = Int32(spec.rotation) - page.rotationAngle
            // Normalize the rotated box explicitly. Quartz can center an
            // unscaled page inside a larger destination rectangle.
            let bounds = page.getBoxRect(box).intersection(page.getBoxRect(.mediaBox))
            guard !bounds.isEmpty else { return nil }
            let transform = page.getDrawingTransform(box, rect: bounds, rotate: rotation, preserveAspectRatio: true)
            let mapped = bounds.applying(transform).standardized
            guard !mapped.isEmpty else { return nil }
            context.scaleBy(x: spec.size.width / mapped.width, y: spec.size.height / mapped.height)
            context.translateBy(x: -mapped.minX, y: -mapped.minY)
            context.concatenate(transform)
            context.drawPDFPage(page)
            guard !Task.isCancelled, let image = context.makeImage() else { return nil }
            images.append(image)
        }
        return ReaderPDFSheet(pages: pages, images: images)
    }
}

@MainActor
final class ReaderPDFLegacyPageBuffer: ReaderPDFPageBuffering {
    var defersPosition: Bool { false }
    func scaleChanged(in view: PDFView, prefetch: () -> Void) {
        reset()
        prefetch()
    }
    func refreshVisible(_ page: PDFPage, in view: PDFView) {}

    private weak var source: PDFDocument?
    private var renderer: ReaderPDFRenderer?
    private var cache: [ReaderPDFSheet] = []
    private struct Job {
        let pages: [ReaderPDFLegacyRaster]
        let task: Task<ReaderPDFSheet?, Never>
    }
    private var jobs: [Job] = []
    private var pending: Task<Void, Never>?
    private(set) var requestedPage: PDFPage?
    private var front: [CALayer] = []
    private var back: [CALayer] = []
    private var staged: [ReaderPDFLegacyRaster]?
    private var enabled = true
    #if os(macOS)
    private let budget = 192 * 1024 * 1024
    #else
    private let budget = 96 * 1024 * 1024
    #endif

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if !enabled { reset() }
    }

    func cancelRequest() {
        pending?.cancel()
        pending = nil
        requestedPage = nil
    }

    func reset() {
        cancelRequest()
        for job in jobs { job.task.cancel() }
        jobs.removeAll()
        cache.removeAll()
        source = nil
        renderer = nil
        suspend()
    }

    func suspend(keepingPaper: Bool = false) {
        discardBack()
        front.forEach { $0.removeFromSuperlayer() }
        front.removeAll()
    }

    func discardBack() {
        staged = nil
        back.forEach { $0.removeFromSuperlayer() }
        back.removeAll()
    }

    private func stops(_ view: PDFView, _ document: PDFDocument) -> ReaderPDFPageStops {
        .init(pageCount: document.pageCount, spread: view.displayMode.readerShowsSpread, cover: view.displaysAsBook)
    }

    private func plan(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) -> [ReaderPDFLegacyRaster]? {
        guard enabled, let document = view.document, page.document === document, !document.isLocked,
              let url = document.documentURL, url.isFileURL, !view.bounds.isEmpty,
              let indices = stops(view, document).pages(containing: document.index(for: page)) else { return nil }
        #if os(macOS)
        guard let display = view.window?.backingScaleFactor else { return nil }
        #else
        guard view.window != nil else { return nil }
        let display = view.traitCollection.displayScale
        #endif
        if source !== document {
            reset()
            source = document
            renderer = ReaderPDFRenderer(url: url)
        }
        let scale = view.scaleFactor * display
        guard scale.isFinite, scale > 0 else { return nil }
        var pages: [ReaderPDFLegacyRaster] = []
        for index in indices {
            guard let item = document.page(at: index), item.pageRef?.pageNumber == index + 1 else { return nil }
            let box = item.bounds(for: view.displayBox)
            let rotated = !item.rotation.isMultiple(of: 180)
            let size = CGSize(width: ((rotated ? box.height : box.width) * scale).rounded(),
                              height: ((rotated ? box.width : box.height) * scale).rounded())
            guard size.width >= 1, size.height >= 1, size.width < 1e7, size.height < 1e7 else { return nil }
            // At high zoom only retain the portion near the landing position.
            let width = min(size.width, ceil(view.bounds.width * display) + 8)
            let height = min(size.height, ceil(view.bounds.height * display) + 8)
            let x = (size.width - width) * CGFloat(viewport?.horizontalFraction ?? 0)
            let y = (size.height - height) * CGFloat(viewport?.verticalFraction ?? 0)
            let region = CGRect(x: x.rounded(), y: y.rounded(), width: width, height: height)
            guard region.minX.isFinite, region.minY.isFinite, width * height * 4 <= CGFloat(budget / 2) else { return nil }
            pages.append(.init(index: index, box: view.displayBox.rawValue, rotation: item.rotation, size: size, region: region))
        }
        guard pages.reduce(0, { $0 + $1.region.width * $1.region.height * 4 }) <= CGFloat(budget / 2) else { return nil }
        return pages
    }

    private func fetch(_ pages: [ReaderPDFLegacyRaster], priority: TaskPriority) -> Task<ReaderPDFSheet?, Never>? {
        if let job = jobs.first(where: { $0.pages == pages }) { return job.task }
        guard let renderer else { return nil }
        let task = Task(priority: priority) { [weak self] () -> ReaderPDFSheet? in
            let sheet = await renderer.draw(pages)
            guard !Task.isCancelled, let self, self.renderer === renderer else { return nil }
            jobs.removeAll { $0.pages == pages }
            if let sheet {
                cache.append(sheet)
                while cache.reduce(0, { $0 + $1.bytes }) > budget { cache.removeFirst() }
            }
            return sheet
        }
        jobs.append(Job(pages: pages, task: task))
        return task
    }

    func prefetch(around page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) {
        guard enabled, requestedPage == nil, let document = view.document, page.document === document else { return }
        let stops = stops(view, document)
        let index = document.index(for: page)
        let neighbors = [true, false].compactMap { stops.nextPage(from: index, forward: $0) }
        let plans = ([index] + neighbors).compactMap { document.page(at: $0) }.compactMap { plan($0, in: view, viewport: viewport) }
        jobs.removeAll { job in
            guard !plans.contains(job.pages) else { return false }
            job.task.cancel()
            return true
        }
        cache.removeAll { !plans.contains($0.pages) }
        for pages in plans where !cache.contains(where: { $0.pages == pages }) {
            _ = fetch(pages, priority: .utility)
        }
    }

    /// A hit commits synchronously. A miss leaves the current page and its hit
    /// testing intact until both halves of the requested sheet are ready.
    func request(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?, commit: @escaping () -> Void) {
        cancelRequest()
        guard let pages = plan(page, in: view, viewport: viewport),
              !cache.contains(where: { $0.pages == pages }) else { commit(); return }
        // Rapid key repeats supersede outstanding speculative draws.
        jobs.removeAll { job in
            guard job.pages != pages else { return false }
            job.task.cancel()
            return true
        }
        guard let task = fetch(pages, priority: .userInitiated) else { commit(); return }
        requestedPage = page
        pending = Task { [weak self, weak view] in
            _ = await task.value
            guard !Task.isCancelled, let self, requestedPage === page else { return }
            requestedPage = nil
            pending = nil
            guard let view, view.document === page.document, view.window != nil else { return }
            commit()
        }
    }

    @discardableResult
    func prepare(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) async -> ReaderPDFPreparation {
        guard let pages = plan(page, in: view, viewport: viewport) else { return .native }
        if cache.contains(where: { $0.pages == pages }) { return .ready }
        return await fetch(pages, priority: .userInitiated)?.value == nil ? .native : .ready
    }

    func presentOpening(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) async -> Bool {
        await prepare(page, in: view, viewport: viewport)
        guard !Task.isCancelled, view.window != nil, page.document === view.document else { return false }
        present(page, in: view, viewport: viewport)
        return true
    }

    @discardableResult func stage(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) -> Bool {
        stageSheet(page, in: view, viewport: viewport)
        // Legacy turns allow PDFKit to draw an unbuffered sheet.
        return true
    }

    private func stageSheet(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) {
        guard let pages = plan(page, in: view, viewport: viewport), let host = view.documentView,
              let document = view.document, view.currentSelection == nil else { discardBack(); return }
        #if os(macOS)
        guard let root = host.layer else { discardBack(); return }
        #else
        let root = host.layer
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if staged == pages, back.allSatisfy({ $0.superlayer === root }) { return }
        discardBack()
        guard let sheet = cache.first(where: { $0.pages == pages }) else { return }
        for (spec, image) in zip(pages, sheet.images) {
            guard let item = document.page(at: spec.index) else { discardBack(); return }
            let frame = host.convert(view.convert(item.bounds(for: view.displayBox), from: item), from: view).standardized
            let sx = frame.width / spec.size.width
            let sy = frame.height / spec.size.height
            let crop = spec.region
            let layer = CALayer()
            layer.contents = image
            layer.zPosition = 1
            layer.frame = CGRect(x: frame.minX + crop.minX * sx, y: frame.minY + crop.minY * sy,
                                 width: crop.width * sx, height: crop.height * sy)
            layer.isOpaque = true
            layer.name = "ReaderPDFBufferedPage"
            let annotations = item.annotations.filter { $0.shouldDisplay && $0.type != "Link" }
            guard !annotations.contains(where: { $0.type == "Widget" }) else { discardBack(); return }
            if !annotations.isEmpty {
                guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { discardBack(); return }
                context.translateBy(x: -crop.minX, y: crop.maxY - spec.size.height)
                let size = item.bounds(for: view.displayBox).size
                let rotated = !spec.rotation.isMultiple(of: 180)
                context.scaleBy(x: spec.size.width / (rotated ? size.height : size.width),
                                y: spec.size.height / (rotated ? size.width : size.height))
                for annotation in annotations {
                    context.saveGState()
                    annotation.draw(with: view.displayBox, in: context)
                    context.restoreGState()
                }
                let marks = CALayer()
                marks.frame = layer.bounds
                marks.contents = context.makeImage()
                layer.addSublayer(marks)
            }
            root.addSublayer(layer)
            back.append(layer)
        }
        staged = pages
    }

    func present(_ page: PDFPage, in view: PDFView, viewport: ReaderPDFPageTurnViewport?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage(page, in: view, viewport: viewport)
        front.forEach { $0.removeFromSuperlayer() }
        staged = nil
        swap(&front, &back)
        back.removeAll()
        CATransaction.commit()
        prefetch(around: page, in: view, viewport: viewport)
    }
}
