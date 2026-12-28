import SwiftUI
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookMVGRenderer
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
    let animation: EBookMetalWindow.Animation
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
import Metal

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

/// Draw only the part of the viewport belonging to this leaf. Patches already
/// include paper, clipping and foreground artwork, so copies replace pixels.
struct EBookTextureSlice: View {
    let frame: EBookMetalFrame
    let patches: [EBookMetalPatch]
    let animated: CGRect?
    let poster: CGImage?
    let margin: Int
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

    var body: some View {
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(frame.width), height: CGFloat(frame.height))
        let pixels = viewport.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let visible = pixels.intersection(bounds)
        let leaf = pixels.intersection(bounds.insetBy(dx: -CGFloat(margin), dy: 0))
        if !visible.isEmpty {
            if !unavailable, frame.texture != nil, patches.allSatisfy({ $0.frame.texture != nil }) {
                ZStack(alignment: .topLeading) {
                    ForEach(Self.bands(visible, animated: animated), id: \.slot) { band in
                        Group {
                            if band.slot != 0, let poster {
                                StaticBand(image: poster, rect: band.rect, scale: scale)
                            } else {
                                EBookDrawable(frame: frame, patches: band.slot == 0 ? patches : [],
                                              scale: scale, visible: band.rect, leaf: leaf) {
                                    unavailable = true
                                }
                            }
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

private struct EBookDrawable: UIViewRepresentable {
    let frame: EBookMetalFrame
    let patches: [EBookMetalPatch]
    let scale: CGFloat
    let visible: CGRect
    let leaf: CGRect
    let failed: @MainActor @Sendable () -> Void

    final class Surface: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        static let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
        weak var base: EBookMetalFrame?
        var rect = CGRect.null
        var last = [UUID]()
        var pending: EBookDrawable?
        var submission: UInt64 = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, pending != nil { setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, !bounds.isEmpty, let pending else { return }
            self.pending = nil
            pending.present(on: self)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isUserInteractionEnabled = false
        let layer = view.layer as! CAMetalLayer
        layer.device = Surface.queue?.device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 2
        layer.isOpaque = false
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        // SwiftUI can update a new leaf before assigning its bounds. Metal
        // may discard that presentation and static pages have no next tick.
        guard view.window != nil, !view.bounds.isEmpty else {
            view.pending = self
            view.setNeedsLayout()
            return
        }
        view.pending = nil
        present(on: view)
    }

    private func present(on view: Surface, retry: Bool = false) {
        let changes = patches.filter {
            visible.intersects(CGRect(x: ($0.origin.x * scale).rounded(), y: ($0.origin.y * scale).rounded(),
                                      width: CGFloat($0.frame.width), height: CGFloat($0.frame.height)))
        }
        guard view.base !== frame || view.rect != visible ||
                !view.last.elementsEqual(changes.lazy.map(\.publication)) else { return }
        let layer = view.layer as! CAMetalLayer
        layer.contentsScale = scale
        if layer.drawableSize != visible.size { layer.drawableSize = visible.size }
        guard let base = frame.texture, let queue = Surface.queue, base.device === queue.device,
              let command = queue.makeCommandBuffer(), let drawable = layer.nextDrawable(),
              drawable.texture.width == Int(visible.width), drawable.texture.height == Int(visible.height),
              let blit = command.makeBlitCommandEncoder() else {
            Task { @MainActor in failed() }
            return
        }
        func copy(_ texture: any MTLTexture, at origin: CGPoint) {
            let rect = CGRect(x: origin.x, y: origin.y, width: CGFloat(texture.width), height: CGFloat(texture.height))
            let area = rect.intersection(visible)
            guard !area.isEmpty else { return }
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: Int(area.minX - origin.x), y: Int(area.minY - origin.y), z: 0),
                      sourceSize: MTLSize(width: Int(area.width), height: Int(area.height), depth: 1),
                      to: drawable.texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: Int(area.minX - visible.minX), y: Int(area.minY - visible.minY), z: 0))
        }
        copy(base, at: .zero)
        for patch in changes {
            if let texture = patch.frame.texture {
                copy(texture, at: CGPoint(x: (patch.origin.x * scale).rounded(), y: (patch.origin.y * scale).rounded()))
            }
        }
        blit.endEncoding()
        command.addCompletedHandler { [failed] result in
            if result.status == .error { Task { @MainActor in failed() } }
        }
        view.submission &+= 1
        if view.rect.isNull && !retry {
            // A newly attached layer may miss the first compositor transaction.
            // Retry only while this is still the newest submission.
            let token = view.submission
            drawable.addPresentedHandler { [weak view] drawable in
                guard drawable.presentedTime == 0 else { return }
                Task { @MainActor in
                    guard let view, view.submission == token, view.pending == nil,
                          view.window != nil, !view.bounds.isEmpty else { return }
                    view.rect = .null
                    present(on: view, retry: true)
                }
            }
        }
        command.present(drawable)
        command.commit()
        view.base = frame
        view.rect = visible
        view.last = changes.map(\.publication)
    }
}
#endif
