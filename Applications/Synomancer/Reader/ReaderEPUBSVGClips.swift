import CoreGraphics
import Foundation

/// All returned paths use nonzero winding. Normalize each silhouette before taking
/// the union so overlapping children never cancel each other or fill one another's holes.
final class ReaderEPUBSVGClips {
    private typealias Element = ReaderEPUBChapter.Element
    private let chapter: ReaderEPUBChapter
    private let css: ReaderEPUBCSS
    private let children: [[Int]: [Element]]
    private var validated: [[Int]: Bool] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [ReaderEPUBChapter.Element]]) {
        self.chapter = chapter
        self.css = css
        self.children = children
    }

    func usesObjectBounds(_ value: String?) -> Bool {
        definition(value).map { units(for: $0) == "objectBoundingBox" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        supports(value, visited: [])
    }

    private func supports(_ value: String?, visited: Set<[Int]>) -> Bool {
        guard let value, value != "none" else { return true }
        guard fragment(value) != nil else { return false }
        guard let element = definition(value) else { return true }
        // Keep circular definitions on the compatibility route.
        guard !visited.contains(element.path), visited.count < 64 else { return false }
        if let supported = validated[element.path] { return supported }
        let next = visited.union([element.path])
        let style = properties(of: element)
        let supported = ["userSpaceOnUse", "objectBoundingBox"].contains(units(for: element))
            && hasSupportedTransform(style)
            && supports(style["clip-path"], visited: next)
            && children[element.path, default: []].allSatisfy { child in
                if Self.descriptive(child) { return true }
                let style = properties(of: child)
                guard hasSupportedTransform(style), supports(style["clip-path"], visited: next) else { return false }
                if child.name == "use" {
                    guard let reference = shapeReference(child) else { return false }
                    let referenceStyle = properties(of: reference)
                    return hasSupportedTransform(referenceStyle) && supports(referenceStyle["clip-path"], visited: next)
                }
                return Self.isShape(child)
            }
        if supported || visited.isEmpty { validated[element.path] = supported }
        return supported
    }

    func path(for value: String?, bounds: CGRect, viewport: CGSize,
              transform: CGAffineTransform) throws -> CGPath? {
        try path(for: value, bounds: bounds, viewport: viewport, transform: transform, visited: [])
    }

    private func path(for value: String?, bounds: CGRect, viewport: CGSize,
                      transform: CGAffineTransform, visited: Set<[Int]>) throws -> CGPath? {
        guard let element = definition(value), visited.count < 64, !visited.contains(element.path) else { return nil }
        try Task.checkCancellation()
        let objectBounds = units(for: element) == "objectBoundingBox"
        if objectBounds && bounds.isEmpty { return CGMutablePath() }
        let coordinateSize = objectBounds ? CGSize(width: 1, height: 1) : viewport
        let unitsTransform = objectBounds
            ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
            : .identity
        let style = properties(of: element)
        let map = affine(style).concatenating(unitsTransform).concatenating(transform)
        let next = visited.union([element.path])
        let inherited = inheritedProperties(at: element.path)
        var outline: CGPath = CGMutablePath()
        var rawBounds: CGRect = .null
        for child in children[element.path, default: []] where !Self.descriptive(child) {
            try Task.checkCancellation()
            if let shape = try silhouette(of: child, viewport: coordinateSize, inherited: inherited, visited: next) {
                rawBounds = rawBounds.union(shape.bounds)
                outline = outline.isEmpty ? shape.path : outline.union(shape.path)
            }
        }
        try clip(&outline, to: style["clip-path"], bounds: rawBounds, viewport: coordinateSize, visited: next)
        return Self.map(outline, through: map)
    }

    private func silhouette(of element: Element, viewport: CGSize, inherited: [String: String], visited: Set<[Int]>) throws
        -> (path: CGPath, bounds: CGRect)? {
        let style = properties(of: element)
        let reference = element.name == "use" ? shapeReference(element) : nil
        let geometry = reference ?? element
        let shapeStyle = reference.map { properties(of: $0) } ?? style
        guard style["display"] != "none", shapeStyle["display"] != "none",
              Self.cascaded("visibility", in: [shapeStyle, style, inherited]) != "hidden",
              Self.cascaded("visibility", in: [shapeStyle, style, inherited]) != "collapse",
              let shape = ReaderEPUBFixedPage.svgShape(geometry, viewport: viewport, attributes: shapeStyle) else { return nil }
        let rule: CGPathFillRule = Self.cascaded("clip-rule", in: [shapeStyle, style, inherited]) == "evenodd" ? .evenOdd : .winding
        var result = shape.normalized(using: rule)
        try clip(&result, to: shapeStyle["clip-path"], bounds: shape.boundingBoxOfPath, viewport: viewport, visited: visited)
        var raw = shape
        var map = affine(style)
        if reference != nil {
            let referenceTransform = affine(shapeStyle)
            result = Self.map(result, through: referenceTransform)
            raw = Self.map(raw, through: referenceTransform)
            try clip(&result, to: style["clip-path"], bounds: raw.boundingBoxOfPath, viewport: viewport, visited: visited)
            let translation = CGAffineTransform(
                translationX: ReaderEPUBFixedPage.length(style["x"], relative: viewport.width) ?? 0,
                y: ReaderEPUBFixedPage.length(style["y"], relative: viewport.height) ?? 0)
            map = translation.concatenating(map)
        }
        return (Self.map(result, through: map), Self.map(raw, through: map).boundingBoxOfPath)
    }

    private func clip(_ outline: inout CGPath, to value: String?, bounds: CGRect, viewport: CGSize,
                      visited: Set<[Int]>) throws {
        if let clip = try path(for: value, bounds: bounds, viewport: viewport, transform: .identity, visited: visited) {
            outline = outline.intersection(clip)
        }
    }

    private func fragment(_ value: String) -> String? {
        guard let address = ReaderEPUBCSS.address(in: value[...]), address.url.hasPrefix("#"),
              address.rest.allSatisfy(\.isWhitespace) else { return nil }
        return address.url.dropFirst().removingPercentEncoding
    }

    private func definition(_ value: String?) -> Element? {
        guard let element = value.flatMap(fragment).flatMap(chapter.element(withFragment:)),
              element.name == "clippath", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return element
    }

    private func shapeReference(_ element: Element) -> Element? {
        guard let href = element.attributes["href"], href.hasPrefix("#"),
              let reference = href.dropFirst().removingPercentEncoding.flatMap(chapter.element(withFragment:)),
              Self.isShape(reference) else { return nil }
        return reference
    }

    private func properties(of element: Element) -> [String: String] {
        element.attributes.merging(css.declarations(for: element)) { _, value in value }
    }

    private func inheritedProperties(at path: [Int]) -> [String: String] {
        var path = path
        var inherited: [String: String] = [:]
        while let element = chapter.element(at: path) {
            let style = properties(of: element)
            for key in ["clip-rule", "visibility"] where inherited[key] == nil && style[key] != "inherit" {
                inherited[key] = style[key]
            }
            if path.isEmpty { break }
            path.removeLast()
        }
        return inherited
    }

    private func units(for element: Element) -> String {
        element.attributes["clipPathUnits"] ?? element.attributes["clippathunits"] ?? "userSpaceOnUse"
    }

    private func affine(_ style: [String: String]) -> CGAffineTransform {
        style["transform"].flatMap(ReaderEPUBFixedPage.affine) ?? .identity
    }

    private func hasSupportedTransform(_ style: [String: String]) -> Bool {
        guard let value = style["transform"], value != "none" else { return true }
        return ReaderEPUBFixedPage.affine(value) != nil
    }

    private static func cascaded(_ property: String, in values: [[String: String]]) -> String? {
        values.lazy.compactMap { $0[property] }.first { $0 != "inherit" }
    }

    private static func isShape(_ element: Element) -> Bool {
        element.namespace == ReaderEPUBMarkup.svgNamespace && ReaderEPUBFixedPage.svgShapeNames.contains(element.name)
    }

    private static func descriptive(_ element: Element) -> Bool {
        ["title", "desc", "metadata"].contains(element.name)
    }

    static func map(_ path: CGPath, through transform: CGAffineTransform) -> CGPath {
        if transform.isIdentity { return path }
        var transform = transform
        return path.copy(using: &transform) ?? CGMutablePath()
    }
}
