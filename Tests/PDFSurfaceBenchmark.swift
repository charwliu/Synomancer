// Standalone Release host. Build PDFViewer with ENABLE_TESTABILITY=YES.
// Generate pdf-cid-window with Tests/create-pdf-cid-window-fixture.py.
// Run from .build on Mac or bundle that directory in the iPad test app.
// Pass trace for GPU and presentation timestamps. Add pages for per-page
// spread and zoom timings. Use serial for the spread control or baseline
// to retain the normal scroll margin when shrinking a spread.
// Add pan to move 16 points immediately after zoom, previous to redraw
// the whole window on a miss. Compare font changes with separate builds.
// For continuous motion, pass book=/path/to/book.pdf (bundle-relative on iPad).
// Use readback only in a separate pixel run. Analyze with pdf-motion-report.py.
import Foundation
@preconcurrency import Metal
import MetalKit
@_spi(PDFRendering) import PDFCore
@_spi(PDFReplay) import PDFRenderer

@_spi(Reader) import MVGPresentation
@testable import PDFViewer

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif
func footprint() -> UInt64 {
    var t = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: t) / 4)
    let r = withUnsafeMutablePointer(to: &t) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(r == KERN_SUCCESS)
    return UInt64(t.ledger_phys_footprint_peak)
}
func prepare() throws -> Data {
    #if os(macOS)
        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(
            "pdf-cid-window")
    #else
        let dir = Bundle.main.resourceURL!.appendingPathComponent("pdf-cid-window")
    #endif
    let font = try Data(contentsOf: dir.appendingPathComponent("subset.otf"))
    let codes = try Data(contentsOf: dir.appendingPathComponent("codes.txt"))
    precondition(codes.count == 8192)
    var bodies = [String]()
    for p in 0..<12 {
        var ops = "BT /F 28 Tf 4 Tc\n"
        for r in 0..<32 {
            let i = ((p * 7 + r) % 64) * 128
            ops += "1 0 0 1 0 \(998-32*r) Tm <\(String(decoding:codes[i..<i+128],as:UTF8.self))> Tj\n"
        }
        bodies.append(ops + "ET")
    }
    let kids = bodies.indices.map { "\(5 + 2 * $0) 0 R" }.joined(separator: " ")
    var objects = [
        Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
        Data(
            "<< /Type /Pages /Count 12 /Kids [\(kids)] /MediaBox [0 0 1024 1024] /Resources << /Font << /F 3 0 R >> >> >>"
                .utf8),
        Data(
            "<< /Type /Font /Subtype /Type0 /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType0 /DW 1000 /FontDescriptor << /FontFile3 4 0 R >> >>] >>"
                .utf8),
        Data("<< /Subtype /OpenType /Length \(font.count) >>\nstream\n".utf8) + font + Data("\nendstream".utf8),
    ]
    for body in bodies {
        objects.append(Data("<< /Type /Page /Parent 2 0 R /Contents \(objects.count + 2) 0 R >>".utf8))
        objects.append(Data("<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream".utf8))
    }
    var data = Data("%PDF-1.7\n".utf8)
    var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
    for (i, object) in objects.enumerated() {
        xref += String(format: "%010d 00000 n \n", data.count)
        data += Data("\(i+1) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
    }
    data += Data(
        "\(xref)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(data.count)\n%%EOF\n".utf8)
    return data
}
// Wait for a visible host window before starting the first page measurement.
@MainActor final class TransactionMarker {
    private let layer = CAMetalLayer()
    private let queue: any MTLCommandQueue
    private var armed: (any CAMetalDrawable)?
    private(set) var time: Double?

    init(_ view: QAView) {
        let device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        layer.device = device
        layer.framebufferOnly = false
        layer.presentsWithTransaction = true
        layer.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        layer.drawableSize = CGSize(width: 4, height: 4)
        layer.zPosition = 1000
        #if os(macOS)
            view.wantsLayer = true
            view.layer!.addSublayer(layer)
        #else
            view.layer.addSublayer(layer)
        #endif
    }

    // Prepare before the timed input. No GPU wait in the draw callback.
    func arm(_ index: Int) async throws {
        time = nil
        guard let drawable = layer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { exit(10) }
        // A blit avoids bringing up a render pipeline on the compute path.
        let seed = [UInt32](repeating: index.isMultiple(of: 2) ? 0xff0000ff : 0xffff00ff, count: 256)
        let source = queue.device.makeBuffer(bytes: seed, length: 1024, options: .storageModeShared)!
        let blit = buffer.makeBlitCommandEncoder()!
        blit.copy(from: source, sourceOffset: 0, sourceBytesPerRow: 256, sourceBytesPerImage: 1024,
                  sourceSize: MTLSize(width: 4, height: 4, depth: 1), to: drawable.texture,
                  destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        buffer.commit()
        await buffer.completed()
        guard buffer.status == .completed else { exit(11) }
        armed = drawable
    }

    func present() {
        guard let drawable = armed else { return }
        armed = nil
        drawable.addPresentedHandler { [weak self] item in
            let timestamp = item.presentedTime
            Task { @MainActor in self?.time = timestamp }
        }
        drawable.present()
    }
}

@MainActor final class QAView: PDFView {
    override var supportsMetalPages: Bool { true }
    var draws = 0
    var cost = 0.0
    override func draw(_ page: PDFPage, to context: CGContext) {
        let t = CACurrentMediaTime()
        super.draw(page, to: context)
        cost += (CACurrentMediaTime() - t) * 1000
        draws += 1
    }
}
// Check the seam with real CID ink as well as the solid-color geometry tests.
// Run after the last timed step so readback never enters the latency sample.
@MainActor func verifyPan(_ data: Data) async throws {
    let doc = try PDFMetalDocument(data: data)
    let size = CGSize(width: 656, height: 256)
    func page(_ n: Int, _ y: Int, _ side: Int) -> ScreenPage {
        let x = n == 1 ? 320 - side : 336
        let frame = CGRect(x: x, y: -y, width: side, height: side)
        let visible = CGRect(origin: .zero, size: size).intersection(frame)
            .offsetBy(dx: -frame.minX, dy: -frame.minY)
        return ScreenPage(number: n, box: .mediaBox, rotation: 0, frame: frame, visible: visible)
    }
    let first = ScreenPage(number: 1, box: .mediaBox, rotation: 0,
                           frame: CGRect(x: -880, y: -400, width: 1536, height: 1536),
                           visible: CGRect(x: 880, y: 400, width: 656, height: 256))
    let old = try await ScreenFrame.render([first], size: size, document: doc, previous: nil)
    let frame = try await ScreenFrame.render([page(1, 200, 768), page(2, 200, 768)],
                                             size: size, document: doc, previous: old)
    let pages = [page(1, 248, 768), page(2, 248, 768)]
    let pan = try await ScreenFrame.render(pages, size: size, document: doc, previous: frame)
    let reference = try await ScreenFrame.render(pages, size: size, document: doc, previous: nil, serial: true)
    guard pan.windows[1]?.tiles.count == 2, reference.windows.count == 2,
          pan.windows[1]?.tiles.first?.texture === frame.windows[1]?.tiles.first?.texture,
          let device = MTLCreateSystemDefaultDevice() else { exit(17) }
    let engine = try ScreenCompositor(device: device)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                              width: 656, height: 256, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = [.renderTarget, .shaderWrite]
    func pixels(_ f: ScreenFrame) async throws -> [UInt32] {
        guard let texture = device.makeTexture(descriptor: descriptor) else { exit(18) }
        let command = try engine.encode(f, into: texture)
        await withCheckedContinuation { continuation in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        guard command.status == .completed else { exit(19) }
        var output = [UInt32](repeating: 0, count: 656 * 256)
        output.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: 656 * 4, from: MTLRegionMake2D(0, 0, 656, 256), mipmapLevel: 0)
        }
        return output
    }
    let actual = try await pixels(pan)
    let expected = try await pixels(reference)
    let bad = actual.indices.filter { actual[$0] != expected[$0] }.count
    print("CIDPAN", bad)
    guard bad == 0 else { exit(20) }
}

// Drive the actual scroll view once per display callback. These are timed
// trajectories, not physical touch events. Use book=<path> or a bundle name.
// Add readback in a separate run to sample the composited drawable.
@MainActor final class BookMotion: NSObject {
    private var start: Double?
    private var change: (Double) -> Void = { _ in }
    private var done: CheckedContinuation<Void, Never>?
    private var phase = ""
    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        if start == nil { start = now }
        guard let start else { return }
        let t = min(1, (now - start) / 1.2)
        print("TICK", phase, now, link.duration, CACurrentMediaTime())
        change(t)
        if t >= 1 {
            link.invalidate()
            done?.resume()
            done = nil
            change = { _ in }
        }
    }
    func play(_ view: QAView, _ phase: String, _ change: @escaping (Double) -> Void) async {
        self.phase = phase
        self.change = change
        start = nil
        #if os(macOS)
        guard let window = view.window else { exit(36) }
        let link = window.displayLink(target: self, selector: #selector(tick))
        #else
        let link = CADisplayLink(target: self, selector: #selector(tick))
        #endif
        await withCheckedContinuation { continuation in
            done = continuation
            link.add(to: .main, forMode: .common)
        }
    }
}

@MainActor func measureBook(_ view: QAView, _ doc: PDFDocument) async throws {
    guard let surface = view.metalSurface, let page = doc.page(at: min(24, doc.pageCount - 1)) else { exit(30) }
    view.displayMode = .singlePageContinuous
    view.scaleFactor = 1
    view.go(to: page)
    let read = CommandLine.arguments.contains("readback")
    let motionTrace = CommandLine.arguments.contains("motionTrace")
    let memoryTrace = CommandLine.arguments.contains("memoryTrace")
    if read { surface.framebufferOnly = false }
    try await Task.sleep(for: .milliseconds(600))
    guard surface.presented > 0 else { exit(31) }
    #if os(macOS)
    guard let scroll = view.documentView?.enclosingScrollView else { exit(32) }
    let origin = scroll.contentView.bounds.origin
    func move(_ y: Double) {
        scroll.contentView.scroll(to: CGPoint(x: origin.x, y: origin.y + y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }
    #else
    guard let scroll = view.documentView?.superview as? UIScrollView else { exit(32) }
    let origin = scroll.contentOffset
    func move(_ y: Double) {
        scroll.setContentOffset(CGPoint(x: origin.x, y: origin.y + y), animated: false)
    }
    #endif
    print("BOOK", doc.pageCount, origin.y, surface.drawableSize.width, surface.drawableSize.height, footprint())
    surface.observe = { sample in
        switch sample {
        case let .gpu(id, request, ready, draw, commit, start, end, completed):
            print("GPU", id, request, ready, draw, commit, start, end, completed)
        case let .display(id, presented, callback, main):
            print("SHOW", id, presented, callback, main)
        }
    }
    surface.frameProbe = { id, frame, pages, texture, command in
        var covered = 0.0, visible = 0.0
        for p in pages {
            visible += p.visible.width * p.visible.height
            guard frame.pages.contains(p), let window = frame.windows[p.number] else { continue }
            let rect = window.coverage.applying(CGAffineTransform(scaleX: p.frame.width / window.pageSize.width,
                                                                 y: p.frame.height / window.pageSize.height))
            let hit = rect.intersection(p.visible)
            if !hit.isNull { covered += hit.width * hit.height }
        }
        print("FRAME", id, frame.isPreview ? 1 : 0, covered, visible, pages.first?.number ?? 0)
        if memoryTrace {
            var seen = Set<ObjectIdentifier>()
            var bytes = 0
            for window in frame.windows.values {
                for tile in window.tiles where seen.insert(ObjectIdentifier(tile.texture)).inserted {
                    bytes += tile.texture.allocatedSize
                }
            }
            print("MEM", id, footprint(), texture.device.currentAllocatedSize, bytes, seen.count)
        }
        if motionTrace {
            command.addScheduledHandler { _ in print("SCHEDULED", id, CACurrentMediaTime()) }
        }
        guard read else { return }
        for p in pages {
            print("REGION", id, p.number, p.visible.minX / p.frame.width, p.visible.minY / p.frame.height,
                  p.visible.maxX / p.frame.width, p.visible.maxY / p.frame.height)
        }
        let w = texture.width, h = texture.height, stride = ((w * 4 + 255) / 256) * 256
        guard let buffer = texture.device.makeBuffer(length: stride * h, options: .storageModeShared),
              let blit = command.makeBlitCommandEncoder() else { exit(33) }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: w, height: h, depth: 1), to: buffer, destinationOffset: 0,
                  destinationBytesPerRow: stride, destinationBytesPerImage: stride * h)
        blit.endEncoding()
        command.addCompletedHandler { result in
            guard result.status == .completed else { exit(34) }
            var ink = 0, opaque = 0
            let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * stride + 4 * x
                    if bytes[i + 3] > 0 {
                        opaque += 1
                        if min(bytes[i], bytes[i + 1], bytes[i + 2]) < 240 { ink += 1 }
                    }
                }
            }
            print("INK", id, ink, opaque)
        }
    }
    if motionTrace {
        surface.motionProbe = { stage, generation, stamp in
            print("MOTION", stage, generation, stamp)
        }
        surface.pageProbe = { number, stage, start, end in
            print("TILE", number, stage.rawValue, start, end)
        }
    }
    let motion = BookMotion()
    for name in ["scroll", "inertia", "zoom"] {
        if name == "zoom", !CommandLine.arguments.contains("legacyZoom") {
            // Do not benchmark the blank chapter break at the end of the pan.
            // Return to the body of the starting page before the timed section.
            print("REPOSITION")
            move(160)
            try await Task.sleep(for: .milliseconds(500))
        }
        let before = surface.presented
        print("BEGIN", name, CACurrentMediaTime(), surface.submitted)
        var measuredMove = false
        await motion.play(view, name) { t in
            switch name {
            case "scroll":
                let measure = motionTrace && !measuredMove
                let beforeMove = measure ? CACurrentMediaTime() : 0
                move(2200 * t)
                if measure {
                    #if os(macOS)
                    let dy = scroll.contentView.bounds.origin.y - origin.y
                    #else
                    let dy = scroll.contentOffset.y - origin.y
                    #endif
                    measuredMove = dy != 0
                    print("OFFSET", beforeMove, CACurrentMediaTime(), dy)
                }
            case "inertia": move(2200 + 1100 * (1 - exp(-2.4 * t)))
            default: view.scaleFactor = 1 + 0.38 * (1 - cos(2 * .pi * t))
            }
        }
        print("STOP", name, CACurrentMediaTime())
        try await Task.sleep(for: .milliseconds(500))
        print("END", name, CACurrentMediaTime(), surface.submitted, surface.presented - before, footprint(), view.draws)
    }
    surface.motionProbe = nil
    surface.pageProbe = nil
    surface.frameProbe = nil
    surface.observe = nil
    guard view.draws == 0 else { exit(35) }
}

// Shared by both Release hosts via prepare-epub-presentation.py.
// No page texture cache, prefetch, readback, host composition or drawable.
@MainActor func measureTextures<Input, Output>(
    prepare: (Int) throws -> Input,
    render: (Input) async throws -> Output,
    texture: (Output) -> MTLTexture?
) async throws {
    var samples = [(Int, Int, Double)]()
    for pass in 0..<2 {
        for index in 0..<10 {
            let input = try prepare(index)
            let start = CACurrentMediaTime()
            let output = try await render(input)
            let elapsed = (CACurrentMediaTime() - start) * 1000
            guard let image = texture(output), image.width == 1280, image.height == 1024,
                  image.pixelFormat == .bgra8Unorm else { throw CocoaError(.featureUnsupported) }
            samples.append((pass, index, elapsed))
        }
    }
    for (pass, index, elapsed) in samples { print("TEXTURE", pass, index, elapsed) }
    print("PASS", samples.count)
}

@MainActor func runView(_ view: QAView) async throws {
    let tracing = CommandLine.arguments.contains("trace")
    #if os(macOS)
        // AppKit's update notification is a host boundary, not proof of scanout.
        let updates = tracing ? NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: view.window, queue: .main
        ) { _ in print("WINDOW", CACurrentMediaTime()) } : nil
        defer { if let updates { NotificationCenter.default.removeObserver(updates) } }
    #endif
    view.displayMode = .singlePage
    PDFMetalDocument.installPageDrawing()
    let book = CommandLine.arguments.first { $0.hasPrefix("book=") }.map { String($0.dropFirst(5)) }
    let bytes: Data
    if let book {
        #if os(macOS)
        bytes = try Data(contentsOf: URL(fileURLWithPath: book))
        #else
        bytes = try Data(contentsOf: Bundle.main.bundleURL.appendingPathComponent(book))
        #endif
    } else { bytes = try prepare() }
    let doc = PDFDocument(data: bytes)!
    #if !os(macOS)
        let activationDeadline = CACurrentMediaTime() + 5
        while view.window?.windowScene?.activationState != .foregroundActive {
            guard CACurrentMediaTime() < activationDeadline else { exit(15) }
            try await Task.sleep(for: .milliseconds(1))
        }
    #endif
    if CommandLine.arguments.contains("textureOnly") {
        let renderer = try PDFMetalDocument(data: bytes)
        try await measureTextures { index -> (Int, CGSize, CGRect) in
            let number = 25 + index
            guard let page = doc.page(at: number - 1) else { throw CocoaError(.fileReadCorruptFile) }
            let size = page.bounds(for: .cropBox).size
            // Preserve aspect ratio and sample a centered window of the page.
            let scale = max(1280 / size.width, 1024 / size.height)
            let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            return (number, pixels, CGRect(x: floor((pixels.width - 1280) / 2),
                                           y: floor((pixels.height - 1024) / 2), width: 1280, height: 1024))
        } render: { input in
            try await renderer.render(page: input.0, pixels: input.1, region: input.2)
        } texture: { $0.texture }
        return
    }
    do {
        let marker = TransactionMarker(view)
        // Establish the layer before measurement. Core Animation may drop
        // the first drawable while attaching a new window.
        for _ in 0..<4 {
            try await marker.arm(0)
            marker.present()
            CATransaction.flush()
            let deadline = CACurrentMediaTime() + 2
            while marker.time == nil && CACurrentMediaTime() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            guard let time = marker.time else { exit(13) }
            if time > 0 { break }
        }
        guard (marker.time ?? 0) > 0 else { exit(14) }
    }
    var serial = 0
    func step(_ tag: String, _ change: () -> Void) async throws {
        serial += 1
        let draws = view.draws
        view.cost = 0
        let before = view.metalSurface?.presented ?? 0
        let start = CACurrentMediaTime()
        change()
        let changed = CACurrentMediaTime()
        #if os(macOS)
            view.window?.displayIfNeeded()
        #else
            view.window?.layoutIfNeeded()
            view.documentView?.subviews.forEach { $0.layer.displayIfNeeded() }
        #endif
        let cpu = CACurrentMediaTime()
        if tracing { print("LAYOUT", tag, start, changed, cpu) }
        while (view.metalSurface?.presented ?? 0) <= before && CACurrentMediaTime() - start < 3 {
            try await Task.sleep(for: .milliseconds(1))
        }
        let observed = CACurrentMediaTime()
        let shown = view.metalSurface?.lastPresentationTime
        guard let shown, shown >= start, shown <= observed else {
            print("UNPRESENTED", serial, tag, shown ?? -1)
            exit(12)
        }
        let elapsed = (shown - start) * 1000
        print("PRESENT", serial, tag, start, shown, observed)
        print(
            "STEP", tag, (cpu - start) * 1000, elapsed, footprint(), view.metalSurface?.active.sorted() ?? [],
            view.metalSurface?.submitted ?? 0, view.metalSurface?.presented ?? 0, view.draws - draws, view.cost,
            view.scaleFactor)
        if view.draws != draws { exit(5) }
        if (view.metalSurface?.presented ?? 0) <= before { exit(4) }
    }
    try await step("first") { view.document = doc }
    if book != nil {
        try await measureBook(view, doc)
        print("PASS", footprint())
        return
    }
    // Join GPU and SHOW by serial. A zero presentedTime is a skipped drawable.
    // GPU end to nonzero presentedTime includes compositor and refresh waits.
    if tracing {
        view.metalSurface?.observe = { event in
            switch event {
            case let .gpu(id, request, ready, draw, commit, start, end, completed):
                print("GPU", id, request, ready, draw, commit, start, end, completed)
            case let .display(id, presented, callback, main):
                print("SHOW", id, presented, callback, main)
            }
        }
    }
    for i in [1, 2, 3, 2, 1] { try await step("page") { view.go(to: doc.page(at: i)!) } }
    view.metalSurface?.serialSpreads = CommandLine.arguments.contains("serial")
    if CommandLine.arguments.contains("pages") {
        view.metalSurface?.pageProbe = { number, stage, start, time in
            print("TILE", number, stage.rawValue, start, time)
        }
    }
    try await step("double") {
        view.displayMode = .twoUpContinuous
        view.scaleFactor = 0.24
    }
    view.metalSurface?.pageProbe = nil
    view.metalSurface?.serialSpreads = false
    try await step("scroll") { view.go(to: doc.page(at: 8)!) }
    try await step("reverse") { view.go(to: doc.page(at: 2)!) }
    for z in [0.5, 1.25, 3.5] { try await step("zoom") { view.scaleFactor = z } }
    view.metalSurface?.trimZoomOverscan = !CommandLine.arguments.contains("baseline")
    if CommandLine.arguments.contains("pages") {
        view.metalSurface?.pageProbe = { number, stage, start, time in
            print("SHRINK", number, stage.rawValue, start, time)
        }
    }
    try await step("zoom") { view.scaleFactor = 0.4 }
    view.metalSurface?.pageProbe = nil
    view.metalSurface?.trimZoomOverscan = true
    if CommandLine.arguments.contains("pan") {
        view.metalSurface?.extendZoomWindow = !CommandLine.arguments.contains("previous")
        #if os(macOS)
            guard let scroll = view.documentView?.enclosingScrollView else { exit(16) }
            let initial = scroll.contentView.bounds.origin
            func pan(_ y: CGFloat) {
                scroll.contentView.scroll(to: CGPoint(x: initial.x, y: initial.y + y))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        #else
            guard let scroll = view.documentView?.superview as? UIScrollView else { exit(16) }
            let initial = scroll.contentOffset
            func pan(_ y: CGFloat) {
                scroll.setContentOffset(CGPoint(x: initial.x, y: initial.y + y), animated: false)
            }
        #endif
        try await step("pan") { pan(16) }
        try await step("return") { pan(0) }
        view.metalSurface?.extendZoomWindow = true
    }
    try await step("burst") { for i in 1...15 { view.scaleFactor = 0.35 + CGFloat(i) * 0.02 } }
    do {
        let prior = view.metalSurface!.submitted
        view.highlightedSelections = []
        view.clearSelection()
        guard view.metalSurface!.submitted == prior else { exit(8) }
        let p = view.visiblePages.first!
        let a = PDFAnnotation(bounds: CGRect(x: 50, y: 50, width: 40, height: 40), forType: .square)
        // Neither live edits nor legacy backend selection may invoke draw(_:to:).
        for add in [true, false] {
            let before = view.metalSurface!.presented
            if add { p.addAnnotation(a) } else { p.removeAnnotation(a) }
            view.annotationsChanged(on: p)
            let start = CACurrentMediaTime()
            while view.metalSurface!.presented == before && CACurrentMediaTime() - start < 3 {
                try await Task.sleep(for: .milliseconds(1))
            }
            guard view.metalSurface!.presented > before,
                  view.metalSurface!.active.contains(doc.index(for: p) + 1) else { exit(6) }
        }
        view.pageDisplayBackend = .bitmap
        guard view.draws == 0, !view.metalSurface!.isHidden else { exit(7) }
    }
    if CommandLine.arguments.contains("pan") { try await verifyPan(bytes) }
    print("POOL", (view.metalSurface?.layer as? CAMetalLayer)?.maximumDrawableCount ?? 0)
    print("PASS", footprint())
}
#if os(macOS)
    @main struct Host {
        @MainActor static func main() {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in
                let w = NSPanel(
                    contentRect: CGRect(x: 90, y: 30, width: 640, height: 512),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                w.level = .floating
                let v = QAView(frame: w.contentView!.bounds)
                w.contentView = v
                w.orderFrontRegardless()
                do {
                    try await runView(v)
                    withExtendedLifetime(w) {}
                    exit(0)
                } catch {
                    print(error)
                    exit(1)
                }
            }
            app.run()
        }
    }
#else
    @main final class App: UIResponder, UIApplicationDelegate {
        func application(
            _ application: UIApplication, configurationForConnecting session: UISceneSession,
            options: UIScene.ConnectionOptions
        ) -> UISceneConfiguration {
            let cfg = UISceneConfiguration(name: "QA", sessionRole: session.role)
            cfg.delegateClass = Scene.self
            return cfg
        }
    }
    final class Scene: UIResponder, UIWindowSceneDelegate {
        var window: UIWindow?
        func scene(
            _ scene: UIScene, willConnectTo session: UISceneSession,
            options connectionOptions: UIScene.ConnectionOptions
        ) {
            UIApplication.shared.isIdleTimerDisabled = true
            let w = UIWindow(windowScene: scene as! UIWindowScene)
            window = w
            let c = UIViewController()
            c.view.backgroundColor = .white
            let v = QAView(frame: CGRect(x: 0, y: 0, width: 640, height: 512))
            c.view.addSubview(v)
            w.rootViewController = c
            w.makeKeyAndVisible()
            Task { @MainActor in
                do {
                    try await runView(v)
                    exit(0)
                } catch {
                    print(error)
                    exit(1)
                }
            }
        }
    }
#endif
