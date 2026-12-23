import struct GraphicsCore.Size2D
import struct GraphicsCore.ImageID
import struct GraphicsCore.Affine2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import Foundation
import CoreGraphics

/// Resolved CSS gradient. Angles are clockwise radians from twelve o'clock.
/// Centers are fractions of the tile. Explicit radii are in local user units.
public enum CSSGradient: Sendable {
    case linear(Gradient, angle: Double, span: Double = 1)
    case radial(Gradient, center: Point2D = .init(x: 0.5, y: 0.5), radii: Size2D? = nil)
    case conic(Gradient, center: Point2D = .init(x: 0.5, y: 0.5), from: Double = 0, span: Double = 1)
}

public struct CSSBackground: Sendable {
    public enum Source: Sendable {
        case image(ImageID)
        case gradient(CSSGradient)
        case none
    }
    public enum Repetition: Sendable { case none, x, y, both }
    public var source: Source
    public var origin: CSSBox.Area
    public var clip: CSSBox.Area
    public var size: Size2D?
    public var position: Point2D
    public var offset: Point2D
    public var repetition: Repetition

    /// size is the resolved tile size, defaulting to the positioning area.
    /// position is a fraction of free space, offset is an additional translation.
    public init(_ source: Source, origin: CSSBox.Area = .padding, clip: CSSBox.Area = .border,
                size: Size2D? = nil, position: Point2D = .init(x: 0, y: 0), offset: Point2D = .init(x: 0, y: 0),
                repetition: Repetition = .both) {
        self.source = source
        self.origin = origin
        self.clip = clip
        self.size = size
        self.position = position
        self.offset = offset
        self.repetition = repetition
    }
}

private extension Gradient {
    /// Convert premultiplied sRGB interpolation to the backend's 512 samples.
    /// Leave equal-alpha ramps untouched, including duplicate hard stops.
    func cssRamp() throws -> Gradient {
        try RasterBrush.linear(self, from: .zero, to: .init(1, 0)).validate()
        guard let first = stops.first, stops.contains(where: { $0.color.value.w != first.color.value.w })
        else { return self }
        var output = [Stop](), j = 0
        for i in 0..<512 {
            let x = Float(i) / 511
            while j + 1 < stops.count && stops[j + 1].offset <= x { j += 1 }
            let a = stops[j], b = stops[min(j + 1, stops.count - 1)]
            let t = b.offset > a.offset ? max(0, (x - a.offset) / (b.offset - a.offset)) : 0
            let left = a.color.value, right = b.color.value
            let l = left.w * (1 - t), r = right.w * t
            let rgb = l + r > 0 ? (left * l + right * r) / (l + r) : .zero
            output.append(.init(x, RGBA(rgb.x, rgb.y, rgb.z, l + r)))
        }
        return Gradient(output, extend: extend)
    }
}

private struct CSSGradientPaint {
    let brush: RasterBrush
    let transform: Affine2D

    init(_ gradient: CSSGradient, size: Size2D) throws {
        let w = size.width, h = size.height
        switch gradient {
        case .linear(let stops, let angle, let span):
            guard angle.isFinite, span.isFinite, span > 0 else { throw MVGError.invalidGeometry }
            let direction = Point2D(sin(angle), -cos(angle))
            let center = Point2D(w, h) / 2
            let delta = direction * ((abs(direction.x) * w + abs(direction.y) * h) / 2)
            brush = .linear(try stops.cssRamp(), from: center - delta, to: center - delta + delta * (2 * span))
            transform = .identity
        case .radial(let stops, let center, let radii):
            let p = center * Point2D(w, h)
            // Default CSS ellipse extends to the farthest corner.
            let rx = radii?.width ?? max(abs(p.x), abs(w - p.x)) * sqrt(2)
            let ry = radii?.height ?? max(abs(p.y), abs(h - p.y)) * sqrt(2)
            guard p.finitePoint, rx > 0, ry > 0 else { throw MVGError.invalidGeometry }
            transform = try Affine2D(translationX: p.x, y: p.y).scaledBy(x: rx, y: ry).checked()
            brush = .radial(try stops.cssRamp(), center: .zero, radius: 1)
        case .conic(let stops, let center, let angle, let span):
            let p = center * Point2D(w, h)
            guard p.finitePoint, angle.isFinite, span.isFinite, span > 0 else { throw MVGError.invalidGeometry }
            // Move the sweep seam itself, so a pad ramp wraps at the CSS start.
            transform = try Affine2D(translationX: p.x, y: p.y).rotated(by: angle - .pi / 2).checked()
            brush = .sweep(try stops.cssRamp(), center: .zero, startRadians: 0, endRadians: 2 * .pi * span)
        }
    }
}

private func tileOrigins(_ start: Double, _ step: Double, _ lo: Double, _ hi: Double,
                         repeats: Bool) throws -> [Double] {
    guard start.isFinite, step.isFinite, step > 0 else { throw MVGError.invalidGeometry }
    if !repeats { return start < hi && start + step > lo ? [start] : [] }
    let first = start + floor((lo - start) / step) * step
    guard let count = Int(exactly: ceil((hi - first) / step)), (1...4096).contains(count)
    else { throw MVGError.capacityExceeded }
    return (0..<count).map { first + Double($0) * step }
}

extension MVGRecorder {
    func backgrounds(_ box: CSSBox, _ geometry: CSSGeometry) throws {
        guard box.color.validMVGColor else { throw MVGError.invalidResource }
        let base = geometry[box.backgrounds.last?.clip ?? .border]
        if box.color.value.w > 0 && !base.rect.isEmpty {
            try fill(base.path.elements64, paint: .solid(box.color), rule: .nonZero)
        }
        var remaining = 4096
        for layer in box.backgrounds.reversed() {
            try Task.checkCancellation()
            if case .none = layer.source { continue }
            let clip = geometry[layer.clip], area = geometry[layer.origin].rect
            let size = layer.size ?? area.size
            if clip.rect.isEmpty || size.width == 0 || size.height == 0 { continue }
            let p = Point2D(area.minX, area.minY) + layer.offset +
                layer.position * Point2D(area.width - size.width, area.height - size.height)
            let repeatX = layer.repetition == .x || layer.repetition == .both
            let repeatY = layer.repetition == .y || layer.repetition == .both
            let tile = Rect2D(x: p.x, y: p.y, width: size.width, height: size.height)
            guard tile.validMVGRect else { throw MVGError.invalidGeometry }
            // Repeating brushes cover both axes. Restrict the other
            // dimension to the positioned tile for one-axis repetition.
            let strip = Rect2D(x: repeatX ? clip.rect.minX : tile.minX,
                               y: repeatY ? clip.rect.minY : tile.minY,
                               width: repeatX ? clip.rect.width : tile.width,
                               height: repeatY ? clip.rect.height : tile.height)
            if !strip.intersects(clip.rect) { continue }
            try save()
            try self.clip(clip.path.elements64, rule: .nonZero)
            switch layer.source {
            case .none: break
            case .image(let id):
                if !repeatX && !repeatY {
                    try draw(image: id, in: tile)
                } else {
                    try fillPattern(strip.mvgPath, image: id, tile: tile)
                }
            case .gradient(let gradient):
                let xs = try tileOrigins(p.x, size.width, clip.rect.minX, clip.rect.maxX, repeats: repeatX)
                let ys = try tileOrigins(p.y, size.height, clip.rect.minY, clip.rect.maxY, repeats: repeatY)
                remaining -= xs.count * ys.count
                guard remaining >= 0 else { throw MVGError.capacityExceeded }
                let paint = try CSSGradientPaint(gradient, size: size)
                // Adjacent antialiased rectangles lose alpha when composited
                // separately. A full axial ramp can repeat in a single draw.
                if xs.count * ys.count > 1, case .linear(_, let angle, 1) = gradient,
                   case .linear(let ramp, _, _) = paint.brush, ramp.extend == .pad,
                   (repeatX && abs(cos(angle)) < 1e-12) || (repeatY && abs(sin(angle)) < 1e-12) {
                    let horizontal = abs(cos(angle)) < 1e-12
                    let delta = horizontal ? Point2D(size.width, 0) : Point2D(0, size.height)
                    let forward = horizontal ? sin(angle) > 0 : cos(angle) < 0
                    let brush = RasterBrush.linear(Gradient(ramp.stops, extend: .repeatPattern),
                                             from: forward ? p : p + delta, to: forward ? p + delta : p)
                    try fill(strip.mvgPath, paint: brush, rule: .nonZero)
                } else {
                    for y in ys {
                        for x in xs {
                            try Task.checkCancellation()
                            let tile = Rect2D(x: x, y: y, width: size.width, height: size.height)
                            try save()
                            let matrix = try Affine2D(translationX: x, y: y).compose(paint.transform).checked()
                            try concat(matrix)
                            try fill(RecordedPath(tile.mvgPath).applying(matrix.inverted()).path, paint: paint.brush, rule: .nonZero)
                            try restore()
                        }
                    }
                }
            }
            try restore()
        }
    }
}
