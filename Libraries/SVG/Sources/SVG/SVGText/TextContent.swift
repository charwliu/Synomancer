import Foundation
import GraphicsCore
@_spi(Values) import CSS

struct TextPart {
    var range: Range<Int>
    let node: Int
    let style: CSSComputedStyle
    let font: FontRequest
    let pathID: Int?
    let link: String?
}

struct CharacterPosition {
    var x, y, dx, dy, radians: Double?
}

private struct PositionList {
    let x, y, dx, dy, rotation: [Double]
    let start: Int

    init(_ node: Element, user: Size2D, start: Int) throws {
        func lengths(_ key: String, _ basis: Double) throws -> [Double] {
            let tokens = (node.attributes[key] ?? "").split { $0.isWhitespace || $0 == "," }
            guard tokens.count <= 100_000 else { throw SVGError.limitExceeded }
            return try tokens.map { try svgLength(String($0), basis: basis, viewport: user) }
        }
        self.start = start
        x = try lengths("x", user.width)
        y = try lengths("y", user.height)
        dx = try lengths("dx", user.width)
        dy = try lengths("dy", user.height)
        rotation = try svgNumbers(node.attributes["rotate"] ?? "", limit: 100_000)
    }

    func apply(_ offset: Int, to pos: inout CharacterPosition) {
        let i = offset - start
        if i < x.count { pos.x = x[i] }
        if i < y.count { pos.y = y[i] }
        if i < dx.count { pos.dx = dx[i] }
        if i < dy.count { pos.dy = dy[i] }
        if !rotation.isEmpty { pos.radians = rotation[min(i, rotation.count - 1)] * (.pi / 180) }
    }
}

final class TextContent {
    let builder: SceneBuilder
    let tree: Tree
    let user: Size2D
    var value = ""
    var parts: [TextPart] = []
    var positions: [CharacterPosition] = []
    private var lists: [PositionList] = []
    private var collapsibleSpace = false

    init(_ builder: SceneBuilder, root: Int, user: Size2D) {
        self.builder = builder
        self.tree = Tree(nodes: builder.document.nodes, root: root)
        self.user = user
    }

    func collect(_ id: Int, style: CSSComputedStyle, parent: FontRequest, path: Int?,
                 link: String?, preserve: Bool) throws {
        try builder.gradients.charge()
        guard lists.count < 64 else { throw SVGError.limitExceeded }
        let node = tree.nodes[id]
        if style["display"]?.tokens == "none" { return }
        guard node.attributes["textLength"] == nil else { throw SVGError.unsupported("textLength") }
        let xml = node.qualified["http://www.w3.org/XML/1998/namespace"]?["space"]
        let keep = xml.map { $0 == "preserve" } ?? preserve
        let pre = keep || ["pre", "pre-wrap", "break-spaces"].contains(style["white-space"]?.tokens ?? "")
        let context = try CSSLengthContext(basis: parent.size, em: parent.size, rem: 16,
                                           ex: parent.size / 2, ch: parent.size / 2, viewport: user)
        var values: [String: (String, String)] = [:]
        for name in ["font-family", "font-size", "font-weight", "font-style", "font-stretch",
                     "font-feature-settings", "font-variation-settings", "writing-mode"] {
            if let item = style[name] { values[name] = item }
        }
        if let raw = values["font-size"]?.0, let n = Double(raw) {
            values["font-size"] = ("\(n)px", "")
        }
        // The root may inherit its font from a non-text group. Below it use
        // CSS inheritance metadata so relative sizes are resolved only once.
        let local = lists.isEmpty || Double(style["font-size"]?.tokens ?? "") != nil
            ? CSSComputedStyle(values: values) : style
        let font = try local.font(parent: parent, context: context).request
        let pathID = node.name == "textPath" ? id : path
        let target = node.name == "a" ? node.href ?? link : link
        lists.append(try PositionList(node, user: user, start: positions.count))
        defer { lists.removeLast() }
        func append(_ scalar: Unicode.Scalar) throws {
            guard positions.count < min(100_000, builder.document.limits.visits) else { throw SVGError.limitExceeded }
            if positions.count.isMultiple(of: 256) { try Task.checkCancellation() }
            var position = CharacterPosition()
            for list in lists { list.apply(positions.count, to: &position) }
            positions.append(position)
            value.unicodeScalars.append(scalar)
        }
        let bytes = node.text.utf8
        var cursor = bytes.startIndex
        for i in 0...node.children.count {
            let previous = i == 0 ? 0 : node.childOffsets[i - 1]
            let end = i == node.children.count ? bytes.endIndex : bytes.index(cursor, offsetBy: node.childOffsets[i] - previous)
            var lower = positions.count
            for scalar in String(decoding: bytes[cursor..<end], as: UTF8.self).unicodeScalars {
                let whitespace = scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
                // Keep a collapsed space in its original style and position
                // list. Deferring it to the next span would consume that span's x/y.
                if whitespace && !pre && (positions.isEmpty || collapsibleSpace) { continue }
                collapsibleSpace = whitespace && !pre
                try append(whitespace ? " " : scalar)
            }
            // Absolute positions start a new chunk, even within a single text node.
            for stop in lower..<positions.count where stop > lower && (positions[stop].x != nil || positions[stop].y != nil) {
                guard parts.count < 4096 else { throw SVGError.limitExceeded }
                parts.append(TextPart(range: lower..<stop, node: id, style: style,
                                      font: font, pathID: pathID, link: target))
                lower = stop
            }
            if positions.count > lower {
                guard parts.count < 4096 else { throw SVGError.limitExceeded }
                parts.append(TextPart(range: lower..<positions.count, node: id, style: style,
                                      font: font, pathID: pathID, link: target))
            }
            cursor = end
            guard i < node.children.count else { break }
            let child = node.children[i]
            let name = tree.nodes[child].name
            if ["title", "desc", "metadata"].contains(name) { continue }
            guard ["tspan", "textPath", "a"].contains(name) else { throw SVGError.unsupported(name) }
            let css = try builder.cascade.style(for: child, in: tree, inheriting: style)
            try collect(child, style: css, parent: font, path: pathID, link: target, preserve: keep)
        }
        // Only the outer text element knows whether this was trailing space.
        if lists.count == 1, collapsibleSpace, var last = parts.popLast() {
            value.unicodeScalars.removeLast()
            positions.removeLast()
            last.range = last.range.lowerBound..<positions.count
            if !last.range.isEmpty { parts.append(last) }
        }
    }
}
