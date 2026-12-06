import CoreGraphics
import Foundation

/// All returned paths use nonzero winding. Normalize each silhouette before taking
/// the union so overlapping children never cancel each other or fill one another's holes.
final class ReaderEPUBSVGClips {
    typealias Element = ReaderEPUBChapter.Element
    typealias TextGeometry = (Scope, Element, Element?, [String: String], CGSize) throws -> (outline: CGPath, cells: CGPath)
    struct Scope {
        let chapter: ReaderEPUBChapter
        let css: ReaderEPUBCSS
        let children: [[Int]: [Element]]

        func properties(of element: Element, instanceRoot: [Int]? = nil) -> [String: String] {
            let declarations = css.svgDeclarations(for: element, instanceRoot: instanceRoot)
            return element.attributes.merging(declarations) { _, value in value }
        }
    }

    private static let inheritedKeys = ["clip-rule", "visibility", "text-anchor", "direction", "dominant-baseline"]
    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var validated: [ReaderEPUBReference: Bool] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]], resources: ReaderEPUBSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    func usesObjectBounds(_ value: String?) -> Bool {
        definition(value, in: page).map { units(for: $0.element) == "objectBoundingBox" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        supports(value, in: page, visited: [])
    }

    private func supports(_ value: String?, in scope: Scope, visited: Set<ReaderEPUBReference>) -> Bool {
        guard let value, value != "none" else { return true }
        guard address(value) != nil else { return false }
        guard let (reference, scope, element) = definition(value, in: scope) else { return true }
        // Keep circular definitions on the compatibility route.
        guard !visited.contains(reference), visited.count < 64 else { return false }
        if let supported = validated[reference] { return supported }
        let next = visited.union([reference])
        let style = scope.properties(of: element)
        let supported = ["userSpaceOnUse", "objectBoundingBox"].contains(units(for: element))
            && hasSupportedTransform(style)
            && supports(style["clip-path"], in: scope, visited: next)
            && scope.children[element.path, default: []].allSatisfy { child in
                if Self.descriptive(child) { return true }
                let style = scope.properties(of: child)
                guard hasSupportedTransform(style), supports(style["clip-path"], in: scope, visited: next) else { return false }
                if child.name == "use" {
                    guard let target = geometryReference(child, in: scope) else { return false }
                    let targetStyle = scope.properties(of: target, instanceRoot: target.name == "text" ? target.path : nil)
                    return hasSupportedTransform(targetStyle) && supports(targetStyle["clip-path"], in: scope, visited: next)
                        && supportsGeometry(target, style: targetStyle, in: scope, instanceRoot: target.name == "text" ? target.path : nil)
                }
                return supportsGeometry(child, style: style, in: scope)
            }
        if supported || visited.isEmpty { validated[reference] = supported }
        return supported
    }

    private func supportsGeometry(_ element: Element, style: [String: String], in scope: Scope,
                                  instanceRoot: [Int]? = nil) -> Bool {
        guard Self.isGeometry(element) else { return false }
        // The chapter preflight already checks elements from the reading document.
        if scope.chapter.reference.path == page.chapter.reference.path { return true }
        if element.name != "text" {
            if element.name != "path" || style["d"] == nil { return true }
            return ReaderEPUBFixedPage.svgShape(element, viewport: CGSize(width: 1, height: 1), attributes: style) != nil
        }
        func supportsText(_ node: Element, style: [String: String]) -> Bool {
            guard ReaderEPUBFixedPage.supportsSVGText(node, properties: style, geometryOnly: true),
                  node.name == "text" || style["clip-path"].map({ $0 == "none" }) != false,
                  node.name != "textpath" || ReaderEPUBFixedPage.supportsSVGTextPath(style, in: scope.chapter, css: scope.css),
                  ["writing-mode", "-epub-writing-mode", "-webkit-writing-mode"].allSatisfy({ key in
                      style[key].map { $0 == "horizontal-tb" || $0 == "lr-tb" } ?? true
                  }) else { return false }
            return scope.children[node.path, default: []].allSatisfy { child in
                Self.descriptive(child) || supportsText(child, style: scope.properties(of: child, instanceRoot: instanceRoot))
            }
        }
        return supportsText(element, style: style)
    }

    func path(for value: String?, bounds: CGRect, viewport: CGSize, transform: CGAffineTransform,
              textGeometry: TextGeometry) throws -> CGPath? {
        try path(for: value, in: page, bounds: bounds, viewport: viewport, transform: transform, visited: [], textGeometry: textGeometry)
    }

    private func path(for value: String?, in scope: Scope, bounds: CGRect, viewport: CGSize,
                      transform: CGAffineTransform, visited: Set<ReaderEPUBReference>, textGeometry: TextGeometry) throws -> CGPath? {
        guard let (reference, scope, element) = definition(value, in: scope), visited.count < 64,
              !visited.contains(reference) else { return nil }
        try Task.checkCancellation()
        let objectBounds = units(for: element) == "objectBoundingBox"
        if objectBounds && bounds.isEmpty { return CGMutablePath() }
        let coordinateSize = objectBounds ? CGSize(width: 1, height: 1) : viewport
        let unitsTransform = objectBounds
            ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
            : .identity
        let style = scope.properties(of: element)
        let map = affine(style).concatenating(unitsTransform).concatenating(transform)
        let next = visited.union([reference])
        let inherited = inheritedProperties(at: element.path, in: scope)
        var outline: CGPath = CGMutablePath()
        var rawBounds: CGRect = .null
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            try Task.checkCancellation()
            if let shape = try silhouette(of: child, in: scope, viewport: coordinateSize, inherited: inherited, visited: next,
                                          textGeometry: textGeometry) {
                rawBounds = rawBounds.union(shape.bounds)
                outline = outline.isEmpty ? shape.path : outline.union(shape.path)
            }
        }
        try clip(&outline, to: style["clip-path"], in: scope, bounds: rawBounds, viewport: coordinateSize, visited: next,
                 textGeometry: textGeometry)
        return Self.map(outline, through: map)
    }

    private func silhouette(of element: Element, in scope: Scope, viewport: CGSize, inherited: [String: String],
                            visited: Set<ReaderEPUBReference>,
                            textGeometry: TextGeometry) throws
        -> (path: CGPath, bounds: CGRect)? {
        let style = scope.properties(of: element)
        let reference = element.name == "use" ? geometryReference(element, in: scope) : nil
        let geometry = reference ?? element
        let shapeStyle = reference.map { scope.properties(of: $0, instanceRoot: $0.name == "text" ? $0.path : nil) } ?? style
        guard style["display"] != "none", shapeStyle["display"] != "none",
              Self.cascaded("visibility", in: [shapeStyle, style, inherited]) != "hidden",
              Self.cascaded("visibility", in: [shapeStyle, style, inherited]) != "collapse" else { return nil }
        let outline: CGPath
        var raw: CGPath
        if geometry.name == "text" {
            var values = shapeStyle
            for key in Self.inheritedKeys {
                values[key] = Self.cascaded(key, in: [shapeStyle, style, inherited])
            }
            let text = try textGeometry(scope, geometry, reference == nil ? nil : element, values, viewport)
            outline = text.outline
            raw = text.cells
        } else {
            guard let shape = ReaderEPUBFixedPage.svgShape(geometry, viewport: viewport, attributes: shapeStyle) else { return nil }
            outline = shape
            raw = shape
        }
        let rule: CGPathFillRule = Self.cascaded("clip-rule", in: [shapeStyle, style, inherited]) == "evenodd" ? .evenOdd : .winding
        var result = outline.normalized(using: rule)
        try clip(&result, to: shapeStyle["clip-path"], in: scope, bounds: raw.boundingBoxOfPath, viewport: viewport, visited: visited,
                 textGeometry: textGeometry)
        var map = affine(style)
        if reference != nil {
            let referenceTransform = affine(shapeStyle)
            result = Self.map(result, through: referenceTransform)
            raw = Self.map(raw, through: referenceTransform)
            try clip(&result, to: style["clip-path"], in: scope, bounds: raw.boundingBoxOfPath, viewport: viewport, visited: visited,
                     textGeometry: textGeometry)
            let translation = CGAffineTransform(
                translationX: ReaderEPUBFixedPage.length(style["x"], relative: viewport.width) ?? 0,
                y: ReaderEPUBFixedPage.length(style["y"], relative: viewport.height) ?? 0)
            map = translation.concatenating(map)
        }
        return (Self.map(result, through: map), Self.map(raw, through: map).boundingBoxOfPath)
    }

    private func clip(_ outline: inout CGPath, to value: String?, in scope: Scope, bounds: CGRect, viewport: CGSize,
                      visited: Set<ReaderEPUBReference>, textGeometry: TextGeometry) throws {
        if let clip = try path(for: value, in: scope, bounds: bounds, viewport: viewport, transform: .identity, visited: visited,
                               textGeometry: textGeometry) {
            outline = outline.intersection(clip)
        }
    }

    private func address(_ value: String) -> String? {
        guard let address = ReaderEPUBCSS.address(in: value[...]),
              address.rest.allSatisfy(\.isWhitespace) else { return nil }
        return address.url
    }

    private func definition(_ value: String?, in scope: Scope) -> (reference: ReaderEPUBReference, scope: Scope, element: Element)? {
        guard let url = value.flatMap(address), let reference = ReaderEPUBReference(href: url, from: scope.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let target: Scope
        if reference.path == scope.chapter.reference.path {
            target = scope
        } else {
            // Packaged resources are parsed in secure static mode and resolve their own fragments locally.
            guard scope.chapter.reference.path == page.chapter.reference.path,
                  let document = try? resources?.document(for: reference) else { return nil }
            target = Scope(chapter: document.chapter, css: document.stylesheet, children: document.children)
        }
        guard let element = target.chapter.element(withFragment: fragment),
              element.name == "clippath", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return (reference, target, element)
    }

    private func geometryReference(_ element: Element, in scope: Scope) -> Element? {
        guard let href = element.attributes["href"], href.hasPrefix("#"),
              let reference = href.dropFirst().removingPercentEncoding.flatMap(scope.chapter.element(withFragment:)),
              Self.isGeometry(reference) else { return nil }
        return reference
    }

    private func inheritedProperties(at path: [Int], in scope: Scope) -> [String: String] {
        var path = path
        var inherited: [String: String] = [:]
        while let element = scope.chapter.element(at: path) {
            let style = scope.properties(of: element)
            for key in Self.inheritedKeys where inherited[key] == nil && style[key] != "inherit" {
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

    private static func isGeometry(_ element: Element) -> Bool {
        element.namespace == ReaderEPUBMarkup.svgNamespace
            && (element.name == "text" || ReaderEPUBFixedPage.svgShapeNames.contains(element.name))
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
