import Foundation
import GraphicsCore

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
    func displacement(_ metrics: FontMetrics) -> Double {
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

    private static let scripts = try! NSRegularExpression(pattern:
        #"([\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Bopomofo}])|([\p{Devanagari}\p{Bengali}\p{Gurmukhi}\p{Tibetan}])|\p{L}"#)

    static func predominantScript(in text: String) -> Self {
        var ideographic = 0, hanging = 0, alphabetic = 0
        scripts.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { result, _, _ in
            guard let result else { return }
            if result.range(at: 1).location != NSNotFound { ideographic += 1 }
            else if result.range(at: 2).location != NSNotFound { hanging += 1 }
            else { alphabetic += 1 }
        }
        if ideographic > max(hanging, alphabetic) { return .ideographic }
        if hanging > max(ideographic, alphabetic) { return .hanging }
        return .alphabetic
    }
}

struct TextBaselineTable: Sendable {
    var baseline: TextBaseline
    var size: Double
}
