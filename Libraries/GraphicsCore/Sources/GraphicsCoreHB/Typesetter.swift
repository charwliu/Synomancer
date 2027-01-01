import CTextBoundary
import GraphicsCore

public enum HBAlignment: Sendable {
    case start, center, end, justified, natural
}

extension HBFonts {
    /// Shape an already delimited SVG row, retaining both edge spaces and source indices.
    @_spi(SVGLayout)
    public func shapeLine(_ input: GraphicsCore.TextRange, defaultStyle: HBTextStyle, spans: [HBSpan],
                          justifiedTo width: Double? = nil) throws -> HBLine {
        let styled = try StyledInput(input, base: defaultStyle, overrides: spans)
        func shape(_ expansion: [Int: Double]) throws -> ComposedLine {
            guard let row = try compose(input, styled: styled, paragraph: HBParagraphStyle(), expansion: expansion)
            else { throw FontError.invalidRun }
            return row
        }
        var row = try shape([:])
        if let width, width.isFinite, width > row.advance, let mapping = row.blob.mapping {
            let spaces = try mapping.clusters.filter { try $0.source.substring() == " " }
            if !spaces.isEmpty {
                let extra = (width - row.advance) / Double(spaces.count)
                row = try shape(Dictionary(uniqueKeysWithValues: spaces.map { ($0.source.bounds.lowerBound, extra) }))
            }
        }
        guard let mapping = row.blob.mapping else { throw FontError.invalidRun }
        let vertical = defaultStyle.font.orientation != .horizontal
        var ascent = 0.0, descent = 0.0
        for fragment in row.fragments {
            let box = fragment.bounds
            let start = vertical ? box.origin.x : box.origin.y
            ascent = max(ascent, -start)
            descent = max(descent, start + (vertical ? box.size.width : box.size.height))
        }
        return HBLine(supplements: [], fragments: row.fragments, blob: row.blob, mapping: mapping,
                      origin: Point2D(x: 0, y: 0), blockRange: 0..<(ascent + descent),
                      advance: row.advance, ascent: ascent, descent: descent, leading: 0,
                      consumed: input, vertical: vertical)
    }

    /// Typeset a uniform style. The extent is width for rows and height for columns.
    /// Start/end refer to the low/high coordinate of the inline axis.
    public func layout(_ input: TextRange, request: FontRequest, extent: Double,
                       direction: HBDirection = .natural, alignment: HBAlignment = .start,
                       lineSpacing: Double = 0) throws -> [HBLine] {
        var paragraph = HBParagraphStyle()
        paragraph.direction = direction
        paragraph.alignment = alignment
        paragraph.lineSpacing = lineSpacing
        paragraph.spacingAfter = lineSpacing
        return try layout(input, defaultStyle: HBTextStyle(font: request), spans: [],
                          extent: extent, paragraph: paragraph)
    }

    /// Each override supplies a complete style. Ranges may use any index unit on the same source.
    public func layout(_ input: TextRange, defaultStyle: HBTextStyle, spans: [HBSpan],
                       extent: Double, paragraph defaults: HBParagraphStyle = .init()) throws -> [HBLine] {
        try typeset(input, defaultStyle: defaultStyle, spans: spans, extent: extent,
                    paragraph: defaults, flow: nil, resume: nil)
    }

    func typeset(_ input: TextRange, defaultStyle: HBTextStyle, spans: [HBSpan], extent: Double,
                 paragraph defaults: HBParagraphStyle, flow: PathFlow?, resume: Int?) throws -> [HBLine] {
        guard extent > 0, extent.isFinite else { throw FontError.invalidRun }
        let styled = try StyledInput(input, base: defaultStyle, overrides: spans)
        let cache = ProbeCache()
        let request = defaultStyle.font
        let source = input.source
        for offset in [input.bounds.lowerBound, input.bounds.upperBound] {
            let point = try source.range(offset..<offset, in: input.unit)
            guard try source.caret(at: point, affinity: .downstream) == point else {
                throw TextIndexError.splitGrapheme
            }
        }
        let vertical = request.orientation != .horizontal
        let reverse = request.orientation == .verticalRightToLeft
        var lines: [HBLine] = []
        var cross = 0.0
        func range(_ start: Int, _ end: Int) throws -> TextRange {
            try source.convert(source.range(start..<end, in: .utf16), to: input.unit)
        }
        func paragraph(_ start: Int, _ end: Int, through boundary: Int) throws {
            try Task.checkCancellation()
            if let resume, resume > end {
                if resume < boundary { throw TextIndexError.splitGrapheme }
                return
            }
            let continued = (resume ?? start) > start
            let span = try range(start, end)
            let initial = styled.starting(at: start).first?.style ?? defaultStyle
            let settings = initial.paragraph ?? defaultStyle.paragraph ?? defaults
            try settings.validate(extent: extent)
            var blockStart = cross
            if !continued { cross += settings.spacingBefore }
            var head = continued ? settings.headIndent : settings.firstLineHeadIndent ?? settings.headIndent
            var available: Double {
                let width = flow.map { $0.slot.upperBound - $0.slot.lowerBound } ?? extent
                return width - head - settings.tailIndent
            }
            var rtl = !vertical && settings.direction == .rightToLeft

            func prepare() throws {
                var minimum = initial.font.size
                if !vertical, case .points(let points) = initial.lineHeight { minimum = max(0.01, points) }
                try flow?.prepare(cross: &cross, minimum: max(minimum, settings.minimumLineHeight),
                                  rtl: rtl, inset: head + settings.tailIndent, spacing: settings.lineSpacing)
            }
            func append(_ line: ComposedLine, consumed: TextRange, final: Bool) throws -> Bool {
                let blob = line.blob
                guard let mapping = blob.mapping else { throw FontError.invalidRun }
                // Very tight CSS line boxes can end above the baseline. Keep signed
                // extents until all inline boxes and the block's strut have been combined.
                let standaloneObject = line.fragments.count == 1 && line.fragments[0].style.attachment != nil
                let strut = vertical || standaloneObject ? nil : settings.lineStrut
                var ascent = strut?.ascent ?? -Double.infinity
                var descent = strut?.descent ?? -Double.infinity
                var leading = 0.0
                for fragment in line.fragments {
                    let rect = fragment.bounds
                    let top = vertical ? rect.origin.x : rect.origin.y
                    let extent = vertical ? rect.size.width : rect.size.height
                    var halfLeading = 0.0
                    if let index = fragment.runIndex {
                        let run = blob.runs[index]
                        let metrics = try blob.fonts.face(run.font).metrics
                        let gap = max(0, metrics.leading * run.fontSize)
                        if !vertical, let css = fragment.style.lineHeight {
                            // The fragment already includes its baseline shift. Distribute
                            // positive or negative leading before combining mixed fonts.
                            switch css {
                            case .normal: halfLeading = gap / 2
                            case .points(let height): halfLeading = (max(0.01, height) - extent) / 2
                            }
                        } else {
                            leading = max(leading, gap)
                        }
                    }
                    if vertical || fragment.style.lineHeight == nil || fragment.runIndex == nil {
                        ascent = max(0, ascent)
                        descent = max(0, descent)
                    }
                    ascent = max(ascent, halfLeading - top)
                    descent = max(descent, top + extent + halfLeading)
                }
                for item in line.supplements {
                    let top = vertical ? item.bounds.origin.x : item.bounds.origin.y
                    ascent = max(ascent, -top)
                    descent = max(descent, top + (vertical ? item.bounds.size.width : item.bounds.size.height))
                }
                if line.fragments.isEmpty, strut == nil {
                    ascent = initial.font.size / 2
                    if !vertical, case .points(let points) = initial.lineHeight { ascent = max(0.01, points) / 2 }
                    descent = ascent
                }
                let slack = max(0, available - line.advance)
                let offset = switch settings.alignment(final: final) {
                case .start: 0.0
                case .center: slack / 2
                case .end: slack
                case .natural, .justified: rtl ? slack : 0.0
                }
                let position = (flow?.slot.lowerBound ?? 0) + (rtl ? settings.tailIndent : head) + offset
                let natural = ascent + descent + leading
                var height = max(settings.minimumLineHeight, natural * settings.lineHeightMultiple)
                if let flow {
                    // An unwrapped line may overflow its slot. Keep its real advance for selection.
                    let fitted = settings.allowsWrapping ? line.advance : min(line.advance, available)
                    guard flow.accept(width: fitted, available: available, required: max(height, natural),
                                      cross: &cross, spacing: settings.lineSpacing) else { return false }
                    height = flow.height
                    blockStart = cross
                }
                let padding = (height - natural) / 2
                let local = reverse ? -cross - descent - padding : cross + ascent + padding
                let baseline = flow?.baseline(local) ?? local
                let origin = vertical ? Point2D(x: baseline, y: position) : Point2D(x: position, y: baseline)
                let blockEnd = cross + height
                let spacing = final ? settings.spacingAfter : settings.lineSpacing
                if let flow {
                    flow.finish(cross: &cross, final: final, spacing: spacing)
                } else {
                    cross = blockEnd + spacing
                }
                guard cross.isFinite, line.advance.isFinite, baseline.isFinite else { throw FontError.invalidRun }
                lines.append(HBLine(supplements: line.supplements, fragments: line.fragments,
                                    blob: blob, mapping: mapping, origin: origin, blockRange: blockStart..<blockEnd,
                                    advance: line.advance, ascent: ascent, descent: descent, leading: leading,
                                    consumed: consumed, vertical: vertical))
                blockStart = cross
                head = settings.headIndent
                return true
            }

            if start == end || (resume == end && end < boundary) {
                let point = try range(end, end)
                let caret = TextCaret(point: point, affinity: .downstream, position: Point2D(x: 0, y: 0))
                let mapping = try TextMapping(runs: [], coverage: point, clusters: [], carets: [caret])
                let line = try ComposedLine(blob: TextBlob(mapping: mapping, fonts: self), fragments: [], advance: 0)
                repeat {
                    try prepare()
                } while try !append(line, consumed: range(end, boundary), final: true)
                return
            }
            guard end - start <= Int32.max else { throw FontError.limitExceeded }
            let text = try span.substring()
            var allowed = [UInt8](repeating: 0, count: end - start + 1)
            let units = Array(text.utf16)
            guard gc_breaks(units, Int32(end - start), initial.font.language ?? "", &allowed) != 0
            else { throw FontError.invalidRun }
            let utf16 = try source.range(start..<end, in: .utf16)
            let hyphens = try settings.hyphenation.opportunities(text, start: start, styles: styled)
            var groups: [RubyGroup] = []
            var blocked = Set<Int>()
            for run in styled.starting(at: start) {
                if run.range.bounds.lowerBound >= end { break }
                guard let ruby = run.style.ruby else { continue }
                let base = try source.convert(run.range, to: input.unit)
                let mark = try Mark(ruby.text, font: ruby.font, fonts: self)
                groups.append(RubyGroup(source: base, ruby: ruby, mark: mark))
                for offset in run.range.bounds.dropFirst() { blocked.insert(offset - start) }
            }
            let edges = [0] + (try source.graphemes(overlapping: utf16)).compactMap { part -> Int? in
                let edge = part.bounds.upperBound - start
                return blocked.contains(edge) ? nil : edge
            }
            try VisualOrder.paragraph(text, direction: settings.direction) { resolve in
                let offset = max(0, (resume ?? start) - start)
                guard var first = edges.firstIndex(of: offset) else { throw TextIndexError.splitGrapheme }
                if flow != nil {
                    rtl = try !vertical && resolve(0..<edges[1]).rightToLeft
                }
                while first < edges.count - 1 {
                    try Task.checkCancellation()
                    try prepare()
                    func measure(_ last: Int, hyphen: String? = nil, expansion: [Int: Double] = [:]) throws -> ComposedLine {
                        let slice = edges[first]..<edges[last]
                        let part = try range(start + slice.lowerBound, start + slice.upperBound)
                        let order = try resolve(slice)
                        rtl = !vertical && order.rightToLeft
                        let lastStyle = styled.starting(at: start + slice.upperBound - 1).first?.style ?? initial
                        let dash = try hyphen.map { try Mark($0, font: lastStyle.font, fonts: self) }
                        let prefix = rtl ? dash?.width ?? 0 : 0
                        func shape(_ insets: [Int: HBInsets]) throws -> ComposedLine {
                            guard let line = try compose(part, styled: styled, order: order, paragraph: settings,
                                                         expansion: expansion, insets: insets, initialAdvance: prefix)
                            else { throw FontError.missingGlyph }
                            return line
                        }
                        var line = try shape([:])
                        let active = groups.filter { $0.source.bounds.overlaps(part.bounds) }
                        var insets: [Int: HBInsets] = [:]
                        for group in active { try group.reserve(in: line, insets: &insets) }
                        if !insets.isEmpty { line = try shape(insets) }
                        line.supplements = try active.map { try $0.place(in: line) }
                        if let dash {
                            let anchor = try range(start + edges[last - 1], start + slice.upperBound)
                            let mark = try dash.place(.hyphen, source: anchor, along: rtl ? 0 : line.advance,
                                                      baseline: -lastStyle.baselineOffset)
                            line.supplements.append(mark)
                            if !rtl { line.advance += dash.width }
                        }
                        return line
                    }
                    // Probe only a bounded prefix of the remaining paragraph. Shape actual
                    // line ends so ligatures and joining forms reflect the chosen break.
                    func width(_ last: Int) throws -> Double {
                        // Ruby may expand its base after shaping.
                        guard groups.isEmpty else { return try measure(last).advance }
                        let slice = edges[first]..<edges[last]
                        let part = try range(start + slice.lowerBound, start + slice.upperBound)
                        return try probeAdvance(part, styled: styled, order: resolve(slice),
                                                paragraph: settings, cache: cache)
                    }
                    var low = first + 1, high = edges.count
                    if !settings.allowsWrapping { low = edges.count - 1 }
                    else if try width(low) <= available {
                        while low + 1 < high {
                            let probe = min(high - 1, low + (low - first))
                            if try width(probe) > available { high = probe; break }
                            low = probe
                        }
                        while low + 1 < high {
                            let mid = (low + high) / 2
                            if try width(mid) <= available { low = mid }
                            else { high = mid }
                        }
                    }
                    // Consume overflow spaces at a soft break with the preceding
                    // word, without drawing a separate whitespace-only line.
                    var afterSpaces = low
                    while !settings.breakSpaces && afterSpaces + 1 < edges.count && units[edges[afterSpaces]] == 0x20
                            && edges[afterSpaces + 1] == edges[afterSpaces] + 1 {
                        afterSpaces += 1
                    }
                    var last = low
                    var inserted: ComposedLine?
                    var suffix: String?
                    if low < edges.count - 1 && !settings.wrapByCharacter {
                        while last > first {
                            let edge = edges[last]
                            let soft = units[edge - 1] == 0xad
                            if settings.breakSpaces && (units[edge - 1] == 0x20 || units[edge - 1] == 9) { break }
                            if allowed[edge] != 0 && !soft { break }
                            if let dash = hyphens[edge], !blocked.contains(edge - 1) {
                                let candidate = try measure(last, hyphen: dash)
                                if candidate.advance <= available {
                                    suffix = dash
                                    inserted = candidate
                                    break
                                }
                            }
                            last -= 1
                        }
                    }
                    let needsEmergencyBreak = last == first
                    if inserted == nil && afterSpaces > low && allowed[edges[afterSpaces]] != 0 {
                        last = afterSpaces
                    } else if needsEmergencyBreak {
                        last = low
                    }
                    var drawnEnd = min(last, low)
                    var result = try inserted ?? measure(drawnEnd)
                    let limit = edges.count - 1
                    if vertical, needsEmergencyBreak, last == low {
                        // In a narrow column, compact punctuation before splitting a group
                        // across a boundary ICU marked as prohibited.
                        var candidate = low
                        let searchLimit = min(limit, low + 4)
                        while candidate < searchLimit, allowed[edges[candidate]] == 0,
                              VerticalPunctuation.opens(units[edges[candidate - 1]])
                                || VerticalPunctuation.closes(units[edges[candidate]]) {
                            candidate += 1
                        }
                        if candidate > low, allowed[edges[candidate]] != 0 {
                            let wider = try measure(candidate)
                            let overflow = wider.advance - available
                            let expansion = try wider.blob.mapping?.compactVerticalPunctuation(
                                overflow, units: units, paragraphStart: start)
                            if let expansion {
                                var fitted = expansion.isEmpty ? wider : try measure(candidate, expansion: expansion)
                                let roundoff = available.ulp * Double(max(8, candidate - first)) * 2
                                if fitted.advance - available <= roundoff {
                                    fitted.advance = min(available, fitted.advance)
                                    result = fitted
                                    last = candidate
                                    drawnEnd = candidate
                                }
                            }
                        }
                    }
                    // Try the next legal break only. A modest reduction in glue can
                    // keep the next word or a closing punctuation mark on this row.
                    let originalRTL = rtl
                    if settings.alignment == .justified, last < limit, settings.allowsWrapping,
                       !settings.wrapByCharacter, !settings.breakSpaces, groups.isEmpty,
                       !units[edges[first]..<edges[last]].contains(9) {
                        var candidate = last + 1
                        while candidate < limit && candidate <= low + 4 && allowed[edges[candidate]] == 0 {
                            candidate += 1
                        }
                        if candidate <= low + 4, units[edges[candidate] - 1] != 0xad,
                           !units[edges[last]..<edges[candidate]].contains(9) {
                            let wider = try measure(candidate)
                            if wider.advance > available, let mapping = wider.blob.mapping {
                                let change = try mapping.justification(available - wider.advance,
                                    paragraphStart: start, allowed: allowed, em: initial.font.size)
                                if !change.isEmpty {
                                    var fitted = try measure(candidate, expansion: change)
                                    if fitted.advance - available <= available.ulp * Double(max(8, candidate - first)) * 2 {
                                        fitted.advance = min(available, fitted.advance)
                                        result = fitted
                                        last = candidate
                                        drawnEnd = candidate
                                        suffix = nil
                                    }
                                }
                            }
                        }
                    }
                    rtl = originalRTL
                    let final = last == limit
                    let next = final ? boundary : start + edges[last]
                    if settings.alignment(final: final) == .justified, result.supplements.count == (suffix == nil ? 0 : 1),
                       available - result.advance > 1e-7, let mapping = result.blob.mapping,
                       !units[edges[first]..<edges[last]].contains(9) {
                        let expansion = try mapping.justification(available - result.advance,
                            paragraphStart: start, allowed: allowed, em: initial.font.size)
                        if !expansion.isEmpty {
                            var justified = try measure(drawnEnd, hyphen: suffix, expansion: expansion)
                            let roundoff = available.ulp * Double(max(8, last - first)) * 2
                            if justified.advance - available <= roundoff {
                                justified.advance = min(justified.advance, available)
                                result = justified
                            }
                        }
                    }
                    if try append(result, consumed: range(start + edges[first], next), final: final) {
                        first = last
                    }
                }
            }
        }

        var start = try source.convert(input, to: .utf16).bounds.lowerBound
        var offset = start
        do {
            for character in try input.substring() {
                let next = offset + character.utf16.count
                if character.isNewline {
                    try paragraph(start, offset, through: next)
                    start = next
                }
                offset = next
            }
            try paragraph(start, offset, through: offset)
        } catch PathFlow.Stop.full {
            // A path can run out of usable intervals before the source ends.
        }
        return lines
    }
}

private enum VerticalPunctuation {
    static func opens(_ codeUnit: UInt16) -> Bool {
        switch Unicode.Scalar(codeUnit)?.properties.generalCategory {
        case .openPunctuation, .initialPunctuation: true
        default: false
        }
    }

    static func closes(_ codeUnit: UInt16) -> Bool {
        guard let scalar = Unicode.Scalar(codeUnit) else { return false }
        switch scalar.properties.generalCategory {
        case .closePunctuation, .finalPunctuation: return true
        default: return "、。，．：；！？,.!?;:".unicodeScalars.contains(scalar)
        }
    }
}

private extension TextMapping {
    func compactVerticalPunctuation(_ overflow: Double, units: [UInt16], paragraphStart: Int) throws -> [Int: Double]? {
        var remaining = overflow
        var changes: [Int: Double] = [:]
        for cluster in clusters.reversed() {
            if remaining <= 1e-8 { break }
            let offset = try cluster.source.source.convert(cluster.source, to: .utf16).bounds.lowerBound - paragraphStart
            guard VerticalPunctuation.opens(units[offset]) || VerticalPunctuation.closes(units[offset]) else { continue }
            let run = runs[cluster.runIndex]
            let advance = run.glyphs[cluster.glyphRange].reduce(0.0) { $0 + $1.advance.y }
            // Retain at least half the punctuation cell and keep the glyph outline intact.
            let reduction = max(0, min(remaining, advance / 2))
            changes[cluster.source.bounds.lowerBound] = -reduction
            remaining -= reduction
        }
        return remaining <= 1e-8 ? changes : nil
    }

    /// Distribute adjustments over shaped clusters. ICU controls legal breaks,
    /// including opening and closing punctuation. Keep source and caret maps intact.
    func justification(_ slack: Double, paragraphStart: Int, allowed: [UInt8], em: Double) throws -> [Int: Double] {
        let logical = clusters.sorted { $0.source.bounds.lowerBound < $1.source.bounds.lowerBound }
        var spaces: [Int] = [], breaks: [Int] = [], tracking: [Int] = [], punctuation: [Int] = []
        var pending: [Int] = []
        var previous: TextRange?
        var prior = ""
        for cluster in logical {
            let span = cluster.source
            let text = try span.substring()
            if text == " " {
                if previous != nil { pending.append(span.bounds.lowerBound) }
                continue
            }
            if let previous {
                let index = previous.bounds.lowerBound
                if !pending.isEmpty {
                    spaces += pending
                    pending.removeAll(keepingCapacity: true)
                } else {
                    let end = try span.source.convert(previous, to: .utf16).bounds.upperBound
                    if allowed[end - paragraphStart] != 0 {
                        breaks.append(index)
                        if "，。、：；！？）》】」』".contains(prior) || "（《【「『".contains(text) {
                            punctuation.append(index)
                        }
                    } else if prior.last?.isASCII == true, prior.last?.isLetter == true,
                              text.first?.isASCII == true, text.first?.isLetter == true {
                        tracking.append(index)
                    }
                }
            }
            previous = span
            prior = text
        }
        var changes: [Int: Double] = [:]
        var remaining = slack
        func distribute(_ indices: [Int], limit: Double) {
            guard !indices.isEmpty, abs(remaining) > 1e-8 else { return }
            let step = min(limit, max(-limit, remaining / Double(indices.count)))
            for i in indices { changes[i, default: 0] += step }
            remaining -= step * Double(indices.count)
        }
        if slack < 0 {
            distribute(spaces, limit: em * 0.09)
            distribute(punctuation, limit: em * 0.25)
            distribute(tracking, limit: em * 0.012)
            return abs(remaining) < 1e-7 ? changes : [:]
        }
        distribute(spaces, limit: em * 0.25)
        distribute(tracking, limit: em * 0.018)
        distribute(breaks.isEmpty ? spaces : breaks, limit: slack)
        return changes
    }
}
