import Foundation

/// Track sizing and item placement in the grid's logical inline and block axes.
struct ReaderEPUBGridLayout {
    static let shorthands: Set<String> = ["grid-column", "grid-row", "grid-area", "grid-template", "place-items", "place-self", "place-content"]
    static let properties = shorthands.union([
        "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end",
        "grid-template-columns", "grid-template-rows", "grid-template-areas",
        "grid-auto-columns", "grid-auto-rows", "grid-auto-flow", "justify-items", "justify-self"
    ])
    private static let trackLimit = 256

    static func abbreviation(_ property: String, value: String, pending: Bool) -> [String: String] {
        let keys: [String]
        switch property {
        case "grid-area": keys = ["grid-row-start", "grid-column-start", "grid-row-end", "grid-column-end"]
        case "grid-template": keys = ["grid-template-rows", "grid-template-columns", "grid-template-areas"]
        case "grid-row", "grid-column": keys = [property + "-start", property + "-end"]
        default:
            let suffix = String(property.dropFirst("place-".count))
            keys = ["align-" + suffix, "justify-" + suffix]
        }
        if pending || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        if property == "grid-template" {
            if value == "none" { return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) }) }
            let sides = ReaderEPUBCSS.components(value[...], separatedBy: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard (1...2).contains(sides.count), sides.allSatisfy({ !$0.isEmpty }) else { return [:] }
            let words = ReaderEPUBCSS.words(in: sides[0][...])
            let columns = sides.count == 2 ? sides[1] : "none"
            func quoted(_ word: Substring) -> Bool { word.first == "\"" || word.first == "'" }
            guard words.contains(where: quoted) else {
                return sides.count == 2 ? [keys[0]: sides[0], keys[1]: columns, keys[2]: "none"] : [:]
            }
            var tracks: [Substring] = []
            var areas: [Substring] = []
            var needsTrack = false
            var inLineNames = false
            for word in words {
                if inLineNames || word.hasPrefix("[") {
                    if needsTrack { tracks.append("auto"); needsTrack = false }
                    inLineNames = !word.hasSuffix("]")
                    tracks.append(word)
                } else if quoted(word) {
                    if needsTrack { tracks.append("auto") }
                    areas.append(word)
                    needsTrack = true
                } else if needsTrack {
                    tracks.append(word)
                    needsTrack = false
                } else { return [:] }
            }
            if needsTrack { tracks.append("auto") }
            guard !inLineNames else { return [:] }
            return [keys[0]: tracks.joined(separator: " "), keys[1]: columns, keys[2]: areas.joined(separator: " ")]
        }
        if property.hasPrefix("place-") {
            var components = ReaderEPUBCSS.words(in: value[...]).map(String.init)
            if components.count >= 2, ["safe", "unsafe", "first", "last"].contains(components[0]) {
                components.replaceSubrange(0...1, with: [components[0] + " " + components[1]])
            }
            if components.count == 3, ["safe", "unsafe", "first", "last"].contains(components[1]) {
                components.replaceSubrange(1...2, with: [components[1] + " " + components[2]])
            }
            guard (1...2).contains(components.count) else { return [:] }
            let single = property == "place-content" && components[0].hasSuffix("baseline") ? "start" : components[0]
            return [keys[0]: components[0], keys[1]: components.count == 2 ? components[1] : single]
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard (1...keys.count).contains(components.count), components.allSatisfy({ !$0.isEmpty }) else { return [:] }
        var result = components
        while result.count < keys.count {
            let corresponding = result.count >= 2 ? result.count - 2 : 0
            let candidate = result[corresponding]
            let kind = Line(candidate)
            if case .named = kind { result.append(candidate) } else { result.append("auto") }
        }
        return Dictionary(uniqueKeysWithValues: zip(keys, result))
    }

    enum Breadth {
        case fixed(CGFloat), flex(CGFloat), minContent, maxContent, auto
    }

    struct Track {
        var minimum: Breadth = .auto
        var maximum: Breadth = .auto
        var fitContentLimit: CGFloat?

        private static func breadth(_ token: String, length: (String) -> CGFloat?) -> Breadth? {
            switch token.lowercased() {
            case "auto": return .auto
            case "min-content": return .minContent
            case "max-content": return .maxContent
            default:
                if token.lowercased().hasSuffix("fr"), let value = Double(token.dropLast(2)), value.isFinite, value >= 0 {
                    return .flex(min(100_000, value))
                }
                if let value = length(token), value.isFinite, value >= 0 { return .fixed(min(32_768, value)) }
                return token.contains("%") ? .auto : nil
            }
        }

        init() {}

        init?(_ token: String, length: (String) -> CGFloat?) {
            if token.lowercased().hasPrefix("minmax("), token.hasSuffix(")") {
                let args = ReaderEPUBCSS.components(token.dropFirst(7).dropLast(), separatedBy: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard args.count == 2, let min = Self.breadth(args[0], length: length),
                      let max = Self.breadth(args[1], length: length) else { return nil }
                if case .flex = min { return nil }
                minimum = min
                maximum = max
            } else if token.lowercased().hasPrefix("fit-content("), token.hasSuffix(")") {
                guard let value = length(String(token.dropFirst(12).dropLast())), value.isFinite, value >= 0 else { return nil }
                fitContentLimit = min(32_768, value)
                maximum = .maxContent
            } else if let value = Self.breadth(token, length: length) {
                maximum = value
                if case .flex = value { minimum = .auto } else { minimum = value }
            } else { return nil }
        }
    }

    struct TrackList {
        var tracks: [Track] = []
        var lines: [String: [Int]] = [:]

        init(_ value: String?, length: (String) -> CGFloat?) {
            guard let value, value.lowercased() != "none" else { return }
            guard append(value[...], length: length, allowsRepeat: true) else {
                tracks = []
                lines = [:]
                return
            }
        }

        private mutating func append(_ source: Substring, length: (String) -> CGFloat?, allowsRepeat: Bool) -> Bool {
            var inNames = false
            for word in ReaderEPUBCSS.words(in: source) {
                if inNames || word.hasPrefix("[") {
                    let token = (inNames ? word : word.dropFirst())
                    let last = token.hasSuffix("]")
                    let name = String(last ? token.dropLast() : token)
                    if !name.isEmpty, lines[name]?.last != tracks.count { lines[name, default: []].append(tracks.count) }
                    inNames = !last
                } else if allowsRepeat, word.lowercased().hasPrefix("repeat("), word.hasSuffix(")") {
                    let args = ReaderEPUBCSS.components(word.dropFirst(7).dropLast(), separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    guard args.count == 2, let count = Int(args[0]), (1...ReaderEPUBGridLayout.trackLimit).contains(count) else { return false }
                    for _ in 0..<count {
                        guard append(args[1][...], length: length, allowsRepeat: false) else { return false }
                    }
                } else {
                    guard tracks.count < ReaderEPUBGridLayout.trackLimit, let track = Track(String(word), length: length) else { return false }
                    tracks.append(track)
                }
            }
            return !inNames
        }
    }

    enum Line {
        case auto, index(Int), named(String, Int), span(Int)

        init(_ value: String?) {
            let words = (value ?? "").split(whereSeparator: \.isWhitespace)
            if words.first == "span" {
                let count = words.dropFirst().compactMap { Int($0) }.first ?? 1
                self = .span(max(1, min(count, ReaderEPUBGridLayout.trackLimit)))
            } else if let number = words.first.flatMap({ Int($0) }), words.count == 1, number != 0 {
                self = .index(max(-ReaderEPUBGridLayout.trackLimit, min(number, ReaderEPUBGridLayout.trackLimit)))
            } else if let name = words.first(where: { Int($0) == nil }), name != "auto",
                      !["inherit", "initial", "unset", "revert", "revert-layer"].contains(name) {
                let index = words.compactMap { Int($0) }.first ?? 1
                self = .named(String(name), index)
            } else { self = .auto }
        }

        func resolve(in names: [String: [Int]], explicit: Int, start: Bool) -> Int? {
            switch self {
            case .index(let number): return number > 0 ? number - 1 : explicit + 1 + number
            case .named(let name, let index):
                let edge = name + (start ? "-start" : "-end")
                let matches = names[edge] ?? names[name] ?? []
                guard index != 0 else { return nil }
                let offset = index > 0 ? index - 1 : matches.count + index
                return matches.indices.contains(offset) ? matches[offset] : nil
            default: return nil
            }
        }

        var count: Int? {
            if case .span(let count) = self { return count }
            return nil
        }
    }

    struct AxisPlacement {
        var start: Int?
        var count = 1

        init(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]]) {
            let a = first.resolve(in: names, explicit: explicit, start: true)
            let b = last.resolve(in: names, explicit: explicit, start: false)
            if let a, let b {
                start = min(a, b)
                count = max(1, abs(b - a))
            } else if let a {
                start = a
                count = last.count ?? 1
            } else if let b {
                count = first.count ?? 1
                start = b - count
            } else { count = first.count ?? last.count ?? 1 }
        }
    }

    struct Item {
        var columns: AxisPlacement
        var rows: AxisPlacement
    }

    struct Area {
        var columns: Range<Int>
        var rows: Range<Int>

        var transpose: Area { Area(columns: rows, rows: columns) }
    }

    struct Template {
        let columns: Int
        let rows: Int
        let areas: [String: Area]

        init(_ value: String?) {
            let labels = ReaderEPUBCSS.words(in: (value ?? "")[...]).map { word -> [String] in
                guard let quote = word.first, (quote == "\"" || quote == "'"), word.last == quote else { return [] }
                return word.dropFirst().dropLast().split(whereSeparator: \.isWhitespace).map(String.init)
            }
            let count = labels.first?.count ?? 0
            guard count > 0, count <= trackLimit, labels.count <= trackLimit,
                  labels.allSatisfy({ $0.count == count }) else {
                columns = 0
                rows = 0
                areas = [:]
                return
            }
            var byName: [String: Area] = [:]
            var totals: [String: Int] = [:]
            for (row, names) in labels.enumerated() {
                for (column, name) in names.enumerated() where !name.allSatisfy({ $0 == "." }) {
                    let old = byName[name]
                    byName[name] = Area(columns: min(column, old?.columns.lowerBound ?? column)..<max(column + 1, old?.columns.upperBound ?? 0),
                                        rows: min(row, old?.rows.lowerBound ?? row)..<max(row + 1, old?.rows.upperBound ?? 0))
                    totals[name, default: 0] += 1
                }
            }
            let valid = byName.allSatisfy { totals[$0.key] == $0.value.columns.count * $0.value.rows.count }
            columns = valid ? count : 0
            rows = valid ? labels.count : 0
            areas = valid ? byName : [:]
        }

        func addingLines(to lines: [String: [Int]], inColumns: Bool) -> [String: [Int]] {
            var result = lines
            for (name, area) in areas {
                let range = inColumns ? area.columns : area.rows
                for (edge, index) in [("-start", range.lowerBound), ("-end", range.upperBound)] {
                    result[name + edge] = Set(result[name + edge, default: []] + [index]).sorted()
                }
            }
            return result
        }
    }

    struct Placement {
        var areas: [Area]
        var columns: Range<Int>
        var rows: Range<Int>
    }

    static func place(_ items: [Item], columns: Int, rows: Int, flow: String?) throws -> Placement? {
        let keywords = (flow ?? "").split(whereSeparator: \.isWhitespace)
        let byColumn = keywords.contains("column")
        let dense = keywords.contains("dense")
        let pairs = byColumn ? items.map { Item(columns: $0.rows, rows: $0.columns) } : items
        let explicitColumns = byColumn ? rows : columns
        let explicitRows = byColumn ? columns : rows
        let firstColumn = min(0, pairs.compactMap(\.columns.start).min() ?? 0)
        let firstRow = min(0, pairs.compactMap(\.rows.start).min() ?? 0)
        var endColumn = max(explicitColumns, firstColumn + (pairs.map(\.columns.count).max() ?? 0))
        let lastColumn = firstColumn + trackLimit
        let lastRow = firstRow + trackLimit
        for item in pairs {
            if let column = item.columns.start { endColumn = max(endColumn, column + item.columns.count) }
        }
        guard endColumn <= lastColumn, explicitRows <= lastRow else { return nil }
        var endRow = max(firstRow, explicitRows)
        var occupied = [Bool](repeating: false, count: trackLimit * trackLimit)
        var result = [Area?](repeating: nil, count: pairs.count)

        func fits(column: Int, row: Int, columns: Int, rows: Int) -> Bool {
            guard column + columns <= lastColumn, row + rows <= lastRow else { return false }
            return (row..<row + rows).allSatisfy { r in
                let offset = (r - firstRow) * trackLimit - firstColumn
                return (column..<column + columns).allSatisfy { !occupied[offset + $0] }
            }
        }

        func put(_ index: Int, column: Int, row: Int) {
            let item = pairs[index]
            let area = Area(columns: column..<column + item.columns.count, rows: row..<row + item.rows.count)
            for r in area.rows {
                let offset = (r - firstRow) * trackLimit - firstColumn
                for c in area.columns { occupied[offset + c] = true }
            }
            result[index] = area
            endRow = max(endRow, area.rows.upperBound)
        }

        for (index, item) in pairs.enumerated() {
            guard let column = item.columns.start, let row = item.rows.start else { continue }
            guard row + item.rows.count <= lastRow else { return nil }
            put(index, column: column, row: row)
        }
        var rowCursors: [Int: Int] = [:]
        for (index, item) in pairs.enumerated() where result[index] == nil {
            try Task.checkCancellation()
            guard let row = item.rows.start else { continue }
            guard row + item.rows.count <= lastRow else { return nil }
            var column = dense ? firstColumn : rowCursors[row, default: firstColumn]
            while column + item.columns.count <= lastColumn,
                  !fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { column += 1 }
            endColumn = max(endColumn, column + item.columns.count)
            guard endColumn <= lastColumn else { return nil }
            put(index, column: column, row: row)
            rowCursors[row] = column + item.columns.count
        }
        var cursor = (column: firstColumn, row: firstRow)
        for (index, item) in pairs.enumerated() where result[index] == nil {
            try Task.checkCancellation()
            var (column, row) = dense ? (firstColumn, firstRow) : cursor
            if let fixedColumn = item.columns.start {
                if fixedColumn < column { row += 1 }
                column = fixedColumn
                while row + item.rows.count <= lastRow,
                      !fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { row += 1 }
            } else {
                while row + item.rows.count <= lastRow {
                    if column + item.columns.count > endColumn { row += 1; column = firstColumn }
                    else if fits(column: column, row: row, columns: item.columns.count, rows: item.rows.count) { break }
                    else { column += 1 }
                }
            }
            guard row + item.rows.count <= lastRow else { return nil }
            put(index, column: column, row: row)
            cursor = (column, row)
        }
        let placed = result.compactMap { $0 }
        return byColumn ? Placement(areas: placed.map(\.transpose), columns: firstRow..<endRow, rows: firstColumn..<endColumn)
            : Placement(areas: placed, columns: firstColumn..<endColumn, rows: firstRow..<endRow)
    }

    struct Contribution {
        var span: Range<Int>
        var minimum: CGFloat
        var preferred: CGFloat
    }

    struct Axis {
        var offsets: [CGFloat]
        var sizes: [CGFloat]
        var start: Int
        var extent: CGFloat

        func bounds(_ range: Range<Int>) -> (origin: CGFloat, size: CGFloat) {
            let first = range.lowerBound - start
            let last = range.upperBound - start - 1
            return (offsets[first], offsets[last] + sizes[last] - offsets[first])
        }
    }

    static func size(_ range: Range<Int>, explicit: [Track], explicitCount: Int, automatic: [Track], gap: CGFloat,
                     available: CGFloat?, alignment: String?, contributions: [Contribution]) -> Axis {
        let trackGap = gap * CGFloat(max(0, range.count - 1))
        let tracks = range.map { index -> Track in
            if explicit.indices.contains(index) { return explicit[index] }
            if (0..<explicitCount).contains(index) || automatic.isEmpty { return Track() }
            let position = index < 0 ? (index % automatic.count + automatic.count) % automatic.count : (index - explicitCount) % automatic.count
            return automatic[position]
        }
        let sorted = contributions.sorted { $0.span.count < $1.span.count }
        var bases = tracks.map { track -> CGFloat in
            if case .fixed(let value) = track.minimum { return value }
            return 0
        }

        func grow(_ values: inout [CGFloat], for item: Contribution, preferred: Bool) {
            let indices = item.span.map { $0 - range.lowerBound }
            let requested = indices.reduce(0.0) { amount, index in
                switch preferred ? tracks[index].maximum : tracks[index].minimum {
                case .maxContent: return max(amount, item.preferred)
                case .minContent: return max(amount, item.minimum)
                case .auto: return max(amount, preferred ? item.preferred : item.minimum)
                case .flex: return max(amount, available == nil ? item.preferred : 0)
                case .fixed: return amount
                }
            }
            var candidates = indices.filter { index in
                switch preferred ? tracks[index].maximum : tracks[index].minimum {
                case .fixed: return false
                case .flex: return available == nil
                default: return true
                }
            }
            let gaps = gap * CGFloat(max(0, indices.count - 1))
            var missing = requested - gaps - indices.reduce(0) { $0 + values[$1] }
            while missing > 0.001, !candidates.isEmpty {
                let share = missing / CGFloat(candidates.count)
                var open: [Int] = []
                for index in candidates {
                    let limit: CGFloat
                    if case .fixed(let max) = tracks[index].maximum { limit = max }
                    else if preferred, let cap = tracks[index].fitContentLimit { limit = cap }
                    else { limit = .infinity }
                    let increase = min(share, max(0, limit - values[index]))
                    values[index] += increase
                    missing -= increase
                    if values[index] < limit { open.append(index) }
                }
                candidates = open
            }
        }

        for item in sorted { grow(&bases, for: item, preferred: false) }
        var preferred = bases
        for index in tracks.indices {
            if case .fixed(let limit) = tracks[index].maximum { preferred[index] = max(preferred[index], limit) }
        }
        for item in sorted { grow(&preferred, for: item, preferred: true) }
        var sizes = bases
        if let available {
            var extra = max(0, available - trackGap - sizes.reduce(0, +))
            var grows = sizes.indices.filter { preferred[$0] > sizes[$0] }
            while extra > 0.001, !grows.isEmpty {
                let share = extra / CGFloat(grows.count)
                for index in grows {
                    let addition = min(share, preferred[index] - sizes[index])
                    sizes[index] += addition
                    extra -= addition
                }
                grows.removeAll { preferred[$0] <= sizes[$0] }
            }
            let weights = tracks.map { track -> CGFloat in
                if case .flex(let weight) = track.maximum { return weight }
                return 0
            }
            var flexible = Set(weights.indices.filter { weights[$0] > 0 })
            var leftover = extra + flexible.reduce(0) { $0 + sizes[$1] }
            while !flexible.isEmpty {
                let fraction = leftover / max(1, flexible.reduce(0) { $0 + weights[$1] })
                let frozen = flexible.filter { sizes[$0] > weights[$0] * fraction }
                if frozen.isEmpty {
                    for index in flexible { sizes[index] = weights[index] * fraction }
                    break
                }
                for index in frozen { leftover -= sizes[index] }
                flexible.subtract(frozen)
            }
        } else {
            sizes = preferred
            var fraction: CGFloat = 0
            for index in tracks.indices {
                if case .flex(let weight) = tracks[index].maximum, weight > 0 {
                    fraction = max(fraction, sizes[index] / weight)
                }
            }
            for index in tracks.indices {
                if case .flex(let weight) = tracks[index].maximum { sizes[index] = max(sizes[index], fraction * weight) }
            }
        }
        let size = sizes.reduce(0, +) + trackGap
        let free = max(0, (available ?? size) - size)
        var origin: CGFloat = 0
        var gutter = gap
        switch alignment ?? "normal" {
        case "normal", "stretch":
            let stretch = tracks.indices.filter { if case .auto = tracks[$0].maximum { return true }; return false }
            if !stretch.isEmpty {
                for index in stretch { sizes[index] += free / CGFloat(stretch.count) }
            }
        case "end", "flex-end": origin = free
        case "center": origin = free / 2
        case "space-between": if sizes.count > 1 { gutter += free / CGFloat(sizes.count - 1) }
        case "space-around":
            if !sizes.isEmpty { origin = free / CGFloat(sizes.count) / 2; gutter += origin * 2 }
        case "space-evenly":
            origin = free / CGFloat(sizes.count + 1)
            gutter += origin
        default: break
        }
        var offsets: [CGFloat] = []
        for value in sizes {
            offsets.append(origin)
            origin += value + gutter
        }
        return Axis(offsets: offsets, sizes: sizes, start: range.lowerBound, extent: available ?? size)
    }
}
