import Foundation
@_spi(FontTables) import GraphicsCore

enum TextBaseline: Sendable {
    case alphabetic, textTop, textBottom, middle, central, ideographic, hanging, mathematical
    case script(Int)

    init?(keyword: String?) {
        switch keyword {
        case "alphabetic": self = .alphabetic
        case "before-edge", "text-before-edge", "text-top": self = .textTop
        case "after-edge", "text-after-edge", "text-bottom": self = .textBottom
        case "middle": self = .middle
        case "central": self = .central
        case "ideographic": self = .ideographic
        case "hanging": self = .hanging
        case "mathematical": self = .mathematical
        default: return nil
        }
    }

    /// Synthesize horizontal baselines in em units using the resolved face.
    func horizontalFallback(_ metrics: FontMetrics) -> Double {
        switch self {
        case .alphabetic, .script: return 0
        case .textTop: return metrics.ascent
        case .textBottom, .ideographic: return -metrics.descent
        case .middle: return (metrics.xHeight ?? metrics.ascent / 2) / 2
        case .central: return (metrics.ascent - metrics.descent) / 2
        case .hanging: return metrics.ascent * 0.8
        case .mathematical: return metrics.ascent / 2
        }
    }

    /// The line-over side of both modern vertical writing modes is to the
    /// right. Upright glyphs have a centered em, while rotated glyphs start
    /// at their horizontal alphabetic origin.
    func verticalFallback(_ metrics: FontMetrics, upright: Bool) -> Double {
        if !upright { return horizontalFallback(metrics) }
        switch self {
        case .textTop: return 0.5
        case .textBottom, .ideographic: return -0.5
        default: return 0
        }
    }

    func coordinate(in row: OpenTypeBaselines.Coordinates, units: Int, vertical: Bool,
                    upright: Bool, usesScriptDefault: Bool) -> Double? {
        func value(_ tag: OpenTypeBaselines.Tag) -> Double? { row[tag].map { Double($0) / Double(units) } }
        let under = value(.ideographicUnder)
        let over = value(.ideographicOver)
        let center: Double?
        if vertical {
            center = under != nil || over != nil ? ((under ?? 0) + (over ?? 1)) / 2 : nil
        } else {
            center = under.flatMap { bottom in over.map { (bottom + $0) / 2 } }
        }
        let selected: Double?
        if usesScriptDefault, let tag = row.defaultTag, let coordinate = value(tag) {
            selected = coordinate
        } else {
            switch self {
            case .alphabetic: selected = upright ? center : value(.roman)
            case .textTop: selected = vertical ? over : nil
            case .textBottom: selected = vertical ? under : nil
            case .central: selected = center
            case .middle: selected = upright ? center : nil
            case .ideographic: selected = under
            case .hanging: selected = value(.hanging)
            case .mathematical: selected = value(.mathematical)
            case .script: selected = nil
            }
        }
        let origin = vertical ? (upright ? 0.5 : value(.roman) ?? 0.5) : 0
        return selected.map { $0 - origin }
    }

    /// Common BASE script tags. An unclassified cluster uses the font's DFLT
    /// record; there is no dependence on the process locale.
    static func scriptTag(for range: GraphicsCore.TextRange) throws -> String? {
        let bounds = try range.source.convert(range, to: .utf8).bounds
        let bytes = range.source.text.utf8
        let lower = bytes.index(bytes.startIndex, offsetBy: bounds.lowerBound)
        let upper = bytes.index(lower, offsetBy: bounds.count)
        return String(decoding: bytes[lower..<upper], as: UTF8.self).unicodeScalars.lazy.compactMap(scriptTag).first
    }

    private static func scriptTag(_ scalar: Unicode.Scalar) -> String? {
        switch scalar.value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x02AF, 0x1E00...0x1EFF: return "latn"
        case 0x0370...0x03FF, 0x1F00...0x1FFF: return "grek"
        case 0x0400...0x052F: return "cyrl"
        case 0x0590...0x05FF: return "hebr"
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF: return "arab"
        case 0x0900...0x097F: return "deva"
        case 0x0980...0x09FF: return "beng"
        case 0x0A00...0x0A7F: return "guru"
        case 0x0F00...0x0FFF: return "tibt"
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return "kana"
        case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF: return "hang"
        case 0x3100...0x312F, 0x31A0...0x31BF: return "bopo"
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return "hani"
        default: return nil
        }
    }

    private static let scripts = try! NSRegularExpression(pattern:
        #"([\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Bopomofo}])|([\p{Devanagari}\p{Bengali}\p{Gurmukhi}\p{Tibetan}])|\p{L}"#)

    struct Script {
        let baseline: TextBaseline
        let tag: String?
    }

    static func predominantScript(in text: String) -> Script {
        var ideographic = 0, hanging = 0, alphabetic = 0
        scripts.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { result, _, _ in
            guard let result else { return }
            if result.range(at: 1).location != NSNotFound { ideographic += 1 }
            else if result.range(at: 2).location != NSNotFound { hanging += 1 }
            else { alphabetic += 1 }
        }
        let baseline: TextBaseline
        let eligible: Set<String>
        let categoryCount: Int
        if ideographic > max(hanging, alphabetic) {
            baseline = .ideographic
            eligible = ["hani", "kana", "hang", "bopo"]
            categoryCount = ideographic
        } else if hanging > max(ideographic, alphabetic) {
            baseline = .hanging
            eligible = ["deva", "beng", "guru", "tibt"]
            categoryCount = hanging
        } else {
            baseline = .alphabetic
            eligible = ["latn", "grek", "cyrl", "hebr", "arab"]
            categoryCount = alphabetic
        }
        var counts: [String: Int] = [:]
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            if let tag = scriptTag(scalar), eligible.contains(tag) { counts[tag, default: 0] += 1 }
        }
        let unclassified = categoryCount - counts.values.reduce(0, +)
        guard let most = counts.values.max(), most > unclassified else {
            return Script(baseline: baseline, tag: nil)
        }
        let winners = counts.keys.filter { counts[$0] == most }
        return Script(baseline: baseline, tag: winners.count == 1 ? winners.first : nil)
    }
}

struct TextBaselineTable: Sendable {
    var baseline: TextBaseline
    var size: Double
    var usesScriptDefault = false
    var scriptTag: String?

    func displacement(for face: FontFace, script: String?, vertical: Bool, upright: Bool) -> Double {
        // use-script selects a row for the whole element, including inherited spans.
        let script = usesScriptDefault ? scriptTag : script
        let units = face.metrics.unitsPerEm
        if let row = face.baselines?.coordinates(script: script, vertical: vertical),
           let coordinate = baseline.coordinate(in: row, units: units, vertical: vertical, upright: upright,
                                                usesScriptDefault: usesScriptDefault) {
            return coordinate * size
        }
        if vertical && !upright,
           let row = face.baselines?.coordinates(script: script, vertical: false),
           let coordinate = baseline.coordinate(in: row, units: units, vertical: false, upright: false,
                                                usesScriptDefault: usesScriptDefault) {
            return coordinate * size
        }
        let fallback = vertical ? baseline.verticalFallback(face.metrics, upright: upright) : baseline.horizontalFallback(face.metrics)
        return fallback * size
    }
}
