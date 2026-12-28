import CoreGraphics
import Metal
import MVG
import SVGRenderer
@_spi(MVG) import SVG

/// Synchronous bitmap/export boundary. The live reader uses SVGRecorder directly.
/// Only immutable scene data crosses queues. The caller owns the context.
public enum SVGMetalCanvas {
    private static let renderer = Result { try MVGRenderer() }

    public static func draw(_ scene: SVGScene, in context: CGContext) throws {
        let t = context.ctm
        let b = scene.bounds
        let bounds = CGRect(x: b.origin.x, y: b.origin.y, width: b.size.width, height: b.size.height)
            .applying(t).integral
        guard t.a * t.d != t.b * t.c else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(t.inverted())
        // Query in device space. Reprojecting the user-space bounding box
        // would enlarge rotated clips and charge pixels outside the target.
        let frame = bounds.intersection(context.boundingBoxOfClipPath.integral)
        guard !frame.isEmpty else { return }
        guard let w = Int(exactly: frame.width), let h = Int(exactly: frame.height),
              w > 0, h > 0, w <= scene.surfaceLimit / 4 / h else { throw SVGError.limitExceeded }
        let request = try RenderRequest(pageToPixels: .init(a: t.a, b: -t.b, c: t.c, d: -t.d,
            tx: t.tx - frame.minX, ty: frame.maxY - t.ty), region: .init(x: 0, y: 0, width: w, height: h))
        let list = try SVGRecorder.record(scene)
        let tile: RenderedTile
        do {
            tile = try renderer.get().bitmapTile(list, request: request, scratchBytes: scene.surfaceLimit - w * h * 4)
        } catch MVGError.capacityExceeded {
            throw SVGError.limitExceeded
        }
        let image = try VectorRenderer.snapshot(tile.texture)
        context.interpolationQuality = .none
        context.draw(image, in: frame)
    }
}
