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
        enum Artwork {
            case svg([ReaderEPUBFixedPage.Layer])
            case image(ReaderEPUBMaskImage.Tiles, ReaderEPUBReference)
            case gradient(ReaderEPUBMaskImage.Tiles, ReaderEPUBCSSGradient, CGColor, em: CGFloat)
        }

        let region: CGPath
        let mode: Mode
        let linearLuminance: Bool
        let artwork: Artwork

        var bounds: CGRect {
            if case .svg(let layers) = artwork, layers.isEmpty { return .null }
            return region.boundingBoxOfPath
        }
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
            guard let artwork = source.content?.artwork, !content.isEmpty else { continue }
            rasterPasses += 1
            if case .svg(let layers) = artwork {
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
               drawSVG: ([ReaderEPUBFixedPage.Layer], CGContext, CGFloat, Int) -> Void,
               drawImage: (ReaderEPUBReference, CGRect, CGContext, CGFloat) -> Void) -> Bool {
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
            let scale = max(CGFloat(width) / rect.width, CGFloat(height) / rect.height)
            switch content.artwork {
            case .svg(let layers):
                drawSVG(layers, bitmap, scale, limit)
            case .image(let tiles, let reference):
                tiles.draw(in: bitmap, limit: limit) { tile, canvas, decodeSize in
                    drawImage(reference, tile, canvas, decodeSize)
                }
            case let .gradient(tiles, gradient, color, em):
                tiles.draw(in: bitmap, limit: limit) { tile, canvas, _ in
                    gradient.draw(in: canvas, rect: tile, em: em, currentColor: color, pixelLimit: limit)
                }
            }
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

/// The positioning and painting rectangles for a CSS mask image are in the target's local space.
struct ReaderEPUBMaskImage {
    enum Box: String {
        case border = "border-box", padding = "padding-box", content = "content-box"
        case fill = "fill-box", stroke = "stroke-box", view = "view-box", noClip = "no-clip"
    }

    enum Geometry {
        case svg(fill: CGRect, stroke: CGRect, viewport: CGRect)
        case html(border: CGRect, padding: CGRect, content: CGRect, corners: ReaderEPUBBoxCorners)

        func rect(for box: Box) -> CGRect {
            switch self {
            case let .svg(fill, stroke, viewport):
                switch box {
                case .border, .stroke: return stroke
                case .view: return viewport
                default: return fill
                }
            case let .html(border, padding, content, _):
                switch box {
                case .content, .fill: return content
                case .padding: return padding
                default: return border
                }
            }
        }

        func path(for box: Box) -> CGPath {
            let rect = rect(for: box)
            guard !rect.isEmpty else { return CGMutablePath() }
            guard case let .html(border, _, _, corners) = self else { return CGPath(rect: rect, transform: nil) }
            if rect == border { return corners.path(in: border) }
            let insets = ReaderEPUBBoxInsets(top: rect.minY - border.minY, right: border.maxX - rect.maxX,
                                             bottom: border.maxY - rect.maxY, left: rect.minX - border.minX)
            return corners.inset(insets, in: border)
        }
    }

    enum Repeat: String {
        case repeatImage = "repeat", noRepeat = "no-repeat", space, round

        static func pair(_ value: String) -> (Self, Self)? {
            let parts = value.split(whereSeparator: \.isWhitespace).map(String.init)
            if parts == ["repeat-x"] { return (.repeatImage, .noRepeat) }
            if parts == ["repeat-y"] { return (.noRepeat, .repeatImage) }
            guard (1...2).contains(parts.count), let first = Self(rawValue: parts[0]),
                  let last = Self(rawValue: parts[parts.count - 1]) else { return nil }
            return (first, last)
        }
    }

    struct Position {
        enum Axis {
            case x, y
        }

        struct Anchor {
            let edge: CGFloat
            var length: ReaderEPUBCSSMeasurement?
            var fromEnd = false
            var mirrorsInRightToLeft = false

            func offset(freeSpace: CGFloat, em: CGFloat, viewport: CGSize? = nil, rightToLeft: Bool = false) -> CGFloat {
                let extra = length?.resolve(relative: freeSpace, em: em, viewport: viewport) ?? 0
                let mirrored = rightToLeft && mirrorsInRightToLeft
                return freeSpace * (mirrored ? 1 - edge : edge) + (fromEnd != mirrored ? -extra : extra)
            }
        }
        let x: Anchor
        let y: Anchor

        static func anchor(_ token: String, axis: Axis, logical: Bool) -> Anchor? {
            switch (token, axis) {
            case ("center", _): return Anchor(edge: 0.5)
            case ("left", .x), ("top", .y): return Anchor(edge: 0)
            case ("right", .x), ("bottom", .y): return Anchor(edge: 1)
            default: break
            }
            guard logical else { return nil }
            switch (token, axis) {
            case ("x-start", .x), ("inline-start", .x): return Anchor(edge: 0, mirrorsInRightToLeft: true)
            case ("x-end", .x), ("inline-end", .x): return Anchor(edge: 1, mirrorsInRightToLeft: true)
            case ("y-start", .y), ("block-start", .y): return Anchor(edge: 0)
            case ("y-end", .y), ("block-end", .y): return Anchor(edge: 1)
            default: return nil
            }
        }

        static func parse(_ value: String, forBasicShape: Bool = false) -> Position? {
            let parts = ReaderEPUBCSS.words(in: value[...]).map { $0.lowercased() }
            let center = Anchor(edge: 0.5)
            func horizontal(_ token: String) -> Anchor? { anchor(token, axis: .x, logical: forBasicShape) }
            func vertical(_ token: String) -> Anchor? { anchor(token, axis: .y, logical: forBasicShape) }
            func measurement(_ token: String) -> ReaderEPUBCSSMeasurement? {
                guard forBasicShape || ReaderEPUBMaskImage.isLength(token) else { return nil }
                return ReaderEPUBCSSMeasurement(token, allowsViewportUnits: forBasicShape)
            }
            func length(_ token: String) -> Anchor? {
                measurement(token).map { Anchor(edge: 0, length: $0) }
            }
            if parts.count == 1 {
                if let x = horizontal(parts[0]) ?? length(parts[0]) { return Position(x: x, y: center) }
                if let y = vertical(parts[0]) { return Position(x: center, y: y) }
            }
            if parts.count == 2 {
                if forBasicShape, parts.allSatisfy({ ["start", "center", "end"].contains($0) }) {
                    let y = vertical(parts[0] == "center" ? "center" : "block-" + parts[0])!
                    let x = horizontal(parts[1] == "center" ? "center" : "inline-" + parts[1])!
                    return Position(x: x, y: y)
                }
                if let x = horizontal(parts[0]) ?? length(parts[0]),
                   let y = vertical(parts[1]) ?? length(parts[1]) { return Position(x: x, y: y) }
                if let y = vertical(parts[0]), let x = horizontal(parts[1]) { return Position(x: x, y: y) }
            }
            if forBasicShape, parts.count == 4, ["start", "end"].contains(parts[0]), ["start", "end"].contains(parts[2]),
               let dy = measurement(parts[1]), let dx = measurement(parts[3]) {
                let y = Anchor(edge: parts[0] == "end" ? 1 : 0, length: dy, fromEnd: parts[0] == "end")
                let x = Anchor(edge: parts[2] == "end" ? 1 : 0, length: dx, fromEnd: parts[2] == "end", mirrorsInRightToLeft: true)
                return Position(x: x, y: y)
            }
            guard (3...4).contains(parts.count) else { return nil }
            var x: Anchor?
            var y: Anchor?
            var centers = 0
            var index = 0
            while index < parts.count {
                let token = parts[index]
                index += 1
                if token == "center" {
                    centers += 1
                } else {
                    guard var anchor = horizontal(token) ?? vertical(token) else { return nil }
                    if index < parts.count, let length = measurement(parts[index]) {
                        anchor.length = length
                        anchor.fromEnd = anchor.edge == 1
                        index += 1
                    }
                    if horizontal(token) != nil {
                        guard x == nil else { return nil }
                        x = anchor
                    } else {
                        guard y == nil else { return nil }
                        y = anchor
                    }
                }
            }
            guard (x == nil ? 1 : 0) + (y == nil ? 1 : 0) == centers else { return nil }
            return Position(x: x ?? center, y: y ?? center)
        }
    }

    enum Size {
        case cover, contain, dimensions(ReaderEPUBCSSMeasurement?, ReaderEPUBCSSMeasurement?)

        static func parse(_ value: String, allowsViewportUnits: Bool = false) -> Size? {
            if value == "cover" { return .cover }
            if value == "contain" { return .contain }
            let parts = ReaderEPUBCSS.words(in: value[...])
            guard (1...2).contains(parts.count) else { return nil }
            var dimensions: [ReaderEPUBCSSMeasurement?] = []
            for part in parts {
                if part == "auto" { dimensions.append(nil) }
                else if let length = ReaderEPUBCSSMeasurement(String(part), nonnegative: true, allowsViewportUnits: allowsViewportUnits) {
                    dimensions.append(length)
                } else { return nil }
            }
            return .dimensions(dimensions[0], dimensions.count == 2 ? dimensions[1] : nil)
        }

        private func fitting(ratio: CGFloat?, in box: CGSize, cover: Bool = false) -> CGSize {
            guard let ratio else { return box }
            let widthAtFullHeight = box.height * ratio
            if cover ? widthAtFullHeight < box.width : widthAtFullHeight > box.width {
                return CGSize(width: box.width, height: box.width / ratio)
            }
            return CGSize(width: widthAtFullHeight, height: box.height)
        }

        func resolve(intrinsic: ReaderEPUBImageIntrinsicSize?, in box: CGRect, em: CGFloat, viewport: CGSize?,
                     repeatX: Repeat, repeatY: Repeat) -> CGSize {
            let size: CGSize
            var autoWidth = false
            var autoHeight = false
            let ratio = intrinsic?.ratio
            switch self {
            case .cover: size = fitting(ratio: ratio, in: box.size, cover: true)
            case .contain: size = fitting(ratio: ratio, in: box.size)
            case let .dimensions(x, y):
                autoWidth = x == nil
                autoHeight = y == nil
                let authoredWidth = x?.resolve(relative: box.width, em: em, viewport: viewport)
                let authoredHeight = y?.resolve(relative: box.height, em: em, viewport: viewport)
                let hasSpecifiedSize = authoredWidth != nil || authoredHeight != nil
                let width = authoredWidth ?? (hasSpecifiedSize ? nil : intrinsic?.width)
                let height = authoredHeight ?? (hasSpecifiedSize ? nil : intrinsic?.height)
                switch (width, height) {
                case let (width?, height?):
                    size = CGSize(width: width, height: height)
                case let (width?, nil):
                    size = CGSize(width: width, height: ratio.map { width / $0 } ?? intrinsic?.height ?? box.height)
                case let (nil, height?):
                    size = CGSize(width: ratio.map { height * $0 } ?? intrinsic?.width ?? box.width, height: height)
                case (nil, nil):
                    size = fitting(ratio: ratio, in: box.size)
                }
            }
            guard size.width > 0, size.height > 0 else { return .zero }
            var width = size.width
            var height = size.height
            if repeatX == .round { width = box.width / max(1, (box.width / width).rounded()) }
            if repeatY == .round { height = box.height / max(1, (box.height / height).rounded()) }
            if ratio != nil {
                if repeatX == .round, repeatY != .round, autoHeight { height *= width / size.width }
                if repeatY == .round, repeatX != .round, autoWidth { width *= height / size.height }
            }
            return CGSize(width: width, height: height)
        }
    }

    static func isLength(_ value: String, negative: Bool = true) -> Bool {
        guard value.hasSuffix("%") || ["px", "pt", "em"].contains(where: value.hasSuffix) || Double(value) == 0,
              let length = ReaderEPUBFixedPage.length(value, relative: 100) else { return false }
        return negative || length >= 0
    }

    let origin: Box
    let clip: Box
    let position: Position
    let size: Size
    let horizontal: Repeat
    let vertical: Repeat

    /// A repeating image is rasterized once in local coordinates, then tiled by Core Graphics.
    struct Tiles {
        let first: CGRect
        let tileSize: CGSize
        let region: CGPath
        let transform: CGAffineTransform

        func contains(_ point: CGPoint) -> Bool {
            guard region.contains(point) else { return false }
            let local = point.applying(transform.inverted())
            guard tileSize != .zero else { return first.contains(local) }
            func offset(_ value: CGFloat, period: CGFloat) -> CGFloat {
                let remainder = value.truncatingRemainder(dividingBy: period)
                return remainder < 0 ? remainder + period : remainder
            }
            return offset(local.x - first.minX, period: tileSize.width) < first.width
                && offset(local.y - first.minY, period: tileSize.height) < first.height
        }

        func draw(in context: CGContext, limit: Int, paint: (CGRect, CGContext, CGFloat) -> Void) {
            context.saveGState()
            defer { context.restoreGState() }
            context.concatenate(transform)
            let device = context.userSpaceToDeviceSpaceTransform
            let scaleX = hypot(device.a, device.b)
            let scaleY = hypot(device.c, device.d)
            let decodeSize = max(first.width * scaleX, first.height * scaleY)
            guard scaleX.isFinite, scaleY.isFinite, decodeSize.isFinite else { return }
            if tileSize == .zero {
                paint(first, context, decodeSize)
                return
            }
            // A period below one sample needs a raster representation at the device's sampling rate.
            let period = CGSize(width: max(tileSize.width, 1 / scaleX), height: max(tileSize.height, 1 / scaleY))
            guard period.width.isFinite, period.height.isFinite else { return }
            let targetWidth = max(1, period.width * scaleX)
            let targetHeight = max(1, period.height * scaleY)
            guard targetWidth.isFinite, targetHeight.isFinite else { return }
            let factor = min(1, 4096 / targetWidth, 4096 / targetHeight,
                             sqrt(CGFloat(limit) / targetWidth / targetHeight))
            let width = max(1, Int((targetWidth * factor).rounded(.down)))
            let height = max(1, Int((targetHeight * factor).rounded(.down)))
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: sRGB,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            bitmap.translateBy(x: 0, y: CGFloat(height))
            bitmap.scaleBy(x: CGFloat(width) / period.width, y: -CGFloat(height) / period.height)
            let sampleX = period.width / tileSize.width
            let sampleY = period.height / tileSize.height
            guard sampleX.isFinite, sampleY.isFinite else { return }
            bitmap.scaleBy(x: sampleX, y: sampleY)
            paint(CGRect(origin: .zero, size: first.size), bitmap, max(1, decodeSize * factor))
            guard let image = bitmap.makeImage() else { return }
            context.translateBy(x: first.minX, y: first.minY + period.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: period), byTiling: true)
        }
    }

    func tiles(intrinsic: ReaderEPUBImageIntrinsicSize?, geometry: Geometry, transform: CGAffineTransform,
               visible: CGRect, em: CGFloat, viewport: CGSize? = nil, rightToLeft: Bool = false,
               positioningArea: CGRect? = nil) -> Tiles? {
        let positioning = positioningArea ?? geometry.rect(for: origin)
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard !positioning.isEmpty, determinant.isFinite, determinant != 0 else { return nil }
        let local = visible.applying(transform.inverted())
        var painting = clip == .noClip ? local : geometry.rect(for: clip).intersection(local)
        let tile = size.resolve(intrinsic: intrinsic, in: positioning, em: em, viewport: viewport,
                                repeatX: horizontal, repeatY: vertical)
        guard tile.width > 0, tile.height > 0, tile.width.isFinite, tile.height.isFinite else { return nil }

        func axis(_ repeatMode: Repeat, _ anchor: Position.Anchor, start: CGFloat, extent: CGFloat, tile: CGFloat)
            -> (first: CGFloat, step: CGFloat?) {
            if repeatMode == .space {
                let count = (extent / tile).rounded(.down)
                if count >= 2 { return (start, max(tile, (extent - tile) / (count - 1))) }
            }
            let aligned = start + anchor.offset(freeSpace: extent - tile, em: em, viewport: viewport, rightToLeft: rightToLeft)
            return (aligned, repeatMode == .repeatImage || repeatMode == .round ? tile : nil)
        }
        let x = axis(horizontal, position.x, start: positioning.minX, extent: positioning.width, tile: tile.width)
        let y = axis(vertical, position.y, start: positioning.minY, extent: positioning.height, tile: tile.height)
        guard x.first.isFinite, y.first.isFinite else { return nil }
        let first = CGRect(origin: CGPoint(x: x.first, y: y.first), size: tile)
        if x.step == nil {
            painting = painting.intersection(CGRect(x: first.minX, y: painting.minY, width: tile.width, height: painting.height))
        }
        if y.step == nil {
            painting = painting.intersection(CGRect(x: painting.minX, y: first.minY, width: painting.width, height: tile.height))
        }
        guard !painting.isEmpty else { return nil }
        let repeating = !first.contains(painting) && (x.step != nil || y.step != nil)
        let tileSize = repeating ? CGSize(width: x.step ?? tile.width, height: y.step ?? tile.height) : .zero
        return Tiles(first: first, tileSize: tileSize,
                     region: ReaderEPUBSVGClips.map(CGPath(rect: painting, transform: nil), through: transform), transform: transform)
    }
}

/// Resolves SVG masks without treating their definitions as book text or page artwork.
final class ReaderEPUBSVGMasks {
    typealias Element = ReaderEPUBChapter.Element
    typealias Mode = ReaderEPUBSVGMask.Mode
    typealias Scope = ReaderEPUBSVGResources.Scope

    struct DefinitionPlan {
        let reference: ReaderEPUBReference
        let scope: Scope
        let element: Element
        let region: CGPath
        let transform: CGAffineTransform
        let viewport: CGSize
        let mode: Mode
        let linearLuminance: Bool
    }

    enum Plan {
        case svg(DefinitionPlan)
        case image(ReaderEPUBReference, Mode, ReaderEPUBMaskImage, intrinsic: ReaderEPUBImageIntrinsicSize?)
        case gradient(ReaderEPUBCSSGradient, Mode, ReaderEPUBMaskImage, CGColor)
    }

    private enum ImageSource {
        case none
        case url(String)
        case gradient(ReaderEPUBCSSGradient)
    }

    private typealias MaskDefinition = (reference: ReaderEPUBReference, scope: Scope, element: Element)

    private enum URLTarget {
        case definition(MaskDefinition)
        case image(address: ReaderEPUBReference, isSVG: Bool)
    }

    private struct LayerReference {
        let source: ImageSource
        let mode: Mode?
        let composite: ReaderEPUBSVGMask.Composite
        let image: ReaderEPUBMaskImage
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

    private func target(for address: String, in origin: Scope) -> URLTarget? {
        if let definition = definition(address, in: origin) { return .definition(definition) }
        guard origin.chapter.reference.path == page.chapter.reference.path,
              let image = resources?.maskImage(address, from: origin.chapter.reference.path) else { return nil }
        return .image(address: image.address, isSVG: image.isSVG)
    }

    func supports(_ properties: [String: String], viewport: CGSize) -> Bool {
        supports(properties, in: page, viewport: viewport, visited: [])
    }

    func needsObjectBounds(_ properties: [String: String]) -> Bool {
        guard case .layers(let layers) = Self.source(properties) else { return false }
        return layers.contains {
            switch $0.source {
            case .none: return false
            case .gradient: return true
            case .url(let address):
                switch target(for: address, in: page) {
                case .definition(let definition):
                    return usesObjectBounds(definition.element) || Self.usesObjectContent(definition.element)
                case .image: return true
                case nil: return false
                }
            }
        }
    }

    static func inheritedPaint(for element: Element, in scope: Scope, keys: Set<String>) -> [String: String] {
        var paint: [String: String] = ["fill": "black", "stroke": "none"]
        for count in 0..<element.path.count {
            let path = Array(element.path.prefix(count))
            guard let ancestor = scope.chapter.element(at: path) else { continue }
            for (key, value) in scope.properties(of: ancestor) where keys.contains(key) && value != "inherit" {
                if key == "color", ReaderEPUBCSSColor.isCurrent(value) { continue }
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
                let plan: Plan?
                switch layer.source {
                case .none: plan = nil
                case .gradient(let gradient):
                    let color = ReaderEPUBCSSColor.resolve(properties["color"]) ?? CGColor(gray: 0, alpha: 1)
                    plan = .gradient(gradient, layer.mode ?? .alpha, layer.image, color)
                case .url(let address):
                    switch target(for: address, in: page) {
                    case .definition(let definition):
                        plan = self.plan(for: definition, mode: layer.mode, objectBounds: objectBounds, viewport: viewport,
                                         transform: transform, visited: visited).map(Plan.svg)
                    case .image(let reference, let isSVG):
                        plan = self.imagePlan(for: reference, isSVG: isSVG, mode: layer.mode ?? .alpha, placement: layer.image)
                    case nil:
                        plan = nil
                    }
                }
                return (plan, layer.composite)
            }
        }
    }

    private func imagePlan(for reference: ReaderEPUBReference, isSVG: Bool, mode: Mode, placement: ReaderEPUBMaskImage) -> Plan? {
        let intrinsic: ReaderEPUBImageIntrinsicSize?
        if isSVG {
            guard case .document(let document, _) = resources?.image(for: reference) else { return nil }
            intrinsic = document.intrinsicSize
        } else { intrinsic = nil }
        return .image(reference, mode, placement, intrinsic: intrinsic)
    }

    private func plan(for definition: MaskDefinition, mode: Mode?, objectBounds: CGRect, viewport: CGSize,
                      transform: CGAffineTransform, visited: Set<ReaderEPUBReference>) -> DefinitionPlan? {
        let (reference, scope, element) = definition
        guard visited.count < Self.maximumDepth, !visited.contains(reference) else { return nil }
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
        return DefinitionPlan(reference: reference, scope: scope, element: element, region: region,
                              transform: objectContent ? fractionToPage : transform,
                              viewport: objectContent ? CGSize(width: 1, height: 1) : viewport,
                              mode: mode, linearLuminance: linear)
    }

    private func supports(_ properties: [String: String], in origin: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        switch Self.source(properties) {
        case .none: return true
        case .unsupported: return false
        case .layers(let layers):
            return layers.allSatisfy {
                guard case .url(let address) = $0.source else { return true }
                switch target(for: address, in: origin) {
                case .definition(let definition):
                    return supports(definition, in: origin, viewport: viewport, visited: visited)
                case .image(let reference, isSVG: true):
                    return resources?.image(for: reference).supported ?? true
                case .image, nil:
                    return true
                }
            }
        }
    }

    private func supports(_ definition: MaskDefinition, in origin: Scope, viewport: CGSize, visited: Set<ReaderEPUBReference>) -> Bool {
        let (reference, scope, element) = definition
        guard remainingValidationNodes > 0, visited.count < Self.maximumDepth,
              !visited.contains(reference), !Task.isCancelled else { return false }
        remainingValidationNodes -= 1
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
        let markers = ReaderEPUBSVGMarkers(page: page, resources: nil)
        func visit(_ element: Element) {
            guard !Task.isCancelled, paths.insert(element.path).inserted else { return }
            let properties = page.properties(of: element)
            if case .layers(let layers) = Self.source(properties) {
                for layer in layers {
                    if case .url(let address) = layer.source, let (reference, _, mask) = definition(address, in: page),
                       reference.path == page.chapter.reference.path { visit(mask) }
                }
            }
            if let clip = clips.localDefinition(properties["clip-path"]) { visit(clip) }
            for property in ReaderEPUBSVGMarkers.properties {
                if let marker = markers.definition(for: properties[property]) { visit(marker.element) }
            }
            if element.name == "use", let href = properties["href"],
               let reference = ReaderEPUBReference(href: href, from: page.chapter.reference.path),
               reference.path == page.chapter.reference.path,
               let shape = reference.fragment.flatMap(page.chapter.element(withFragment:)) {
                visit(shape)
            }
            for child in page.children[element.path, default: []]
                where !["defs", "symbol", "mask", "clippath", "marker", "title", "desc", "metadata"].contains(child.name) {
                visit(child)
            }
        }
        visit(root)
        return paths
    }

    static func shorthand(_ value: String) -> [String: String]? {
        var output: [String: [String]] = [:]
        for component in ReaderEPUBCSS.components(value[...], separatedBy: ",") {
            var remaining = component.drop(while: \.isWhitespace)
            guard !remaining.isEmpty else { return nil }
            var image: String?
            var mode: String?
            var operation: String?
            var position: [String] = []
            var size: [String] = []
            var repetition: [String] = []
            var boxes: [ReaderEPUBMaskImage.Box] = []
            var sawSizeSeparator = false
            while !remaining.isEmpty {
                if let rest = ReaderEPUBCSS.address(in: remaining)?.rest ?? ReaderEPUBCSSGradient.function(in: remaining)?.rest {
                    guard image == nil else { return nil }
                    image = String(remaining[..<rest.startIndex])
                    remaining = rest.drop(while: \.isWhitespace)
                    continue
                }
                if remaining.first == "/" {
                    guard !sawSizeSeparator, !position.isEmpty else { return nil }
                    sawSizeSeparator = true
                    remaining = remaining.dropFirst().drop(while: \.isWhitespace)
                    continue
                }
                let token = remaining.prefix(while: { !$0.isWhitespace && $0 != "/" })
                let keyword = token.lowercased()
                switch keyword {
                case "none" where image == nil: image = keyword
                case "match-source", "alpha", "luminance":
                    guard mode == nil else { return nil }
                    mode = keyword
                case "add", "subtract", "intersect", "exclude":
                    guard operation == nil else { return nil }
                    operation = keyword
                case "repeat", "no-repeat", "repeat-x", "repeat-y", "space", "round":
                    repetition.append(keyword)
                default:
                    if let box = ReaderEPUBMaskImage.Box(rawValue: keyword) {
                        boxes.append(box)
                    } else if sawSizeSeparator {
                        size.append(keyword)
                    } else {
                        position.append(keyword)
                    }
                }
                remaining = remaining.dropFirst(token.count).drop(while: \.isWhitespace)
            }
            let positionValue = position.isEmpty ? "0% 0%" : position.joined(separator: " ")
            let sizeValue = size.isEmpty ? "auto" : size.joined(separator: " ")
            let repeatValue = repetition.isEmpty ? "repeat" : repetition.joined(separator: " ")
            guard !sawSizeSeparator || !size.isEmpty,
                  ReaderEPUBMaskImage.Position.parse(positionValue) != nil,
                  ReaderEPUBMaskImage.Size.parse(sizeValue) != nil,
                  ReaderEPUBMaskImage.Repeat.pair(repeatValue) != nil,
                  boxes.count <= 2, boxes.filter({ $0 == .noClip }).count <= 1 else { return nil }
            let origin = boxes.first(where: { $0 != .noClip }) ?? .border
            let clip = boxes.contains(.noClip) ? ReaderEPUBMaskImage.Box.noClip : (boxes.last ?? .border)
            for (key, value) in ["mask-image": image ?? "none", "mask-mode": mode ?? "match-source",
                                 "mask-composite": operation ?? "add", "mask-position": positionValue,
                                 "mask-size": sizeValue, "mask-repeat": repeatValue,
                                 "mask-origin": origin.rawValue, "mask-clip": clip.rawValue] {
                output[key, default: []].append(value)
            }
        }
        return output.mapValues { $0.joined(separator: ",") }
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
        let positions = keywords("mask-position", default: "0% 0%")
        let sizes = keywords("mask-size", default: "auto")
        let repetitions = keywords("mask-repeat", default: "repeat")
        let origins = keywords("mask-origin", default: "border-box")
        let clips = keywords("mask-clip", default: "border-box")
        let parsedPositions = positions.compactMap { ReaderEPUBMaskImage.Position.parse($0) }
        let parsedSizes = sizes.compactMap { ReaderEPUBMaskImage.Size.parse($0) }
        let parsedRepetitions = repetitions.compactMap(ReaderEPUBMaskImage.Repeat.pair)
        let parsedOrigins = origins.compactMap(ReaderEPUBMaskImage.Box.init(rawValue:))
        let parsedClips = clips.compactMap(ReaderEPUBMaskImage.Box.init(rawValue:))
        guard modes.allSatisfy({ $0 == "match-source" || Mode(rawValue: $0) != nil }),
              operations.count == operationNames.count,
              parsedPositions.count == positions.count, parsedSizes.count == sizes.count,
              parsedRepetitions.count == repetitions.count, parsedOrigins.count == origins.count,
              !parsedOrigins.contains(.noClip), parsedClips.count == clips.count else { return .unsupported }
        func value<T>(at index: Int, in list: [T]) -> T { list[index % list.count] }
        var layers: [LayerReference] = []
        for (index, image) in imageList.enumerated() {
            let source: ImageSource
            if image.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
                source = .none
            } else if let address = ReaderEPUBCSS.address(in: image), address.rest.allSatisfy(\.isWhitespace) {
                source = .url(address.url)
            } else if let function = ReaderEPUBCSSGradient.function(in: image), function.rest.allSatisfy(\.isWhitespace) {
                source = .gradient(function.gradient)
            } else { return .unsupported }
            let (horizontal, vertical) = value(at: index, in: parsedRepetitions)
            let image = ReaderEPUBMaskImage(origin: value(at: index, in: parsedOrigins), clip: value(at: index, in: parsedClips),
                                           position: value(at: index, in: parsedPositions), size: value(at: index, in: parsedSizes),
                                           horizontal: horizontal, vertical: vertical)
            layers.append(LayerReference(source: source, mode: Mode(rawValue: value(at: index, in: modes)),
                                         composite: value(at: index, in: operations), image: image))
        }
        return .layers(layers)
    }

    private func definition(_ address: String, in origin: Scope) -> MaskDefinition? {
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
