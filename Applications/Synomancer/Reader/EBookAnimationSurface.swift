import SwiftUI
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookMVGRenderer
@_spi(Reader) import EBookSystemRenderer

struct EBookMetalPatch: Sendable {
    let image: CGImage
    let origin: CGPoint
    let shared: Bool
}

/// Hold at most one prepared presentation. The visible page remains immutable
/// while decoding, drawing and image creation run away from the main actor.
struct EBookMetalPlayback: Sendable {
    let animation: EBookMetalWindow.Animation
    let player: EBookImagePlayback
    let scale: CGFloat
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
                visible[patch.index] = EBookMetalPatch(image: try patch.image.systemImage(), origin: origin,
                                                       shared: patch.image.isShared)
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
                    Image(decorative: patch.image, scale: scale)
                        .fixedSize()
                        .offset(x: patch.origin.x, y: patch.origin.y)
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
            set(index + 1, patch.image, at: patch.origin)
        }
    }
}
#endif
