@_spi(Rendering) import GraphicsCore

/// A small vector Form can be reduced directly to a clip and one fill.
/// All points use the same transforms and operation order as the content interpreter.
struct CompactForm {
    let clip, outline: [PathElement2D]
    let colorSpace, graphicsState: String
    let tint: Double
    let rule: FillRule
    let transformSaves: Int
    let geometryUnits, operators: Int

    var stateOperators: Int { 8 + 2 * transformSaves }

    init?(_ bytes: UnsafeRawBufferPointer, transform: Affine2D) {
        guard bytes.count <= 1024 else { return nil }
        var reader = Reader(bytes: bytes)
        guard reader.consume("q"), let clip = reader.rectangle(transform),
              reader.consume("W"), reader.consume("n"),
              let colorSpace = reader.name(), reader.consume("cs"),
              let tint = reader.number(), reader.consume("scn"),
              let graphicsState = reader.name(), reader.consume("gs"),
              reader.consume("q"), let first = reader.matrix(), reader.consume("cm") else { return nil }
        var drawing = first.concatenating(transform)
        let nested = reader.consume("q")
        if nested {
            guard let second = reader.matrix(), reader.consume("cm") else { return nil }
            drawing = second.concatenating(drawing)
        }
        let path = PathBuffer2D()
        var geometryUnits = 5  // The initial rectangular clip.
        var operators = 1
        var rule: FillRule?
        while rule == nil {
            if reader.consume("f*") {
                rule = .evenOdd
                break
            }
            if reader.consume("f") {
                rule = .nonZero
                break
            }
            if reader.consume("h") {
                path.append(.close)
                geometryUnits += 1
            } else {
                // Read at most the six coordinates of a cubic, then resolve its operator.
                guard let x = reader.number(), let y = reader.number() else { return nil }
                let p = Point2D(x: x, y: y).applying(drawing)
                if reader.consume("m") { path.append(.move(p)) }
                else if reader.consume("l") { path.append(.line(p)) }
                else {
                    guard let u = reader.number(), let v = reader.number() else { return nil }
                    if reader.consume("re") {
                        path.append(contentsOf: Reader.rectangle(x, y, u, v, drawing))
                        geometryUnits += 4
                    } else {
                        guard let a = reader.number(), let b = reader.number(), reader.consume("c") else { return nil }
                        path.append(.cubic(p, Point2D(x: u, y: v).applying(drawing),
                                           Point2D(x: a, y: b).applying(drawing)))
                    }
                }
                geometryUnits += 1
            }
            operators += 1
        }
        guard let rule, !path.isEmpty, (!nested || reader.consume("Q")),
              reader.consume("Q"), reader.consume("Q"), reader.atEnd() else { return nil }
        self.clip = clip
        outline = path.elements
        self.colorSpace = colorSpace
        self.graphicsState = graphicsState
        self.tint = tint
        self.rule = rule
        transformSaves = nested ? 2 : 1
        self.geometryUnits = geometryUnits
        self.operators = operators + 8 + 3 * transformSaves
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        private var offset = 0

        init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

        private static func space(_ byte: UInt8) -> Bool {
            switch byte {
            case 0, 9, 10, 12, 13, 32: true
            default: false
            }
        }

        private mutating func skipSpaces() {
            while offset < bytes.count, Self.space(bytes[offset]) { offset += 1 }
        }

        private func boundary(at end: Int) -> Bool {
            end == bytes.count || Self.space(bytes[end]) || bytes[end] == 47
        }

        mutating func atEnd() -> Bool {
            skipSpaces()
            return offset == bytes.count
        }

        mutating func consume(_ token: StaticString) -> Bool {
            skipSpaces()
            let end = offset + token.utf8CodeUnitCount
            guard end <= bytes.count, boundary(at: end) else { return false }
            let matches = token.withUTF8Buffer { keyword in
                for i in keyword.indices where bytes[offset + i] != keyword[i] { return false }
                return true
            }
            if matches { offset = end }
            return matches
        }

        mutating func name() -> String? {
            skipSpaces()
            guard offset < bytes.count, bytes[offset] == 47 else { return nil }
            offset += 1
            let start = offset
            while !boundary(at: offset) {
                switch bytes[offset] {
                case 48...57, 65...90, 97...122: offset += 1
                default: return nil
                }
            }
            guard (1...32).contains(offset - start) else { return nil }
            return String(decoding: bytes[start..<offset], as: UTF8.self)
        }

        mutating func number() -> Double? {
            skipSpaces()
            guard offset < bytes.count else { return nil }
            let negative = bytes[offset] == 45
            if negative || bytes[offset] == 43 { offset += 1 }
            var digits = 0, integer: UInt64 = 0, divisor: UInt64 = 1
            var fractional = false
            while offset < bytes.count {
                let c = bytes[offset]
                if c == 46 {
                    guard !fractional else { return nil }
                    fractional = true
                } else if (48...57).contains(c) {
                    digits += 1
                    guard digits <= 15 else { return nil }
                    integer = integer * 10 + UInt64(c - 48)
                    if fractional { divisor *= 10 }
                } else {
                    break
                }
                offset += 1
            }
            guard digits > 0, boundary(at: offset) else { return nil }
            // Both integers are exactly representable before the one rounded division.
            let scalar = Double(integer) / Double(divisor)
            guard scalar < 1e8 else { return nil }
            return negative ? -scalar : scalar
        }

        mutating func matrix() -> Affine2D? {
            guard let a = number(), let b = number(), let c = number(), let d = number(),
                  let x = number(), let y = number(), abs(a * d - b * c) > 1e-14 else { return nil }
            return Affine2D(a: a, b: b, c: c, d: d, tx: x, ty: y)
        }

        mutating func rectangle(_ transform: Affine2D) -> [PathElement2D]? {
            guard let x = number(), let y = number(), let w = number(), let h = number(),
                  consume("re") else { return nil }
            return Self.rectangle(x, y, w, h, transform)
        }

        static func rectangle(_ x: Double, _ y: Double, _ w: Double, _ h: Double,
                              _ transform: Affine2D) -> [PathElement2D] {
            func point(_ dx: Double, _ dy: Double) -> Point2D {
                Point2D(x: x + dx, y: y + dy).applying(transform)
            }
            return [.move(point(0, 0)), .line(point(w, 0)), .line(point(w, h)), .line(point(0, h)), .close]
        }
    }
}
