import CoreGraphics
import Foundation

/// All returned paths use nonzero winding. Normalize each silhouette before taking
/// the union so overlapping children never cancel each other or fill one another's holes.
final class ReaderEPUBSVGClips {
    typealias Element = ReaderEPUBChapter.Element
    typealias Scope = ReaderEPUBSVGResources.Scope
    typealias TextGeometry = (Scope, Element, Element?, [String: String], CGSize) throws -> (outline: CGPath, cells: CGPath)

    private static let inheritedKeys = ["clip-rule", "visibility", "text-anchor", "direction", "dominant-baseline"]
    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var validated: [ReaderEPUBReference: Bool] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]], resources: ReaderEPUBSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    func usesObjectBounds(_ value: String?) -> Bool {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init) { return basic.usesObjectBounds }
        return definition(value, in: page).map { units(for: $0.element) == "objectBoundingBox" } ?? false
    }

    func supports(_ value: String?) -> Bool {
        supports(value, in: page, visited: [])
    }

    func localDefinition(_ value: String?) -> Element? {
        guard let definition = definition(value, in: page), definition.reference.path == page.chapter.reference.path else { return nil }
        return definition.element
    }

    private func supports(_ value: String?, in scope: Scope, visited: Set<ReaderEPUBReference>) -> Bool {
        guard let value, value != "none" else { return true }
        if ReaderEPUBBasicClip(value) != nil { return true }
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
              geometry: ReaderEPUBMaskImage.Geometry? = nil, margin: CGRect? = nil, em: CGFloat = 16,
              textGeometry: TextGeometry) throws -> CGPath? {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init), let geometry {
            return Self.map(basic.path(in: geometry, margin: margin, em: em), through: transform)
        }
        return try path(for: value, in: page, bounds: bounds, viewport: viewport, transform: transform, visited: [], textGeometry: textGeometry)
    }

    private func path(for value: String?, in scope: Scope, bounds: CGRect, viewport: CGSize,
                      transform: CGAffineTransform, visited: Set<ReaderEPUBReference>, textGeometry: TextGeometry) throws -> CGPath? {
        if let basic = value.flatMap(ReaderEPUBBasicClip.init) {
            return Self.map(basic.path(in: .svg(fill: bounds, stroke: bounds, viewport: CGRect(origin: .zero, size: viewport)),
                                       margin: nil, em: 16), through: transform)
        }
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
            target = document.scope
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

private struct ReaderEPUBBasicClip {
    private enum Shape {
        case box
        case inset([String], Corners?)
        case rect([String], Corners?)
        case xywh([String], Corners?)
        case ellipse(String, String?, ReaderEPUBMaskImage.Position)
        case polygon([(String, String)], CGPathFillRule)
        case path(CGPath)
    }

    private struct Corners {
        let horizontal: [String]
        let vertical: [String]

        init?(_ tokens: ArraySlice<Substring>) {
            let sides = tokens.joined(separator: " ").split(separator: "/", omittingEmptySubsequences: false)
            guard (1...2).contains(sides.count) else { return nil }
            let radii = sides.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
            guard radii.allSatisfy({
                (1...4).contains($0.count) && $0.allSatisfy { ReaderEPUBMaskImage.isLength($0, negative: false) }
            }) else { return nil }
            horizontal = Self.expand(radii[0])
            vertical = Self.expand(radii.last!)
        }

        static func expand<T>(_ values: [T]) -> [T] {
            let second = values.count > 1 ? values[1] : values[0]
            return [values[0], second, values.count > 2 ? values[2] : values[0], values.count > 3 ? values[3] : second]
        }

        func path(in rect: CGRect, em: CGFloat) -> CGPath {
            var x = horizontal.map { ReaderEPUBFixedPage.length($0, relative: rect.width, em: em) ?? 0 }
            var y = vertical.map { ReaderEPUBFixedPage.length($0, relative: rect.height, em: em) ?? 0 }
            let sides = [(rect.width, x[0] + x[1]), (rect.width, x[3] + x[2]),
                         (rect.height, y[0] + y[3]), (rect.height, y[1] + y[2])]
            let factor = sides.reduce(CGFloat(1)) { $1.1 > 0 ? min($0, $1.0 / $1.1) : $0 }
            let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                          CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
            let path = CGMutablePath()
            for index in points.indices {
                x[index] *= factor
                y[index] *= factor
            }
            path.move(to: CGPoint(x: rect.minX + x[0], y: rect.minY))
            for (order, index) in [1, 2, 3, 0].enumerated() {
                let point = points[index]
                guard x[index] > 0, y[index] > 0 else {
                    path.addLine(to: point)
                    continue
                }
                let center = CGPoint(x: point.x + (index == 0 || index == 3 ? x[index] : -x[index]),
                                     y: point.y + (index < 2 ? y[index] : -y[index]))
                let transform = CGAffineTransform(a: x[index], b: 0, c: 0, d: y[index], tx: center.x, ty: center.y)
                path.addRelativeArc(center: .zero, radius: 1, startAngle: CGFloat(order - 1) * .pi / 2,
                                    delta: .pi / 2, transform: transform)
            }
            path.closeSubpath()
            return path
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
        let tokens = ReaderEPUBCSS.words(in: args)
        switch name {
        case "circle", "ellipse":
            let at = tokens.firstIndex(of: "at") ?? tokens.endIndex
            let radii = tokens[..<at].map(String.init)
            guard radii.isEmpty || radii.count == (name == "circle" ? 1 : 2),
                  radii.allSatisfy({ $0 == "closest-side" || $0 == "farthest-side" || ReaderEPUBMaskImage.isLength($0, negative: false) }),
                  let position = ReaderEPUBMaskImage.Position.parse(at == tokens.endIndex ? "center" :
                    tokens[(at + 1)...].joined(separator: " ")) else { return nil }
            return .ellipse(radii.first ?? "closest-side", name == "ellipse" ? (radii.last ?? "closest-side") : nil, position)
        case "inset", "rect", "xywh":
            let round = tokens.firstIndex(of: "round") ?? tokens.endIndex
            let values = tokens[..<round].map(String.init)
            guard name == "inset" ? (1...4).contains(values.count) : values.count == 4 else { return nil }
            guard values.enumerated().allSatisfy({ index, value in
                (name == "rect" && value == "auto") || ReaderEPUBMaskImage.isLength(value, negative: name != "xywh" || index < 2)
            }) else { return nil }
            let corners = round == tokens.endIndex ? nil : Corners(tokens[(round + 1)...])
            guard round == tokens.endIndex || corners != nil else { return nil }
            switch name {
            case "inset": return .inset(Corners.expand(values), corners)
            case "rect": return .rect(values, corners)
            default: return .xywh(values, corners)
            }
        case "polygon", "path":
            var parts = ReaderEPUBCSS.components(args, separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            let rule: CGPathFillRule = parts.first == "evenodd" ? .evenOdd : .winding
            if parts.first == "evenodd" || parts.first == "nonzero" { parts.removeFirst() }
            if name == "path" {
                guard parts.count == 1, let quote = parts[0].first, quote == "\"" || quote == "'",
                      parts[0].count >= 2, parts[0].last == quote,
                      let outline = ReaderEPUBFixedPage.path(String(parts[0].dropFirst().dropLast())) else { return nil }
                return .path(outline.normalized(using: rule))
            }
            guard (3...1024).contains(parts.count) else { return nil }
            var vertices: [(String, String)] = []
            for part in parts {
                let point = part.split(whereSeparator: \.isWhitespace).map(String.init)
                guard point.count == 2, point.allSatisfy({ ReaderEPUBMaskImage.isLength($0) }) else { return nil }
                vertices.append((point[0], point[1]))
            }
            return .polygon(vertices, rule)
        default:
            return nil
        }
    }

    func path(in geometry: ReaderEPUBMaskImage.Geometry, margin: CGRect?, em: CGFloat) -> CGPath {
        let frame = (usesMargin ? margin : nil) ?? geometry.rect(for: box)
        guard !frame.isNull, !frame.isInfinite else { return CGMutablePath() }
        func length(_ value: String, _ relative: CGFloat) -> CGFloat {
            ReaderEPUBFixedPage.length(value, relative: relative, em: em) ?? 0
        }
        func rectangle(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ corners: Corners?) -> CGPath {
            guard width > 0, height > 0 else { return CGMutablePath() }
            let rect = CGRect(x: frame.minX + x, y: frame.minY + y, width: width, height: height)
            return corners?.path(in: rect, em: em) ?? CGPath(rect: rect, transform: nil)
        }
        switch shape {
        case .box:
            return rectangle(0, 0, frame.width, frame.height, nil)
        case let .inset(values, corners):
            let left = length(values[3], frame.width)
            let top = length(values[0], frame.height)
            return rectangle(left, top, frame.width - left - length(values[1], frame.width),
                             frame.height - top - length(values[2], frame.height), corners)
        case let .rect(values, corners):
            let left = length(values[3], frame.width)
            let top = length(values[0], frame.height)
            let right = values[1] == "auto" ? frame.width : length(values[1], frame.width)
            let bottom = values[2] == "auto" ? frame.height : length(values[2], frame.height)
            return rectangle(left, top, right - left, bottom - top, corners)
        case let .xywh(values, corners):
            return rectangle(length(values[0], frame.width), length(values[1], frame.height),
                             length(values[2], frame.width), length(values[3], frame.height), corners)
        case let .ellipse(horizontal, vertical, position):
            let x = position.x.offset(freeSpace: frame.width, em: em)
            let y = position.y.offset(freeSpace: frame.height, em: em)
            func radius(_ value: String, edges: [CGFloat], relative: CGFloat) -> CGFloat {
                switch value {
                case "closest-side": return edges.min() ?? 0
                case "farthest-side": return edges.max() ?? 0
                default: return length(value, relative)
                }
            }
            let horizontalEdges = [abs(x), abs(frame.width - x)]
            let verticalEdges = [abs(y), abs(frame.height - y)]
            let rx = vertical == nil
                ? radius(horizontal, edges: horizontalEdges + verticalEdges, relative: hypot(frame.width, frame.height) / sqrt(2))
                : radius(horizontal, edges: horizontalEdges, relative: frame.width)
            let ry = vertical.map { radius($0, edges: verticalEdges, relative: frame.height) } ?? rx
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
        }
    }
}
