import CoreGraphics
import Foundation

struct ReaderEPUBSVGMask {
    enum Mode: String {
        case alpha, luminance
    }

    let region: CGPath
    let mode: Mode
    let linearLuminance: Bool
    let layers: [ReaderEPUBFixedPage.Layer]
    let depth: Int

    init(region: CGPath, mode: Mode, linearLuminance: Bool, layers: [ReaderEPUBFixedPage.Layer]) {
        self.region = region
        self.mode = mode
        self.linearLuminance = linearLuminance
        self.layers = layers
        self.depth = 1 + (layers.lazy.flatMap(\.groupsStarting).compactMap { $0.mask?.depth }.max() ?? 0)
    }

    static var transparent: Self { .init(region: CGMutablePath(), mode: .alpha, linearLuminance: false, layers: []) }

    var bounds: CGRect { region.boundingBoxOfPath }

    func apply(in context: CGContext, within source: CGRect, pixelLimit: Int?,
               draw: ([ReaderEPUBFixedPage.Layer], CGContext, CGFloat, Int) -> Void) -> Bool {
        let rect = source.intersection(bounds).intersection(context.boundingBoxOfClipPath)
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite, !layers.isEmpty else { return false }
        let transform = context.userSpaceToDeviceSpaceTransform
        let targetWidth = max(1, rect.width * hypot(transform.a, transform.b))
        let targetHeight = max(1, rect.height * hypot(transform.c, transform.d))
        guard targetWidth.isFinite, targetHeight.isFinite else { return false }
        // Split the raster budget along the longest chain of nested masks. Unrelated masks render sequentially.
        let limit = pixelLimit ?? min(4_194_304, 10_000_000 / depth)
        let scale = min(1, 4096 / targetWidth, 4096 / targetHeight,
                        sqrt(CGFloat(limit) / targetWidth / targetHeight))
        let width = max(1, Int((targetWidth * scale).rounded(.down)))
        let height = max(1, Int((targetHeight * scale).rounded(.down)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                         | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: CGFloat(width) / rect.width, y: -CGFloat(height) / rect.height)
        bitmap.translateBy(x: -rect.minX, y: -rect.minY)
        draw(layers, bitmap, max(CGFloat(width) / rect.width, CGFloat(height) / rect.height), limit)

        var coverage = Data(count: width * height)
        coverage.withUnsafeMutableBytes { output in
            let pixels = output.bindMemory(to: UInt8.self)
            for row in 0..<height {
                let sourceRow = bytes.advanced(by: row * bitmap.bytesPerRow)
                for column in 0..<width {
                    let rgba = sourceRow.advanced(by: 4 * column)
                    // The mask image is drawn into the reader's top-left coordinate system.
                    pixels[(height - 1 - row) * width + column] = self.coverage(rgba)
                }
            }
        }
        guard let provider = CGDataProvider(data: coverage as CFData),
              let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return false }
        context.clip(to: rect, mask: mask)
        context.addPath(region)
        context.clip()
        return true
    }

    private static let linearComponents: [Double] = (0...255).map {
        let value = Double($0) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private func coverage(_ pixel: UnsafePointer<UInt8>) -> UInt8 {
        let alpha = pixel[3]
        if mode == .alpha || alpha == 0 { return alpha }
        if linearLuminance {
            func linear(_ channel: UInt8) -> Double {
                let unassociated = (Int(channel) * 255 + Int(alpha) / 2) / Int(alpha)
                return Self.linearComponents[min(255, unassociated)]
            }
            let luminance = 0.2125 * linear(pixel[0]) + 0.7154 * linear(pixel[1]) + 0.0721 * linear(pixel[2])
            return UInt8((luminance * Double(alpha)).rounded())
        }
        // RGB is premultiplied, so the weighted sum already includes the alpha multiplier.
        let luminance = 2125 * Int(pixel[0]) + 7154 * Int(pixel[1]) + 721 * Int(pixel[2])
        return UInt8((luminance + 5000) / 10_000)
    }
}

/// Resolves SVG masks without treating their definitions as book text or page artwork.
final class ReaderEPUBSVGMasks {
    typealias Element = ReaderEPUBChapter.Element
    typealias Mode = ReaderEPUBSVGMask.Mode
    typealias Scope = ReaderEPUBSVGResources.Scope

    struct Plan {
        let reference: ReaderEPUBReference
        let scope: Scope
        let element: Element
        let region: CGPath
        let transform: CGAffineTransform
        let viewport: CGSize
        let mode: Mode
        let linearLuminance: Bool
    }

    private enum Source {
        case none
        case reference(String, Mode?)
        case unsupported
    }

    private static let maximumDepth = 64
    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var validated: [ReaderEPUBReference: CGSize] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]], resources: ReaderEPUBSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    static func usesMask(_ properties: [String: String]) -> Bool {
        if case .none = source(properties) { return false }
        return true
    }

    func supports(_ properties: [String: String], viewport: CGSize) -> Bool {
        supports(properties, in: page, viewport: viewport, visited: [])
    }

    func needsObjectBounds(_ properties: [String: String]) -> Bool {
        guard case .reference(let address, _) = Self.source(properties), let definition = definition(address, in: page) else { return false }
        return usesObjectBounds(definition.element) || Self.usesObjectContent(definition.element)
    }

    static func inheritedPaint(for element: Element, in scope: Scope, keys: Set<String>) -> [String: String] {
        var paint: [String: String] = ["fill": "black", "stroke": "none"]
        for count in 0..<element.path.count {
            let path = Array(element.path.prefix(count))
            guard let ancestor = scope.chapter.element(at: path) else { continue }
            for (key, value) in scope.properties(of: ancestor) where keys.contains(key) && value != "inherit" {
                paint[key] = value
            }
        }
        return paint
    }

    func plan(for properties: [String: String], objectBounds: CGRect, viewport: CGSize,
              transform: CGAffineTransform, visited: Set<ReaderEPUBReference>) -> Plan? {
        guard case .reference(let address, let overwrite) = Self.source(properties),
              let (reference, scope, element) = definition(address, in: page),
              visited.count < Self.maximumDepth, !visited.contains(reference) else { return nil }
        let objectRegion = usesObjectBounds(element)
        let objectContent = Self.usesObjectContent(element)
        guard !(objectRegion || objectContent) || !objectBounds.isEmpty else { return nil }
        let style = scope.properties(of: element)
        let size = objectRegion ? CGSize(width: 1, height: 1) : viewport
        let x = ReaderEPUBFixedPage.length(style["x"] ?? "-10%", relative: size.width) ?? 0
        let y = ReaderEPUBFixedPage.length(style["y"] ?? "-10%", relative: size.height) ?? 0
        let width = ReaderEPUBFixedPage.length(style["width"] ?? "120%", relative: size.width) ?? 0
        let height = ReaderEPUBFixedPage.length(style["height"] ?? "120%", relative: size.height) ?? 0
        guard width > 0, height > 0 else { return nil }
        let fractionToPage = if objectRegion || objectContent {
            CGAffineTransform(translationX: objectBounds.minX, y: objectBounds.minY)
                .scaledBy(x: objectBounds.width, y: objectBounds.height).concatenating(transform)
        } else { transform }
        let regionTransform = objectRegion ? fractionToPage : transform
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let region = ReaderEPUBSVGClips.map(CGPath(rect: rect, transform: nil), through: regionTransform)
        let mode = overwrite ?? style["mask-type"].flatMap(Mode.init(rawValue:)) ?? .luminance
        let linear = inheritedColorInterpolation(at: element.path, in: scope) == "linearrgb"
        return Plan(reference: reference, scope: scope, element: element, region: region, transform: objectContent ? fractionToPage : transform,
                    viewport: objectContent ? CGSize(width: 1, height: 1) : viewport, mode: mode, linearLuminance: linear)
    }

    private func supports(_ properties: [String: String], in origin: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        switch Self.source(properties) {
        case .none: return true
        case .unsupported: return false
        case .reference(let address, _):
            guard let (reference, scope, element) = definition(address, in: origin) else { return true }
            guard visited.count < Self.maximumDepth, !visited.contains(reference), !Task.isCancelled else { return false }
            let contentViewport = Self.usesObjectContent(element) ? CGSize(width: 1, height: 1) : viewport
            if visited.isEmpty, validated[reference] == contentViewport { return true }
            let own = scope.properties(of: element)
            if let type = own["mask-type"], Mode(rawValue: type) == nil { return false }
            if let units = Self.unit("maskUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
            if let units = Self.unit("maskContentUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
            // There is no author transform on the SVG 1.1 mask source. Transforms on its graphics are handled by the SVG compositor.
            if let transform = own["transform"], transform != "none" { return false }
            let next = visited.union([reference])
            if !supports(own, in: scope, viewport: contentViewport, visited: next)
                || !supportsChildren(of: element, in: scope, viewport: contentViewport, visited: next) { return false }
            if scope.chapter.reference.path != origin.chapter.reference.path,
               !ReaderEPUBFixedPage.supportsMaskContent(in: scope, root: element, viewport: contentViewport) { return false }
            if visited.isEmpty { validated[reference] = contentViewport }
            return true
        }
    }

    private func supportsChildren(of parent: Element, in scope: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        for child in scope.children[parent.path, default: []] {
            if ["defs", "mask", "clippath", "title", "desc", "metadata"].contains(child.name) { continue }
            if !supports(scope.properties(of: child), in: scope, viewport: viewport, visited: visited) { return false }
            if child.name == "use", let href = child.attributes["href"], href.hasPrefix("#"),
               let reference = href.dropFirst().removingPercentEncoding.flatMap(scope.chapter.element(withFragment:)),
               !supports(scope.properties(of: reference), in: scope, viewport: viewport, visited: visited) { return false }
            if !supportsChildren(of: child, in: scope, viewport: viewport, visited: visited) { return false }
        }
        return true
    }

    func elementsUsed(by root: Element, clips: ReaderEPUBSVGClips) -> Set<[Int]> {
        var paths: Set<[Int]> = []
        func visit(_ element: Element) {
            guard !Task.isCancelled, paths.insert(element.path).inserted else { return }
            let properties = page.properties(of: element)
            if case .reference(let address, _) = Self.source(properties),
               let (reference, _, mask) = definition(address, in: page), reference.path == page.chapter.reference.path {
                visit(mask)
            }
            if let clip = clips.localDefinition(properties["clip-path"]) { visit(clip) }
            if element.name == "use", let fragment = properties["href"], fragment.hasPrefix("#"),
               let shape = fragment.dropFirst().removingPercentEncoding.flatMap(page.chapter.element(withFragment:)) {
                visit(shape)
            }
            for child in page.children[element.path, default: []]
                where !["defs", "mask", "clippath", "title", "desc", "metadata"].contains(child.name) {
                visit(child)
            }
        }
        visit(root)
        return paths
    }

    private static func source(_ properties: [String: String]) -> Source {
        let shorthand = properties["mask"]
        let image = properties["mask-image"]
        guard let raw = image ?? shorthand else { return .none }
        guard image == nil || shorthand == nil else { return .unsupported }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "none" { return .none }
        guard let address = ReaderEPUBCSS.address(in: value[...]), address.url.contains("#") else { return .unsupported }
        let suffix = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !suffix.isEmpty && (image != nil || properties["mask-mode"] != nil) { return .unsupported }
        let suppliedMode = suffix.isEmpty ? properties["mask-mode"] : suffix
        if let suppliedMode, suppliedMode != "match-source" {
            guard let mode = Mode(rawValue: suppliedMode) else { return .unsupported }
            return .reference(address.url, mode)
        }
        return .reference(address.url, nil)
    }

    private func definition(_ address: String, in origin: Scope) -> (reference: ReaderEPUBReference, scope: Scope, element: Element)? {
        guard let reference = ReaderEPUBReference(href: address, from: origin.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let target: Scope
        if reference.path == origin.chapter.reference.path {
            target = origin
        } else {
            // A referenced SVG is static. Its own references stay within that file.
            guard origin.chapter.reference.path == page.chapter.reference.path,
                  let document = try? resources?.document(for: reference) else { return nil }
            target = document.scope
        }
        guard let element = target.chapter.element(withFragment: fragment),
              element.namespace == ReaderEPUBMarkup.svgNamespace, element.name == "mask" else { return nil }
        return (reference, target, element)
    }

    private static func unit(_ key: String, in element: Element) -> String? {
        element.attributes[key] ?? element.attributes[key.lowercased()]
    }

    private func usesObjectBounds(_ element: Element) -> Bool {
        Self.unit("maskUnits", in: element) != "userSpaceOnUse"
    }

    static func usesObjectContent(_ element: Element) -> Bool {
        unit("maskContentUnits", in: element) == "objectBoundingBox"
    }

    private func inheritedColorInterpolation(at path: [Int], in scope: Scope) -> String? {
        var path = path
        while let element = scope.chapter.element(at: path) {
            if let value = scope.properties(of: element)["color-interpolation"]?.lowercased(), value != "inherit" {
                return value
            }
            if path.isEmpty { break }
            path.removeLast()
        }
        return nil
    }
}
