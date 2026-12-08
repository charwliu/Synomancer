import CoreGraphics
import Foundation

/// All returned paths use nonzero winding. Normalize each silhouette before taking
/// the union so overlapping children never cancel each other or fill one another's holes.
final class ReaderEPUBSVGClips {
    typealias Element = ReaderEPUBChapter.Element
    typealias Scope = ReaderEPUBSVGResources.Scope
    typealias TextGeometry = (Scope, Element, ReaderEPUBTypography.SVGInstance?, [String: String], CGSize) throws
        -> (outline: CGPath, cells: CGPath, referenceBox: CGRect?)

    private typealias Target = (reference: ReaderEPUBReference, scope: Scope, element: Element)
    private enum Status { case usable, invalid, unsupported }

    private static let inheritedKeys = ["clip-rule", "visibility", "text-anchor", "direction", "dominant-baseline"]
    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var validation: [ReaderEPUBReference: Status] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]], resources: ReaderEPUBSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    /// Validate a declaration before it can replace another candidate in the cascade.
    static func declarationValue(_ source: String) -> String? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        switch value.lowercased() {
        case "inherit": return "inherit"
        case "none", "initial", "unset", "revert", "revert-layer": return "none"
        default:
            return address(value) != nil || ReaderEPUBBasicClip(value) != nil ? value : nil
        }
    }

    func usesObjectBounds(_ value: String?) -> Bool {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init) { return basic.usesObjectBounds }
        return definition(value, in: page).map { units(for: $0.element) == "objectBoundingBox" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        supports(value, in: page, ancestors: [])
    }

    func localDefinition(_ value: String?) -> Element? {
        guard let definition = definition(value, in: page), definition.reference.path == page.chapter.reference.path,
              status(of: definition, ancestors: []) == .usable else { return nil }
        return definition.element
    }

    private func supports(_ value: String?, in scope: Scope, ancestors: [ReaderEPUBReference]) -> Bool {
        guard let value, value != "none" else { return true }
        if ReaderEPUBBasicClip(value) != nil { return true }
        guard Self.address(value) != nil else { return false }
        guard let definition = definition(value, in: scope) else { return true }
        return status(of: definition, ancestors: ancestors) != .unsupported
    }

    private func status(of target: Target, ancestors: [ReaderEPUBReference]) -> Status {
        let (reference, scope, element) = target
        guard !Task.isCancelled else { return .unsupported }
        if let cached = validation[reference] { return cached }
        if let start = ancestors.firstIndex(of: reference) {
            // A definition that only refers to the cycle can still use its own silhouette.
            for member in ancestors[start...] { validation[member] = .invalid }
            return .invalid
        }
        guard ancestors.count < 64 else { return .unsupported }
        let children = scope.children[element.path, default: []]
        // An indirect <use> is an error for the enclosing clipPath, not for the page.
        if children.contains(where: { $0.name == "use" && geometryReference($0, in: scope) == nil }) {
            validation[reference] = .invalid
            return .invalid
        }
        let next = ancestors + [reference]
        let style = scope.properties(of: element)
        let supported = ["userSpaceOnUse", "objectBoundingBox"].contains(units(for: element))
            && ReaderEPUBFixedPage.supportsSVGTransform(element, style: style)
            && supports(style["clip-path"], in: scope, ancestors: next)
            && children.allSatisfy { child in
                if Self.descriptive(child) { return true }
                let style = scope.properties(of: child)
                guard ReaderEPUBFixedPage.supportsSVGTransform(child, style: style),
                      supports(style["clip-path"], in: scope, ancestors: next) else { return false }
                if child.name == "use" {
                    guard let (_, targetScope, target) = geometryReference(child, in: scope) else { return false }
                    let variables = scope.css.computedVariables(for: child)
                    let targetStyle = targetScope.properties(of: target, instanceRoot: target.path, instanceVariables: variables,
                                                             instancePathData: style["d"])
                    return ReaderEPUBFixedPage.supportsSVGTransform(target, style: targetStyle)
                        && supports(targetStyle["clip-path"], in: targetScope, ancestors: next)
                        && supportsGeometry(target, style: targetStyle, in: targetScope, instanceRoot: target.path,
                                            instanceVariables: variables)
                }
                return supportsGeometry(child, style: style, in: scope)
            }
        if let cached = validation[reference] { return cached }
        let result: Status = supported ? .usable : .unsupported
        if supported || ancestors.isEmpty { validation[reference] = result }
        return result
    }

    private func supportsGeometry(_ element: Element, style: [String: String], in scope: Scope,
                                  instanceRoot: [Int]? = nil, instanceVariables: ReaderEPUBCSS.Variables = [:]) -> Bool {
        guard Self.isGeometry(element) else { return false }
        // The chapter preflight already checks elements from the reading document.
        if scope.chapter.reference.path == page.chapter.reference.path { return true }
        if !ReaderEPUBMarkup.svgTextRoots.contains(element.name) {
            guard element.name == "path", let data = style["d"] else { return true }
            return ReaderEPUBFixedPage.supportsPathDataSize(data)
        }
        func supportsText(_ node: Element, style: [String: String]) -> Bool {
            if style["display"]?.lowercased() == "none" { return true }
            guard ReaderEPUBFixedPage.supportsSVGText(node, properties: style, geometryOnly: true),
                  ReaderEPUBMarkup.svgTextRoots.contains(node.name) || style["clip-path"].map({ $0 == "none" }) != false,
                  node.name != "textpath" || ReaderEPUBFixedPage.supportsSVGTextPath(style, in: scope.chapter, css: scope.css),
                  ReaderEPUBWritingMode.supportsCSS(in: style) else { return false }
            return scope.children[node.path, default: []].allSatisfy { child in
                Self.descriptive(child) || (node.name == "flowroot" && ReaderEPUBMarkup.svgFlowRegions.contains(child.name))
                    || supportsText(child, style: scope.properties(of: child, instanceRoot: instanceRoot,
                                                                                       instanceVariables: instanceVariables))
            }
        }
        return supportsText(element, style: style)
    }

    func path(for value: String?, bounds: CGRect, viewport: CGSize, transform: CGAffineTransform,
              geometry: ReaderEPUBMaskImage.Geometry? = nil, margin: CGRect? = nil, coordinates: ReaderEPUBClipCoordinates,
              textGeometry: TextGeometry) throws -> CGPath? {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init), let geometry {
            return Self.map(basic.path(in: geometry, margin: margin, coordinates: coordinates), through: transform)
        }
        let view = geometry?.rect(for: .view) ?? CGRect(origin: .zero, size: viewport)
        return try path(for: value, in: page, bounds: bounds, view: view, transform: transform, visited: [],
                        coordinates: coordinates, textGeometry: textGeometry)
    }

    private func path(for value: String?, in scope: Scope, bounds: CGRect, view: CGRect,
                      transform: CGAffineTransform, visited: Set<ReaderEPUBReference>,
                      coordinates: ReaderEPUBClipCoordinates, textGeometry: TextGeometry) throws -> CGPath? {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init) {
            return Self.map(basic.path(in: .svg(fill: bounds, stroke: bounds, viewport: view),
                                       margin: nil, coordinates: coordinates), through: transform)
        }
        guard let definition = definition(value, in: scope),
              visited.count < 64, !visited.contains(definition.reference),
              status(of: definition, ancestors: []) == .usable else { return nil }
        let (reference, scope, element) = definition
        try Task.checkCancellation()
        let objectBounds = units(for: element) == "objectBoundingBox"
        if objectBounds && bounds.isEmpty { return CGMutablePath() }
        let localView = objectBounds ? CGRect(x: 0, y: 0, width: 1, height: 1) : view
        let unitsTransform = objectBounds
            ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
            : .identity
        let style = scope.properties(of: element)
        guard let local = affine(element, style: style, view: localView, in: scope, pageViewport: coordinates.pageViewport) else { return CGMutablePath() }
        let map = local.concatenating(unitsTransform).concatenating(transform)
        let next = visited.union([reference])
        let inherited = inheritedProperties(at: element.path, in: scope)
        var outline: CGPath = CGMutablePath()
        var rawBounds: CGRect = .null
        for child in scope.children[element.path, default: []] where !Self.descriptive(child) {
            try Task.checkCancellation()
            if let shape = try silhouette(of: child, in: scope, view: localView, inherited: inherited, visited: next,
                                          pageViewport: coordinates.pageViewport, textGeometry: textGeometry) {
                rawBounds = rawBounds.union(shape.bounds)
                outline = outline.isEmpty ? shape.path : outline.union(shape.path)
            }
        }
        try clip(&outline, to: style["clip-path"], in: scope, bounds: rawBounds, view: localView, visited: next,
                 pageViewport: coordinates.pageViewport, rightToLeft: Self.rightToLeft(element, style: style, in: scope),
                 textGeometry: textGeometry)
        return Self.map(outline, through: map)
    }

    private func silhouette(of element: Element, in scope: Scope, view: CGRect, inherited: [String: String],
                            visited: Set<ReaderEPUBReference>, pageViewport: CGSize,
                            textGeometry: TextGeometry) throws
        -> (path: CGPath, bounds: CGRect)? {
        let style = scope.properties(of: element)
        let reference = element.name == "use" ? geometryReference(element, in: scope) : nil
        if element.name == "use", reference == nil { return nil }
        let geometry = reference?.element ?? element
        let geometryScope = reference?.scope ?? scope
        let variables = reference == nil ? [:] : scope.css.computedVariables(for: element)
        let shapeStyle = reference.map {
            $0.scope.properties(of: $0.element, instanceRoot: $0.element.path, instanceVariables: variables,
                                 instancePathData: style["d"])
        } ?? style
        guard style["display"] != "none", shapeStyle["display"] != "none" else { return nil }
        let outline: CGPath
        var raw: CGPath
        let textReferenceBox: CGRect?
        if ReaderEPUBMarkup.svgTextRoots.contains(geometry.name) {
            // Visibility can change within a text run. The glyph geometry filters individual layers.
            var values = shapeStyle
            for key in Self.inheritedKeys {
                values[key] = Self.cascaded(key, in: [shapeStyle, style, inherited])
            }
            let instance: ReaderEPUBTypography.SVGInstance?
            if reference == nil { instance = nil }
            else if geometryScope.chapter.reference.path == scope.chapter.reference.path { instance = .clip(host: element) }
            else {
                let ancestors = (0...element.path.count).compactMap { depth -> ReaderEPUBTypography.SVGAncestor? in
                    guard let ancestor = scope.chapter.element(at: Array(element.path.prefix(depth))) else { return nil }
                    return (ancestor, scope.css.svgDeclarations(for: ancestor))
                }
                instance = .use(root: geometry.path, ancestors: ancestors, variables: variables)
            }
            let text = try textGeometry(geometryScope, geometry, instance, values, view.size)
            outline = text.outline
            raw = text.cells
            textReferenceBox = text.referenceBox
        } else {
            let visibility = Self.cascaded("visibility", in: [shapeStyle, style, inherited])
            guard ReaderEPUBFixedPage.svgVisibility(visibility),
                  let shape = ReaderEPUBFixedPage.svgShape(geometry, viewport: view.size, attributes: shapeStyle) else { return nil }
            outline = shape
            raw = shape
            textReferenceBox = nil
        }
        let rule: CGPathFillRule = Self.cascaded("clip-rule", in: [shapeStyle, style, inherited]) == "evenodd" ? .evenOdd : .winding
        var result = outline.normalized(using: rule)
        let hostDirection = Self.rightToLeft(element, style: style, in: scope)
        let direction = Self.direction(shapeStyle["direction"] ?? shapeStyle["dir"]) ?? hostDirection
        try clip(&result, to: shapeStyle["clip-path"], in: geometryScope, bounds: raw.boundingBoxOfPath, view: view, visited: visited,
                 pageViewport: pageViewport, rightToLeft: direction, textGeometry: textGeometry)
        guard var map = affine(element, style: style, view: view, in: scope, pageViewport: pageViewport,
                               shape: reference == nil ? raw : nil,
                               referenceBox: reference == nil ? textReferenceBox : nil) else { return nil }
        if reference != nil {
            guard let referenceTransform = affine(geometry, style: shapeStyle, view: view, in: geometryScope,
                                                  pageViewport: pageViewport, shape: raw, referenceBox: textReferenceBox) else { return nil }
            result = Self.map(result, through: referenceTransform)
            raw = Self.map(raw, through: referenceTransform)
            try clip(&result, to: style["clip-path"], in: scope, bounds: raw.boundingBoxOfPath, view: view, visited: visited,
                     pageViewport: pageViewport, rightToLeft: hostDirection, textGeometry: textGeometry)
            let translation = CGAffineTransform(
                translationX: ReaderEPUBFixedPage.svgGeometryLength(style["x"], relative: view.width) ?? 0,
                y: ReaderEPUBFixedPage.svgGeometryLength(style["y"], relative: view.height) ?? 0)
            map = translation.concatenating(map)
        }
        return (Self.map(result, through: map), Self.map(raw, through: map).boundingBoxOfPath)
    }

    private func clip(_ outline: inout CGPath, to value: String?, in scope: Scope, bounds: CGRect, view: CGRect,
                      visited: Set<ReaderEPUBReference>, pageViewport: CGSize, rightToLeft: Bool, textGeometry: TextGeometry) throws {
        let coordinates = ReaderEPUBClipCoordinates(pageViewport: pageViewport, em: 16, rightToLeft: rightToLeft)
        if let clip = try path(for: value, in: scope, bounds: bounds, view: view, transform: .identity, visited: visited,
                               coordinates: coordinates, textGeometry: textGeometry) {
            outline = outline.intersection(clip)
        }
    }

    func rightToLeft(_ element: Element, style: [String: String]) -> Bool {
        Self.rightToLeft(element, style: style, in: page)
    }

    private static func direction(_ value: String?) -> Bool? {
        switch value {
        case "rtl": return true
        case "ltr", "initial": return false
        default: return nil
        }
    }

    private static func rightToLeft(_ element: Element, style: [String: String], in scope: Scope) -> Bool {
        if let known = direction(style["direction"] ?? element.attributes["direction"] ?? element.attributes["dir"]) {
            return known
        }
        var path = element.path
        while !path.isEmpty {
            path.removeLast()
            guard let parent = scope.chapter.element(at: path) else { break }
            let own = scope.css.declarations(for: parent)["direction"] ?? parent.attributes["direction"] ?? parent.attributes["dir"]
            if let known = direction(own) { return known }
        }
        return false
    }

    private static func address(_ value: String) -> String? {
        guard let address = ReaderEPUBCSS.address(in: value[...]),
              address.rest.allSatisfy(\.isWhitespace) else { return nil }
        return address.url
    }

    private func definition(_ value: String?, in scope: Scope) -> Target? {
        guard let url = value.flatMap(Self.address), let target = referencedElement(url, in: scope),
              target.element.name == "clippath", target.element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return target
    }

    private func referencedElement(_ url: String, in scope: Scope) -> Target? {
        guard let reference = ReaderEPUBReference(href: url, from: scope.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let target: Scope
        if reference.path == scope.chapter.reference.path {
            target = scope
        } else {
            // Packaged resources are parsed in secure static mode and resolve their own fragments locally.
            guard scope.chapter.reference.path == page.chapter.reference.path,
                  let document = try? resources?.document(for: reference) else { return nil }
            target = document.scope
        }
        guard let element = target.chapter.element(withFragment: fragment) else { return nil }
        return (reference, target, element)
    }

    private func geometryReference(_ element: Element, in scope: Scope) -> Target? {
        guard let href = element.attributes["href"], let target = referencedElement(href, in: scope),
              Self.isGeometry(target.element) else { return nil }
        return target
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

    private func affine(_ element: Element, style: [String: String], view: CGRect, in scope: Scope,
                        pageViewport: CGSize, shape: CGPath? = nil, referenceBox: CGRect? = nil) -> CGAffineTransform? {
        let declarations = style["transform"] == nil ? [:] : scope.css.svgDeclarations(for: element)
        let em = ReaderEPUBFixedPage.length(style["font-size"], relative: 16) ?? 16
        return ReaderEPUBFixedPage.svgTransform(element, style: style, view: view, em: em,
                                                cssTransform: declarations["transform"] != nil, shape: shape,
                                                referenceBox: referenceBox, pageViewport: pageViewport)
    }

    private static func cascaded(_ property: String, in values: [[String: String]]) -> String? {
        values.lazy.compactMap { $0[property] }.first { $0 != "inherit" }
    }

    private static func isGeometry(_ element: Element) -> Bool {
        element.namespace == ReaderEPUBMarkup.svgNamespace
            && (ReaderEPUBMarkup.svgTextRoots.contains(element.name) || ReaderEPUBFixedPage.svgShapeNames.contains(element.name))
    }

    private static func descriptive(_ element: Element) -> Bool {
        ["title", "desc", "metadata"].contains(element.name)
    }

    static func map(_ path: CGPath, through transform: CGAffineTransform) -> CGPath {
        if transform.isIdentity { return path }
        var transform = transform
        return path.copy(using: &transform) ?? CGMutablePath()
    }

    static func basicShape(_ value: String, in view: CGRect, coordinates: ReaderEPUBClipCoordinates) -> CGPath? {
        guard value.contains("("), let basic = ReaderEPUBBasicClip(value) else { return nil }
        return basic.path(in: .svg(fill: view, stroke: view, viewport: view), margin: nil, coordinates: coordinates)
    }
}

private struct ReaderEPUBBasicClip {
    private typealias Length = ReaderEPUBCSSMeasurement

    private enum Shape {
        case box
        case inset([Length], Corners?)
        case rect([Length?], Corners?)
        case xywh([Length], Corners?)
        case ellipse(Radius, Radius?, ReaderEPUBMaskImage.Position)
        case polygon([(Length, Length)], CGPathFillRule)
        case path(CGPath)
        case shape(ReaderEPUBCSSShape)
    }

    private enum Radius {
        case closest, farthest, length(Length)

        init?(_ source: String) {
            switch source {
            case "closest-side": self = .closest
            case "farthest-side": self = .farthest
            default:
                guard let value = Length(source, nonnegative: true, allowsViewportUnits: true) else { return nil }
                self = .length(value)
            }
        }

        func resolve(edges: [CGFloat], relative: CGFloat, coordinates: ReaderEPUBClipCoordinates) -> CGFloat {
            switch self {
            case .closest: edges.min() ?? 0
            case .farthest: edges.max() ?? 0
            case .length(let length): coordinates.length(length, relative: relative)
            }
        }
    }

    private struct Corners {
        let horizontal: [Length]
        let vertical: [Length]

        init?(_ tokens: ArraySlice<Substring>) {
            let sides = ReaderEPUBCSS.components(tokens.joined(separator: " ")[...], separatedBy: "/")
            guard (1...2).contains(sides.count) else { return nil }
            func radii(_ side: Substring) -> [Length]? {
                let tokens = ReaderEPUBCSS.words(in: side)
                let lengths = tokens.compactMap { Length(String($0), nonnegative: true, allowsViewportUnits: true) }
                guard (1...4).contains(lengths.count), lengths.count == tokens.count else { return nil }
                return ReaderEPUBBoxCorners.expand(lengths)
            }
            guard let horizontal = radii(sides[0]), let vertical = radii(sides.last!) else { return nil }
            self.horizontal = horizontal
            self.vertical = vertical
        }

        func path(in rect: CGRect, coordinates: ReaderEPUBClipCoordinates) -> CGPath {
            let x = horizontal.map { coordinates.length($0, relative: rect.width) }
            let y = vertical.map { coordinates.length($0, relative: rect.height) }
            return ReaderEPUBBoxCorners(horizontal: x, vertical: y, size: rect.size).path(in: rect)
        }
    }

    private let box: ReaderEPUBMaskImage.Box
    private let usesMargin: Bool
    private let shape: Shape

    var usesObjectBounds: Bool { box != .view }

    init?(_ source: String) {
        guard source.utf8.count <= 16_384 else { return nil }
        let tokens = ReaderEPUBCSS.words(in: source[...])
        guard (1...2).contains(tokens.count) else { return nil }
        let boxIndex = tokens.firstIndex {
            let name = $0.lowercased()
            return name == "margin-box" || (name != "no-clip" && ReaderEPUBMaskImage.Box(rawValue: name) != nil)
        }
        let name = boxIndex.map { tokens[$0].lowercased() }
        usesMargin = name == "margin-box"
        box = name.flatMap(ReaderEPUBMaskImage.Box.init(rawValue:)) ?? .border
        if let function = tokens.enumerated().first(where: { $0.offset != boxIndex })?.element {
            guard let open = function.firstIndex(of: "("), function.last == ")" else { return nil }
            let args = function[function.index(after: open)..<function.index(before: function.endIndex)]
            guard let shape = Self.parse(function[..<open].lowercased(), args: args) else { return nil }
            self.shape = shape
        } else {
            shape = .box
        }
    }

    private static func parse(_ name: String, args: Substring) -> Shape? {
        let tokens = ReaderEPUBCSS.words(in: args.lowercased()[...])
        switch name {
        case "circle", "ellipse":
            let at = tokens.firstIndex(of: "at") ?? tokens.endIndex
            let radiusTokens = tokens[..<at]
            let radii = radiusTokens.compactMap { Radius(String($0)) }
            guard radii.count == radiusTokens.count, radii.isEmpty || radii.count == (name == "circle" ? 1 : 2),
                  let position = ReaderEPUBMaskImage.Position.parse(at == tokens.endIndex ? "center" :
                    tokens[(at + 1)...].joined(separator: " "), forBasicShape: true) else { return nil }
            return .ellipse(radii.first ?? .closest, name == "ellipse" ? (radii.last ?? .closest) : nil, position)
        case "inset", "rect", "xywh":
            let round = tokens.firstIndex(of: "round") ?? tokens.endIndex
            let values = tokens[..<round].map(String.init)
            guard name == "inset" ? (1...4).contains(values.count) : values.count == 4 else { return nil }
            let corners = round == tokens.endIndex ? nil : Corners(tokens[(round + 1)...])
            guard round == tokens.endIndex || corners != nil else { return nil }
            var lengths: [Length?] = []
            for (index, value) in values.enumerated() {
                if name == "rect", value == "auto" { lengths.append(nil) }
                else {
                    guard let length = Length(value, nonnegative: name == "xywh" && index >= 2,
                                              allowsViewportUnits: true) else { return nil }
                    lengths.append(length)
                }
            }
            if name == "rect" { return .rect(lengths, corners) }
            let coordinates = lengths.compactMap { $0 }
            return name == "inset" ? .inset(ReaderEPUBBoxCorners.expand(coordinates), corners) : .xywh(coordinates, corners)
        case "shape":
            return ReaderEPUBCSSShape(args).map(Shape.shape)
        case "polygon", "path":
            var parts = ReaderEPUBCSS.components(args, separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let ruleName = parts.first?.lowercased()
            let rule: CGPathFillRule = ruleName == "evenodd" ? .evenOdd : .winding
            if ruleName == "evenodd" || ruleName == "nonzero" { parts.removeFirst() }
            if name == "path" {
                guard parts.count == 1, let quote = parts[0].first, quote == "\"" || quote == "'",
                      parts[0].count >= 2, parts[0].last == quote,
                      let outline = ReaderEPUBFixedPage.path(String(parts[0].dropFirst().dropLast())) else { return nil }
                return .path(outline.normalized(using: rule))
            }
            guard (3...1024).contains(parts.count) else { return nil }
            var vertices: [(Length, Length)] = []
            for part in parts {
                let point = ReaderEPUBCSS.words(in: part[...])
                guard point.count == 2, let x = Length(String(point[0]), allowsViewportUnits: true),
                      let y = Length(String(point[1]), allowsViewportUnits: true) else { return nil }
                vertices.append((x, y))
            }
            return .polygon(vertices, rule)
        default:
            return nil
        }
    }

    func path(in geometry: ReaderEPUBMaskImage.Geometry, margin: CGRect?, coordinates: ReaderEPUBClipCoordinates) -> CGPath {
        let frame = (usesMargin ? margin : nil) ?? geometry.rect(for: box)
        guard !frame.isNull, !frame.isInfinite else { return CGMutablePath() }
        func length(_ value: Length, _ relative: CGFloat) -> CGFloat {
            coordinates.length(value, relative: relative)
        }
        func rectangle(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ corners: Corners?) -> CGPath {
            guard width > 0, height > 0 else { return CGMutablePath() }
            let rect = CGRect(x: frame.minX + x, y: frame.minY + y, width: width, height: height)
            return corners?.path(in: rect, coordinates: coordinates) ?? CGPath(rect: rect, transform: nil)
        }
        switch shape {
        case .box:
            return usesMargin ? rectangle(0, 0, frame.width, frame.height, nil) : geometry.path(for: box)
        case let .inset(values, corners):
            let left = length(values[3], frame.width)
            let top = length(values[0], frame.height)
            return rectangle(left, top, frame.width - left - length(values[1], frame.width),
                             frame.height - top - length(values[2], frame.height), corners)
        case let .rect(values, corners):
            let left = values[3].map { length($0, frame.width) } ?? 0
            let top = values[0].map { length($0, frame.height) } ?? 0
            let right = values[1].map { length($0, frame.width) } ?? frame.width
            let bottom = values[2].map { length($0, frame.height) } ?? frame.height
            return rectangle(left, top, right - left, bottom - top, corners)
        case let .xywh(values, corners):
            return rectangle(length(values[0], frame.width), length(values[1], frame.height),
                             length(values[2], frame.width), length(values[3], frame.height), corners)
        case let .ellipse(horizontal, vertical, position):
            let center = coordinates.position(position, in: frame.size)
            let x = center.x, y = center.y
            let horizontalEdges = [abs(x), abs(frame.width - x)]
            let verticalEdges = [abs(y), abs(frame.height - y)]
            let rx = vertical == nil
                ? horizontal.resolve(edges: horizontalEdges + verticalEdges, relative: hypot(frame.width, frame.height) / sqrt(2),
                                     coordinates: coordinates)
                : horizontal.resolve(edges: horizontalEdges, relative: frame.width, coordinates: coordinates)
            let ry = vertical?.resolve(edges: verticalEdges, relative: frame.height, coordinates: coordinates) ?? rx
            guard rx > 0, ry > 0 else { return CGMutablePath() }
            return CGPath(ellipseIn: CGRect(x: frame.minX + x - rx, y: frame.minY + y - ry, width: 2 * rx, height: 2 * ry), transform: nil)
        case let .polygon(vertices, rule):
            let points = vertices.map { CGPoint(x: frame.minX + length($0.0, frame.width), y: frame.minY + length($0.1, frame.height)) }
            let path = CGMutablePath()
            path.addLines(between: points)
            path.closeSubpath()
            return path.normalized(using: rule)
        case let .path(path):
            return ReaderEPUBSVGClips.map(path, through: CGAffineTransform(translationX: frame.minX, y: frame.minY))
        case let .shape(shape):
            return shape.path(in: frame, coordinates: coordinates)
        }
    }
}
