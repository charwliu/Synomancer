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

/// Resolves same-document SVG mask sources without treating the definition as book text or page artwork.
final class ReaderEPUBSVGMasks {
    typealias Element = ReaderEPUBChapter.Element
    typealias Mode = ReaderEPUBSVGMask.Mode

    struct Plan {
        let element: Element
        let region: CGPath
        let transform: CGAffineTransform
        let viewport: CGSize
        let mode: Mode
        let linearLuminance: Bool
    }

    private enum Source {
        case none
        case local(String, Mode?)
        case unsupported
    }

    private static let maximumDepth = 64
    private let chapter: ReaderEPUBChapter
    private let css: ReaderEPUBCSS
    private let children: [[Int]: [Element]]
    private var validated = Set<[Int]>()

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [Element]]) {
        self.chapter = chapter
        self.css = css
        self.children = children
    }

    static func usesMask(_ properties: [String: String]) -> Bool {
        if case .none = source(properties) { return false }
        return true
    }

    func supports(_ properties: [String: String]) -> Bool {
        supports(properties, visited: [])
    }

    func needsObjectBounds(_ properties: [String: String]) -> Bool {
        guard case .local(let fragment, _) = Self.source(properties), let element = element(for: fragment) else { return false }
        return usesObjectBounds(element) || usesObjectContent(element)
    }

    func inheritedPaint(for element: Element, keys: Set<String>) -> [String: String] {
        var paint: [String: String] = ["fill": "black", "stroke": "none"]
        for count in 0..<element.path.count {
            let path = Array(element.path.prefix(count))
            guard let ancestor = chapter.element(at: path) else { continue }
            for (key, value) in properties(for: ancestor) where keys.contains(key) && value != "inherit" {
                paint[key] = value
            }
        }
        return paint
    }

    func plan(for properties: [String: String], objectBounds: CGRect, viewport: CGSize,
              transform: CGAffineTransform, visited: Set<[Int]>) -> Plan? {
        guard case .local(let fragment, let overwrite) = Self.source(properties), let element = element(for: fragment),
              visited.count < Self.maximumDepth, !visited.contains(element.path) else { return nil }
        let objectRegion = usesObjectBounds(element)
        let objectContent = usesObjectContent(element)
        guard !(objectRegion || objectContent) || !objectBounds.isEmpty else { return nil }
        let style = self.properties(for: element)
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
        let linear = inheritedColorInterpolation(at: element.path) == "linearrgb"
        return Plan(element: element, region: region, transform: objectContent ? fractionToPage : transform,
                    viewport: objectContent ? CGSize(width: 1, height: 1) : viewport, mode: mode, linearLuminance: linear)
    }

    private func supports(_ properties: [String: String], visited: Set<[Int]>) -> Bool {
        switch Self.source(properties) {
        case .none: return true
        case .unsupported: return false
        case .local(let fragment, _):
            guard let element = element(for: fragment) else { return true }
            guard visited.count < Self.maximumDepth, !visited.contains(element.path) else { return false }
            if visited.isEmpty, validated.contains(element.path) { return true }
            let own = self.properties(for: element)
            if let type = own["mask-type"], Mode(rawValue: type) == nil { return false }
            if let units = unit("maskUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
            if let units = unit("maskContentUnits", in: element), !["objectBoundingBox", "userSpaceOnUse"].contains(units) { return false }
            // There is no author transform on the SVG 1.1 mask source. Transforms on its graphics are handled by the SVG compositor.
            if let transform = own["transform"], transform != "none" { return false }
            let next = visited.union([element.path])
            if !supports(own, visited: next) || !supportsChildren(of: element, visited: next) { return false }
            if visited.isEmpty { validated.insert(element.path) }
            return true
        }
    }

    private func supportsChildren(of parent: Element, visited: Set<[Int]>) -> Bool {
        for child in children[parent.path, default: []] {
            if ["defs", "mask", "clippath", "title", "desc", "metadata"].contains(child.name) { continue }
            if !supports(properties(for: child), visited: visited) { return false }
            if child.name == "use", let href = child.attributes["href"], href.hasPrefix("#"),
               let reference = href.dropFirst().removingPercentEncoding.flatMap(chapter.element(withFragment:)),
               !supports(properties(for: reference), visited: visited) { return false }
            if !supportsChildren(of: child, visited: visited) { return false }
        }
        return true
    }

    private static func source(_ properties: [String: String]) -> Source {
        let shorthand = properties["mask"]
        let image = properties["mask-image"]
        guard let raw = image ?? shorthand else { return .none }
        guard image == nil || shorthand == nil else { return .unsupported }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "none" { return .none }
        guard let address = ReaderEPUBCSS.address(in: value[...]), address.url.hasPrefix("#"),
              let fragment = address.url.dropFirst().removingPercentEncoding else { return .unsupported }
        let suffix = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !suffix.isEmpty && (image != nil || properties["mask-mode"] != nil) { return .unsupported }
        let suppliedMode = suffix.isEmpty ? properties["mask-mode"] : suffix
        if let suppliedMode, suppliedMode != "match-source" {
            guard let mode = Mode(rawValue: suppliedMode) else { return .unsupported }
            return .local(fragment, mode)
        }
        return .local(fragment, nil)
    }

    private func element(for fragment: String) -> Element? {
        guard let element = chapter.element(withFragment: fragment),
              element.namespace == ReaderEPUBMarkup.svgNamespace, element.name == "mask" else { return nil }
        return element
    }

    private func properties(for element: Element) -> [String: String] {
        element.attributes.merging(css.declarations(for: element)) { _, value in value }
    }

    private func unit(_ key: String, in element: Element) -> String? {
        element.attributes[key] ?? element.attributes[key.lowercased()]
    }

    private func usesObjectBounds(_ element: Element) -> Bool {
        unit("maskUnits", in: element) != "userSpaceOnUse"
    }

    private func usesObjectContent(_ element: Element) -> Bool {
        unit("maskContentUnits", in: element) == "objectBoundingBox"
    }

    private func inheritedColorInterpolation(at path: [Int]) -> String? {
        var path = path
        while let element = chapter.element(at: path) {
            if let value = properties(for: element)["color-interpolation"]?.lowercased(), value != "inherit" {
                return value
            }
            if path.isEmpty { break }
            path.removeLast()
        }
        return nil
    }
}
