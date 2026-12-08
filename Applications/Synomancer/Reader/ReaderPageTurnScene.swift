import CoreGraphics
import Foundation

/// The same native page drawing used for the live view, captured only when a turn starts.
struct ReaderPageTurnScene {
    let identity: UUID
    let viewport: CGSize
    let paper: CGRect
    let paperColor: CGColor
    let background: CGColor
    let draw: (CGContext) -> Void

    func snapshot(scale displayScale: CGFloat = 1.5, maximumDimension: CGFloat = 1500) -> CGImage? {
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

struct ReaderPageTurnDestination {
    let scene: ReaderPageTurnScene
    /// A prepared destination can be published once its origin is still the displayed page.
    let commit: @MainActor () -> Bool
}

enum ReaderPageTurnMotion {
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
