import Foundation
import GraphicsCore

public struct CSSCascade: Sendable {
    private struct Rule: Sendable {
        let selector: CSSSyntax.Selector
        let order: Int
        let origin: CSSOrigin
        let source: String
        let declarations: [CSSSyntax.Declaration]
    }

    private let profile: CSSProfile
    private let indexed: [String: [Rule]]
    private let faces: [CSSFontFaceRule]
    public var activeFontFaces: [CSSFontFaceRule] { faces }

    public init(sheets: [CSSSheet], profile: CSSProfile, viewport: Size2D) throws {
        try Task.checkCancellation()
        guard viewport.width > 0, viewport.height > 0, viewport.width.isFinite, viewport.height.isFinite else {
            throw CSSError.invalidEnvironment
        }
        guard sheets.count <= 256 else { throw CSSError.limitExceeded }
        let media = CSSSyntax.Media(viewport: viewport)
        var index: [String: [Rule]] = [:]
        var fonts: [CSSFontFaceRule] = []
        var order = 0
        for sheet in sheets {
            try sheet.active(media) { rule in
                try Task.checkCancellation()
                if let face = rule.face {
                    guard fonts.count < 256 else { throw CSSError.limitExceeded }
                    fonts.append(face)
                }
                for selector in rule.selectors {
                    guard order < 16_384 else { throw CSSError.limitExceeded }
                    index[selector.key, default: []].append(Rule(selector: selector, order: order,
                        origin: sheet.origin, source: rule.source, declarations: rule.declarations))
                    order += 1
                }
            }
        }
        self.profile = profile
        indexed = index
        faces = fonts
    }

    public func style<T: CSSElementTree>(for id: T.ID, in tree: T,
        inheriting parent: CSSComputedStyle? = nil) throws -> CSSComputedStyle {
        try Task.checkCancellation()
        let view = TreeView(tree)
        let context = view.context(foldNames: profile == .xhtml)
        var winners: [String: Candidate] = [:]
        func apply(_ declarations: [CSSSyntax.Declaration], source: String, origin: CSSOrigin,
                   order: Int, specificity: CSSSyntax.Specificity = .init(), inline: Bool = false) throws {
            for declaration in declarations {
                guard context.spend(1 + declaration.value.utf8.count / 32) else {
                    try Task.checkCancellation()
                    throw CSSError.limitExceeded
                }
                let priority = Priority(origin: origin, important: declaration.important, inline: inline,
                                        specificity: specificity, order: order)
                func offer(_ key: String, _ value: CSSSyntax.Declaration) {
                    if let winner = winners[key], priority < winner.priority { return }
                    winners[key] = Candidate(priority: priority, declaration: value, source: source)
                }
                if CSSSyntax.shorthandKeys[declaration.name] != nil,
                   !CSSSyntax.mayUseVariables(declaration.value), !CSSSyntax.wide(declaration.value) {
                    // Invalid literal shorthands must not erase an earlier valid declaration.
                    for (key, value) in CSSSyntax.longhands(declaration.name, declaration.value) {
                        offer(key, .init(name: key, value: value, important: declaration.important, offset: declaration.offset))
                    }
                } else {
                    for key in Properties.targets(declaration.name) { offer(key, declaration) }
                }
            }
        }

        if profile == .svg {
            let attributes = tree.presentation(id)
            guard attributes.count <= 4096 else { throw CSSError.limitExceeded }
            for key in attributes.keys.sorted() {
                guard let value = attributes[key], !key.hasPrefix("--"), !value.isEmpty else { continue }
                try apply([.init(name: key, value: value, important: false, offset: 0)],
                          source: "", origin: .author, order: -1)
            }
        }
        let matching = try context.matching(id, indexed: indexed, selector: \.selector, order: \.order)
        guard view.remaining >= 0 else { throw CSSError.limitExceeded }
        for rule in matching {
            try apply(rule.declarations, source: rule.source, origin: rule.origin,
                      order: rule.order, specificity: rule.selector.specificity)
        }
        if let style = tree.attribute("style", namespace: nil, of: id) {
            guard style.utf8.count <= 65_536 else { throw CSSError.limitExceeded }
            try CSSSheet.checkDepth(style)
            try apply(CSSSyntax.declarations(style[...]), source: "", origin: .author, order: Int.max, inline: true)
        }
        let result = try Properties.compute(winners, parent: parent)
        try Task.checkCancellation()
        return result
    }
}

private struct Priority: Comparable {
    let origin: CSSOrigin
    let important: Bool
    let inline: Bool
    let specificity: CSSSyntax.Specificity
    let order: Int

    private var rank: Int {
        let value = switch origin { case .userAgent: 0; case .user: 1; case .author: 2 }
        return important ? 5 - value : value
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.rank, lhs.inline ? 1 : 0, lhs.specificity, lhs.order)
            < (rhs.rank, rhs.inline ? 1 : 0, rhs.specificity, rhs.order)
    }
}

private struct Candidate {
    let priority: Priority
    let declaration: CSSSyntax.Declaration
    let source: String
}

// Created once for a style query. Sibling scans never re-read the host for each combinator.
private final class TreeView<T: CSSElementTree> {
    typealias ID = T.ID
    let tree: T
    var remaining = 100_000
    private var groups: [ID: [ID]] = [:]
    private var indices: [ID: Int] = [:]
    private var typed: [ID: (Int, Int)] = [:]
    init(_ tree: T) { self.tree = tree }

    func attribute(_ id: ID, _ name: String, _ uri: String?) -> String? {
        if let value = tree.attribute(name, namespace: uri, of: id) { return value }
        if name == "id", uri == nil {
            return tree.attribute("id", namespace: "http://www.w3.org/XML/1998/namespace", of: id)
        }
        return nil
    }

    func children(_ id: ID) -> [ID] {
        if let cached = groups[id] { return cached }
        let children = tree.children(id)
        remaining -= children.count
        guard remaining >= 0 else { return [] }
        for (index, child) in children.enumerated() { indices[child] = index }
        groups[id] = children
        return children
    }

    func previous(_ id: ID) -> ID? {
        guard let parent = tree.parent(id) else { return nil }
        let siblings = children(parent)
        guard let index = indices[id], index > 0, index < siblings.count else { return nil }
        return siblings[index-1]
    }

    func position(_ id: ID, _ ofType: Bool) -> (Int, Int)? {
        guard let parent = tree.parent(id) else { return (1, 1) }
        let siblings = children(parent)
        guard let index = indices[id] else { return nil }
        if !ofType { return (index+1, siblings.count) }
        if let cached = typed[id] { return cached }
        remaining -= siblings.count
        guard remaining >= 0 else { return nil }
        let name = tree.name(id)
        let matching = siblings.filter { tree.name($0) == name }
        for (index, child) in matching.enumerated() { typed[child] = (index+1, matching.count) }
        return typed[id]
    }

    func language(_ id: ID) -> String? {
        var node: ID? = id
        while let current = node {
            remaining -= 1
            guard remaining >= 0, !Task.isCancelled else { return nil }
            if let lang = tree.attribute("lang", namespace: "http://www.w3.org/XML/1998/namespace", of: current)
                ?? tree.attribute("lang", namespace: nil, of: current) { return lang }
            node = tree.parent(current)
        }
        return nil
    }

    func context(foldNames: Bool) -> CSSSyntax.Match<ID> {
        CSSSyntax.Match(cache: .init(), name: tree.name, attribute: attribute,
            anyAttribute: { [tree] id, name in
                [nil, "*"].compactMap { tree.attribute(name, namespace: $0, of: id) }
            }, parent: tree.parent, previous: previous, children: children, position: position,
            language: language, cacheKey: { _ in nil }, root: { [tree] in tree.parent($0) == nil },
            foldNames: foldNames)
    }
}

private enum Properties {
    static let inherited: Set<String> = [
        "color", "font-family", "font-style", "font-size", "font-weight", "font-stretch", "font-variant",
        "font-feature-settings", "font-variation-settings", "font-variant-ligatures", "text-underline-offset", "line-height", "letter-spacing", "word-spacing",
        "text-align", "text-indent", "text-transform", "white-space", "direction", "writing-mode", "visibility",
        "list-style-type", "list-style-image", "list-style-position", "cursor", "pointer-events",
        "fill", "fill-opacity", "fill-rule", "stroke", "stroke-width", "stroke-opacity", "stroke-linecap",
        "stroke-linejoin", "stroke-dasharray", "stroke-dashoffset", "stroke-miterlimit", "text-anchor",
        "marker-start", "marker-mid", "marker-end", "paint-order", "color-interpolation", "clip-rule"
    ]
    static let initial: [String: String] = [
        "color": "black", "fill": "black", "stroke": "none", "stroke-width": "1px",
        "fill-opacity": "1", "stroke-opacity": "1", "opacity": "1", "fill-rule": "nonzero",
        "visibility": "visible", "display": "inline", "position": "static", "direction": "ltr",
        "font-size": "medium", "font-family": "serif", "font-weight": "normal", "font-style": "normal",
        "font-stretch": "normal", "font-variant": "normal", "line-height": "normal", "white-space": "normal",
        "letter-spacing": "normal", "word-spacing": "normal", "text-align": "start", "text-indent": "0px",
        "background-color": "transparent", "background-image": "none", "overflow-x": "visible",
        "overflow-y": "visible", "width": "auto", "height": "auto", "min-width": "auto", "min-height": "auto",
        "max-width": "none", "max-height": "none", "top": "auto", "left": "auto", "right": "auto", "bottom": "auto"
    ]
    static let edges = ["top", "right", "bottom", "left"]

    static func targets(_ name: String) -> [String] {
        if let keys = CSSSyntax.shorthandKeys[name] { return keys }
        switch name {
        case "margin", "padding": return edges.map { "\(name)-\($0)" }
        case "inset": return edges
        case "overflow": return ["overflow-x", "overflow-y"]
        case "gap": return ["row-gap", "column-gap"]
        case "marker": return ["marker-start", "marker-mid", "marker-end"]
        default: return [name]
        }
    }

    private static func component(_ tokens: String, from name: String, key: String) -> String? {
        if name == key || name == "marker" { return tokens }
        let keys = targets(name)
        let words = CSSSyntax.words(in: tokens[...])
        guard let i = keys.firstIndex(of: key), CSSSyntax.validComponents(words, limit: keys.count) else { return nil }
        let index = i < words.count ? i : (i == 3 && words.count > 1 ? 1 : 0)
        return String(words[index])
    }

    static func defaultValue(_ name: String) -> String? {
        if name.hasPrefix("margin-") || name.hasPrefix("padding-") { return "0px" }
        if let value = CSSSyntax.defaults[name] { return value }
        return initial[name]
    }

    static func compute(_ candidates: [String: Candidate], parent: CSSComputedStyle?) throws -> CSSComputedStyle {
        let previous = parent?.values ?? [:]
        var output = previous.filter { inherited.contains($0.key) || $0.key.hasPrefix("--") }
        let custom = candidates.filter { $0.key.hasPrefix("--") }
        let variables = try CSSSyntax.checkedVariables(custom.mapValues { $0.declaration.value },
            inheriting: previous.filter { $0.key.hasPrefix("--") }.mapValues(\.tokens))
        var bytes = 0
        for (key, item) in custom {
            guard let value = variables[key] else { output[key] = nil; continue }
            bytes += value.utf8.count
            guard bytes <= 2_097_152 else { throw CSSError.limitExceeded }
            if !["inherit", "unset"].contains(item.declaration.value.lowercased()) {
                output[key] = (value, item.source)
            }
        }
        var inheritedKeys = Set(output.keys.filter { inherited.contains($0) })
        var expanded: [String: [String: [String: String]]] = [:]
        for (key, item) in candidates where !key.hasPrefix("--") {
            try Task.checkCancellation()
            let raw = item.declaration
            let tokens: String
            if let targets = CSSSyntax.shorthandKeys[raw.name] {
                // A pending shorthand competes per longhand, but substitutes var() only once.
                if expanded[raw.name]?[raw.value] == nil {
                    let value = CSSSyntax.expandVariables(raw.value) { variables[$0] } ?? "unset"
                    let parts = CSSSyntax.wide(value)
                        ? Dictionary(uniqueKeysWithValues: targets.map { ($0, value) })
                        : CSSSyntax.longhands(raw.name, value)
                    expanded[raw.name, default: [:]][raw.value] = parts
                }
                tokens = expanded[raw.name]?[raw.value]?[key] ?? "unset"
            } else {
                tokens = CSSSyntax.expandVariables(raw.value) { variables[$0] }
                    .flatMap { component($0, from: raw.name, key: key) } ?? "unset"
            }
            bytes += tokens.utf8.count
            guard bytes <= 2_097_152 else { throw CSSError.limitExceeded }
            let keyword = tokens.lowercased()
            let inherit = keyword == "inherit" || (keyword == "unset" && inherited.contains(key))
                || (key == "color" && keyword == "currentcolor")
            if inherit && parent != nil { inheritedKeys.insert(key) }
            else { inheritedKeys.remove(key) }
            if inherit, let inherited = previous[key] {
                output[key] = inherited
            } else if inherit || keyword == "initial" || keyword == "unset" {
                output[key] = defaultValue(key).map { ($0, item.source) }
            } else {
                output[key] = (tokens, item.source)
            }
        }
        if output["color"] == nil { output["color"] = ("black", "") }
        var result = CSSComputedStyle(values: output)
        result.inheritedKeys = inheritedKeys
        if let parent, !["inline-block", "inline-table", "inline-flex", "inline-grid"].contains(output["display"]?.tokens.lowercased()) {
            result.ancestorDecorations = parent.ancestorDecorations
            if var layer = parent.decorationTokens {
                // currentColor belongs to the element that started the decoration.
                if CSSColorParser.isCurrent(layer["text-decoration-color"]) {
                    layer["text-decoration-color"] = parent["color"]?.tokens ?? "black"
                }
                guard result.ancestorDecorations.count < 256 else { throw CSSError.limitExceeded }
                result.ancestorDecorations.append(layer)
            }
        }
        return result
    }
}
