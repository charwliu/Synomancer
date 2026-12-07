import Foundation

/// Track sizing and item placement in the grid's logical inline and block axes.
struct ReaderEPUBGridLayout {
    static let shorthands: Set<String> = ["grid", "grid-column", "grid-row", "grid-area", "grid-template", "place-items", "place-self", "place-content"]
    static let properties = shorthands.union([
        "grid-column-start", "grid-column-end", "grid-row-start", "grid-row-end",
        "grid-template-columns", "grid-template-rows", "grid-template-areas",
        "grid-auto-columns", "grid-auto-rows", "grid-auto-flow", "justify-items", "justify-self"
    ])
    private static let trackLimit = 256

    enum Display {
        case block, inline

        init?(_ css: String?) {
            switch css?.lowercased() {
            case "grid": self = .block
            case "inline-grid": self = .inline
            case let value?:
                let parts = ReaderEPUBCSS.words(in: value[...])
                guard parts.count == 2, parts.contains("grid") else { return nil }
                if parts.contains("block") { self = .block }
                else if parts.contains("inline") { self = .inline }
                else { return nil }
            case nil: return nil
            }
        }
    }

    static func abbreviation(_ property: String, value: String, pending: Bool) -> [String: String] {
        let keys: [String]
        switch property {
        case "grid": keys = ["grid-template-rows", "grid-template-columns", "grid-template-areas",
                             "grid-auto-rows", "grid-auto-columns", "grid-auto-flow"]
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
        if property == "grid" {
            let initial = ["grid-template-rows": "none", "grid-template-columns": "none", "grid-template-areas": "none",
                           "grid-auto-rows": "auto", "grid-auto-columns": "auto", "grid-auto-flow": "row"]
            let sides = ReaderEPUBCSS.components(value[...], separatedBy: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if sides.count == 2, sides.allSatisfy({ !$0.isEmpty }) {
                let words = sides.map { ReaderEPUBCSS.words(in: $0[...]) }
                let markers = words.indices.filter { words[$0].contains { $0.lowercased() == "auto-flow" } }
                if let implicit = markers.first {
                    guard markers.count == 1 else { return [:] }
                    let terms = words[implicit]
                    let prefix = terms.prefix { ["auto-flow", "dense"].contains($0.lowercased()) }.map { $0.lowercased() }
                    let sizes = terms.dropFirst(prefix.count)
                    guard Set(prefix).count == prefix.count, prefix.contains("auto-flow"),
                          !sizes.contains(where: { ["auto-flow", "dense"].contains($0.lowercased()) }) else { return [:] }
                    var values = initial
                    let byRow = implicit == 0
                    let direction = byRow ? "row" : "column"
                    values[byRow ? "grid-template-columns" : "grid-template-rows"] = sides[1 - implicit]
                    values[byRow ? "grid-auto-rows" : "grid-auto-columns"] = sizes.isEmpty ? "auto" : sizes.joined(separator: " ")
                    values["grid-auto-flow"] = prefix.contains("dense") ? direction + " dense" : direction
                    return values
                }
            }
            let template = abbreviation("grid-template", value: value, pending: false)
            return template.isEmpty ? [:] : initial.merging(template) { _, declared in declared }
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
            if case .named(_, nil) = kind { result.append(candidate) } else { result.append("auto") }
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

        static let collapsed = Track(minimum: .fixed(0), maximum: .fixed(0))

        private init(minimum: Breadth, maximum: Breadth) {
            self.minimum = minimum
            self.maximum = maximum
        }

        var definiteBreadth: CGFloat? {
            switch (minimum, maximum) {
            case let (.fixed(min), .fixed(max)): return Swift.max(min, max)
            case let (.fixed(value), _), let (_, .fixed(value)): return value
            default: return nil
            }
        }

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
        private struct Pattern {
            var tracks: [Track] = []
            var lines: [String: [Int]] = [:]

            mutating func nameLine(_ name: String, at line: Int) {
                if lines[name]?.last != line { lines[name, default: []].append(line) }
            }

            mutating func append(_ other: Pattern) {
                for (name, positions) in other.lines {
                    for index in positions { nameLine(name, at: tracks.count + index) }
                }
                tracks += other.tracks
            }

            var countingBreadth: CGFloat? {
                var sum: CGFloat = 0
                for track in tracks {
                    guard let size = track.definiteBreadth else { return nil }
                    sum += max(1, size)
                }
                return sum
            }
        }

        private enum Repetition {
            case count(Int), fill, fit
        }

        private struct Part {
            var pattern: Pattern
            var repetition: Repetition = .count(1)
        }

        var tracks: [Track] = []
        var lines: [String: [Int]] = [:]
        var autoFit: Range<Int>?

        init(_ value: String?, available: CGFloat? = nil, gap: CGFloat = 0, permitsRepeat: Bool = true,
             length: (String) -> CGFloat?) {
            guard let value, value.lowercased() != "none",
                  let parts = Self.parse(value[...], length: length, permitsRepeat: permitsRepeat) else { return }
            var fixedCount = 0
            var fixedBreadth: CGFloat? = 0
            var automatic: Pattern?
            for part in parts {
                switch part.repetition {
                case .count(let count):
                    fixedCount += part.pattern.tracks.count * count
                    guard fixedCount <= trackLimit else { return }
                    if let sum = fixedBreadth, let width = part.pattern.countingBreadth {
                        fixedBreadth = sum + width * CGFloat(count)
                    } else { fixedBreadth = nil }
                case .fill, .fit:
                    guard automatic == nil else { return }
                    automatic = part.pattern
                }
            }
            var repetitions = 1
            if let automatic {
                let limit = (trackLimit - fixedCount) / automatic.tracks.count
                guard limit > 0 else { return }
                if let available, let fixedBreadth, let width = automatic.countingBreadth {
                    let remaining = available + gap - fixedBreadth - CGFloat(fixedCount) * gap
                    let increment = width + CGFloat(automatic.tracks.count) * gap
                    repetitions = Int(min(CGFloat(limit), max(1, floor((remaining + 0.000001) / increment))))
                }
            }
            var combined = Pattern()
            for part in parts {
                let count: Int
                switch part.repetition {
                case .count(let authored): count = authored
                case .fill: count = repetitions
                case .fit:
                    count = repetitions
                    let start = combined.tracks.count
                    autoFit = start..<start + part.pattern.tracks.count * count
                }
                for _ in 0..<count { combined.append(part.pattern) }
            }
            tracks = combined.tracks
            lines = combined.lines
        }

        private static func parse(_ source: Substring, length: (String) -> CGFloat?, permitsRepeat: Bool) -> [Part]? {
            var pattern = Pattern()
            var parts: [Part] = []
            var inNames = false
            for word in ReaderEPUBCSS.words(in: spacedLineNames(source)[...]) {
                if word == "[" {
                    guard !inNames else { return nil }
                    inNames = true
                } else if word == "]" {
                    guard inNames else { return nil }
                    inNames = false
                } else if inNames {
                    pattern.nameLine(String(word), at: pattern.tracks.count)
                } else if permitsRepeat, word.lowercased().hasPrefix("repeat("), word.hasSuffix(")") {
                    let args = ReaderEPUBCSS.components(word.dropFirst(7).dropLast(), separatedBy: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    guard args.count == 2, let contents = parse(args[1][...], length: length, permitsRepeat: false)?.first?.pattern,
                          !contents.tracks.isEmpty else { return nil }
                    let repetition: Repetition
                    switch args[0].lowercased() {
                    case "auto-fill": repetition = .fill
                    case "auto-fit": repetition = .fit
                    default:
                        guard let count = Int(args[0]), (1...trackLimit).contains(count) else { return nil }
                        repetition = .count(count)
                    }
                    parts.append(Part(pattern: pattern))
                    parts.append(Part(pattern: contents, repetition: repetition))
                    pattern = Pattern()
                } else {
                    guard pattern.tracks.count < trackLimit, let track = Track(String(word), length: length) else { return nil }
                    pattern.tracks.append(track)
                }
            }
            guard !inNames else { return nil }
            parts.append(Part(pattern: pattern))
            return parts
        }

        private static func spacedLineNames(_ source: Substring) -> String {
            var result = ""
            var parentheses = 0
            var escaped = false
            for character in source {
                if escaped {
                    result.append(character)
                    escaped = false
                    continue
                }
                switch character {
                case "\\": escaped = true
                case "(": parentheses += 1
                case ")": parentheses = max(0, parentheses - 1)
                case "[", "]":
                    if parentheses == 0 {
                        result += " \(character) "
                        continue
                    }
                default: break
                }
                result.append(character)
            }
            return result
        }
    }

    enum Line {
        case auto, index(Int), named(String, Int?), span(Int, String?)

        init(_ value: String?) {
            let words = (value ?? "").split(whereSeparator: \.isWhitespace)
            let values = words.filter { $0.lowercased() != "span" }
            let spans = words.count != values.count
            let numbers = values.compactMap { Int($0) }
            let names = values.filter { Int($0) == nil }
            guard !values.isEmpty, words.count - values.count <= 1, numbers.count <= 1, names.count <= 1,
                  names.first.map({ !["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased()) }) != false,
                  numbers.first != 0 else { self = .auto; return }
            // The outer explicit line can be one greater than the maximum track count.
            let limit = 2 * ReaderEPUBGridLayout.trackLimit + 1
            let number = numbers.first.map { max(-limit, min(limit, $0)) }
            let name = names.first.map(String.init)
            if spans, number.map({ $0 > 0 }) != false {
                self = .span(number ?? 1, name)
            } else if !spans, let name {
                self = .named(name, number)
            } else if !spans, let number {
                self = .index(number)
            } else { self = .auto }
        }

        func resolve(in names: [String: [Int]], explicit: Int, start: Bool) -> Int? {
            switch self {
            case .index(let number): return number > 0 ? number - 1 : explicit + 1 + number
            case .named(let name, let ordinal):
                if ordinal == nil, let edge = names[name + (start ? "-start" : "-end")]?.first { return edge }
                let matches = names[name] ?? []
                let index = ordinal ?? 1
                if index > 0 {
                    return index <= matches.count ? matches[index - 1] : explicit + index - matches.count
                }
                return -index <= matches.count ? matches[matches.count + index] : index + matches.count
            default: return nil
            }
        }

        func spannedLine(from anchor: Int, towardStart: Bool, in names: [String: [Int]], explicit: Int) -> Int? {
            guard case .span(let count, let name) = self else { return nil }
            guard let name else { return anchor + (towardStart ? -count : count) }
            let candidates = names[name] ?? []
            if towardStart {
                let matches = candidates.prefix { $0 < anchor }
                if count <= matches.count { return matches[matches.count - count] }
                return min(anchor, 0) - (count - matches.count)
            }
            let matches = candidates.drop { $0 <= anchor }
            if count <= matches.count { return matches[matches.startIndex + count - 1] }
            return max(anchor, explicit) + (count - matches.count)
        }

        var autoSpan: Int? {
            if case .span(let count, let name) = self { return name == nil ? count : 1 }
            return nil
        }
    }

    struct AxisPlacement {
        var start: Int?
        var count = 1

        init(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]]) {
            let lines = Self.lines(first, last, explicit: explicit, names: names)
            if let a = lines.start, let b = lines.end {
                start = a
                count = b - a
            } else if let a = lines.start {
                start = a
            } else if let b = lines.end {
                start = b - 1
            } else { count = first.autoSpan ?? last.autoSpan ?? 1 }
        }

        static func lines(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]]) -> (start: Int?, end: Int?) {
            let a = first.resolve(in: names, explicit: explicit, start: true)
            let b = last.resolve(in: names, explicit: explicit, start: false)
            if let a, let b {
                // Equal explicit boundaries still cover the adjacent track, as in existing book layouts.
                return (min(a, b), a == b ? a + 1 : max(a, b))
            }
            if let a { return (a, last.spannedLine(from: a, towardStart: false, in: names, explicit: explicit)) }
            if let b { return (first.spannedLine(from: b, towardStart: true, in: names, explicit: explicit), b) }
            return (nil, nil)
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

        func positionedBounds(_ first: Line, _ last: Line, explicit: Int, names: [String: [Int]],
                              paddingEdges: ClosedRange<CGFloat>) -> (origin: CGFloat, size: CGFloat) {
            let lines = AxisPlacement.lines(first, last, explicit: explicit, names: names)
            func edge(_ line: Int?, leading: Bool) -> CGFloat? {
                guard let line else { return nil }
                let index = line - start
                guard (0...sizes.count).contains(index) else { return nil }
                // Across a gutter, the start edge belongs to the following track and the end edge to the previous track.
                if index == 0 { return offsets.first ?? 0 }
                if leading, index < offsets.count { return offsets[index] }
                return offsets[index - 1] + sizes[index - 1]
            }
            let a = edge(lines.start, leading: true) ?? paddingEdges.lowerBound
            let b = edge(lines.end, leading: false) ?? paddingEdges.upperBound
            return (a, max(0, b - a))
        }
    }

    static func size(_ range: Range<Int>, explicit: [Track], explicitCount: Int, automatic: [Track], gap: CGFloat,
                     available: CGFloat?, alignment: String?, contributions: [Contribution],
                     autoFit: Range<Int>? = nil, minimumContent: Bool = false) -> Axis {
        // Auto-fit preserves every explicit line. Only the sizes and adjoining gutters collapse.
        var unused = Set(autoFit ?? 0..<0)
        if let autoFit {
            for item in contributions where item.span.overlaps(autoFit) {
                unused.subtract(item.span.clamped(to: autoFit))
            }
        }
        let collapsed = range.map { unused.contains($0) }
        let activeCount = collapsed.count { !$0 }
        let trackGap = gap * CGFloat(max(0, activeCount - 1))
        let tracks = range.map { index -> Track in
            if unused.contains(index) { return .collapsed }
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
            let gaps = gap * CGFloat(max(0, indices.count { !collapsed[$0] } - 1))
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
        if !minimumContent {
            for index in tracks.indices {
                if case .fixed(let limit) = tracks[index].maximum { preferred[index] = max(preferred[index], limit) }
            }
            for item in sorted { grow(&preferred, for: item, preferred: true) }
        }
        var sizes = bases
        if !minimumContent, let available {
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
        } else if !minimumContent {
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
        let free = activeCount > 0 ? max(0, (available ?? size) - size) : 0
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
        case "space-between":
            if activeCount > 1 { gutter += free / CGFloat(activeCount - 1) }
        case "space-around":
            if activeCount > 0 {
                origin = free / CGFloat(activeCount) / 2
                gutter += origin * 2
            }
        case "space-evenly":
            origin = free / CGFloat(activeCount + 1)
            gutter += origin
        default: break
        }
        var offsets: [CGFloat] = []
        var seenTrack = false
        for index in sizes.indices {
            if !collapsed[index] {
                if seenTrack { origin += gutter }
                seenTrack = true
            }
            offsets.append(origin)
            origin += sizes[index]
        }
        return Axis(offsets: offsets, sizes: sizes, start: range.lowerBound, extent: available ?? size)
    }
}
