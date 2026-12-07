import Foundation

/// Flex sizing uses the CSS logical axes. The fixed-page compositor supplies measurements and paints the resulting boxes.
struct ReaderEPUBFlexLayout {
    static let shorthands: Set<String> = ["flex", "flex-flow", "gap"]
    static let properties: Set<String> = shorthands.union([
        "flex-grow", "flex-shrink", "flex-basis", "flex-direction", "flex-wrap", "row-gap", "column-gap",
        "order", "justify-content", "align-items", "align-self", "align-content",
        "max-inline-size", "min-block-size", "max-block-size",
        "margin-inline-start", "margin-inline-end", "margin-block-start", "margin-block-end"
    ])
    private static let directions = ["row", "row-reverse", "column", "column-reverse"]
    private static let wraps = ["nowrap", "wrap", "wrap-reverse"]

    private static func factor(_ string: String) -> CGFloat? {
        guard let number = ReaderEPUBCSSMeasurement(string, dimension: .number) else { return nil }
        let value = number.resolve(relative: 0, em: 16)
        return value >= 0 ? value : nil
    }

    static func abbreviation(_ property: String, value: String, pending: Bool) -> [String: String] {
        let keys = switch property {
        case "flex": ["flex-grow", "flex-shrink", "flex-basis"]
        case "flex-flow": ["flex-direction", "flex-wrap"]
        default: ["row-gap", "column-gap"]
        }
        let components = ReaderEPUBCSS.words(in: value[...]).map { $0.lowercased() }
        if pending || (components.count == 1 && ["inherit", "initial", "unset", "revert", "revert-layer"].contains(components[0])) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        switch property {
        case "flex-flow":
            guard (1...2).contains(components.count) else { return [:] }
            let direction = components.filter { directions.contains($0) }
            let wrap = components.filter { wraps.contains($0) }
            guard direction.count <= 1, wrap.count <= 1, direction.count + wrap.count == components.count else { return [:] }
            return ["flex-direction": direction.first ?? "row", "flex-wrap": wrap.first ?? "nowrap"]
        case "gap":
            guard (1...2).contains(components.count), components.allSatisfy({
                $0 == "normal" || ReaderEPUBCSSMeasurement($0, nonnegative: true, allowsViewportUnits: true) != nil
            }) else { return [:] }
            return ["row-gap": components[0], "column-gap": components.last!]
        default:
            if components == ["none"] { return ["flex-grow": "0", "flex-shrink": "0", "flex-basis": "auto"] }
            if components == ["auto"] { return ["flex-grow": "1", "flex-shrink": "1", "flex-basis": "auto"] }
            guard (1...3).contains(components.count) else { return [:] }
            var factors: [String] = []
            var basis: String?
            var factorsWereClosed = false
            for component in components {
                if factors.count < 2, factor(component) != nil, !factorsWereClosed {
                    factors.append(component)
                } else if basis == nil, ["auto", "content", "min-content", "max-content"].contains(component)
                    || ReaderEPUBCSSMeasurement(component, nonnegative: true, allowsViewportUnits: true) != nil {
                    basis = component
                    factorsWereClosed = !factors.isEmpty
                } else { return [:] }
            }
            return ["flex-grow": factors.first ?? "1", "flex-shrink": factors.dropFirst().first ?? "1", "flex-basis": basis ?? "0%"]
        }
    }

    struct Axes {
        let logical: ReaderEPUBTableAxes
        let row: Bool
        let reverse: Bool
        let wrap: Bool
        let wrapReverse: Bool

        init(mode: ReaderEPUBWritingMode, rightToLeft: Bool, style: [String: String]) {
            logical = .init(mode: mode, rightToLeft: rightToLeft)
            let direction = style["flex-direction"]?.lowercased()
            row = direction != "column" && direction != "column-reverse"
            reverse = direction == "row-reverse" || direction == "column-reverse"
            let wrapping = style["flex-wrap"]?.lowercased()
            wrapReverse = wrapping == "wrap-reverse"
            wrap = wrapping == "wrap" || wrapReverse
        }

        var mainIsHorizontal: Bool { row != logical.vertical }

        /// Flex sizes encode main and cross in width and height respectively.
        func transpose(_ size: CGSize) -> CGSize {
            mainIsHorizontal ? size : CGSize(width: size.height, height: size.width)
        }

        func physical(_ rect: CGRect, within size: CGSize, at origin: CGPoint) -> CGRect {
            let main = reverse ? size.width - rect.maxX : rect.minX
            let cross = wrapReverse ? size.height - rect.maxY : rect.minY
            let logicalRect = row ? CGRect(x: main, y: cross, width: rect.width, height: rect.height)
                : CGRect(x: cross, y: main, width: rect.height, height: rect.width)
            let logicalSize = row ? size : CGSize(width: size.height, height: size.width)
            return logical.physical(logicalRect, in: logicalSize, at: origin)
        }

        func edges(_ values: [ReaderEPUBBoxBorder.Side: Margin]) -> (main: [Margin], cross: [Margin]) {
            var inline = [Margin(), Margin()]
            var block = [Margin(), Margin()]
            for (side, value) in values {
                switch logical.logical(side) {
                case .inlineStart: inline[0] = value
                case .inlineEnd: inline[1] = value
                case .blockStart: block[0] = value
                case .blockEnd: block[1] = value
                }
            }
            let main = row ? inline : block
            let cross = row ? block : inline
            return (reverse ? Array(main.reversed()) : main,
                    wrapReverse ? Array(cross.reversed()) : cross)
        }
    }

    struct Margin {
        var value: CGFloat = 0
        var automatic = false
    }

    struct Limits {
        var minimum: CGFloat = 0
        var maximum: CGFloat = 32_768

        func clamp(_ value: CGFloat) -> CGFloat { max(minimum, min(maximum, value)) }
    }

    struct Item {
        let basis: CGFloat
        let mainPadding: CGFloat
        let mainLimits: Limits
        let crossLimits: Limits
        let mainMargins: [Margin]
        let crossMargins: [Margin]
        let grow: CGFloat
        let shrink: CGFloat
        let crossSize: CGFloat?
        let alignment: String
        var baseline: CGFloat? = nil

        init(basis: CGFloat, mainPadding: CGFloat, mainLimits: Limits, crossLimits: Limits,
             margins: (main: [Margin], cross: [Margin]), crossSize: CGFloat?, alignment: String, style: [String: String]) {
            self.basis = basis
            self.mainPadding = mainPadding
            self.mainLimits = mainLimits
            self.crossLimits = crossLimits
            mainMargins = margins.main
            crossMargins = margins.cross
            grow = style["flex-grow"].flatMap(ReaderEPUBFlexLayout.factor) ?? 0
            shrink = style["flex-shrink"].flatMap(ReaderEPUBFlexLayout.factor) ?? 1
            self.crossSize = crossSize
            self.alignment = alignment
        }

        var hypothetical: CGFloat { mainLimits.clamp(basis) }
        var mainMargin: CGFloat { mainMargins[0].value + mainMargins[1].value }
        var crossMargin: CGFloat { crossMargins[0].value + crossMargins[1].value }
    }

    let axes: Axes
    let mainGap: CGFloat
    let crossGap: CGFloat
    let mainAlignment: String
    let lineAlignment: String

    func arrange(_ items: [Item], main: CGFloat?, cross: CGFloat?,
                 measureCross: (Int, CGFloat) throws -> CGFloat) throws -> (size: CGSize, frames: [CGRect]) {
        guard !items.isEmpty else { return (CGSize(width: main ?? 0, height: cross ?? 0), []) }
        var lines: [Range<Int>] = []
        var start = 0
        var lineWidth: CGFloat = 0
        for (index, item) in items.enumerated() {
            let hypothetical = item.hypothetical + item.mainMargin
            if let main, axes.wrap, index > start, lineWidth + mainGap + hypothetical > main + 0.0001 {
                lines.append(start..<index)
                start = index
                lineWidth = 0
            }
            lineWidth += hypothetical + (index == start ? 0 : mainGap)
        }
        lines.append(start..<items.count)

        let mainExtent = main ?? max(0, lineWidth)
        var mainSizes = Array(repeating: CGFloat.zero, count: items.count)
        var crossSizes = mainSizes
        var lineSizes: [CGFloat] = []
        var lineBaselines: [CGFloat] = []
        for line in lines {
            try Task.checkCancellation()
            let sizes = Self.flexedSizes(items[line], available: mainExtent - mainGap * CGFloat(line.count - 1))
            var lineSize: CGFloat = 0
            var baseline: CGFloat = 0
            var descent: CGFloat = 0
            for (index, width) in zip(line, sizes) {
                let item = items[index]
                mainSizes[index] = width
                let measured = try item.crossSize ?? measureCross(index, width)
                let bounded = item.crossLimits.clamp(measured)
                crossSizes[index] = bounded
                lineSize = max(lineSize, bounded + item.crossMargin)
                if let distance = item.baseline, item.alignment.hasSuffix("baseline"),
                   !item.crossMargins.contains(where: \.automatic) {
                    baseline = max(baseline, min(bounded, distance) + item.crossMargins[0].value)
                    descent = max(descent, max(0, bounded - distance) + item.crossMargins[1].value)
                }
            }
            lineSizes.append(max(lineSize, baseline + descent))
            lineBaselines.append(baseline)
        }
        let gapExtent = crossGap * CGFloat(lines.count - 1)
        let naturalCross = lineSizes.reduce(gapExtent, +)
        let crossExtent = cross ?? naturalCross
        if !axes.wrap {
            lineSizes[0] = crossExtent
        } else if ["stretch", "normal"].contains(lineAlignment), crossExtent > naturalCross {
            let extra = (crossExtent - naturalCross) / CGFloat(lines.count)
            lineSizes = lineSizes.map { $0 + extra }
        }
        let lineOffsets = Self.spacing(lineAlignment, free: crossExtent - lineSizes.reduce(gapExtent, +),
                                       count: lines.count, reversed: axes.wrapReverse)
        var crossCursor = lineOffsets.start
        var frames = Array(repeating: CGRect.zero, count: items.count)
        for (lineIndex, line) in lines.enumerated() {
            let occupied = line.reduce(mainGap * CGFloat(line.count - 1)) { $0 + mainSizes[$1] + items[$1].mainMargin }
            let mainFree = mainExtent - occupied
            let autoCount = line.reduce(0) { $0 + items[$1].mainMargins.filter(\.automatic).count }
            let autoMargin = autoCount > 0 ? max(0, mainFree) / CGFloat(autoCount) : 0
            let offsets = Self.spacing(mainAlignment, free: mainFree - CGFloat(autoCount) * autoMargin,
                                       count: line.count, reversed: axes.reverse)
            var mainCursor = offsets.start
            for index in line {
                let item = items[index]
                let width = mainSizes[index]
                let available = lineSizes[lineIndex] - item.crossMargin
                let alignment = item.alignment
                let automatic = item.crossMargins.filter(\.automatic).count
                let height = item.crossSize == nil && automatic == 0 && ["normal", "stretch"].contains(alignment)
                    ? item.crossLimits.clamp(available) : crossSizes[index]
                let crossFree = available - height
                let alignmentOffset: CGFloat
                if automatic > 0 {
                    alignmentOffset = item.crossMargins[0].automatic ? max(0, crossFree) / CGFloat(automatic) : 0
                } else if let distance = item.baseline, alignment.hasSuffix("baseline") {
                    alignmentOffset = lineBaselines[lineIndex] - min(height, distance) - item.crossMargins[0].value
                } else {
                    alignmentOffset = Self.spacing(alignment, free: crossFree, count: 1, reversed: axes.wrapReverse).start
                }
                mainCursor += item.mainMargins[0].automatic ? autoMargin : item.mainMargins[0].value
                frames[index] = CGRect(x: mainCursor, y: crossCursor + item.crossMargins[0].value + alignmentOffset,
                                       width: width, height: height)
                mainCursor += width + mainGap + offsets.between
                    + (item.mainMargins[1].automatic ? autoMargin : item.mainMargins[1].value)
            }
            crossCursor += lineSizes[lineIndex] + crossGap + lineOffsets.between
        }
        return (CGSize(width: mainExtent, height: crossExtent), frames)
    }

    private static func flexedSizes(_ line: ArraySlice<Item>, available: CGFloat) -> [CGFloat] {
        let growing = line.reduce(0) { $0 + $1.hypothetical + $1.mainMargin } < available
        let items = Array(line)
        let factors = items.map { growing ? $0.grow : $0.shrink }
        let weights = zip(items, factors).map { growing ? $1 : max(0, $0.basis - $0.mainPadding) * $1 }
        var sizes = items.map(\.basis)
        var active = items.indices.filter { index in
            let item = items[index]
            if factors[index] == 0 || (growing ? item.basis > item.hypothetical : item.basis < item.hypothetical) {
                sizes[index] = item.hypothetical
                return false
            }
            return true
        }
        let initial = items.reduce(available) { $0 - $1.mainMargin } - sizes.reduce(0, +)
        var remaining = initial
        while !active.isEmpty {
            let sum = active.reduce(CGFloat.zero) { $0 + factors[$1] }
            let totalWeight = active.reduce(CGFloat.zero) { $0 + weights[$1] }
            let partial = initial * sum
            let space = sum < 1 && abs(partial) < abs(remaining) ? partial : remaining
            let adjustments = active.map { index in
                let value = items[index].basis + (totalWeight > 0 ? space * weights[index] / totalWeight : 0)
                sizes[index] = items[index].mainLimits.clamp(value)
                return sizes[index] - value
            }
            let violation = adjustments.reduce(0, +)
            if abs(violation) < 0.0001 { break }
            let left = zip(active, adjustments).filter { _, adjustment in
                violation > 0 ? adjustment <= 0 : adjustment >= 0
            }.map(\.0)
            // Each pass freezes at least one item. Use those frozen sizes when redistributing space.
            for index in active { remaining += items[index].basis - sizes[index] }
            for index in left { remaining -= items[index].basis - sizes[index] }
            active = left
        }
        return sizes
    }

    private static func spacing(_ value: String, free: CGFloat, count: Int, reversed: Bool) -> (start: CGFloat, between: CGFloat) {
        let alignment = value.replacingOccurrences(of: "unsafe ", with: "")
        if value.hasPrefix("safe "), free < 0 { return (0, 0) }
        switch alignment.replacingOccurrences(of: "safe ", with: "") {
        case "flex-end": return (free, 0)
        case "start", "self-start": return (reversed ? free : 0, 0)
        case "end", "self-end": return (reversed ? 0 : free, 0)
        case "center": return (free / 2, 0)
        case "space-between" where free > 0 && count > 1: return (0, free / CGFloat(count - 1))
        case "space-around" where free > 0: return (free / CGFloat(count * 2), free / CGFloat(count))
        case "space-evenly" where free > 0: return (free / CGFloat(count + 1), free / CGFloat(count + 1))
        default: return (0, 0)
        }
    }
}
