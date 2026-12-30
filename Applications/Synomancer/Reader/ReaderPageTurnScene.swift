import CoreGraphics
import Foundation
import Metal

/// The lease keeps the MVG tile out of the reuse pool until GPU completion.
struct ReaderTurnPage {
    let texture: any MTLTexture
    var rightTexture: (any MTLTexture)? = nil
    let lease: any Sendable
    #if os(macOS)
    // Already published by the Metal reader. Never request a readback to turn.
    var displayedPixels: CGImage? = nil
    #endif
    let region: SIMD4<Float>
    let paper: SIMD4<Float>
}

/// The same native page drawing used for the live view, captured only when a turn starts.
struct ReaderPageTurnScene {
    let identity: UUID
    let viewport: CGSize
    let paper: CGRect
    let paperColor: CGColor
    let background: CGColor
    let draw: (CGContext) -> Void

    // During an interactive turn the destination has not been committed yet.
    // Keep the reader chrome in the same image and replace only the page inside it.
    func framed(in windowImage: CGImage, size: CGSize, pageOrigin: CGPoint) -> Self {
        let frame = CGRect(origin: .zero, size: size)
        return Self(identity: identity, viewport: size, paper: frame, paperColor: paperColor,
                    background: background) { context in
            context.saveGState()
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(windowImage, in: frame)
            context.restoreGState()
            context.saveGState()
            context.translateBy(x: pageOrigin.x, y: pageOrigin.y)
            let area = CGRect(origin: .zero, size: viewport)
            context.clip(to: area)
            context.setFillColor(background)
            context.fill(area)
            draw(context)
            context.restoreGState()
        }
    }

    func snapshot(scale displayScale: CGFloat, maximumDimension: CGFloat = 4096) -> CGImage? {
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let scale = min(displayScale, maximumDimension / max(viewport.width, viewport.height))
        let width = Int(ceil(viewport.width * scale))
        let height = Int(ceil(viewport.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / viewport.width, y: -CGFloat(height) / viewport.height)
        context.setFillColor(background)
        context.fill(CGRect(origin: .zero, size: viewport))
        draw(context)
        return context.makeImage()
    }
}

struct ReaderMetalTurnScene {
    let identity: UUID
    let viewport: CGSize
    let paper: CGRect
    let page: ReaderTurnPage
}

struct ReaderPageTurnDestination {
    let scene: ReaderMetalTurnScene
    /// A prepared destination can be published once its origin is still the displayed page.
    let commit: @MainActor () -> Bool
}

enum ReaderPageTurnMotion {
    static func pixelAligned(_ point: CGPoint, scale: CGFloat) -> CGPoint {
        CGPoint(x: (point.x * scale).rounded() / scale, y: (point.y * scale).rounded() / scale)
    }

    enum SlideAction { case follow, complete, rebound }

    struct SlideThresholds {
        var release: CGFloat = 0.35
        var earlyMovingRight: CGFloat = 0.60
        var earlyMovingLeft: CGFloat = 0.60

        func action(distance: CGFloat, width: CGFloat, movingRight: Bool, released: Bool) -> SlideAction {
            guard width > 0 else { return released ? .rebound : .follow }
            let early = movingRight ? earlyMovingRight : earlyMovingLeft
            if distance > width * early { return .complete }
            if released { return distance >= width * release ? .complete : .rebound }
            return .follow
        }
    }

    static func slideCanvasOrigin(viewport: CGSize, canvas: CGSize, centeredVertically: Bool) -> CGPoint {
        CGPoint(x: max(0, (viewport.width - canvas.width) / 2),
                y: centeredVertically ? max(0, (viewport.height - canvas.height) / 2) : 0)
    }

    static func slidePageOrigins(width: CGFloat, travel: CGFloat, right: Bool) -> (foreground: CGFloat, background: CGFloat) {
        if right { return (-travel, (width - travel) * 0.12) }
        return (travel - width, travel * 0.12)
    }

    static func completes(distance: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, distance >= min(40, width * 0.07) else { return false }
        if velocity < -340, distance < width * 0.65 { return false }
        return distance >= width * 0.32 || distance + max(0, velocity) * 0.18 >= width * 0.32
    }
}
