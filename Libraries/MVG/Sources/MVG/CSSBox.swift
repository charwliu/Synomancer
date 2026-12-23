import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import Foundation
import CoreGraphics

/// Physical edges in CSS order, after writing-mode and cascade resolution.
public struct CSSEdges<Value: Sendable>: Sendable {
    public var top, right, bottom, left: Value

    public init(top: Value, right: Value, bottom: Value, left: Value) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    public init(_ all: Value) { self.init(top: all, right: all, bottom: all, left: all) }
    var values: [Value] { [top, right, bottom, left] }
}

public struct CSSCorners: Sendable {
    public var topLeft, topRight, bottomRight, bottomLeft: Size2D

    public init(topLeft: Size2D, topRight: Size2D, bottomRight: Size2D, bottomLeft: Size2D) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    public init(_ radius: Double = 0) {
        let size = Size2D(width: radius, height: radius)
        self.init(topLeft: size, topRight: size, bottomRight: size, bottomLeft: size)
    }

    var values: [Size2D] { [topLeft, topRight, bottomRight, bottomLeft] }
}

public struct CSSBorder: Sendable, Equatable {
    public enum Style: Sendable {
        case none, hidden, solid, double, dotted, dashed, inset, outset, groove, ridge
    }
    public var width: Double
    public var style: Style
    public var color: RGBA

    public init(width: Double, style: Style = .solid, color: RGBA) {
        self.width = width
        self.style = style
        self.color = color
    }

    var used: Double { style == .none || style == .hidden ? 0 : width }
}

public struct CSSBox: Sendable {
    public enum Area: Sendable { case border, padding, content }
    public var bounds: Rect2D
    public var corners: CSSCorners
    public var borders: CSSEdges<CSSBorder>
    public var padding: CSSEdges<Double>
    public var color: RGBA
    /// CSS order, front to back. The last layer also clips the color.
    public var backgrounds: [CSSBackground]

    public init(bounds: Rect2D, corners: CSSCorners = .init(),
                borders: CSSEdges<CSSBorder> = .init(.init(width: 0, color: .clear)),
                padding: CSSEdges<Double> = .init(0), color: RGBA = .clear,
                backgrounds: [CSSBackground] = []) {
        self.bounds = bounds
        self.corners = corners
        self.borders = borders
        self.padding = padding
        self.color = color
        self.backgrounds = backgrounds
    }
}

struct CSSContour {
    let rect: Rect2D
    let radii: [Size2D]

    init(_ rect: Rect2D, _ radii: [Size2D]) {
        self.rect = rect
        // One reduction factor preserves the proportions of all eight radii.
        var factor = 1.0
        for i in 0..<4 {
            let a = radii[i], b = radii[(i + 1) % 4]
            let horizontal = i.isMultiple(of: 2)
            let span = horizontal ? a.width + b.width : a.height + b.height
            if span > 0 { factor = min(factor, (horizontal ? rect.width : rect.height) / span) }
        }
        self.radii = radii.map { Size2D(width: $0.width * factor, height: $0.height * factor) }
    }

    func inset(_ amounts: [Double], by fraction: Double = 1) -> Self {
        let top = amounts[0] * fraction, right = amounts[1] * fraction
        let bottom = amounts[2] * fraction, left = amounts[3] * fraction
        let inner = Rect2D(x: rect.minX + left, y: rect.minY + top,
                           width: max(0, rect.width - left - right), height: max(0, rect.height - top - bottom))
        let reduced = radii.enumerated().map { i, radius in
            Size2D(width: max(0, radius.width - (i == 0 || i == 3 ? left : right)),
                   height: max(0, radius.height - (i < 2 ? top : bottom)))
        }
        return Self(inner, reduced)
    }

    var vertices: [CGPoint] {
        [.init(x: rect.minX, y: rect.minY), .init(x: rect.maxX, y: rect.minY),
         .init(x: rect.maxX, y: rect.maxY), .init(x: rect.minX, y: rect.maxY)]
    }

    var centers: [CGPoint] {
        let points = vertices
        return radii.enumerated().map { i, radius in
            guard radius.width > 0 && radius.height > 0 else { return points[i] }
            return CGPoint(x: points[i].x + (i == 0 || i == 3 ? radius.width : -radius.width),
                           y: points[i].y + (i < 2 ? radius.height : -radius.height))
        }
    }

    var path: CGPath {
        let result = CGMutablePath()
        guard !rect.isEmpty else { return result }
        let points = vertices, origins = centers
        result.move(to: CGPoint(x: origins[0].x, y: rect.minY))
        for i in [1, 2, 3, 0] {
            let size = radii[i]
            if size.width == 0 || size.height == 0 {
                result.addLine(to: points[i])
            } else {
                let matrix = CGAffineTransform(translationX: origins[i].x, y: origins[i].y)
                    .scaledBy(x: size.width, y: size.height)
                result.addRelativeArc(center: .zero, radius: 1, startAngle: Double(i - 2) * .pi / 2,
                                      delta: .pi / 2, transform: matrix)
            }
        }
        result.closeSubpath()
        return result
    }
}

struct CSSGeometry {
    let outer, inner, content: CSSContour
    let widths: [Double]

    init(_ box: CSSBox) throws {
        let rect = box.bounds
        guard rect.validMVGRect, box.padding.values.allSatisfy({ $0.isFinite && $0 >= 0 }),
              box.borders.values.allSatisfy({ $0.width.isFinite && $0.width >= 0 && $0.color.validMVGColor }),
              box.corners.values.allSatisfy({ $0.width.isFinite && $0.height.isFinite && $0.width >= 0 && $0.height >= 0 })
        else { throw MVGError.invalidGeometry }
        widths = box.borders.values.map(\.used)
        guard widths[0] + widths[2] <= rect.height, widths[1] + widths[3] <= rect.width else {
            throw MVGError.invalidGeometry
        }
        outer = .init(rect, box.corners.values)
        inner = outer.inset(widths)
        content = inner.inset(box.padding.values)
    }

    subscript(_ area: CSSBox.Area) -> CSSContour {
        switch area {
        case .border: outer
        case .padding: inner
        case .content: content
        }
    }
}

extension MVGRecorder {
    public func drawCSSBox(_ box: CSSBox) throws {
        try recordGroup {
            let geometry = try CSSGeometry(box)
            try backgrounds(box, geometry)
            try borders(box, geometry)
        }
    }

    public func drawCSSBackground(_ box: CSSBox) throws {
        try recordGroup { try backgrounds(box, CSSGeometry(box)) }
    }

    public func drawCSSBorder(_ box: CSSBox) throws {
        try recordGroup { try borders(box, CSSGeometry(box)) }
    }
}
