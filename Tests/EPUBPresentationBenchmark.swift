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

// Compare independent leaves against a single full-width render. Pixel
// readback is isolated from both latency and peak-footprint runs.
@MainActor private func measureLeaves(_ book: FileLayoutBook, surface: EBookDrawable.Surface,
                                      check: Bool, joined: Bool) async throws {
    let pixels = surface.drawableSize
    #if os(macOS)
    let scale = surface.window!.backingScaleFactor
    #else
    let scale = surface.window!.windowScene!.screen.scale
    #endif
    let width = Int(pixels.width), height = Int(pixels.height)
    print("VIEWPORT", width, height, scale)
    var config = EBookLayout.Configuration(viewport: .init(width: pixels.width / scale, height: pixels.height / scale),
                                             appearance: .init(columns: .double))
    config.independentChapters = true
    config.pairsChapterLeaves = true
    var layouts = [EBookLayout]()
    for section in 0..<2 {
        let chapter = try book.chapter(at: section)
        let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: chapter), in: book)
        let layout = try EBookLayout.paginatedSection(package: book, chapter: chapter,
                                                       configuration: config, imageDimensions: images)
        let reference = try EBookLayout(package: book, chapter: chapter, configuration: config, imageDimensions: images)
        let host = layouts.last?.followingContinuation
        guard (layout.openingLeaf != nil) == (host != nil), layout.pages.count >= 3,
              layout.pages.last?.layoutRange.upperBound == reference.pages.last?.layoutRange.upperBound,
              layout.pages.first?.layoutRange.lowerBound == 0 else { throw CocoaError(.fileReadCorruptFile) }
        // Pairing changes spread boundaries but must not reflow, skip or
        // repeat individual lines when the same chapter starts on the right.
        func lines(_ value: EBookLayout) -> [Range<Int>] {
            value.pages.flatMap { $0.columns.flatMap { $0.lines.map(\.layoutRange) } }
        }
        guard lines(layout) == lines(reference) else { throw CocoaError(.fileReadCorruptFile) }
        for (left, right) in zip(layout.pages, layout.pages.dropFirst()) {
            guard left.layoutRange.upperBound == right.layoutRange.lowerBound else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let host {
            guard host.layout.logicalRange(onPage: 0) == layout.logicalRange(onPage: 0),
                  host.layout.logicalRange(onPage: 1) == layout.logicalRange(onPage: 1) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            print("SEAM", section, layout.pages[0].layoutRange)
        }
        print("CHAPTER", section, layout.pages.count)
        layouts.append(layout)
    }
    if check && book.spine.count == 4 {
        for index in 2...3 {
            let part = try book.chapter(at: index)
            let images = try EBookLayout.measureImages(EBookLayout.reflowImages(in: part), in: book)
            let layout = try EBookLayout.paginatedSection(package: book, chapter: part, configuration: config, imageDimensions: images)
            guard !layout.pages.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            layouts.append(layout)
        }
    }
    if CommandLine.arguments.contains("prewarm") {
        let start = CACurrentMediaTime()
        let requests = layouts[0].illustrationsToDecode(onPage: 0)
        for request in requests { book.decodedImages.preparePoster(request, in: book) }
        print("POSTER", requests.count, (CACurrentMediaTime() - start) * 1000)
    }
    let window = EBookMetalSurface()
    let last = layouts[0].pages.count - 1
    // A full-screen chapter can have only four spreads. Present each once
    // before the reversal, as unchanged frame IDs need no new drawable.
    let forward = Set([0, 1, 2, last - 1, last]).sorted()
    let first = layouts[1].openingLeaf == nil ? 0 : 1
    var sequence = forward.map { (0, $0) } + [(1, first), (1, first + 1), (1, first), (0, last)]
    if layouts.count == 4 {
        let tail = layouts[1].pages.count - 1
        let packed = layouts[1].followingIllustrationSection == 2
        let owner = packed || layouts[1].followingContinuation?.layout.chapter.spineIndex == 2 ? (1, tail) : (2, 0)
        print("ILLUSTRATION", owner, packed, layouts[1].followingIllustrationLeafNumber as Any)
        guard layouts[2].pages.count == 1, layouts[2].pages[0].spanningImages.isEmpty,
              layouts[owner.0].illustrationsToDecode(onPage: owner.1).count == 1,
              layouts[owner.0].positionPageCenters(onPage: owner.1).count == 2 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let prior = owner.0 == 2 ? (1, tail) : (1, tail - 1)
        sequence += [prior, owner, prior, owner]
    }
    var pairs = 0
    let oracle = check ? try EBookMetalPageRenderer.makeDefault() : nil
    if check {
        Probe.output = EBookDrawable.Surface.gpu?.makeBuffer(length: width * height * 4, options: .storageModeShared)
        precondition(Probe.output != nil)
    }
    func capture(_ page: EBookNativePage) throws -> EBookMetalSurface.Frame {
        if let continuation = page.layout.pages[page.index].continuation {
            let next = EBookNativePage(layout: continuation.layout, index: 0)
            if joined, let spread = try EBookTextSpreadSnapshot(leading: page, following: next, pixelsPerPoint: scale) {
                return .spread(spread)
            }
            guard let result = try window.capturePage(page, following: next, pixelsPerPoint: scale) else {
                throw CocoaError(.featureUnsupported)
            }
            return result
        }
        if joined, let whole = try EBookTextPageSnapshot(page, pixelsPerPoint: scale) { return .page(whole) }
        guard let frame = try window.capturePage(page, pixelsPerPoint: scale) else {
            throw CocoaError(.featureUnsupported)
        }
        return frame
    }
    for (section, index) in sequence {
        let native = EBookNativePage(layout: layouts[section], index: index)
        let hits = window.pageHits
        let start = CACurrentMediaTime()
        let output: EBookMetalFrame
        let ready: Double
        let following = native.layout.pages[index].continuation.map { EBookNativePage(layout: $0.layout, index: 0) }
        if let cached = window.displayCachedPage(native, following: following, pixelsPerPoint: scale) {
            output = cached
            ready = CACurrentMediaTime()
        } else {
            let request = try capture(native)
            ready = CACurrentMediaTime()
            output = try await window.displayFrame(request)
        }
        let raster = CACurrentMediaTime()
        if !output.leaves.isEmpty { pairs += 1 }
        let visible = CGRect(x: 0, y: 0, width: width, height: height)
        let display = EBookDrawable(frame: output, patches: [], scale: scale, visible: visible, failed: { exit(29) })
        let stamp = try await Probe.present(display, on: surface)
        print("LEAF", section, index, output.leaves.count, window.pageHits - hits, (ready-start)*1000,
              (raster-ready)*1000, (stamp-start)*1000, window.cachedBytes, footprint())
        if let oracle, let outputBuffer = Probe.output {
            let expected: NSData
            if let next = native.layout.pages[index].continuation,
               let pair = try EBookTextSpreadSnapshot(leading: native, following: .init(layout: next.layout, index: 0),
                                                       pixelsPerPoint: scale) {
                expected = try await oracle.frame(pair).bgraBytes()
            } else {
                guard let whole = try EBookTextPageSnapshot(native, pixelsPerPoint: scale) else {
                    throw CocoaError(.featureUnsupported)
                }
                expected = try await oracle.frame(whole).bgraBytes()
            }
            let actual = Data(bytes: outputBuffer.contents(), count: outputBuffer.length)
            let diff = zip(actual, Data(referencing: expected)).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
            #if os(macOS)
            if index == 0 && CommandLine.arguments.contains("dumpOpening") {
                try actual.write(to: URL(fileURLWithPath: "opening-\(section).bgra"))
            }
            #endif
            var ink = [0, 0]
            for i in stride(from: 0, to: actual.count, by: 16) where actual[i + 1] < 165 {
                ink[(i / 4 % width) * 2 / width] += 1
            }
            print("COMPARE", section, index, diff, ink)
            guard ink.allSatisfy({ $0 > 0 }) else { throw CocoaError(.fileReadCorruptFile) }
            guard expected.length == actual.count, diff == 0, try output.bgraBytes() == expected else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        if section == 0 && index == last && window.prefetches == 0 {
            let next = EBookNativePage(layout: layouts[1], index: first)
            window.prefetch(try capture(next))
            let deadline = ContinuousClock.now + .seconds(5)
            while window.prefetches == 0 && ContinuousClock.now < deadline { await Task.yield() }
            guard window.prefetches == 1 else { throw CocoaError(.featureUnsupported) }
        }
    }
    guard joined || pairs > 0 else { throw CocoaError(.featureUnsupported) }
    if !joined {
        // Re-pair actual chapter pages. Compare both the cached textures and
        // the presented drawable with halves of independently drawn spreads.
        typealias Leaf = EBookMetalSurface.PhysicalPage
        let trial = EBookMetalSurface()
        var leaves = [Leaf]()
        var originals = [Data]()
        for layout in layouts.prefix(2) {
            for i in layout.pages.indices where leaves.count < 4 {
                let page = EBookNativePage(layout: layout, index: i)
                guard layout.pages[i].continuation == nil,
                      let a = Leaf(page, column: 0), let b = Leaf(page, column: 1),
                      case .facing = try trial.capturePage(page, pixelsPerPoint: scale) else { continue }
                leaves += layout.pages[i].columns[0].bounds.minX < layout.pages[i].columns[1].bounds.minX ? [a,b] : [b,a]
                if let oracle {
                    guard let whole = try EBookTextPageSnapshot(page, pixelsPerPoint: scale) else {
                        throw CocoaError(.featureUnsupported)
                    }
                    originals.append(try await oracle.frame(whole).bgraBytes() as Data)
                }
            }
        }
        guard leaves.count == 4, width.isMultiple(of: 2) else { throw CocoaError(.featureUnsupported) }
        var identities = [Int: ObjectIdentifier]()
        for (l, r) in [(0,1), (1,2), (2,1), (2,3), (1,3), (0,1), (1,2), (2,1)] {
            let start = CACurrentMediaTime()
            let cached = trial.displayCachedFacing(left: leaves[l], right: leaves[r], pixelsPerPoint: scale)
            let frame: EBookMetalFrame
            if let cached {
                frame = cached
            } else {
                guard let request = try trial.captureFacing(left: leaves[l], right: leaves[r], pixelsPerPoint: scale)
                else { throw CocoaError(.featureUnsupported) }
                frame = try await trial.displayFrame(request)
            }
            let ready = CACurrentMediaTime()
            guard frame.leaves.count == 2 else { throw CocoaError(.featureUnsupported) }
            let display = EBookDrawable(frame: frame, patches: [], scale: scale,
                                       visible: CGRect(x: 0, y: 0, width: width, height: height), failed: { exit(29) })
            let stamp = try await Probe.present(display, on: surface)
            var reused = 0
            for (slot, id) in [l, r].enumerated() {
                let identity = ObjectIdentifier(frame.leaves[slot])
                if let old = identities[id] {
                    guard identity == old else { throw CocoaError(.fileReadCorruptFile) }
                    reused += 1
                }
                identities[id] = identity
            }
            print("PAIR", l, r, reused, cached != nil, (ready-start)*1000, (stamp-start)*1000)
            guard (cached != nil) == (reused == 2) else { throw CocoaError(.fileReadCorruptFile) }
            if let buffer = Probe.output, check {
                var expected = Data(capacity: width * height * 4)
                for y in 0..<height {
                    for id in [l, r] {
                        let start = (2*y + id%2) * width * 2
                        expected.append(originals[id/2][start..<(start + width * 2)])
                    }
                }
                let actual = Data(bytes: buffer.contents(), count: buffer.length)
                guard actual == expected, try frame.bgraBytes() as Data == expected else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
    }
    print("PASS LEAVES", pairs, window.pageHits, window.prefetches, footprint())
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
    let facing = CommandLine.arguments.contains("leaves")
    let following = chinese ? "OEBPS/Text/part0012.xhtml" : "e9781982185169/xhtml/ch08.xhtml"
    let book = try FileLayoutBook(source: .archive(Archive(file: url)), paths: facing && !chinese
        ? [path, following, "e9781982185169/xhtml/ch08_sub01.xhtml", "e9781982185169/xhtml/ch08_sub02.xhtml"]
        : facing ? [path, following] : [path], language: chinese ? "zh" : "en")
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
    let nativeSize = facing && CommandLine.arguments.contains("nativeSize")
    if nativeSize {
        #if os(macOS)
        if let screen = view.window?.screen {
            var area = screen.visibleFrame
            if CommandLine.arguments.contains("padSize") {
                area.size = CGSize(width: 2752 / screen.backingScaleFactor, height: 2064 / screen.backingScaleFactor)
            }
            view.window?.setFrame(area, display: true)
        }
        #else
        view.window?.layoutIfNeeded()
        if let parent = view.superview { view.frame = parent.bounds }
        #endif
    }
    let surface = EBookDrawable.makeSurface()
    surface.frame = view.bounds
    #if os(iOS)
    precondition(surface.framebufferOnly)
    if check { surface.framebufferOnly = false }
    #endif
    precondition(!surface.isHidden && surface.isPaused)
    precondition((surface.layer as? CAMetalLayer)?.maximumDrawableCount == 3)
    view.addSubview(surface)
    if nativeSize {
        #if os(macOS)
        surface.drawableSize = view.convertToBacking(view.bounds).size
        #else
        let scale = view.window!.windowScene!.screen.scale
        surface.drawableSize = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        #endif
    } else {
        surface.drawableSize = CGSize(width: 1280, height: 1024)
    }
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
    if facing {
        try await measureLeaves(book, surface: surface, check: check, joined: CommandLine.arguments.contains("joined"))
        return
    }
    if CommandLine.arguments.contains("prewarm") {
        let now = CACurrentMediaTime()
        for request in layout.illustrationsToDecode(onPage: indices[2]) {
            book.decodedImages.preparePoster(request, in: book)
        }
        print("PREPARE", (CACurrentMediaTime()-now)*1000)
    }
    for i in (check ? [1] : [0, 1, 2, 1, 0]) {
        if memory { await sample("before", i) }
        let start = CACurrentMediaTime()
        let page = EBookNativePage(layout: layout, index: indices[i])
        let captured: Double
        let frame: EBookMetalFrame
        let early = CommandLine.arguments.contains("earlyLookup")
        if early, let cached = window.displayCachedPage(page, pixelsPerPoint: 2) {
            captured = CACurrentMediaTime()
            frame = cached
        } else {
            guard let snapshot = try EBookTextPageSnapshot(page, pixelsPerPoint: 2) else {
                throw CocoaError(.featureUnsupported)
            }
            if memory {
                await sample("captured", i)
                print("BITMAP", i, snapshot.surface.artwork.resources.imageBytes)
            }
            captured = CACurrentMediaTime()
            frame = try await window.displayFrame(.page(snapshot))
        }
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
        if early { print("LOOKUP", Probe.serial, (captured - start) * 1000, window.pageHits) }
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
