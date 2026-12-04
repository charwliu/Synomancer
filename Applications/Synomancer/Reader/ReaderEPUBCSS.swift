import Foundation

/// Applies the typography declarations understood by the native layout. Rules and URLs remain data.
struct ReaderEPUBCSS {
    private struct Declaration {
        let value: String
        let important: Bool
        let path: String
    }

    private struct Compound {
        let tag: String?
        let id: String?
        let classes: [String]

        var key: String { id.map { "#\($0)" } ?? classes.first.map { ".\($0)" } ?? tag ?? "*" }
        var specificity: Int { (id == nil ? 0 : 10_000) + classes.count * 100 + (tag == nil ? 0 : 1) }

        init?(_ source: Substring) {
            var tag: String?
            var id: String?
            var classes: [String] = []
            var index = source.startIndex
            if source.first == "*" { source.formIndex(after: &index) }
            while index < source.endIndex {
                let prefix = source[index]
                let explicit = prefix == "." || prefix == "#"
                let start = explicit ? source.index(after: index) : index
                let end = source[start...].firstIndex(where: { $0 == "." || $0 == "#" }) ?? source.endIndex
                let token = source[start..<end]
                guard !token.isEmpty, token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
                if prefix == "." { classes.append(String(token)) }
                else if prefix == "#", id == nil { id = String(token) }
                else if !explicit, index == source.startIndex { tag = token.lowercased() }
                else { return nil }
                index = end
            }
            self.tag = tag
            self.id = id
            self.classes = classes
        }

        func matches(_ element: ReaderEPUBChapter.Element) -> Bool {
            guard tag == nil || tag == element.name, id == nil || id == element.id else { return false }
            guard !classes.isEmpty else { return true }
            let tokens = element.attributes["class"]?.split(whereSeparator: \.isWhitespace) ?? []
            return classes.allSatisfy { tokens.contains(Substring($0)) }
        }
    }

    private struct Selector {
        let terms: [Compound]
        let direct: [Bool]

        init?(_ source: Substring) {
            var terms: [Compound] = []
            var direct: [Bool] = []
            var child = false
            let parts = source.replacingOccurrences(of: ">", with: " > ").split(whereSeparator: \.isWhitespace)
            for part in parts {
                if part == ">" {
                    guard !terms.isEmpty, !child else { return nil }
                    child = true
                } else {
                    guard let term = Compound(part), terms.count < 16 else { return nil }
                    if !terms.isEmpty { direct.append(child) }
                    terms.append(term)
                    child = false
                }
            }
            guard !terms.isEmpty, !child else { return nil }
            self.terms = terms
            self.direct = direct
        }

        func matches(_ element: ReaderEPUBChapter.Element, in chapter: ReaderEPUBChapter) -> Bool {
            guard let last = terms.last, last.matches(element) else { return false }
            if direct.isEmpty { return true }
            var path = element.path
            var ancestors = [element]
            while !path.isEmpty {
                path.removeLast()
                guard let ancestor = chapter.element(at: path) else { break }
                ancestors.append(ancestor)
            }
            var candidates = [0]
            for termIndex in direct.indices.reversed() {
                let eligible = direct[termIndex] ? candidates.map { $0 + 1 } : Array((candidates[0] + 1)..<ancestors.count)
                candidates = eligible.filter { ancestors.indices.contains($0) && terms[termIndex].matches(ancestors[$0]) }
                if candidates.isEmpty { return false }
            }
            return true
        }
    }

    private struct Rule {
        let selector: Selector
        let declarations: [String: Declaration]
        let specificity: Int
        let order: Int
    }

    private static let properties: Set<String> = ["font-family", "font-size", "font-style", "font-weight", "direction",
        "writing-mode", "-epub-writing-mode", "-webkit-writing-mode", "line-height", "letter-spacing", "text-align",
        "text-decoration", "text-decoration-line", "color", "position", "top", "right", "bottom", "left", "width", "min-width", "height",
        "display", "visibility", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "z-index", "box-sizing",
        "background", "background-color", "background-image", "background-size", "background-position", "background-repeat",
        "fill", "stroke", "stroke-width", "fill-rule", "transform", "float", "clip-path", "filter", "opacity", "overflow"]

    private let chapter: ReaderEPUBChapter
    private let indexed: [String: [Rule]]

    init(sources: [String], chapter: ReaderEPUBChapter, paths: [String] = []) {
        self.chapter = chapter
        var indexed: [String: [Rule]] = [:]
        var order = 0
        for (index, source) in sources.enumerated() {
            let path = index < paths.count ? paths[index] : chapter.reference.path
            let css = source.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: "", options: .regularExpression)
            var remainder = css[...]
            while order < 4096, let opening = remainder.firstIndex(of: "{") {
                let selectors = remainder[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)
                remainder = remainder[remainder.index(after: opening)...]
                guard let closing = Self.endOfBlock(remainder) else { break }
                let declarations = remainder[..<closing]
                remainder = remainder[remainder.index(after: closing)...]
                // An at-rule without a block (for example @charset) may precede a normal rule.
                let selectorList = selectors.split(separator: ";").last ?? ""
                guard !selectorList.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("@") else { continue }
                let values = Self.parse(declarations, path: path)
                guard !values.isEmpty else { continue }
                for part in selectorList.split(separator: ",") where order < 4096 {
                    guard let selector = Selector(part), let last = selector.terms.last else { continue }
                    let weight = selector.terms.reduce(0) { $0 + $1.specificity }
                    indexed[last.key, default: []].append(Rule(selector: selector, declarations: values, specificity: weight, order: order))
                    order += 1
                }
            }
        }
        self.indexed = indexed
    }

    func declarations(for element: ReaderEPUBChapter.Element) -> [String: String] {
        resolved(for: element).mapValues(\.value)
    }

    func background(for element: ReaderEPUBChapter.Element) -> ReaderEPUBReference? {
        let values = resolved(for: element)
        guard let declaration = values["background-image"] ?? values["background"],
              let start = declaration.value.range(of: "url(", options: .caseInsensitive)?.upperBound,
              let end = declaration.value[start...].firstIndex(of: ")") else { return nil }
        let url = declaration.value[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return url.isEmpty ? nil : ReaderEPUBReference(href: url, from: declaration.path)
    }

    private func resolved(for element: ReaderEPUBChapter.Element) -> [String: Declaration] {
        let classKeys = element.attributes["class"]?.split(whereSeparator: \.isWhitespace).map { ".\($0)" } ?? []
        var keys = Set(classKeys + ["*", element.name])
        if let id = element.id { keys.insert("#\(id)") }
        let matching = keys.flatMap { indexed[$0] ?? [] }.filter { $0.selector.matches(element, in: chapter) }.sorted {
            ($0.specificity, $0.order) < ($1.specificity, $1.order)
        }
        var result: [String: Declaration] = [:]
        for rule in matching { result.merge(rule.declarations, uniquingKeysWith: Self.preferred) }
        if let style = element.attributes["style"] {
            result.merge(Self.parse(style[...], path: chapter.reference.path), uniquingKeysWith: Self.preferred)
        }
        return result
    }

    private static func parse(_ source: Substring, path: String) -> [String: Declaration] {
        var result: [String: Declaration] = [:]
        for entry in source.split(separator: ";") {
            let pair = entry.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let property = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard properties.contains(property) else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let important = value.lowercased().hasSuffix("!important")
            if important { value = value.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines) }
            if !value.isEmpty {
                let declaration = Declaration(value: value, important: important, path: path)
                result[property] = result[property].map { preferred($0, declaration) } ?? declaration
            }
        }
        return result
    }

    private static func preferred(_ first: Declaration, _ second: Declaration) -> Declaration {
        first.important && !second.important ? first : second
    }

    private static func endOfBlock(_ text: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }
}
