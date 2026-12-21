import CoreGraphics
import Foundation
import Synchronization

/// Applies the typography declarations understood by the native layout. Rules and URLs remain data.
struct ReaderEPUBCSS {
    struct FontFace: Sendable {
        let family: String
        let bold: Bool
        let italic: Bool
        let sources: [ReaderEPUBReference]
        let features: [String: Int]
        let unicodeRange: CharacterSet?
    }

    private struct Declaration: Sendable {
        let value: String
        let important: Bool
        // Shared rules remember the presence of var(), never its element-specific value.
        var needsExpansion = false
        let path: String
        var shorthand: String? = nil
    }

    private struct AttributeSelector {
        enum Namespace {
            case none
            case any
            case named(String)
        }

        enum Comparison: String {
            case equal = "="
            case word = "~="
            case language = "|="
            case prefix = "^="
            case suffix = "$="
            case substring = "*="
        }

        let name: String
        let namespace: Namespace
        let comparison: Comparison?
        let value: String
        let caseInsensitive: Bool

        init?(_ source: Substring, namespaces: [String: String]) {
            var text = source.drop(while: \.isWhitespace)
            let head = text.first == "*" ? text.prefix(1) : text.prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
            text = text.dropFirst(head.count)
            if text.first == "|", !text.hasPrefix("|=") {
                switch head {
                case "": namespace = .none
                case "*": namespace = .any
                default:
                    guard let uri = namespaces[String(head)] else { return nil }
                    namespace = .named(uri)
                }
                text = text.dropFirst()
                let local = text.prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
                guard !local.isEmpty else { return nil }
                name = String(local)
                text = text.dropFirst(local.count)
            } else {
                guard !head.isEmpty, head != "*" else { return nil }
                name = String(head)
                namespace = .none
            }
            text = text.drop(while: \.isWhitespace)
            if text.isEmpty {
                comparison = nil
                value = ""
                caseInsensitive = false
                return
            }
            let width = text.first == "=" ? 1 : 2
            guard let operation = Comparison(rawValue: String(text.prefix(width))) else { return nil }
            text = text.dropFirst(width).drop(while: \.isWhitespace)
            let expected: String
            let modifier: String
            if let (quoted, remainder) = ReaderEPUBCSS.quotedCSSString(text) {
                expected = quoted
                modifier = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } else {
                let identifier = text.prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
                guard !identifier.isEmpty else { return nil }
                expected = String(identifier)
                modifier = text.dropFirst(identifier.count).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            guard modifier.isEmpty || modifier == "i" || modifier == "s" else { return nil }
            comparison = operation
            caseInsensitive = modifier == "i"
            value = caseInsensitive ? Self.asciiLowercase(expected) : expected
        }

        func matches(_ element: ReaderEPUBChapter.Element) -> Bool {
            let attributes = ReaderEPUBChapter.Element.urlAttributes.contains(name.lowercased())
                ? element.selectorURLAttributes : element.attributes
            switch namespace {
            case .none: return attributes[name].map(matchesValue) ?? false
            case .named(let uri): return attributes["{\(uri)}\(name)"].map(matchesValue) ?? false
            case .any:
                return attributes[name].map(matchesValue) == true || attributes.contains { key, value in
                    key.hasPrefix("{") && key.hasSuffix("}\(name)") && matchesValue(value)
                }
            }
        }

        private func matchesValue(_ raw: String) -> Bool {
            guard let comparison else { return true }
            let candidate = caseInsensitive ? Self.asciiLowercase(raw) : raw
            switch comparison {
            case .equal: return candidate == value
            case .word:
                return !value.isEmpty && candidate.split(whereSeparator: ReaderEPUBCSS.isCSSWhitespace).contains(Substring(value))
            case .language: return candidate == value || candidate.hasPrefix(value + "-")
            case .prefix: return !value.isEmpty && candidate.hasPrefix(value)
            case .suffix: return !value.isEmpty && candidate.hasSuffix(value)
            case .substring: return !value.isEmpty && candidate.contains(value)
            }
        }

        private static func asciiLowercase(_ value: String) -> String {
            String(decoding: value.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }, as: UTF8.self)
        }
    }

    private struct LanguageSelector {
        private let ranges: [[Substring]]
        private let matchesUnknown: Bool

        init?(_ argument: Substring) {
            var ranges: [[Substring]] = []
            var matchesUnknown = false
            for part in ReaderEPUBCSS.components(argument, separatedBy: ",") {
                let source = part.trimmingCharacters(in: .whitespacesAndNewlines)
                let range: String
                if let (quoted, remainder) = ReaderEPUBCSS.quotedCSSString(source[...]) {
                    guard remainder.allSatisfy(ReaderEPUBCSS.isCSSWhitespace) else { return nil }
                    range = quoted
                } else {
                    guard let first = source.first, first.isLetter || first == "_" || first == "-",
                          !(first == "-" && source.dropFirst().first?.isNumber == true),
                          source.allSatisfy(ReaderEPUBCSS.isIdentifierCharacter) else { return nil }
                    range = source
                }
                if range.isEmpty { matchesUnknown = true }
                else if let subtags = ReaderEPUBLanguage.subtags(range, asRange: true) { ranges.append(subtags) }
            }
            self.ranges = ranges
            self.matchesUnknown = matchesUnknown
        }

        func matches(_ language: String?, in context: SelectorMatch) -> Bool {
            guard let language, !language.isEmpty else { return matchesUnknown }
            let key = language as NSString
            let canonical: ContentLanguage
            if let cached = context.languages.object(forKey: key) {
                canonical = cached
            } else {
                canonical = ContentLanguage(ReaderEPUBLanguage.subtags(language, asRange: false))
                context.languages.setObject(canonical, forKey: key)
            }
            guard let tag = canonical.subtags else { return false }
            return ranges.contains { range in
                guard range[0] == "*" || range[0] == tag[0] else { return false }
                var next = 1
                // Extended filtering can skip subtags, but cannot skip an extension or private-use singleton.
                for expected in range.dropFirst() where expected != "*" {
                    while next < tag.count, tag[next] != expected {
                        if tag[next].utf8.count == 1 { return false }
                        next += 1
                    }
                    guard next < tag.count else { return false }
                    next += 1
                }
                return true
            }
        }
    }

    private final class ContentLanguage {
        let subtags: [Substring]?

        init(_ subtags: [Substring]?) { self.subtags = subtags }
    }

    private struct ChildPosition: Sendable {
        enum Direction { case forward, reverse, only }

        let direction: Direction
        let step: Int
        let offset: Int
        let ofType: Bool
        private let filter: SiblingFilter?

        var specificity: Specificity {
            .init(classes: 1) + (filter?.specificity ?? .init())
        }

        init?(_ name: String, argument: Substring?, namespaces: [String: String], depth: Int) {
            let suffix = name.hasSuffix("-of-type") ? "-of-type" : "-child"
            guard name.hasSuffix(suffix) else { return nil }
            ofType = suffix == "-of-type"
            let position = name.dropLast(suffix.count)
            switch position {
            case "first", "last", "only":
                guard argument == nil else { return nil }
                direction = position == "first" ? .forward : position == "last" ? .reverse : .only
                step = 0
                offset = 1
                filter = nil
            case "nth", "nth-last":
                guard let argument else { return nil }
                let (expression, selectors) = Self.splitFormula(argument)
                guard let (step, offset) = Self.formula(expression) else { return nil }
                if let selectors {
                    guard !ofType, depth < 16,
                          let list = Selector.list(selectors, namespaces: namespaces, depth: depth + 1) else { return nil }
                    filter = SiblingFilter(selectors: list)
                } else { filter = nil }
                direction = position == "nth" ? .forward : .reverse
                self.step = step
                self.offset = offset
            default: return nil
            }
        }

        private static let progression = try! NSRegularExpression(pattern: #"^([+-]?[0-9]*)n(?:\s*([+-])\s*([0-9]+))?$"#)

        private static func splitFormula(_ argument: Substring) -> (Substring, Substring?) {
            for separator in argument.indices where ReaderEPUBCSS.isCSSWhitespace(argument[separator]) {
                let suffix = argument[argument.index(after: separator)...]
                guard suffix.first == "o" || suffix.first == "O" else { continue }
                let word = suffix.prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
                if word.lowercased() == "of" { return (argument[..<separator], suffix[word.endIndex...]) }
            }
            return (argument, nil)
        }

        private static func formula(_ source: Substring) -> (Int, Int)? {
            let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value == "odd" { return (2, 1) }
            if value == "even" { return (2, 0) }
            if let offset = Int32(value) { return (0, Int(offset)) }
            let text = value as NSString
            let whole = NSRange(location: 0, length: text.length)
            guard let match = progression.firstMatch(in: value, range: whole), match.range == whole else { return nil }
            let coefficient = text.substring(with: match.range(at: 1))
            let step: Int
            switch coefficient {
            case "", "+": step = 1
            case "-": step = -1
            default:
                guard let value = Int32(coefficient) else { return nil }
                step = Int(value)
            }
            guard match.range(at: 2).location != NSNotFound else { return (step, 0) }
            let signed = text.substring(with: match.range(at: 2)) + text.substring(with: match.range(at: 3))
            guard let offset = Int32(signed) else { return nil }
            return (step, Int(offset))
        }

        func matches(_ element: ReaderEPUBChapter.Element, in context: SelectorMatch) -> Bool {
            if let filter {
                guard let position = filter.position(of: element, in: context) else { return false }
                let index = direction == .forward ? position.index : position.count - position.index + 1
                return matches(index: index)
            }
            // Structural steps count authored element siblings, even when a sibling has no layout object.
            // The root of a reused SVG subtree has no siblings in the instance.
            let isRoot = element.path.isEmpty || element.path == context.instanceRoot
            let forward = if isRoot { 1 }
                else if ofType { element.typePosition.index }
                else { element.path.last.map { $0 / 2 } ?? 1 }
            let index: Int
            if direction == .forward { index = forward }
            else {
                let count: Int? = if isRoot {
                    1
                } else if ofType {
                    element.typePosition.count
                } else {
                    context.chapter.selectorElement(at: Array(element.path.dropLast()))?.childElementCount
                }
                guard let count, count >= forward else { return false }
                if direction == .only { return count == 1 }
                index = count - forward + 1
            }
            return matches(index: index)
        }

        private func matches(index: Int) -> Bool {
            if step == 0 { return index == offset }
            let difference = index - offset
            return (step > 0 ? difference >= 0 : difference <= 0) && difference.isMultiple(of: step)
        }
    }

    private struct SelectorMatch {
        let chapter: ReaderEPUBChapter
        let instanceRoot: [Int]?
        let siblingPositions: NSCache<NSString, FilteredSiblingPositions>
        let languages: NSCache<NSString, ContentLanguage>
    }

    private final class FilteredSiblingPositions {
        let indices: [Int: Int]

        init(indices: [Int: Int]) { self.indices = indices }
    }

    private struct SiblingFilter: Sendable {
        private let id = UUID()
        let selectors: [Selector]

        var specificity: Specificity { selectors.map(\.specificity).max() ?? .init() }

        func position(of element: ReaderEPUBChapter.Element, in context: SelectorMatch) -> (index: Int, count: Int)? {
            if element.path == context.instanceRoot || element.path.isEmpty {
                return selectors.contains { $0.matches(element, in: context) } ? (1, 1) : nil
            }
            guard let step = element.path.last else { return nil }
            let parent = Array(element.path.dropLast())
            let parentKey = parent.map(String.init).joined(separator: "/")
            let scopeKey = context.instanceRoot?.map(String.init).joined(separator: "/") ?? "document"
            let key = "\(id)|\(parentKey)|\(scopeKey)" as NSString
            if let positions = context.siblingPositions.object(forKey: key)?.indices {
                return positions[step].map { ($0, positions.count) }
            }
            guard let parentElement = context.chapter.selectorElement(at: parent) else { return nil }
            var positions: [Int: Int] = [:]
            var path = parent + [0]
            for index in 0..<parentElement.childElementCount {
                let siblingStep = (index + 1) * 2
                path[path.count - 1] = siblingStep
                // CFI steps include hidden and otherwise omitted authored siblings.
                if let sibling = context.chapter.selectorElement(at: path),
                   selectors.contains(where: { $0.matches(sibling, in: context) }) {
                    positions[siblingStep] = positions.count + 1
                }
            }
            context.siblingPositions.setObject(.init(indices: positions), forKey: key,
                                               cost: positions.count * 32 + key.length * 2)
            return positions[step].map { ($0, positions.count) }
        }
    }

    private struct Specificity: Comparable {
        var ids = 0
        var classes = 0
        var types = 0

        static func + (lhs: Self, rhs: Self) -> Self {
            .init(ids: lhs.ids + rhs.ids, classes: lhs.classes + rhs.classes, types: lhs.types + rhs.types)
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.ids, lhs.classes, lhs.types) < (rhs.ids, rhs.classes, rhs.types)
        }
    }

    private struct LogicalSelector: Sendable {
        private enum Kind: String {
            case any = "is"
            case none = "not"
            case zeroSpecificity = "where"
        }

        private let kind: Kind
        private let selectors: [Selector]

        var specificity: Specificity {
            kind == .zeroSpecificity ? .init() : selectors.map(\.specificity).max() ?? .init()
        }

        init?(_ name: String, argument: Substring?, namespaces: [String: String], depth: Int) {
            guard let kind = Kind(rawValue: name), let argument, depth < 16,
                  let selectors = Selector.list(argument, namespaces: namespaces, depth: depth + 1,
                                                forgiving: kind != .none) else { return nil }
            self.kind = kind
            self.selectors = selectors
        }

        func matches(_ element: ReaderEPUBChapter.Element, in context: SelectorMatch) -> Bool {
            let found = selectors.contains { $0.matches(element, in: context) }
            return kind == .none ? !found : found
        }
    }

    private struct Compound: Sendable {
        let tag: String?
        let ids: [String]
        let classes: [String]
        let attributes: [AttributeSelector]
        let positions: [ChildPosition]
        let logicalSelectors: [LogicalSelector]
        let languageSelectors: [LanguageSelector]
        let rootCount: Int

        var key: String { ids.first.map { "#\($0)" } ?? classes.first.map { ".\($0)" } ?? tag ?? "*" }
        var specificity: Specificity {
            let base = Specificity(ids: ids.count, classes: classes.count + attributes.count + languageSelectors.count + rootCount,
                                   types: tag == nil ? 0 : 1)
            let structural = positions.reduce(base) { $0 + $1.specificity }
            return logicalSelectors.reduce(structural) { $0 + $1.specificity }
        }

        init?(_ source: Substring, namespaces: [String: String], depth: Int) {
            var tag: String?
            var ids: [String] = []
            var classes: [String] = []
            var attributes: [AttributeSelector] = []
            var positions: [ChildPosition] = []
            var logicalSelectors: [LogicalSelector] = []
            var languageSelectors: [LanguageSelector] = []
            var rootCount = 0
            var index = source.startIndex
            if source.first == "*" { source.formIndex(after: &index) }
            while index < source.endIndex {
                let prefix = source[index]
                if prefix == "[" {
                    let body = source[source.index(after: index)...]
                    guard let end = ReaderEPUBCSS.boundaries(in: body, for: ["]"]).first(where: { _ in true }),
                          let attribute = AttributeSelector(body[..<end], namespaces: namespaces) else { return nil }
                    attributes.append(attribute)
                    index = source.index(after: end)
                    continue
                }
                if prefix == ":" {
                    let name = source[source.index(after: index)...].prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
                    let key = name.lowercased()
                    index = name.endIndex
                    var argument: Substring?
                    if index < source.endIndex, source[index] == "(" {
                        let body = source[source.index(after: index)...]
                        guard let end = ReaderEPUBCSS.endOfFunction(body) else { return nil }
                        argument = body[..<end]
                        index = source.index(after: end)
                    }
                    if key == "root", argument == nil {
                        rootCount += 1
                    } else if key == "lang", let argument, let selector = LanguageSelector(argument) {
                        languageSelectors.append(selector)
                    } else if let position = ChildPosition(key, argument: argument, namespaces: namespaces, depth: depth) {
                        positions.append(position)
                    } else if let logical = LogicalSelector(key, argument: argument, namespaces: namespaces, depth: depth) {
                        logicalSelectors.append(logical)
                    } else {
                        return nil
                    }
                    continue
                }
                let explicit = prefix == "." || prefix == "#"
                let start = explicit ? source.index(after: index) : index
                let token = source[start...].prefix(while: ReaderEPUBCSS.isIdentifierCharacter)
                guard !token.isEmpty else { return nil }
                if prefix == "." { classes.append(String(token)) }
                else if prefix == "#" { ids.append(String(token)) }
                else if !explicit, index == source.startIndex { tag = token.lowercased() }
                else { return nil }
                index = token.endIndex
            }
            self.tag = tag
            self.ids = ids
            self.classes = classes
            self.attributes = attributes
            self.positions = positions
            self.logicalSelectors = logicalSelectors
            self.languageSelectors = languageSelectors
            self.rootCount = rootCount
        }

        func matches(_ element: ReaderEPUBChapter.Element, in context: SelectorMatch,
                     classTokens: [Substring]? = nil) -> Bool {
            guard rootCount == 0 || element.path.isEmpty, tag == nil || tag == element.name,
                  ids.allSatisfy({ $0 == element.id }),
                  attributes.allSatisfy({ $0.matches(element) }) else { return false }
            if !classes.isEmpty {
                let tokens = classTokens ?? element.attributes["class"]?.split(whereSeparator: \.isWhitespace) ?? []
                guard classes.allSatisfy({ tokens.contains(Substring($0)) }) else { return false }
            }
            return positions.allSatisfy { $0.matches(element, in: context) }
                && logicalSelectors.allSatisfy { $0.matches(element, in: context) }
                && languageSelectors.allSatisfy { $0.matches(element.language, in: context) }
        }
    }

    private struct Selector: Sendable {
        private enum Relation: Character {
            case descendant = " "
            case child = ">"
            case adjacentSibling = "+"
            case precedingSibling = "~"
        }

        let terms: [Compound]
        private let relations: [Relation]
        let specificity: Specificity

        init?(_ source: Substring, namespaces: [String: String], depth: Int = 0) {
            var terms: [Compound] = []
            var relations: [Relation] = []
            var pendingRelation: Relation?
            var start = source.startIndex
            func append(_ part: Substring) -> Bool {
                if !part.isEmpty {
                    guard terms.count < 16, let term = Compound(part, namespaces: namespaces, depth: depth) else { return false }
                    if !terms.isEmpty { relations.append(pendingRelation ?? .descendant) }
                    terms.append(term)
                    pendingRelation = nil
                }
                return true
            }
            for index in ReaderEPUBCSS.boundaries(in: source, for: [">", "+", "~", " ", "\t", "\n", "\r", "\r\n", "\u{c}"], skippingBrackets: true) {
                guard append(source[start..<index]) else { return nil }
                if let relation = Relation(rawValue: source[index]), relation != .descendant {
                    guard !terms.isEmpty, pendingRelation == nil else { return nil }
                    pendingRelation = relation
                }
                start = source.index(after: index)
            }
            guard append(source[start...]), !terms.isEmpty, pendingRelation == nil else { return nil }
            self.terms = terms
            self.relations = relations
            specificity = terms.reduce(.init()) { $0 + $1.specificity }
        }

        static func list(_ source: Substring, namespaces: [String: String], depth: Int,
                         forgiving: Bool = false) -> [Self]? {
            var selectors: [Self] = []
            for part in ReaderEPUBCSS.components(source, separatedBy: ",", skippingBrackets: true) {
                if let selector = Self(part, namespaces: namespaces, depth: depth) {
                    selectors.append(selector)
                } else if !forgiving { return nil }
            }
            return selectors
        }

        func matches(_ element: ReaderEPUBChapter.Element, in context: SelectorMatch,
                     classTokens: [Substring]? = nil) -> Bool {
            guard let last = terms.last, last.matches(element, in: context, classTokens: classTokens) else { return false }
            if relations.isEmpty { return true }
            var candidates = [element.path]
            for termIndex in relations.indices.reversed() {
                let relation = relations[termIndex]
                var next: [[Int]] = []
                var examined: Set<[Int]> = []
                for candidate in candidates {
                    var path = candidate
                    walk: while path != context.instanceRoot, let step = path.last {
                        switch relation {
                        case .child, .descendant:
                            path.removeLast()
                        case .adjacentSibling, .precedingSibling:
                            // Even CFI steps retain authored sibling order, including omitted nodes.
                            guard step > 2 else { break walk }
                            path[path.count - 1] = step - 2
                        }
                        guard examined.insert(path).inserted else { break }
                        if let relative = context.chapter.selectorElement(at: path),
                           terms[termIndex].matches(relative, in: context) {
                            if termIndex == 0 { return true }
                            next.append(path)
                        }
                        if relation == .child || relation == .adjacentSibling { break }
                    }
                }
                guard !next.isEmpty else { return false }
                candidates = next
            }
            return true
        }
    }

    private struct Rule: Sendable {
        let selector: Selector
        let declarations: [String: Declaration]
        let order: Int
    }

    private static let properties = Set(["font-family", "font-size", "font-style", "font-weight", "font-kerning",
        "font-feature-settings", "font-variant-ligatures", "direction",
        "writing-mode", "-epub-writing-mode", "-webkit-writing-mode", "text-orientation", "glyph-orientation-vertical",
        "line-height", "letter-spacing", "word-spacing", "text-align", "text-indent", "vertical-align", "baseline-source",
        "text-combine-upright", "-epub-text-combine", "-webkit-text-combine",
        "text-decoration", "text-decoration-line", "color", "position", "inset", "top", "right", "bottom", "left", "width", "min-width",
        "max-width", "height", "min-height", "max-height", "min-inline-size", "column-span",
        "object-fit", "object-position",
        "display", "visibility", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "z-index", "box-sizing",
        "background", "background-color", "background-image", "background-size", "background-position", "background-repeat",
        "background-origin", "background-clip", "background-attachment", "background-blend-mode", "box-shadow",
        "d", "fill", "stroke", "stroke-width", "fill-rule", "marker", "marker-start", "marker-mid", "marker-end",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        "paint-order", "vector-effect", "shape-rendering", "image-rendering", "pointer-events",
        "transform", "transform-origin", "transform-box", "translate", "rotate", "scale",
        "float", "clear", "clip-path", "filter", "opacity", "overflow",
        "mix-blend-mode", "isolation",
        "text-anchor", "fill-opacity", "stroke-opacity", "dominant-baseline", "alignment-baseline", "baseline-shift",
        "stop-color", "stop-opacity", "color-interpolation", "color-interpolation-filters", "flood-color", "flood-opacity", "lighting-color",
        "clip-rule", "mask", "mask-image", "mask-mode", "mask-type", "mask-composite",
        "mask-position", "mask-size", "mask-repeat", "mask-origin", "mask-clip",
        "inline-size", "block-size", "shape-inside", "shape-subtract", "shape-padding", "shape-margin", "white-space",
        "text-overflow", "overflow-wrap", "word-wrap", "word-break", "x", "y", "cx", "cy", "r", "rx", "ry", "dx", "dy",
        "border-collapse", "border-spacing", "caption-side"])
        .union(ReaderEPUBFlexLayout.properties)
        .union(ReaderEPUBGridLayout.properties)
        .union(ReaderEPUBBoxBorder.properties)
        .union(ReaderEPUBBoxCorners.properties)

    private let chapter: ReaderEPUBChapter
    private let publication: (any ReaderReflowPublication)?
    private let inlineImages = ReaderEPUBInlineImageCache()
    private let indexed: [String: [Rule]]
    private let hasCustomProperties: Bool
    private let variableCache: VariableCache
    private let languages: NSCache<NSString, ContentLanguage> = {
        let cache = NSCache<NSString, ContentLanguage>()
        cache.countLimit = 256
        return cache
    }()
    private let siblingPositions: NSCache<NSString, FilteredSiblingPositions> = {
        let entries = NSCache<NSString, FilteredSiblingPositions>()
        entries.countLimit = 256
        entries.totalCostLimit = 1024 * 1024
        return entries
    }()
    let fontFaces: [FontFace]

    typealias Variables = [String: String]

    private final class VariableCache {
        final class Entry {
            let values: Variables

            init(_ values: Variables) { self.values = values }
        }

        let entries: NSCache<NSString, Entry>

        init() {
            entries = NSCache()
            entries.countLimit = 512
            entries.totalCostLimit = 8 * 1024 * 1024
        }
    }

    private struct Compiled: Sendable {
        let indexed: [String: [Rule]]
        let faces: [FontFace]
        let hasCustomProperties: Bool
    }

    /// A publication owns its rules. Never share chapter elements, resolved
    /// variables or selector match caches across documents.
    final class RuleCache: Sendable {
        private struct Entry: Sendable {
            let sheets: [ReaderEPUBChapter.Stylesheet]
            let viewport: CGSize?
            let rules: Compiled
        }

        private let entries = Mutex<[Entry]>([])

        fileprivate func load(_ chapter: ReaderEPUBChapter, publication: ReaderEPUBPackage, viewport: CGSize?) -> ReaderEPUBCSS {
            let sheets = chapter.stylesheets
            let matches: (Entry) -> Bool = { $0.viewport == viewport && $0.sheets == sheets }
            if let rules = entries.withLock({ $0.first(where: matches)?.rules }) {
                return ReaderEPUBCSS(chapter: chapter, publication: publication, compiled: rules)
            }
            // Do I/O and parsing outside the lock: background page counting
            // and foreground layout can request the same stylesheet.
            let media = Media(viewport: viewport)
            var loader = Stylesheets(publication: publication, media: media)
            let rules = ReaderEPUBCSS.compile(loader.read(chapter), publication: publication, media: media)
            if loader.complete, !Task.isCancelled {
                entries.withLock { entries in
                    guard !entries.contains(where: matches) else { return }
                    // Keep the chapter parser and most recent layout viewport.
                    if entries.count >= 2 { entries.removeFirst() }
                    entries.append(Entry(sheets: sheets, viewport: viewport, rules: rules))
                }
            }
            return ReaderEPUBCSS(chapter: chapter, publication: publication, compiled: rules)
        }
    }

    init(chapter: ReaderEPUBChapter, publication: any ReaderReflowPublication, viewport: CGSize? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter))
        if let epub = publication as? ReaderEPUBPackage, !chapter.stylesheets.isEmpty,
           chapter.stylesheets.count <= Stylesheets.limit, chapter.stylesheets.allSatisfy(\.isExternal) {
            self = epub.stylesheetCache.load(chapter, publication: epub, viewport: media.viewport)
            return
        }
        var loader = Stylesheets(publication: publication, media: media)
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(loader.read(chapter), publication: publication, media: media))
    }

    init(embeddedSVG chapter: ReaderEPUBChapter, viewport: CGSize? = nil) {
        let media = Media(viewport: viewport ?? Self.authoredViewport(for: chapter, embeddedSVG: true))
        var loader = Stylesheets(publication: nil, media: media)
        self.init(chapter: chapter, publication: nil,
                  compiled: Self.compile(loader.read(chapter), publication: nil, media: media))
    }

    init(sources: [String], chapter: ReaderEPUBChapter, paths: [String] = [], publication: (any ReaderReflowPublication)? = nil) {
        let media = Media(viewport: Self.authoredViewport(for: chapter))
        let sheets = sources.indices.map { (css: sources[$0], path: $0 < paths.count ? paths[$0] : chapter.reference.path) }
        self.init(chapter: chapter, publication: publication,
                  compiled: Self.compile(sheets, publication: publication, media: media))
    }

    private static func authoredViewport(for chapter: ReaderEPUBChapter, embeddedSVG: Bool = false) -> CGSize? {
        guard chapter.fixedMarkup else { return nil }
        return ReaderEPUBFixedPage.dimensions(chapter, viewport: .init(width: 1024, height: 768), embeddedSVG: embeddedSVG)
    }

    private init(chapter: ReaderEPUBChapter, publication: (any ReaderReflowPublication)?, compiled: Compiled) {
        self.chapter = chapter
        self.publication = publication
        indexed = compiled.indexed
        fontFaces = compiled.faces
        hasCustomProperties = compiled.hasCustomProperties || chapter.elements.contains { $0.attributes["style"]?.contains("--") == true }
        variableCache = VariableCache()
    }

    private static func compile(_ sheets: [(css: String, path: String)], publication: (any ReaderReflowPublication)?,
                                media: Media) -> Compiled {
        var indexed: [String: [Rule]] = [:]
        var faces: [FontFace] = []
        var order = 0
        for (source, path) in sheets {
            var namespaces: [String: String] = [:]
            var beforeFirstRule = true
            func readRules(_ source: Substring, depth: Int = 0) {
                var remainder = source
                while order < 4096, !Task.isCancelled,
                      let opening = Self.boundaries(in: remainder, for: ["{"]).first(where: { _ in true }) {
                    let selectors = remainder[..<opening]
                    remainder = remainder[remainder.index(after: opening)...]
                    guard let closing = Self.endOfBlock(remainder) else { break }
                    let declarations = remainder[..<closing]
                    remainder = remainder[remainder.index(after: closing)...]
                    // Statements before the first rule may declare prefixes local to this stylesheet.
                    var start = selectors.startIndex
                    for end in Self.boundaries(in: selectors, for: [";"], skippingBrackets: true) {
                        if depth == 0, beforeFirstRule, let (prefix, uri) = Self.attributeNamespace(selectors[start..<end]) {
                            namespaces[prefix] = uri
                        }
                        start = selectors.index(after: end)
                    }
                    beforeFirstRule = false
                    let selectorList = selectors[start...].drop(while: Self.isCSSWhitespace)
                    if selectorList.prefix(6).lowercased() == "@media", let next = selectorList.dropFirst(6).first,
                       Self.isCSSWhitespace(next) || next == "(" {
                        let query = String(selectorList.dropFirst(6))
                        if depth < 16, media.matches(query) { readRules(declarations, depth: depth + 1) }
                        continue
                    }
                    if selectorList.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "@font-face" {
                        if faces.count < 256, let face = Self.fontFace(declarations, path: path, publication: publication) { faces.append(face) }
                        continue
                    }
                    guard !selectorList.hasPrefix("@") else { continue }
                    let values = Self.parse(declarations, path: path)
                    guard !values.isEmpty else { continue }
                    for part in Self.components(selectorList, separatedBy: ",", skippingBrackets: true) where order < 4096 {
                        guard let selector = Selector(part, namespaces: namespaces), let last = selector.terms.last else { continue }
                        indexed[last.key, default: []].append(Rule(selector: selector, declarations: values, order: order))
                        order += 1
                    }
                }
            }
            readRules(Self.withoutComments(source)[...])
        }
        let hasCustomProperties = indexed.values.contains { rules in
            rules.contains { $0.declarations.keys.contains(where: Self.isCustomProperty) }
        }
        return Compiled(indexed: indexed, faces: faces, hasCustomProperties: hasCustomProperties)
    }

    private struct Media {
        let viewport: CGSize?

        func matches(_ expression: String?) -> Bool {
            guard let expression else { return true }
            let query = expression.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if query.isEmpty { return true }
            return ReaderEPUBCSS.components(query[...], separatedBy: ",").contains { item in
                evaluate(ReaderEPUBCSS.words(in: item)) == true
            }
        }

        private func evaluate(_ words: [Substring]) -> Bool? {
            guard let first = words.first else { return nil }
            if first.hasPrefix("(") || (first == "not" && words.dropFirst().first?.hasPrefix("(") == true) {
                return condition(words, depth: 0)
            }
            let qualified = first == "not" || first == "only"
            let media = Array(words.dropFirst(qualified ? 1 : 0))
            guard let type = media.first, type.allSatisfy(ReaderEPUBCSS.isIdentifierCharacter) else { return nil }
            if media.count > 1, media[1] != "and" || media.count < 3 { return nil }
            let applies = type == "all" || type == "screen"
            let result = if !applies { Optional(false) }
                         else if media.count == 1 { Optional(true) }
                         else { condition(Array(media.dropFirst(2)), depth: 0, allowsOr: false) }
            return first == "not" ? result.map { !$0 } : result
        }

        private func condition(_ words: [Substring], depth: Int, allowsOr: Bool = true) -> Bool? {
            guard depth < 16, let first = words.first else { return nil }
            if first == "not" {
                guard words.count == 2 else { return nil }
                return inParentheses(words[1], depth: depth).map { !$0 }
            }
            guard !words.count.isMultiple(of: 2) else { return nil }
            if words.count == 1 { return inParentheses(first, depth: depth) }
            let join = words[1]
            guard join == "and" || join == "or" && allowsOr,
                  stride(from: 1, to: words.count, by: 2).allSatisfy({ words[$0] == join }) else { return nil }
            let decisive = join == "or"
            var unknown = false
            for index in stride(from: 0, to: words.count, by: 2) {
                guard words[index].first == "(" else { return nil }
                if let result = inParentheses(words[index], depth: depth) {
                    if result == decisive { return result }
                } else { unknown = true }
            }
            return unknown ? nil : !decisive
        }

        private func inParentheses(_ text: Substring, depth: Int) -> Bool? {
            guard text.first == "(" else { return nil }
            let rest = text.dropFirst()
            guard let end = ReaderEPUBCSS.endOfFunction(rest), rest.index(after: end) == rest.endIndex else { return nil }
            let inner = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            let words = ReaderEPUBCSS.words(in: inner[...])
            if words.first?.hasPrefix("(") == true || words.first == "not" {
                return condition(words, depth: depth + 1)
            }
            return feature(inner[...])
        }

        private func feature(_ text: Substring) -> Bool? {
            let parts = ReaderEPUBCSS.components(text, separatedBy: ":")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2 {
                let name = parts[0]
                let value = parts[1]
                if name == "orientation", let viewport {
                    guard value == "portrait" || value == "landscape" else { return nil }
                    return (viewport.width > viewport.height) == (value == "landscape")
                }
                let hasBound = name.hasPrefix("min-") || name.hasPrefix("max-")
                let key = hasBound ? String(name.dropFirst(4)) : name
                guard let actual = measure(key), let expected = threshold(value, for: key) else { return nil }
                if name.hasPrefix("min-") { return actual >= expected }
                if name.hasPrefix("max-") { return actual <= expected }
                return actual == expected
            }
            guard parts.count == 1 else { return nil }
            if parts[0] == "orientation" { return viewport.map { _ in true } }
            if let actual = measure(parts[0]) { return actual > 0 }
            return range(text)
        }

        private func measure(_ name: String) -> CGFloat? {
            guard let viewport, viewport.width.isFinite, viewport.height.isFinite,
                  viewport.width > 0, viewport.height > 0 else { return nil }
            switch name {
            case "width": return viewport.width
            case "height": return viewport.height
            case "aspect-ratio": return viewport.width / viewport.height
            default: return nil
            }
        }

        private func threshold(_ input: String, for name: String) -> CGFloat? {
            if name == "aspect-ratio" {
                let parts = input.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count <= 2, let first = parts.first,
                      let width = Double(first.trimmingCharacters(in: .whitespaces)), width.isFinite, width >= 0 else { return nil }
                if parts.count == 1 { return CGFloat(width) }
                guard let height = Double(parts[1].trimmingCharacters(in: .whitespaces)), height.isFinite, height > 0 else { return nil }
                return CGFloat(width / height)
            }
            guard !input.contains("%") else { return nil }
            return ReaderEPUBCSSMeasurement(input, dimension: .length, allowsViewportUnits: true)?
                .resolve(relative: 0, em: 16, viewport: viewport)
        }

        private func range(_ text: Substring) -> Bool? {
            var values: [String] = []
            var operators: [String] = []
            var start = text.startIndex
            for index in ReaderEPUBCSS.boundaries(in: text, for: ["<", ">", "="]) where index >= start {
                guard operators.count < 2 else { return nil }
                var end = text.index(after: index)
                if text[index] != "=", end < text.endIndex, text[end] == "=" { text.formIndex(after: &end) }
                values.append(text[start..<index].trimmingCharacters(in: .whitespacesAndNewlines))
                operators.append(String(text[index..<end]))
                start = end
            }
            values.append(text[start...].trimmingCharacters(in: .whitespacesAndNewlines))
            guard !operators.isEmpty, let axis = values.firstIndex(where: { measure($0) != nil }),
                  let actual = measure(values[axis]) else { return nil }
            if operators.count == 2 {
                guard axis == 1, operators[0].first == operators[1].first, operators[0] != "=" else { return nil }
            }
            let limits = values.enumerated().compactMap { index, value in index == axis ? actual : threshold(value, for: values[axis]) }
            guard limits.count == values.count else { return nil }
            return operators.enumerated().allSatisfy { index, op in
                let left = limits[index]
                let right = limits[index + 1]
                switch op {
                case "=": return left == right
                case "<": return left < right
                case ">": return left > right
                case "<=": return left <= right
                default: return left >= right
                }
            }
        }
    }

    private struct Stylesheets {
        let publication: (any ReaderReflowPublication)?
        let media: Media
        private var sheets: [(css: String, path: String)] = []
        private var active: Set<String> = []
        private(set) var complete = true
        private var remainingBytes = 2 * 1024 * 1024
        static let limit = 128
        private var remainingSheets = Self.limit
        private var available: Bool { remainingSheets > 0 && remainingBytes > 0 && !Task.isCancelled }
        private var sheetLimit: Int { min(remainingBytes, 512 * 1024) }

        init(publication: (any ReaderReflowPublication)?, media: Media) {
            self.publication = publication
            self.media = media
        }

        mutating func read(_ chapter: ReaderEPUBChapter) -> [(css: String, path: String)] {
            for sheet in chapter.stylesheets where available {
                switch sheet {
                case let .embedded(css, condition) where media.matches(condition):
                    remainingSheets -= 1
                    add(css, path: chapter.reference.path, depth: 0)
                case let .resource(reference, condition) where media.matches(condition):
                    addResource(reference, depth: 0)
                default: break
                }
            }
            return sheets
        }

        private mutating func addResource(_ reference: ReaderEPUBReference, depth: Int) {
            guard let publication, available, depth <= 16, active.insert(reference.path).inserted else { return }
            defer { active.remove(reference.path) }
            remainingSheets -= 1
            guard let css = try? publication.stylesheet(for: reference, limit: sheetLimit) else {
                complete = false
                return
            }
            add(css, path: reference.path, depth: depth)
        }

        private mutating func add(_ css: String, path: String, depth: Int) {
            let size = css.utf8.count
            guard size <= sheetLimit else { return }
            remainingBytes -= size
            let leading = ReaderEPUBCSS.imports(in: ReaderEPUBCSS.withoutComments(css), media: media)
            for item in leading.references where available {
                if let reference = publication?.styleResource(item, from: path) { addResource(reference, depth: depth + 1) }
            }
            sheets.append((leading.body, path))
        }
    }

    private static func imports(in css: String, media: Media) -> (references: [String], body: String) {
        var text = css.drop(while: { $0.isWhitespace || $0 == "\u{feff}" })
        var references: [String] = []
        while true {
            let prefix = text.prefix(8).lowercased()
            let keyword = prefix == "@charset" ? "@charset" : "@import"
            guard prefix.hasPrefix(keyword) else { break }
            let value = text.dropFirst(keyword.count)
            guard let first = value.first, first.isWhitespace || first == "\"" || first == "'",
                  let end = boundaries(in: value, for: [";", "{", "}"]).first(where: { _ in true }), value[end] == ";" else { break }
            let statement = value[..<end]
            text = value[value.index(after: end)...].drop(while: \.isWhitespace)
            if keyword == "@import", references.count < 128, let address = address(in: statement, allowQuoted: true),
               media.matches(String(address.rest)) {
                references.append(address.url)
            }
        }
        return (references, String(text))
    }

    private static func withoutComments(_ css: String) -> String {
        css.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: "", options: .regularExpression)
    }

    private static func attributeNamespace(_ statement: Substring) -> (String, String)? {
        let text = statement.drop(while: isCSSWhitespace)
        let keyword = "@namespace"
        guard text.prefix(keyword.count).lowercased() == keyword else { return nil }
        let afterKeyword = text.dropFirst(keyword.count)
        guard let separator = afterKeyword.first, isCSSWhitespace(separator) else { return nil }
        let declaration = afterKeyword.drop(while: isCSSWhitespace)
        let prefix = declaration.prefix(while: isIdentifierCharacter)
        let afterPrefix = declaration.dropFirst(prefix.count)
        guard !prefix.isEmpty, let separator = afterPrefix.first, isCSSWhitespace(separator) else { return nil }
        let resource = afterPrefix.drop(while: isCSSWhitespace)
        if let (uri, rest) = quotedCSSString(resource), rest.allSatisfy(isCSSWhitespace), !uri.isEmpty {
            return (String(prefix), uri)
        }
        guard let address = address(in: resource), address.rest.allSatisfy(isCSSWhitespace) else { return nil }
        return (String(prefix), address.url)
    }

    func declarations(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
        resolved(for: element, instanceRoot: instanceRoot).mapValues(\.value)
    }

    var hasDisplayOrVisibilityStyles: Bool {
        indexed.values.contains { rules in
            rules.contains { $0.declarations["display"] != nil || $0.declarations["visibility"] != nil }
        } || chapter.elements.contains { element in
            element.attributes["display"] != nil || element.attributes["visibility"] != nil
                || element.attributes["style"]?.localizedCaseInsensitiveContains("display") == true
                || element.attributes["style"]?.localizedCaseInsensitiveContains("visibility") == true
        }
    }

    var hasWhitespaceStyles: Bool {
        indexed.values.contains { rules in rules.contains { $0.declarations["white-space"] != nil } }
            || chapter.elements.contains { $0.attributes["style"]?.localizedCaseInsensitiveContains("white-space") == true }
    }

    func svgDeclarations(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil,
                         instanceVariables: Variables = [:], instancePathData: String? = nil) -> [String: String] {
        let isSVG = element.namespace == ReaderEPUBMarkup.svgNamespace
        var declarations = resolved(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                    includePresentationAttributes: isSVG)
        if declarations["clip-path"]?.value == "inherit" {
            declarations["clip-path"] = inheritedClipDeclaration(for: element, instanceRoot: instanceRoot,
                                                               instanceVariables: instanceVariables)
                ?? Declaration(value: "none", important: false, path: chapter.reference.path)
        }
        var values = declarations.mapValues(\.value)
        let transforms = Self.individualTransforms.compactMap { property -> String? in
            guard let specified = values.removeValue(forKey: property),
                  let value = nonInheritedValue(specified, for: property, at: element),
                  !Self.transformKeywords.contains(value.lowercased()) else { return nil }
            return Self.transformFunction(value, property: property)
        }
        if !transforms.isEmpty {
            let base = values["transform"] ?? (isSVG ? element.attributes["transform"] : nil)
            let list = base.flatMap { nonInheritedValue($0, for: "transform", at: element) }
            let functions = list.flatMap { Self.transformKeywords.contains($0.lowercased()) ? nil : $0 }
            values["transform"] = (transforms + (functions.map { [$0] } ?? [])).joined(separator: " ")
        }
        // In SVG markup, rotate assigns angles to individual glyphs.
        if isSVG, let rotation = element.attributes["rotate"], Self.mayUseVariables(rotation) {
            let variables = computedVariables(for: element, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
            let expanded = Self.expandVariables(rotation) { variables[$0] }
            values["rotate"] = expanded.flatMap { $0.isEmpty ? nil : $0 } ?? "0"
        }
        if values["d"] == "inherit" {
            values["d"] = inheritedSVGPathData(for: element, instanceRoot: instanceRoot,
                                               instanceVariables: instanceVariables, instancePathData: instancePathData)
        }
        func rebase(_ value: Substring, from path: String, acceptsImageData: Bool = false) -> String {
            guard let address = Self.address(in: value), !address.url.hasPrefix("#") else { return String(value) }
            if acceptsImageData, ReaderEPUBReference.isDataURL(address.url) { return String(value) }
            if let reference = ReaderEPUBReference(href: address.url, from: path) {
                let directoryDepth = chapter.reference.path.split(separator: "/").dropLast().count
                let encodedPath = reference.path.split(separator: "/").map { Self.encodeURLComponent(String($0)) }.joined(separator: "/")
                let path = String(repeating: "../", count: directoryDepth) + encodedPath
                let fragment = reference.fragment.map { "#" + Self.encodeURLComponent($0) } ?? ""
                return "url(\"\(path)\(fragment)\")\(address.rest)"
            } else {
                if publication?.styleResource(address.url, from: path) != nil { return String(value) }
                // Keep a resource that could not be resolved against the stylesheet invalid in the reading document.
                let fragment = address.url.contains("#") ? "#resource" : ""
                return "url(\"about:invalid\(fragment)\")\(address.rest)"
            }
        }
        for key in ["fill", "stroke", "clip-path", "mask-image"] + ReaderEPUBSVGMarkers.properties {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            let value = declaration.value[...]
            if key == "mask-image" {
                values[key] = Self.components(value, separatedBy: ",")
                    .map { rebase($0, from: declaration.path, acceptsImageData: true) }.joined(separator: ",")
            } else {
                values[key] = rebase(value, from: declaration.path)
            }
        }
        for key in ["shape-inside", "shape-subtract"] {
            guard let declaration = declarations[key], declaration.path != chapter.reference.path else { continue }
            values[key] = Self.components(declaration.value[...], separatedBy: ",").map { component in
                Self.words(in: component).map { rebase($0, from: declaration.path) }.joined(separator: " ")
            }.joined(separator: ", ")
        }
        if let filter = declarations["filter"], filter.path != chapter.reference.path, filter.value.utf8.count <= 16_384 {
            var rest = filter.value.drop(while: \.isWhitespace)
            var tokens: [String] = []
            while !rest.isEmpty, tokens.count < 16 {
                if let address = Self.address(in: rest) {
                    tokens.append(rebase(rest[..<address.rest.startIndex], from: filter.path))
                    rest = address.rest
                } else if let function = Self.filterFunction(in: rest) {
                    tokens.append(String(rest[..<function.rest.startIndex]))
                    rest = function.rest
                } else { break }
                rest = rest.drop(while: \.isWhitespace)
            }
            if rest.isEmpty { values["filter"] = tokens.joined(separator: " ") }
        }
        return values
    }

    private func inheritedClipDeclaration(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]?,
                                          instanceVariables: Variables) -> Declaration? {
        var path = element.path
        while !path.isEmpty, path != instanceRoot {
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return nil }
            let clip = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                includePresentationAttributes: parent.namespace == ReaderEPUBMarkup.svgNamespace)["clip-path"]
            if clip?.value != "inherit" { return clip }
        }
        return nil
    }

    private func inheritedSVGPathData(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]?,
                                      instanceVariables: Variables, instancePathData: String?) -> String {
        var path = element.path
        while true {
            if path == instanceRoot { return instancePathData ?? "" }
            guard !path.isEmpty else { return "" }
            path.removeLast()
            guard let parent = chapter.element(at: path) else { return "" }
            let style = resolved(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables,
                                 includePresentationAttributes: parent.namespace == ReaderEPUBMarkup.svgNamespace)
            guard let value = style["d"]?.value else { return parent.attributes["d"] ?? "" }
            if value != "inherit" { return value }
        }
    }

    static func filterFunction(in text: Substring) -> (name: String, arguments: Substring, rest: Substring)? {
        guard let open = text.firstIndex(of: "("), open != text.startIndex else { return nil }
        let name = text[..<open].lowercased()
        let start = text.index(after: open)
        var depth = 1
        for index in text[start...].indices {
            if text[index] == "(" { depth += 1 }
            if text[index] == ")" { depth -= 1 }
            if depth == 0 { return (name, text[start..<index], text[text.index(after: index)...]) }
        }
        return nil
    }

    private static func encodeURLComponent(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    func backgrounds(for element: ReaderEPUBChapter.Element) -> ReaderEPUBCSSBackground {
        let values = resolved(for: element)
        let path = values["background-image"]?.path ?? chapter.reference.path
        var style = values.mapValues(\.value)
        style["background-blend-mode"] = nonInheritedValue(style["background-blend-mode"], for: "background-blend-mode", at: element)
        return ReaderEPUBCSSBackground(style: style) { address in
            if ReaderEPUBReference.isDataURL(address) { return inlineImages.reference(for: address) }
            return Self.reference(address, from: path, publication: publication)
        }
    }

    func nonInheritedValue(_ specified: String?, for property: String, at element: ReaderEPUBChapter.Element) -> String? {
        guard specified?.lowercased() == "inherit" else { return specified }
        for depth in (0..<element.path.count).reversed() {
            guard let ancestor = chapter.element(at: Array(element.path.prefix(depth))) else { continue }
            let value = declarations(for: ancestor)[property]
            if value?.lowercased() != "inherit" { return value }
        }
        return nil
    }

    static func blendMode(_ value: String?) -> CGBlendMode? {
        value.flatMap { blendModes[$0.lowercased()] }
    }

    private static let blendModes: [String: CGBlendMode] = [
        "normal": .normal, "multiply": .multiply, "screen": .screen, "overlay": .overlay,
        "darken": .darken, "lighten": .lighten, "color-dodge": .colorDodge, "color-burn": .colorBurn,
        "hard-light": .hardLight, "soft-light": .softLight, "difference": .difference, "exclusion": .exclusion,
        "hue": .hue, "saturation": .saturation, "color": .color, "luminosity": .luminosity, "plus-lighter": .plusLighter
    ]

    private static func validCompositingValue(_ value: String, property: String) -> Bool {
        let normalized = value.lowercased()
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(normalized) { return true }
        if property == "isolation" { return normalized == "auto" || normalized == "isolate" }
        return blendMode(normalized) != nil
    }

    private func cascaded(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]?) -> [String: Declaration] {
        guard !indexed.isEmpty else {
            return element.attributes["style"].map { Self.parse($0[...], path: chapter.reference.path) } ?? [:]
        }
        let context = SelectorMatch(chapter: chapter, instanceRoot: instanceRoot, siblingPositions: siblingPositions,
                                    languages: languages)
        let tokens = element.attributes["class"]?.split(whereSeparator: \.isWhitespace) ?? []
        var matching: [Rule] = []
        func collect(_ key: String) {
            guard let rules = indexed[key] else { return }
            // Only the rightmost term matches this element. Relatives use their own classes.
            for rule in rules where rule.selector.matches(element, in: context, classTokens: tokens) {
                matching.append(rule)
            }
        }
        collect("*")
        collect(element.name)
        if let id = element.id { collect("#\(id)") }
        if tokens.count == 1 {
            collect(".\(tokens[0])")
        } else if !tokens.isEmpty {
            for token in Set(tokens) { collect(".\(token)") }
        }
        matching.sort {
            ($0.selector.specificity, $0.order) < ($1.selector.specificity, $1.order)
        }
        var result = matching.first?.declarations ?? [:]
        for rule in matching.dropFirst() { result.merge(rule.declarations, uniquingKeysWith: Self.preferred) }
        if let style = element.attributes["style"] {
            result.merge(Self.parse(style[...], path: chapter.reference.path), uniquingKeysWith: Self.preferred)
        }
        return result
    }

    func computedVariables(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil,
                           instanceVariables: Variables = [:]) -> Variables {
        if !hasCustomProperties { return instanceVariables }
        let cacheKey = instanceRoot == nil ? element.path.map(String.init).joined(separator: "/") as NSString : nil
        if let cacheKey, let cached = variableCache.entries.object(forKey: cacheKey) { return cached.values }
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        let values = computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        if let cacheKey {
            let cost = values.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 32 }
            variableCache.entries.setObject(VariableCache.Entry(values), forKey: cacheKey, cost: cost)
        }
        return values
    }

    private func computedVariables(for element: ReaderEPUBChapter.Element, local: [String: Declaration],
                                   instanceRoot: [Int]?, instanceVariables: Variables) -> Variables {
        let inherited: Variables
        if element.path == instanceRoot || element.path.isEmpty {
            inherited = instanceVariables
        } else if let parent = chapter.element(at: Array(element.path.dropLast())) {
            inherited = computedVariables(for: parent, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
        } else { inherited = instanceVariables }
        let custom = local.filter { Self.isCustomProperty($0.key) }.mapValues(\.value)
        guard !custom.isEmpty else { return inherited }
        return VariableResolver(declarations: custom, inherited: inherited).values()
    }

    private func resolved(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil,
                          instanceVariables: Variables = [:], includePresentationAttributes: Bool = false) -> [String: Declaration] {
        let local = cascaded(for: element, instanceRoot: instanceRoot)
        var output = local
        if includePresentationAttributes {
            if output["clip-path"] == nil, let value = element.attributes["clip-path"], !Self.mayUseVariables(value) {
                output["clip-path"] = Declaration(value: ReaderEPUBSVGClips.declarationValue(value) ?? "none",
                                                  important: false, path: chapter.reference.path)
            }
            for (property, value) in element.attributes where Self.properties.contains(property)
                && !Self.individualTransforms.contains(property) && Self.mayUseVariables(value) {
                let shorthand = property == "marker" || property == "mask" ? property : nil
                for key in Self.expandShorthand(property, value: value).keys
                    where output[key] == nil && (shorthand == nil || element.attributes[key] == nil) {
                    output[key] = Declaration(value: value, important: false, needsExpansion: true,
                                              path: chapter.reference.path, shorthand: shorthand)
                }
            }
        }
        var variables: Variables?
        for (key, declaration) in output {
            if Self.isCustomProperty(key) {
                output.removeValue(forKey: key)
                continue
            }
            guard declaration.needsExpansion else { continue }
            if variables == nil {
                variables = hasCustomProperties
                    ? computedVariables(for: element, local: local, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    : instanceVariables
            }
            var value = Self.expandVariables(declaration.value) { variables?[$0] }
            if value?.isEmpty == true { value = nil }
            if let shorthand = declaration.shorthand {
                value = value.flatMap { Self.expandShorthand(shorthand, value: $0)[key] }
                if shorthand == "inset", value == nil { value = "auto" }
                if shorthand == "margin", value == nil { value = "0" }
            }
            if key == "paint-order", let candidate = value, !Self.validPaintOrder(candidate) { value = nil }
            if key == "shape-rendering", value.map(Self.validShapeRendering) != true { value = "unset" }
            if key == "image-rendering", value.map(ReaderEPUBImageSampling.accepts) != true { value = "unset" }
            if key == "pointer-events", value.map(Self.validPointerEvents) != true { value = "unset" }
            if Self.fontFeatureProperties.contains(key),
               value.map({ Self.validFontFeatures($0, property: key) }) != true { value = "unset" }
            if ["object-fit", "object-position"].contains(key),
               value.map({ Self.validObjectPlacement($0, property: key) }) != true { value = "initial" }
            if key == "z-index", value.map(Self.validZIndex) != true { value = "auto" }
            if key == "clip-path" { value = value.flatMap(ReaderEPUBSVGClips.declarationValue) ?? "none" }
            if key == "d" { value = value.flatMap(Self.svgPathDeclaration) ?? "" }
            if value == nil, includePresentationAttributes, !Self.individualTransforms.contains(key),
               element.attributes[key] != nil || declaration.shorthand.map({ element.attributes[$0] != nil }) == true {
                value = Self.invalidPresentationValue(key)
            }
            output[key] = value.map { Declaration(value: $0, important: declaration.important, path: declaration.path) }
        }
        if let display = output["display"], display.value != "none", display.value.lowercased() == "none" {
            output["display"] = Declaration(value: "none", important: display.important, path: display.path)
        }
        return output
    }

    private static func invalidPresentationValue(_ property: String) -> String? {
        switch property {
        case "fill", "stroke": return "unset"
        case "clip-path", "mask-image", "filter", "marker-start", "marker-mid", "marker-end": return "none"
        case "opacity", "fill-opacity", "stroke-opacity": return "1"
        case "x", "y", "cx", "cy", "r", "dx", "dy", "rotate", "baseline-shift": return "0"
        case "width", "height", "rx", "ry", "dominant-baseline", "alignment-baseline": return "auto"
        case "visibility": return "visible"
        case "display": return "inline"
        case "paint-order": return "initial"
        default: return nil
        }
    }

    static func families(_ source: String) -> [String] {
        components(source[...], separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        }.filter { !$0.isEmpty }
    }

    private static let fontFeatureProperties: Set<String> = ["font-feature-settings", "font-variant-ligatures"]
    private static let ligatureTags = [
        "common-ligatures": ["liga", "clig"], "discretionary-ligatures": ["dlig"],
        "historical-ligatures": ["hlig"], "contextual": ["calt"]
    ]

    static func fontFeatures(_ source: String, property: String) -> [String: Int]? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyword = value.lowercased()
        if keyword == "normal" || keyword == "initial" { return [:] }
        if property == "font-variant-ligatures" {
            if keyword == "none" {
                return Dictionary(uniqueKeysWithValues: ligatureTags.values.joined().map { ($0, 0) })
            }
            var features: [String: Int] = [:]
            for word in words(in: value[...]) {
                let token = word.lowercased()
                let disabled = token.hasPrefix("no-")
                let name = disabled ? String(token.dropFirst(3)) : token
                guard let tags = ligatureTags[name], tags.allSatisfy({ features[$0] == nil }) else { return nil }
                for tag in tags { features[tag] = disabled ? 0 : 1 }
            }
            return features.isEmpty ? nil : features
        }
        var features: [String: Int] = [:]
        for component in components(value[...], separatedBy: ",") {
            let item = component.drop(while: \.isWhitespace)
            guard let (tag, remainder) = quotedCSSString(item), tag.utf8.count == 4,
                  tag.utf8.allSatisfy({ (0x20...0x7e).contains($0) }) else { return nil }
            let setting = remainder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch setting {
            case "", "on": features[tag] = 1
            case "off": features[tag] = 0
            default:
                guard let index = Int(setting), index >= 0 else { return nil }
                features[tag] = index
            }
        }
        return features
    }

    private static func validFontFeatures(_ value: String, property: String) -> Bool {
        ["inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) || fontFeatures(value, property: property) != nil
    }

    private static func fontFace(_ source: Substring, path: String, publication: (any ReaderReflowPublication)?) -> FontFace? {
        let declarations = parse(source, path: path,
                                 allowing: ["font-family", "font-style", "font-weight", "src", "font-feature-settings", "unicode-range"])
        guard let name = declarations["font-family"]?.value, let family = families(name).first,
              let src = declarations["src"]?.value else { return nil }
        let sources = components(src[...], separatedBy: ",").prefix(16).compactMap { component -> ReaderEPUBReference? in
            guard let address = address(in: component) else { return nil }
            return reference(address.url, from: path, publication: publication)
        }
        guard !sources.isEmpty else { return nil }
        let weight = declarations["font-weight"]?.value.lowercased() ?? "normal"
        let slant = declarations["font-style"]?.value.lowercased() ?? "normal"
        let features = declarations["font-feature-settings"].flatMap { fontFeatures($0.value, property: "font-feature-settings") } ?? [:]
        return FontFace(family: family, bold: weight == "bold" || (Int(weight) ?? 400) >= 600,
                        italic: slant == "italic" || slant.hasPrefix("oblique"), sources: sources, features: features,
                        unicodeRange: declarations["unicode-range"].flatMap { unicodeRange($0.value) })
    }

    private static func unicodeRange(_ value: String) -> CharacterSet? {
        func codePoint(_ text: Substring) -> UInt32? {
            guard (1...6).contains(text.utf8.count), text.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return UInt32(text, radix: 16)
        }
        var coverage = CharacterSet()
        for token in value.split(separator: ",", omittingEmptySubsequences: false) {
            let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard token.hasPrefix("U+") || token.hasPrefix("u+") else { return nil }
            let payload = token.dropFirst(2)
            let lower: UInt32
            let upper: UInt32
            if let wildcard = payload.firstIndex(of: "?") {
                let digits = payload[..<wildcard]
                let suffix = payload[wildcard...]
                guard payload.utf8.count <= 6, suffix.allSatisfy({ $0 == "?" }),
                      let prefix = digits.isEmpty ? 0 : codePoint(digits) else { return nil }
                let shift = suffix.utf8.count * 4
                lower = prefix << shift
                upper = lower + (1 << shift) - 1
            } else {
                let bounds = payload.split(separator: "-", omittingEmptySubsequences: false)
                guard (1...2).contains(bounds.count), let first = codePoint(bounds[0]),
                      let last = codePoint(bounds[bounds.count - 1]) else { return nil }
                lower = first
                upper = last
            }
            guard lower <= upper, upper <= 0x10ffff else { return nil }
            // Surrogate code points have no Unicode scalar, even inside a valid authored interval.
            for block: ClosedRange<UInt32> in [0...0xd7ff, 0xe000...0x10ffff] {
                let start = max(lower, block.lowerBound)
                let end = min(upper, block.upperBound)
                if start <= end, let first = Unicode.Scalar(start), let last = Unicode.Scalar(end) {
                    coverage.insert(charactersIn: first...last)
                }
            }
        }
        return coverage
    }

    private static func reference(_ url: String, from path: String, publication: (any ReaderReflowPublication)?) -> ReaderEPUBReference? {
        if let publication { return publication.styleResource(url, from: path) }
        return ReaderEPUBReference(href: url, from: path)
    }

    static func address(in source: Substring, allowQuoted: Bool = false) -> (url: String, rest: Substring)? {
        var text = source.drop(while: \.isWhitespace)
        let wrapped = text.prefix(4).lowercased() == "url("
        if wrapped { text = text.dropFirst(4).drop(while: \.isWhitespace) }
        let quoted = text.first == "\"" || text.first == "'"
        guard wrapped || (allowQuoted && quoted) else { return nil }
        let delimiter = quoted ? text.removeFirst() : ")"
        guard let end = text.firstIndex(of: delimiter), end != text.startIndex else { return nil }
        let url = text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        var rest = text[text.index(after: end)...]
        if wrapped, quoted {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.first == ")" else { return nil }
            rest = rest.dropFirst()
        }
        return url.isEmpty ? nil : (url, rest)
    }

    private static func isCustomProperty(_ name: String) -> Bool {
        name.hasPrefix("--") && name.count > 2 && name.allSatisfy(isIdentifierCharacter)
    }

    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }

    private static func mayUseVariables(_ value: String) -> Bool {
        value.range(of: "var(", options: .caseInsensitive) != nil
    }

    private struct VariableCall {
        let range: Range<String.Index>
        let name: String
        let fallback: Substring?
    }

    private static func variableCalls(in source: Substring) -> [VariableCall]? {
        var result: [VariableCall] = []
        var index = source.startIndex
        var quote: Character?
        var escaped = false
        while index < source.endIndex {
            let start = index
            let character = source[index]
            source.formIndex(after: &index)
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
                continue
            }
            if character == "'" || character == "\"" { quote = character; continue }
            guard character == "v" || character == "V" || character == "u" || character == "U",
                  start == source.startIndex || !isIdentifierCharacter(source[source.index(before: start)]) else { continue }
            let prefix = source[start...].prefix(4).lowercased()
            guard prefix == "var(" || prefix == "url(",
                  let body = source.index(start, offsetBy: 4, limitedBy: source.endIndex) else { continue }
            guard let end = endOfFunction(source[body...]) else { return nil }
            index = source.index(after: end)
            if prefix == "url(" { continue }
            let argument = source[body..<end]
            let comma = boundaries(in: argument, for: [","]).first(where: { _ in true })
            let name = argument[..<(comma ?? argument.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isCustomProperty(name), result.count < 1024 else { return nil }
            result.append(VariableCall(range: start..<index, name: name, fallback: comma.map { argument[argument.index(after: $0)...] }))
        }
        return result
    }

    private static func endOfFunction(_ source: Substring) -> String.Index? {
        var depth = 1
        var quote: Character?
        var escaped = false
        for index in source.indices {
            let character = source[index]
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" { depth += 1 }
            else if character == ")" {
                depth -= 1
                if depth == 0 { return index }
            }
        }
        return nil
    }

    private static let variableLengthLimit = 64 * 1024
    private static let variableDepthLimit = 64

    private static func expandVariables(_ value: String, depth: Int = 0, lookup: (String) -> String?) -> String? {
        guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
              let calls = variableCalls(in: value[...]) else { return nil }
        if calls.isEmpty { return value }
        var output = ""
        var length = 0
        var cursor = value.startIndex
        for call in calls {
            let literal = value[cursor..<call.range.lowerBound]
            guard let replacement = lookup(call.name) ?? call.fallback.flatMap({
                expandVariables(String($0), depth: depth + 1, lookup: lookup)
            }) else { return nil }
            length += literal.utf8.count + replacement.utf8.count + 2
            guard length <= variableLengthLimit else { return nil }
            output += literal
            // Substitution operates on tokens. Keep adjacent literals from becoming new dimensions or identifiers.
            output += " " + replacement + " "
            cursor = call.range.upperBound
        }
        let tail = value[cursor...]
        guard length + tail.utf8.count <= variableLengthLimit else { return nil }
        output += tail
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private final class VariableResolver {
        private let declarations: Variables
        private let inherited: Variables
        private var complete: Variables = [:]
        private var invalid = Set<String>()

        init(declarations: Variables, inherited: Variables) {
            self.declarations = declarations
            self.inherited = inherited
        }

        private func dependencies(_ value: Substring, depth: Int = 0) -> [String] {
            guard depth < variableDepthLimit, value.utf8.count <= variableLengthLimit,
                  let calls = variableCalls(in: value) else { return [] }
            return calls.flatMap { call in [call.name] + (call.fallback.map { dependencies($0, depth: depth + 1) } ?? []) }
        }

        func values() -> Variables {
            var stack: [String] = []
            var positions: [String: Int] = [:]
            var visited = Set<String>()
            func detectCycles(_ name: String) {
                if let position = positions[name] {
                    invalid.formUnion(stack[position...])
                    return
                }
                guard let value = declarations[name], visited.insert(name).inserted else { return }
                guard stack.count < variableDepthLimit else { invalid.insert(name); return }
                positions[name] = stack.count
                stack.append(name)
                for dependency in dependencies(value[...]) { detectCycles(dependency) }
                stack.removeLast()
                positions.removeValue(forKey: name)
            }
            let names = declarations.keys.sorted()
            for name in names { detectCycles(name) }
            var result = inherited
            for name in names { result[name] = value(for: name, depth: 0) }
            return result
        }

        private func value(for name: String, depth: Int) -> String? {
            if let value = complete[name] { return value }
            guard !invalid.contains(name), depth < variableDepthLimit else { return nil }
            guard let raw = declarations[name] else { return inherited[name] }
            let value: String?
            switch raw.lowercased() {
            case "initial": value = nil
            case "inherit", "unset", "revert", "revert-layer": value = inherited[name]
            default:
                value = expandVariables(raw, depth: depth) { [self] in self.value(for: $0, depth: depth + 1) }
            }
            if let value { complete[name] = value }
            else { invalid.insert(name) }
            return value
        }
    }

    private static func svgPathDeclaration(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "inherit": return "inherit"
        case "none", "initial", "unset", "revert", "revert-layer": return ""
        default: break
        }
        let argument: Substring
        if let first = value.first, first == "\"" || first == "'" {
            argument = value[...]
        } else {
            guard let function = filterFunction(in: value[...]), function.name == "path", function.rest.isEmpty else { return nil }
            argument = function.arguments
        }
        let quoted = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderEPUBFixedPage.supportsPathDataSize(quoted),
              let (data, rest) = quotedCSSString(quoted[...]), rest.isEmpty,
              ReaderEPUBFixedPage.path(data) != nil else { return nil }
        return data
    }

    private static func quotedCSSString(_ value: Substring) -> (String, String)? {
        guard let quote = value.unicodeScalars.first, quote == "\"" || quote == "'" else { return nil }
        var rest = value.unicodeScalars.dropFirst()
        var data = String.UnicodeScalarView()
        let newlines: Set<Unicode.Scalar> = ["\n", "\r", "\u{c}"]
        while let scalar = rest.popFirst() {
            if scalar == quote { return (String(data), String(rest)) }
            if newlines.contains(scalar) { return nil }
            guard scalar == "\\" else {
                data.append(scalar)
                continue
            }
            guard let escaped = rest.first else { return nil }
            if newlines.contains(escaped) {
                rest.removeFirst()
                if escaped == "\r", rest.first == "\n" { rest.removeFirst() }
                continue
            }
            let hex = rest.prefix(6).prefix(while: { "0123456789abcdefABCDEF".unicodeScalars.contains($0) })
            if hex.isEmpty {
                data.append(rest.removeFirst())
            } else {
                rest.removeFirst(hex.count)
                guard let codePoint = UInt32(String(hex), radix: 16), codePoint != 0,
                      let decoded = Unicode.Scalar(codePoint) else { return nil }
                if let next = rest.first, next == " " || next == "\t" || newlines.contains(next) {
                    rest.removeFirst()
                    if next == "\r", rest.first == "\n" { rest.removeFirst() }
                }
                data.append(decoded)
            }
        }
        return nil
    }

    private static func validPaintOrder(_ value: String) -> Bool {
        ["inherit", "initial", "unset", "revert"].contains(value) || ReaderEPUBFixedPage.Vector.PaintOperation.order(value) != nil
    }

    private static func validShapeRendering(_ value: String) -> Bool {
        ["auto", "optimizespeed", "crispedges", "geometricprecision",
         "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    private static func validPointerEvents(_ value: String) -> Bool {
        let value = value.lowercased()
        return ReaderEPUBFixedPage.SVGPointerEvents(rawValue: value) != nil
            || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value)
    }

    private static func validObjectPlacement(_ value: String, property: String) -> Bool {
        if ["initial", "inherit", "unset", "revert", "revert-layer"].contains(value.lowercased()) { return true }
        if property == "object-fit" { return ReaderEPUBFixedPage.ObjectFit(rawValue: value.lowercased()) != nil }
        return ReaderEPUBMaskImage.Position.parse(value, forBasicShape: true) != nil
    }

    private static func validZIndex(_ value: String) -> Bool {
        Int(value) != nil || ["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    // CSS composes these properties before the existing transform function list.
    private static let individualTransforms = ["translate", "rotate", "scale"]
    private static let transformKeywords: Set<String> = ["none", "inherit", "initial", "unset", "revert", "revert-layer"]

    private static func transformFunction(_ value: String, property: String) -> String? {
        guard value.utf8.count <= 16_384 else { return nil }
        let parts = words(in: value[...])
        switch property {
        case "translate":
            guard (1...3).contains(parts.count),
                  parts.allSatisfy({ ReaderEPUBCSSMeasurement(String($0), allowsViewportUnits: true) != nil }),
                  parts.count != 3 || !parts[2].contains("%") else { return nil }
            let function = parts.count == 3 ? "translate3d" : "translate"
            return "\(function)(\(parts.joined(separator: ", ")))"
        case "rotate":
            func angle(_ part: Substring) -> CGFloat? {
                if Double(part) == 0 { return 0 }
                return ReaderEPUBCSSMeasurement(String(part), dimension: .angle)?.resolve(relative: 0, em: 0)
            }
            func rotation(_ axis: ArraySlice<Substring>, by radians: CGFloat) -> String? {
                if axis.isEmpty { return "rotate(\(radians)rad)" }
                if axis.count == 1, let keyword = axis.first?.lowercased(), ["x", "y", "z"].contains(keyword) {
                    return "rotate\(keyword)(\(radians)rad)"
                }
                let vector = axis.compactMap { ReaderEPUBCSSMeasurement(String($0), dimension: .number)?.resolve(relative: 0, em: 0) }
                guard axis.count == 3, vector.count == 3 else { return nil }
                if vector[0] == 0, vector[1] == 0 {
                    let turn = vector[2] == 0 ? 0 : vector[2] < 0 ? -radians : radians
                    return "rotate(\(turn)rad)"
                }
                return "rotate3d(\(vector[0]), \(vector[1]), \(vector[2]), \(radians)rad)"
            }
            guard [1, 2, 4].contains(parts.count) else { return nil }
            return parts.last.flatMap(angle).flatMap { rotation(parts.dropLast(), by: $0) }
                ?? parts.first.flatMap(angle).flatMap { rotation(parts.dropFirst(), by: $0) }
        case "scale":
            let values = parts.compactMap { ReaderEPUBCSSMeasurement.numberOrPercentage(String($0)) }
            guard (1...3).contains(parts.count), values.count == parts.count else { return nil }
            if values.count == 3, values[2] != 1 { return "scale3d(\(values[0]), \(values[1]), \(values[2]))" }
            return "scale(\(values[0]), \(values[values.count == 1 ? 0 : 1]))"
        default:
            return nil
        }
    }

    private static func expandShorthand(_ property: String, value: String) -> [String: String] {
        if ReaderEPUBFlexLayout.shorthands.contains(property) {
            return ReaderEPUBFlexLayout.abbreviation(property, value: value, pending: mayUseVariables(value))
        }
        if ReaderEPUBGridLayout.shorthands.contains(property) {
            return ReaderEPUBGridLayout.abbreviation(property, value: value, pending: mayUseVariables(value))
        }
        switch property {
        case "inset", "margin":
            let sides = ReaderEPUBBoxBorder.Side.allCases.map { property == "margin" ? "margin-\($0.rawValue)" : $0.rawValue }
            if mayUseVariables(value) { return Dictionary(uniqueKeysWithValues: sides.map { ($0, value) }) }
            let insets = words(in: value[...]).map { $0.lowercased() }
            if insets.count == 1, ["inherit", "initial", "unset", "revert", "revert-layer"].contains(insets[0]) {
                return Dictionary(uniqueKeysWithValues: sides.map { ($0, insets[0]) })
            }
            guard (1...4).contains(insets.count),
                  insets.allSatisfy({ $0 == "auto" || ReaderEPUBCSSMeasurement($0, allowsViewportUnits: true) != nil }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: zip(sides, ReaderEPUBBoxCorners.expand(insets)))
        case "mask":
            return ReaderEPUBSVGMasks.shorthand(value)
                ?? ["mask-image": value, "mask-mode": "match-source", "mask-composite": "add", "mask-position": "0% 0%",
                    "mask-size": "auto", "mask-repeat": "repeat", "mask-origin": "border-box", "mask-clip": "border-box"]
        case "marker":
            return Dictionary(uniqueKeysWithValues: ReaderEPUBSVGMarkers.properties.map { ($0, value) })
        case "border-radius":
            return ReaderEPUBBoxCorners.declarations(value)
        case "background":
            return ReaderEPUBCSSBackground.declarations(value)
        default:
            return ReaderEPUBBoxBorder.expand(property, value: value) ?? [property: value]
        }
    }

    private static func parse(_ source: Substring, path: String, allowing properties: Set<String> = properties) -> [String: Declaration] {
        var result: [String: Declaration] = [:]
        for entry in components(source, separatedBy: ";") {
            let pair = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let name = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let custom = isCustomProperty(name)
            let property = switch custom ? name : name.lowercased() {
            case "-webkit-transform": "transform"
            case "-webkit-transform-origin": "transform-origin"
            case "-webkit-box-shadow": "box-shadow"
            case let prefixed where prefixed.hasPrefix("-webkit-")
                && ReaderEPUBFlexLayout.properties.contains(String(prefixed.dropFirst("-webkit-".count))):
                String(prefixed.dropFirst("-webkit-".count))
            case let standard: standard
            }
            guard custom || properties.contains(property) else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let important = value.lowercased().hasSuffix("!important")
            if important { value = value.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard custom || !value.isEmpty else { continue }
            let usesVariables = mayUseVariables(value)
            if property == "d", !usesVariables {
                guard let pathData = svgPathDeclaration(value) else { continue }
                value = pathData
            }
            if property == "clip-path", !usesVariables {
                guard let clip = ReaderEPUBSVGClips.declarationValue(value) else { continue }
                value = clip
            }
            if property == "paint-order", !usesVariables, !validPaintOrder(value) { continue }
            if property == "shape-rendering", !usesVariables, !validShapeRendering(value) { continue }
            if property == "image-rendering", !usesVariables, !ReaderEPUBImageSampling.accepts(value) { continue }
            if property == "pointer-events", !usesVariables, !validPointerEvents(value) { continue }
            if property == "unicode-range", unicodeRange(value) == nil { continue }
            if fontFeatureProperties.contains(property), !usesVariables, !validFontFeatures(value, property: property) { continue }
            if ["object-fit", "object-position"].contains(property), !usesVariables,
               !validObjectPlacement(value, property: property) { continue }
            if property == "z-index", !usesVariables, !validZIndex(value) { continue }
            if individualTransforms.contains(property), !usesVariables,
               !transformKeywords.contains(value.lowercased()), transformFunction(value, property: property) == nil { continue }
            if property == "box-shadow", !usesVariables, !ReaderEPUBBoxShadow.supports(value) { continue }
            if ["mix-blend-mode", "isolation"].contains(property), !usesVariables,
               !validCompositingValue(value, property: property) { continue }
            if property.hasPrefix("background-"), !usesVariables, !ReaderEPUBCSSBackground.supports(property, value) { continue }
            if ["margin-top", "margin-right", "margin-bottom", "margin-left"].contains(property), !usesVariables,
               !["auto", "inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()),
               ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true) == nil { continue }
            let pending = usesVariables && (property == "mask" || property == "marker" || property == "inset" || property == "margin"
                || property == "border-radius" || property == "background" || ReaderEPUBBoxBorder.isShorthand(property)
                || ReaderEPUBFlexLayout.shorthands.contains(property) || ReaderEPUBGridLayout.shorthands.contains(property))
            for (key, component) in expandShorthand(property, value: value) {
                let needsExpansion = pending || (component == value ? usesVariables : mayUseVariables(component))
                let declaration = Declaration(value: pending ? value : component, important: important,
                                              needsExpansion: needsExpansion, path: path, shorthand: pending ? property : nil)
                result[key] = result[key].map { preferred($0, declaration) } ?? declaration
            }
        }
        return result
    }

    static func components(_ source: Substring, separatedBy separator: Character, skippingBrackets: Bool = false) -> [Substring] {
        var start = source.startIndex
        var components: [Substring] = []
        for index in boundaries(in: source, for: [separator], skippingBrackets: skippingBrackets) {
            components.append(source[start..<index])
            start = source.index(after: index)
        }
        components.append(source[start...])
        return components
    }

    static func words(in source: Substring) -> [Substring] {
        var start = source.startIndex
        var words: [Substring] = []
        for index in boundaries(in: source, for: [" ", "\t", "\r", "\n", "\r\n", "\u{000C}"]) {
            if start < index { words.append(source[start..<index]) }
            start = source.index(after: index)
        }
        if start < source.endIndex { words.append(source[start...]) }
        return words
    }

    private static func isCSSWhitespace(_ character: Character) -> Bool {
        switch character {
        case " ", "\t", "\n", "\r", "\r\n", "\u{c}": return true
        default: return false
        }
    }

    private static func boundaries(in source: Substring, for separators: Set<Character>,
                                   skippingBrackets: Bool = false) -> some Sequence<String.Index> {
        var depth = 0
        var bracketDepth = 0
        var quote: Character?
        var escaped = false
        var iterator = source.indices.makeIterator()
        return AnyIterator {
            while let index = iterator.next() {
                let character = source[index]
                if escaped { escaped = false; continue }
                if character == "\\" { escaped = true; continue }
                if let active = quote {
                    if character == active { quote = nil }
                } else if character == "\"" || character == "'" {
                    quote = character
                } else if character == "(" {
                    depth += 1
                } else if character == ")" {
                    depth = max(0, depth - 1)
                } else if skippingBrackets, character == "[" {
                    bracketDepth += 1
                } else if skippingBrackets, character == "]" {
                    bracketDepth = max(0, bracketDepth - 1)
                } else if depth == 0, bracketDepth == 0, separators.contains(character) {
                    return index
                }
            }
            return nil
        }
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
