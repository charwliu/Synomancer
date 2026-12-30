// Release host for the existing EPUB presenter. See prepare-epub-presentation.py.
import MetalKit
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookMVGRenderer
@testable @_spi(Reader) import EBookLayout

#if os(macOS)
private typealias QAView = NSView
#else
private typealias QAView = UIView
#endif

private struct EBookMetalPatch {
    let publication = UUID()
    let origin: CGPoint
    let frame: EBookMetalFrame
}

@MainActor private enum Probe {
    static var output: MTLBuffer?
    static var result: Double?
    static var serial = 0
    static var skips = 0

    nonisolated static let forceRecovery = CommandLine.arguments.contains("recover")
    nonisolated static func missed(_ time: Double, _ attempt: Int) -> Bool {
        time == 0 || (forceRecovery && attempt < 2)
    }

    // Only the independent verification pass reads the drawable.
    static func observe(_ command: MTLCommandBuffer, _ drawable: CAMetalDrawable, _ attempt: Int) {
        if let output {
            let texture = drawable.texture
            let blit = command.makeBlitCommandEncoder()!
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: .init(width: texture.width, height: texture.height, depth: 1),
                      to: output, destinationOffset: 0, destinationBytesPerRow: texture.width * 4,
                      destinationBytesPerImage: output.length)
            blit.endEncoding()
        }
        let token = serial, submitted = CACurrentMediaTime()
        drawable.addPresentedHandler { item in
            let stamp = item.presentedTime
            Task { @MainActor in
                guard token == serial else { return }
                if !missed(stamp, attempt) {
                    if token == 1 { print("FIRST", attempt, submitted, stamp) }
                    result = stamp
                } else {
                    skips += 1
                    print("SKIPPED", token, attempt, submitted, stamp)
                }
            }
        }
    }

    static func present(_ page: EBookDrawable, on surface: EBookDrawable.Surface) async throws -> Double {
        let start = CACurrentMediaTime()
        serial += 1
        result = nil
        page.update(surface)
        while result == nil {
            guard CACurrentMediaTime() - start < 5 else {
                print("TIMEOUT", serial)
                throw CocoaError(.featureUnsupported)
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        return result!
    }
}

@MainActor private func runView(_ view: QAView) async throws {
    let chinese = CommandLine.arguments.contains("zh")
    let check = CommandLine.arguments.contains("check") || Probe.forceRecovery
    let name = chinese ? "Chinese" : "FlowMoney"
    let url = Bundle.main.bundleURL.appendingPathComponent(name + ".epub")
    let path = chinese ? "OEBPS/Text/part0011.xhtml" : "e9781982185169/xhtml/ch07.xhtml"
    print("START", footprint(), resident())
    let started = CACurrentMediaTime()
    EBookLayout.prepareSystemFonts()
    print("FONTS", (CACurrentMediaTime() - started) * 1000, footprint(), resident())
    let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: [path], language: chinese ? "zh" : "en")
    let chapter = try book.chapter(at: 0)
    let layout = try EBookLayout(package: book, chapter: chapter, configuration: .init(
        viewport: .init(width: 640, height: 512), appearance: LayoutAppearance(columns: .single)))
    let indices = layout.pages.indices.filter { !layout.pages[$0].columns.flatMap(\.lines).isEmpty }
    guard indices.count >= 3 else { print("pages", indices.count); throw CocoaError(.fileReadCorruptFile) }
    print("LAYOUT", name, indices.count, (CACurrentMediaTime() - started) * 1000, footprint(), resident())
    let window = EBookMetalWindow()
    // Compare presentations on an attached surface, separately from cold window activation.
    let surface = EBookDrawable.Surface(frame: view.bounds, device: EBookDrawable.Surface.queue?.device)
    EBookDrawable.configure(surface)
    view.addSubview(surface)
    surface.drawableSize = CGSize(width: 1280, height: 1024)
    #if os(iOS)
    while view.window?.windowScene?.activationState != .foregroundActive {
        guard CACurrentMediaTime() - started < 10 else { throw CocoaError(.featureUnsupported) }
        try await Task.sleep(for: .milliseconds(5))
    }
    view.layoutIfNeeded()
    #else
    view.layoutSubtreeIfNeeded()
    #endif
    CATransaction.flush()
    print("ATTACHED", (CACurrentMediaTime() - started) * 1000, footprint(), resident())
    for i in (check ? [1] : [0, 1, 2, 1, 0]) {
        let start = CACurrentMediaTime()
        let page = EBookNativePage(layout: layout, index: indices[i])
        guard let snapshot = try EBookTextPageSnapshot(page, pixelsPerPoint: 2) else {
            throw CocoaError(.featureUnsupported)
        }
        let captured = CACurrentMediaTime()
        let frame = try await window.displayFrame(.page(snapshot))
        let raster = CACurrentMediaTime()
        guard let texture = frame.texture, frame.width == 1280, frame.height == 1024 else {
            print("unexpected size", frame.width, frame.height); throw CocoaError(.featureUnsupported)
        }
        var patches = [EBookMetalPatch]()
        if check {
            let patchPage = EBookNativePage(layout: layout, index: indices[2])
            guard let patchSnapshot = try EBookTextPageSnapshot(patchPage, pixelsPerPoint: 2) else {
                throw CocoaError(.featureUnsupported)
            }
            let patch = try await window.displayFrame(.page(patchSnapshot))
            guard patch.width == frame.width, patch.height == frame.height, patch.texture != nil,
                  let buffer = texture.device.makeBuffer(length: frame.width * frame.height * 4,
                                                         options: .storageModeShared) else {
                throw CocoaError(.featureUnsupported)
            }
            patches.append(.init(origin: CGPoint(x: 240, y: 192), frame: patch))
            Probe.output = buffer
        }
        let display = EBookDrawable(frame: frame, patches: patches, scale: 2,
                                    visible: CGRect(x: 0, y: 0, width: frame.width, height: frame.height),
                                    failed: { print("FAIL drawable"); exit(2) })
        let shown = try await Probe.present(display, on: surface)
        if Probe.forceRecovery { precondition(surface.submission >= 3) }
        guard shown >= raster else { throw CocoaError(.fileReadCorruptFile) }
        print("FRAME", i, (captured-start)*1000, (raster-captured)*1000,
              (shown-raster)*1000, (shown-start)*1000, window.pageHits, footprint(), resident())
        if let output = Probe.output {
            // CPU oracle: replace the clipped lower right rectangle row by row.
            var expected = Data(referencing: try frame.bgraBytes())
            let patch = try patches[0].frame.bgraBytes()
            guard expected.count == output.length, patch.length == output.length else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let base = expected
            for y in 384..<1024 {
                let a = (y * 1280 + 480) * 4
                let b = (y - 384) * 1280 * 4
                expected.replaceSubrange(a..<(a + 3200), with: patch.bytes.advanced(by: b)
                    .assumingMemoryBound(to: UInt8.self), count: 3200)
            }
            guard expected != base, memcmp(output.contents(), (expected as NSData).bytes, expected.count) == 0
            else { throw CocoaError(.fileReadCorruptFile) }
            print("BGRA PASS", expected.count)
        }
    }
    print("PASS", footprint(), Probe.skips)
}
