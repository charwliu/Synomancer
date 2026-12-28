// Built only into an isolated QA copy of the iPad app.
import SwiftUI
import UIKit
import Darwin
import Metal
@_spi(Reader) import EBookMVGRenderer

/// CAMetalLayer is absent from CALayer.render(in:). Sample the center column
/// of each final drawable and publish the result only on presentation.
private final class ColumnBytes: @unchecked Sendable {
    let buffer: any MTLBuffer
    let height: Int
    init(_ buffer: any MTLBuffer, _ height: Int) { self.buffer = buffer; self.height = height }
}

@MainActor enum MotionColumn {
    private static let columns = NSMapTable<CAMetalLayer, ColumnBytes>.weakToStrongObjects()
    static var presented = 0
    static var created = 0
    static var retries = 0
    static var refreshes = 0
    static var copied = 0
    static var full = 0

    // Compare actual base + patch blits on animation updates with copying
    // the same visible leaf and patches into a single drawable each time.
    static func record(_ first: Bool, _ retry: Bool, _ old: EBookMetalFrame?, _ frame: EBookMetalFrame, _ rect: CGRect,
                       _ leaf: CGRect, _ patches: [EBookMetalPatch], _ scale: CGFloat) {
        if first { created += 1 }
        if retry { retries += 1 }
        guard old === frame, !patches.isEmpty else { return }
        let patchPixels = patches.reduce(0) { total, patch in
            let r = CGRect(x: (patch.origin.x * scale).rounded(), y: (patch.origin.y * scale).rounded(),
                           width: CGFloat(patch.frame.width), height: CGFloat(patch.frame.height)).intersection(rect)
            return total + Int(r.width * r.height)
        }
        copied += Int(rect.width * rect.height) + patchPixels
        full += Int(leaf.width * leaf.height) + patchPixels
        refreshes += 1
    }

    static func capture(_ frame: EBookMetalFrame, _ published: Double?, _ layer: CAMetalLayer, _ drawable: any CAMetalDrawable, _ blit: any MTLBlitCommandEncoder) {
        let frameID = ObjectIdentifier(frame)
        let target = MotionCounters.targetFrame == frameID ? Burst.target : nil
        let t = drawable.texture
        guard let bytes = t.device.makeBuffer(length: t.height * 256, options: .storageModeShared) else { return }
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: t.width / 2, y: 0, z: 0),
                  sourceSize: MTLSize(width: 1, height: t.height, depth: 1),
                  to: bytes, destinationOffset: 0, destinationBytesPerRow: 256, destinationBytesPerImage: 0)
        let column = ColumnBytes(bytes, t.height)
        let publish: @MainActor @Sendable (Double) -> Void = { [weak layer] shown in
            if let published, shown >= published {
                MotionCounters.presentation.append((shown - published) * 1000)
            }
            guard let layer else { return }
            columns.setObject(column, forKey: layer)
            presented += 1
            Burst.output(target, at: shown)
            if MotionCounters.targetFrame == frameID, MotionCounters.firstShown == nil {
                MotionCounters.firstShown = shown
            }
        }
        drawable.addPresentedHandler { drawable in
            let shown = drawable.presentedTime
            guard shown > 0 else { return }
            Task { @MainActor in publish(shown) }
        }
    }

    static func sample(_ root: CALayer, _ height: Int) -> [(Int, Bool)] {
        var flags = [(Int, Bool)]()
        for case let layer as CAMetalLayer in columns.keyEnumerator() {
            guard let column = columns.object(forKey: layer), let visible = layer.presentation(),
                  visible.superlayer != nil, visible.opacity > 0, !visible.isHidden else { continue }
            let bytes = column.buffer.contents().assumingMemoryBound(to: UInt8.self)
            var start = 0
            for y in 0...column.height {
                let i = y * 256
                if y < column.height, bytes[i+1] < 70, max(bytes[i], bytes[i+2]) > 185, min(bytes[i], bytes[i+2]) < 70 { continue }
                if CGFloat(y - start) > 45 * visible.contentsScale {
                    let mid = (start + y) / 2
                    let point = visible.convert(CGPoint(x: visible.bounds.midX, y: CGFloat(mid) / visible.contentsScale), to: root)
                    if root.bounds.contains(point) {
                        flags.append((height - Int(point.y), bytes[mid * 256] > bytes[mid * 256 + 2]))
                    }
                }
                start = y + 1
            }
        }
        return Array(flags.sorted { $0.0 > $1.0 }.prefix(6))
    }
}

@MainActor enum MotionCounters {
    static var targetFrame: ObjectIdentifier?
    static var firstShown: Double?
    static var firstDraw = [String: Double]()
    static var metal = 0
    static var native = 0
    static var pages = 0
    static var sharedPages = 0
    static var patches = 0
    static var sharedPatches = 0
    static var starts = 0
    static var liveTurns = 0
    static var firstUpdates = [Double]()
    static var started: CFTimeInterval?

    static var bridges = 0
    static var deadlines = [Double]()
    static var presentation = [Double]()
    static var posters = [Double]()
    static var decode = [Double]()
    static var draws = [Double]()
    static var publication: Double?
    static var taskStart: Double?

    static func patch(_ prepared: EBookMetalPlayback.Prepared, bridge: Bool) {
        if bridge { bridges += 1 }
        publication = CACurrentMediaTime()
        deadlines.append((ContinuousClock.now - prepared.deadline) / .milliseconds(1))
        decode.append(prepared.decodeMS)
        draws.append(prepared.drawMS)
    }

    static func poster() {
        if let start = taskStart { posters.append((CACurrentMediaTime() - start) * 1000) }
        taskStart = nil
    }

    static var lastFrame: Int?
    static var discontinuities = 0
    static var observed = 0

    static func published(_ frames: [Int]) {
        if let frame = frames.first, frame >= 0, frames.count == 6, frames.allSatisfy({ $0 == frame }) {
            if let lastFrame, frame != lastFrame + 1 { discontinuities += 1 }
            lastFrame = frame
            observed += 1
        } else {
            discontinuities += 1
        }
        guard let start = started else { return }
        firstUpdates.append((CACurrentMediaTime() - start) * 1000)
        started = nil
    }
}

struct MotionReader: App {
    var body: some Scene { WindowGroup { MotionRoot() } }
}

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

@MainActor private struct MotionRoot: View {
    @State private var session: EBookSession?
    let scroll = CommandLine.arguments.contains("scroll")
    let metal = CommandLine.arguments.contains("metal")
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let session {
                    session.readingSurface(acceptsArrows: true, pageMode: !scroll)
                } else { Color.white }
            }
            .task {
                do { try await run(size: geometry.size); exit(0) }
                catch { print("MOTION failure \(error)"); exit(1) }
            }
        }
        .ignoresSafeArea()
    }

    func run(size: CGSize) async throws {
        UIApplication.shared.isIdleTimerDisabled = true
        let baseline = footprint()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = ReaderLibrary(root: root.appendingPathComponent("Library"))
        let sample = ["English", "Chinese"].first { CommandLine.arguments.contains($0) }
        guard let file = Bundle.main.url(forResource: sample ?? "signals", withExtension: "epub") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let book = try await library.importBook(from: file)
        let imported = footprint()
        let reader = EBookSession(library: library, readingLease: nil)
        var settings = ReaderWebAppearance(flow: scroll ? .scrolled : .paginated, columns: .single)
        guard metal else { throw CocoaError(.featureUnsupported) }
        settings.epubDrawingBackend = .metal
        reader.setViewport(size)
        await reader.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: settings,
                          location: { _, _, _ in }, restored: nil, external: { _ in })
        guard reader.ready, reader.requiresMetal else { throw CocoaError(.fileReadCorruptFile) }
        if let sample { try await reader.startSample(section: sample == "English" ? 3 : 12) }
        let opened = footprint()
        session = reader
        try await Task.sleep(for: .seconds(1))
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { throw CocoaError(.fileNoSuchFile) }
        print("MOTION start metal=\(metal) scroll=\(scroll) size=\(size) pages=\(reader.layout?.pages.count ?? 0) baseline=\(baseline)")
        print("MOTION memory imported=\(imported) opened=\(opened) visible=\(footprint())")
        if let sample {
            if Burst.enabled {
                try await Burst.run(reader, animated: false)
            } else {
                try await BookTurnProbe(reader).run(sample, metal: metal)
            }
            reader.stop()
            session = nil
            return
        }
        let probe = MotionProbe(window)
        let link = CADisplayLink(target: probe, selector: #selector(MotionProbe.tick))
        link.add(to: .main, forMode: .common)
        try await Task.sleep(for: .milliseconds(200))
        probe.begin()
        try await Task.sleep(for: .milliseconds(8400))
        probe.report("steady")
        probe.begin()
        if scroll {
            guard let view = probe.scroller(window) else { throw CocoaError(.fileReadUnknown) }
            print("MOTION scroll size=\(view.contentSize) bounds=\(view.bounds)")
            let start = view.contentOffset
            for _ in 0..<4 {
                view.setContentOffset(CGPoint(x: start.x, y: start.y + 64), animated: true)
                try await Task.sleep(for: .milliseconds(400))
                view.setContentOffset(start, animated: true)
                try await Task.sleep(for: .milliseconds(400))
            }
        } else if Burst.enabled {
            try await Burst.run(reader, animated: true)
        } else {
            let rapid = CommandLine.arguments.contains("rapid")
            print("MOTION rapid=\(rapid)")
            for i in 0..<(rapid ? 20 : 4) {
                reader.turnWithArrow(i.isMultiple(of: 2))
                try await Task.sleep(for: .milliseconds(rapid ? 150 : 800))
                print("MOTION turn section=\(reader.layout?.chapter.spineIndex ?? -1) page=\(reader.pageIndex)")
            }
        }
        probe.report("motion")
        probe.begin()
        try await Task.sleep(for: .milliseconds(1400))
        probe.report("settled")
        link.invalidate()
        reader.stop()
        session = nil
        try await Task.sleep(for: .milliseconds(400))
        print("MOTION copies refreshes=\(MotionColumn.refreshes) pixels=\(MotionColumn.copied) full=\(MotionColumn.full) initial=\(MotionColumn.created) retries=\(MotionColumn.retries)")
        print("MOTION drawables presented=\(MotionColumn.presented)")
        print("MOTION storage pages=\(MotionCounters.pages) sharedPages=\(MotionCounters.sharedPages) patches=\(MotionCounters.patches) sharedPatches=\(MotionCounters.sharedPatches)")
        print("MOTION done footprint=\(footprint())")
    }
}

@MainActor private final class MotionProbe: NSObject {
    let window: UIWindow
    let strip: CGContext
    var x: CGFloat
    var last = [Bool]()
    var changes = Array(repeating: 0, count: 6)
    var ticks = [Double]()
    var missing = 0
    var peak = 0
    var locations = [Int]()
    var previous = [Double]()
    var worst = 0.0

    init(_ window: UIWindow) {
        self.window = window
        x = window.bounds.midX
        strip = CGContext(data: nil, width: 1, height: Int(window.bounds.height), bitsPerComponent: 8,
                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        super.init()
    }

    func scroller(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > window.bounds.height + 64 { return scroll }
        for child in view.subviews { if let scroll = scroller(child) { return scroll } }
        return nil
    }

    func begin() {
        MotionCounters.metal = 0
        MotionCounters.native = 0
        MotionCounters.starts = 0
        MotionCounters.liveTurns = 0
        MotionCounters.firstUpdates.removeAll()
        MotionCounters.bridges = 0
        MotionCounters.presentation.removeAll()
        MotionCounters.deadlines.removeAll()
        MotionCounters.posters.removeAll()
        MotionCounters.decode.removeAll()
        MotionCounters.draws.removeAll()
        MotionCounters.started = nil
        MotionCounters.observed = 0
        MotionCounters.discontinuities = 0
        ticks.removeAll()
        changes = Array(repeating: 0, count: 6)
        previous = Array(repeating: CACurrentMediaTime(), count: 6)
        locations.removeAll()
        missing = 0
        worst = 0
        peak = footprint()
    }

    func report(_ stage: String) {
        if stage == "motion" {
            let m = MotionCounters.self
            print("MOTION timing bridges=\(m.bridges) deadlineMax=\(m.deadlines.max() ?? 0) presentMax=\(m.presentation.max() ?? 0) decodeMax=\(m.decode.max() ?? 0) drawMax=\(m.draws.max() ?? 0) posterMS=\(m.posters)")
            print("MOTION transitions live=\(MotionCounters.liveTurns) observed=\(MotionCounters.observed) discontinuities=\(MotionCounters.discontinuities) firstUpdateMS=\(MotionCounters.firstUpdates)")
        }
        let gaps = zip(ticks, ticks.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
        guard let maximum = gaps.last else { return }
        let span = ticks.last! - ticks.first!
        let travel = (locations.max() ?? 0) - (locations.min() ?? 0)
        print("MOTION \(stage) span=\(span) ticks=\(ticks.count) p95=\(gaps[gaps.count * 95 / 100]) max=\(maximum) over25=\(gaps.filter { $0 > 25 }.count) missing=\(missing) travel=\(travel) changes=\(changes) worst=\(worst) peak=\(peak) current=\(footprint()) starts=\(MotionCounters.starts) metal=\(MotionCounters.metal) native=\(MotionCounters.native)")
    }

    func flags(_ layer: CALayer, at x: CGFloat) -> [(Int, Bool)] {
        if MotionColumn.presented > 0 { return MotionColumn.sample(layer, strip.height) }
        strip.clear(CGRect(x: 0, y: 0, width: 1, height: strip.height))
        strip.saveGState()
        strip.translateBy(x: -x, y: 0)
        layer.render(in: strip)
        strip.restoreGState()
        let bytes = strip.data!.assumingMemoryBound(to: UInt8.self)
        var result = [(Int, Bool)]()
        var start = 0
        for y in 0...strip.height {
            let i = y * 4
            if y < strip.height, bytes[i+1] < 70, max(bytes[i], bytes[i+2]) > 185, min(bytes[i], bytes[i+2]) < 70 {
                continue
            }
            if y - start > 45 {
                let mid = (start + y) / 2
                result.append((mid, bytes[mid*4+2] > bytes[mid*4]))
            }
            start = y + 1
        }
        // The layer renders bottom-up. A continuous viewport can expose
        // the next chapter too. Track only the first chapter's six flags.
        return Array(result.suffix(6).reversed())
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let layer = window.layer.presentation() else { return }
        if previous.isEmpty { begin() }
        if ticks.count % 10 == 0 { peak = max(peak, footprint()) }
        ticks.append(link.timestamp)
        var sample = flags(layer, at: x)
        if last.isEmpty && sample.count != 6 && ticks.count == 1 {
            for test in stride(from: 64.0, to: Double(window.bounds.width), by: 80.0) {
                let candidate = flags(layer, at: test)
                if candidate.count > sample.count { x = test; sample = candidate }
            }
            print("MOTION sample x=\(x) bands=\(sample)")
        }
        guard sample.count == 6 else { missing += 1; return }
        locations.append(sample[0].0)
        for i in last.indices where last[i] != sample[i].1 {
            changes[i] += 1
            worst = max(worst, (link.timestamp - previous[i]) * 1000)
            previous[i] = link.timestamp
        }
        last = sample.map { $0.1 }
    }
}

// The same display-link boundary for both renderers. This records the
// first callback observing navigation, independently of the curl animation.
@MainActor private final class BookTurnProbe: NSObject {
    let reader: EBookSession
    init(_ reader: EBookSession) { self.reader = reader }
    var address: String { "\(reader.layout?.chapter.spineIndex ?? -1)/\(reader.pageIndex)" }
    var origin = ""
    var started = 0.0
    var observed = 0.0
    var last = 0.0
    var gap = 0.0
    var peak = 0

    @objc func tick() {
        let now = CACurrentMediaTime()
        if observed == 0, address != origin { observed = now - started }
        if last > 0 { gap = max(gap, now - last) }
        last = now
        peak = max(peak, footprint())
    }

    func run(_ book: String, metal: Bool) async throws {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        var path = [address]
        let baseline = footprint()
        print("BOOK start name=\(book) metal=\(metal) address=\(address) baseline=\(baseline)")
        var missing = 0
        var glyphs = 0
        func inspectPage() throws {
            guard let layout = reader.layout else { throw CocoaError(.fileReadCorruptFile) }
            let sample = layout.sampleGlyphs(on: reader.pageIndex)
            glyphs += sample.count
            missing += sample.missing
            print("BOOK glyphs address=\(address) count=\(sample.count) missing=\(sample.missing)")
        }
        try inspectPage()
        let rapid = CommandLine.arguments.contains("rapid")
        print("BOOK rapid=\(rapid)")
        for step in 0..<24 {
            let forward = step < 12
            origin = address
            observed = 0
            gap = 0
            peak = footprint()
            let pages = MotionCounters.pages
            let presented = MotionColumn.presented
            MotionCounters.targetFrame = nil
            MotionCounters.firstShown = nil
            MotionCounters.firstDraw.removeAll()
            started = CACurrentMediaTime()
            reader.turnWithArrow(forward)
            try await Task.sleep(for: .milliseconds(rapid ? 150 : 800))
            // Chapter layout can occupy the main actor past the requested
            // dwell. Attribute a late presentation to the original command.
            while CACurrentMediaTime() - started < 6 {
                let ready = metal ? MotionCounters.firstShown != nil : MotionCounters.firstDraw[address] != nil
                if ready && observed > 0 && address != origin { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let outputs = MotionCounters.pages - pages
            let shown = MotionColumn.presented - presented
            let completed = metal ? MotionCounters.firstShown : MotionCounters.firstDraw[address]
            let outputMS = ((completed ?? started) - started) * 1000
            print("BOOK turn step=\(step) address=\(address) ms=\(observed * 1000) gap=\(gap * 1000) peak=\(peak) outputs=\(outputs) shown=\(shown) outputMS=\(outputMS)")
            guard address != origin, observed > 0, outputMS > 0, reader.ready,
                  metal ? outputs > 0 && shown > 0 : outputs == 0 && shown == 0 else {
                throw CocoaError(.fileReadUnknown)
            }
            if forward {
                guard !path.contains(address) else { throw CocoaError(.fileReadCorruptFile) }
                path.append(address)
                try inspectPage()
            } else {
                path.removeLast()
                guard path.last == address else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        guard glyphs > 0, missing == 0 else { throw CocoaError(.fileReadCorruptFile) }
        print("BOOK done glyphs=\(glyphs) missing=\(missing) address=\(address) footprint=\(footprint())")
    }
}

// Enqueue all deadlines before the first command. Never wait for a page
// between inputs. A return to the original address needs a new presentation.
@MainActor enum Burst {
    static let enabled = CommandLine.arguments.contains("burst")
    static var commits = [(id: UUID, address: String, time: Double)]()
    static var outputs = [UUID: Double]()
    static var target: UUID?
    static var active = false

    static func commit(_ id: UUID, section: Int, page: Int) {
        guard active else { return }
        commits.append((id, "\(section)/\(page)", CACurrentMediaTime()))
    }

    static func output(_ id: UUID?, at time: Double) {
        guard active, let id else { return }
        outputs[id] = min(outputs[id] ?? time, time)
    }

    static func run(_ reader: EBookSession, animated: Bool) async throws {
        active = true
        defer { active = false }
        let start = CACurrentMediaTime()
        let clock = DispatchTime.now()
        var inputs = [(due: Double, sent: Double)]()
        var backlog = 0
        var peak = footprint()
        for batch in 0..<8 {
            let delay = 210 * batch
            DispatchQueue.main.asyncAfter(deadline: clock + .milliseconds(delay)) {
                guard active else { return }
                for _ in 0..<3 {
                    let i = inputs.count
                    inputs.append((start + Double(delay) / 1000, CACurrentMediaTime()))
                    reader.turnWithArrow(animated ? i.isMultiple(of: 2) : i < 12)
                    backlog = max(backlog, inputs.count - commits.count)
                    peak = max(peak, footprint())
                }
            }
        }
        while CACurrentMediaTime() - start < 20 {
            peak = max(peak, footprint())
            if inputs.count == 24, commits.count == 24, outputs[reader.presentation] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Include two frame deadlines after the last poster in the motion window.
        if animated { try await Task.sleep(for: .milliseconds(150)) }
        for (i, item) in commits.enumerated() where i < inputs.count {
            let input = inputs[i]
            let shown = outputs[item.id].map { ($0 - input.due) * 1000 } ?? -1
            print("BURST step=\(i) address=\(item.address) dispatch=\((input.sent-input.due)*1000) commit=\((item.time-input.due)*1000) shown=\(shown)")
        }
        print("BURST inputs=\(inputs.count) commits=\(commits.count) backlog=\(backlog) peak=\(peak)")
        guard inputs.count == 24, commits.count == 24, commits.last?.id == reader.presentation,
              outputs[reader.presentation] != nil else { throw CocoaError(.fileReadUnknown) }
    }
}
