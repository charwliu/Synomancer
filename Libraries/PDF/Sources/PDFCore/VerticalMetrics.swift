import CoreGraphics

/// Vertical displacement and the vertical origin relative to the horizontal
/// glyph origin, in thousandths of a text-space unit.
struct VerticalMetrics {
    struct Entry {
        let advance, x, y: Double
    }

    private let defaultY, defaultAdvance: Double
    private var overrides = [Int: Entry]()

    init(_ descendant: ResourceDict) throws {
        let defaults = try has(descendant, "DW2") ? numbers(list(descendant, "DW2"), 2) : [880, -1000]
        defaultY = defaults[0]
        defaultAdvance = defaults[1]
        guard has(descendant, "W2") else { return }
        let widths = try require(list(descendant, "W2"), "W2 array")
        var index = 0
        func entry(_ values: ResourceList, _ i: Int) throws -> Entry {
            try Entry(advance: number(values, i), x: number(values, i + 1), y: number(values, i + 2))
        }
        func insert(_ cid: Int, _ metric: Entry) throws {
            guard overrides.updateValue(metric, forKey: cid) == nil else { throw PDFUnsupported("duplicate W2 CID") }
        }
        while index < resourceCount(widths) {
            try Task.checkCancellation()
            let first = try require(Int(exactly: number(widths, index)))
            index += 1
            guard (0...65535).contains(first), index < resourceCount(widths) else { throw PDFUnsupported("W2 CID") }
            var values: ResourceList?
            if resourceArray(widths, index, &values), let values {
                let count = resourceCount(values)
                guard count > 0, count.isMultiple(of: 3), count / 3 <= 65536 - first else {
                    throw PDFUnsupported("W2 triples")
                }
                for offset in 0..<(count / 3) { try insert(first + offset, entry(values, offset * 3)) }
                index += 1
            } else {
                let last = try require(Int(exactly: number(widths, index)))
                guard (first...65535).contains(last) else { throw PDFUnsupported("W2 range") }
                let metric = try entry(widths, index + 1)
                for cid in first...last { try insert(cid, metric) }
                index += 4
            }
        }
    }

    var cost: Int { overrides.count * 64 }

    func metric(_ cid: Int, width: Double) -> Entry {
        overrides[cid] ?? Entry(advance: defaultAdvance, x: width / 2, y: defaultY)
    }
}
