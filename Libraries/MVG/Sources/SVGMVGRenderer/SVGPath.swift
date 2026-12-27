import struct GraphicsCore.Point2D
#if MVG_HB_ONLY
import MVGHB
#else
import MVG
#endif
@_spi(MVG) import SVG

extension VectorPath {
    /// Parse an SVG path's d attribute. Arcs are split into cubic segments of at most 90°.
    public init(svgPath: String) throws {
        let elements = try SVGDocument.pathData(svgPath)
        func narrow(_ p: Point2D) throws -> Point {
            let value = Point(Float(p.x), Float(p.y))
            guard value.x.isFinite, value.y.isFinite else { throw VectorError.invalidGeometry }
            return value
        }
        self.init()
        for element in elements {
            switch element {
            case .move(let p): try move(to: narrow(p))
            case .line(let p): try line(to: narrow(p))
            case .quad(let c, let p): try quad(to: narrow(p), control: narrow(c))
            case .cubic(let a, let b, let p): try cubic(to: narrow(p), control1: narrow(a), control2: narrow(b))
            case .close: close()
            }
        }
    }

    public var svgPath: String {
        func pair(_ p: Point) -> String { "\(p.x),\(p.y)" }
        return commands.map { command in
            switch command {
            case .move(let p): return "M" + pair(p)
            case .line(let p): return "L" + pair(p)
            case .quad(let c, let p): return "Q" + pair(c) + " " + pair(p)
            case .cubic(let a, let b, let p): return "C" + pair(a) + " " + pair(b) + " " + pair(p)
            case .close: return "Z"
            }
        }.joined(separator: " ")
    }
}
