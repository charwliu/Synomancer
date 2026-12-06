import Foundation

/// Applies the typography declarations understood by the native layout. Rules and URLs remain data.
struct ReaderEPUBCSS {
    struct FontFace {
        let family: String
        let bold: Bool
        let italic: Bool
        let sources: [ReaderEPUBReference]
    }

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

        func matches(_ element: ReaderEPUBChapter.Element, in chapter: ReaderEPUBChapter, instanceRoot: [Int]?) -> Bool {
            guard let last = terms.last, last.matches(element) else { return false }
            if direct.isEmpty { return true }
            var path = element.path
            var ancestors = [element]
            while !path.isEmpty, path != instanceRoot {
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
        "text-combine-upright", "-epub-text-combine", "-webkit-text-combine",
        "text-decoration", "text-decoration-line", "color", "position", "top", "right", "bottom", "left", "width", "min-width",
        "max-width", "height", "max-height", "column-span",
        "display", "visibility", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left",
        "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "z-index", "box-sizing",
        "background", "background-color", "background-image", "background-size", "background-position", "background-repeat",
        "fill", "stroke", "stroke-width", "fill-rule", "marker", "marker-start", "marker-mid", "marker-end",
        "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        "paint-order", "vector-effect",
        "transform", "float", "clip-path", "filter", "opacity", "overflow",
        "text-anchor", "fill-opacity", "stroke-opacity", "dominant-baseline", "alignment-baseline", "baseline-shift",
        "stop-color", "stop-opacity", "color-interpolation", "color-interpolation-filters", "flood-color", "flood-opacity",
        "clip-rule", "mask", "mask-image", "mask-mode", "mask-type", "mask-composite",
        "mask-position", "mask-size", "mask-repeat", "mask-origin", "mask-clip",
        "inline-size", "shape-inside", "shape-subtract", "white-space", "x", "y", "dx", "dy", "rotate"]

    private let chapter: ReaderEPUBChapter
    private let publication: (any ReaderReflowPublication)?
    private let indexed: [String: [Rule]]
    let fontFaces: [FontFace]

    init(chapter: ReaderEPUBChapter, publication: any ReaderReflowPublication) {
        var loader = Stylesheets(publication: publication)
        let sheets = loader.read(chapter)
        self.init(sources: sheets.map(\.css), chapter: chapter, paths: sheets.map(\.path), publication: publication)
    }

    init(embeddedSVG chapter: ReaderEPUBChapter) {
        var loader = Stylesheets(publication: nil)
        let sheets = loader.read(chapter)
        self.init(sources: sheets.map(\.css), chapter: chapter, paths: sheets.map(\.path))
    }

    init(sources: [String], chapter: ReaderEPUBChapter, paths: [String] = [], publication: (any ReaderReflowPublication)? = nil) {
        self.chapter = chapter
        self.publication = publication
        var indexed: [String: [Rule]] = [:]
        var faces: [FontFace] = []
        var order = 0
        for (index, source) in sources.enumerated() {
            let path = index < paths.count ? paths[index] : chapter.reference.path
            let css = Self.withoutComments(source)
            var remainder = css[...]
            while order < 4096, let opening = remainder.firstIndex(of: "{") {
                let selectors = remainder[..<opening].trimmingCharacters(in: .whitespacesAndNewlines)
                remainder = remainder[remainder.index(after: opening)...]
                guard let closing = Self.endOfBlock(remainder) else { break }
                let declarations = remainder[..<closing]
                remainder = remainder[remainder.index(after: closing)...]
                // An at-rule without a block (for example @charset) may precede a normal rule.
                let selectorList = selectors.split(separator: ";").last ?? ""
                if selectorList.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "@font-face" {
                    if faces.count < 256, let face = Self.fontFace(declarations, path: path, publication: publication) { faces.append(face) }
                    continue
                }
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
        self.fontFaces = faces
    }

    private struct Stylesheets {
        let publication: (any ReaderReflowPublication)?
        private var sheets: [(css: String, path: String)] = []
        private var active: Set<String> = []
        private var remainingBytes = 2 * 1024 * 1024
        private var remainingSheets = 128
        private var available: Bool { remainingSheets > 0 && remainingBytes > 0 && !Task.isCancelled }
        private var sheetLimit: Int { min(remainingBytes, 512 * 1024) }

        init(publication: (any ReaderReflowPublication)?) { self.publication = publication }

        mutating func read(_ chapter: ReaderEPUBChapter) -> [(css: String, path: String)] {
            for sheet in chapter.stylesheets where available {
                switch sheet {
                case let .embedded(css, media) where ReaderEPUBCSS.isScreen(media):
                    remainingSheets -= 1
                    add(css, path: chapter.reference.path, depth: 0)
                case let .resource(reference, media) where ReaderEPUBCSS.isScreen(media):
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
            guard let css = try? publication.stylesheet(for: reference, limit: sheetLimit) else { return }
            add(css, path: reference.path, depth: depth)
        }

        private mutating func add(_ css: String, path: String, depth: Int) {
            let size = css.utf8.count
            guard size <= sheetLimit else { return }
            remainingBytes -= size
            let leading = ReaderEPUBCSS.imports(in: ReaderEPUBCSS.withoutComments(css))
            for item in leading.references where available {
                if let reference = publication?.styleResource(item, from: path) { addResource(reference, depth: depth + 1) }
            }
            sheets.append((leading.body, path))
        }
    }

    private static func imports(in css: String) -> (references: [String], body: String) {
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
               isScreen(String(address.rest).trimmingCharacters(in: .whitespacesAndNewlines)) {
                references.append(address.url)
            }
        }
        return (references, String(text))
    }

    private static func withoutComments(_ css: String) -> String {
        css.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: "", options: .regularExpression)
    }

    private static func isScreen(_ media: String?) -> Bool {
        guard let media, !media.isEmpty else { return true }
        return media.lowercased().split(separator: ",").contains {
            let type = $0.split(whereSeparator: \.isWhitespace)
            return type == ["all"] || type == ["screen"] || type == ["only", "screen"] || type == ["only", "all"]
        }
    }

    func declarations(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
        resolved(for: element, instanceRoot: instanceRoot).mapValues(\.value)
    }

    func svgDeclarations(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil) -> [String: String] {
        let declarations = resolved(for: element, instanceRoot: instanceRoot)
        var values = declarations.mapValues(\.value)
        func rebase(_ value: Substring, from path: String) -> String {
            guard let address = Self.address(in: value), !address.url.hasPrefix("#") else { return String(value) }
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
                values[key] = Self.components(value, separatedBy: ",").map { rebase($0, from: declaration.path) }.joined(separator: ",")
            } else {
                values[key] = rebase(value, from: declaration.path)
            }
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

    func background(for element: ReaderEPUBChapter.Element) -> ReaderEPUBReference? {
        let values = resolved(for: element)
        guard let declaration = values["background-image"] ?? values["background"],
              let start = declaration.value.range(of: "url(", options: .caseInsensitive)?.lowerBound,
              let address = Self.address(in: declaration.value[start...]) else { return nil }
        return Self.reference(address.url, from: declaration.path, publication: publication)
    }

    private func resolved(for element: ReaderEPUBChapter.Element, instanceRoot: [Int]? = nil) -> [String: Declaration] {
        let classKeys = element.attributes["class"]?.split(whereSeparator: \.isWhitespace).map { ".\($0)" } ?? []
        var keys = Set(classKeys + ["*", element.name])
        if let id = element.id { keys.insert("#\(id)") }
        let matching = keys.flatMap { indexed[$0] ?? [] }.filter {
            $0.selector.matches(element, in: chapter, instanceRoot: instanceRoot)
        }.sorted {
            ($0.specificity, $0.order) < ($1.specificity, $1.order)
        }
        var result: [String: Declaration] = [:]
        for rule in matching { result.merge(rule.declarations, uniquingKeysWith: Self.preferred) }
        if let style = element.attributes["style"] {
            result.merge(Self.parse(style[...], path: chapter.reference.path), uniquingKeysWith: Self.preferred)
        }
        return result
    }

    static func families(_ source: String) -> [String] {
        components(source[...], separatedBy: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        }.filter { !$0.isEmpty }
    }

    private static func fontFace(_ source: Substring, path: String, publication: (any ReaderReflowPublication)?) -> FontFace? {
        let declarations = parse(source, path: path, allowing: ["font-family", "font-style", "font-weight", "src"])
        guard let name = declarations["font-family"]?.value, let family = families(name).first,
              let src = declarations["src"]?.value else { return nil }
        let sources = components(src[...], separatedBy: ",").prefix(16).compactMap { component -> ReaderEPUBReference? in
            guard let address = address(in: component) else { return nil }
            return reference(address.url, from: path, publication: publication)
        }
        guard !sources.isEmpty else { return nil }
        let weight = declarations["font-weight"]?.value.lowercased() ?? "normal"
        let slant = declarations["font-style"]?.value.lowercased() ?? "normal"
        return FontFace(family: family, bold: weight == "bold" || (Int(weight) ?? 400) >= 600,
                        italic: slant == "italic" || slant.hasPrefix("oblique"), sources: sources)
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

    private static func parse(_ source: Substring, path: String, allowing properties: Set<String> = properties) -> [String: Declaration] {
        var result: [String: Declaration] = [:]
        for entry in components(source, separatedBy: ";") {
            let pair = entry.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let property = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard properties.contains(property) else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let important = value.lowercased().hasSuffix("!important")
            if important { value = value.dropLast("!important".count).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard !value.isEmpty else { continue }
            if property == "paint-order", !["inherit", "initial", "unset", "revert"].contains(value),
               ReaderEPUBFixedPage.Vector.PaintOperation.order(value) == nil { continue }
            let values: [String: String]
            if property == "mask" {
                values = ReaderEPUBSVGMasks.shorthand(value)
                    ?? ["mask-image": value, "mask-mode": "match-source", "mask-composite": "add", "mask-position": "0% 0%",
                        "mask-size": "auto", "mask-repeat": "repeat", "mask-origin": "border-box", "mask-clip": "border-box"]
            } else if property == "marker" {
                values = Dictionary(uniqueKeysWithValues: ReaderEPUBSVGMarkers.properties.map { ($0, value) })
            } else {
                values = [property: value]
            }
            for (key, value) in values {
                let declaration = Declaration(value: value, important: important, path: path)
                result[key] = result[key].map { preferred($0, declaration) } ?? declaration
            }
        }
        return result
    }

    static func components(_ source: Substring, separatedBy separator: Character) -> [Substring] {
        var start = source.startIndex
        var components: [Substring] = []
        for index in boundaries(in: source, for: [separator]) {
            components.append(source[start..<index])
            start = source.index(after: index)
        }
        components.append(source[start...])
        return components
    }

    static func words(in source: Substring) -> [Substring] {
        var start = source.startIndex
        var words: [Substring] = []
        for index in boundaries(in: source, for: [" ", "\t", "\r", "\n", "\u{000C}"]) {
            if start < index { words.append(source[start..<index]) }
            start = source.index(after: index)
        }
        if start < source.endIndex { words.append(source[start...]) }
        return words
    }

    private static func boundaries(in source: Substring, for separators: Set<Character>) -> some Sequence<String.Index> {
        var depth = 0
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
                } else if depth == 0, separators.contains(character) {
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
