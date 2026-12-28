import SwiftUI
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookLayout
@_spi(Reader) import EBookMVGRenderer
@_spi(Reader) import EBookSystemRenderer

struct EBookMetalPatch: Sendable {
    let image: CGImage
    let origin: CGPoint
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
                visible[patch.index] = EBookMetalPatch(image: try patch.image.systemImage(), origin: origin)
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
    }
}
