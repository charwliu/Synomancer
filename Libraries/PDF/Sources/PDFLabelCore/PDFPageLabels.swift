import Foundation

// Source page references retain their original document and page number after a move or copy.
public enum PDFPageLabels {
    public enum LabelError: Error { case unsupportedPDFEdit }

    public struct Rule: Equatable, Sendable {
        var text: String? = nil
        var style: String?
        var prefix: Data?
        var start: Int

        package init(text: String? = nil, style: String?, prefix: Data?, start: Int) {
            self.text = text
            self.style = style
            self.prefix = prefix
            self.start = start
        }

        func advanced(by count: Int) -> Self? {
            guard style != nil else { return self }
            let (next, overflow) = start.addingReportingOverflow(count)
            return overflow ? nil : Self(text: text, style: style, prefix: prefix, start: next)
        }

        public var pdfDictionary: String {
            var fields = [String]()
            if let style {
                fields.append("/S /" + style)
                if start != 1 { fields.append("/St " + String(start)) }
            }
            if let prefix {
                let hex = prefix.map { String(format: "%02X", $0) }.joined()
                fields.append("/P <" + hex + ">")
            }
            return "<< " + fields.joined(separator: " ") + " >>"
        }
    }

    public typealias LabelRange = (index: Int, rule: Rule)

    package static func combine(pageCount: Int, sourceAt: (Int) throws(LabelError) -> (Int, [LabelRange])?) throws(LabelError) -> [LabelRange] {
        var ranges = [LabelRange]()
        var previous: Rule?
        var hasAuthoredLabels = false
        for index in 0..<pageCount {
            var rule = Rule(style: "D", prefix: nil, start: index + 1)
            if let (position, source) = try sourceAt(index), let range = range(containing: position, in: source) {
                guard let authored = range.rule.advanced(by: position - range.index) else {
                    throw LabelError.unsupportedPDFEdit
                }
                rule = authored
                hasAuthoredLabels = true
            }
            if previous?.advanced(by: 1) != rule { ranges.append((index, rule)) }
            previous = rule
        }
        return hasAuthoredLabels ? ranges : []
    }

    private static func range(containing index: Int, in ranges: [LabelRange]) -> LabelRange? {
        var lower = 0
        var upper = ranges.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if ranges[middle].index <= index { lower = middle + 1 }
            else { upper = middle }
        }
        return lower == 0 ? nil : ranges[lower - 1]
    }

    package static func display(pageCount: Int, ranges: [LabelRange]) throws(LabelError) -> [String] {
        guard !ranges.isEmpty else { return [] }
        guard pageCount <= 100_000 else { throw LabelError.unsupportedPDFEdit }
        var labels = [String]()
        var budget = 16 << 20
        for index in 0..<pageCount {
            var label = String(index + 1)
            if let range = range(containing: index, in: ranges),
               let rule = range.rule.advanced(by: index - range.index),
               let suffix = rule.suffix {
                label = (rule.text ?? "") + suffix
            }
            budget -= label.utf8.count
            guard budget >= 0 else { throw LabelError.unsupportedPDFEdit }
            labels.append(label)
        }
        return labels
    }
}

private extension PDFPageLabels.Rule {
    var suffix: String? {
        switch style {
        case nil: return ""
        case "D": return String(start)
        case "a", "A":
            // PDF uses AA, BB, ... ZZ, AAA rather than spreadsheet numbering.
            guard start <= 26 * 256 else { return nil }
            let base = style == "a" ? 97 : 65
            let letter = UnicodeScalar(base + (start - 1) % 26)!
            return String(repeating: String(letter), count: (start - 1) / 26 + 1)
        case "r", "R":
            guard start <= 100_000 else { return nil }
            var value = start
            var result = ""
            for (n, token) in [(1000, "M"), (900, "CM"), (500, "D"), (400, "CD"),
                               (100, "C"), (90, "XC"), (50, "L"), (40, "XL"),
                               (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")] {
                result += String(repeating: token, count: value / n)
                value %= n
            }
            return style == "r" ? result.lowercased() : result
        default: return nil
        }
    }
}
