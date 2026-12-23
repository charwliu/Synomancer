public enum TextIndexUnit: Hashable, Sendable { case utf8, utf16, unicodeScalar }
public enum TextIndexError: Error {
    case wrongSource, outOfBounds, splitScalar, splitGrapheme, invalidMapping, unavailable
}
public enum TextAffinity: Sendable { case upstream, downstream }

public struct TextRange: Hashable, Sendable {
    public let source: TextIndexMap
    public let unit: TextIndexUnit
    public let bounds: Range<Int>

    fileprivate init(source: TextIndexMap, unit: TextIndexUnit, bounds: Range<Int>) {
        self.source = source
        self.unit = unit
        self.bounds = bounds
    }

    func checkDomain(of other: TextRange) throws {
        guard source === other.source else { throw TextIndexError.wrongSource }
        guard unit == other.unit else { throw TextIndexError.invalidMapping }
    }
}

private extension Array where Element == Int {
    func lowerBound(_ value: Int) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if self[mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

public final class TextIndexMap: Hashable, Sendable {
    public let text: String
    // Both tables include the end sentinel. Scalar offsets are table indices.
    private let bytes, codeUnits, graphemeStarts: [Int]

    public init(_ text: String) {
        self.text = text
        var bytes = [0], units = [0], starts = [0]
        for character in text {
            for scalar in character.unicodeScalars {
                bytes.append(bytes[bytes.count - 1] + scalar.utf8.count)
                units.append(units[units.count - 1] + scalar.utf16.count)
            }
            starts.append(bytes.count - 1)
        }
        self.bytes = bytes
        codeUnits = units
        graphemeStarts = starts
    }

    public static func == (lhs: TextIndexMap, rhs: TextIndexMap) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    private func scalar(_ offset: Int, in unit: TextIndexUnit) throws -> Int {
        guard offset >= 0 else { throw TextIndexError.outOfBounds }
        if unit == .unicodeScalar {
            guard offset < bytes.count else { throw TextIndexError.outOfBounds }
            return offset
        }
        let offsets = unit == .utf8 ? bytes : codeUnits
        let index = offsets.lowerBound(offset)
        guard index < offsets.count else { throw TextIndexError.outOfBounds }
        guard offsets[index] == offset else { throw TextIndexError.splitScalar }
        return index
    }

    private func mapped(_ scalars: Range<Int>, to unit: TextIndexUnit) -> TextRange {
        func offset(_ index: Int) -> Int {
            switch unit {
            case .unicodeScalar: index
            case .utf8: bytes[index]
            case .utf16: codeUnits[index]
            }
        }
        return TextRange(source: self, unit: unit, bounds: offset(scalars.lowerBound)..<offset(scalars.upperBound))
    }

    public func range(_ bounds: Range<Int>, in unit: TextIndexUnit) throws -> TextRange {
        _ = try scalar(bounds.lowerBound, in: unit)
        _ = try scalar(bounds.upperBound, in: unit)
        return TextRange(source: self, unit: unit, bounds: bounds)
    }

    public func convert(_ range: TextRange, to unit: TextIndexUnit) throws -> TextRange {
        guard range.source === self else { throw TextIndexError.wrongSource }
        if range.unit == unit { return range }
        let lo = try scalar(range.bounds.lowerBound, in: range.unit)
        let hi = try scalar(range.bounds.upperBound, in: range.unit)
        return mapped(lo..<hi, to: unit)
    }

    public func graphemes(overlapping range: TextRange) throws -> [TextRange] {
        let span = try convert(range, to: .unicodeScalar).bounds
        guard !span.isEmpty else { return [] }
        let first = graphemeStarts.lowerBound(span.lowerBound + 1) - 1
        let end = graphemeStarts.lowerBound(span.upperBound)
        return (first..<end).map { mapped(graphemeStarts[$0]..<graphemeStarts[$0 + 1], to: range.unit) }
    }

    public func caret(at point: TextRange, affinity: TextAffinity) throws -> TextRange {
        let span = try convert(point, to: .unicodeScalar).bounds
        guard span.isEmpty else { throw TextIndexError.invalidMapping }
        let index = graphemeStarts.lowerBound(span.lowerBound)
        if graphemeStarts[index] == span.lowerBound { return point }
        let target = graphemeStarts[affinity == .upstream ? index - 1 : index]
        return mapped(target..<target, to: point.unit)
    }
}
