import struct GraphicsCore.Rect2D
import enum GraphicsCore.PathElement2D
import struct GraphicsCore.Point2D
import Foundation
import CoreGraphics

/// Layout supplies a baseline segment and the signed distance to the line
/// center. Positive offsets point down for a left-to-right horizontal line.
public struct CSSTextDecoration: Sendable {
    public enum Style: String, Sendable { case solid, double, dotted, dashed, wavy }
    public var start, end: Point2D
    public var offset, thickness: Double
    public var style: Style
    public var color: RGBA

    public init(start: Point2D, end: Point2D, offset: Double, thickness: Double,
                style: Style = .solid, color: RGBA) {
        self.start = start
        self.end = end
        self.offset = offset
        self.thickness = thickness
        self.style = style
        self.color = color
    }
}

extension MVGRecorder {
    public func drawCSSTextDecoration(_ line: CSSTextDecoration) throws {
        try recordGroup {
            let delta = line.end - line.start
            let length = hypot(delta.x, delta.y), t = line.thickness
            guard line.start.finitePoint, line.end.finitePoint, length.isFinite,
                  line.offset.isFinite, t.isFinite, t > 0 else { throw MVGError.invalidGeometry }
            guard line.color.validMVGColor else { throw MVGError.invalidResource }
            if length == 0 || line.color.value.w == 0 { return }
            let unit = delta / length
            let base = line.start + Point2D(-unit.y, unit.x) * line.offset
            try concat(.init(a: unit.x, b: unit.y, c: -unit.y, d: unit.x, tx: base.x, ty: base.y))
            func stripe(_ y: Double) -> [PathElement2D] {
                Rect2D(x: 0, y: y - t / 2, width: length, height: t).mvgPath
            }
            let path: [PathElement2D]
            switch line.style {
            case .solid: path = stripe(0)
            case .double: path = stripe(-t) + stripe(t)
            case .dotted, .dashed, .wavy:
                guard length / t <= 8192 else { throw MVGError.capacityExceeded }
                let curve = CGMutablePath()
                if line.style == .wavy {
                    let halves = max(1, Int((length / (3 * t)).rounded()))
                    let step = length / Double(halves)
                    curve.move(to: .zero)
                    for i in 0..<halves {
                        let x = Double(i) * step
                        let y = (i.isMultiple(of: 2) ? 1.0 : -1.0) * t * 4 / 3
                        curve.addCurve(to: CGPoint(x: x + step, y: 0),
                                       control1: CGPoint(x: x + step / 3, y: y),
                                       control2: CGPoint(x: x + 2 * step / 3, y: y))
                    }
                    try clip(Rect2D(x: 0, y: -2 * t, width: length, height: 4 * t).mvgPath, rule: .nonZero)
                    path = try curve.copy(strokingWithWidth: t, lineCap: .butt, lineJoin: .round, miterLimit: 2).elements64
                } else {
                    let dot = line.style == .dotted
                    let step = dot ? 2 * t : 5 * t
                    let count = max(1, Int(ceil(length / step)))
                    for i in 0..<count {
                        let x = Double(i) * step
                        if dot {
                            let d = min(t, length - x)
                            curve.addEllipse(in: CGRect(x: x, y: -d / 2, width: d, height: d))
                        } else {
                            curve.addRect(CGRect(x: x, y: -t / 2, width: min(3 * t, length - x), height: t))
                        }
                    }
                    path = try curve.elements64
                }
            }
            try fill(path, paint: .solid(line.color), rule: .nonZero)
        }
    }
}
