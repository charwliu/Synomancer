import CoreGraphics
import Foundation

struct ReaderEPUBSVGMask {
    enum Mode: String {
        case alpha, luminance
    }

    enum Composite: String {
        case add, subtract, intersect, exclude

        func coverage(source: UInt8, destination: UInt8) -> UInt8 {
            let source = Int(source)
            let destination = Int(destination)
            let numerator = switch self {
            case .add: 255 * source + (255 - source) * destination
            case .subtract: source * (255 - destination)
            case .intersect: source * destination
            case .exclude: source * (255 - destination) + (255 - source) * destination
            }
            return UInt8((numerator + 127) / 255)
        }

        func bounds(source: CGRect, destination: CGRect) -> CGRect {
            switch self {
            case .add, .exclude: source.union(destination)
            case .subtract: source
            case .intersect: source.intersection(destination)
            }
        }
    }

    struct Content {
        let region: CGPath
        let mode: Mode
        let linearLuminance: Bool
        let layers: [ReaderEPUBFixedPage.Layer]

        var bounds: CGRect { layers.isEmpty ? .null : region.boundingBoxOfPath }
    }

    struct MaskLayer {
        let content: Content?
        let composite: Composite
    }

    private let sources: [MaskLayer]
    let depth: Int
    private let rasterPasses: Int
    let bounds: CGRect

    init(sources: [MaskLayer]) {
        self.sources = sources
        var depth = 1
        var rasterPasses = 0
        var bounds: CGRect = .null
        for (index, source) in sources.reversed().enumerated() {
            let content = source.content?.bounds ?? .null
            bounds = index == 0 ? content : source.composite.bounds(source: content, destination: bounds)
            if let layers = source.content?.layers, !layers.isEmpty {
                rasterPasses += 1
                for nested in layers.lazy.flatMap(\.groupsStarting).compactMap(\.mask) {
                    depth = max(depth, nested.depth + 1)
                    rasterPasses += nested.rasterPasses
                }
            }
        }
        self.depth = depth
        self.rasterPasses = rasterPasses
        self.bounds = bounds
    }

    func apply(in context: CGContext, within source: CGRect, pixelLimit: Int?,
               draw: ([ReaderEPUBFixedPage.Layer], CGContext, CGFloat, Int) -> Void) -> Bool {
        let rect = source.intersection(bounds).intersection(context.boundingBoxOfClipPath)
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite else { return false }
        let transform = context.userSpaceToDeviceSpaceTransform
        let targetWidth = max(1, rect.width * hypot(transform.a, transform.b))
        let targetHeight = max(1, rect.height * hypot(transform.c, transform.d))
        guard targetWidth.isFinite, targetHeight.isFinite else { return false }
        // Composite each source in the same raster grid and reuse one bitmap for all layers.
        // Bound concurrent storage by depth and total pixel work by the number of passes.
        let limit = pixelLimit ?? max(1, min(4_194_304, 10_000_000 / depth, 16_777_216 / max(1, rasterPasses)))
        let scale = min(1, 4096 / targetWidth, 4096 / targetHeight,
                        sqrt(CGFloat(limit) / targetWidth / targetHeight))
        let width = max(1, Int((targetWidth * scale).rounded(.down)))
        let height = max(1, Int((targetHeight * scale).rounded(.down)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                         | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        var coverage = Data(count: width * height)
        let single = sources.count == 1
        for (index, source) in sources.reversed().enumerated() {
            let composite = index == 0 ? Composite.add : source.composite
            guard let content = source.content, content.bounds.intersects(rect) else {
                if composite == .subtract || composite == .intersect {
                    coverage.resetBytes(in: 0..<coverage.count)
                }
                continue
            }
            bitmap.saveGState()
            bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: CGFloat(width) / rect.width, y: -CGFloat(height) / rect.height)
            bitmap.translateBy(x: -rect.minX, y: -rect.minY)
            if !single {
                bitmap.addPath(content.region)
                bitmap.clip()
            }
            draw(content.layers, bitmap, max(CGFloat(width) / rect.width, CGFloat(height) / rect.height), limit)
            bitmap.restoreGState()
            coverage.withUnsafeMutableBytes { output in
                let pixels = output.bindMemory(to: UInt8.self)
                for row in 0..<height {
                    let sourceRow = bytes.advanced(by: row * bitmap.bytesPerRow)
                    let destination = (height - 1 - row) * width
                    for column in 0..<width {
                        let value = Self.coverage(sourceRow.advanced(by: 4 * column), mode: content.mode,
                                                  linearLuminance: content.linearLuminance)
                        let offset = destination + column
                        pixels[offset] = index == 0 ? value : composite.coverage(source: value, destination: pixels[offset])
                    }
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
        if single, let content = sources.first?.content {
            context.addPath(content.region)
            context.clip()
        }
        return true
    }

    private static let linearComponents: [Double] = (0...255).map {
        let value = Double($0) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private static func coverage(_ pixel: UnsafePointer<UInt8>, mode: Mode, linearLuminance: Bool) -> UInt8 {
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

    private struct LayerReference {
        let address: String?
        let mode: Mode?
        let composite: ReaderEPUBSVGMask.Composite
    }

    private enum Source {
        case none
        case layers([LayerReference])
        case unsupported
    }

    private static let maximumDepth = 64
    static let maximumExpandedNodes = 100_000
    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var validated: [ReaderEPUBReference: CGSize] = [:]
    private var remainingValidationNodes = maximumExpandedNodes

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
        guard case .layers(let layers) = Self.source(properties) else { return false }
        return layers.contains {
            guard let address = $0.address, let definition = definition(address, in: page) else { return false }
            return usesObjectBounds(definition.element) || Self.usesObjectContent(definition.element)
        }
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

    func plans(for properties: [String: String], objectBounds: CGRect, viewport: CGSize, transform: CGAffineTransform,
               visited: Set<ReaderEPUBReference>) -> [(plan: Plan?, composite: ReaderEPUBSVGMask.Composite)]? {
        switch Self.source(properties) {
        case .none: return nil
        case .unsupported: return []
        case .layers(let layers):
            return layers.map { layer in
                let plan = layer.address.flatMap {
                    self.plan(for: $0, mode: layer.mode, objectBounds: objectBounds, viewport: viewport,
                              transform: transform, visited: visited)
                }
                return (plan, layer.composite)
            }
        }
    }

    private func plan(for address: String, mode: Mode?, objectBounds: CGRect, viewport: CGSize,
                      transform: CGAffineTransform, visited: Set<ReaderEPUBReference>) -> Plan? {
        guard let (reference, scope, element) = definition(address, in: page),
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
        let mode = mode ?? style["mask-type"].flatMap(Mode.init(rawValue:)) ?? .luminance
        let linear = inheritedColorInterpolation(at: element.path, in: scope) == "linearrgb"
        return Plan(reference: reference, scope: scope, element: element, region: region, transform: objectContent ? fractionToPage : transform,
                    viewport: objectContent ? CGSize(width: 1, height: 1) : viewport, mode: mode, linearLuminance: linear)
    }

    private func supports(_ properties: [String: String], in origin: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        switch Self.source(properties) {
        case .none: return true
        case .unsupported: return false
        case .layers(let layers):
            return layers.allSatisfy {
                guard let address = $0.address else { return true }
                return supports(address, in: origin, viewport: viewport, visited: visited)
            }
        }
    }

    private func supports(_ address: String, in origin: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        guard remainingValidationNodes > 0 else { return false }
        remainingValidationNodes -= 1
        guard let (reference, scope, element) = definition(address, in: origin) else { return true }
        guard visited.count < Self.maximumDepth, !visited.contains(reference), !Task.isCancelled else { return false }
        let contentViewport = Self.usesObjectContent(element) ? CGSize(width: 1, height: 1) : viewport
        if visited.isEmpty, validated[reference] == contentViewport { return true }
        let own = scope.properties(of: element)
        if let type = own["mask-type"], Mode(rawValue: type) == nil { return false }
        if let units = Self.unit("maskUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
        if let units = Self.unit("maskContentUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
        // SVG 1.1 applies author transforms to the graphics in a mask, not to its mask element.
        if let transform = own["transform"], transform != "none" { return false }
        let next = visited.union([reference])
        if !supports(own, in: scope, viewport: contentViewport, visited: next)
            || !supportsChildren(of: element, in: scope, viewport: contentViewport, visited: next) { return false }
        if scope.chapter.reference.path != origin.chapter.reference.path,
           !ReaderEPUBFixedPage.supportsMaskContent(in: scope, root: element, viewport: contentViewport) { return false }
        if visited.isEmpty { validated[reference] = contentViewport }
        return true
    }

    private func supportsChildren(of parent: Element, in scope: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        for child in scope.children[parent.path, default: []] {
            if ["defs", "mask", "clippath", "title", "desc", "metadata"].contains(child.name) { continue }
            guard remainingValidationNodes > 0 else { return false }
            remainingValidationNodes -= 1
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
            if case .layers(let layers) = Self.source(properties) {
                for layer in layers {
                    if let address = layer.address, let (reference, _, mask) = definition(address, in: page),
                       reference.path == page.chapter.reference.path { visit(mask) }
                }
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

    static func shorthand(_ value: String) -> [String: String]? {
        var images: [String] = []
        var modes: [String] = []
        var operations: [String] = []
        for component in ReaderEPUBCSS.components(value[...], separatedBy: ",") {
            var remaining = component.drop(while: \.isWhitespace)
            guard !remaining.isEmpty else { return nil }
            var image: String?
            var mode: String?
            var operation: String?
            while !remaining.isEmpty {
                if let address = ReaderEPUBCSS.address(in: remaining) {
                    guard image == nil else { return nil }
                    image = String(remaining[..<address.rest.startIndex])
                    remaining = address.rest.drop(while: \.isWhitespace)
                    continue
                }
                let token = remaining.prefix(while: { !$0.isWhitespace })
                let keyword = token.lowercased()
                switch keyword {
                case "none" where image == nil: image = keyword
                case "match-source", "alpha", "luminance":
                    guard mode == nil else { return nil }
                    mode = keyword
                case "add", "subtract", "intersect", "exclude":
                    guard operation == nil else { return nil }
                    operation = keyword
                default: return nil
                }
                remaining = remaining.dropFirst(token.count).drop(while: \.isWhitespace)
            }
            images.append(image ?? "none")
            modes.append(mode ?? "match-source")
            operations.append(operation ?? "add")
        }
        return ["mask-image": images.joined(separator: ","), "mask-mode": modes.joined(separator: ","),
                "mask-composite": operations.joined(separator: ",")]
    }

    private static func source(_ properties: [String: String]) -> Source {
        let presentation = properties["mask"].map { shorthand($0) ?? ["mask-image": $0] } ?? [:]
        guard let images = properties["mask-image"] ?? presentation["mask-image"] else { return .none }
        let imageList = ReaderEPUBCSS.components(images[...], separatedBy: ",")
        if imageList.count == 1, images.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" { return .none }

        func keywords(_ key: String, default initial: String) -> [String] {
            (properties[key] ?? presentation[key] ?? initial).components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        }
        let modes = keywords("mask-mode", default: "match-source")
        let operationNames = keywords("mask-composite", default: "add")
        let operations = operationNames.compactMap(ReaderEPUBSVGMask.Composite.init(rawValue:))
        guard modes.allSatisfy({ $0 == "match-source" || Mode(rawValue: $0) != nil }),
              operations.count == operationNames.count else { return .unsupported }
        var layers: [LayerReference] = []
        for (index, image) in imageList.enumerated() {
            let url: String?
            if image.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
                url = nil
            } else {
                guard let address = ReaderEPUBCSS.address(in: image), address.url.contains("#"),
                      address.rest.allSatisfy(\.isWhitespace) else { return .unsupported }
                url = address.url
            }
            layers.append(LayerReference(address: url, mode: Mode(rawValue: modes[index % modes.count]),
                                         composite: operations[index % operations.count]))
        }
        return .layers(layers)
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
