import SwiftUI
import MetalKit
import MVG
@_spi(Reader) import MVGPresentation
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer

struct EBookMetalPatch: Sendable {
    // Identity survives copies without retaining old GPU outputs in the view.
    let publication = UUID()
    let preparedImage: CGImage?
    var image: CGImage? { preparedImage ?? (try? frame.systemImage()) }
    let origin: CGPoint
    let frame: EBookMetalFrame
    var shared: Bool { frame.isShared }
}

/// Hold at most one prepared presentation. The visible page remains immutable
/// while decoding, drawing and image creation run away from the main actor.
struct EBookMetalPlayback: Sendable {
    let animation: EBookMetalSurface.Animation
    let player: EBookImagePlayback
    let scale: CGFloat
    var textureOnly = false
    var inset = 0
    private(set) var visible = [Int: EBookMetalPatch]()

    struct Prepared: Sendable {
        let patches: [EBookMetalPatch]
        let deadline: ContinuousClock.Instant
        let player: EBookImagePlayback

        // One short turn lead only. A later frame can be prepared normally
        // on the destination without delaying the new page.
        func imminent(at now: ContinuousClock.Instant) -> Bool {
            deadline <= now + .milliseconds(32)
        }

        func wait() async throws {
            try await ContinuousClock().sleep(until: deadline, tolerance: .milliseconds(1))
            try Task.checkCancellation()
        }
    }

    @concurrent mutating func prepare() async throws -> Prepared? {
        while true {
            #if FIXED_PAGE_QA
            let started = ContinuousClock.now
            #endif
            guard let deadline = try await player.prepareNext() else { return nil }
            #if FIXED_PAGE_QA
            let decoded = ContinuousClock.now
            #endif
            let updates = try await animation.draw()
            for patch in updates {
                let origin = CGPoint(x: CGFloat(patch.x - inset) / scale, y: CGFloat(patch.y) / scale)
                let image = textureOnly && patch.image.texture != nil ? nil : try patch.image.systemImage()
                visible[patch.index] = EBookMetalPatch(preparedImage: image, origin: origin, frame: patch.image)
            }
            let patches = visible.keys.sorted().compactMap { visible[$0] }
            #if FIXED_PAGE_QA
            let ready = ContinuousClock.now
            #endif
            try Task.checkCancellation()
            #if FIXED_PAGE_QA
            timing = (decoded - started, ready - decoded, ready - deadline, .zero)
            #endif
            if !updates.isEmpty { return Prepared(patches: patches, deadline: deadline, player: player) }
        }
    }

    #if FIXED_PAGE_QA
    @concurrent mutating func next() async throws -> [EBookMetalPatch]? {
        guard let prepared = try await prepare() else { return nil }
        try await prepared.wait()
        timing?.wake = ContinuousClock.now - prepared.deadline
        return prepared.patches
    }

    private(set) var timing: (decode: Duration, draw: Duration, ready: Duration, wake: Duration)?
    #endif
}

struct EBookAnimationSurface: View {
    let image: CGImage
    let patches: [EBookMetalPatch]
    let scale: CGFloat

    var body: some View {
        #if os(iOS)
        EBookImageLayers(image: image, patches: patches, scale: scale)
            .frame(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        #else
        Image(decorative: image, scale: scale)
            .fixedSize()
            .overlay(alignment: .topLeading) {
                ForEach(patches.indices, id: \.self) { index in
                    let patch = patches[index]
                    if let image = patch.image {
                        Image(decorative: image, scale: scale)
                            .fixedSize()
                            .offset(x: patch.origin.x, y: patch.origin.y)
                    }
                }
            }
        #endif
    }
}

#if os(iOS)
import UIKit

/// Keep the base and the individual patch layers alive across animation
/// ticks. A transaction presents the changed contents together.
private struct EBookImageLayers: UIViewRepresentable {
    let image: CGImage
    let patches: [EBookMetalPatch]
    let scale: CGFloat

    final class Surface: UIView {
        var planes = [CALayer]()
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        while view.planes.count > patches.count + 1 {
            view.planes.removeLast().removeFromSuperlayer()
        }
        func set(_ index: Int, _ pixels: CGImage, at origin: CGPoint) {
            if index == view.planes.count {
                let plane = CALayer()
                view.layer.addSublayer(plane)
                view.planes.append(plane)
            }
            let plane = view.planes[index]
            let rect = CGRect(origin: origin, size: CGSize(width: CGFloat(pixels.width) / scale,
                                                           height: CGFloat(pixels.height) / scale))
            if plane.contentsScale != scale { plane.contentsScale = scale }
            if plane.frame != rect { plane.frame = rect }
            if plane.contents as AnyObject? !== pixels { plane.contents = pixels }
        }
        set(0, image, at: .zero)
        for (index, patch) in patches.enumerated() {
            if let image = patch.image { set(index + 1, image, at: patch.origin) }
        }
    }
}
#endif

#if os(iOS)

// Avoid a separate drawable queue on each side of the animated region.
struct StaticBand: UIViewRepresentable {
    let image: CGImage
    let rect: CGRect
    let scale: CGFloat

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isOpaque = false
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        configure(view.layer)
    }

    func configure(_ layer: CALayer) {
        layer.magnificationFilter = .nearest
        let crop = rect.applying(CGAffineTransform(scaleX: 1 / CGFloat(image.width),
                                                  y: 1 / CGFloat(image.height)))
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.contentsRect != crop { layer.contentsRect = crop }
        if layer.contents as AnyObject? !== image { layer.contents = image }
    }
}

#endif

/// Draw only the part of the viewport belonging to this leaf. Patches already
/// include paper, clipping and foreground artwork, so copies replace pixels.
struct EBookTextureSlice: View {
    let frame: EBookMetalFrame
    let patches: [EBookMetalPatch]
    let animated: CGRect?
    let poster: CGImage?
    let scale: CGFloat
    let viewport: CGRect
    @State private var unavailable = false

    struct Band {
        let slot: Int
        let rect: CGRect
    }

    // Never rely on nextDrawable preserving a previous frame. Only the
    // animated band rotates its drawables. The sides keep their last present.
    static func bands(_ visible: CGRect, animated: CGRect?) -> [Band] {
        let whole = [Band(slot: 0, rect: visible)]
        guard let active = animated?.integral.intersection(visible), !active.isEmpty else { return whole }
        let x = active.width / visible.width
        let y = active.height / visible.height
        guard min(x, y) <= 0.5 else { return whole }
        let axis: CGRectEdge = x <= y ? .minXEdge : .minYEdge
        let start = x <= y ? active.minX - visible.minX : active.minY - visible.minY
        let length = x <= y ? active.width : active.height
        let (before, rest) = visible.divided(atDistance: start, from: axis)
        let (middle, after) = rest.divided(atDistance: length, from: axis)
        return [Band(slot: 0, rect: middle), Band(slot: 1, rect: before),
                Band(slot: 2, rect: after)].filter { !$0.rect.isEmpty }
    }

    private func drawable(_ band: Band) -> some View {
        EBookDrawable(frame: frame, patches: band.slot == 0 ? patches : [],
                      scale: scale, visible: band.rect) { unavailable = true }
    }

    var body: some View {
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(frame.width), height: CGFloat(frame.height))
        let pixels = viewport.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let visible = pixels.intersection(bounds)
        if !visible.isEmpty {
            if !unavailable, frame.hasTiles, patches.allSatisfy({ $0.frame.texture != nil }) {
                ZStack(alignment: .topLeading) {
                    ForEach(Self.bands(visible, animated: animated), id: \.slot) { band in
                        Group {
                            #if os(iOS)
                            if band.slot != 0, let poster {
                                StaticBand(image: poster, rect: band.rect, scale: scale)
                            } else {
                                drawable(band)
                            }
                            #else
                            drawable(band)
                            #endif
                        }
                        .frame(width: band.rect.width / scale, height: band.rect.height / scale)
                        .offset(x: (band.rect.minX - visible.minX) / scale,
                                y: (band.rect.minY - visible.minY) / scale)
                    }
                }
                .frame(width: visible.width / scale, height: visible.height / scale, alignment: .topLeading)
                .offset(x: visible.minX / scale - viewport.minX, y: visible.minY / scale - viewport.minY)
            } else if let image = try? frame.systemImage() {
                EBookAnimationSurface(image: image, patches: patches, scale: scale)
                    .offset(x: -viewport.minX, y: -viewport.minY)
            }
        }
    }
}

@MainActor private struct EBookDrawable {
    let frame: EBookMetalFrame
    let patches: [EBookMetalPatch]
    let scale: CGFloat
    let visible: CGRect
    let failed: @MainActor @Sendable () -> Void

    final class Surface: MVGMetalHost {
        static let gpu = MTLCreateSystemDefaultDevice()
        static let compositor = gpu.flatMap { try? MVGMetalCompositor(device: $0) }
        weak var base: EBookMetalFrame?
        var rect = CGRect.null
        var last = [UUID]()
        var pending: EBookDrawable?
        var scheduler = MVGFrameScheduler()
        var viewports = MVGViewportState()
        var deferred = false
        var retryCount = 0

        #if os(iOS)
        override func layoutSubviews() { super.layoutSubviews(); displayPage() }
        #else
        override func layout() { super.layout(); displayPage() }
        #endif

        override func windowChanged(attached: Bool) {
            scheduler.detach()
            viewports.detach()
            rect = .null
            retryCount = 0
            deferred = false
            displayPage()
        }

        func displayPage() {
            guard window != nil, !bounds.isEmpty, let pending else { return }
            // Coalesce before resizing the layer or acquiring another drawable.
            guard scheduler.allows(generation: 0, preview: false, drawableCount: 3, stream: true) else {
                deferred = true
                return
            }
            deferred = false
            if drawableSize != pending.visible.size { drawableSize = pending.visible.size }
            // Manual submission uses the layer directly. Its drawableSize setter can
            // defer the backing layer update until draw(), so sync both first.
            if let metal = layer as? CAMetalLayer, metal.drawableSize != pending.visible.size {
                metal.drawableSize = pending.visible.size
            }
            pending.present(on: self)
        }

        func complete(_ id: Int, time: Double?) {
            let outcome = scheduler.retire(id, presentedTime: time)
            guard outcome != .duplicate, window != nil, !bounds.isEmpty, let pending else { return }
            if deferred && !pending.matches(self, patches: pending.visiblePatches) {
                retryCount = 0
                rect = .null
                displayPage()
                return
            }
            deferred = false
            if outcome == .retry {
                // A new layer can lose several successive presentations.
                rect = .null
                guard time != nil, retryCount < 3 else { pending.failed(); return }
                retryCount += 1
                displayPage()
            } else {
                retryCount = 0
            }
        }
    }

    static func makeSurface() -> Surface {
        Surface(device: Surface.gpu, delivery: .manual)
    }

    func update(_ view: Surface) {
        view.pending = self
        view.displayPage()
    }

    private var visiblePatches: [EBookMetalPatch] {
        patches.filter {
            visible.intersects(CGRect(x: ($0.origin.x * scale).rounded(), y: ($0.origin.y * scale).rounded(),
                                      width: CGFloat($0.frame.width), height: CGFloat($0.frame.height)))
        }
    }

    private func matches(_ view: Surface, patches: [EBookMetalPatch]) -> Bool {
        view.base === frame && view.rect == visible &&
            view.last.elementsEqual(patches.lazy.map(\.publication))
    }

    private func prepared(on view: Surface, patches: [EBookMetalPatch]) throws -> MVGPresentationFrame {
        var placements = [MVGPlacement]()
        var tiles = [RenderedTile]()
        placements.reserveCapacity(patches.count + 1)
        tiles.reserveCapacity(patches.count + 1)

        func place(_ tile: RenderedTile, at origin: CGPoint, page: MVGPageID) throws {
            let raster = tile.region
            let bounds = CGRect(origin: origin, size: raster.rect.size)
            let hit = bounds.intersection(visible)
            guard !hit.isEmpty else { return }
            let source = hit.offsetBy(dx: CGFloat(raster.x) - origin.x, dy: CGFloat(raster.y) - origin.y)
            let destination = hit.offsetBy(dx: -visible.minX, dy: -visible.minY)
            placements.append(try MVGPlacement(page: page, raster: raster, source: PixelRegion(source),
                                               destination: PixelRegion(destination), operation: .replace))
            tiles.append(tile)
        }

        var x: CGFloat = 0
        for leaf in frame.leaves.isEmpty ? [frame] : frame.leaves {
            guard let tile = leaf.presentationTile else { throw MVGError.invalidGeometry }
            let page = MVGPageID(document: leaf.presentationID, layout: 0, leaf: 0, revision: 0)
            try place(tile, at: CGPoint(x: x, y: 0), page: page)
            x += CGFloat(leaf.width)
        }
        let coverage = placements.reduce(CGRect.null) { $0.union($1.destination.rect) }
        guard coverage == CGRect(origin: .zero, size: visible.size) else {
            throw MVGError.invalidGeometry
        }
        for patch in patches {
            guard let tile = patch.frame.presentationTile else { throw MVGError.invalidGeometry }
            let patchPage = MVGPageID(document: patch.publication, layout: 0, leaf: 0, revision: 0)
            let origin = CGPoint(x: (patch.origin.x * scale).rounded(), y: (patch.origin.y * scale).rounded())
            try place(tile, at: origin, page: patchPage)
        }
        let viewport = try view.viewports.request(size: visible.size, placements: placements)
        return try MVGTilePageSource(tiles: tiles).prepare(viewport, quality: .final)
    }

    private func present(on view: Surface) {
        let changes = visiblePatches
        guard !matches(view, patches: changes) else { return }
        guard let frame = try? prepared(on: view, patches: changes), view.viewports.accepts(frame),
              let compositor = Surface.compositor,
              let drawable = (view.layer as? CAMetalLayer)?.nextDrawable(),
              let command = try? compositor.encode(frame, into: drawable.texture) else {
            Task { @MainActor in failed() }
            return
        }
        view.viewports.submitted(frame)
        let id = view.scheduler.begin(previewGeneration: nil)
        #if targetEnvironment(simulator)
        // Simulator drawables need not report presentation. Drain the slot on
        // GPU completion without treating it as a display timestamp.
        command.addCompletedHandler { [weak view] buffer in
            let error = buffer.status == .error
            Task { @MainActor in
                guard let view, view.scheduler.retire(id, presentedTime: nil) == .retry else { return }
                if error { view.pending?.failed() }
                else if view.deferred { view.displayPage() }
            }
        }
        command.present(drawable)
        command.commit()
        #else
        MVGFrameScheduler.submit(command, drawable: drawable) { [weak view] time, _ in
            view?.complete(id, time: time)
        }
        #endif
        view.base = self.frame
        view.rect = visible
        view.last = changes.map(\.publication)
    }
}

#if os(iOS)
extension EBookDrawable: UIViewRepresentable {
    func makeUIView(context: Context) -> Surface { Self.makeSurface() }
    func updateUIView(_ view: Surface, context: Context) { update(view) }
}
#else
extension EBookDrawable: NSViewRepresentable {
    func makeNSView(context: Context) -> Surface { Self.makeSurface() }
    func updateNSView(_ view: Surface, context: Context) { update(view) }
}
#endif
