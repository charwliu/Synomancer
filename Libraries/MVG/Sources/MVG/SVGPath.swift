import Foundation

private extension Point64 {
    func checked() throws -> Point64 {
        guard x.isFinite, y.isFinite else { throw VectorError.invalidGeometry }
        return self
    }
}

extension VectorPath {
    /// Parse an SVG path's d attribute. Arcs are split into cubic segments of at most 90°.
    public init(svgPath: String) throws {
        var parser = SVGPathParser(bytes: Array(svgPath.utf8))
        func narrow(_ p: Point64) throws -> Point {
            let value = Point(p)
            guard value.x.isFinite, value.y.isFinite else { throw VectorError.invalidGeometry }
            return value
        }
        self.init()
        for element in try parser.parse() {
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

private extension Array where Element == PathElement {
    mutating func arc(
        from start: Point64, to end: Point64, radii: Point64, rotation: Double,
        large: Bool, sweep: Bool
    ) throws {
        guard start != end else { return }
        var rx = abs(radii.x)
        var ry = abs(radii.y)
        guard rx > 0, ry > 0 else {
            append(.line(end))
            return
        }
        let angle = rotation * .pi / 180
        let c = cos(angle)
        let s = sin(angle)
        let dx = (start.x - end.x) / 2
        let dy = (start.y - end.y) / 2
        var x = (c * dx + s * dy) / rx
        var y = (-s * dx + c * dy) / ry
        let length = hypot(x, y)
        guard length > 0, length.isFinite else { throw VectorError.invalidGeometry }
        if length > 1 {
            rx *= length
            ry *= length
            x /= length
            y /= length
        }
        let k = (large == sweep ? -1.0 : 1.0) * sqrt(Swift.max(0, 1 / (x * x + y * y) - 1))
        let cx = k * y
        let cy = -k * x
        let theta = atan2(y - cy, x - cx)
        var delta = atan2(-y - cy, -x - cx) - theta
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        guard delta.isFinite else { throw VectorError.invalidGeometry }
        let n = Swift.max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(n)
        let tangent = 4 / 3 * tan(step / 4)
        func at(_ a: Double, _ t: Double) -> Point64 {
            let u = rx * (cx + cos(a) - t * sin(a))
            let v = ry * (cy + sin(a) + t * cos(a))
            return Point64(
                c * u - s * v + start.x - dx, s * u + c * v + start.y - dy)
        }
        for i in 0..<n {
            let a = theta + Double(i) * step
            let b = a + step
            try append(.cubic(at(a, tangent).checked(), at(b, -tangent).checked(),
                              i == n - 1 ? end : at(b, 0).checked()))
        }
    }
}

struct SVGPathParser {
    let bytes: [UInt8]
    var cursor = 0
    var next: UInt8 { cursor < bytes.count ? bytes[cursor] : 0 }
    var digit: Bool { next >= 48 && next <= 57 }
    mutating func whitespace() {
        while next == 32 || next == 9 || next == 10 || next == 13 { cursor += 1 }
    }
    mutating func separator() {
        whitespace()
        if next == 44 {
            cursor += 1
            whitespace()
        }
    }
    mutating func number() throws -> Double {
        separator()
        let start = cursor
        if next == 43 || next == 45 { cursor += 1 }
        while digit { cursor += 1 }
        if next == 46 {
            cursor += 1
            while digit { cursor += 1 }
        }
        if next == 101 || next == 69 {
            cursor += 1
            if next == 43 || next == 45 { cursor += 1 }
            while digit { cursor += 1 }
        }
        guard let n = Double(String(decoding: bytes[start..<cursor], as: UTF8.self)), n.isFinite else {
            throw VectorError.invalidGeometry
        }
        return n
    }
    mutating func point(_ base: Point64) throws -> Point64 {
        try (base + Point64(number(), number())).checked()
    }
    mutating func flag() throws -> Bool {
        separator()
        guard next == 48 || next == 49 else { throw VectorError.invalidGeometry }
        defer { cursor += 1 }
        return next == 49
    }
    mutating func parse() throws -> Path64 {
        var path = Path64()
        var op: Character = " "
        var relative = false
        var current = Point64.zero
        var start = Point64.zero
        var cubic: Point64?
        var quad: Point64?
        while true {
            whitespace()
            if cursor == bytes.count { return path }
            if path.count >= 500_000 { throw MVGError.capacityExceeded }
            if path.count % 1024 == 0 { try Task.checkCancellation() }
            if (65...90).contains(next) || (97...122).contains(next) {
                relative = next >= 97
                op = Character(UnicodeScalar(next & 0xdf))
                cursor += 1
            }
            if path.isEmpty && op != "M" { throw VectorError.invalidGeometry }
            let base = relative ? current : .zero
            let oldCubic = cubic
            let oldQuad = quad
            cubic = nil
            quad = nil
            switch op {
            case "M":
                current = try point(base)
                path.append(.move(current))
                start = current
                op = "L"
            case "H":
                current = try Point64(base.x + number(), current.y).checked()
                path.append(.line(current))
            case "V":
                current = try Point64(current.x, base.y + number()).checked()
                path.append(.line(current))
            case "L":
                current = try point(base)
                path.append(.line(current))
            case "C", "S":
                let a = try op == "C" ? point(base) : (current + (current - (oldCubic ?? current))).checked()
                let b = try point(base)
                current = try point(base)
                path.append(.cubic(a, b, current))
                cubic = b
            case "Q", "T":
                let a = try op == "Q" ? point(base) : (current + (current - (oldQuad ?? current))).checked()
                current = try point(base)
                path.append(.quad(a, current))
                quad = a
            case "A":
                let radii = try point(.zero)
                let rotation = try number()
                let large = try flag()
                let sweep = try flag()
                let p = try point(base)
                try path.arc(
                    from: current, to: p, radii: radii, rotation: rotation, large: large, sweep: sweep)
                current = p
            case "Z":
                path.append(.close)
                current = start
                op = " "
            default: throw VectorError.invalidGeometry
            }
        }
    }
}
