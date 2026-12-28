import SwiftUI
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookMVGRenderer
@_spi(Reader) import EBookSystemRenderer

struct EBookMetalPatch: Sendable {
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
    private(set) var visible = [Int: EBookMetalPatch]()

    @concurrent mutating func next() async throws -> [EBookMetalPatch]? {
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
                let origin = CGPoint(x: CGFloat(patch.x) / scale, y: CGFloat(patch.y) / scale)
                let image = textureOnly && patch.image.texture != nil ? nil : try patch.image.systemImage()
                visible[patch.index] = EBookMetalPatch(preparedImage: image, origin: origin, frame: patch.image)
            }
            let patches = visible.keys.sorted().compactMap { visible[$0] }
            #if FIXED_PAGE_QA
            let ready = ContinuousClock.now
            #endif
            try await ContinuousClock().sleep(until: deadline, tolerance: .milliseconds(1))
            try Task.checkCancellation()
            #if FIXED_PAGE_QA
            timing = (decoded - started, ready - decoded, ready - deadline, ContinuousClock.now - deadline)
            #endif
            if !updates.isEmpty { return patches }
        }
    }

    #if FIXED_PAGE_QA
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

/// Draw only the part of the viewport belonging to this leaf. Patches already
/// include paper, clipping and foreground artwork, so copies replace pixels.
struct EBookTextureSlice: View {
    let frame: EBookMetalFrame
    let patches: [EBookMetalPatch]
    let scale: CGFloat
    let viewport: CGRect
    @State private var unavailable = false

    var body: some View {
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(frame.width), height: CGFloat(frame.height))
        let visible = viewport.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.intersection(bounds)
        if !visible.isEmpty {
            if !unavailable, frame.texture != nil, patches.allSatisfy({ $0.frame.texture != nil }) {
                EBookDrawable(frame: frame, patches: patches, scale: scale, visible: visible) {
                    unavailable = true
                }
                .frame(width: visible.width / scale, height: visible.height / scale)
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
    let failed: @MainActor @Sendable () -> Void

    final class Surface: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        static let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue()
        weak var base: EBookMetalFrame?
        var rect = CGRect.null
        var last = [EBookMetalPatch]()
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
        let changes = patches.filter {
            visible.intersects(CGRect(x: ($0.origin.x * scale).rounded(), y: ($0.origin.y * scale).rounded(),
                                      width: CGFloat($0.frame.width), height: CGFloat($0.frame.height)))
        }
        guard view.base !== frame || view.rect != visible ||
                !view.last.elementsEqual(changes, by: { $0.frame === $1.frame && $0.origin == $1.origin }) else { return }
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
        command.present(drawable)
        command.commit()
        view.base = frame
        view.rect = visible
        view.last = changes
    }
}
#endif
