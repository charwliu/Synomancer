import CoreGraphics
import Foundation

/// Resolves repeatable SVG paint servers without adding their content to the reading order.
final class ReaderEPUBSVGPatterns {
    typealias Scope = ReaderEPUBSVGResources.Scope
    typealias Element = ReaderEPUBChapter.Element

    fileprivate enum Units: String {
        case userSpaceOnUse, objectBoundingBox
    }

    struct Definition {
        let visited: Set<ReaderEPUBReference>
        let scope: Scope
        let source: Element
        let inherited: [String: String]
        let attributes: [String: String]
        let viewBox: CGRect?
        fileprivate let units: Units
        fileprivate let contentUnits: Units
        let transform: CGAffineTransform

        func tile(in bounds: CGRect, viewport: CGRect) -> Tile? {
            let objectUnits = units == .objectBoundingBox
            let basis = objectUnits ? CGRect(x: 0, y: 0, width: 1, height: 1) : viewport
            guard !basis.isEmpty, !objectUnits || !bounds.isEmpty,
                  viewBox != nil || contentUnits != .objectBoundingBox || !bounds.isEmpty else { return nil }
            func position(_ key: String, extent: CGFloat, origin: CGFloat) -> CGFloat {
                guard let value = attributes[key] else { return 0 }
                let offset = ReaderEPUBFixedPage.length(value, relative: extent) ?? 0
                return offset + (value.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("%") ? origin : 0)
            }
            let width = ReaderEPUBFixedPage.length(attributes["width"], relative: basis.width) ?? 0
            let height = ReaderEPUBFixedPage.length(attributes["height"], relative: basis.height) ?? 0
            guard width > 0, height > 0 else { return nil }
            let raw = CGRect(x: position("x", extent: basis.width, origin: basis.minX),
                             y: position("y", extent: basis.height, origin: basis.minY), width: width, height: height)
            let basisTransform = objectUnits
                ? CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
                : .identity
            let rect = raw.applying(basisTransform)
            let paint = basisTransform.inverted().concatenating(transform).concatenating(basisTransform)
            guard !rect.isEmpty, [rect.minX, rect.minY, rect.width, rect.height,
                                  paint.a, paint.b, paint.c, paint.d, paint.tx, paint.ty].allSatisfy(\.isFinite) else { return nil }
            let objectContent = contentUnits == .objectBoundingBox
            let contentViewport = viewBox ?? (objectContent ? CGRect(x: 0, y: 0, width: 1, height: 1) : viewport)
            let contentTransform = viewBox == nil && objectContent
                ? CGAffineTransform(scaleX: bounds.width, y: bounds.height) : .identity
            return Tile(rect: rect, transform: paint, contentViewport: contentViewport, contentTransform: contentTransform)
        }
    }

    struct Tile {
        let rect: CGRect
        let transform: CGAffineTransform
        let contentViewport: CGRect
        let contentTransform: CGAffineTransform
    }

    struct Paint {
        let rect: CGRect
        let transform: CGAffineTransform
        let layers: [ReaderEPUBFixedPage.Layer]
        let opacity: CGFloat

        func draw(in context: CGContext, pixelLimit: Int?,
                  drawImage: ((ReaderEPUBReference, CGRect, CGContext, CGFloat?, Bool) -> Void)?) {
            guard !layers.isEmpty, opacity > 0 else { return }
            let device = transform.concatenating(context.userSpaceToDeviceSpaceTransform)
            let densityX = hypot(device.a, device.b)
            let densityY = hypot(device.c, device.d)
            let targetWidth = max(1, rect.width * densityX)
            let targetHeight = max(1, rect.height * densityY)
            guard densityX.isFinite, densityY.isFinite, densityX > 0, densityY > 0,
                  targetWidth.isFinite, targetHeight.isFinite else { return }
            let limit = max(1, min(pixelLimit ?? 1_048_576, 1_048_576))
            let reduction = min(1, 2048 / targetWidth, 2048 / targetHeight, sqrt(CGFloat(limit) / targetWidth / targetHeight))
            let width = max(1, Int((targetWidth * reduction).rounded(.down)))
            let height = max(1, Int((targetHeight * reduction).rounded(.down)))
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: CGFloat(width) / rect.width, y: -CGFloat(height) / rect.height)
            ReaderEPUBFixedPage.drawLayers(layers, in: bitmap, scale: max(CGFloat(width) / rect.width, CGFloat(height) / rect.height),
                                          maskPixels: max(1, limit / 2), drawImage: drawImage)
            guard let image = bitmap.makeImage() else { return }
            // Minified cells are averaged along the subpixel axes before tiling.
            let step = CGSize(width: max(rect.width, 1 / densityX), height: max(rect.height, 1 / densityY))
            guard step.width.isFinite, step.height.isFinite else { return }
            context.concatenate(transform)
            context.translateBy(x: rect.minX, y: rect.minY + step.height)
            context.scaleBy(x: 1, y: -1)
            context.setAlpha(opacity)
            fill(with: image, step: step, in: context)
        }

        private func fill(with image: CGImage, step: CGSize, in context: CGContext) {
            let visible = context.boundingBoxOfClipPath
            guard !visible.isEmpty, [visible.minX, visible.minY, visible.maxX, visible.maxY].allSatisfy(\.isFinite) else { return }
            var tile = image
            var period = step
            // Batch dense repeats into an atlas. All repeats in the atlas land on whole pixels.
            let columns = visible.width / step.width
            let rows = visible.height / step.height
            if columns * rows > 4096 {
                let across = Int(min(1024, max(1, ceil(columns / 64))))
                let down = Int(min(1024, max(1, ceil(rows / 64))))
                let cellWidth = min(image.width, 1024 / across)
                let cellHeight = min(image.height, 1024 / down)
                let cell = CGRect(x: 0, y: 0, width: cellWidth, height: cellHeight)
                if let atlas = CGContext(data: nil, width: cellWidth * across, height: cellHeight * down,
                                         bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                             | CGBitmapInfo.byteOrder32Big.rawValue) {
                    atlas.draw(image, in: cell, byTiling: true)
                    if let shelf = atlas.makeImage() {
                        tile = shelf
                        period = CGSize(width: step.width * CGFloat(across), height: step.height * CGFloat(down))
                    }
                }
            }

            let firstX = floor(visible.minX / period.width)
            let firstY = floor(visible.minY / period.height)
            let countX = ceil(visible.maxX / period.width) - firstX
            let countY = ceil(visible.maxY / period.height) - firstY
            guard countX.isFinite, countY.isFinite, countX > 0, countY > 0 else { return }
            if countX * countY > 16_384 {
                // Keep drawing bounded for extreme transforms that expose an unusually large tile grid.
                context.draw(tile, in: CGRect(origin: CGPoint(x: firstX * period.width, y: firstY * period.height),
                                              size: period), byTiling: true)
                return
            }
            context.setShouldAntialias(false)
            // Place each repeat at its authored coordinate so fractional device spacing never accumulates drift.
            for row in 0..<Int(countY) {
                let y = (firstY + CGFloat(row)) * period.height
                for column in 0..<Int(countX) {
                    let x = (firstX + CGFloat(column)) * period.width
                    context.draw(tile, in: CGRect(origin: CGPoint(x: x, y: y), size: period))
                }
            }
        }
    }

    private let page: Scope
    private let resources: ReaderEPUBSVGResources?

    init(scope: Scope, resources: ReaderEPUBSVGResources?) {
        page = scope
        self.resources = resources
    }

    func supportsPaint(_ value: String?, viewport: CGSize, inheritedKeys: Set<String>) -> Bool {
        guard let value, let address = ReaderEPUBCSS.address(in: value[...]),
              let definition = definition(for: address.url, inheritedKeys: inheritedKeys, chain: []) else { return true }
        guard definition.scope.chapter.reference.path != page.chapter.reference.path else { return true }
        let size = definition.viewBox?.size ?? (definition.contentUnits == .objectBoundingBox
                                                ? CGSize(width: 1, height: 1) : viewport)
        if size.width == 0 || size.height == 0 { return true }
        return ReaderEPUBFixedPage.supportsMaskContent(in: definition.scope, root: definition.source, viewport: size)
    }

    func definition(for address: String, inheritedKeys: Set<String>, chain: Set<ReaderEPUBReference>) -> Definition? {
        guard let start = ReaderEPUBReference(href: address, from: page.chapter.reference.path),
              let (rootScope, root) = target(start) else { return nil }
        var scope = rootScope
        var element = root
        var reference = start
        var visited = chain
        var artwork: (scope: Scope, source: Element)?
        var attributes: [String: String] = [:]
        let keys = ["x", "y", "width", "height", "patternUnits", "patternContentUnits", "patternTransform", "viewBox", "preserveAspectRatio"]
        let initialDepth = chain.count
        while true {
            guard !Task.isCancelled, visited.count < min(32, initialDepth + 16), visited.insert(reference).inserted else { return nil }
            let style = scope.css.declarations(for: element)
            for key in keys where attributes[key] == nil {
                attributes[key] = (key == "patternTransform" ? style["transform"] : nil)
                    ?? element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if artwork == nil, scope.children[element.path, default: []].contains(where: {
                !["title", "desc", "metadata"].contains($0.name)
            }) {
                artwork = (scope, element)
            }
            guard let href = element.attributes["href"] else { break }
            guard let next = ReaderEPUBReference(href: href, from: reference.path),
                  reference.path == page.chapter.reference.path || reference.path == next.path,
                  let (nextScope, template) = target(next) else { return nil }
            reference = next
            scope = nextScope
            element = template
        }
        guard let units = Units(rawValue: attributes["patternUnits"] ?? "objectBoundingBox"),
              let contentUnits = Units(rawValue: attributes["patternContentUnits"] ?? "userSpaceOnUse") else { return nil }
        let transform: CGAffineTransform
        if let raw = attributes["patternTransform"], raw != "none" {
            guard let value = ReaderEPUBFixedPage.affine(raw), value.a * value.d != value.b * value.c else { return nil }
            transform = value
        } else { transform = .identity }
        let viewBox = attributes["viewBox"].flatMap(ReaderEPUBFixedPage.viewBox)
        guard attributes["viewBox"] == nil || viewBox != nil,
              ["x", "y", "width", "height"].allSatisfy({ key in
                  attributes[key].map { ReaderEPUBFixedPage.length($0, relative: 1) != nil } ?? true
              }) else { return nil }
        let source = artwork ?? (rootScope, root)
        var inherited = ReaderEPUBSVGMasks.inheritedPaint(for: root, in: rootScope, keys: inheritedKeys)
        for (key, value) in rootScope.properties(of: root) where inheritedKeys.contains(key) && value != "inherit" {
            inherited[key] = value
        }
        // Resolve inherited paint URLs in the template caller's document before crossing the scope boundary.
        if rootScope.chapter.reference.path != source.scope.chapter.reference.path {
            for key in ["fill", "stroke"] {
                if let value = inherited[key], let address = ReaderEPUBCSS.address(in: value[...]) {
                    inherited[key] = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return Definition(visited: visited, scope: source.scope, source: source.source, inherited: inherited,
                          attributes: attributes, viewBox: viewBox, units: units, contentUnits: contentUnits, transform: transform)
    }

    private func target(_ reference: ReaderEPUBReference) -> (Scope, Element)? {
        guard let fragment = reference.fragment else { return nil }
        let scope: Scope
        if reference.path == page.chapter.reference.path { scope = page }
        else {
            guard let resource = try? resources?.document(for: reference) else { return nil }
            scope = resource.scope
        }
        guard let element = scope.chapter.element(withFragment: fragment),
              element.name == "pattern", element.namespace == ReaderEPUBMarkup.svgNamespace else { return nil }
        return (scope, element)
    }
}
