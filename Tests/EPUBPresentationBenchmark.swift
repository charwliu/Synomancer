import MVG
// Release host for the existing EPUB presenter. See prepare-epub-presentation.py.
import MetalKit
import CryptoKit
@_spi(Reader) import MVGPresentation
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookRenderer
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
    static var stages = [(attempt: Int, submitted: Double, stamp: Double)]()
    static var gpu = [Double: (Double, Double)]()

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
        command.addCompletedHandler { buffer in
            let start = buffer.gpuStartTime, end = buffer.gpuEndTime
            Task { @MainActor in
                if token == serial { gpu[submitted] = (start, end) }
            }
        }
        drawable.addPresentedHandler { item in
            let stamp = item.presentedTime
            Task { @MainActor in
                guard token == serial else { return }
                stages.append((attempt, submitted, stamp))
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
        gpu.removeAll(keepingCapacity: true)
        stages.removeAll(keepingCapacity: true)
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
    let memory = CommandLine.arguments.contains("memory")
    let chinese = CommandLine.arguments.contains("zh")
    let burst = CommandLine.arguments.contains("burst")
    let remount = CommandLine.arguments.contains("remount")
    let check = CommandLine.arguments.contains("check") || Probe.forceRecovery || burst || remount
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
    if CommandLine.arguments.contains("textureOnly") {
        #if os(iOS)
        while view.window?.windowScene?.activationState != .foregroundActive {
            guard CACurrentMediaTime() - started < 10 else { throw CocoaError(.featureUnsupported) }
            try await Task.sleep(for: .milliseconds(1))
        }
        #endif
        let renderer = try EBookMetalPageRenderer.makeDefault()
        try await measureTextures { index in
            guard indices.indices.contains(index),
                  let snapshot = try EBookTextPageSnapshot(EBookNativePage(layout: layout, index: indices[index]),
                                                           pixelsPerPoint: 2) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return snapshot
        } render: { snapshot in
            try await renderer.frame(snapshot)
        } texture: { $0.texture }
        return
    }
    let engine = memory ? try EBookMetalPageRenderer.makeDefault() : nil
    let window = EBookMetalSurface(renderer: engine)
    func sample(_ stage: String, _ index: Int) async {
        guard let engine else { return }
        let usage = await engine.usage()
        print("MEMORY", stage, index, footprint(), resident(), EBookDrawable.Surface.gpu?.currentAllocatedSize ?? 0,
              window.cachedBytes, usage.cpuBytes, usage.gpuBytes, usage.peakGPUBytes)
    }
    // Compare presentations on an attached surface, separately from cold window activation.
    let surface = EBookDrawable.makeSurface()
    surface.frame = view.bounds
    #if os(iOS)
    precondition(surface.framebufferOnly)
    if check { surface.framebufferOnly = false }
    #endif
    precondition(!surface.isHidden && surface.isPaused)
    precondition((surface.layer as? CAMetalLayer)?.maximumDrawableCount == 3)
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
        if memory { await sample("before", i) }
        let start = CACurrentMediaTime()
        let page = EBookNativePage(layout: layout, index: indices[i])
        guard let snapshot = try EBookTextPageSnapshot(page, pixelsPerPoint: 2) else {
            throw CocoaError(.featureUnsupported)
        }
        if memory {
            await sample("captured", i)
            print("BITMAP", i, snapshot.surface.artwork.resources.imageBytes)
        }
        let captured = CACurrentMediaTime()
        let frame = try await window.displayFrame(.page(snapshot))
        if memory { await sample("raster", i) }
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
        if remount {
            display.update(surface)
            precondition(surface.scheduler.busy)
            surface.removeFromSuperview()
            precondition(!surface.scheduler.busy)
            surface.pending = nil
            view.addSubview(surface)
            #if os(macOS)
            // A reattached layer can still have the previous backing size.
            (surface.layer as? CAMetalLayer)?.drawableSize = CGSize(width: 320, height: 256)
            #endif
        }
        if burst {
            // Fill both in-flight slots, then coalesce changes to the latest patch.
            let plain = EBookDrawable(frame: frame, patches: [], scale: 2, visible: display.visible,
                                      failed: display.failed)
            let intermediate = EBookDrawable(frame: frame, patches: [.init(origin: .zero, frame: patches[0].frame)],
                                             scale: 2, visible: display.visible, failed: display.failed)
            plain.update(surface)
            intermediate.update(surface)
            plain.update(surface)
            precondition(surface.scheduler.submitted == 2 && surface.scheduler.busy)
        }
        let shown = try await Probe.present(display, on: surface)
        if memory { await sample("presented", i) }
        if burst {
            precondition(surface.scheduler.submitted >= 3)
            print("BURST PASS", surface.scheduler.submitted)
        }
        if remount {
            precondition(surface.scheduler.submitted >= 2)
            print("REMOUNT PASS", surface.scheduler.submitted)
        }
        if Probe.forceRecovery { precondition(surface.scheduler.submitted >= 3) }
        guard shown >= raster else { throw CocoaError(.fileReadCorruptFile) }
        print("FRAME", i, (captured-start)*1000, (raster-captured)*1000,
              (shown-raster)*1000, (shown-start)*1000, window.pageHits, footprint(), resident())
        if !check {
            for stage in Probe.stages {
                print("STAGE", Probe.serial, stage.attempt, raster, stage.submitted,
                      Probe.gpu[stage.submitted]?.0 ?? 0, Probe.gpu[stage.submitted]?.1 ?? 0, stage.stamp)
            }
        }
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
            // In readback runs only, also compare the artwork across builds.
            print("BGRA_DIGEST", SHA256.hash(data: base), SHA256.hash(data: expected))
            print("BGRA PASS", expected.count)
        }
    }
    print("PASS", footprint(), Probe.skips)
}
