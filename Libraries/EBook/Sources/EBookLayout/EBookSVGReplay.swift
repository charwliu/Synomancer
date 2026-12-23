import CoreGraphics
import GraphicsCore
import GraphicsCoreCG
@_spi(EBook) import SVG

/// Scoped to one synchronous page draw, including nested tables and images.
package enum EBookSVGReplay {
    package typealias Draw = @Sendable (SVGScene, CGContext) throws -> Void
    @TaskLocal package static var draw: Draw?

    static func replay(_ scene: SVGScene?, in context: CGContext) -> Bool {
        guard let scene, let draw else { return false }
        do {
            try draw(scene, context)
            return true
        } catch is CancellationError {
            return true
        } catch {
            // The system backend prepares the complete plan before painting.
            return false
        }
    }

    struct Origin {
        let source: String
        let node: String
        let useChain: [String]
    }

    static func path(_ data: String) throws -> CGPath {
        try GraphicsCG.path(SVGDocument.pathData(data))
    }

    /// Strokes are already outlined in page coordinates. Keep paint order and
    /// decline the entire layer if any part needs the publication's painter.
    static func artwork(_ vector: EBookFixedPage.Vector, origin: Origin,
                        remaining: inout Int) throws -> SVGScene? {
        guard remaining > 0, vector.markers.isEmpty, !vector.bounds.isEmpty else { return nil }
        var fills: [([PathElement2D], SRGBA, FillRule)] = []
        var budget = remaining
        for operation in vector.order {
            let part: EBookFixedPage.Vector.Paint?
            let rule: FillRule
            switch operation {
            case .fill:
                part = vector.fill
                rule = vector.fillRule == .evenOdd ? .evenOdd : .nonZero
            case .stroke:
                part = vector.stroke
                rule = .nonZero
            case .markers: continue
            }
            guard let part else { continue }
            if case .empty = part.source { continue }
            guard case .color(let color) = part.source, part.antialiasesEdges == nil else { return nil }
            let path = try GraphicsCG.path(part.path)
            guard path.count <= budget else { return nil }
            budget -= path.count
            fills.append((path, try GraphicsCG.color(color), rule))
        }
        guard !fills.isEmpty else { return nil }
        // Pad the clip so fractional antialiased edges are covered only once.
        let bounds = try GraphicsCG.rect(vector.bounds.integral.insetBy(dx: -1, dy: -1))
        let scene = try SVGScene(source: origin.source, node: origin.node, useChain: origin.useChain,
                                 bounds: bounds, fills: fills)
        remaining = budget
        return scene
    }
}
