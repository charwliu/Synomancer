import Foundation
import GraphicsCore

extension CSSGradient {
    private enum Frame {
        case linear(Point2D, Double, Double, Double)
        case radial(Point2D, Double, Double)
        case conic(Point2D, Double)

        var length: Double {
            switch self {
            case let .linear(_, _, _, length): length
            case let .radial(_, radius, _): radius
            case .conic: 1
            }
        }

        func geometry(_ start: Double, _ end: Double) throws -> (GradientGeometry, Affine2D) {
            let identity = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
            switch self {
            case let .linear(center, x, y, length):
                func point(_ t: Double) -> Point2D {
                    Point2D(x: center.x + x * length * (t - 0.5), y: center.y + y * length * (t - 0.5))
                }
                return (.linear(start: point(start), end: point(end)), identity)
            case let .radial(center, x, y):
                guard start >= 0 else { throw CSSError.unsupported("negative radial stop") }
                let transform = Affine2D(a: 1, b: 0, c: 0, d: y / x, tx: 0, ty: center.y * (1 - y / x))
                return (.radial(center: center, radius: end * x, focus: center, focalRadius: start * x), transform)
            case let .conic(center, angle):
                return (.sweep(center: center, startRadians: angle + start * 2 * .pi,
                               endRadians: angle + end * 2 * .pi), identity)
            }
        }
    }

    private func frame(_ tokens: [String], _ box: Rect2D, _ context: CSSLengthContext) throws -> Frame {
        let w = box.size.width, h = box.size.height
        guard w > 0, h > 0, [w, h, box.origin.x, box.origin.y].allSatisfy(\.isFinite)
        else { throw CSSError.invalidEnvironment }
        let split = tokens.firstIndex(of: "at") ?? tokens.count
        var shape = Array(tokens.prefix(split))
        let position = split == tokens.count ? "center" : tokens.dropFirst(split + 1).joined(separator: " ")
        guard let placement = BackgroundPosition(position) else { throw CSSError.unsupported(position) }
        let p = try placement.point(w, h, context)
        let center = Point2D(x: box.origin.x + p.x, y: box.origin.y + p.y)
        if function == "linear-gradient" {
            guard split == tokens.count else { throw CSSError.unsupported(position) }
            var x = 0.0, y = 1.0
            if shape.count == 1, let angle = CSSSyntax.gradientAngle(shape[0]) {
                x = sin(angle)
                y = -cos(angle)
            } else if !shape.isEmpty {
                guard shape.removeFirst() == "to" else { throw CSSError.unsupported(function) }
                x = shape.contains("left") ? -h : shape.contains("right") ? h : 0
                y = shape.contains("top") ? -w : shape.contains("bottom") ? w : 0
                let norm = hypot(x, y)
                guard norm > 0, shape.count == (x == 0 || y == 0 ? 1 : 2) else { throw CSSError.unsupported(function) }
                x /= norm
                y /= norm
            }
            return .linear(center, x, y, abs(x) * w + abs(y) * h)
        }
        if function == "conic-gradient" {
            if shape.isEmpty { return .conic(center, -.pi / 2) }
            guard shape.count == 2, shape[0] == "from", let angle = CSSSyntax.gradientAngle(shape[1])
            else { throw CSSError.unsupported(function) }
            return .conic(center, angle - .pi / 2)
        }
        let circle = shape.contains("circle"), ellipse = shape.contains("ellipse")
        guard !circle || !ellipse else { throw CSSError.unsupported(function) }
        shape.removeAll { $0 == "circle" || $0 == "ellipse" }
        let extent = shape.first ?? "farthest-corner"
        if ["closest-side", "closest-corner", "farthest-side", "farthest-corner"].contains(extent) {
            guard shape.count <= 1 else { throw CSSError.unsupported(function) }
            let near = extent.hasPrefix("closest"), corner = extent.hasSuffix("corner")
            let dx = abs(p.x), dy = abs(p.y), ex = abs(w - p.x), ey = abs(h - p.y)
            let a = near ? min(dx, ex) : max(dx, ex), b = near ? min(dy, ey) : max(dy, ey)
            if circle {
                let radius = corner ? hypot(a, b) : near ? min(a, b) : max(a, b)
                return .radial(center, radius, radius)
            }
            let scale = corner ? sqrt(2.0) : 1
            return .radial(center, a * scale, b * scale)
        }
        guard let x = CSSLength(extent) else { throw CSSError.unsupported(extent) }
        let rx = try x.resolve(in: context.relative(to: w))
        if shape.count == 1, !ellipse, !extent.contains("%"), rx >= 0 { return .radial(center, rx, rx) }
        guard !circle, shape.count == 2, let y = CSSLength(shape[1]) else { throw CSSError.unsupported(function) }
        let ry = try y.resolve(in: context.relative(to: h))
        guard rx >= 0, ry >= 0 else { throw CSSError.unsupported(function) }
        return .radial(center, rx, ry)
    }

    public func brush(in box: Rect2D, context: CSSLengthContext, current: ColorValue) throws -> Brush {
        try Task.checkCancellation()
        let parts = CSSSyntax.components(body[...], separatedBy: ",")
        guard parts.count <= 1025 else { throw CSSError.limitExceeded }
        var head = CSSSyntax.words(in: parts[0]).map { $0.lowercased() }
        guard let first = head.first else { throw CSSError.unsupported(function) }
        let hasHeader = CSSColor(first) == nil
        if !hasHeader { head = [] }
        var space = GraphicsSpace.sRGB
        if let index = head.firstIndex(of: "in") {
            guard index + 1 < head.count else { throw CSSError.unsupported(function) }
            switch head[index + 1] {
            case "srgb": break
            case "srgb-linear": space = .linearSRGB
            case "display-p3": space = .displayP3
            default: throw CSSError.unsupported(head[index + 1])
            }
            head.removeSubrange(index...index + 1)
        }
        let frame = try frame(head, box, context)
        let distance = frame.length
        var offsets: [Double?] = [], colors: [ColorValue] = []
        let stops = parts.dropFirst(hasHeader ? 1 : 0)
        guard stops.count >= 2 else { throw CSSError.unsupported(function) }
        for part in stops {
            try Task.checkCancellation()
            let words = CSSSyntax.words(in: part)
            guard (1...3).contains(words.count), let color = CSSColor(String(words[0]))
            else { throw CSSError.unsupported(String(part)) }
            let resolved: ColorValue = switch color { case .currentColor: current; case .value(let v): v }
            if words.count == 1 { offsets.append(nil); colors.append(resolved) }
            for word in words.dropFirst() {
                let token = String(word)
                let value: Double
                if function == "conic-gradient" {
                    if let angle = CSSSyntax.gradientAngle(token) { value = angle / (2 * .pi) }
                    else if token.hasSuffix("%"), let number = Double(token.dropLast()) { value = number / 100 }
                    else { throw CSSError.unsupported(token) }
                } else if let length = CSSLength(token) {
                    let basis = distance > 0 ? distance : 1
                    value = try length.resolve(in: context.relative(to: basis)) / basis
                } else { throw CSSError.unsupported(token) }
                guard value.isFinite else { throw CSSError.invalidEnvironment }
                offsets.append(value)
                colors.append(resolved)
            }
        }
        CSSSyntax.distributeStops(&offsets)
        let positions = offsets.compactMap { $0 }
        guard let firstStop = positions.first, let last = positions.last, let final = colors.last,
              positions.count == colors.count else { throw CSSError.unsupported(function) }
        if case .radial(_, _, 0) = frame { return .color(final) }
        if distance == 0 || (repeating && last == firstStop) { return .color(final) }
        let start = repeating ? firstStop : min(firstStop, 0)
        let end = repeating ? last : max(last, 1)
        let (geometry, transform) = try frame.geometry(start, end)
        let normalized = try zip(positions, colors).map { position, color in
            try ColorStop(offset: (position - start) / (end - start), color: color)
        }
        let brush = Brush.gradient(geometry, stops: normalized, interpolation: space,
                                    spread: repeating ? .repeatPattern : .pad, toUser: transform)
        do { _ = try Paint(fill: brush) } catch { throw CSSError.unsupported(function) }
        return brush
    }
}
