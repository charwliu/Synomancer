import CoreText
import Foundation

/// Geometry uses the publication's top-left coordinate system until the page is drawn.
struct ReaderEPUBFixedPage {
    private static let svgInheritedStyles = Set(["fill", "stroke", "stroke-width", "fill-rule", "color",
        "fill-opacity", "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "paint-order", "shape-rendering", "image-rendering", "pointer-events", "visibility",
        "text-anchor", "text-align", "direction", "dominant-baseline"])
        .union(ReaderEPUBSVGMarkers.properties)
    private static let svgCompositingProperties = ["mix-blend-mode", "isolation"]
    private static let objectPlacementProperties = ["object-fit", "object-position"]
    private static let svgCarriedStyles = svgInheritedStyles.union(["vector-effect"] + svgCompositingProperties + objectPlacementProperties)
    private static let svgCoordinates = ["x", "y", "dx", "dy"]
    static let svgShapeNames: Set<String> = ["rect", "circle", "ellipse", "line", "polygon", "polyline", "path"]

    enum SVGPointerEvents: String {
        case auto, none, boundingBox = "bounding-box"
        case visiblePainted = "visiblepainted", visibleFill = "visiblefill", visibleStroke = "visiblestroke", visible
        case painted, fill, stroke, all

        static func resolve(_ value: String?, inheriting inherited: Self = .auto) -> Self {
            if value?.lowercased() == "initial" { return .auto }
            return value.flatMap { Self(rawValue: $0.lowercased()) } ?? inherited
        }

        var requiresPaint: Bool { self == .auto || self == .visiblePainted || self == .painted }
        var includesFill: Bool { self != .stroke && self != .visibleStroke }
        var includesStroke: Bool { self != .fill && self != .visibleFill }

        func admits(visible: Bool, painted: Bool = true) -> Bool {
            switch self {
            case .none: false
            case .auto, .visiblePainted: visible && painted
            case .visibleFill, .visibleStroke, .visible: visible
            case .painted: painted
            default: true
            }
        }
    }

    static func svgVisibility(_ value: String?, inheriting inherited: Bool = true) -> Bool {
        switch value?.lowercased() {
        case "visible", "initial": true
        case "hidden", "collapse": false
        default: inherited
        }
    }

    fileprivate enum PointerRegion {
        case excluded
        case content
        case paths(fill: CGPath?, rule: CGPathFillRule, stroke: CGPath? = nil)
    }

    enum Content {
        case text(Range<Int>, CGRect, ReaderEPUBWritingMode)
        case inlineText([ReaderEPUBLayout.Line], CGRect)
        case positionedText(PositionedText)
        case graphicText(PositionedText, cell: CGPath)
        case image(ReaderEPUBReference, CGRect)
        case positionedImage(PositionedImage)
        case imageAlternative(ImageAlternative)
        case fill(CGColor, CGRect)
        case background(ReaderEPUBCSSBackground.Paint)
        case boxShadow(ReaderEPUBBoxShadow)
        case vector(Vector)
        case embedded(Embedded)

        func contains(_ point: CGPoint) -> Bool {
            switch self {
            case .text, .inlineText, .positionedText, .fill, .boxShadow, .embedded: return false
            case .graphicText(_, let cell): return cell.contains(point)
            case .image(_, let rect): return rect.contains(point)
            case .positionedImage(let image):
                let local = point.applying(image.transform.inverted())
                return image.rect.contains(local) && image.clip?.contains(local) != false
            case .imageAlternative(let alternative):
                return CGRect(origin: .zero, size: alternative.size).contains(point.applying(alternative.transform.inverted()))
            case .background(let background):
                return background.source.reference != nil && background.tiles.contains(point)
            case .vector(let vector):
                return vector.fill?.path.contains(point, using: vector.fillRule) == true
                    || vector.stroke?.path.contains(point) == true
            }
        }
    }

    struct Vector {
        enum PaintOperation: String, CaseIterable {
            case fill, stroke, markers

            static func order(_ value: String) -> [Self]? {
                if value == "normal" { return allCases }
                let words = value.split(whereSeparator: \.isWhitespace)
                let specified = words.compactMap { Self(rawValue: String($0)) }
                guard !specified.isEmpty, words.count == specified.count, Set(specified).count == specified.count else { return nil }
                return specified + allCases.filter { !specified.contains($0) }
            }
        }

        struct Paint {
            enum Source {
                case empty
                case color(CGColor)
                case shading(CGShading, CGAffineTransform)
                case pattern(ReaderEPUBSVGPatterns.Paint)
                case tangentRadial(ReaderEPUBSVGGradients.TangentRadial)
            }

            let path: CGPath
            let source: Source
            var antialiasesEdges: Bool? = nil

            func draw(in context: CGContext, using rule: CGPathFillRule, pixelLimit: Int?,
                      drawImage: ReaderEPUBFixedPage.DrawImage?) {
                if let antialiasesEdges {
                    context.saveGState()
                    context.setShouldAntialias(antialiasesEdges)
                }
                defer {
                    if antialiasesEdges != nil { context.restoreGState() }
                }
                switch source {
                case .empty: break
                case .color(let color):
                    context.setFillColor(color)
                    context.addPath(path)
                    context.fillPath(using: rule)
                case .shading(let shading, let transform):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    context.concatenate(transform)
                    context.drawShading(shading)
                    context.restoreGState()
                case .pattern(let paint):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    paint.draw(in: context, pixelLimit: pixelLimit, drawImage: drawImage)
                    context.restoreGState()
                case .tangentRadial(let paint):
                    context.saveGState()
                    context.addPath(path)
                    context.clip(using: rule)
                    paint.draw(in: context, pixelLimit: pixelLimit)
                    context.restoreGState()
                }
            }
        }

        let fill: Paint?
        let stroke: Paint?
        let fillRule: CGPathFillRule
        let order: [PaintOperation]
        var markers: [Layer] = []
        var markerBounds: CGRect = .null

        var bounds: CGRect {
            (fill?.path.boundingBoxOfPath ?? .null).union(stroke?.path.boundingBoxOfPath ?? .null)
        }

        func draw(in context: CGContext, scale: CGFloat, pixelLimit: Int?,
                  drawImage: ReaderEPUBFixedPage.DrawImage?) {
            for operation in order {
                switch operation {
                case .fill: fill?.draw(in: context, using: fillRule, pixelLimit: pixelLimit, drawImage: drawImage)
                case .stroke: stroke?.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
                case .markers:
                    if !markers.isEmpty {
                        ReaderEPUBFixedPage.drawLayers(markers, in: context, scale: scale, maskPixels: pixelLimit, drawImage: drawImage)
                    }
                }
            }
        }
    }

    /// A bitmap-only font can paint a glyph without exposing a Core Text vector outline.
    final class BitmapGlyphClips {
        private struct Key: Hashable {
            let font: CTFont
            let glyph: CGGlyph

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.glyph == rhs.glyph && CFEqual(lhs.font, rhs.font)
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(glyph)
                hasher.combine(CFHash(font))
            }
        }

        private var paths: [Key: CGPath] = [:]

        func outline(for character: CGGlyph, in font: CTFont) throws -> CGPath? {
            let key = Key(font: font, glyph: character)
            if let cached = paths[key] { return cached.isEmpty ? nil : cached }
            let path = try Self.trace(character, in: font)
            if paths.count < 128 { paths[key] = path ?? CGMutablePath() }
            return path
        }

        private static func trace(_ character: CGGlyph, in font: CTFont) throws -> CGPath? {
            var glyph = character
            let bounds = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
            guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
            let longestSide = max(bounds.width, bounds.height)
            // Sample in glyph space so a normalized objectBoundingBox glyph has the same detail.
            let scale = min(256, max(128, longestSide * 3)) / longestSide
            let left = floor(bounds.minX * scale) - 1
            let right = ceil(bounds.maxX * scale) + 1
            let bottom = floor(bounds.minY * scale) - 1
            let top = ceil(bounds.maxY * scale) + 1
            guard [scale, left, right, bottom, top].allSatisfy(\.isFinite),
                  right > left, right - left <= 260, top > bottom, top - bottom <= 260 else { return nil }
            let width = Int(right - left), height = Int(top - bottom)
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                               | CGBitmapInfo.byteOrder32Big.rawValue),
                  let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            context.translateBy(x: -left, y: -bottom)
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            var position = CGPoint.zero
            CTFontDrawGlyphs(font, &glyph, &position, 1, context)

            var peak: UInt8 = 0
            for row in 0..<height {
                let bytes = pixels.advanced(by: row * context.bytesPerRow)
                for column in 0..<width { peak = max(peak, bytes[4 * column + 3]) }
            }
            guard peak > 0 else { return nil }
            // Keep covered interiors of partially transparent artwork while excluding soft edge fringes.
            let threshold = max(1, peak / 4)
            let outline = CGMutablePath()
            var open: [Range<Int>: Int] = [:]
            for row in 0...height {
                if row.isMultiple(of: 32) { try Task.checkCancellation() }
                var continued: [Range<Int>: Int] = [:]
                if row < height {
                    let bytes = pixels.advanced(by: row * context.bytesPerRow)
                    var column = 0
                    while column < width {
                        if bytes[4 * column + 3] < threshold {
                            column += 1
                            continue
                        }
                        let start = column
                        repeat { column += 1 } while column < width && bytes[4 * column + 3] >= threshold
                        let span = start..<column
                        continued[span] = open.removeValue(forKey: span) ?? row
                    }
                }
                // Merge identical horizontal runs across rows before converting to a path.
                for (span, start) in open {
                    outline.addRect(CGRect(x: span.lowerBound, y: start, width: span.count, height: row - start))
                }
                open = continued
            }
            guard !outline.isEmpty else { return nil }
            let unit = 1 / scale
            var map = CGAffineTransform(a: unit, b: 0, c: 0, d: -unit, tx: left * unit, ty: top * unit)
            return outline.copy(using: &map)
        }
    }

    struct PositionedText {
        struct RunSlice {
            let run: CTRun
            var glyphs: Range<Int>
        }

        struct GlyphPlacement {
            /// Maps Core Text's glyph coordinates to the text line's inline and cross coordinates.
            let transform: CGAffineTransform
            let nativeVertical: Bool
        }

        struct Cluster {
            var range: Range<Int>
            let bounds: CGRect
            let runs: [RunSlice]
            var glyphPlacement: GlyphPlacement? = nil
            var advanceScale: CGFloat = 1
            var projection: ReaderEPUBLayout.InlineProjection? = nil
        }

        let line: CTLine
        var baseline: CGPoint
        let transform: CGAffineTransform
        var cluster: Cluster? = nil
        var warp: TextWarp? = nil
        var warpedGlyphs: [(path: CGPath, color: CGColor)] = []
        var glyphFills: [Vector.Paint] = []
        var strokesBelow: [Vector.Paint] = []
        var strokesAbove: [Vector.Paint] = []

        var cellBounds: CGRect {
            if let cluster { return cluster.bounds }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let advance = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return CGRect(x: baseline.x, y: baseline.y - ascent, width: advance, height: ascent + descent)
        }

        var cellOutline: (CGPath, CGAffineTransform) {
            let cell = CGPath(rect: cellBounds, transform: nil)
            if let warp { return (warp.outline(cell), .identity) }
            return (cell, transform)
        }

        func appendOutline(to outline: CGMutablePath, bitmapClips: BitmapGlyphClips) throws {
            if warp != nil {
                for glyph in warpedGlyphs { outline.addPath(glyph.path) }
                return
            }
            try glyphOutlines(bitmapClips: bitmapClips) { path, _ in outline.addPath(path) }
        }

        func glyphOutlines(where include: (NSDictionary) -> Bool = { _ in true },
                           bitmapClips: BitmapGlyphClips? = nil,
                           _ append: (CGPath, NSDictionary) throws -> Void) throws {
            let slices = cluster?.runs ?? (CTLineGetGlyphRuns(line) as! [CTRun]).map {
                RunSlice(run: $0, glyphs: 0..<CTRunGetGlyphCount($0))
            }
            let placement = cluster?.glyphPlacement
            let pageTransform = (placement?.transform ?? CGAffineTransform(scaleX: 1, y: -1))
                .concatenating(.init(translationX: baseline.x, y: baseline.y)).concatenating(transform)
            for slice in slices where !slice.glyphs.isEmpty {
                let run = slice.run
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard include(attributes), let value = attributes[kCTFontAttributeName] else { continue }
                let font = value as! CTFont
                let range = CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count)
                var glyphs = [CGGlyph](repeating: 0, count: range.length)
                var positions = [CGPoint](repeating: .zero, count: range.length)
                CTRunGetGlyphs(run, range, &glyphs)
                CTRunGetPositions(run, range, &positions)
                let matrix = placement?.nativeVertical == true ? .identity : CTRunGetTextMatrix(run)
                for index in glyphs.indices {
                    if index.isMultiple(of: 256) { try Task.checkCancellation() }
                    let vector = CTFontCreatePathForGlyph(font, glyphs[index], nil)
                    let outline = if let vector, !vector.isEmpty { vector }
                        else { try bitmapClips?.outline(for: glyphs[index], in: font) }
                    guard let outline else { continue }
                    let origin = positions[index]
                    var map = matrix.concatenating(.init(translationX: origin.x, y: origin.y))
                        .concatenating(pageTransform)
                    if let path = outline.copy(using: &map) { try append(path, attributes) }
                }
            }
        }

        func draw(in context: CGContext, pixelLimit: Int?,
                  drawImage: ReaderEPUBFixedPage.DrawImage?) {
            for paint in strokesBelow + glyphFills {
                paint.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
            }
            if warp != nil {
                for glyph in warpedGlyphs {
                    context.setFillColor(glyph.color)
                    context.addPath(glyph.path)
                    context.fillPath()
                }
            } else {
                context.saveGState()
                context.concatenate(transform)
                context.translateBy(x: baseline.x, y: baseline.y)
                if let cluster, let placement = cluster.glyphPlacement {
                    drawGlyphs(cluster, with: placement, in: context)
                } else {
                    context.scaleBy(x: 1, y: -1)
                    context.textMatrix = .identity
                    if let cluster {
                        for slice in cluster.runs {
                            context.textPosition = .zero
                            CTRunDraw(slice.run, context, CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count))
                        }
                    } else {
                        context.textPosition = .zero
                        CTLineDraw(line, context)
                    }
                }
                context.restoreGState()
            }
            for paint in strokesAbove {
                paint.draw(in: context, using: .winding, pixelLimit: pixelLimit, drawImage: drawImage)
            }
        }

        private func drawGlyphs(_ cluster: Cluster, with placement: GlyphPlacement, in context: CGContext) {
            for slice in cluster.runs where !slice.glyphs.isEmpty {
                let attributes = CTRunGetAttributes(slice.run) as NSDictionary
                guard let font = attributes[kCTFontAttributeName] else { continue }
                let value = attributes[kCTForegroundColorAttributeName] as AnyObject?
                let color = value.flatMap { CFGetTypeID($0) == CGColor.typeID ? ($0 as! CGColor) : nil }
                    ?? CGColor(gray: 0, alpha: 1)
                let range = CFRange(location: slice.glyphs.lowerBound, length: slice.glyphs.count)
                var glyphs = [CGGlyph](repeating: 0, count: range.length)
                var positions = [CGPoint](repeating: .zero, count: range.length)
                CTRunGetGlyphs(slice.run, range, &glyphs)
                CTRunGetPositions(slice.run, range, &positions)
                context.saveGState()
                context.concatenate(placement.transform)
                context.setFillColor(color)
                context.textMatrix = placement.nativeVertical ? .identity : CTRunGetTextMatrix(slice.run)
                CTFontDrawGlyphs(font as! CTFont, &glyphs, &positions, range.length, context)
                context.restoreGState()
                if (attributes[kCTUnderlineStyleAttributeName] as? Int ?? 0) != 0 {
                    let width = max(1, CTFontGetUnderlineThickness(font as! CTFont))
                    context.setFillColor(color)
                    context.fill(CGRect(x: cluster.bounds.minX, y: cluster.bounds.maxY - width,
                                        width: cluster.bounds.width, height: width))
                }
            }
        }
    }

    struct PositionedImage {
        let reference: ReaderEPUBReference
        let rect: CGRect
        let transform: CGAffineTransform
        let clip: CGRect?
        let sampling: ReaderEPUBImageSampling
    }

    struct ImageAlternative {
        let frame: CTFrame
        let size: CGSize
        let transform: CGAffineTransform
    }

    struct AccessibilityGraphic {
        let path: [Int]
        let source: Range<Int>
        let label: String
        let bounds: CGRect
        let link: ReaderEPUBChapter.Link?
    }

    private struct AccessibilitySourceItem {
        let source: Range<Int>
        let graphic: AccessibilityGraphic?
    }

    struct Embedded {
        let transform: CGAffineTransform
        let bounds: CGRect
        let selectable: Bool
        var layers: [Layer]
    }

    struct Layer {
        struct CompositingGroup {
            let opacity: CGFloat
            let bounds: CGRect
            var clip: CGPath?
            let mask: ReaderEPUBSVGMask?
            let filter: ReaderEPUBSVGFilters.Plan?
            let blendMode: CGBlendMode
            let isolated: Bool
            let layers: Int
        }

        var content: Content
        let clip: CGRect
        let link: ReaderEPUBChapter.Link?
        var pathClip: CGPath?
        private(set) var groupsStarting: [CompositingGroup] = []
        private(set) var skipsPainting = false
        fileprivate var objectGeometry: (path: CGPath, transform: CGAffineTransform)?
        fileprivate var anchorPaths: [[Int]] = []
        fileprivate var accessibilityArtworkPaths: [[Int]] = []
        fileprivate var elidedText: [Range<Int>] = []
        fileprivate var pointerRegion: PointerRegion?
        fileprivate var fixedContainingPath: [Int]?
        fileprivate var paintClip: CGPath?
        fileprivate(set) var svgVisible = true

        fileprivate var excludesPointer: Bool {
            if case .excluded = pointerRegion { return true }
            return false
        }

        var usesPaintOrderForHitTesting: Bool { pointerRegion != nil }

        fileprivate func pointerContains(_ point: CGPoint) -> Bool {
            switch pointerRegion {
            case .excluded: return false
            case let .paths(fill, rule, stroke):
                return fill?.contains(point, using: rule) == true || stroke?.contains(point) == true
            case .content, nil:
                if case .positionedText(let text) = content {
                    if text.warp != nil { return text.cellOutline.0.contains(point) }
                    return text.cellBounds.contains(point.applying(text.transform.inverted()))
                }
                return content.contains(point)
            }
        }

        fileprivate mutating func intersectClip(_ path: CGPath) {
            pathClip = pathClip.map { $0.intersection(path) } ?? path
        }

        fileprivate static func clip(_ layers: inout [Layer], to path: CGPath) {
            for index in layers.indices { layers[index].intersectClip(path) }
            composite(1, clip: path, layers: &layers, in: layers.indices)
        }

        fileprivate static func clipOverflow(_ layers: inout [Layer], to path: CGPath, ancestor: [Int]) {
            let applies = layers.map { $0.fixedContainingPath?.starts(with: ancestor) ?? true }
            if applies.allSatisfy({ $0 }) { clip(&layers, to: path); return }
            guard applies.contains(true) else { return }
            var totals = [0]
            for shouldClip in applies { totals.append(totals.last! + (shouldClip ? 1 : 0)) }

            // Keep mixed compositing groups intact. Clip fully affected groups after compositing
            // and visit their children only when a fixed descendant escapes this overflow.
            func apply(_ range: Range<Int>, skipping firstGroups: Int = 0) {
                var index = range.lowerBound
                while index < range.upperBound {
                    let groupIndex = index == range.lowerBound ? firstGroups : 0
                    if !layers[index].groupsStarting.indices.contains(groupIndex) {
                        if applies[index] {
                            layers[index].paintClip = layers[index].paintClip.map { $0.intersection(path) } ?? path
                        }
                        index += 1
                        continue
                    }
                    let end = index + layers[index].groupsStarting[groupIndex].layers
                    let count = totals[end] - totals[index]
                    if count == end - index {
                        let existing = layers[index].groupsStarting[groupIndex].clip
                        layers[index].groupsStarting[groupIndex].clip = existing.map { $0.intersection(path) } ?? path
                    } else if count != 0 {
                        apply(index..<end, skipping: groupIndex + 1)
                    }
                    index = end
                }
            }
            apply(layers.indices)
            for index in layers.indices where applies[index] { layers[index].intersectClip(path) }
        }

        fileprivate static func composite(_ opacity: CGFloat, clip: CGPath? = nil, mask: ReaderEPUBSVGMask? = nil,
                                          filter: ReaderEPUBSVGFilters.Plan? = nil,
                                          blendMode: CGBlendMode = .normal, isolate: Bool = false,
                                          layers: inout [Layer], in range: Range<Int>) {
            let isolated = isolate || opacity < 1 || mask != nil || filter != nil || blendMode != .normal
            guard !range.isEmpty, isolated || clip != nil else { return }
            var bounds = CGRect.null
            if opacity > 0 {
                bounds = filter?.bounds ?? layers[range].reduce(CGRect.null) { $0.union($1.paintBounds) }
            }
            if let mask { bounds = bounds.intersection(mask.bounds) }
            if bounds.isEmpty {
                for index in range {
                    layers[index].skipsPainting = true
                    layers[index].groupsStarting.removeAll()
                }
                return
            }
            // An enclosing SVG element starts before, and ends after, the groups already on these layers.
            let group = CompositingGroup(opacity: opacity, bounds: bounds, clip: clip, mask: mask, filter: filter,
                                         blendMode: blendMode, isolated: isolated, layers: range.count)
            layers[range.lowerBound].groupsStarting.insert(group, at: 0)
        }

        fileprivate var paintBounds: CGRect {
            guard svgVisible, !skipsPainting else { return .null }
            let contentBounds: CGRect
            switch content {
            case .text, .inlineText, .positionedText: contentBounds = pathClip.map { clip.intersection($0.boundingBoxOfPath) } ?? clip
            default: contentBounds = graphicPaintBounds
            }
            return groupsStarting.reduce(contentBounds) { $0.union($1.bounds) }
        }

        fileprivate var filterInkBounds: CGRect {
            guard svgVisible, !skipsPainting else { return .null }
            let ink: CGRect
            switch content {
            case .text(_, let rect, _), .inlineText(_, let rect): ink = rect.intersection(clip)
            case .positionedText(let text), .graphicText(let text, _):
                let (path, transform) = text.cellOutline
                let glyphs = ReaderEPUBSVGClips.map(path, through: transform).boundingBoxOfPath
                ink = (text.glyphFills + text.strokesBelow + text.strokesAbove)
                    .reduce(glyphs) { $0.union($1.path.boundingBoxOfPath) }.intersection(clip)
            case .fill(_, let rect): ink = rect.intersection(clip)
            default: ink = graphicPaintBounds
            }
            return groupsStarting.reduce(ink) { $0.union($1.filter?.bounds ?? .null) }
        }

        func visibleBounds(of rect: CGRect, transform: CGAffineTransform) -> CGRect {
            let bounds = rect.applying(transform).intersection(clip)
            guard !bounds.isEmpty, let pathClip else { return bounds }
            return Self.clippedBounds(of: CGPath(rect: rect, transform: nil), transform: transform,
                                      clip: clip, pathClip: pathClip)
        }

        func visibleBounds(of path: CGPath, transform: CGAffineTransform) -> CGRect {
            if let pathClip { return Self.clippedBounds(of: path, transform: transform, clip: clip, pathClip: pathClip) }
            return ReaderEPUBSVGClips.map(path, through: transform).boundingBoxOfPath.intersection(clip)
        }

        private static func clippedBounds(of path: CGPath, transform: CGAffineTransform = .identity,
                                          clip: CGRect, pathClip: CGPath, rule: CGPathFillRule = .winding) -> CGRect {
            guard !pathClip.isEmpty, !clip.isEmpty else { return .null }
            let outline = ReaderEPUBSVGClips.map(path, through: transform).normalized(using: rule)
            return outline.intersection(pathClip).intersection(CGPath(rect: clip, transform: nil)).boundingBoxOfPath
        }

        var graphicBounds: CGRect {
            switch content {
            case .text, .inlineText, .positionedText, .boxShadow: return .null
            case .graphicText(_, let cell): return visibleBounds(of: cell, transform: .identity)
            case .fill(_, let rect), .image(_, let rect): return visibleBounds(of: rect, transform: .identity)
            case .background(let background): return visibleBounds(of: background.tiles.region, transform: .identity)
            case .positionedImage(let image):
                return visibleBounds(of: image.clip.map { image.rect.intersection($0) } ?? image.rect, transform: image.transform)
            case .imageAlternative(let alternative):
                return visibleBounds(of: CGRect(origin: .zero, size: alternative.size), transform: alternative.transform)
            case .embedded(let embedded): return visibleBounds(of: embedded.bounds, transform: embedded.transform)
            case .vector(let vector):
                guard let pathClip else { return vector.bounds.intersection(clip) }
                let fill = vector.fill.map { Self.clippedBounds(of: $0.path, clip: clip, pathClip: pathClip, rule: vector.fillRule) } ?? .null
                let stroke = vector.stroke.map { Self.clippedBounds(of: $0.path, clip: clip, pathClip: pathClip) } ?? .null
                return fill.union(stroke)
            }
        }

        private var graphicPaintBounds: CGRect {
            if case .boxShadow(let shadow) = content { return visibleBounds(of: shadow.bounds, transform: .identity) }
            let shape = graphicBounds
            guard case .vector(let vector) = content, !vector.markerBounds.isEmpty else { return shape }
            return shape.union(visibleBounds(of: vector.markerBounds, transform: .identity))
        }
    }

    struct ProjectedLayer {
        let layer: Layer
        let address: [Int]
        let transform: CGAffineTransform
        let ancestorClip: CGPath?
        let selectable: Bool
        let pointerContainer: [Int]?

        func clip(in bounds: CGRect? = nil) -> (rect: CGRect, path: CGPath?) {
            let rect = bounds.map { layer.clip.intersection($0) } ?? layer.clip
            if rect.isEmpty { return (.null, nil) }
            if transform.isIdentity, ancestorClip == nil { return (rect, layer.pathClip) }
            var map = transform
            var path = CGPath(rect: rect, transform: &map)
            if let own = layer.pathClip { path = path.intersection(ReaderEPUBSVGClips.map(own, through: transform)) }
            if let ancestorClip { path = path.intersection(ancestorClip) }
            return (path.boundingBoxOfPath, path)
        }
    }

    static func forEachLayer(_ layers: [Layer], _ visit: (ProjectedLayer) -> Void) {
        func walk(_ layers: [Layer], address: [Int], transform: CGAffineTransform, clip: CGPath?,
                  selectable: Bool, pointerContainer: [Int]?) {
            for (index, layer) in layers.enumerated() {
                let projection = ProjectedLayer(layer: layer, address: address + [index], transform: transform,
                                                ancestorClip: clip, selectable: selectable, pointerContainer: pointerContainer)
                visit(projection)
                if case .embedded(let embedded) = layer.content {
                    let ancestor = projection.clip()
                    guard !ancestor.rect.isEmpty else { continue }
                    let path = ancestor.path.map { $0.intersection(CGPath(rect: ancestor.rect, transform: nil)) }
                        ?? CGPath(rect: ancestor.rect, transform: nil)
                    walk(embedded.layers, address: projection.address, transform: embedded.transform.concatenating(transform),
                         clip: path, selectable: selectable && embedded.selectable,
                         pointerContainer: layer.pointerRegion == nil ? pointerContainer : projection.address)
                }
            }
        }
        walk(layers, address: [], transform: .identity, clip: nil, selectable: true, pointerContainer: nil)
    }

    func ellipsisBounds(for layoutRange: Range<Int>) -> [CGRect] {
        var rectangles: [CGRect] = []
        Self.forEachLayer(layers) { item in
            guard item.selectable, item.layer.svgVisible, item.layer.elidedText.contains(where: { $0.overlaps(layoutRange) }),
                  case .graphicText(_, let cell) = item.layer.content else { return }
            let crop = item.clip()
            guard !crop.rect.isEmpty else { return }
            let outline = ReaderEPUBSVGClips.map(cell, through: item.transform)
            let bounds = (crop.path.map { outline.intersection($0) } ?? outline).boundingBoxOfPath.intersection(crop.rect)
            if !bounds.isEmpty { rectangles.append(bounds) }
        }
        return rectangles
    }

    let size: CGSize
    let layers: [Layer]
    let graphicAnchors: [[Int]: CGRect]
    private let accessibilitySourceItems: [AccessibilitySourceItem]
    private let usesBlending: Bool

    func pointerTarget(at point: CGPoint) -> (layer: Layer, address: [Int])? {
        func find(in layers: [Layer], at point: CGPoint, path: [Int]) -> (Layer, [Int])? {
            for index in layers.indices.reversed() {
                let layer = layers[index]
                guard !layer.excludesPointer, layer.clip.contains(point), layer.pathClip?.contains(point) != false else { continue }
                if layer.svgVisible, case .embedded(let embedded) = layer.content {
                    let local = point.applying(embedded.transform.inverted())
                    if let nested = find(in: embedded.layers, at: local, path: path + [index]) { return nested }
                }
                if layer.pointerContains(point) { return (layer, path + [index]) }
            }
            return nil
        }
        return find(in: layers, at: point, path: [])
    }

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, text: NSAttributedString, definitionText: NSAttributedString,
         svgTextInstance: @escaping ReaderEPUBTypography.SVGTextInstance,
         viewport: CGSize, embeddedImage: (viewport: CGSize, stretchesViewBox: Bool)? = nil,
         svgResources: ReaderEPUBSVGResources? = nil,
         svgView: ReaderEPUBSVGResources.View? = nil, additionalAnchorPaths: Set<[Int]> = [],
         legacyPageImage: [Int]? = nil,
         layoutRange: @escaping (Range<Int>) -> Range<Int>,
         alternativeText: @escaping (String, Int) -> NSAttributedString,
         svgImageHasAspectRatio: @escaping (ReaderEPUBReference) -> Bool = { _ in true },
         svgIntrinsicSize: @escaping (ReaderEPUBReference) -> ReaderEPUBImageIntrinsicSize? = { _ in nil },
         imageReference: @escaping (String, String) -> ReaderEPUBReference? = ReaderEPUBReference.init(href:from:),
         imageSize: @escaping (ReaderEPUBReference) -> CGSize?) throws {
        guard let size = embeddedImage?.viewport ?? Self.dimensions(chapter, viewport: viewport) else {
            throw ReaderEPUBError.invalidPackage
        }
        self.size = size
        let sheet = CGRect(origin: .zero, size: size)
        let root = chapter.elements.first
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let gradients = ReaderEPUBSVGGradients(chapter: chapter, css: css, children: children, resources: svgResources)
        let scope = ReaderEPUBSVGResources.Scope(chapter: chapter, css: css, children: children)
        let patterns = ReaderEPUBSVGPatterns(scope: scope, resources: svgResources)
        let markers = ReaderEPUBSVGMarkers(page: scope, resources: svgResources)
        let clips = ReaderEPUBSVGClips(chapter: chapter, css: css, children: children, resources: svgResources)
        let masks = ReaderEPUBSVGMasks(chapter: chapter, css: css, children: children, resources: svgResources)
        let filters = ReaderEPUBSVGFilters(chapter: chapter, css: css, children: children, resources: svgResources)
        let textLayout = SVGTextLayout(chapter: chapter, css: css, children: children, text: text, definitionText: definitionText,
                                       svgTextInstance: svgTextInstance, layoutRange: layoutRange, svgResources: svgResources)
        let composer = Composer(textLayout: textLayout, children: children, size: size, gradients: gradients, patterns: patterns, markers: markers,
                                clips: clips, masks: masks, filters: filters, staticResource: false, rootView: svgView)
        let accessibility = Self.accessibilityArtworkSources(in: chapter, children: children)
        var anchors: [[Int]: CGRect] = [:]
        var accessibleArtwork: [[Int]: (bounds: CGRect, link: ReaderEPUBChapter.Link?)] = [:]
        var resourceTextLayouts: [String: SVGTextLayout] = [:]
        var resourceComposers: [String: Composer] = [:]
        func resourceTextLayout(for scope: ReaderEPUBSVGResources.Scope) throws -> SVGTextLayout {
            let path = scope.chapter.reference.path
            if path == chapter.reference.path { return textLayout }
            if let cached = resourceTextLayouts[path] { return cached }
            var appearance = ReaderWebAppearance()
            appearance.restorePublicationTypography()
            let typography = try ReaderEPUBTypography(chapter: scope.chapter, stylesheet: scope.css, appearance: appearance)
            let layout = SVGTextLayout(chapter: scope.chapter, css: scope.css, children: scope.children,
                text: typography.attributed, definitionText: typography.svgDefinitionText,
                svgTextInstance: typography.svgTextInstance, layoutRange: { $0 }, svgResources: nil)
            if resourceTextLayouts.count < 32 { resourceTextLayouts[path] = layout }
            return layout
        }
        var remainingResourceNodes = ReaderEPUBSVGMasks.maximumExpandedNodes
        let resources = Resources(pageViewport: size, layoutRange: layoutRange, imageReference: imageReference,
                                  imageSize: imageSize, alternativeText: alternativeText,
                                  svgImageHasAspectRatio: svgImageHasAspectRatio,
                                  svgIntrinsicSize: svgIntrinsicSize,
                                  legacyPageImage: legacyPageImage,
                                  additionalAnchorPaths: additionalAnchorPaths,
                                  accessibilityArtworkPaths: Set(accessibility.labels.keys),
                                  clipTextLayout: resourceTextLayout(for:),
                                  consumeResourceNode: {
                                      guard remainingResourceNodes > 0 else { throw ReaderEPUBError.resourceLimit }
                                      remainingResourceNodes -= 1
                                  },
                                  resourceComposer: { scope in
                                      let path = scope.chapter.reference.path
                                      if let cached = resourceComposers[path] { return cached }
                                      let gradients = ReaderEPUBSVGGradients(chapter: scope.chapter, css: scope.css,
                                                                             children: scope.children, resources: nil)
                                      let patterns = ReaderEPUBSVGPatterns(scope: scope, resources: nil)
                                      let markers = ReaderEPUBSVGMarkers(page: scope, resources: nil)
                                      let clips = ReaderEPUBSVGClips(chapter: scope.chapter, css: scope.css,
                                                                     children: scope.children, resources: nil)
                                      let masks = ReaderEPUBSVGMasks(chapter: scope.chapter, css: scope.css,
                                                                     children: scope.children, resources: nil)
                                      let filters = ReaderEPUBSVGFilters(chapter: scope.chapter, css: scope.css, children: scope.children)
                                      let composer = try Composer(textLayout: resourceTextLayout(for: scope), children: scope.children,
                                                                  size: scope.chapter.fixedPageSize ?? size, gradients: gradients, patterns: patterns, markers: markers,
                                                                  clips: clips, masks: masks, filters: filters, staticResource: true)
                                      if resourceComposers.count < 32 { resourceComposers[path] = composer }
                                      return composer
                                  })
        var composed: [Layer]
        if let root, root.name == "svg" {
            composed = try composer.svg(root, in: sheet, clip: sheet, link: nil, resources: resources,
                                        stretchesViewBox: embeddedImage?.stretchesViewBox == true)
        } else if let root {
            composed = try composer.box(root, flow: sheet, containing: sheet, clip: sheet, link: nil, resources: resources).layers
        } else { composed = [] }
        var usesBlending = false
        Self.forEachLayer(composed) { item in
            if !usesBlending { usesBlending = item.layer.groupsStarting.contains { $0.blendMode != .normal } }
            let layer = item.layer
            guard item.selectable, layer.svgVisible,
                  !layer.anchorPaths.isEmpty || !layer.accessibilityArtworkPaths.isEmpty else { return }
            func projected(_ local: CGRect) -> CGRect {
                guard !local.isEmpty else { return .null }
                if let ancestor = item.ancestorClip {
                    var map = item.transform
                    return ancestor.intersection(CGPath(rect: local, transform: &map)).boundingBoxOfPath
                }
                return local.applying(item.transform)
            }
            if !layer.anchorPaths.isEmpty {
                let bounds = projected(layer.graphicBounds)
                if !bounds.isEmpty {
                    for path in layer.anchorPaths { anchors[path, default: .null] = anchors[path, default: .null].union(bounds) }
                }
            }
            guard !layer.skipsPainting, !layer.accessibilityArtworkPaths.isEmpty else { return }
            let local: CGRect
            switch layer.content {
            case .positionedText(let text):
                let (path, transform) = text.cellOutline
                local = layer.visibleBounds(of: path, transform: transform)
            case .text(_, let rect, _), .inlineText(_, let rect):
                local = layer.visibleBounds(of: rect, transform: .identity)
            default:
                local = layer.graphicBounds
            }
            let bounds = projected(local)
            guard !bounds.isEmpty else { return }
            for path in layer.accessibilityArtworkPaths {
                let artwork = accessibleArtwork[path]
                let link = layer.link
                accessibleArtwork[path] = (artwork?.bounds.union(bounds) ?? bounds,
                                           artwork == nil || artwork?.link == link ? link : nil)
            }
        }
        func clearGeometry(_ layers: inout [Layer]) {
            for index in layers.indices {
                layers[index].anchorPaths = []
                layers[index].accessibilityArtworkPaths = []
                layers[index].objectGeometry = nil
                if case .embedded(var embedded) = layers[index].content {
                    clearGeometry(&embedded.layers)
                    layers[index].content = .embedded(embedded)
                }
            }
        }
        clearGeometry(&composed)
        layers = composed
        graphicAnchors = anchors
        let graphics: [AccessibilitySourceItem] = chapter.elements.compactMap { element in
            guard let label = accessibility.labels[element.path], let artwork = accessibleArtwork[element.path] else { return nil }
            let graphic = AccessibilityGraphic(path: element.path, source: element.range, label: label, bounds: artwork.bounds, link: artwork.link)
            let offset = element.range.lowerBound
            return .init(source: offset..<offset, graphic: graphic)
        }
        let hiddenText = try chapter.hiddenSVGTextRanges(using: css)
        let exclusions = (accessibility.excluded + hiddenText).map { AccessibilitySourceItem(source: $0, graphic: nil) }
        accessibilitySourceItems = (graphics + exclusions).enumerated().sorted {
            ($0.element.source.lowerBound, $0.offset) < ($1.element.source.lowerBound, $1.offset)
        }.map(\.element)
        self.usesBlending = usesBlending
    }

    typealias DrawText = ([Int], Range<Int>, CGRect, ReaderEPUBWritingMode, CGContext) -> Void
    typealias DrawImage = (ReaderEPUBReference, CGRect, CGContext, CGFloat?, Bool, ReaderEPUBImageSampling) -> Void

    static func textFrame(_ range: Range<Int>, in rect: CGRect, mode: ReaderEPUBWritingMode,
                          height: CGFloat, using setter: CTFramesetter) -> CTFrame {
        let bounds = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        let attributes = [kCTFrameProgressionAttributeName: mode.progression.rawValue] as CFDictionary
        return CTFramesetterCreateFrame(setter, CFRange(location: range.lowerBound, length: range.count),
                                        CGPath(rect: bounds, transform: nil), attributes)
    }

    static func drawTextFrame(_ range: Range<Int>, in rect: CGRect, mode: ReaderEPUBWritingMode,
                              using setter: CTFramesetter, context: CGContext) {
        let frame = textFrame(range, in: rect, mode: mode, height: 0, using: setter)
        context.saveGState()
        context.clip(to: rect)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    func draw(in context: CGContext, scale: CGFloat,
              drawText: DrawText?, drawImage: DrawImage?) {
        // A book page or an SVG image has its own backdrop. The reader's paper and an image's host are outside it.
        if usesBlending { context.beginTransparencyLayer(in: CGRect(origin: .zero, size: size), auxiliaryInfo: nil) }
        Self.drawLayers(layers, in: context, scale: scale, drawText: drawText, drawImage: drawImage)
        if usesBlending { context.endTransparencyLayer() }
    }

    static func drawLayers(_ layers: [Layer], in context: CGContext, scale: CGFloat = 1, maskPixels: Int? = nil,
                           drawText: DrawText? = nil,
                           drawImage: DrawImage? = nil) {
        func drawLayer(_ layer: ReaderEPUBFixedPage.Layer, at index: Int, in context: CGContext, scale: CGFloat, limit: Int?) {
            guard layer.svgVisible, !layer.skipsPainting, !layer.clip.isEmpty else { return }
            context.saveGState()
            context.clip(to: layer.clip)
            if let clip = layer.paintClip {
                context.addPath(clip)
                context.clip()
            }
            switch layer.content {
            case let .text(range, rect, mode):
                drawText?([index], range, rect, mode, context)
            case let .inlineText(lines, rect):
                drawText?([index], 0..<0, rect, lines.first?.mode ?? .horizontal, context)
            case .embedded(let embedded):
                context.concatenate(embedded.transform)
                let density = max(hypot(embedded.transform.a, embedded.transform.b), hypot(embedded.transform.c, embedded.transform.d))
                let nestedText: DrawText? = drawText.map { text in
                    { address, range, rect, mode, canvas in text([index] + address, range, rect, mode, canvas) }
                }
                drawLayers(embedded.layers, in: context, scale: scale * density, maskPixels: limit,
                           drawText: nestedText, drawImage: drawImage)
            case .positionedText(let positioned), .graphicText(let positioned, _):
                positioned.draw(in: context, pixelLimit: limit, drawImage: drawImage)
            case let .image(reference, rect): drawImage?(reference, rect, context, nil, false, .auto)
            case .positionedImage(let image):
                context.concatenate(image.transform)
                if let clip = image.clip { context.clip(to: clip) }
                let width = image.rect.width * hypot(image.transform.a, image.transform.b)
                let height = image.rect.height * hypot(image.transform.c, image.transform.d)
                drawImage?(image.reference, image.rect, context, max(width, height) * scale, true, image.sampling)
            case .imageAlternative(let alternative):
                context.concatenate(alternative.transform)
                context.clip(to: CGRect(origin: .zero, size: alternative.size))
                context.translateBy(x: 0, y: alternative.size.height)
                context.scaleBy(x: 1, y: -1)
                context.textMatrix = .identity
                CTFrameDraw(alternative.frame, context)
            case let .fill(color, rect):
                context.setFillColor(color)
                context.fill(rect)
            case .background(let background):
                background.draw(in: context, limit: limit) { reference, rect, canvas, decodeSize in
                    drawImage?(reference, rect, canvas, decodeSize, false, .auto)
                }
            case .boxShadow(let shadow): shadow.draw(in: context, limit: limit)
            case .vector(let vector): vector.draw(in: context, scale: scale, pixelLimit: limit, drawImage: drawImage)
            }
            context.restoreGState()
        }
        func draw(_ range: Range<Int>, in context: CGContext, scale: CGFloat, limit: Int?, skipping firstGroups: Int = 0) {
            var index = range.lowerBound
            while index < range.upperBound {
                let layer = layers[index]
                let groupIndex = index == range.lowerBound ? firstGroups : 0
                guard layer.groupsStarting.indices.contains(groupIndex) else {
                    drawLayer(layer, at: index, in: context, scale: scale, limit: limit)
                    index += 1
                    continue
                }
                let group = layer.groupsStarting[groupIndex]
                let members = index..<(index + group.layers)
                context.saveGState()
                if let clip = group.clip {
                    context.addPath(clip)
                    context.clip()
                }
                if let mask = group.mask {
                    let applied = mask.apply(in: context, within: group.bounds, pixelLimit: limit) { layers, bitmap, scale, limit in
                        drawLayers(layers, in: bitmap, scale: scale, maskPixels: limit, drawImage: drawImage)
                    } drawImage: { reference, rect, bitmap, decodeSize in
                        drawImage?(reference, rect, bitmap, decodeSize, false, .auto)
                    }
                    if !applied { context.clip(to: .zero) }
                }
                if group.isolated {
                    context.setAlpha(group.opacity)
                    context.setBlendMode(group.blendMode)
                    context.beginTransparencyLayer(in: group.bounds, auxiliaryInfo: nil)
                }
                if let filter = group.filter {
                    filter.draw(in: context, limit: limit, drawImage: drawImage) { bitmap, density, budget in
                        draw(members, in: bitmap, scale: density, limit: budget, skipping: groupIndex + 1)
                    }
                } else {
                    draw(members, in: context, scale: scale, limit: limit, skipping: groupIndex + 1)
                }
                if group.isolated { context.endTransparencyLayer() }
                context.restoreGState()
                index = members.upperBound
            }
        }
        draw(layers.indices, in: context, scale: scale, limit: maskPixels)
    }

    static func isGraphicFragment(_ element: ReaderEPUBChapter.Element) -> Bool {
        if element.name == "img" || (element.name == "object" && element.image != nil) { return true }
        guard element.namespace == ReaderEPUBMarkup.svgNamespace || element.name == "svg" else { return false }
        switch element.name {
        case "image", "use", "rect", "circle", "ellipse", "line", "polyline", "polygon", "path": return true
        case "svg", "g", "a": return element.range.isEmpty
        default: return false
        }
    }

    enum AccessibilityContent {
        case text(Range<Int>)
        case image(AccessibilityGraphic)
    }

    func accessibilityContent(sourceLength: Int) -> [AccessibilityContent] {
        var offset = 0
        var parts: [AccessibilityContent] = []
        for item in accessibilitySourceItems {
            if offset < item.source.lowerBound {
                parts.append(.text(offset..<item.source.lowerBound))
            }
            if let graphic = item.graphic { parts.append(.image(graphic)) }
            offset = max(offset, item.source.upperBound)
        }
        if offset < sourceLength { parts.append(.text(offset..<sourceLength)) }
        return parts
    }

    private static func accessibilityArtworkSources(in chapter: ReaderEPUBChapter, children: [[Int]: [ReaderEPUBChapter.Element]])
        -> (labels: [[Int]: String], excluded: [Range<Int>]) {
        let text = chapter.text.string as NSString
        func normalize(_ value: String) -> String? {
            let words = value.split(whereSeparator: \.isWhitespace)
            return words.isEmpty ? nil : words.joined(separator: " ")
        }
        func spoken(_ element: ReaderEPUBChapter.Element) -> String? {
            normalize(text.substring(with: NSRange(element.range)))
        }
        func references(_ value: String?) -> String? {
            value.flatMap { value in
                normalize(value.split(whereSeparator: \.isWhitespace).compactMap {
                    chapter.element(withFragment: String($0)).flatMap(spoken)
                }.joined(separator: " "))
            }
        }
        let graphics = svgShapeNames.union(["svg", "g", "a", "image", "use", "switch"])
        let metadata: Set<String> = ["title", "desc", "metadata"]
        let hidden = Set(chapter.elements.lazy.filter { $0.attributes["aria-hidden"]?.lowercased() == "true" }.map(\.path))
        var atomic: Set<[Int]> = []
        var labels: [[Int]: String] = [:]
        var excluded: [Range<Int>] = []
        for element in chapter.elements {
            let isSVG = element.namespace == ReaderEPUBMarkup.svgNamespace
            let isImage = isSVG ? element.name == "image" : element.name == "img"
            let suppressed = (!hidden.isEmpty || !atomic.isEmpty) && (0...element.path.count).contains { depth in
                let path = Array(element.path.prefix(depth))
                return hidden.contains(path) || atomic.contains(path)
            }
            if isSVG && (metadata.contains(element.name) || suppressed) {
                if !element.range.isEmpty { excluded.append(element.range) }
                continue
            }
            guard !suppressed, !element.isFormula, isImage || (isSVG && graphics.contains(element.name)) else { continue }
            let role = element.attributes["role"]?.split(whereSeparator: \.isWhitespace).first
            guard role != "presentation", role != "none" else { continue }
            let direct = children[element.path, default: []]
            let title = direct.first { $0.name == "title" }.flatMap(spoken)
            let description = direct.first { $0.name == "desc" }.flatMap(spoken)
            let name = references(element.attributes["aria-labelledby"])
                ?? element.attributes["aria-label"].flatMap(normalize)
                ?? element.attributes["alt"].flatMap(normalize) ?? title
            let details = references(element.attributes["aria-describedby"]) ?? description
            let parts = [name, details == name ? nil : details].compactMap { $0 }
            guard !parts.isEmpty else { continue }
            labels[element.path] = parts.joined(separator: ", ")
            if isImage || role == "img" || role == "graphics-symbol" {
                atomic.insert(element.path)
                if !element.range.isEmpty { excluded.append(element.range) }
            }
        }
        return (labels, excluded)
    }

    static func dimensions(_ chapter: ReaderEPUBChapter, viewport: CGSize, embeddedSVG: Bool = false) -> CGSize? {
        if let root = chapter.elements.first, root.name == "svg" {
            let box = viewBox(root)
            // A standalone EPUB SVG uses its viewBox as the book page's containing block.
            if !embeddedSVG, let box, !box.isEmpty { return box.size }
            func authoredLength(_ attribute: String) -> CGFloat? {
                guard let value = root.attributes[attribute], !value.hasSuffix("%"),
                      let size = length(value), size > 0 else { return nil }
                return size
            }
            let width = authoredLength("width")
            let height = authoredLength("height")
            if let width, let height { return CGSize(width: width, height: height) }
            if let box, !box.isEmpty {
                let scale = width.map { $0 / box.width } ?? height.map { $0 / box.height } ?? 1
                let size = CGSize(width: box.width * scale, height: box.height * scale)
                guard size.width <= 32_768, size.height <= 32_768 else { return nil }
                return size
            }
            if !embeddedSVG {
                return chapter.viewport.flatMap { viewportDimensions($0, device: viewport) } ?? chapter.fixedPageSize
                    ?? CGSize(width: width ?? 300, height: height ?? 150)
            }
        }
        return chapter.viewport.flatMap { viewportDimensions($0, device: viewport) } ?? chapter.fixedPageSize
    }

    static func viewportDimensions(_ viewport: String, device: CGSize? = nil) -> CGSize? {
        var width: CGFloat?
        var height: CGFloat?
        for token in viewport.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let pair = token.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "width" where width == nil:
                width = pair[1] == "device-width" ? device?.width : Double(pair[1]).map { CGFloat($0) }
            case "height" where height == nil:
                height = pair[1] == "device-height" ? device?.height : Double(pair[1]).map { CGFloat($0) }
            default: break
            }
        }
        guard let width, let height, width > 0, width <= 32_768, height > 0, height <= 32_768
            else { return nil }
        return CGSize(width: width, height: height)
    }

    static func supportsMaskContent(in scope: ReaderEPUBSVGResources.Scope, root: ReaderEPUBChapter.Element, viewport: CGSize) -> Bool {
        supports(scope.chapter, css: scope.css, maskContent: (root, viewport))
    }

    private static let fixedBoxes: Set<String> = ["address", "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption",
        "figure", "footer", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html", "img", "li", "main", "nav", "object", "ol", "p",
        "pre", "section", "svg", "table", "td", "th", "ul", "body"]

    private static let tableDisplay = ["caption": "table-caption", "table": "table", "td": "table-cell", "th": "table-cell",
                                       "thead": "table-header-group", "tbody": "table-row-group", "tfoot": "table-footer-group",
                                       "tr": "table-row", "colgroup": "table-column-group", "col": "table-column"]

    private static func ownsFixedBox(_ element: ReaderEPUBChapter.Element, style: [String: String]) -> Bool {
        fixedBoxes.contains(element.name) || ["absolute", "relative", "fixed"].contains(style["position"]?.lowercased() ?? "")
            || ["block", "flex", "-webkit-flex", "inline-block", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(style["display"] ?? "")
            || ReaderEPUBGridLayout.Display(style["display"]) != nil
            || (element.name == "math" && element.attributes["display"] == "block")
    }

    static func supports(_ chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, svgResources: ReaderEPUBSVGResources? = nil,
                         embeddedSVGSize: CGSize? = nil,
                         maskContent: (root: ReaderEPUBChapter.Element, viewport: CGSize)? = nil) -> Bool {
        guard let size = maskContent?.viewport ?? embeddedSVGSize ?? dimensions(chapter, viewport: CGSize(width: 1024, height: 768))
            else { return false }
        let svgElements = svgShapeNames.union(["svg", "symbol", "g", "switch", "defs", "use", "a", "image", "foreignobject", "title", "desc", "metadata", "view",
                                               "tspan", "textpath", "stop", "clippath", "mask", "pattern", "marker"])
            .union(ReaderEPUBMarkup.svgTextRoots).union(ReaderEPUBMarkup.svgFlowBlocks)
            .union(ReaderEPUBMarkup.svgFlowSpans).union(ReaderEPUBMarkup.svgFlowRegions)
            .union(ReaderEPUBSVGGradients.elementNames)
        let children = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
        let gradients = ReaderEPUBSVGGradients(chapter: chapter, css: css, children: children, resources: svgResources)
        let clips = ReaderEPUBSVGClips(chapter: chapter, css: css, children: children, resources: svgResources)
        let masks = ReaderEPUBSVGMasks(chapter: chapter, css: css, children: children, resources: svgResources)
        let filters = ReaderEPUBSVGFilters(chapter: chapter, css: css, children: children, resources: svgResources)
        let selected = maskContent.map { masks.elementsUsed(by: $0.root, clips: clips) }
        let elements = selected.map { paths in chapter.elements.filter { paths.contains($0.path) } } ?? chapter.elements
        let scope = ReaderEPUBSVGResources.Scope(chapter: chapter, css: css, children: children)
        let patterns = ReaderEPUBSVGPatterns(scope: scope, resources: svgResources)
        let markers = ReaderEPUBSVGMarkers(page: scope, resources: svgResources)
        let clipTextReferences = Set(elements.compactMap { element -> [Int]? in
            guard element.name == "use", chapter.element(at: Array(element.path.dropLast()))?.name == "clippath",
                  let href = element.attributes["href"], let reference = ReaderEPUBReference(href: href, from: chapter.reference.path),
                  reference.path == chapter.reference.path,
                  let target = reference.fragment.flatMap(chapter.element(withFragment:)),
                  ReaderEPUBMarkup.svgTextRoots.contains(target.name), target.svgDefinitionRange != nil else { return nil }
            return target.path
        })
        var svgStyles: [[Int]: [String: String]] = [:]
        var svgViewports: [[Int]: CGSize] = [:]
        var svgTextPaths = Set<[Int]>()
        var omittedSVGTextPaths = Set<[Int]>()
        var legacyFlowPaths = Set<[Int]>()
        var flowGeometryPaths = Set<[Int]>()
        var clipDefinitions = Set<[Int]>()
        var clipTextPaths = Set<[Int]>()
        var maskDefinitions = Set<[Int]>()
        var filterDefinitions = Set<[Int]>()
        var displayNone = Set<[Int]>()
        var validatedUses = Set<ReaderEPUBReference>()
        return !Task.isCancelled && elements.allSatisfy { element in
            let isSVG = element.namespace == ReaderEPUBMarkup.svgNamespace || element.name == "svg"
            let style = css.svgDeclarations(for: element)
            let parent = Array(element.path.dropLast())
            let display = style["display"] ?? (isSVG ? element.attributes["display"] : nil)
            if displayNone.contains(parent) || display?.lowercased() == "none" {
                displayNone.insert(element.path)
                // SVG definitions remain available to references from outside this subtree.
                if !isSVG { return true }
            }
            if isSVG, element.name == "filter" || filterDefinitions.contains(parent) {
                filterDefinitions.insert(element.path)
                return true
            }
            let textRoot = ReaderEPUBMarkup.svgTextRoots.contains(element.name)
            let clipText = isSVG && (clipTextPaths.contains(parent) || (textRoot
                && (clipDefinitions.contains(parent) || (clipTextReferences.contains(element.path) && !maskDefinitions.contains(parent)))))
            if isSVG {
                if omittedSVGTextPaths.contains(parent)
                    || ((svgTextPaths.contains(parent) || clipTextPaths.contains(parent)) && display?.lowercased() == "none") {
                    omittedSVGTextPaths.insert(element.path)
                    return true
                }
                guard svgElements.contains(element.name) else { return false }
                let flow = element.name == "flowroot" || legacyFlowPaths.contains(parent)
                let region = ReaderEPUBMarkup.svgFlowRegions.contains(element.name)
                let flowGeometry = region || flowGeometryPaths.contains(parent)
                if flow { legacyFlowPaths.insert(element.path) }
                if flowGeometry {
                    guard flow, region || svgShapeNames.contains(element.name)
                            || ["g", "use", "title", "desc", "metadata"].contains(element.name) else { return false }
                    flowGeometryPaths.insert(element.path)
                } else if ReaderEPUBMarkup.svgFlowBlocks.contains(element.name) || ReaderEPUBMarkup.svgFlowSpans.contains(element.name) {
                    guard flow else { return false }
                }
                let inherited = svgStyles[parent] ?? (maskContent == nil ? [:]
                    : ReaderEPUBSVGMasks.inheritedPaint(for: element, in: scope, keys: svgInheritedStyles))
                let properties = svgProperties(element, css: style, inherited: inherited)
                if element.name == "path", let data = properties["d"], !supportsPathDataSize(data) { return false }
                guard clips.supports(properties["clip-path"]) else { return false }
                if !ReaderEPUBSVGGradients.elementNames.contains(element.name), element.name != "pattern",
                   !supportsSVGTransform(element, style: properties,
                                         outerViewport: element.name == "svg" && svgViewports[parent] == nil,
                                         allowsContainerBox: !flowGeometry && !clipDefinitions.contains(parent)) { return false }
                if element.name == "mask" || maskDefinitions.contains(parent) {
                    maskDefinitions.insert(element.path)
                }
                if element.name == "clippath" {
                    clipDefinitions.insert(element.path)
                    return true
                }
                if clipDefinitions.contains(parent), !textRoot {
                    return svgShapeNames.contains(element.name) || ["use", "title", "desc", "metadata"].contains(element.name)
                }
                svgStyles[element.path] = properties.filter { svgCarriedStyles.contains($0.key) }
                var viewport = svgViewports[parent] ?? size
                if element.name == "svg" || element.name == "symbol" {
                    if svgViewports[parent] != nil {
                        guard let frame = nestedViewport(properties, in: viewport) else { return false }
                        viewport = frame.size
                    }
                    viewport = viewBox(element)?.size ?? viewport
                }
                if element.name == "mask", ReaderEPUBSVGMasks.usesObjectContent(element) { viewport = CGSize(width: 1, height: 1) }
                if element.name == "marker" { viewport = viewBox(element)?.size ?? viewport }
                svgViewports[element.path] = viewport
                guard clipText || masks.supports(properties, viewport: viewport) else { return false }
                if element.name == "textpath" {
                    guard svgTextPaths.contains(parent),
                          supportsSVGTextPath(properties, in: chapter, css: css, resources: svgResources) else { return false }
                } else if element.name == "use",
                          let target = useTarget(properties["href"], from: element, in: chapter, resources: svgResources) {
                    if target.element.name == "svg" || target.element.name == "symbol" {
                        let declarations = target.scope?.css ?? css
                        let own = svgProperties(target.element, css: declarations.svgDeclarations(for: target.element,
                            instanceRoot: target.element.path, instanceVariables: css.computedVariables(for: element)),
                                                inherited: [:])
                        guard useViewport(properties, for: own, in: viewport) != nil else { return false }
                    }
                    if let scope = target.scope, validatedUses.insert(target.reference).inserted,
                       !supportsMaskContent(in: scope, root: target.element, viewport: viewBox(target.element)?.size ?? viewport) {
                        return false
                    }
                }
                if !flowGeometry, svgShapeNames.contains(element.name) || element.name == "use" ||
                    (!clipText && (textRoot || svgTextPaths.contains(parent))) {
                    guard gradients.supportsPaint(properties["fill"]),
                          gradients.supportsPaint(properties["stroke"]),
                          patterns.supportsPaint(properties["fill"], viewport: viewport, inheritedKeys: svgInheritedStyles),
                          patterns.supportsPaint(properties["stroke"], viewport: viewport, inheritedKeys: svgInheritedStyles) else { return false }
                    for property in ReaderEPUBSVGMarkers.properties {
                        if let definition = markers.definition(for: properties[property]),
                           definition.reference.path != chapter.reference.path,
                           let dimensions = definition.size(in: viewport),
                           !supportsMaskContent(in: definition.scope, root: definition.element,
                                                viewport: viewBox(definition.element)?.size ?? dimensions) { return false }
                    }
                }
                if !flowGeometry, textRoot || svgTextPaths.contains(parent) {
                    if !textRoot, let clip = properties["clip-path"], clip != "none" { return false }
                    if !clipText, !textRoot, ReaderEPUBSVGMasks.usesMask(properties) { return false }
                    if !clipText, !textRoot, filters.applies(properties["filter"]) { return false }
                    guard supportsSVGText(element, properties: properties, geometryOnly: clipText) else { return false }
                    svgTextPaths.insert(element.path)
                    if clipText { clipTextPaths.insert(element.path) }
                } else if element.name == "tspan" {
                    return false
                }
                if element.name == "pattern" { return true }
                if ReaderEPUBSVGGradients.elementNames.contains(element.name) {
                    let transform = style["transform"] ?? element.attributes["gradientTransform"]
                        ?? element.attributes["gradienttransform"]
                    return transform == nil || transform == "none" || transform.flatMap(affine) != nil
                }
                if !clipText {
                    guard svgOpacity(properties["opacity"], inheriting: 1) != nil else { return false }
                    guard filters.supports(properties["filter"]) else { return false }
                }
            }
            if element.name == "canvas" { return false }
            guard ReaderEPUBWritingMode.supportsCSS(in: style) else { return false }
            if let display = style["display"], !["none", "block", "inline", "inline-block"].contains(display),
               display != tableDisplay[element.name], isSVG || (ReaderEPUBGridLayout.Display(display) == nil
                && !["flex", "-webkit-flex", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(display)) { return false }
            let position = style["position"]?.lowercased()
            if let position, !["static", "absolute", "relative", "fixed"].contains(position) { return false }
            if !isSVG {
                if let clip = style["clip-path"], clip != "none" {
                    guard ownsFixedBox(element, style: style), clips.supports(clip) else { return false }
                }
                if let value = style["opacity"] {
                    guard let opacity = svgOpacity(value, inheriting: 1),
                          ownsFixedBox(element, style: style)
                            || (opacity == 1 && value.lowercased() != "inherit") else { return false }
                }
                if ReaderEPUBSVGFilters.usesFilter(style["filter"]) {
                    guard filters.supports(style["filter"]),
                          ownsFixedBox(element, style: style) || !filters.applies(style["filter"]) else { return false }
                }
                if ReaderEPUBSVGMasks.usesMask(style) {
                    guard ownsFixedBox(element, style: style), masks.supports(style, viewport: size) else { return false }
                }
            }
            if !isSVG, let value = transformValue(style) {
                let reference = CGRect(x: 0, y: 0, width: 100, height: 100)
                guard ownsFixedBox(element, style: style),
                      !["td", "th", "caption"].contains(element.name),
                      htmlTransform(value, style: style, border: reference, content: reference, em: 16, viewport: size) != nil
                else { return false }
            }
            if position == "fixed" || style["float"] == nil || style["float"] == "none" { return true }
            guard !isSVG, let container = chapter.element(at: parent) else { return false }
            return ["flex", "-webkit-flex"].contains(css.declarations(for: container)["display"] ?? "")
        }
    }

    private static func svgProperties(_ element: ReaderEPUBChapter.Element, css: [String: String],
                                      inherited: [String: String]) -> [String: String] {
        let attributes = ReaderEPUBSVGMarkers.presentationAttributes(element.attributes)
        var properties = inherited.merging(attributes) { _, new in new }.merging(css) { _, new in new }
        if let direction = css["direction"] ?? attributes["direction"] ?? attributes["dir"] {
            switch direction {
            case "rtl", "ltr", "initial": properties["direction"] = direction
            default: properties["direction"] = inherited["direction"]
            }
        }
        let effect = css["vector-effect"] ?? attributes["vector-effect"]
        properties["vector-effect"] = effect == "inherit" ? inherited["vector-effect"] : effect
        for key in svgCompositingProperties + objectPlacementProperties {
            let value = css[key] ?? attributes[key]
            properties[key] = value?.lowercased() == "inherit" ? inherited[key] : value
        }
        switch properties["color"]?.lowercased() {
        case "currentcolor", "inherit", "unset", "revert", "revert-layer": properties["color"] = inherited["color"]
        case "initial": properties["color"] = "black"
        default: break
        }
        if let order = properties["paint-order"], order == "inherit" || order == "unset" || order == "revert" {
            properties["paint-order"] = inherited["paint-order"]
        } else if let order = properties["paint-order"], order != "initial", Vector.PaintOperation.order(order) == nil {
            properties["paint-order"] = inherited["paint-order"]
        }
        switch properties["shape-rendering"]?.lowercased() {
        case "auto", "optimizespeed", "crispedges", "geometricprecision": break
        case "initial": properties["shape-rendering"] = "auto"
        default: properties["shape-rendering"] = inherited["shape-rendering"]
        }
        if let value = properties["image-rendering"] {
            properties["image-rendering"] = ReaderEPUBImageSampling.resolve(value)?.rawValue ?? inherited["image-rendering"]
        }
        if let events = properties["pointer-events"] {
            properties["pointer-events"] = SVGPointerEvents.resolve(events,
                inheriting: SVGPointerEvents.resolve(inherited["pointer-events"])).rawValue
        }
        if let visibility = properties["visibility"] {
            properties["visibility"] = svgVisibility(visibility, inheriting: svgVisibility(inherited["visibility"]))
                ? "visible" : "hidden"
        }
        for key in ReaderEPUBSVGMarkers.properties + ["fill", "stroke"] {
            if properties[key] == "inherit" || properties[key] == "unset" { properties[key] = inherited[key] }
            if properties[key] == "initial" { properties[key] = key == "fill" ? "black" : "none" }
        }
        for key in ["fill-opacity", "stroke-opacity"] {
            switch properties[key]?.lowercased() {
            case "inherit", "unset": properties[key] = inherited[key]
            case "initial", "revert", "revert-layer": properties[key] = nil
            default: break
            }
        }
        return properties
    }

    static func svgOpacity(_ value: String?, inheriting parent: CGFloat) -> CGFloat? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return 1 }
        switch value.lowercased() {
        case "inherit": return parent
        case "none", "initial", "unset", "revert", "revert-layer": return 1
        default: return ReaderEPUBCSSMeasurement.numberOrPercentage(value).map { min(1, max(0, $0)) }
        }
    }

    static func isSVGPaintReference(_ value: String?) -> Bool {
        guard let value else { return false }
        return value == "context-fill" || value == "context-stroke" || ReaderEPUBCSS.address(in: value[...]) != nil
    }

    static func supportsSVGText(_ element: ReaderEPUBChapter.Element, properties: [String: String], geometryOnly: Bool) -> Bool {
        let textRoot = ReaderEPUBMarkup.svgTextRoots.contains(element.name)
        guard textRoot || ["tspan", "textpath", "a"].contains(element.name) || ReaderEPUBMarkup.svgFlowBlocks.contains(element.name)
                || ReaderEPUBMarkup.svgFlowSpans.contains(element.name),
              textRoot || ((properties["transform"] == nil || properties["transform"] == "none")
                                       && properties["display"] != "none"),
              svgCoordinates.allSatisfy({ key in
                  properties[key].map { value in
                      let list = textList(value)
                      return !list.isEmpty && list.allSatisfy { length(String($0), relative: 1) != nil }
                  } ?? true
              }),
              properties["rotate"].map({ value in
                  let list = textList(value)
                  return !list.isEmpty && list.allSatisfy { textAngle($0) != nil }
              }) ?? true,
              ReaderEPUBTypography.supportsSVGBaseline(properties),
              properties["text-anchor"].map({ ["start", "middle", "end"].contains($0) }) ?? true else { return false }
        if geometryOnly { return true }
        func supportsPaint(_ value: String) -> Bool {
            let fallback = ReaderEPUBCSS.address(in: value[...])?.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            let paint = fallback ?? value
            if paint == "none" || paint == "context-fill" || paint == "context-stroke" || fallback == "" { return true }
            let value = ReaderEPUBCSSColor.isCurrent(paint) ? properties["color"] ?? "black" : paint
            return ReaderEPUBCSSColor.resolve(value) != nil
        }
        guard svgOpacity(properties["fill-opacity"], inheriting: 1) != nil,
              svgOpacity(properties["stroke-opacity"], inheriting: 1) != nil else { return false }
        return supportsPaint(properties["fill"] ?? "black") && supportsPaint(properties["stroke"] ?? "none")
    }

    static func supportsSVGTextPath(_ properties: [String: String], in chapter: ReaderEPUBChapter,
                                    css: ReaderEPUBCSS, resources: ReaderEPUBSVGResources? = nil) -> Bool {
        guard properties["method"].map({ $0 == "align" || $0 == "stretch" }) != false,
              properties["side"].map({ $0 == "left" || $0 == "right" }) != false,
              properties["startOffset"].map({ length($0, relative: 1) != nil }) != false else { return false }
        guard inlineTextPath(properties, em: 16) == nil,
              let source = textPathSource(properties["href"], in: chapter, css: css, resources: resources) else { return true }
        return supportsSVGTransform(source.element, style: source.properties)
    }

    private static func svgFragment(_ element: ReaderEPUBChapter.Element) -> String? {
        guard let href = element.attributes["href"], href.hasPrefix("#"), href.count > 1 else { return nil }
        return href.dropFirst().removingPercentEncoding
    }

    private struct UseTarget {
        let reference: ReaderEPUBReference
        let element: ReaderEPUBChapter.Element
        let scope: ReaderEPUBSVGResources.Scope?
    }

    private static func useTarget(_ href: String?, from use: ReaderEPUBChapter.Element, in chapter: ReaderEPUBChapter,
                                  resources: ReaderEPUBSVGResources?) -> UseTarget? {
        guard let href, !href.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let reference = ReaderEPUBReference(href: href, from: chapter.reference.path) else { return nil }
        let scope: ReaderEPUBSVGResources.Scope?
        if reference.path == chapter.reference.path { scope = nil }
        else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            scope = document.scope
        }
        let document = scope?.chapter ?? chapter
        let element = if let fragment = reference.fragment { document.element(withFragment: fragment) }
            else { document.elements.first }
        guard let element, element.namespace == ReaderEPUBMarkup.svgNamespace,
              svgShapeNames.contains(element.name) || ReaderEPUBMarkup.svgTextRoots.contains(element.name)
                || ["svg", "symbol", "g", "a", "image", "use"].contains(element.name),
              scope != nil || !use.path.starts(with: element.path) else { return nil }
        return UseTarget(reference: reference, element: element, scope: scope)
    }

    private struct TextPathSource {
        let element: ReaderEPUBChapter.Element
        let properties: [String: String]

        let authoredTransform: Bool

        var authorLength: CGFloat? {
            guard let value = properties["pathLength"] ?? properties["pathlength"],
                  let number = Double(value), number.isFinite, number > 0 else { return nil }
            return CGFloat(number)
        }
    }

    private static func textPathSource(_ href: String?, in chapter: ReaderEPUBChapter, css: ReaderEPUBCSS,
                                       resources: ReaderEPUBSVGResources?) -> TextPathSource? {
        guard let href, let reference = ReaderEPUBReference(href: href, from: chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        let source: ReaderEPUBChapter
        let stylesheet: ReaderEPUBCSS
        if reference.path == chapter.reference.path {
            source = chapter
            stylesheet = css
        } else {
            guard let document = try? resources?.document(for: reference) else { return nil }
            source = document.chapter
            stylesheet = document.stylesheet
        }
        guard let element = source.element(withFragment: fragment), element.namespace == ReaderEPUBMarkup.svgNamespace,
              svgShapeNames.contains(element.name) else { return nil }
        let declarations = stylesheet.svgDeclarations(for: element)
        return TextPathSource(element: element, properties: svgProperties(element, css: declarations, inherited: [:]),
                              authoredTransform: declarations["transform"] != nil)
    }

    private static func inlineTextPath(_ style: [String: String], em: CGFloat) -> TextPath? {
        guard let data = style["path"], let outline = svgPath(data, markers: nil) else { return nil }
        return TextPath(path: outline, startOffset: style["startOffset"], authorLength: nil,
                        em: em, reversed: style["side"] == "right")
    }

    static func length(_ source: String?, relative: CGFloat = 0, em: CGFloat = 16) -> CGFloat? {
        guard let source else { return nil }
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let units: [(String, CGFloat)] = [("rem", 16), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("%", relative / 100)]
        let unit = units.first { value.hasSuffix($0.0) }
        guard let number = Double(value.dropLast(unit?.0.count ?? 0)) else { return nil }
        let result = CGFloat(number) * (unit?.1 ?? 1)
        return result.isFinite && abs(result) <= 32_768 ? result : nil
    }

    static func svgGeometryLength(_ source: String?, relative: CGFloat, em: CGFloat = 16) -> CGFloat? {
        if let scalar = length(source, relative: relative, em: em) { return scalar }
        guard let source, let measurement = ReaderEPUBCSSMeasurement(source) else { return nil }
        let resolved = measurement.resolve(relative: relative, em: em)
        return abs(resolved) <= 32_768 ? resolved : nil
    }

    private static func numbers(_ source: String) -> [CGFloat] {
        source.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { length(String($0)) }
    }

    private static func textList(_ value: String?) -> [Substring] {
        value?.split(whereSeparator: { $0.isWhitespace || $0 == "," }) ?? []
    }

    private static func textAngle(_ value: Substring) -> CGFloat? {
        guard let degrees = Double(value), degrees.isFinite else { return nil }
        return CGFloat(degrees.truncatingRemainder(dividingBy: 360)) * .pi / 180
    }

    static func transformAngle(_ value: Substring) -> CGFloat? {
        let token = value.lowercased()
        let units: [(String, Double)] = [("grad", 400), ("deg", 360), ("rad", 2 * .pi), ("turn", 1)]
        for (unit, turn) in units where token.hasSuffix(unit) {
            guard let angle = Double(token.dropLast(unit.count)), angle.isFinite else { return nil }
            return CGFloat(angle.truncatingRemainder(dividingBy: turn) / turn) * 2 * .pi
        }
        return textAngle(value)
    }

    static func viewBox(_ element: ReaderEPUBChapter.Element) -> CGRect? {
        (element.attributes["viewBox"] ?? element.attributes["viewbox"]).flatMap(viewBox)
    }

    static func viewBox(_ source: String) -> CGRect? {
        let parts = source.split(whereSeparator: { $0.isWhitespace || $0 == "," })
        let values = parts.compactMap { part -> CGFloat? in
            guard let value = Double(part), value.isFinite, abs(value) <= 32_768 else { return nil }
            return CGFloat(value)
        }
        guard parts.count == 4, values.count == 4, values[2] >= 0, values[3] >= 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    private static func nestedViewport(_ properties: [String: String], in parent: CGSize) -> CGRect? {
        func coordinate(_ key: String, relative: CGFloat, fallback: CGFloat) -> CGFloat? {
            guard let value = properties[key], !["auto", "initial", "unset"].contains(value) else { return fallback }
            return svgGeometryLength(value, relative: relative)
        }
        guard let x = coordinate("x", relative: parent.width, fallback: 0),
              let y = coordinate("y", relative: parent.height, fallback: 0),
              let width = coordinate("width", relative: parent.width, fallback: parent.width),
              let height = coordinate("height", relative: parent.height, fallback: parent.height),
              width >= 0, height >= 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func useViewport(_ use: [String: String], for definition: [String: String], in parent: CGSize) -> CGRect? {
        var geometry = definition
        for axis in ["width", "height"] {
            if let value = use[axis], !["auto", "initial", "unset"].contains(value) { geometry[axis] = value }
        }
        return nestedViewport(geometry, in: parent)
    }

    private struct SVGViewport {
        let bounds: CGRect
        let transform: CGAffineTransform

        init?(_ element: ReaderEPUBChapter.Element, frame: CGRect, stretchesViewBox: Bool,
              view: ReaderEPUBSVGResources.View? = nil) {
            var attributes = element.attributes
            if let ratio = view?.aspectRatio { attributes["preserveAspectRatio"] = ratio }
            self.init(view?.bounds ?? viewBox(element) ?? CGRect(origin: .zero, size: frame.size), frame: frame,
                      attributes: attributes, stretchesViewBox: stretchesViewBox, viewTransform: view?.transform ?? .identity)
        }

        init?(_ box: CGRect, frame: CGRect, attributes: [String: String], stretchesViewBox: Bool = false,
              viewTransform: CGAffineTransform = .identity) {
            guard !box.isEmpty, !frame.isEmpty else { return nil }
            bounds = box
            let fitted = stretchesViewBox ? frame : fitSVG(box.size, into: frame, attributes: attributes)
            let x = fitted.width / box.width
            let y = fitted.height / box.height
            let tx = fitted.minX - box.minX * x
            let ty = fitted.minY - box.minY * y
            guard x.isFinite, y.isFinite, x > 0, y > 0, tx.isFinite, ty.isFinite else { return nil }
            transform = viewTransform.concatenating(CGAffineTransform(a: x, b: 0, c: 0, d: y, tx: tx, ty: ty))
        }
    }

    private static func fitSVG(_ source: CGSize, into rect: CGRect, attributes: [String: String]) -> CGRect {
        let value = attributes["preserveAspectRatio"] ?? attributes["preserveaspectratio"] ?? ""
        let tokens = value.split(whereSeparator: \.isWhitespace).drop(while: { $0 == "defer" })
        let alignment = tokens.first ?? "xMidYMid"
        if alignment == "none" { return rect }
        let ratios = (rect.width / source.width, rect.height / source.height)
        let scale = tokens.dropFirst().first == "slice" ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
        let size = CGSize(width: source.width * scale, height: source.height * scale)
        let x: CGFloat = alignment.hasPrefix("xMin") ? 0 : alignment.hasPrefix("xMax") ? 1 : 0.5
        let y: CGFloat = alignment.hasSuffix("YMin") ? 0 : alignment.hasSuffix("YMax") ? 1 : 0.5
        return CGRect(x: rect.minX + (rect.width - size.width) * x, y: rect.minY + (rect.height - size.height) * y,
                      width: size.width, height: size.height)
    }

    enum ObjectFit: String {
        case fill, contain, cover, none, scaleDown = "scale-down"

        func size(of intrinsic: ReaderEPUBImageIntrinsicSize, in box: CGRect, em: CGFloat, viewport: CGSize) -> CGSize {
            func resolve(_ size: ReaderEPUBMaskImage.Size) -> CGSize {
                size.resolve(intrinsic: intrinsic, in: box, em: em, viewport: viewport, repeatX: .noRepeat, repeatY: .noRepeat)
            }
            switch self {
            case .fill: return box.size
            case .contain: return resolve(.contain)
            case .cover: return resolve(.cover)
            case .none: return resolve(.dimensions(nil, nil))
            case .scaleDown:
                let natural = resolve(.dimensions(nil, nil))
                let contained = resolve(.contain)
                return CGSize(width: min(natural.width, contained.width), height: min(natural.height, contained.height))
            }
        }
    }

    private static func placeImage(_ intrinsic: ReaderEPUBImageIntrinsicSize, in box: CGRect, fit: String?, position: String?,
                                   em: CGFloat, viewport: CGSize, rightToLeft: Bool) -> CGRect {
        guard !box.isEmpty else { return .zero }
        let mode = fit.flatMap { ObjectFit(rawValue: $0.lowercased()) } ?? .fill
        let size = mode.size(of: intrinsic, in: box, em: em, viewport: viewport)
        let alignment = position.flatMap { ReaderEPUBMaskImage.Position.parse($0, forBasicShape: true) }
        let x = box.width - size.width
        let y = box.height - size.height
        let dx = alignment?.x.offset(freeSpace: x, em: em, viewport: viewport, rightToLeft: rightToLeft) ?? x / 2
        let dy = alignment?.y.offset(freeSpace: y, em: em, viewport: viewport, rightToLeft: rightToLeft) ?? y / 2
        return CGRect(x: box.minX + dx, y: box.minY + dy, width: size.width, height: size.height)
    }

    private struct Resources {
        let pageViewport: CGSize
        var layoutRange: (Range<Int>) -> Range<Int>
        let imageReference: (String, String) -> ReaderEPUBReference?
        let imageSize: (ReaderEPUBReference) -> CGSize?
        let alternativeText: (String, Int) -> NSAttributedString
        let svgImageHasAspectRatio: (ReaderEPUBReference) -> Bool
        let svgIntrinsicSize: (ReaderEPUBReference) -> ReaderEPUBImageIntrinsicSize?
        let legacyPageImage: [Int]?
        let additionalAnchorPaths: Set<[Int]>
        let accessibilityArtworkPaths: Set<[Int]>
        let clipTextLayout: (ReaderEPUBSVGResources.Scope) throws -> SVGTextLayout
        let consumeResourceNode: () throws -> Void
        let resourceComposer: (ReaderEPUBSVGResources.Scope) throws -> Composer

        func intrinsicSize(of reference: ReaderEPUBReference, natural: CGSize) -> ReaderEPUBImageIntrinsicSize {
            svgIntrinsicSize(reference) ?? .init(width: natural.width, height: natural.height, ratio: natural.width / natural.height)
        }

        func recordsAnchor(for element: ReaderEPUBChapter.Element) -> Bool {
            element.id != nil || additionalAnchorPaths.contains(element.path)
        }
    }

    fileprivate struct TextPath {
        private struct Segment {
            let origin: CGPoint
            let end: CGPoint
            let upperBound: CGFloat
            let length: CGFloat
            let subpath: Int
        }

        private let segments: [Segment]
        private let subpathSegments: [Int: Range<Int>]
        private let wraps: Bool
        private let reversed: Bool
        private let offset: CGFloat

        init?(path: CGPath, startOffset: String?, authorLength: CGFloat?, em: CGFloat, reversed: Bool) {
            var segments: [Segment] = []
            var current = CGPoint.zero
            var start = CGPoint.zero
            var total: CGFloat = 0
            var subpaths = 0
            var closed = false
            func add(_ point: CGPoint) {
                let length = hypot(point.x - current.x, point.y - current.y)
                if length.isFinite, length > 0 {
                    total += length
                    segments.append(.init(origin: current, end: point, upperBound: total, length: length, subpath: subpaths))
                }
                current = point
            }
            path.flattened(threshold: 0.025).applyWithBlock { raw in
                let element = raw.pointee
                switch element.type {
                case .moveToPoint:
                    start = element.points[0]
                    current = start
                    subpaths += 1
                    closed = false
                case .addLineToPoint: add(element.points[0])
                case .closeSubpath:
                    add(start)
                    closed = true
                default: break
                }
            }
            guard total.isFinite, total > 0 else { return nil }
            let value = startOffset?.trimmingCharacters(in: .whitespacesAndNewlines)
            let offset = if value?.hasSuffix("%") == true {
                (ReaderEPUBFixedPage.length(value, relative: 1) ?? 0) * total
            } else {
                (ReaderEPUBFixedPage.length(value, em: em) ?? 0) * (authorLength.map { total / $0 } ?? 1)
            }
            guard offset.isFinite else { return nil }
            self.segments = segments
            var subpathSegments: [Int: Range<Int>] = [:]
            for (index, segment) in segments.enumerated() {
                subpathSegments[segment.subpath] = (subpathSegments[segment.subpath]?.lowerBound ?? index)..<(index + 1)
            }
            self.subpathSegments = subpathSegments
            self.wraps = subpaths == 1 && closed
            self.reversed = reversed
            self.offset = offset
        }

        var end: CGPoint {
            reversed ? segments[0].origin : segments[segments.count - 1].end
        }

        var length: CGFloat { segments[segments.count - 1].upperBound }

        func position(at advance: CGFloat, anchor: CGFloat) -> (point: CGPoint, angle: CGFloat)? {
            guard let distance = distance(at: advance, anchor: anchor) else { return nil }
            let segment = segments[segmentIndex(at: distance, in: segments.indices)]
            let unit = tangent(segment)
            return (point(at: distance, on: segment, tangent: unit), reversed ? atan2(-unit.y, -unit.x) : atan2(unit.y, unit.x))
        }

        private func distance(at advance: CGFloat, anchor: CGFloat) -> CGFloat? {
            var distance = offset + advance
            guard distance.isFinite else { return nil }
            if wraps {
                guard advance >= -anchor * length, advance <= (1 - anchor) * length else { return nil }
                distance = distance.truncatingRemainder(dividingBy: length)
                if distance < 0 { distance += length }
            } else if distance < 0 || distance > length { return nil }
            return reversed ? length - distance : distance
        }

        private func segmentIndex(at distance: CGFloat, in range: Range<Int>) -> Int {
            var low = range.lowerBound
            var high = range.upperBound - 1
            while low < high {
                let mid = (low + high) / 2
                if distance >= segments[mid].upperBound { low = mid + 1 }
                else { high = mid }
            }
            return low
        }

        private func tangent(_ segment: Segment) -> CGPoint {
            .init(x: (segment.end.x - segment.origin.x) / segment.length,
                  y: (segment.end.y - segment.origin.y) / segment.length)
        }

        private func point(at distance: CGFloat, on segment: Segment, tangent: CGPoint) -> CGPoint {
            let along = distance - segment.upperBound + segment.length
            return CGPoint(x: segment.origin.x + along * tangent.x, y: segment.origin.y + along * tangent.y)
        }

        func subpath(at advance: CGFloat, anchor: CGFloat) -> Range<Int>? {
            guard let distance = distance(at: advance, anchor: anchor) else { return nil }
            let index = segmentIndex(at: distance, in: segments.indices)
            return subpathSegments[segments[index].subpath]
        }

        func frame(at advance: CGFloat, in subpath: Range<Int>) -> (point: CGPoint, normal: CGPoint) {
            var distance = offset + advance
            if wraps {
                distance = distance.truncatingRemainder(dividingBy: length)
                if distance < 0 { distance += length }
            }
            if reversed { distance = length - distance }
            let index = segmentIndex(at: distance, in: subpath)
            let segment = segments[index]
            let unit = tangent(segment)
            // Interpolating the normals at vertices gives both contours the same join.
            func vertexTangent(nextTo neighbor: Int, wrapTo endpoint: Int) -> CGPoint {
                let other: CGPoint
                if subpath.contains(neighbor) { other = tangent(segments[neighbor]) }
                else if wraps { other = tangent(segments[endpoint]) }
                else { return unit }
                let x = other.x + unit.x
                let y = other.y + unit.y
                let magnitude = hypot(x, y)
                return magnitude > 1e-6 ? CGPoint(x: x / magnitude, y: y / magnitude) : unit
            }
            let from = vertexTangent(nextTo: index - 1, wrapTo: subpath.upperBound - 1)
            let to = vertexTangent(nextTo: index + 1, wrapTo: subpath.lowerBound)
            let progress = min(1, max(0, 1 - (segment.upperBound - distance) / segment.length))
            let x = from.x + (to.x - from.x) * progress
            let y = from.y + (to.y - from.y) * progress
            let magnitude = hypot(x, y)
            let direction: CGFloat = reversed ? -1 : 1
            let normal = magnitude > 1e-6 ? CGPoint(x: -y * direction / magnitude, y: x * direction / magnitude)
                : CGPoint(x: -unit.y * direction, y: unit.x * direction)
            return (point(at: distance, on: segment, tangent: unit), normal)
        }
    }

    struct TextWarp {
        fileprivate let path: TextPath
        fileprivate let subpath: Range<Int>
        fileprivate let stripTransform: CGAffineTransform
        fileprivate let pageTransform: CGAffineTransform
        fileprivate let advanceBounds: ClosedRange<CGFloat>

        func transformed(by transform: CGAffineTransform) -> TextWarp {
            TextWarp(path: path, subpath: subpath, stripTransform: stripTransform,
                     pageTransform: pageTransform.concatenating(transform), advanceBounds: advanceBounds)
        }

        private func project(_ point: CGPoint) -> CGPoint {
            let sample = path.frame(at: point.x, in: subpath)
            return CGPoint(x: sample.point.x + sample.normal.x * point.y,
                           y: sample.point.y + sample.normal.y * point.y).applying(pageTransform)
        }

        func outline(_ source: CGPath) -> CGPath {
            let result = CGMutablePath()
            var previous = CGPoint.zero
            var first = CGPoint.zero
            // Flatten before warping and subdivide straight edges when the curve bends them.
            func append(from start: CGPoint, _ mappedStart: CGPoint, to end: CGPoint, _ mappedEnd: CGPoint, depth: Int) {
                let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
                let projected = project(mid)
                let error = hypot(projected.x - (mappedStart.x + mappedEnd.x) / 2, projected.y - (mappedStart.y + mappedEnd.y) / 2)
                if depth < 8, (abs(end.x - start.x) > 6 || error > 0.08) {
                    append(from: start, mappedStart, to: mid, projected, depth: depth + 1)
                    append(from: mid, projected, to: end, mappedEnd, depth: depth + 1)
                } else {
                    result.addLine(to: mappedEnd)
                }
            }
            source.flattened(threshold: 0.04).applyWithBlock { raw in
                switch raw.pointee.type {
                case .moveToPoint:
                    first = raw.pointee.points[0].applying(stripTransform)
                    previous = first
                    result.move(to: project(first))
                case .addLineToPoint:
                    let end = raw.pointee.points[0].applying(stripTransform)
                    append(from: previous, project(previous), to: end, project(end), depth: 0)
                    previous = end
                case .closeSubpath:
                    append(from: previous, project(previous), to: first, project(first), depth: 0)
                    result.closeSubpath()
                    previous = first
                default: break
                }
            }
            return result
        }

        func sourcePoint(at pagePoint: CGPoint) -> CGPoint {
            let point = pagePoint.applying(pageTransform.inverted())
            let lower = advanceBounds.lowerBound
            let upper = advanceBounds.upperBound
            let steps = Int(min(64, max(1, ceil((upper - lower) / 2))))
            let interval = (upper - lower) / CGFloat(steps)
            var best = lower
            var bestError = CGFloat.infinity
            var from = path.frame(at: lower, in: subpath).point
            for index in 0..<steps {
                let start = lower + CGFloat(index) * interval
                let to = path.frame(at: start + interval, in: subpath).point
                let x = to.x - from.x
                let y = to.y - from.y
                let squared = x * x + y * y
                let fraction = squared > 0 ? min(1, max(0, ((point.x - from.x) * x + (point.y - from.y) * y) / squared)) : 0
                let error = hypot(point.x - from.x - fraction * x, point.y - from.y - fraction * y)
                if error < bestError {
                    best = start + fraction * interval
                    bestError = error
                }
                from = to
            }
            let sample = path.frame(at: best, in: subpath)
            let across = (point.x - sample.point.x) * sample.normal.x + (point.y - sample.point.y) * sample.normal.y
            return CGPoint(x: best, y: across).applying(stripTransform.inverted())
        }
    }

    private final class SVGObjectGeometry {
        let includesStroke: Bool
        let fill = CGMutablePath()
        let stroke = CGMutablePath()

        init(includesStroke: Bool) { self.includesStroke = includesStroke }

        func bounds(includingStroke: Bool) -> CGRect {
            let fillBox = fill.boundingBoxOfPath
            let box = includingStroke ? fillBox.union(stroke.boundingBoxOfPath) : fillBox
            return box.isNull ? .zero : box
        }
    }

    private struct Composer {
        private typealias ContextPaint = (String, CGRect, CGFloat, Set<ReaderEPUBReference>) throws -> Vector.Paint.Source?

        private struct UseInstance {
            let root: [Int]
            var ancestors: [ReaderEPUBTypography.SVGAncestor]
            var frame: CGRect?
            var nonScalingStroke: Bool
            var paintScopes: [String: PaintScope]
            let variables: ReaderEPUBCSS.Variables
            var pathData: String? = nil
        }

        private struct PaintScope {
            let value: String
            let composer: Composer
        }

        let textLayout: SVGTextLayout
        var css: ReaderEPUBCSS { textLayout.css }
        var text: NSAttributedString { textLayout.text }
        var source: NSString { textLayout.source }
        var setter: CTFramesetter { textLayout.setter }
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        let size: CGSize
        let gradients: ReaderEPUBSVGGradients
        let patterns: ReaderEPUBSVGPatterns
        let markers: ReaderEPUBSVGMarkers
        let clips: ReaderEPUBSVGClips
        let masks: ReaderEPUBSVGMasks
        let filters: ReaderEPUBSVGFilters
        let staticResource: Bool
        var rootView: ReaderEPUBSVGResources.View? = nil

        private func ownsBox(_ element: ReaderEPUBChapter.Element) -> Bool {
            let style = css.declarations(for: element)
            if ownsFixedBox(element, style: style) || style["display"] == "none" || style["visibility"] == "hidden" { return true }
            return children[element.path, default: []].contains(where: ownsBox)
        }

        private func filterStyle(for element: ReaderEPUBChapter.Element) -> (em: CGFloat, color: CGColor?) {
            var em: CGFloat = 16
            var foreground: CGColor?
            for depth in 0...element.path.count {
                guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { continue }
                let style = css.declarations(for: ancestor)
                if let size = length(style["font-size"] ?? ancestor.attributes["font-size"], relative: em, em: em), size > 0 {
                    em = size
                }
                if let color = ReaderEPUBCSSColor.resolve(style["color"] ?? ancestor.attributes["color"]) {
                    foreground = color
                }
            }
            return (em, foreground)
        }

        struct BoxPaint {
            enum Phase {
                case canvas, background, content, positioned(Int)

                var order: (Int, Int) {
                    switch self {
                    case .canvas: (0, 0)
                    case .positioned(let z) where z < 0: (1, z)
                    case .background: (2, 0)
                    case .content: (3, 0)
                    case .positioned(let z): (4, z)
                    }
                }

                var isPositioned: Bool {
                    if case .positioned = self { return true }
                    return false
                }

                var isCanvas: Bool {
                    if case .canvas = self { return true }
                    return false
                }
            }

            let phase: Phase
            var layers: [Layer]

            static func inPaintOrder(_ groups: [Self]) -> [Layer] {
                groups.enumerated().sorted {
                    let left = $0.element.phase.order
                    let right = $1.element.phase.order
                    return (left.0, left.1, $0.offset) < (right.0, right.1, $1.offset)
                }.flatMap(\.element.layers)
            }
        }

        fileprivate struct BoxBaselines {
            var first: CGFloat?
            var last: CGFloat?

            mutating func append(_ baselines: Self, shiftedBy shift: CGFloat = 0) {
                if first == nil, let baseline = baselines.first { first = baseline + shift }
                if let baseline = baselines.last { last = baseline + shift }
            }
        }

        fileprivate struct GridRepeatAxes {
            var width: Bool
            var height: Bool
        }

        struct BoxLayout {
            let flowSize: CGSize
            let paint: [BoxPaint]
            let boxSize: CGSize
            /// Distances from the box's line-over edge to its source baselines.
            fileprivate var baselines = BoxBaselines()

            var height: CGFloat { flowSize.height }
            var layers: [Layer] { BoxPaint.inPaintOrder(paint) }
        }

        struct FixedBlock {
            let rect: CGRect
            let clip: CGRect
            let path: [Int]
        }

        struct FlexAllocation {
            let width: CGFloat?
            let height: CGFloat?
            let reference: CGSize
            let widthDefinite: Bool
            let heightDefinite: Bool
            fileprivate var gridRepeatAxes: GridRepeatAxes? = nil
        }

        func box(_ element: ReaderEPUBChapter.Element, flow: CGRect, containing: CGRect, clip inheritedClip: CGRect,
                 link inherited: ReaderEPUBChapter.Link?, resources: Resources, parentOpacity: CGFloat = 1,
                 cellBlockSize: CGFloat? = nil, cellInsets: ReaderEPUBTableBorders.Insets = .init(), measureOnly: Bool = false,
                 embeddedRoot: Bool = false, parentMode: ReaderEPUBWritingMode = .horizontal,
                 fixedBlock: FixedBlock? = nil, allocation: FlexAllocation? = nil,
                 reportsInlineBaseline: Bool = false) throws -> BoxLayout {
            try Task.checkCancellation()
            let declarations = css.svgDeclarations(for: element)
            let style = embeddedRoot ? [:] : declarations
            let hidden = element.name != "svg" && style["visibility"] == "hidden"
            guard style["display"] != "none", allocation != nil || !hidden else {
                return BoxLayout(flowSize: .zero, paint: [], boxSize: .zero)
            }
            let transformValue = element.name != "svg" ? ReaderEPUBFixedPage.transformValue(style) : nil
            let svgHost = element.name == "svg"
            let authoredMode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: declarations)) ?? parentMode
            let mode: ReaderEPUBWritingMode = svgHost ? .horizontal : authoredMode
            let vertical = mode != .horizontal
            let verticalSizing = authoredMode != .horizontal
            let inVerticalCell = cellBlockSize != nil && parentMode != .horizontal
            let flexContainer = ["flex", "-webkit-flex", "inline-flex", "-webkit-inline-flex"].contains(style["display"] ?? "")
            let gridContainer = ReaderEPUBGridLayout.Display(style["display"]) != nil
            let fillsPage = element.name == "html" || element.name == "body" || embeddedRoot
            let opacity = svgOpacity(style["opacity"] ?? (svgHost ? element.attributes["opacity"] : nil),
                                     inheriting: parentOpacity) ?? 1
            let appliesCSSFilter = element.name != "svg" && filters.applies(style["filter"])
            let position = style["position"]?.lowercased()
            let fixed = cellBlockSize == nil && position == "fixed"
            let absolute = fixed || (cellBlockSize == nil && position == "absolute")
            let relative = position == "relative"
            let fixedBlock = fixedBlock ?? FixedBlock(rect: containing, clip: inheritedClip, path: element.path)
            let base = fixed ? fixedBlock.rect : absolute ? containing
                : allocation.map { CGRect(origin: flow.origin, size: $0.reference) } ?? flow
            let projectedClip = fixed ? fixedBlock.clip : inheritedClip
            let link = element.link ?? inherited
            let em: CGFloat
            let start = resources.layoutRange(element.range).lowerBound
            if start < text.length,
               let value = text.attribute(.init(kCTFontAttributeName as String), at: start, effectiveRange: nil) {
                em = CTFontGetSize(value as! CTFont)
            } else { em = 16 }
            let margin = edges("margin", style: cellBlockSize == nil && allocation == nil ? style : [:], width: base.width, em: em)
            let table = element.name == "table" && !flexContainer && !gridContainer ? ReaderEPUBTable(element: element, children: children) : nil
            let tableBorders = table.map { table in
                let collapses = inheritedTableProperty("border-collapse", at: element, style: style) == "collapse"
                let spacing = (inheritedTableProperty("border-spacing", at: element, style: style) ?? element.attributes["cellspacing"] ?? "")
                    .split(whereSeparator: \.isWhitespace).map { max(0, length(String($0), em: em) ?? 0) }
                let axes = ReaderEPUBTableAxes(mode: mode, rightToLeft: clips.rightToLeft(element, style: style))
                return ReaderEPUBTableBorders(table: table, children: children, css: css, collapses: collapses, axes: axes,
                    spacing: CGSize(width: spacing.first ?? 0, height: spacing.dropFirst().first ?? spacing.first ?? 0),
                    typography: filterStyle(for:))
            }
            let borders: [ReaderEPUBBoxBorder.Side: ReaderEPUBBoxBorder] = if table == nil && cellBlockSize == nil {
                ReaderEPUBBoxBorder.resolve(style) { filterStyle(for: element) }
            } else { [:] }
            let insets = tableBorders?.tableInsets ?? (cellBlockSize == nil ? ReaderEPUBBoxBorder.insets(for: borders) : cellInsets)
            let padding = edges("padding", style: tableBorders?.collapses == true ? [:] : style, width: base.width, em: em)
            let contentInsets = ReaderEPUBTableBorders.Insets(top: padding.top + insets.top, right: padding.right + insets.right,
                                                             bottom: padding.bottom + insets.bottom, left: padding.left + insets.left)
            func boxLength(_ value: String?, relative: CGFloat) -> CGFloat? {
                guard let value else { return nil }
                return length(value, relative: relative, em: em)
                    ?? ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative, em: em, viewport: size)
            }
            func inset(_ property: String, relative: CGFloat) -> CGFloat? {
                boxLength(css.nonInheritedValue(style[property], for: property, at: element), relative: relative)
            }
            let left = inset("left", relative: base.width)
            let right = inset("right", relative: base.width)
            let top = inset("top", relative: base.height)
            let bottom = inset("bottom", relative: base.height)
            let intrinsic = element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
            let objectFit = css.nonInheritedValue(style["object-fit"], for: "object-fit", at: element)
            let objectPosition = css.nonInheritedValue(style["object-position"], for: "object-position", at: element)
            let positionsObject = objectFit != nil || objectPosition != nil
            let alternative = element.name == "img" && intrinsic == nil
                ? element.attributes["alt"].flatMap(Self.normalizedLabel).map { resources.alternativeText($0, element.range.lowerBound) }
                : nil
            let widthValue = style["width"] ?? style[verticalSizing ? "block-size" : "inline-size"] ?? element.attributes["width"]
            let heightValue = style["height"] ?? style[verticalSizing ? "inline-size" : "block-size"] ?? element.attributes["height"]
            let width = embeddedRoot || (allocation?.widthDefinite == false && widthValue?.contains("%") == true)
                ? nil : boxLength(widthValue, relative: base.width)
            let height = embeddedRoot || (allocation?.heightDefinite == false && heightValue?.contains("%") == true)
                ? nil : boxLength(heightValue, relative: base.height)
            let insetWidth = contentInsets.left + contentInsets.right
            let insetHeight = contentInsets.top + contentInsets.bottom
            let borderBox = style["box-sizing"] == "border-box"
            let maxWidth = max(0, base.width - (left ?? 0) - (right ?? 0) - margin.left - margin.right)
            let maxHeight = max(0, base.height - (top ?? 0) - (bottom ?? 0) - margin.top - margin.bottom)
            let columnSpacing = (tableBorders?.spacing.width ?? 0) * CGFloat((table?.columnCount ?? 0) + 1)
            let inlineInsets = vertical ? insetHeight : insetWidth
            let columns: [CGFloat]?
            if let table, let tableBorders {
                let inlineSize = vertical ? height : width
                let stretch = vertical && absolute && top != nil && bottom != nil ? maxHeight : nil
                let outer = inlineSize.map { $0 + (borderBox ? 0 : inlineInsets) } ?? stretch
                let authored = outer.map { max(0, $0 - columnSpacing - inlineInsets) }
                let available = authored ?? max(0, (vertical ? maxHeight : maxWidth) - inlineInsets - columnSpacing)
                columns = try ReaderEPUBTableLayout.columnEdges(for: table, text: text, css: css, available: available,
                                                             fitColumn: false, fixed: true, vertical: vertical, authoredWidth: authored,
                                                             inlineSpacing: vertical ? tableBorders.spacing.width : 0,
                                                             layoutRange: resources.layoutRange, mediaWidth: {
                    tableMediaExtent(in: $0, vertical: vertical, resources: resources)
                }) { cell in
                    let cellStyle = css.declarations(for: cell.element)
                    let padding = edges("padding", style: cellStyle, width: vertical ? maxWidth : available, em: em)
                    let borders = tableBorders.insets(for: cell)
                    return vertical ? padding.top + padding.bottom + borders.top + borders.bottom
                        : padding.left + padding.right + borders.left + borders.right
                }
            } else { columns = nil }
            let tableInlineSize = columns?.last.map { $0 + columnSpacing + inlineInsets }
            let provisionalWidth = if let allocated = allocation?.width { max(insetWidth, allocated) }
                else if cellBlockSize != nil { flow.width }
                else if let tableInlineSize, !vertical { tableInlineSize }
                else if let width { max(insetWidth, width + (borderBox ? 0 : insetWidth)) }
                else if let intrinsic {
                    height.map { max(0, $0 - (borderBox ? insetHeight : 0)) * intrinsic.width / intrinsic.height }
                        .map { $0 + insetWidth } ?? intrinsic.width + insetWidth
                } else { max(insetWidth, maxWidth) }
            let inferredHeight = intrinsic.map { max(0, provisionalWidth - insetWidth) * $0.height / $0.width }
            let alternativeHeight = alternative.map { value in
                let setter = CTFramesetterCreateWithAttributedString(value)
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                    CGSize(width: max(0, provisionalWidth - insetWidth), height: CGFloat.greatestFiniteMagnitude), nil)
                return ceil(measured.height) + insetHeight
            }
            let allocatedHeight = allocation?.height.map { max(insetHeight, $0) }
            let declaredHeight = height.map { max(insetHeight, $0 + (borderBox ? 0 : insetHeight)) }
            let naturalImageHeight = inferredHeight.map { $0 + insetHeight }
            let positionedHeight: CGFloat? = if absolute, let top, let bottom {
                max(0, base.height - top - bottom - margin.top - margin.bottom)
            } else { nil }
            let requiredHeight: CGFloat? = allocatedHeight ?? (vertical ? tableInlineSize : nil) ?? declaredHeight
                ?? naturalImageHeight ?? positionedHeight ?? alternativeHeight
            let verticalTable = vertical && columns != nil
            let fitsVerticalText = vertical && !verticalTable && !fillsPage && cellBlockSize == nil
                && allocation?.width == nil && width == nil && intrinsic == nil
                && !(absolute && left != nil && right != nil)
            let establishesFixedBlock = transformValue != nil || (appliesCSSFilter && element.name != "html")
            let needsUsedHeight = (establishesFixedBlock && (requiredHeight == nil || table != nil || cellBlockSize != nil))
                || (fixed && bottom != nil && top == nil && requiredHeight == nil)
                || ((flexContainer || gridContainer) && requiredHeight == nil && ["hidden", "clip"].contains(style["overflow"] ?? ""))
                || (gridContainer && (absolute || relative) && requiredHeight == nil)
            let measurement = if !measureOnly, verticalTable || fitsVerticalText || needsUsedHeight {
                try box(element, flow: flow, containing: containing, clip: inheritedClip, link: inherited,
                        resources: resources, parentOpacity: parentOpacity, cellBlockSize: cellBlockSize,
                        cellInsets: cellInsets, measureOnly: true, embeddedRoot: embeddedRoot, parentMode: parentMode,
                        fixedBlock: fixedBlock, allocation: allocation).boxSize
            } else { nil as CGSize? }
            let outerWidth = (verticalTable && allocation?.width == nil) || fitsVerticalText ? (measurement?.width ?? provisionalWidth) : provisionalWidth
            let widthForText = max(0, outerWidth - insetWidth)
            let staticBox = fixed ? flow : base
            let startX = parentMode == .verticalRightToLeft && allocation == nil
                ? staticBox.maxX - margin.right - outerWidth : staticBox.minX + margin.left
            let x = if absolute, let left { base.minX + margin.left + left }
                else if absolute, let right { base.maxX - margin.right - outerWidth - right }
                else { startX + (relative ? left ?? -(right ?? 0) : 0) }
            let usedHeight = measurement?.height ?? requiredHeight
            let transformedHeight = transformValue != nil && !measureOnly ? usedHeight : nil
            let y = if absolute, let top { base.minY + margin.top + top }
                else if absolute, let bottom { base.maxY - margin.bottom - bottom - (usedHeight ?? 0) }
                else { staticBox.minY + margin.top + (relative ? top ?? -(bottom ?? 0) : 0) }
            let availableHeight = if inVerticalCell { flow.height }
                else if verticalTable { requiredHeight ?? maxHeight }
                else if vertical, let cellBlockSize, cellBlockSize > 0 { max(cellBlockSize, requiredHeight ?? 0) }
                else if cellBlockSize != nil || table != nil { max(base.maxY - y, size.height) }
                else if vertical { max(0, requiredHeight ?? (base.maxY - y - margin.bottom)) }
                else { max(0, requiredHeight ?? max(base.maxY - y, size.height)) }
            let frame = CGRect(x: x, y: y, width: outerWidth, height: availableHeight)
            let contentFrame = CGRect(x: x + contentInsets.left, y: y + contentInsets.top, width: widthForText,
                                      height: max(0, availableHeight - insetHeight))
            let transformedBox = transformedHeight.map { CGRect(x: x, y: y, width: outerWidth, height: $0) }
            let transform: CGAffineTransform?
            let clip: CGRect
            if let transformValue, let transformedBox {
                let content = CGRect(x: contentFrame.minX, y: contentFrame.minY, width: widthForText,
                                     height: max(0, transformedBox.height - insetHeight))
                let matrix = htmlTransform(transformValue, style: style, border: transformedBox, content: content,
                                           em: filterStyle(for: element).em, viewport: size)
                let determinant = matrix.map { $0.a * $0.d - $0.b * $0.c } ?? 0
                guard let matrix, determinant.isFinite, determinant != 0 else {
                    let extent = absolute ? .zero : CGSize(width: outerWidth + margin.left + margin.right,
                                                           height: transformedBox.height + margin.top + margin.bottom)
                    return BoxLayout(flowSize: extent, paint: [], boxSize: transformedBox.size)
                }
                transform = matrix
                // Lay out in author coordinates. The embedded layer applies the exact inherited clip after projection.
                clip = projectedClip.isEmpty ? .null : projectedClip.applying(matrix.inverted())
            } else {
                transform = nil
                clip = projectedClip
            }
            let clipsOverflow = style["overflow"] == "hidden" || style["overflow"] == "clip"
            let positioningFrame = if (establishesFixedBlock || flexContainer || gridContainer), let usedHeight {
                CGRect(x: x, y: y, width: outerWidth, height: usedHeight)
            } else { frame }
            let paddingFrame = insets.inset(positioningFrame)
            let drawingClip = clipsOverflow ? clip.intersection(paddingFrame) : clip
            let measureOnly = measureOnly || hidden || (clip.isEmpty && fixedBlock.clip.isEmpty)
            let establishesContainingBlock = absolute || relative || establishesFixedBlock
            let nextContaining = establishesContainingBlock ? paddingFrame : containing
            let nextFixedBlock = establishesFixedBlock ? FixedBlock(rect: paddingFrame, clip: drawingClip, path: element.path) : fixedBlock
            var contents: [BoxPaint] = []
            func appendContent(_ layers: [Layer]) {
                if !layers.isEmpty { contents.append(BoxPaint(phase: .content, layers: layers)) }
            }
            var used = CGSize.zero
            var baselines = BoxBaselines()
            var tableGrid: CGRect?
            let describesArtwork = resources.accessibilityArtworkPaths.contains(element.path)
            if let reference = element.image, let intrinsic {
                let frame = !positionsObject && resources.legacyPageImage == element.path
                    ? fitSVG(intrinsic, into: CGRect(origin: .zero, size: size), attributes: [:]) : contentFrame
                if !positionsObject {
                    var layer = Layer(content: .image(reference, frame), clip: drawingClip, link: link)
                    layer.pointerRegion = .content
                    if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                    appendContent([layer])
                }
                used = frame.size
            } else if let alternative {
                if measureOnly {
                    used = contentFrame.size
                } else if var layer = Self.alternativeLayer(alternative, rect: contentFrame, clip: drawingClip, link: link) {
                    if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                    appendContent([layer])
                    used = contentFrame.size
                }
            } else if element.name == "svg" {
                if !measureOnly {
                    try appendContent(svg(element, in: contentFrame, clip: drawingClip, link: link, resources: resources,
                                          parentOpacity: parentOpacity, compositedByBox: true))
                }
                used = contentFrame.size
            } else if let table, let columns, let tableBorders {
                let block = verticalTable ? width.map { $0 + (borderBox ? 0 : insetWidth) }
                    ?? (absolute && left != nil && right != nil ? maxWidth : 0) : (requiredHeight ?? 0)
                let result = try tableBox(table, borders: tableBorders, columns: columns, frame: contentFrame, insets: contentInsets,
                                          minimumBlock: max(0, block - (verticalTable ? insetWidth : insetHeight)),
                                          containing: nextContaining, fixedBlock: nextFixedBlock, clip: drawingClip,
                                          link: link, resources: resources, opacity: opacity, measureOnly: measureOnly)
                used = result.size
                contents = result.paint
                if verticalTable { tableGrid = result.grid }
            } else if flexContainer {
                var flexFrame = contentFrame
                if fillsPage, requiredHeight == nil { flexFrame.size.height = max(0, paddingFrame.maxY - contentFrame.minY) }
                let result = try flexBox(element, style: style, frame: flexFrame, widthDefinite: !fitsVerticalText,
                                         heightDefinite: requiredHeight != nil || fillsPage || vertical,
                                         containing: nextContaining, fixedBlock: nextFixedBlock, clip: drawingClip,
                                         link: link, resources: resources, mode: mode, em: em, opacity: opacity, measureOnly: measureOnly)
                used = result.flowSize
                contents = result.paint
            } else if gridContainer, let result = try gridBox(element, style: style, frame: contentFrame,
                    widthDefinite: !fitsVerticalText, heightDefinite: requiredHeight != nil || fillsPage || vertical,
                    containing: nextContaining, ownsContaining: establishesContainingBlock, fixedBlock: nextFixedBlock, clip: drawingClip,
                    link: link, resources: resources, mode: mode, em: em, opacity: opacity, measureOnly: measureOnly,
                    reportsInlineBaseline: reportsInlineBaseline, repeatAxes: allocation?.gridRepeatAxes) {
                used = result.flowSize
                contents = result.paint
                baselines.append(result.baselines, shiftedBy: vertical ? contentInsets.right : contentInsets.top)
            } else {
                var offset = element.range.lowerBound
                func remaining() -> CGRect {
                    switch mode {
                    case .horizontal:
                        return CGRect(x: contentFrame.minX, y: contentFrame.minY + used.height,
                                      width: contentFrame.width, height: max(0, contentFrame.height - used.height))
                    case .verticalRightToLeft:
                        return CGRect(x: contentFrame.minX, y: contentFrame.minY,
                                      width: max(0, contentFrame.width - used.width), height: contentFrame.height)
                    case .verticalLeftToRight:
                        return CGRect(x: contentFrame.minX + used.width, y: contentFrame.minY,
                                      width: max(0, contentFrame.width - used.width), height: contentFrame.height)
                    }
                }
                func advance(_ extent: CGSize) {
                    if vertical {
                        used.width += extent.width
                        used.height = max(used.height, extent.height)
                    } else {
                        used.height += extent.height
                        used.width = max(used.width, extent.width)
                    }
                }
                func addText(until limit: Int) {
                    let available = remaining()
                    guard offset < limit, !available.isEmpty else { return }
                    var first = offset
                    while first < limit, source.character(at: first) == 0x0a { first += 1 }
                    guard first < limit else { return }
                    let range = resources.layoutRange(first..<limit)
                    guard !range.isEmpty else { return }
                    let rect: CGRect
                    let extent: CGSize
                    if vertical {
                        let text = ReaderEPUBFixedPage.textFrame(range, in: available, mode: mode, height: size.height, using: setter)
                        let lines = CTFrameGetLines(text) as! [CTLine]
                        guard !lines.isEmpty else { return }
                        var origins = [CGPoint](repeating: .zero, count: lines.count)
                        CTFrameGetLineOrigins(text, CFRange(), &origins)
                        let rects = zip(lines, origins).map { line, origin in
                            let baseline = CGPoint(x: origin.x, y: available.height - origin.y)
                            return ReaderEPUBLayout.makeLine(line, baseline: baseline, mode: mode).bounds
                        }
                        if reportsInlineBaseline {
                            let lineOver = x + outerWidth - available.minX
                            baselines.append(.init(first: origins.first.map { lineOver - $0.x },
                                                   last: origins.last.map { lineOver - $0.x }))
                        }
                        let widthUsed = mode == .verticalRightToLeft ? available.width - (rects.map(\.minX).min() ?? 0)
                            : (rects.map(\.maxX).max() ?? 0)
                        let width = min(available.width, max(1, ceil(widthUsed) + 1))
                        rect = CGRect(x: mode == .verticalRightToLeft ? available.maxX - width : available.minX,
                                      y: available.minY, width: width, height: available.height)
                        extent = CGSize(width: width, height: min(available.height, ceil(rects.map(\.maxY).max() ?? 0)))
                    } else {
                        let rangeCF = CFRange(location: range.lowerBound, length: range.count)
                        let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, rangeCF, nil, available.size, nil)
                        guard measured.height.isFinite, measured.height > 0 else { return }
                        rect = CGRect(origin: available.origin, size: CGSize(width: available.width,
                                                              height: min(available.height, ceil(measured.height) + 1)))
                        extent = inVerticalCell && measureOnly
                            ? CGSize(width: min(rect.width, ceil(measured.width) + 1), height: rect.height) : rect.size
                    }
                    if reportsInlineBaseline, mode == .horizontal {
                        let frame = ReaderEPUBFixedPage.textFrame(range, in: rect, mode: mode, height: size.height, using: setter)
                        let count = CFArrayGetCount(CTFrameGetLines(frame))
                        if count > 0 {
                            var firstOrigin = CGPoint.zero
                            var lastOrigin = CGPoint.zero
                            CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 1), &firstOrigin)
                            CTFrameGetLineOrigins(frame, CFRange(location: count - 1, length: 1), &lastOrigin)
                            let lineOver = rect.maxY - y
                            baselines.append(.init(first: lineOver - firstOrigin.y, last: lineOver - lastOrigin.y))
                        }
                    }
                    if !measureOnly { appendContent([Layer(content: .text(range, rect, mode), clip: drawingClip, link: link)]) }
                    advance(extent)
                }
                var pending: [InlineChild] = []
                func addBlock(_ child: InlineChild) throws {
                    addText(until: child.element.range.lowerBound)
                    offset = max(offset, child.element.range.upperBound)
                    let flow = remaining()
                    let result = try self.box(child.element, flow: flow, containing: nextContaining, clip: drawingClip, link: child.link,
                                         resources: resources, parentOpacity: opacity, measureOnly: measureOnly, parentMode: mode,
                                         fixedBlock: nextFixedBlock, reportsInlineBaseline: reportsInlineBaseline)
                    if !measureOnly { contents += result.paint }
                    let childMode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: child.style)) ?? mode
                    if reportsInlineBaseline, (mode == .horizontal) == (childMode == .horizontal),
                       !["absolute", "fixed"].contains(child.style["position"] ?? ""), result.baselines.first != nil {
                        let edge = edges("margin", style: child.style, width: flow.width, em: filterStyle(for: child.element).em)
                        let childOver = mode == .verticalRightToLeft ? flow.maxX - edge.right
                            : flow.minX + edge.left + result.boxSize.width
                        baselines.append(result.baselines,
                                         shiftedBy: vertical ? x + outerWidth - childOver : flow.minY + edge.top - y)
                    }
                    advance(result.flowSize)
                }
                func flush(until limit: Int) throws {
                    guard !pending.isEmpty else { addText(until: limit); return }
                    let textEnd = max(offset, limit)
                    var first = offset
                    while first < textEnd, source.character(at: first) == 0x0a { first += 1 }
                    var prose = false
                    var cursor = first
                    for child in pending {
                        if cursor < child.element.range.lowerBound,
                           !source.substring(with: NSRange(cursor..<child.element.range.lowerBound)).allSatisfy(\.isWhitespace) {
                            prose = true
                        }
                        cursor = max(cursor, child.element.range.upperBound)
                    }
                    if cursor < textEnd, !source.substring(with: NSRange(cursor..<textEnd)).allSatisfy(\.isWhitespace) {
                        prose = true
                    }
                    if (prose || pending.contains(where: \.explicit)), !remaining().isEmpty {
                        let flow = remaining()
                        let layout = try layoutInline(pending, sourceRange: first..<textEnd, owner: element, in: flow, mode: mode,
                            widthDefinite: !fitsVerticalText, heightDefinite: requiredHeight != nil || vertical,
                            containing: nextContaining, fixedBlock: nextFixedBlock,
                            clip: drawingClip, link: link, resources: resources, opacity: opacity, measureOnly: measureOnly)
                        if !measureOnly { contents += layout.paint }
                        if reportsInlineBaseline {
                            baselines.append(layout.baselines, shiftedBy: vertical ? x + outerWidth - flow.maxX : flow.minY - y)
                        }
                        advance(layout.flowSize)
                    } else {
                        for child in pending { try addBlock(child) }
                        addText(until: limit)
                    }
                    pending.removeAll(keepingCapacity: true)
                }
                for child in flowChildren(of: element, inheritedLink: link, resources: resources) {
                    if child.isAtomic {
                        pending.append(child)
                    } else {
                        if !pending.isEmpty {
                            try flush(until: child.element.range.lowerBound)
                            offset = max(offset, child.element.range.lowerBound)
                        }
                        try addBlock(child)
                    }
                }
                try flush(until: element.range.upperBound)
            }
            let naturalHeight = vertical && cellBlockSize == nil ? availableHeight
                : max(fillsPage ? base.maxY - y - margin.bottom : 0, used.height + insetHeight)
            let boxHeight = if inVerticalCell { flow.height }
                else if cellBlockSize != nil || table != nil { max(requiredHeight ?? 0, cellBlockSize ?? 0, naturalHeight) }
                else { requiredHeight ?? naturalHeight }
            let boxWidth = if allocation?.width != nil { outerWidth }
                else if verticalTable { used.width + insetWidth }
                else if inVerticalCell, cellBlockSize == 0 {
                    max(used.width + insetWidth, width.map { $0 + (borderBox ? 0 : insetWidth) } ?? 0)
                } else if fitsVerticalText && measureOnly { min(outerWidth, max(insetWidth, used.width + insetWidth)) }
                else { outerWidth }
            let boxSize = CGSize(width: boxWidth, height: boxHeight)
            let flowExtent = absolute ? .zero : CGSize(width: margin.left + boxWidth + margin.right,
                                                       height: margin.top + boxHeight + margin.bottom)
            if measureOnly { return BoxLayout(flowSize: flowExtent, paint: [], boxSize: boxSize, baselines: baselines) }
            let rect = CGRect(x: x, y: y, width: outerWidth, height: boxHeight)
            let paddingBox = insets.inset(rect)
            let contentBox = contentInsets.inset(rect)
            let fittedImage = positionsObject && element.image != nil && intrinsic != nil
            if positionsObject, let reference = element.image, let intrinsic {
                let placed = placeImage(resources.intrinsicSize(of: reference, natural: intrinsic), in: contentBox,
                                         fit: objectFit, position: objectPosition, em: em, viewport: resources.pageViewport,
                                         rightToLeft: clips.rightToLeft(element, style: style))
                var layer = Layer(content: .image(reference, placed), clip: drawingClip.intersection(contentBox), link: link)
                layer.pointerRegion = .content
                if resources.recordsAnchor(for: element) { layer.anchorPaths.append(element.path) }
                if describesArtwork { layer.accessibilityArtworkPaths.append(element.path) }
                appendContent([layer])
            }
            let surface = BoxSurface(rect: rect, paddingBox: paddingBox, contentBox: contentBox, paddingFrame: paddingFrame,
                                     tableGrid: tableGrid, isTable: table != nil, isCell: cellBlockSize != nil,
                                     insets: insets, contentInsets: contentInsets,
                                     margin: .init(top: margin.top, right: margin.right, bottom: margin.bottom, left: margin.left),
                                     borders: borders,
                                     clipsOverflow: clipsOverflow)
            let paint = try paintBox(element, style: style, surface: surface, clip: clip, projectedClip: projectedClip,
                                     drawingClip: drawingClip, resources: resources, link: link, opacity: opacity,
                                     em: em, isPositioned: absolute || relative, isAllocated: allocation != nil,
                                     svgHost: svgHost, embeddedRoot: embeddedRoot, fittedImage: fittedImage,
                                     appliesCSSFilter: appliesCSSFilter, transform: transform, fixed: fixed,
                                     fixedPath: fixedBlock.path, contents: &contents)
            return BoxLayout(flowSize: flowExtent, paint: paint, boxSize: boxSize, baselines: baselines)
        }

        private struct BoxSurface {
            let rect: CGRect
            let paddingBox: CGRect
            let contentBox: CGRect
            let paddingFrame: CGRect
            let tableGrid: CGRect?
            let isTable: Bool
            let isCell: Bool
            let insets: ReaderEPUBBoxInsets
            let contentInsets: ReaderEPUBBoxInsets
            let margin: ReaderEPUBBoxInsets
            let borders: [ReaderEPUBBoxBorder.Side: ReaderEPUBBoxBorder]
            let clipsOverflow: Bool
        }

        private func paintBox(_ element: ReaderEPUBChapter.Element, style: [String: String], surface: BoxSurface,
                              clip: CGRect, projectedClip: CGRect, drawingClip: CGRect, resources: Resources,
                              link: ReaderEPUBChapter.Link?, opacity: CGFloat, em: CGFloat, isPositioned: Bool,
                              isAllocated: Bool, svgHost: Bool, embeddedRoot: Bool, fittedImage: Bool,
                              appliesCSSFilter: Bool, transform: CGAffineTransform?, fixed: Bool, fixedPath: [Int],
                              contents: inout [BoxPaint]) throws -> [BoxPaint] {
            let rect = surface.rect
            let paddingBox = surface.paddingBox
            let contentBox = surface.contentBox
            let cornerStyle = !surface.isTable && !surface.isCell ? style : [:]
            let corners = ReaderEPUBBoxCorners(style: cornerStyle, size: rect.size,
                coordinates: .init(pageViewport: size, em: em, rightToLeft: false))
            func geometry(dx: CGFloat = 0, dy: CGFloat = 0) -> ReaderEPUBMaskImage.Geometry {
                .html(border: rect.offsetBy(dx: dx, dy: dy), padding: paddingBox.offsetBy(dx: dx, dy: dy),
                      content: contentBox.offsetBy(dx: dx, dy: dy), corners: corners)
            }
            let box = geometry()
            let backgroundBox = surface.tableGrid.map { grid in
                ReaderEPUBMaskImage.Geometry.html(border: grid, padding: surface.insets.inset(grid),
                    content: surface.contentInsets.inset(grid), corners: corners)
            } ?? box
            let zIndex = isPositioned || isAllocated ? css.nonInheritedValue(style["z-index"], for: "z-index", at: element).flatMap { Int($0) } : nil
            let mix = style["mix-blend-mode"] ?? (svgHost ? element.attributes["mix-blend-mode"] : nil)
            let isolationValue = style["isolation"] ?? (svgHost ? element.attributes["isolation"] : nil)
            let blend = ReaderEPUBCSS.blendMode(css.nonInheritedValue(mix, for: "mix-blend-mode", at: element)) ?? .normal
            let isolation = css.nonInheritedValue(isolationValue, for: "isolation", at: element)
            let svgTransform = style["transform"] ?? element.attributes["transform"]
            let hasTransform = transform != nil || (svgHost && svgTransform != nil && svgTransform != "none")
            let isolates = isolation?.lowercased() == "isolate" || zIndex != nil || hasTransform || fixed
            let hasClippingEffect = ["clip-path", "mask-image"].contains { key in
                style[key].map { !["none", "initial", "unset", "revert", "revert-layer"].contains($0.lowercased()) } ?? false
            }
            let effectsCreateContext = isolates || blend != .normal || opacity < 1 || appliesCSSFilter || hasClippingEffect
            let startsContext = element.path.isEmpty || embeddedRoot || svgHost || effectsCreateContext
            var decoration: [Layer] = []
            if style["background-image"] != nil || style["background-color"] != nil {
                let backgrounds = css.backgrounds(for: element)
                let metrics = filterStyle(for: element)
                let currentColor = metrics.color ?? CGColor(gray: 0, alpha: 1)
                let fill = ReaderEPUBCSSColor.isCurrent(style["background-color"])
                    ? currentColor : ReaderEPUBCSSColor.resolve(style["background-color"])
                if let fill, fill.alpha > 0 {
                    let bounds = backgroundBox.rect(for: backgrounds.colorClip)
                    let positionedLink = style["position"]?.lowercased() == "absolute" && element.link != nil
                    let colorLink = backgrounds.layers.isEmpty && (contents.isEmpty || positionedLink) ? link : nil
                    var layer = Layer(content: .fill(fill, bounds), clip: clip, link: colorLink)
                    layer.pointerRegion = .paths(fill: CGPath(rect: bounds, transform: nil), rule: .winding)
                    decoration = [layer]
                    if corners.isRounded { Layer.clip(&decoration, to: backgroundBox.path(for: backgrounds.colorClip)) }
                }
                let rightToLeft = clips.rightToLeft(element, style: style)
                let pagePositioningArea: CGRect? = backgrounds.layers.contains(where: \.fixedToPage)
                    && usesPageBackgroundPositioning(element) ? CGRect(origin: .zero, size: size) : nil
                for background in backgrounds.layers.reversed() {
                    let intrinsic: ReaderEPUBImageIntrinsicSize?
                    if let reference = background.source.reference {
                        guard let image = resources.imageSize(reference), image.width > 0, image.height > 0 else { continue }
                        intrinsic = resources.svgIntrinsicSize(reference)
                            ?? .init(width: image.width, height: image.height, ratio: image.width / image.height)
                    } else { intrinsic = nil }
                    guard let tiles = background.placement.tiles(intrinsic: intrinsic, geometry: backgroundBox, transform: .identity,
                        visible: clip, em: metrics.em, viewport: size, rightToLeft: rightToLeft,
                        positioningArea: background.fixedToPage ? pagePositioningArea : nil) else { continue }
                    let paint = ReaderEPUBCSSBackground.Paint(source: background.source, tiles: tiles,
                                                              em: metrics.em, currentColor: currentColor)
                    var layer = Layer(content: .background(paint), clip: clip, link: link)
                    layer.pointerRegion = .content
                    var layers = [layer]
                    if corners.isRounded { Layer.clip(&layers, to: backgroundBox.path(for: background.placement.clip)) }
                    Layer.composite(1, blendMode: background.blendMode, layers: &layers, in: layers.indices)
                    decoration += layers
                }
                if backgrounds.layers.contains(where: { $0.blendMode != .normal }) {
                    Layer.composite(1, isolate: true, layers: &decoration, in: decoration.indices)
                }
            }
            let canvas: [BoxPaint]
            if !startsContext, paintsBackgroundOnCanvas(element), !decoration.isEmpty {
                canvas = [BoxPaint(phase: .canvas, layers: decoration)]
                decoration.removeAll()
            } else {
                canvas = []
            }
            let overflowPath: CGPath?
            if corners.isRounded, ["img", "svg"].contains(element.name) {
                overflowPath = box.path(for: .content)
            } else if surface.clipsOverflow, corners.isRounded || paddingBox != surface.paddingFrame {
                overflowPath = box.path(for: .padding)
            } else {
                overflowPath = nil
            }
            if let overflowPath {
                for index in contents.indices {
                    Layer.clipOverflow(&contents[index].layers, to: overflowPath, ancestor: element.path)
                }
            }
            if let shadowValue = style["box-shadow"], shadowValue.lowercased() != "none" {
                let metrics = filterStyle(for: element)
                let shadows = ReaderEPUBBoxShadow.resolve(shadowValue, border: rect, insets: surface.insets, corners: corners,
                                                         em: metrics.em, viewport: size, currentColor: metrics.color)
                let collapsedCell = surface.isCell && inheritedTableProperty("border-collapse", at: element, style: style) == "collapse"
                    && ["td", "th"].contains(element.name)
                var outside: [Layer] = []
                for shadow in shadows where shadow.inset || !collapsedCell {
                    let layer = Layer(content: .boxShadow(shadow), clip: clip, link: nil)
                    if shadow.inset { decoration.append(layer) }
                    else { outside.append(layer) }
                }
                decoration = outside + decoration
            }
            for (path, color) in ReaderEPUBBoxBorder.paints(for: surface.borders, in: rect, corners: corners) where !path.isEmpty {
                let fill = Vector.Paint(path: path, source: .color(color))
                var layer = Layer(content: .vector(Vector(fill: fill, stroke: nil, fillRule: .winding, order: [.fill])),
                                  clip: clip, link: nil)
                layer.pointerRegion = .content
                decoration.append(layer)
            }
            func recordAnchor(in layers: inout [Layer]) {
                guard !fittedImage, !svgHost, element.range.isEmpty || element.name == "img",
                      resources.recordsAnchor(for: element) else { return }
                for index in layers.indices { layers[index].anchorPaths.append(element.path) }
            }
            if !startsContext {
                var paint = canvas
                if isPositioned {
                    // A positioned auto box groups its normal artwork, while positioned descendants still join the enclosing context.
                    let own = decoration + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isPositioned })
                    if !own.isEmpty { paint.append(BoxPaint(phase: .positioned(0), layers: own)) }
                    paint += contents.filter { $0.phase.isPositioned }
                } else if isAllocated {
                    let own = decoration + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isPositioned })
                    if !own.isEmpty { paint.append(BoxPaint(phase: .content, layers: own)) }
                    paint += contents.filter { $0.phase.isPositioned }
                } else {
                    if !decoration.isEmpty { paint.append(BoxPaint(phase: .background, layers: decoration)) }
                    paint += contents
                }
                for index in paint.indices { recordAnchor(in: &paint[index].layers) }
                return paint
            }
            var layers = contents.filter { $0.phase.isCanvas }.flatMap(\.layers) + decoration
                + BoxPaint.inPaintOrder(contents.filter { !$0.phase.isCanvas })
            if svgHost {
                Layer.composite(opacity, blendMode: blend, isolate: isolates, layers: &layers, in: layers.indices)
            } else {
                var maskStyle = style
                if style["mask-image"]?.localizedCaseInsensitiveContains("currentcolor") == true,
                   ReaderEPUBCSSColor.resolve(style["color"]) == nil {
                    for depth in (0..<element.path.count).reversed() {
                        guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))),
                              let color = css.declarations(for: ancestor)["color"],
                              ReaderEPUBCSSColor.resolve(color) != nil else { continue }
                        maskStyle["color"] = color
                        break
                    }
                }
                let mask = try svgMask(maskStyle, bounds: rect, geometry: box,
                                       viewport: size, transform: .identity, clip: drawingClip, em: em,
                                       resources: resources, chain: [])
                let filter: ReaderEPUBSVGFilters.Plan?
                if appliesCSSFilter {
                    let localInk = layers.reduce(CGRect.null) { $0.union($1.filterInkBounds) }
                        .offsetBy(dx: -rect.minX, dy: -rect.minY)
                    let filterStyle = filterStyle(for: element)
                    filter = try filters.plan(for: style["filter"], bounds: CGRect(origin: .zero, size: rect.size),
                                          ink: localInk, viewport: rect.size,
                                          transform: CGAffineTransform(translationX: rect.minX, y: rect.minY),
                                          clip: clip, em: filterStyle.em, color: filterStyle.color) { image, frame, viewport, map in
                        try filterArtwork(image, in: frame, viewport: viewport, transform: map,
                                          owner: element, resources: resources, chain: [])
                    }
                } else { filter = nil }
                let pathClip: CGPath?
                if let source = style["clip-path"], source != "none" {
                    let border = CGRect(origin: .zero, size: rect.size)
                    let localBox = geometry(dx: -rect.minX, dy: -rect.minY)
                    let margin = surface.margin
                    let marginBox = CGRect(x: -margin.left, y: -margin.top, width: max(0, rect.width + margin.left + margin.right),
                                           height: max(0, rect.height + margin.top + margin.bottom))
                    pathClip = try clipPath(for: source, bounds: border, viewport: rect.size,
                                           transform: CGAffineTransform(translationX: rect.minX, y: rect.minY),
                                           geometry: localBox, margin: marginBox, em: filterStyle(for: element).em,
                                           rightToLeft: clips.rightToLeft(element, style: style), resources: resources)
                    if let pathClip {
                        for index in layers.indices { layers[index].intersectClip(pathClip) }
                    }
                } else { pathClip = nil }
                Layer.composite(opacity, clip: pathClip, mask: mask, filter: filter, blendMode: blend,
                                isolate: isolates || pathClip != nil, layers: &layers, in: layers.indices)
            }
            recordAnchor(in: &layers)
            if let transform, !layers.isEmpty {
                let ink = layers.reduce(CGRect.null) { $0.union($1.paintBounds) }
                let embedded = Embedded(transform: transform, bounds: ink, selectable: true, layers: layers)
                layers = [Layer(content: .embedded(embedded), clip: projectedClip, link: nil)]
            }
            if fixed {
                for index in layers.indices { layers[index].fixedContainingPath = fixedPath }
            }
            let phase: BoxPaint.Phase = isPositioned || effectsCreateContext ? .positioned(zIndex ?? 0) : .content
            return layers.isEmpty ? [] : [BoxPaint(phase: phase, layers: layers)]
        }

        private struct InlineChild {
            let element: ReaderEPUBChapter.Element
            let link: ReaderEPUBChapter.Link?
            let style: [String: String]
            let isAtomic: Bool
            let explicit: Bool
        }

        private struct InlineBox {
            let child: InlineChild
            let bounds: CGSize
            let allocation: FlexAllocation
            let margins: ReaderEPUBBoxInsets
            let baseline: CGFloat
            let alignment: String
            let offset: Int
            let trimmedLeadingSpace: Int?

            func crossExtent(in mode: ReaderEPUBWritingMode) -> CGFloat {
                mode == .horizontal ? margins.top + bounds.height + margins.bottom : margins.left + bounds.width + margins.right
            }
        }

        private func flowChildren(of owner: ReaderEPUBChapter.Element, inheritedLink: ReaderEPUBChapter.Link?, resources: Resources) -> [InlineChild] {
            var result: [InlineChild] = []
            func append(_ element: ReaderEPUBChapter.Element, link inherited: ReaderEPUBChapter.Link?) {
                guard ownsBox(element) else { return }
                let style = css.svgDeclarations(for: element)
                if style["display"] == "none", element.range.isEmpty { return }
                let link = element.link ?? inherited
                let display = style["display"] ?? ""
                let inlineGrid = ReaderEPUBGridLayout.Display(display) == .inline
                let explicit = inlineGrid || ["inline-block", "inline-flex", "-webkit-inline-flex", "inline-table", "inline"].contains(display)
                let replaced = element.name == "img" || element.name == "svg" || element.image != nil
                let atomic = !element.isFormula && (inlineGrid || ["inline-block", "inline-flex", "-webkit-inline-flex", "inline-table"].contains(display)
                    || (replaced && (display.isEmpty || display == "inline")))
                if atomic, style["display"] != "none", style["visibility"] != "hidden",
                   !["absolute", "fixed"].contains(style["position"] ?? ""), resources.legacyPageImage != element.path {
                    result.append(.init(element: element, link: link, style: style, isAtomic: true, explicit: explicit))
                } else if !ownsFixedBox(element, style: style),
                          style["display"] != "none", style["visibility"] != "hidden" {
                    for child in children[element.path, default: []] { append(child, link: link) }
                } else {
                    result.append(.init(element: element, link: link, style: style, isAtomic: false, explicit: false))
                }
            }
            for child in children[owner.path, default: []] { append(child, link: inheritedLink) }
            return result
        }

        private func inlineResources(_ resources: Resources, trimming offset: Int?) -> Resources {
            guard let offset else { return resources }
            var local = resources
            local.layoutRange = { range in
                resources.layoutRange(range.lowerBound == offset && !range.isEmpty
                    ? (offset + 1)..<range.upperBound : range)
            }
            return local
        }

        private func layoutInline(_ children: [InlineChild], sourceRange: Range<Int>, owner: ReaderEPUBChapter.Element,
                                  in available: CGRect, mode: ReaderEPUBWritingMode, widthDefinite: Bool, heightDefinite: Bool,
                                  containing: CGRect,
                                  fixedBlock: FixedBlock, clip: CGRect, link: ReaderEPUBChapter.Link?,
                                  resources: Resources, opacity: CGFloat, measureOnly: Bool) throws -> BoxLayout {
            let projected = NSMutableAttributedString()
            var spans: [ReaderEPUBLayout.InlineProjection.Span] = []
            var boxes: [InlineBox] = []
            var start = sourceRange.lowerBound
            var previousBox: [Int]?
            let chapterText = textLayout.chapter.text
            let ownerMetrics = filterStyle(for: owner)
            let ownerRange = resources.layoutRange(sourceRange)
            let ownerFont = ownerRange.lowerBound < text.length
                ? text.attribute(.init(kCTFontAttributeName as String), at: ownerRange.lowerBound, effectiveRange: nil) : nil
            let font = ownerFont.map { $0 as! CTFont } ?? CTFontCreateWithName("Times New Roman" as CFString, ownerMetrics.em, nil)
            let vertical = mode != .horizontal
            // In both vertical progressions line-over is physically right. Use the central
            // baseline of the vertical em box for alignment and synthesized object baselines.
            let ascent = vertical ? CTFontGetSize(font) / 2 : CTFontGetAscent(font)
            let descent = vertical ? CTFontGetSize(font) / 2 : CTFontGetDescent(font)
            let xMiddle = vertical ? 0 : CTFontGetXHeight(font) / 2
            func appendText(_ source: Range<Int>) {
                guard !source.isEmpty else { return }
                let range = resources.layoutRange(source)
                guard !range.isEmpty else { return }
                let local = projected.length
                projected.append(text.attributedSubstring(from: NSRange(range)))
                spans.append(.init(local: local..<projected.length, original: range))
            }

            func appendSpace(at offset: Int, retaining allowed: Range<Int>) {
                // Keep the original offset when its space already belonged to the gap. A space
                // recovered from a collapsed or discarded source run does not consume another offset.
                guard projected.length > 0, projected.mutableString.character(at: projected.length - 1) != 0x0a else { return }
                if allowed.contains(offset), chapterText.collapsedSpaces.contains(offset) {
                    appendText(offset..<offset + 1)
                } else {
                    let index = resources.layoutRange(offset..<min(chapterText.length, offset + 1)).lowerBound
                    var attributes = text.length > 0 ? text.attributes(at: min(index, text.length - 1), effectiveRange: nil) : [:]
                    attributes.removeValue(forKey: .init(kCTRunDelegateAttributeName as String))
                    projected.append(NSAttributedString(string: " ", attributes: attributes))
                }
            }

            func appendGap(to limit: Int, before next: [Int]?) {
                guard start <= limit else { return }
                func exteriorSpace(in offsets: ClosedRange<Int>) -> Int? {
                    chapterText.whitespace(at: offsets, afterBox: previousBox, beforeBox: next)
                }
                var lower = start
                var upper = limit
                if previousBox != nil, lower < upper, chapterText.paragraphSeparators.contains(lower) { lower += 1 }
                if next != nil, lower < upper, chapterText.paragraphSeparators.contains(upper - 1) { upper -= 1 }
                let leading = lower
                let trailing = upper
                if previousBox != nil, lower < upper, chapterText.collapsedSpaces.contains(lower) { lower += 1 }
                if next != nil, lower < upper, chapterText.collapsedSpaces.contains(upper - 1) { upper -= 1 }
                if lower == upper {
                    if next != nil, let offset = exteriorSpace(in: start...limit) {
                        appendSpace(at: offset, retaining: start..<limit)
                    }
                    return
                }
                if previousBox != nil, let offset = exteriorSpace(in: start...leading) {
                    appendSpace(at: offset, retaining: start..<lower)
                }
                appendText(lower..<upper)
                if next != nil, let offset = exteriorSpace(in: max(upper, trailing - 1)...limit) {
                    appendSpace(at: offset, retaining: upper..<limit)
                }
            }

            func authoredLength(_ value: String?, relative: CGFloat, em: CGFloat, definite: Bool = true) -> CGFloat? {
                guard let value, definite || !value.contains("%") else { return nil }
                return length(value, relative: relative, em: em)
                    ?? ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative, em: em, viewport: size)
            }

            func automaticInlineSize(of child: InlineChild, em: CGFloat, mode: ReaderEPUBWritingMode,
                                     resources: Resources) -> CGFloat {
                let vertical = mode != .horizontal
                let availableInline = vertical ? available.height : available.width
                let style = child.style
                let range = resources.layoutRange(child.element.range)
                var preferred: CGFloat = 0
                if !range.isEmpty, vertical {
                    let bounds = CGRect(origin: .zero, size: CGSize(width: max(available.width, em * 2), height: 32_768))
                    let frame = ReaderEPUBFixedPage.textFrame(range, in: bounds, mode: mode, height: bounds.height, using: setter)
                    preferred = (CTFrameGetLines(frame) as! [CTLine]).map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) }.max() ?? 0
                } else if !range.isEmpty {
                    let extent = CTFramesetterSuggestFrameSizeWithConstraints(setter,
                        CFRange(location: range.lowerBound, length: range.count), nil, CGSize(width: 32_768, height: 32_768), nil)
                    preferred = ceil(extent.width) + 1
                }
                if preferred == 0, child.element.name == "img", let alt = child.element.attributes["alt"],
                   let value = Self.normalizedLabel(alt) {
                    let line = CTLineCreateWithAttributedString(resources.alternativeText(value, child.element.range.lowerBound))
                    preferred = vertical ? em : ceil(CTLineGetTypographicBounds(line, nil, nil, nil)) + 1
                }
                let itemSizes = self.children[child.element.path, default: []].compactMap { item -> CGFloat? in
                    let own = css.svgDeclarations(for: item)
                    guard own["display"] != "none", !["absolute", "fixed"].contains(own["position"] ?? "") else { return nil }
                    let name = vertical ? "height" : "width"
                    if let authored = authoredLength(own[name] ?? own["inline-size"] ?? item.attributes[name],
                                                     relative: availableInline, em: em) { return authored }
                    return item.image.flatMap(resources.imageSize).map { vertical ? $0.height : $0.width }
                }
                if ["inline-flex", "-webkit-inline-flex"].contains(style["display"] ?? ""),
                   !["column", "column-reverse"].contains(style["flex-direction"] ?? "") {
                    let gap = authoredLength(style["column-gap"], relative: availableInline, em: em) ?? 0
                    preferred = max(preferred, itemSizes.reduce(0, +) + CGFloat(max(0, itemSizes.count - 1)) * gap)
                } else { preferred = max(preferred, itemSizes.max() ?? 0) }
                let padding = edges("padding", style: style, width: available.width, em: em)
                let border = ReaderEPUBBoxBorder.insets(for: ReaderEPUBBoxBorder.resolve(style) { filterStyle(for: child.element) })
                let insets = vertical ? padding.top + padding.bottom + border.top + border.bottom
                    : padding.left + padding.right + border.left + border.right
                return min(availableInline, preferred + insets)
            }

            let paragraphBox = CGRect(origin: .zero, size: available.size)
            for child in children {
                try Task.checkCancellation()
                let element = child.element
                appendGap(to: element.range.lowerBound, before: element.path)
                start = max(start, element.range.upperBound)
                previousBox = element.path
                let trimmedLeadingSpace = !element.range.isEmpty && chapterText.collapsedSpaces.contains(element.range.lowerBound)
                    ? element.range.lowerBound : nil
                let boxResources = inlineResources(resources, trimming: trimmedLeadingSpace)
                let style = child.style
                let metrics = filterStyle(for: element)
                let edge = edges("margin", style: style, width: available.width, em: metrics.em)
                let margins = ReaderEPUBBoxInsets(top: edge.top, right: edge.right, bottom: edge.bottom, left: edge.left)
                let childMode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: style)) ?? mode
                let childVertical = childMode != .horizontal
                let inlineProperty = childVertical ? "height" : "width"
                let specifiedInline = style[inlineProperty] ?? style["inline-size"] ?? element.attributes[inlineProperty]
                let intrinsic = element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
                let specified = authoredLength(specifiedInline, relative: childVertical ? available.height : available.width,
                                               em: metrics.em, definite: childVertical ? heightDefinite : widthDefinite)
                let isGrid = ReaderEPUBGridLayout.Display(style["display"]) == .inline
                let gridSizing: InlineGridSizing?
                if isGrid, intrinsic == nil {
                    gridSizing = try measureInlineGrid(child, mode: childMode, available: available.size, margins: margins,
                        preferred: specified, definite: .init(width: widthDefinite, height: heightDefinite),
                        resources: boxResources, em: metrics.em)
                } else { gridSizing = nil }
                let fallback = gridSizing?.borderInline ?? (specified == nil && intrinsic == nil
                    ? automaticInlineSize(of: child, em: metrics.em, mode: childMode, resources: boxResources) : nil)
                let sizing = FlexAllocation(width: childVertical ? nil : fallback, height: childVertical ? fallback : nil,
                                            reference: available.size, widthDefinite: widthDefinite, heightDefinite: heightDefinite,
                                            gridRepeatAxes: gridSizing?.repeatAxes)
                let measured = try box(element, flow: paragraphBox, containing: containing, clip: clip, link: child.link,
                                       resources: boxResources, parentOpacity: opacity, measureOnly: true, parentMode: mode,
                                       fixedBlock: fixedBlock, allocation: sizing, reportsInlineBaseline: true)
                let bounds = measured.boxSize
                let allocation = FlexAllocation(width: bounds.width, height: bounds.height, reference: available.size,
                                                 widthDefinite: widthDefinite, heightDefinite: heightDefinite,
                                                 gridRepeatAxes: gridSizing?.repeatAxes)
                let alignment = css.nonInheritedValue(style["vertical-align"], for: "vertical-align", at: element) ?? "baseline"
                let across = vertical ? margins.left + bounds.width + margins.right : margins.top + bounds.height + margins.bottom
                let crossExtent = max(0, across)
                let baselineSource = isGrid
                    ? (style["baseline-source"] == "last" ? measured.baselines.last : measured.baselines.first)
                    : measured.baselines.last
                let defaultBaseline = if let value = baselineSource, intrinsic == nil, vertical == childVertical,
                    isGrid || [nil, "visible"].contains(style["overflow"]) { value + (vertical ? margins.right : margins.top) }
                    else { vertical ? crossExtent / 2 : crossExtent }
                let baseline: CGFloat
                switch alignment {
                case "top", "text-top": baseline = ascent
                case "bottom", "text-bottom": baseline = crossExtent - descent
                case "middle": baseline = crossExtent / 2 + xMiddle
                case "sub": baseline = defaultBaseline - CTFontGetSize(font) * 0.2
                case "super": baseline = defaultBaseline + CTFontGetSize(font) * 0.33
                default:
                    let localStyle = text.length > 0 ? text.attributes(at: min(text.length - 1, resources.layoutRange(element.range).lowerBound),
                                                                       effectiveRange: nil) : [:]
                    let paragraph = localStyle[NSAttributedString.Key(kCTParagraphStyleAttributeName as String)]
                    var lineHeight: CGFloat = 0
                    if let paragraph, CFGetTypeID(paragraph as CFTypeRef) == CTParagraphStyleGetTypeID() {
                        CTParagraphStyleGetValueForSpecifier(paragraph as! CTParagraphStyle, .minimumLineHeight,
                                                             MemoryLayout<CGFloat>.size, &lineHeight)
                    }
                    if lineHeight <= 0 { lineHeight = ascent + descent }
                    baseline = defaultBaseline + (authoredLength(alignment, relative: lineHeight, em: metrics.em) ?? 0)
                }
                let offset = projected.length
                let along = vertical ? margins.top + bounds.height + margins.bottom : margins.left + bounds.width + margins.right
                let marker = AttachmentMetrics.delegate(ascent: max(0, baseline), descent: max(0, crossExtent - baseline),
                                                       advance: max(0, along))
                guard let marker else { continue }
                var attrs = ownerRange.lowerBound < text.length ? text.attributes(at: ownerRange.lowerBound, effectiveRange: nil) : [:]
                attrs[.init(kCTFontAttributeName as String)] = font
                // Use sideways glyph metrics for the invisible object marker. This makes its run
                // position the reserved advance origin even in a native vertical Core Text frame.
                attrs[.init(kCTVerticalFormsAttributeName as String)] = false
                attrs[.init(kCTForegroundColorAttributeName as String)] = CGColor(gray: 0, alpha: 0)
                attrs[.init(kCTRunDelegateAttributeName as String)] = marker
                attrs.removeValue(forKey: ReaderEPUBTypography.verticalDescenderLift)
                projected.append(NSAttributedString(string: "\u{fffc}", attributes: attrs))
                boxes.append(.init(child: child, bounds: bounds, allocation: allocation, margins: margins,
                                   baseline: baseline, alignment: alignment, offset: offset, trimmedLeadingSpace: trimmedLeadingSpace))
            }
            appendGap(to: sourceRange.upperBound, before: nil)
            guard projected.length > 0 else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
            let projectedSetter = CTFramesetterCreateWithAttributedString(projected)
            let frameRect: CGRect
            if vertical {
                frameRect = available
            } else {
                let estimated = CTFramesetterSuggestFrameSizeWithConstraints(projectedSetter, CFRange(), nil, available.size, nil)
                frameRect = CGRect(origin: available.origin, size: CGSize(width: available.width,
                    height: min(available.height, max(0, ceil(estimated.height) + 1))))
            }
            guard !frameRect.isEmpty else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
            let frame = ReaderEPUBFixedPage.textFrame(0..<projected.length, in: frameRect, mode: mode,
                                                   height: size.height, using: projectedSetter)
            let rawLines = ReaderEPUBLayout.framedColumn(frame, in: frameRect, mode: mode).lines
            guard !rawLines.isEmpty else { return .init(flowSize: .zero, paint: [], boxSize: .zero) }
            let textRect: CGRect
            let extent: CGSize
            if vertical {
                let occupied = mode == .verticalRightToLeft
                    ? available.maxX - (rawLines.map(\.bounds.minX).min() ?? available.maxX)
                    : (rawLines.map(\.bounds.maxX).max() ?? available.minX) - available.minX
                let width = min(available.width, max(1, ceil(occupied) + 1))
                let x = mode == .verticalRightToLeft ? available.maxX - width : available.minX
                textRect = CGRect(x: x, y: available.minY, width: width, height: available.height)
                let height = (rawLines.map(\.bounds.maxY).max() ?? available.minY) - available.minY
                extent = CGSize(width: width, height: min(available.height, ceil(height)))
            } else {
                textRect = frameRect
                extent = frameRect.size
            }
            func baseline(of line: ReaderEPUBLayout.Line) -> CGFloat {
                vertical ? available.maxX - line.baseline.x : line.baseline.y - textRect.minY
            }
            let baselines = BoxBaselines(first: rawLines.first.map(baseline), last: rawLines.last.map(baseline))
            guard !measureOnly else { return .init(flowSize: extent, paint: [], boxSize: extent, baselines: baselines) }
            let lines = ReaderEPUBLayout.inlineLines(rawLines, projection: .init(spans: spans))
            var paint: [BoxPaint] = [.init(phase: .content, layers: [.init(content: .inlineText(lines, textRect), clip: clip, link: link)])]
            let byOffset = Dictionary(uniqueKeysWithValues: boxes.map { ($0.offset, $0) })
            for placement in ReaderEPUBLayout.inlineObjects(rawLines, offsets: Set(byOffset.keys)) {
                guard let item = byOffset[placement.offset] else { continue }
                let crossExtent = item.crossExtent(in: mode)
                let origin: CGPoint
                if vertical {
                    let x = switch item.alignment {
                    case "top": placement.lineBox.maxX - crossExtent
                    case "bottom": placement.lineBox.minX
                    default: placement.baseline.x + item.baseline - crossExtent
                    }
                    origin = CGPoint(x: x + item.margins.left, y: placement.baseline.y + item.margins.top)
                } else {
                    let y = switch item.alignment {
                    case "top": placement.lineBox.minY
                    case "bottom": placement.lineBox.maxY - crossExtent
                    default: placement.baseline.y - item.baseline
                    }
                    origin = CGPoint(x: placement.baseline.x + item.margins.left, y: y + item.margins.top)
                }
                let layout = try box(item.child.element, flow: CGRect(origin: origin, size: item.bounds), containing: containing,
                                     clip: clip, link: item.child.link, resources: inlineResources(resources, trimming: item.trimmedLeadingSpace),
                                     parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock, allocation: item.allocation)
                paint += layout.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent, baselines: baselines)
        }

        private struct FlowItem {
            let element: ReaderEPUBChapter.Element?
            let range: Range<Int>
            let style: [String: String]
            let order: Int
        }

        private func flowItems(of owner: ReaderEPUBChapter.Element, properties: Set<String>)
            -> (items: [FlowItem], positioned: [ReaderEPUBChapter.Element]) {
            var parts: [FlowItem] = []
            var positioned: [ReaderEPUBChapter.Element] = []
            var next = owner.range.lowerBound
            func anonymous(until end: Int) {
                guard next < end else { return }
                let whitespace: Set<unichar> = [0x09, 0x0a, 0x0c, 0x0d, 0x20]
                var start = next
                var limit = end
                while start < limit, whitespace.contains(source.character(at: start)) { start += 1 }
                while start < limit, whitespace.contains(source.character(at: limit - 1)) { limit -= 1 }
                if start < limit { parts.append(.init(element: nil, range: start..<limit, style: [:], order: 0)) }
            }
            for child in children[owner.path, default: []] {
                anonymous(until: child.range.lowerBound)
                next = max(next, child.range.upperBound)
                var childStyle = css.svgDeclarations(for: child)
                guard childStyle["display"] != "none" else { continue }
                if ["absolute", "fixed"].contains(childStyle["position"] ?? "") {
                    positioned.append(child)
                } else {
                    for key in properties where childStyle[key]?.lowercased() == "inherit" {
                        childStyle[key] = css.nonInheritedValue(childStyle[key], for: key, at: child)
                    }
                    parts.append(.init(element: child, range: child.range, style: childStyle, order: childStyle["order"].flatMap(Int.init) ?? 0))
                }
            }
            anonymous(until: owner.range.upperBound)
            parts = parts.enumerated().sorted { ($0.element.order, $0.offset) < ($1.element.order, $1.offset) }.map(\.element)

            return (parts, positioned)
        }

        private func flexBox(_ owner: ReaderEPUBChapter.Element, style: [String: String], frame: CGRect,
                             widthDefinite: Bool, heightDefinite: Bool, containing: CGRect, fixedBlock: FixedBlock,
                             clip: CGRect, link: ReaderEPUBChapter.Link?, resources: Resources,
                             mode: ReaderEPUBWritingMode, em: CGFloat, opacity: CGFloat, measureOnly: Bool) throws -> BoxLayout {
            typealias Flex = ReaderEPUBFlexLayout
            let axes = Flex.Axes(mode: mode, rightToLeft: clips.rightToLeft(owner, style: style), style: style)
            let contentSize = axes.transpose(frame.size)
            let main = (axes.mainIsHorizontal ? widthDefinite : heightDefinite) ? contentSize.width : nil
            let cross = (axes.mainIsHorizontal ? heightDefinite : widthDefinite) ? contentSize.height : nil
            let inline = axes.row ? main : cross
            let block = axes.row ? cross : main
            func lengthValue(_ value: String?, relative: CGFloat?, font: CGFloat = 16) -> CGFloat? {
                guard let value, relative != nil || !value.contains("%") else { return nil }
                let resolved = length(value, relative: relative ?? 0, em: font)
                    ?? ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: relative ?? 0, em: font, viewport: size)
                return resolved.map { min(32_768, max(-32_768, $0)) }
            }
            let columnGap = max(0, lengthValue(style["column-gap"], relative: inline, font: em) ?? 0)
            let rowGap = max(0, lengthValue(style["row-gap"], relative: block, font: em) ?? 0)
            let defaultAlignment = css.nonInheritedValue(style["align-items"], for: "align-items", at: owner) ?? "stretch"
            let engine = Flex(axes: axes, mainGap: axes.row ? columnGap : rowGap, crossGap: axes.row ? rowGap : columnGap,
                              mainAlignment: css.nonInheritedValue(style["justify-content"], for: "justify-content", at: owner) ?? "normal",
                              lineAlignment: css.nonInheritedValue(style["align-content"], for: "align-content", at: owner) ?? "normal")
            let (parts, positioned) = flowItems(of: owner, properties: ReaderEPUBFlexLayout.properties)

            func dimensions(_ range: Range<Int>, limit: CGSize) -> CGSize {
                let actual = resources.layoutRange(range)
                guard !actual.isEmpty, limit.width > 0, limit.height > 0 else { return .zero }
                if mode != .horizontal {
                    let textFrame = ReaderEPUBFixedPage.textFrame(actual, in: CGRect(origin: .zero, size: limit),
                                                                  mode: mode, height: size.height, using: setter)
                    let lines = CTFrameGetLines(textFrame) as! [CTLine]
                    guard !lines.isEmpty else { return .zero }
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    CTFrameGetLineOrigins(textFrame, CFRange(), &origins)
                    let bounds = zip(lines, origins).reduce(CGRect.null) { extent, line in
                        extent.union(ReaderEPUBLayout.makeLine(line.0, baseline: CGPoint(x: line.1.x, y: limit.height - line.1.y),
                                                               mode: mode).bounds)
                    }
                    return CGSize(width: min(limit.width, ceil(bounds.width) + 1), height: min(limit.height, ceil(bounds.height) + 1))
                }
                let extent = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: actual.lowerBound, length: actual.count), nil, limit, nil)
                return CGSize(width: min(limit.width, ceil(extent.width) + 1), height: min(limit.height, ceil(extent.height) + 1))
            }

            func allocation(width: CGFloat?, height: CGFloat?) -> FlexAllocation {
                .init(width: width, height: height, reference: frame.size, widthDefinite: widthDefinite, heightDefinite: heightDefinite)
            }

            func measuredBox(_ part: FlowItem, width: CGFloat?, height: CGFloat?) throws -> CGSize {
                if let element = part.element {
                    return try box(element, flow: frame, containing: containing, clip: clip, link: link,
                                   resources: resources, parentOpacity: opacity, measureOnly: true, parentMode: mode,
                                   fixedBlock: fixedBlock, allocation: allocation(width: width, height: height)).boxSize
                }
                return dimensions(part.range, limit: CGSize(width: width ?? 32_768, height: height ?? 32_768))
            }

            var items: [Flex.Item] = []
            var preferredCross: [CGFloat?] = []
            for part in parts {
                try Task.checkCancellation()
                let itemStyle = part.style
                let metrics: (em: CGFloat, color: CGColor?) = part.element.map { filterStyle(for: $0) } ?? (em, nil)
                let font = metrics.em
                let itemMode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: itemStyle)) ?? mode
                let itemAxes = ReaderEPUBTableAxes(mode: itemMode, rightToLeft: part.element.map {
                    clips.rightToLeft($0, style: itemStyle)
                } ?? axes.logical.rightToLeft)
                let padding = edges("padding", style: itemStyle, width: frame.width, em: font)
                let borders = ReaderEPUBBoxBorder.insets(for: ReaderEPUBBoxBorder.resolve(itemStyle) { metrics })
                let insets = axes.transpose(CGSize(width: padding.left + padding.right + borders.left + borders.right,
                                                   height: padding.top + padding.bottom + borders.top + borders.bottom))
                let marginNames = ReaderEPUBCSS.words(in: (itemStyle["margin"] ?? "0")[...]).map(String.init)
                let margins = ReaderEPUBBoxCorners.expand((1...4).contains(marginNames.count) ? marginNames : ["0"])
                var physical: [ReaderEPUBBoxBorder.Side: Flex.Margin] = [:]
                for (side, fallback) in zip(ReaderEPUBBoxBorder.Side.allCases, margins) {
                    let logicalName = switch itemAxes.logical(side) {
                    case .inlineStart: "margin-inline-start"
                    case .inlineEnd: "margin-inline-end"
                    case .blockStart: "margin-block-start"
                    case .blockEnd: "margin-block-end"
                    }
                    let value = itemStyle[logicalName] ?? itemStyle["margin-\(side.rawValue)"] ?? fallback
                    physical[side] = .init(value: lengthValue(value, relative: inline, font: font) ?? 0, automatic: value == "auto")
                }
                let margin = axes.edges(physical)
                let sameAxis = axes.mainIsHorizontal != itemAxes.vertical
                let mainName = axes.mainIsHorizontal ? "width" : "height"
                let crossName = axes.mainIsHorizontal ? "height" : "width"
                let mainLogical = sameAxis ? "inline-size" : "block-size"
                let crossLogical = sameAxis ? "block-size" : "inline-size"
                func authored(_ key: String, _ logical: String) -> String? {
                    itemStyle[key] ?? itemStyle[logical] ?? part.element?.attributes[key]
                }
                let borderBox = itemStyle["box-sizing"] == "border-box"
                func borderSize(_ value: String?, reference: CGFloat?, decoration: CGFloat) -> CGFloat? {
                    lengthValue(value, relative: reference, font: font).flatMap {
                        $0 >= 0 ? max(decoration, $0 + (borderBox ? 0 : decoration)) : nil
                    }
                }
                let authoredMain = borderSize(authored(mainName, mainLogical), reference: main, decoration: insets.width)
                let authoredCross = borderSize(authored(crossName, crossLogical), reference: cross, decoration: insets.height)
                let intrinsic = part.element.flatMap { element in
                    element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
                }.map(axes.transpose)
                let content = dimensions(part.range, limit: CGSize(width: 32_768, height: 32_768))
                let textSize = axes.transpose(content)
                func inlineMinimum() -> CGFloat {
                    if !sameAxis { return textSize.width }
                    if (itemStyle["white-space"] ?? style["white-space"]) == "nowrap" { return textSize.width }
                    let range = resources.layoutRange(part.range)
                    guard !range.isEmpty else { return 0 }
                    let value = text.string as NSString
                    let original = value.substring(with: NSRange(range))
                    var start = range.lowerBound
                    var longest: CGFloat = 0
                    for word in original.components(separatedBy: .whitespacesAndNewlines) {
                        let end = start + word.utf16.count
                        if start < end, end <= range.upperBound {
                            let wordRange = CFRange(location: start, length: end - start)
                            let line = CTTypesetterCreateLine(CTFramesetterGetTypesetter(setter), wordRange)
                            longest = max(longest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                        }
                        start = end + 1
                    }
                    return min(textSize.width, ceil(longest))
                }
                let basisValue = itemStyle["flex-basis"] ?? "auto"
                let basisOverride = borderSize(basisValue, reference: main, decoration: insets.width)
                let naturalMain: CGFloat
                if let intrinsic, intrinsic.width > 0, intrinsic.height > 0 {
                    naturalMain = authoredCross.map { max(0, $0 - insets.height) * intrinsic.width / intrinsic.height } ?? intrinsic.width
                } else if basisValue == "min-content" {
                    naturalMain = inlineMinimum()
                } else if sameAxis || basisOverride != nil || authoredMain != nil {
                    naturalMain = textSize.width
                } else {
                    let physicalCross = authoredCross ?? cross.map { max(0, $0 - margin.cross[0].value - margin.cross[1].value) }
                    let natural = try measuredBox(part, width: axes.mainIsHorizontal ? nil : physicalCross,
                                                  height: axes.mainIsHorizontal ? physicalCross : nil)
                    naturalMain = max(0, axes.transpose(natural).width - insets.width)
                }
                let basis = basisOverride ?? (basisValue == "auto" ? authoredMain : nil) ?? naturalMain + insets.width
                let overflow = itemStyle["overflow"] ?? "visible"
                let minContent = ["visible", "clip"].contains(overflow) ? (intrinsic == nil ? inlineMinimum() : naturalMain) : 0
                let autoMinimum = min(authoredMain ?? 32_768, minContent + insets.width)
                let maximum = borderSize(authored("max-\(mainName)", "max-\(mainLogical)"), reference: main,
                                         decoration: insets.width) ?? 32_768
                let minimum = borderSize(authored("min-\(mainName)", "min-\(mainLogical)"), reference: main,
                                         decoration: insets.width) ?? min(maximum, autoMinimum)
                let crossMaximum = borderSize(authored("max-\(crossName)", "max-\(crossLogical)"), reference: cross,
                                              decoration: insets.height) ?? 32_768
                let crossMinimum = borderSize(authored("min-\(crossName)", "min-\(crossLogical)"), reference: cross,
                                              decoration: insets.height) ?? insets.height
                let alignSelf = itemStyle["align-self"]
                let alignment = alignSelf == nil || alignSelf == "auto" ? defaultAlignment : alignSelf!
                var item = Flex.Item(basis: basis, mainPadding: insets.width, mainLimits: .init(minimum: minimum, maximum: maximum),
                                     crossLimits: .init(minimum: crossMinimum, maximum: crossMaximum), margins: margin,
                                     crossSize: authoredCross, alignment: alignment, style: itemStyle)
                if alignment.hasSuffix("baseline"), mode == .horizontal, !axes.wrapReverse, axes.mainIsHorizontal {
                    let start = resources.layoutRange(part.range).lowerBound
                    if start < text.length, !part.range.isEmpty,
                       let value = text.attribute(.init(kCTFontAttributeName as String), at: start, effectiveRange: nil) {
                        item.baseline = padding.top + borders.top + CTFontGetAscent(value as! CTFont)
                    } else if let authoredCross { item.baseline = authoredCross }
                }
                items.append(item)
                let inlineLimit = cross.map { max(0, $0 - margin.cross[0].value - margin.cross[1].value) }
                let inlinePreferred = textSize.height + insets.height
                preferredCross.append(!sameAxis && intrinsic == nil && inlinePreferred > 0
                    ? min(inlineLimit ?? inlinePreferred, inlinePreferred) : nil)
            }

            let result = try engine.arrange(items, main: main, cross: cross) { index, flexibleMain in
                if let preferred = preferredCross[index] { return preferred }
                let natural = try measuredBox(parts[index], width: axes.mainIsHorizontal ? flexibleMain : nil,
                                              height: axes.mainIsHorizontal ? nil : flexibleMain)
                return axes.transpose(natural).height
            }
            let extent = axes.transpose(result.size)
            guard !measureOnly else { return .init(flowSize: extent, paint: [], boxSize: extent) }
            var paint: [BoxPaint] = []
            for (part, item) in zip(parts, result.frames) {
                let rect = axes.physical(item, within: result.size, at: frame.origin)
                if let element = part.element {
                    let layout = try box(element, flow: rect, containing: containing, clip: clip, link: link, resources: resources,
                                         parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock,
                                         allocation: allocation(width: rect.width, height: rect.height))
                    paint += layout.paint
                } else {
                    let range = resources.layoutRange(part.range)
                    if !range.isEmpty, !rect.isEmpty {
                        let layer = Layer(content: .text(range, rect, mode), clip: clip, link: link)
                        paint.append(.init(phase: .content, layers: [layer]))
                    }
                }
            }
            let staticFrame = CGRect(origin: frame.origin, size: extent)
            for child in positioned {
                let layout = try box(child, flow: staticFrame, containing: containing, clip: clip, link: link, resources: resources,
                                     parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock)
                paint += layout.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent)
        }

        private struct InlineGridSizing {
            let borderInline: CGFloat
            let repeatAxes: GridRepeatAxes
        }

        private func measureInlineGrid(_ child: InlineChild, mode: ReaderEPUBWritingMode, available: CGSize,
                                       margins: ReaderEPUBBoxInsets, preferred: CGFloat?, definite: GridRepeatAxes,
                                       resources: Resources, em: CGFloat) throws -> InlineGridSizing? {
            let style = child.style
            let axes = ReaderEPUBTableAxes(mode: mode, rightToLeft: clips.rightToLeft(child.element, style: style))
            let reference = axes.transpose(available)
            let marginSize = axes.dimensions(margins)
            let padding = edges("padding", style: style, width: available.width, em: em)
            let borders = ReaderEPUBBoxBorder.insets(for: ReaderEPUBBoxBorder.resolve(style) { filterStyle(for: child.element) })
            let decoration = axes.transpose(CGSize(width: padding.left + padding.right + borders.left + borders.right,
                                                   height: padding.top + padding.bottom + borders.top + borders.bottom))
            let borderBox = style["box-sizing"] == "border-box"
            let inlineProperty = axes.vertical ? "height" : "width"
            let blockProperty = axes.vertical ? "width" : "height"
            let inlineDefinite = axes.vertical ? definite.height : definite.width
            let blockDefinite = axes.vertical ? definite.width : definite.height
            func declaredSize(_ value: String?, reference: CGFloat, definite: Bool) -> CGFloat? {
                guard let value, definite || !value.contains("%"),
                      let result = ReaderEPUBCSSMeasurement(value, nonnegative: true, allowsViewportUnits: true)?
                        .resolve(relative: reference, em: em, viewport: size), result.isFinite else { return nil }
                return min(32_768, result)
            }
            func borderSize(_ content: CGFloat, decoration: CGFloat) -> CGFloat {
                max(decoration, content + (borderBox ? 0 : decoration))
            }
            let cross = declaredSize(style[blockProperty] ?? style["block-size"] ?? child.element.attributes[blockProperty],
                                     reference: reference.height, definite: blockDefinite)
            let repeatAxes = GridRepeatAxes(width: axes.vertical ? cross != nil : preferred != nil,
                                            height: axes.vertical ? preferred != nil : cross != nil)
            let borderInline: CGFloat
            if let preferred {
                borderInline = borderSize(preferred, decoration: decoration.width)
            } else {
                let innerBlock = cross.map { borderSize($0, decoration: decoration.height) - decoration.height }
                guard let plan = try gridPlan(child.element, style: style, axes: axes, inline: nil, block: innerBlock,
                                              repeatAxes: repeatAxes, resources: resources, em: em) else { return nil }
                let columns = plan.placed.columns
                let lower = plan.columns.layout(columns, contributions: plan.columnSizes, minimumContent: true).extent
                let upper = plan.columns.layout(columns, contributions: plan.columnSizes).extent
                let room = max(0, reference.width - marginSize.width - decoration.width)
                let contentSize: CGFloat
                switch style[inlineProperty] ?? style["inline-size"] {
                case "min-content": contentSize = lower
                case "max-content": contentSize = upper
                default: contentSize = max(lower, min(upper, room))
                }
                borderInline = decoration.width + contentSize
            }
            let minimum = declaredSize(style["min-" + inlineProperty] ?? style["min-inline-size"],
                                       reference: reference.width, definite: inlineDefinite)
                .map { borderSize($0, decoration: decoration.width) } ?? decoration.width
            let maximum = declaredSize(style["max-" + inlineProperty] ?? style["max-inline-size"],
                                       reference: reference.width, definite: inlineDefinite)
                .map { borderSize($0, decoration: decoration.width) } ?? .infinity
            return InlineGridSizing(borderInline: max(minimum, min(maximum, borderInline)), repeatAxes: repeatAxes)
        }

        private struct GridAxisSizing {
            let available: CGFloat?
            let explicit: ReaderEPUBGridLayout.TrackList
            let automatic: [ReaderEPUBGridLayout.Track]
            let count: Int
            let names: [String: [Int]]
            let gap: CGFloat
            let alignment: String?

            func layout(_ range: Range<Int>, contributions: [ReaderEPUBGridLayout.Contribution], minimumContent: Bool = false)
                -> ReaderEPUBGridLayout.Axis {
                ReaderEPUBGridLayout.size(range, explicit: explicit.tracks, explicitCount: count, automatic: automatic,
                                          gap: gap, available: available, alignment: alignment, contributions: contributions,
                                          autoFit: explicit.autoFit, minimumContent: minimumContent)
            }
        }

        private struct GridPlan {
            let parts: [FlowItem]
            let positioned: [ReaderEPUBChapter.Element]
            let placed: ReaderEPUBGridLayout.Placement
            let measurements: [GridItem]
            let columns: GridAxisSizing
            let rows: GridAxisSizing
            let columnSizes: [ReaderEPUBGridLayout.Contribution]

            static func placement(_ style: [String: String], columns: GridAxisSizing, rows: GridAxisSizing)
                -> ReaderEPUBGridLayout.Item {
                .init(columns: .init(.init(style["grid-column-start"]), .init(style["grid-column-end"]),
                                     explicit: columns.count, names: columns.names),
                      rows: .init(.init(style["grid-row-start"]), .init(style["grid-row-end"]),
                                  explicit: rows.count, names: rows.names))
            }
        }

        private func gridPlan(_ owner: ReaderEPUBChapter.Element, style: [String: String], axes: ReaderEPUBTableAxes,
                              inline: CGFloat?, block: CGFloat?, repeatAxes: GridRepeatAxes?,
                              resources: Resources, em: CGFloat) throws -> GridPlan? {
            typealias Grid = ReaderEPUBGridLayout
            let repeatsInline = axes.vertical ? repeatAxes?.height != false : repeatAxes?.width != false
            let repeatsBlock = axes.vertical ? repeatAxes?.width != false : repeatAxes?.height != false
            func lengthValue(_ value: String?, reference: CGFloat?, font: CGFloat) -> CGFloat? {
                guard let value, reference != nil || !value.contains("%"),
                      let length = ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true)?
                        .resolve(relative: reference ?? 0, em: font, viewport: size),
                      length.isFinite else { return nil }
                return max(-32_768, min(32_768, length))
            }
            let template = Grid.Template(style["grid-template-areas"])
            let columnGap = max(0, lengthValue(style["column-gap"], reference: inline, font: em) ?? 0)
            let rowGap = max(0, lengthValue(style["row-gap"], reference: block, font: em) ?? 0)
            let columnTracks = Grid.TrackList(style["grid-template-columns"], available: repeatsInline ? inline : nil, gap: columnGap) {
                lengthValue($0, reference: inline, font: em)
            }
            let rowTracks = Grid.TrackList(style["grid-template-rows"], available: repeatsBlock ? block : nil, gap: rowGap) {
                lengthValue($0, reference: block, font: em)
            }
            let autoColumns = Grid.TrackList(style["grid-auto-columns"], permitsRepeat: false) { lengthValue($0, reference: inline, font: em) }
            let autoRows = Grid.TrackList(style["grid-auto-rows"], permitsRepeat: false) { lengthValue($0, reference: block, font: em) }
            let columnCount = max(template.columns, columnTracks.tracks.count)
            let rowCount = max(template.rows, rowTracks.tracks.count)
            let columnNames = template.addingLines(to: columnTracks.lines, inColumns: true)
            let rowNames = template.addingLines(to: rowTracks.lines, inColumns: false)
            let (parts, positioned) = flowItems(of: owner, properties: Grid.properties)
            let column = GridAxisSizing(available: inline, explicit: columnTracks, automatic: autoColumns.tracks,
                                        count: columnCount, names: columnNames, gap: columnGap, alignment: style["justify-content"])
            let row = GridAxisSizing(available: block, explicit: rowTracks, automatic: autoRows.tracks,
                                     count: rowCount, names: rowNames, gap: rowGap, alignment: style["align-content"])
            let requested = parts.map { GridPlan.placement($0.style, columns: column, rows: row) }
            guard let placed = try Grid.place(requested, columns: columnCount, rows: rowCount, flow: style["grid-auto-flow"]) else { return nil }
            let measurements = try parts.map { part in
                try Task.checkCancellation()
                return gridItem(part, axes: axes, inline: inline, resources: resources, font: em)
            }
            let columnSizes = zip(measurements, placed.areas).map { item, area -> Grid.Contribution in
                let fixed = item.borderSize(alongInline: true, reference: inline, viewport: size)
                let content = item.constrain(fixed ?? item.preferredInline, alongInline: true, reference: inline, viewport: size)
                let overflow = item.style["overflow"] ?? "visible"
                let minimum = item.constrain(fixed ?? (["visible", "clip"].contains(overflow) ? item.minimumInline : 0),
                                             alongInline: true, reference: inline, viewport: size)
                let margin = item.inlineMargins.reduce(0) { $0 + $1.value }
                return .init(span: area.columns, minimum: max(0, minimum + margin), preferred: max(0, content + margin))
            }
            return GridPlan(parts: parts, positioned: positioned, placed: placed, measurements: measurements,
                            columns: column, rows: row, columnSizes: columnSizes)
        }

        private func gridBox(_ owner: ReaderEPUBChapter.Element, style: [String: String], frame: CGRect,
                             widthDefinite: Bool, heightDefinite: Bool, containing: CGRect, ownsContaining: Bool, fixedBlock: FixedBlock,
                             clip: CGRect, link: ReaderEPUBChapter.Link?, resources: Resources,
                             mode: ReaderEPUBWritingMode, em: CGFloat, opacity: CGFloat, measureOnly: Bool,
                             reportsInlineBaseline: Bool, repeatAxes: GridRepeatAxes?) throws -> BoxLayout? {
            typealias Grid = ReaderEPUBGridLayout
            let axes = ReaderEPUBTableAxes(mode: mode, rightToLeft: clips.rightToLeft(owner, style: style))
            let reference = axes.transpose(frame.size)
            let inline = (axes.vertical ? heightDefinite : widthDefinite) ? reference.width : nil
            let block = (axes.vertical ? widthDefinite : heightDefinite) ? reference.height : nil
            guard let plan = try gridPlan(owner, style: style, axes: axes, inline: inline, block: block,
                                          repeatAxes: repeatAxes, resources: resources, em: em) else { return nil }
            let parts = plan.parts
            let placed = plan.placed
            let measurements = plan.measurements
            let columns = plan.columns.layout(placed.columns, contributions: plan.columnSizes)
            var items: [(item: GridItem, x: CGFloat, width: CGFloat, height: CGFloat)] = []
            var rowSizes: [Grid.Contribution] = []
            for ((part, area), measurement) in zip(zip(parts, placed.areas), measurements) {
                try Task.checkCancellation()
                let column = columns.bounds(area.columns)
                let item = inline == nil ? gridItem(part, axes: axes, inline: columns.extent, resources: resources, font: em)
                    : measurement
                let justifySelf = item.style["justify-self"]
                let justify = justifySelf == nil || justifySelf == "auto" ? style["justify-items"] ?? "normal" : justifySelf!
                let authored = item.borderSize(alongInline: true, reference: column.size, viewport: size)
                let proposed = authored ?? (item.stretches(justify, isReplaced: item.intrinsic != nil, margins: item.inlineMargins)
                    ? max(0, column.size - item.inlineMargins.reduce(0) { $0 + $1.value })
                    : max(item.minimumInline, min(item.preferredInline, column.size - item.inlineMargins.reduce(0) { $0 + $1.value })))
                let width = item.constrain(proposed, alongInline: true, reference: column.size, viewport: size)
                let x = column.origin + item.offset(in: column.size, using: width, margins: item.inlineMargins, alignment: justify)
                let naturalBlock: CGFloat
                if let authoredBlock = item.borderSize(alongInline: false, reference: block, viewport: size) {
                    naturalBlock = authoredBlock
                } else if let image = item.intrinsic, image.width > 0 {
                    naturalBlock = max(0, width - item.insets.width) * image.height / image.width + item.insets.height
                } else if let element = part.element {
                    let available = axes.transpose(CGSize(width: column.size, height: reference.height))
                    let allocated = axes.transpose(CGSize(width: width, height: 0))
                    let measured = try box(element, flow: CGRect(origin: frame.origin, size: available), containing: containing,
                                           clip: clip, link: link, resources: resources, parentOpacity: opacity,
                                           measureOnly: true, parentMode: mode, fixedBlock: fixedBlock,
                                           allocation: .init(width: axes.vertical ? nil : allocated.width,
                                                             height: axes.vertical ? allocated.height : nil,
                                                             reference: available, widthDefinite: !axes.vertical,
                                                             heightDefinite: axes.vertical)).boxSize
                    naturalBlock = axes.transpose(measured).height
                } else {
                    naturalBlock = gridTextSize(part.range, limit: axes.transpose(CGSize(width: width, height: 32_768)),
                                                mode: mode, resources: resources).height
                }
                let height = item.constrain(naturalBlock, alongInline: false, reference: block, viewport: size)
                let extent = max(0, height + item.blockMargins.reduce(0) { $0 + $1.value })
                rowSizes.append(.init(span: area.rows, minimum: extent, preferred: extent))
                items.append((item, x, width, height))
            }
            let rows = plan.rows.layout(placed.rows, contributions: rowSizes)
            let logicalSize = CGSize(width: columns.extent, height: rows.extent)
            let extent = axes.transpose(logicalSize)
            let first = reportsInlineBaseline ? placed.areas.indices.min { lhs, rhs in
                let a = placed.areas[lhs], b = placed.areas[rhs]
                return (a.rows.lowerBound, a.columns.lowerBound, lhs) < (b.rows.lowerBound, b.columns.lowerBound, rhs)
            } : nil
            let last = reportsInlineBaseline ? placed.areas.indices.max { lhs, rhs in
                let a = placed.areas[lhs], b = placed.areas[rhs]
                return (a.rows.upperBound, a.columns.upperBound, lhs) < (b.rows.upperBound, b.columns.upperBound, rhs)
            } : nil
            var baselines = BoxBaselines()
            if measureOnly, first == nil { return .init(flowSize: extent, paint: [], boxSize: extent) }
            var paint: [BoxPaint] = []
            for (index, entry) in zip(zip(parts, placed.areas), items).enumerated() {
                let ((part, area), sizes) = entry
                let contributes = index == first || index == last
                guard !measureOnly || contributes else { continue }
                try Task.checkCancellation()
                let column = columns.bounds(area.columns)
                let row = rows.bounds(area.rows)
                let item = sizes.item
                let alignSelf = item.style["align-self"]
                let alignment = alignSelf == nil || alignSelf == "auto" ? style["align-items"] ?? "normal" : alignSelf!
                let authored = item.borderSize(alongInline: false, reference: row.size, viewport: size)
                let proposed = authored ?? (item.stretches(alignment, isReplaced: item.intrinsic != nil, margins: item.blockMargins)
                    ? max(0, row.size - item.blockMargins.reduce(0) { $0 + $1.value }) : sizes.height)
                let height = item.constrain(proposed, alongInline: false, reference: row.size, viewport: size)
                let y = row.origin + item.offset(in: row.size, using: height, margins: item.blockMargins, alignment: alignment)
                let rect = axes.physical(CGRect(x: sizes.x, y: y, width: sizes.width, height: height),
                                         in: logicalSize, at: frame.origin)
                var itemBaselines = BoxBaselines()
                if let element = part.element {
                    let allocation = FlexAllocation(width: rect.width, height: rect.height,
                        reference: axes.transpose(CGSize(width: column.size, height: row.size)),
                        widthDefinite: true, heightDefinite: true)
                    let reports = contributes && item.ownInlineIsHorizontal == (mode == .horizontal)
                    let result = try box(element, flow: rect, containing: containing, clip: clip, link: link, resources: resources,
                                         parentOpacity: opacity, measureOnly: measureOnly, parentMode: mode, fixedBlock: fixedBlock,
                                         allocation: allocation, reportsInlineBaseline: reports)
                    itemBaselines = result.baselines
                    paint += result.paint
                } else {
                    let range = resources.layoutRange(part.range)
                    if !range.isEmpty, !rect.isEmpty {
                        if !measureOnly {
                            paint.append(.init(phase: .content, layers: [.init(content: .text(range, rect, mode), clip: clip, link: link)]))
                        }
                        if contributes { itemBaselines = gridTextBaselines(range, in: rect, mode: mode) }
                    }
                }
                if contributes {
                    let over = axes.vertical ? frame.minX + extent.width - rect.maxX : rect.minY - frame.minY
                    let synthesized = axes.vertical ? rect.width / 2 : rect.height
                    if index == first { baselines.first = over + (itemBaselines.first ?? synthesized) }
                    if index == last { baselines.last = over + (itemBaselines.last ?? synthesized) }
                }
            }
            if measureOnly { return .init(flowSize: extent, paint: [], boxSize: extent, baselines: baselines) }
            let staticFrame = CGRect(origin: frame.origin, size: extent)
            let padding = axes.logical(containing, in: logicalSize, at: frame.origin)
            for element in plan.positioned {
                let declarations = css.svgDeclarations(for: element)
                var childContaining = containing
                if ownsContaining, declarations["position"]?.lowercased() == "absolute" {
                    let column = columns.positionedBounds(.init(declarations["grid-column-start"]), .init(declarations["grid-column-end"]),
                        explicit: plan.columns.count, names: plan.columns.names, paddingEdges: padding.minX...padding.maxX)
                    let row = rows.positionedBounds(.init(declarations["grid-row-start"]), .init(declarations["grid-row-end"]),
                        explicit: plan.rows.count, names: plan.rows.names, paddingEdges: padding.minY...padding.maxY)
                    childContaining = axes.physical(CGRect(x: column.origin, y: row.origin, width: column.size, height: row.size),
                                                    in: logicalSize, at: frame.origin)
                }
                let result = try box(element, flow: staticFrame, containing: childContaining, clip: clip, link: link,
                                     resources: resources, parentOpacity: opacity, parentMode: mode, fixedBlock: fixedBlock)
                paint += result.paint
            }
            return .init(flowSize: extent, paint: paint, boxSize: extent, baselines: baselines)
        }

        private func gridTextBaselines(_ range: Range<Int>, in rect: CGRect, mode: ReaderEPUBWritingMode) -> BoxBaselines {
            let frame = ReaderEPUBFixedPage.textFrame(range, in: rect, mode: mode, height: size.height, using: setter)
            let lines = ReaderEPUBLayout.framedColumn(frame, in: rect, mode: mode).lines
            func distance(_ line: ReaderEPUBLayout.Line) -> CGFloat {
                mode == .horizontal ? line.baseline.y - rect.minY : rect.maxX - line.baseline.x
            }
            return .init(first: lines.first.map(distance), last: lines.last.map(distance))
        }

        private struct GridItem {
            var style: [String: String]
            var font: CGFloat
            var inlineMargins: [ReaderEPUBFlexLayout.Margin]
            var blockMargins: [ReaderEPUBFlexLayout.Margin]
            var insets: CGSize
            var inlineIsHorizontal: Bool
            var ownInlineIsHorizontal: Bool
            var intrinsic: CGSize?
            var minimumInline: CGFloat
            var preferredInline: CGFloat

            func borderSize(alongInline: Bool, prefix: String = "", reference: CGFloat?, viewport: CGSize) -> CGFloat? {
                let horizontal = alongInline == inlineIsHorizontal
                let physical = horizontal ? "width" : "height"
                let logical = horizontal == ownInlineIsHorizontal ? "inline-size" : "block-size"
                guard let value = style[prefix + physical] ?? style[prefix + logical],
                      reference != nil || !value.contains("%"),
                      let length = ReaderEPUBCSSMeasurement(value, nonnegative: true, allowsViewportUnits: true)?
                        .resolve(relative: reference ?? 0, em: font, viewport: viewport),
                      length.isFinite else { return nil }
                let decoration = alongInline ? insets.width : insets.height
                return max(decoration, min(32_768, length) + (style["box-sizing"] == "border-box" ? 0 : decoration))
            }

            func constrain(_ value: CGFloat, alongInline: Bool, reference: CGFloat?, viewport: CGSize) -> CGFloat {
                let minimum = borderSize(alongInline: alongInline, prefix: "min-", reference: reference, viewport: viewport)
                    ?? (alongInline ? insets.width : insets.height)
                let maximum = borderSize(alongInline: alongInline, prefix: "max-", reference: reference, viewport: viewport) ?? 32_768
                return max(minimum, min(maximum, value))
            }

            func stretches(_ alignment: String, isReplaced: Bool, margins: [ReaderEPUBFlexLayout.Margin]) -> Bool {
                !margins.contains(where: \.automatic) && (alignment == "stretch" || (["auto", "normal"].contains(alignment) && !isReplaced))
            }

            func offset(in area: CGFloat, using size: CGFloat, margins: [ReaderEPUBFlexLayout.Margin], alignment: String) -> CGFloat {
                let free = area - size - margins[0].value - margins[1].value
                if margins[0].automatic, free > 0 { return free / (margins[1].automatic ? 2 : 1) }
                if margins[1].automatic || margins[0].automatic { return margins[0].value }
                let safe = alignment.hasPrefix("safe ")
                let keyword = alignment.split(separator: " ").last ?? "start"
                let distance = safe ? max(0, free) : free
                switch keyword {
                case "center": return margins[0].value + distance / 2
                case "end", "flex-end", "self-end": return margins[0].value + distance
                default: return margins[0].value
                }
            }
        }

        private func gridItem(_ part: FlowItem, axes: ReaderEPUBTableAxes, inline: CGFloat?,
                              resources: Resources, font defaultFont: CGFloat) -> GridItem {
            var style = part.style
            let mode = axes.mode
            let itemMode = ReaderEPUBWritingMode.authored(ReaderEPUBWritingMode.cssValue(in: style)) ?? mode
            let widthKey = itemMode == .horizontal ? "inline-size" : "block-size"
            let heightKey = itemMode == .horizontal ? "block-size" : "inline-size"
            for (physical, logical) in [("width", widthKey), ("height", heightKey)] where style[physical] == nil && style[logical] == nil {
                style[physical] = part.element?.attributes[physical]
            }
            let metrics = part.element.map { filterStyle(for: $0) } ?? (em: defaultFont, color: nil)
            let font = metrics.em
            let horizontal = mode == .horizontal
            let rightToLeft = part.element.map { clips.rightToLeft($0, style: style) } ?? axes.rightToLeft
            let ownAxes = ReaderEPUBTableAxes(mode: itemMode, rightToLeft: rightToLeft)
            let pads = edges("padding", style: style, width: inline ?? 0, em: font)
            let padding = ReaderEPUBBoxInsets(top: pads.top, right: pads.right, bottom: pads.bottom, left: pads.left)
            let borders = ReaderEPUBBoxBorder.insets(for: ReaderEPUBBoxBorder.resolve(style) { metrics })
            let padSize = axes.dimensions(padding)
            let borderSize = axes.dimensions(borders)
            let insets = CGSize(width: padSize.width + borderSize.width, height: padSize.height + borderSize.height)
            let marginWords = ReaderEPUBCSS.words(in: (style["margin"] ?? "0")[...]).map(String.init)
            let margins = ReaderEPUBBoxCorners.expand((1...4).contains(marginWords.count) ? marginWords : ["0"])
            var edges: [ReaderEPUBTableAxes.Edge: ReaderEPUBFlexLayout.Margin] = [:]
            for (side, fallback) in zip(ReaderEPUBBoxBorder.Side.allCases, margins) {
                let key = switch ownAxes.logical(side) {
                case .inlineStart: "margin-inline-start"
                case .inlineEnd: "margin-inline-end"
                case .blockStart: "margin-block-start"
                case .blockEnd: "margin-block-end"
                }
                let value = style[key] ?? style["margin-\(side.rawValue)"] ?? fallback
                let length = ReaderEPUBCSSMeasurement(value, allowsViewportUnits: true)?.resolve(relative: inline ?? 0,
                                                                                                  em: font, viewport: size)
                edges[axes.logical(side)] = .init(value: length.map { max(-32_768, min(32_768, $0)) } ?? 0, automatic: value == "auto")
            }
            let intrinsic = part.element.flatMap { element in
                element.image.flatMap(resources.imageSize) ?? (element.name == "svg" ? viewBox(element)?.size : nil)
            }.map(axes.transpose)
            let natural = intrinsic?.width ?? gridTextSize(part.range, limit: CGSize(width: 32_768, height: 32_768),
                                                           mode: mode, resources: resources).width
            var minimum = natural
            let range = resources.layoutRange(part.range)
            if intrinsic == nil, !range.isEmpty, style["white-space"] != "nowrap", itemMode == mode {
                let typesetter = CTFramesetterGetTypesetter(setter)
                let original = (text.string as NSString).substring(with: NSRange(range))
                var start = range.lowerBound
                var end = start
                minimum = 0
                func measure(until limit: Int) {
                    guard start < limit else { return }
                    let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: limit - start))
                    minimum = max(minimum, ceil(CTLineGetTypographicBounds(line, nil, nil, nil)))
                }
                for character in original {
                    let length = character.utf16.count
                    if character.isWhitespace || character == "\u{200B}" {
                        measure(until: end)
                        start = end + length
                    } else if character.unicodeScalars.contains(where: {
                        (0x2e80...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value)
                    }) {
                        measure(until: end)
                        start = end
                        measure(until: end + length)
                        start = end + length
                    } else if character == "-" || character == "\u{2010}" {
                        measure(until: end + length)
                        start = end + length
                    }
                    end += length
                    if end - range.lowerBound > 32_768 { break }
                }
                measure(until: end)
                minimum = min(minimum, natural)
            }
            return GridItem(style: style, font: font,
                            inlineMargins: [edges[.inlineStart, default: .init()], edges[.inlineEnd, default: .init()]],
                            blockMargins: [edges[.blockStart, default: .init()], edges[.blockEnd, default: .init()]],
                            insets: insets, inlineIsHorizontal: horizontal, ownInlineIsHorizontal: itemMode == .horizontal,
                            intrinsic: intrinsic, minimumInline: minimum + insets.width, preferredInline: natural + insets.width)
        }

        private func gridTextSize(_ range: Range<Int>, limit: CGSize, mode: ReaderEPUBWritingMode, resources: Resources) -> CGSize {
            let actual = resources.layoutRange(range)
            guard !actual.isEmpty, limit.width > 0, limit.height > 0 else { return .zero }
            if mode == .horizontal {
                let measured = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(location: actual.lowerBound, length: actual.count),
                                                                           nil, limit, nil)
                return CGSize(width: min(limit.width, ceil(measured.width) + 1), height: min(limit.height, ceil(measured.height) + 1))
            }
            let frame = CGRect(origin: .zero, size: limit)
            let textFrame = ReaderEPUBFixedPage.textFrame(actual, in: frame, mode: mode, height: limit.height, using: setter)
            let lines = ReaderEPUBLayout.framedColumn(textFrame, in: frame, mode: mode).lines
            guard !lines.isEmpty else { return .zero }
            let bounds = lines.reduce(CGRect.null) { $0.union($1.bounds) }
            return CGSize(width: min(limit.height, ceil(bounds.height) + 1), height: min(limit.width, ceil(bounds.width) + 1))
        }

        private func paintsBackgroundOnCanvas(_ element: ReaderEPUBChapter.Element) -> Bool {
            guard element.name == "body", element.path.count == 1,
                  let root = textLayout.chapter.elements.first, root.name == "html" else { return false }
            let value = css.declarations(for: root)["background-color"]
            let color = ReaderEPUBCSSColor.isCurrent(value) ? filterStyle(for: root).color ?? CGColor(gray: 0, alpha: 1)
                : ReaderEPUBCSSColor.resolve(value)
            return (color?.alpha ?? 0) == 0 && css.backgrounds(for: root).layers.isEmpty
        }

        private func inheritedTableProperty(_ property: String, at element: ReaderEPUBChapter.Element,
                                            style: [String: String]) -> String? {
            if let value = style[property], !["inherit", "unset", "revert", "revert-layer"].contains(value) { return value }
            var path = element.path
            while !path.isEmpty {
                path.removeLast()
                if let parent = textLayout.chapter.element(at: path), let value = css.declarations(for: parent)[property],
                   !["inherit", "unset", "revert", "revert-layer"].contains(value) { return value }
            }
            return nil
        }

        private func tableMediaExtent(in element: ReaderEPUBChapter.Element, vertical: Bool, resources: Resources) -> CGFloat {
            let style = css.declarations(for: element)
            guard style["display"] != "none", style["visibility"] != "hidden",
                  !["absolute", "fixed"].contains(style["position"]?.lowercased() ?? "") else { return 0 }
            if element.image != nil || element.name == "img" || element.name == "svg" {
                let side = vertical ? "height" : "width"
                let crossSide = vertical ? "width" : "height"
                let em = filterStyle(for: element).em
                if let declared = length(style[side] ?? element.attributes[side], em: em) { return max(0, declared) }
                if let image = element.image.flatMap(resources.imageSize) ?? viewBox(element)?.size {
                    let extent = vertical ? image.height : image.width
                    let cross = vertical ? image.width : image.height
                    let authored = length(style[crossSide] ?? element.attributes[crossSide], em: em)
                    return authored.flatMap { $0 > 0 && cross > 0 ? $0 * extent / cross : nil } ?? extent
                }
            }
            return children[element.path, default: []].reduce(0) { extent, child in
                max(extent, tableMediaExtent(in: child, vertical: vertical, resources: resources))
            }
        }

        private func tableBox(_ table: ReaderEPUBTable, borders: ReaderEPUBTableBorders, columns: [CGFloat],
                              frame: CGRect, insets: ReaderEPUBTableBorders.Insets, minimumBlock: CGFloat,
                              containing: CGRect, fixedBlock: FixedBlock, clip: CGRect, link: ReaderEPUBChapter.Link?, resources: Resources,
                              opacity: CGFloat, measureOnly: Bool) throws -> (size: CGSize, grid: CGRect, paint: [BoxPaint]) {
            let axes = borders.axes
            let inlineSize = axes.transpose(frame.size).width
            let inlineBefore = axes.inlineStart(insets)
            let blockBefore = axes.blockStart(insets)
            let totalInsets = axes.dimensions(insets)
            let blockAfter = totalInsets.height - blockBefore

            func cellBox(_ element: ReaderEPUBChapter.Element, in rect: CGRect, block: CGFloat,
                         edges: ReaderEPUBTableBorders.Insets = .init(), measure: Bool) throws -> BoxLayout {
                var flow = rect
                if !axes.vertical { flow.size.height = frame.height }
                return try box(element, flow: flow, containing: containing, clip: clip, link: link, resources: resources,
                               parentOpacity: opacity, cellBlockSize: measure ? 0 : block, cellInsets: edges,
                               measureOnly: measure, parentMode: axes.mode, fixedBlock: fixedBlock)
            }
            func trackSpan(_ tracks: [CGFloat], _ span: Range<Int>, spacing: CGFloat) -> Range<CGFloat> {
                let start = tracks[span.lowerBound] + CGFloat(span.lowerBound + 1) * spacing
                let end = tracks[span.upperBound] + CGFloat(span.upperBound) * spacing
                return start..<max(start, end)
            }
            func measureCell(_ element: ReaderEPUBChapter.Element, inline: CGFloat,
                             edges: ReaderEPUBTableBorders.Insets = .init()) throws -> CGFloat {
                let budget = axes.vertical ? max(size.width, frame.width) : frame.height
                let available = axes.transpose(CGSize(width: inline, height: budget))
                let box = try cellBox(element, in: CGRect(origin: frame.origin, size: available),
                                      block: 0, edges: edges, measure: true)
                return axes.transpose(box.boxSize).height
            }
            let captionInline = inlineSize + totalInsets.width
            let captionBlock = try table.caption.map { try measureCell($0, inline: captionInline) } ?? 0
            let captionSide = table.caption.flatMap { inheritedTableProperty("caption-side", at: $0, style: css.declarations(for: $0)) }
            let captionAtEnd = captionSide == "bottom" || captionSide == "block-end"
            let captionBefore = captionAtEnd ? 0 : captionBlock
            let captionAfter = captionAtEnd ? captionBlock : 0
            let blocks = try table.cells.map { cell in
                let span = trackSpan(columns, cell.columns, spacing: borders.spacing.width)
                let block = try measureCell(cell.element, inline: span.upperBound - span.lowerBound, edges: borders.insets(for: cell))
                return max(0, block - CGFloat(cell.rowSpan - 1) * borders.spacing.height)
            }
            let dimension = axes.vertical ? "width" : "height"
            let requested = table.rows.map { row in
                let style = css.declarations(for: row)
                return max(0, length(style[dimension] ?? style["block-size"] ?? row.attributes[dimension], relative: minimumBlock) ?? 0)
            }
            var rows = ReaderEPUBTableLayout.rowEdges(for: table, startingAt: captionBefore, requested: requested, cellHeights: blocks)
            let gaps = CGFloat(table.rowCount + 1) * borders.spacing.height
            let gridMinimum = axes.vertical ? minimumBlock : max(0, minimumBlock - captionBlock)
            let currentGrid = rows.last! - captionBefore + gaps
            let extra = max(0, gridMinimum - currentGrid) / CGFloat(table.rowCount)
            for index in rows.indices { rows[index] += CGFloat(index) * extra }
            let gridEnd = rows.last! + gaps
            let logicalSize = CGSize(width: inlineSize, height: gridEnd + captionAfter)
            let resultSize = axes.transpose(logicalSize)
            func physical(inline: CGFloat, block: CGFloat, inlineExtent: CGFloat, blockExtent: CGFloat) -> CGRect {
                axes.physical(CGRect(x: inline, y: block, width: inlineExtent, height: blockExtent),
                              in: logicalSize, at: frame.origin)
            }
            let grid = physical(inline: -inlineBefore, block: captionBefore - blockBefore,
                                inlineExtent: captionInline, blockExtent: gridEnd - captionBefore + totalInsets.height)
            guard !measureOnly else { return (resultSize, grid, []) }

            var paint: [BoxPaint] = []
            if let caption = table.caption {
                let rect = physical(inline: -inlineBefore, block: captionAtEnd ? gridEnd + blockAfter : -blockBefore,
                                    inlineExtent: captionInline, blockExtent: captionBlock)
                paint += try cellBox(caption, in: rect, block: captionBlock, measure: false).paint
            }
            for row in table.rows.indices {
                let style = css.declarations(for: table.rows[row])
                if style["visibility"] != "hidden", let fill = ReaderEPUBCSSColor.resolve(style["background-color"]), fill.alpha > 0 {
                    let span = trackSpan(rows, row..<row + 1, spacing: borders.spacing.height)
                    let rect = physical(inline: borders.spacing.width, block: span.lowerBound,
                                        inlineExtent: inlineSize - 2 * borders.spacing.width, blockExtent: span.upperBound - span.lowerBound)
                    var layer = Layer(content: .fill(fill, rect), clip: clip, link: nil)
                    layer.pointerRegion = .paths(fill: CGPath(rect: rect, transform: nil), rule: .winding)
                    paint.append(BoxPaint(phase: .background, layers: [layer]))
                }
            }
            func appendPaints(_ paints: [ReaderEPUBTableBorders.Paint]) {
                let layers: [Layer] = paints.compactMap { path, color in
                    guard path.boundingBoxOfPath.intersects(clip) else { return nil }
                    let fill = Vector.Paint(path: path, source: .color(color))
                    var layer = Layer(content: .vector(Vector(fill: fill, stroke: nil, fillRule: .winding, order: [.fill])),
                                      clip: clip, link: nil)
                    layer.pointerRegion = .content
                    return layer
                }
                if !layers.isEmpty { paint.append(BoxPaint(phase: .background, layers: layers)) }
            }
            for cell in table.cells {
                let inline = trackSpan(columns, cell.columns, spacing: borders.spacing.width)
                let block = trackSpan(rows, cell.rows, spacing: borders.spacing.height)
                let blockSize = block.upperBound - block.lowerBound
                let rect = physical(inline: inline.lowerBound, block: block.lowerBound,
                                    inlineExtent: inline.upperBound - inline.lowerBound, blockExtent: blockSize)
                paint += try cellBox(cell.element, in: rect, block: blockSize, edges: borders.insets(for: cell), measure: false).paint
                appendPaints(borders.separatePaints(in: rect, cell: cell))
            }
            if borders.collapses {
                appendPaints(borders.collapsedPaints(columns: columns, rows: rows, logicalSize: logicalSize, origin: frame.origin))
            } else {
                appendPaints(borders.separatePaints(in: grid))
            }
            return (resultSize, grid, paint)
        }

        private static func normalizedLabel(_ value: String) -> String? {
            let normalized = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        private static func alternativeLayer(_ text: NSAttributedString, rect: CGRect,
                                             transform: CGAffineTransform = .identity, clip: CGRect,
                                             link: ReaderEPUBChapter.Link?) -> Layer? {
            guard rect.width > 0, rect.height > 0, clip.intersects(rect.applying(transform)),
                  (transform.a * transform.d - transform.b * transform.c) != 0 else { return nil }
            let setter = CTFramesetterCreateWithAttributedString(text)
            func frame(in size: CGSize) -> CTFrame {
                CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: CGRect(origin: .zero, size: size), transform: nil), nil)
            }
            var size = rect.size
            var rendered = frame(in: size)
            var scale: CGFloat = 1
            if CTFrameGetVisibleStringRange(rendered).length == 0 {
                let line = CTLineCreateWithAttributedString(text)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
                scale = min(1, rect.height / max(1, ascent + descent + leading + 1))
                guard scale > 0 else { return nil }
                size = CGSize(width: rect.width / scale, height: rect.height / scale)
                guard size.width.isFinite, size.height.isFinite else { return nil }
                rendered = frame(in: size)
            }
            let placement = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)).concatenating(transform)
            let alternate = ImageAlternative(frame: rendered, size: size, transform: placement)
            return Layer(content: .imageAlternative(alternate), clip: clip, link: link)
        }

        private func usesPageBackgroundPositioning(_ element: ReaderEPUBChapter.Element) -> Bool {
            for depth in 1..<(element.path.count + 1) {
                guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { continue }
                if transformValue(css.svgDeclarations(for: ancestor)) != nil { return false }
            }
            return true
        }

        private func edges(_ key: String, style: [String: String], width: CGFloat, em: CGFloat)
            -> (top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
            let values = style[key]?.split(whereSeparator: \.isWhitespace).map(String.init) ?? []
            let top = values.first
            let right = values.dropFirst().first ?? top
            func edge(_ side: String, _ fallback: String?) -> CGFloat {
                length(style["\(key)-\(side)"] ?? fallback, relative: width, em: em) ?? 0
            }
            return (edge("top", top), edge("right", right), edge("bottom", values.dropFirst(2).first ?? top),
                    edge("left", values.dropFirst(3).first ?? right))
        }

        func svg(_ element: ReaderEPUBChapter.Element, in rect: CGRect, clip: CGRect,
                 link: ReaderEPUBChapter.Link?, resources: Resources, stretchesViewBox: Bool = false,
                 parentOpacity: CGFloat = 1, compositedByBox: Bool = false) throws -> [Layer] {
            let direction = clips.rightToLeft(element, style: css.svgDeclarations(for: element)) ? "rtl" : "ltr"
            return try svgNode(element, transform: .identity, clip: clip,
                           inherited: ["fill": "black", "stroke": "none", "direction": direction], link: link,
                           viewport: rect.size, resources: resources, parentOpacity: parentOpacity,
                           rootViewport: (rect, stretchesViewBox, compositedByBox))
        }

        private func svgNode(_ element: ReaderEPUBChapter.Element, transform: CGAffineTransform, clip: CGRect,
                             inherited: [String: String], link inheritedLink: ReaderEPUBChapter.Link?,
                             viewport parentViewport: CGSize, resources: Resources, needsGeometry: Bool = false,
                             parentOpacity: CGFloat = 1, resourceChain: Set<ReaderEPUBReference> = [], isMaskSource: Bool = false,
                             rootViewport: (frame: CGRect, stretchesViewBox: Bool, compositedByBox: Bool)? = nil,
                             parentViewBox: CGRect? = nil, isMarkerSource: Bool = false, markerClip: CGPath? = nil,
                             contextPaint: ContextPaint? = nil, instance: UseInstance? = nil,
                             measuring geometry: SVGObjectGeometry? = nil) throws -> [Layer] {
            try Task.checkCancellation()
            if !resourceChain.isEmpty { try resources.consumeResourceNode() }
            let declarations = css.svgDeclarations(for: element, instanceRoot: instance?.root,
                                                   instanceVariables: instance?.variables ?? [:],
                                                   instancePathData: instance?.pathData)
            var style = svgProperties(element, css: declarations, inherited: inherited)
            let instanceRoot = instance?.root == element.path
            let isSymbol = element.name == "symbol"
            if instanceRoot, instance?.nonScalingStroke == true { style["vector-effect"] = "non-scaling-stroke" }
            guard !isSymbol || instanceRoot,
                  isMaskSource || isMarkerSource || isSymbol || style["display"] != "none",
                  isMaskSource || element.name != "mask",
                  isMarkerSource || element.name != "marker",
                  !["title", "desc", "metadata", "defs", "stop", "clippath", "filter", "pattern", "view"].contains(element.name),
                  !ReaderEPUBSVGGradients.elementNames.contains(element.name) else { return [] }
            let link = (staticResource ? nil : element.link) ?? inheritedLink
            let visible = svgVisibility(style["visibility"])
            let events = SVGPointerEvents.resolve(style["pointer-events"])
            let opacity = svgOpacity(style["opacity"], inheriting: parentOpacity) ?? 1
            var viewBox = parentViewBox ?? CGRect(origin: .zero, size: parentViewport)
            let em = style["transform"] == nil && element.name != "foreignobject" ? 16 : filterStyle(for: element).em
            let embeddedFrame = element.name == "foreignobject" ? foreignViewport(style, viewport: viewBox.size, em: em) : nil
            let naturalImageSize = element.name == "image" && !staticResource ? element.image.flatMap(resources.imageSize) : nil
            let imageFrame = element.name == "image" ? svgImageViewport(style, viewport: viewBox.size, natural: naturalImageSize) : nil
            let isTextRoot = ReaderEPUBMarkup.svgTextRoots.contains(element.name)
            let typography = isTextRoot ? instance.map {
                ReaderEPUBTypography.SVGInstance.use(root: $0.root, ancestors: $0.ancestors, variables: $0.variables)
            } : nil
            let objectBox = svgObjectTransformBox(style)
            var textGeometry: [Layer]?
            if isTextRoot, objectBox != nil || geometry != nil {
                textGeometry = try textLayout.layers(for: element, style: style, transform: .identity, clip: .infinite,
                    link: nil, viewport: viewBox.size, viewBox: viewBox, opacity: opacity, instance: typography,
                    instanceRoot: instance?.root, instanceVariables: instance?.variables ?? [:])
            }

            func childLayers(transform: CGAffineTransform, clip: CGRect, view: CGRect, needsGeometry: Bool,
                             measuring geometry: SVGObjectGeometry? = nil) throws -> [Layer] {
                let childPaint = style.filter { svgCarriedStyles.contains($0.key) }
                var childInstance = instance
                childInstance?.ancestors.append((element, declarations))
                var layers: [Layer] = []
                for child in children[element.path, default: []] {
                    layers += try svgNode(child, transform: transform, clip: clip, inherited: childPaint, link: link,
                        viewport: view.size, resources: resources, needsGeometry: needsGeometry, parentOpacity: opacity,
                        resourceChain: resourceChain, parentViewBox: view, contextPaint: contextPaint,
                        instance: childInstance, measuring: geometry)
                }
                return layers
            }

            typealias InstanceRenderer = (CGAffineTransform, CGRect, Bool, SVGObjectGeometry?) throws -> [Layer]
            func referencedInstance() throws -> (translation: CGAffineTransform, render: InstanceRenderer)? {
                guard let target = useTarget(style["href"], from: element, in: textLayout.chapter,
                                             resources: textLayout.svgResources),
                      resourceChain.count < 32, !resourceChain.contains(target.reference) else { return nil }
                let translation = CGAffineTransform(translationX: svgGeometryLength(style["x"], relative: viewBox.width) ?? 0,
                                                    y: svgGeometryLength(style["y"], relative: viewBox.height) ?? 0)
                let composer = if let scope = target.scope { try resources.resourceComposer(scope) } else { self }
                let variables = css.computedVariables(for: element, instanceRoot: instance?.root,
                                                      instanceVariables: instance?.variables ?? [:])
                var inherited = style.filter { svgCarriedStyles.contains($0.key) }
                let frame: CGRect?
                if target.element.name == "svg" || target.element.name == "symbol" {
                    let own = svgProperties(target.element, css: composer.css.svgDeclarations(for: target.element,
                        instanceRoot: target.element.path, instanceVariables: variables),
                                            inherited: inherited)
                    guard let viewport = useViewport(style, for: own, in: viewBox.size), !viewport.isEmpty else { return nil }
                    frame = viewport
                } else { frame = nil }
                let ancestors = instance?.ancestors ?? (0..<element.path.count).compactMap { depth -> ReaderEPUBTypography.SVGAncestor? in
                    guard let ancestor = textLayout.chapter.element(at: Array(element.path.prefix(depth))) else { return nil }
                    return (ancestor, css.svgDeclarations(for: ancestor))
                }
                var hostDeclarations = declarations
                var paintScopes = instance?.paintScopes ?? [:]
                if target.scope != nil {
                    // Keep inherited URL paints in the document that supplied the value.
                    for key in ["fill", "stroke"] {
                        guard let value = inherited[key], paintScopes[value] == nil,
                              ReaderEPUBCSS.address(in: value[...]) != nil else { continue }
                        let token = "url(about:synomancer-svg-paint-\(paintScopes.count))"
                        paintScopes[token] = PaintScope(value: value, composer: self)
                        inherited[key] = token
                        hostDeclarations[key] = token
                    }
                }
                let clone = UseInstance(root: target.element.path, ancestors: ancestors + [(element, hostDeclarations)], frame: frame,
                                        nonScalingStroke: style["vector-effect"] == "non-scaling-stroke", paintScopes: paintScopes,
                                        variables: variables, pathData: style["d"])
                let instanceView = viewBox
                return (translation, { transform, clip, needsGeometry, measuring in
                    try composer.svgNode(target.element, transform: transform, clip: clip, inherited: inherited, link: link,
                        viewport: instanceView.size, resources: resources, needsGeometry: needsGeometry, parentOpacity: opacity,
                        resourceChain: resourceChain.union([target.reference]), parentViewBox: instanceView, contextPaint: contextPaint,
                        instance: clone, measuring: measuring)
                })
            }

            let use = element.name == "use" && objectBox != nil ? try referencedInstance() : nil
            let referenceBox: CGRect?
            var containerGeometry: SVGObjectGeometry?
            if let objectBox, use != nil || Self.isTransformGroup(element) {
                let measured = SVGObjectGeometry(includesStroke: objectBox == .stroke || geometry?.includesStroke == true)
                if let use {
                    _ = try use.render(use.translation, .infinite, false, measured)
                } else {
                    _ = try childLayers(transform: .identity, clip: .infinite, view: viewBox, needsGeometry: false, measuring: measured)
                }
                containerGeometry = measured
                referenceBox = measured.bounds(includingStroke: objectBox == .stroke)
            } else if let objectBox, let textGeometry {
                referenceBox = try textLayout.bounds(of: textGeometry, in: viewBox.size, includingStroke: objectBox == .stroke)
            } else {
                referenceBox = imageFrame
            }
            guard let local = svgTransform(element, style: style, view: viewBox, em: em,
                                           cssTransform: declarations["transform"] != nil, outerFrame: rootViewport?.frame,
                                           shape: embeddedFrame.map { CGPath(rect: $0, transform: nil) },
                                           referenceBox: referenceBox, pageViewport: resources.pageViewport) else { return [] }
            var map = local.concatenating(transform)
            let determinant = map.a * map.d - map.b * map.c
            guard determinant.isFinite, determinant != 0 else { return [] }
            var viewportClip = markerClip
            var clip = clip
            if element.name == "svg" || isSymbol {
                guard let frame = rootViewport?.frame ?? (instanceRoot ? instance?.frame : nil) ?? nestedViewport(style, in: parentViewport),
                      let local = SVGViewport(element, frame: frame, stretchesViewBox: rootViewport?.stretchesViewBox == true,
                                              view: element.path.isEmpty ? rootView : nil) else { return [] }
                if isSymbol {
                    func offset(_ value: String?, origin: CGFloat, extent: CGFloat, start: String, end: String,
                                scale: CGFloat, translation: CGFloat, frameOrigin: CGFloat) -> CGFloat {
                        guard let value else { return 0 }
                        let coordinate: CGFloat?
                        switch value {
                        case start: coordinate = origin
                        case "center": coordinate = origin + extent / 2
                        case end: coordinate = origin + extent
                        default: coordinate = length(value, relative: extent).map { $0 + (value.hasSuffix("%") ? origin : 0) }
                        }
                        return coordinate.map { $0 * scale + translation - frameOrigin } ?? 0
                    }
                    let x = offset(style["refX"] ?? style["refx"], origin: local.bounds.minX, extent: local.bounds.width,
                                   start: "left", end: "right", scale: local.transform.a,
                                   translation: local.transform.tx, frameOrigin: frame.minX)
                    let y = offset(style["refY"] ?? style["refy"], origin: local.bounds.minY, extent: local.bounds.height,
                                   start: "top", end: "bottom", scale: local.transform.d,
                                   translation: local.transform.ty, frameOrigin: frame.minY)
                    map = CGAffineTransform(translationX: -x, y: -y).concatenating(map)
                }
                if rootViewport != nil, map.isIdentity {
                    clip = clip.intersection(frame)
                } else if rootViewport != nil || !["visible", "auto", "initial", "unset"].contains(style["overflow"] ?? "hidden") {
                    // The viewport clip is in the parent space, before the viewBox fits the artwork.
                    var frameTransform = map
                    viewportClip = CGPath(rect: frame, transform: &frameTransform)
                }
                viewBox = local.bounds
                map = local.transform.concatenating(map)
                let determinant = map.a * map.d - map.b * map.c
                guard determinant.isFinite, determinant != 0,
                      [map.a, map.b, map.c, map.d, map.tx, map.ty].allSatisfy(\.isFinite) else { return [] }
            }
            let viewport = viewBox.size
            let usesObjectBounds = clips.usesObjectBounds(style["clip-path"]) || masks.needsObjectBounds(style)
                || ReaderEPUBSVGFilters.usesFilter(style["filter"])
            let retainGeometry = needsGeometry || usesObjectBounds
            func finish(_ content: [Layer], in clipSpace: CGAffineTransform) throws -> [Layer] {
                var layers = content
                var groupClip = viewportClip
                let objectBounds: CGRect
                var strokeBounds: CGRect = .null
                if usesObjectBounds {
                    let local = clipSpace.inverted()
                    objectBounds = layers.compactMap(\.objectGeometry).reduce(CGRect.null) { bounds, shape in
                        bounds.union(ReaderEPUBSVGClips.map(shape.path, through: shape.transform.concatenating(local)).boundingBoxOfPath)
                    }
                    strokeBounds = objectBounds
                    for layer in layers {
                        if case .vector(let vector) = layer.content, let stroke = vector.stroke?.path {
                            strokeBounds = strokeBounds.union(ReaderEPUBSVGClips.map(stroke, through: local).boundingBoxOfPath)
                        }
                    }
                } else {
                    objectBounds = .null
                }
                let clipGeometry = ReaderEPUBMaskImage.Geometry.svg(fill: objectBounds, stroke: strokeBounds, viewport: viewBox)
                if let source = style["clip-path"], source != "none",
                   let path = try clipPath(for: source, bounds: objectBounds, viewport: viewport,
                                           transform: clipSpace, geometry: clipGeometry, em: filterStyle(for: element).em,
                                           rightToLeft: style["direction"] == "rtl", resources: resources) {
                    groupClip = groupClip.map { $0.intersection(path) } ?? path
                }
                if let path = groupClip {
                    for index in layers.indices {
                        layers[index].intersectClip(path)
                    }
                }
                if instance == nil, ReaderEPUBFixedPage.isGraphicFragment(element), resources.recordsAnchor(for: element) {
                    for index in layers.indices { layers[index].anchorPaths.append(element.path) }
                }
                if instance == nil, !staticResource, resources.accessibilityArtworkPaths.contains(element.path) {
                    for index in layers.indices { layers[index].accessibilityArtworkPaths.append(element.path) }
                }
                if !visible, !layers.contains(where: \.svgVisible) { return layers }
                let geometry = ReaderEPUBMaskImage.Geometry.svg(fill: objectBounds, stroke: strokeBounds,
                                                                viewport: CGRect(origin: .zero, size: viewport))
                let groupMask = try svgMask(style, bounds: objectBounds, geometry: geometry, viewport: viewport, transform: clipSpace,
                                            clip: clip, resources: resources, chain: resourceChain)
                let filter: ReaderEPUBSVGFilters.Plan?
                if ReaderEPUBSVGFilters.usesFilter(style["filter"]) {
                    let local = clipSpace.inverted()
                    let ink = layers.reduce(strokeBounds) { bounds, layer in
                        bounds.union(layer.filterInkBounds.applying(local))
                    }
                    let filterStyle = filterStyle(for: element)
                    filter = try filters.plan(for: style["filter"], bounds: objectBounds, ink: ink, viewport: viewport,
                                          transform: clipSpace, clip: clip, em: filterStyle.em, color: filterStyle.color) { image, frame, viewport, map in
                        try filterArtwork(image, in: frame, viewport: viewport, transform: map,
                                          owner: element, resources: resources, chain: resourceChain)
                    }
                } else { filter = nil }
                let compositedByBox = rootViewport?.compositedByBox == true
                let blend = compositedByBox ? .normal : ReaderEPUBCSS.blendMode(style["mix-blend-mode"]) ?? .normal
                let isolates = !compositedByBox && style["isolation"]?.lowercased() == "isolate"
                Layer.composite(compositedByBox ? 1 : opacity, clip: groupClip, mask: groupMask, filter: filter, blendMode: blend,
                                isolate: isolates, layers: &layers, in: layers.indices)
                return layers
            }
            if let geometry, let containerGeometry {
                geometry.fill.addPath(containerGeometry.fill, transform: map)
                geometry.stroke.addPath(containerGeometry.stroke, transform: map)
                return []
            }
            if element.name == "use" {
                guard let use = try use ?? referencedInstance() else { return [] }
                let position = use.translation.concatenating(map)
                let content = try use.render(position, clip, retainGeometry, geometry)
                if geometry != nil { return [] }
                return try finish(content, in: position)
            }
            if let geometry {
                if let textGeometry {
                    try textLayout.appendGeometry(of: textGeometry, in: viewport, transform: map, to: geometry)
                } else if let frame = embeddedFrame ?? imageFrame {
                    geometry.fill.addRect(frame, transform: map)
                } else if let vector = svgShape(element, viewport: viewport, attributes: style) {
                    geometry.fill.addPath(vector, transform: map)
                    if geometry.includesStroke, let stroke = strokeOutline(vector, style: style, transform: map,
                        viewport: viewport, em: em, includesDashPattern: false) {
                        geometry.stroke.addPath(stroke.path, transform: stroke.inHostSpace ? .identity : map)
                    }
                } else {
                    _ = try childLayers(transform: map, clip: clip, view: viewBox, needsGeometry: false, measuring: geometry)
                }
                return []
            }
            if isTextRoot {
                var layers = try textLayout.layers(for: element, style: style, transform: map, clip: clip, link: link,
                                                  viewport: viewport, viewBox: viewBox, opacity: opacity, instance: typography,
                                                  instanceRoot: instance?.root,
                                                  instanceVariables: instance?.variables ?? [:]) { value, color, bounds, ink, opacity in
                    try resolveSVGPaint(value, color: color, bounds: bounds, ink: ink, opacity: opacity, viewport: viewBox,
                                        transform: map, resources: resources, chain: resourceChain, contextPaint: contextPaint,
                                        inheritedScope: instance?.paintScopes[value])
                }
                if retainGeometry || instance != nil {
                    for index in layers.indices {
                        guard case .positionedText(let positioned) = layers[index].content else { continue }
                        let (cell, transform) = positioned.cellOutline
                        if retainGeometry { layers[index].objectGeometry = (cell, transform) }
                        if instance != nil {
                            layers[index].content = .graphicText(positioned, cell: ReaderEPUBSVGClips.map(cell, through: transform))
                        }
                    }
                }
                return try finish(layers, in: map)
            }
            if element.name == "foreignobject" {
                guard let frame = embeddedFrame, !frame.isEmpty else { return [] }
                let local = CGRect(origin: .zero, size: frame.size)
                var transform = CGAffineTransform(translationX: frame.minX, y: frame.minY).concatenating(map)
                let transformedFrame = CGPath(rect: local, transform: &transform)
                let clipsContents = style["overflow"] != "visible"
                if clipsContents {
                    viewportClip = viewportClip.map { $0.intersection(transformedFrame) } ?? transformedFrame
                }
                let localClip = clipsContents ? local : clip.applying(transform.inverted())
                guard !localClip.isEmpty else { return [] }
                let composer = Composer(textLayout: textLayout, children: children, size: frame.size, gradients: gradients,
                                        patterns: patterns, markers: markers, clips: clips, masks: masks, filters: filters,
                                        staticResource: staticResource)
                let content = try composer.box(element, flow: local, containing: local, clip: localClip, link: link,
                                               resources: resources, parentOpacity: opacity, embeddedRoot: true).layers
                let ink = content.reduce(CGRect.null) { $0.union($1.paintBounds) }
                let embedded = Embedded(transform: transform, bounds: ink, selectable: instance == nil && visible, layers: content)
                var layer = Layer(content: .embedded(embedded), clip: clip, link: link)
                layer.svgVisible = visible
                layer.pointerRegion = events.admits(visible: visible)
                    ? .paths(fill: transformedFrame, rule: .winding) : .excluded
                if retainGeometry { layer.objectGeometry = (CGPath(rect: frame, transform: nil), map) }
                return try finish([layer], in: map)
            }
            if element.name == "image" {
                guard !staticResource, let viewport = imageFrame else { return [] }
                guard let ref = element.image, let natural = naturalImageSize else {
                    let labels = children[element.path, default: []].filter { ["title", "desc"].contains($0.name) }
                        .map { source.substring(with: NSRange($0.range)) }.compactMap(Self.normalizedLabel)
                    let value = element.attributes["aria-label"].flatMap(Self.normalizedLabel) ?? labels.first
                    guard let value, var alternate = Self.alternativeLayer(resources.alternativeText(value, element.range.lowerBound),
                        rect: viewport, transform: map, clip: clip, link: link) else { return [] }
                    alternate.svgVisible = visible
                    alternate.pointerRegion = events.admits(visible: visible) ? .content : .excluded
                    if retainGeometry { alternate.objectGeometry = (CGPath(rect: viewport, transform: nil), map) }
                    return try finish([alternate], in: map)
                }
                let fit = style["object-fit"]
                let position = style["object-position"]
                let drawing: CGRect
                if fit != nil || position != nil {
                    let intrinsic = resources.intrinsicSize(of: ref, natural: natural)
                    let concrete = placeImage(intrinsic, in: viewport, fit: fit, position: position,
                                              em: filterStyle(for: element).em, viewport: resources.pageViewport,
                                              rightToLeft: style["direction"] == "rtl")
                    drawing = intrinsic.ratio.map { fitSVG(CGSize(width: $0, height: 1), into: concrete,
                                                           attributes: element.attributes) } ?? concrete
                } else {
                    drawing = resources.svgImageHasAspectRatio(ref)
                        ? fitSVG(natural, into: viewport, attributes: element.attributes) : viewport
                }
                let localClip = style["overflow"] == "visible" ? nil : viewport
                let image = PositionedImage(reference: ref, rect: drawing, transform: map, clip: localClip,
                                            sampling: ReaderEPUBImageSampling.resolve(style["image-rendering"]) ?? .auto)
                var layer = Layer(content: .positionedImage(image), clip: clip, link: link)
                layer.svgVisible = visible
                if !events.admits(visible: visible) {
                    layer.pointerRegion = .excluded
                } else if events == .boundingBox {
                    layer.pointerRegion = .paths(fill: ReaderEPUBSVGClips.map(CGPath(rect: viewport, transform: nil), through: map),
                                                 rule: .winding)
                } else {
                    layer.pointerRegion = .content
                }
                if retainGeometry { layer.objectGeometry = (CGPath(rect: viewport, transform: nil), map) }
                return try finish([layer], in: map)
            }
            let definitions = ReaderEPUBSVGMarkers.properties.compactMap { key in
                markers.definition(for: style[key]).map { (key, $0) }
            }
            let markerPath = definitions.isEmpty ? nil : ReaderEPUBSVGMarkers.Path()
            let vector = svgShape(element, viewport: viewport, attributes: style, markers: markerPath)
            var layers: [Layer] = []
            if let vector, !vector.isEmpty || markerPath != nil {
                let bounds = vector.boundingBoxOfPath
                func source(_ key: String, ink: CGRect, opacity: CGFloat, chain: Set<ReaderEPUBReference>) throws -> Vector.Paint.Source? {
                    guard let value = style[key] else { return nil }
                    return try resolveSVGPaint(value, color: style["color"], bounds: bounds, ink: ink,
                                               opacity: opacity, viewport: viewBox, transform: map, resources: resources,
                                               chain: chain, contextPaint: contextPaint, inheritedScope: instance?.paintScopes[value])
                }
                let (drawing, region) = try svgVector(vector, style: style, transform: map, viewport: viewport,
                                                      visible: visible, events: events) { key, ink, opacity in
                    try source(key, ink: ink, opacity: opacity, chain: resourceChain)
                }
                var painting = drawing
                if let markerPath {
                    let determinant = map.a * map.d - map.b * map.c
                    if determinant.isFinite, determinant != 0 {
                        let inverse = map.inverted()
                        let width = strokeWidth(style, viewport: viewport)
                        var artwork: [Layer] = []
                        for vertex in markerPath.vertices() {
                            guard let definition = definitions.first(where: { $0.0 == vertex.property })?.1 else { continue }
                            artwork += try marker(definition, at: vertex, width: width, viewport: viewport, transform: map,
                                                  nonScalingStroke: style["vector-effect"] == "non-scaling-stroke",
                                                  clip: clip, resources: resources, chain: resourceChain) { key, ink, opacity, chain in
                                try source(key, ink: ink.applying(inverse), opacity: opacity, chain: chain)
                            }
                        }
                        let markerBounds = artwork.reduce(CGRect.null) { $0.union($1.paintBounds) }
                        if !markerBounds.isEmpty {
                            painting.markers = artwork
                            painting.markerBounds = markerBounds
                        }
                    }
                }
                var layer = Layer(content: .vector(painting), clip: clip, link: link)
                layer.svgVisible = visible
                layer.pointerRegion = region
                if retainGeometry { layer.objectGeometry = (vector, map) }
                layers.append(layer)
            }
            layers += try childLayers(transform: map, clip: clip, view: viewBox, needsGeometry: retainGeometry)
            return try finish(layers, in: map)
        }

        fileprivate static func isTransformGroup(_ element: ReaderEPUBChapter.Element) -> Bool {
            element.name == "g" || element.name == "a"
        }

        private func marker(_ definition: ReaderEPUBSVGMarkers.Definition, at vertex: ReaderEPUBSVGMarkers.Vertex,
                            width: CGFloat, viewport: CGSize, transform: CGAffineTransform, nonScalingStroke: Bool, clip: CGRect,
                            resources: Resources, chain: Set<ReaderEPUBReference>, contextPaint: @escaping ContextPaint) throws -> [Layer] {
            guard chain.count < 32, !chain.contains(definition.reference),
                  let size = definition.size(in: viewport),
                  let position = definition.transform(for: vertex, strokeWidth: width, into: transform,
                                                      nonScalingStroke: nonScalingStroke) else { return [] }
            let frame = CGRect(origin: .zero, size: size)
            guard let local = SVGViewport(definition.element, frame: frame, stretchesViewBox: false),
                  let origin = definition.origin(in: local.bounds) else { return [] }
            let reference = origin.applying(local.transform)
            var map = CGAffineTransform(translationX: -reference.x, y: -reference.y)
                .concatenating(position)
            let overflow = definition.style["overflow"] ?? "hidden"
            let pathClip = overflow == "visible" ? nil : CGPath(rect: frame, transform: &map)
            let bounds = clip.intersection(pathClip?.boundingBoxOfPath ?? clip)
            guard !bounds.isEmpty else { return [] }
            let composer = definition.reference.path == textLayout.chapter.reference.path
                ? self : try resources.resourceComposer(definition.scope)
            let inherited = ReaderEPUBSVGMasks.inheritedPaint(for: definition.element, in: definition.scope, keys: svgInheritedStyles)
            return try composer.svgNode(definition.element, transform: local.transform.concatenating(map), clip: bounds,
                inherited: inherited, link: nil, viewport: local.bounds.size, resources: resources,
                resourceChain: chain.union([definition.reference]), parentViewBox: local.bounds,
                isMarkerSource: true, markerClip: pathClip, contextPaint: contextPaint)
        }

        private func resolveSVGPaint(_ value: String, color currentColor: String?, bounds: CGRect, ink: CGRect,
                                     opacity: CGFloat, viewport: CGRect, transform: CGAffineTransform, resources: Resources,
                                     chain: Set<ReaderEPUBReference>, contextPaint: ContextPaint?,
                                     inheritedScope: PaintScope? = nil) throws -> Vector.Paint.Source? {
            if let inheritedScope {
                return try inheritedScope.composer.resolveSVGPaint(inheritedScope.value, color: currentColor, bounds: bounds,
                    ink: ink, opacity: opacity, viewport: viewport, transform: transform, resources: resources,
                    chain: chain, contextPaint: contextPaint)
            }
            var paint = value
            if let address = ReaderEPUBCSS.address(in: value[...]) {
                if let source = try patternPaint(for: address.url, bounds: bounds, viewport: viewport, transform: transform,
                                                 opacity: opacity, resources: resources, chain: chain)
                    ?? gradients.paint(for: address.url, bounds: bounds, paintBounds: ink, viewport: viewport.size,
                                       opacity: opacity, transform: transform) {
                    return source
                }
                paint = address.rest.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if paint == "context-fill" || paint == "context-stroke" {
                return try contextPaint?(String(paint.dropFirst("context-".count)), ink.applying(transform), opacity, chain)
            }
            let value = ReaderEPUBCSSColor.isCurrent(paint) ? currentColor ?? "black" : paint
            guard let color = ReaderEPUBCSSColor.resolve(value) else { return nil }
            return .color(color.copy(alpha: color.alpha * opacity) ?? color)
        }

        private func patternPaint(for address: String, bounds: CGRect, viewport: CGRect, transform: CGAffineTransform,
                                  opacity: CGFloat, resources: Resources, chain: Set<ReaderEPUBReference>) throws -> Vector.Paint.Source? {
            guard let definition = patterns.definition(for: address, inheritedKeys: svgInheritedStyles, chain: chain) else { return nil }
            guard let tile = definition.tile(in: bounds, viewport: viewport), opacity > 0 else { return .empty }
            let canvas = CGRect(origin: .zero, size: tile.rect.size)
            let contentTransform: CGAffineTransform
            if let viewBox = definition.viewBox {
                guard let viewport = SVGViewport(viewBox, frame: canvas, attributes: definition.attributes) else { return .empty }
                contentTransform = viewport.transform
            } else { contentTransform = tile.contentTransform }
            let composer = definition.scope.chapter.reference.path == textLayout.chapter.reference.path
                ? self : try resources.resourceComposer(definition.scope)
            var layers: [Layer] = []
            for child in definition.scope.children[definition.source.path, default: []] {
                layers += try composer.svgNode(child, transform: contentTransform, clip: canvas, inherited: definition.inherited, link: nil,
                    viewport: tile.contentViewport.size, resources: resources, resourceChain: definition.visited, parentViewBox: tile.contentViewport)
            }
            guard !layers.isEmpty else { return .empty }
            return .pattern(.init(rect: tile.rect, transform: tile.transform.concatenating(transform), layers: layers, opacity: opacity))
        }

        private func filterArtwork(_ input: ReaderEPUBSVGFilters.ImageReference, in frame: CGRect, viewport: CGSize,
                                   transform: CGAffineTransform, owner: ReaderEPUBChapter.Element, resources: Resources,
                                   chain: Set<ReaderEPUBReference>) throws -> ReaderEPUBSVGFilters.ImageArtwork? {
            let path = input.origin.chapter.reference.path
            guard let reference = resources.imageReference(input.href, path) ?? ReaderEPUBReference(href: input.href, from: path)
            else { return nil }
            let externalView = reference.fragment != nil && reference.path != path
                && reference.path != textLayout.chapter.reference.path && textLayout.svgResources?.isImageView(reference) == true
            if reference.fragment == nil || externalView {
                guard let size = resources.imageSize(reference), size.width > 0, size.height > 0 else { return nil }
                let attributes = input.aspectRatio.map { ["preserveAspectRatio": $0] } ?? [:]
                let fitted = resources.svgImageHasAspectRatio(reference) ? fitSVG(size, into: frame, attributes: attributes) : frame
                return .resource(reference, fitted)
            }
            guard let fragment = reference.fragment else { return nil }
            let scope: ReaderEPUBSVGResources.Scope
            if reference.path == path {
                scope = input.origin
            } else if let document = try? textLayout.svgResources?.document(for: reference) {
                scope = document.scope
            } else { return nil }
            let local = reference.path == textLayout.chapter.reference.path
            guard chain.count < 32, !chain.contains(reference),
                  let target = scope.chapter.element(withFragment: fragment),
                  target.namespace == ReaderEPUBMarkup.svgNamespace,
                  svgShapeNames.contains(target.name) || ["svg", "symbol", "g", "a", "image", "text", "use", "foreignobject"].contains(target.name),
                  !local || !owner.path.starts(with: target.path) else { return nil }
            var visited = chain
            if let id = owner.id { visited.insert(ReaderEPUBReference(path: textLayout.chapter.reference.path, fragment: id)) }
            visited.insert(reference)
            let composer = local ? self : try resources.resourceComposer(scope)
            let inherited = ReaderEPUBSVGMasks.inheritedPaint(for: target, in: scope, keys: svgInheritedStyles)
            let instance: UseInstance?
            if target.name == "symbol" || target.name == "svg" {
                let ancestors = (0..<target.path.count).compactMap { depth -> ReaderEPUBTypography.SVGAncestor? in
                    guard let ancestor = scope.chapter.element(at: Array(target.path.prefix(depth))) else { return nil }
                    return (ancestor, scope.css.svgDeclarations(for: ancestor))
                }
                instance = UseInstance(root: target.path, ancestors: ancestors, frame: frame.applying(transform.inverted()),
                                       nonScalingStroke: false, paintScopes: [:], variables: [:])
            } else { instance = nil }
            let layers = try composer.svgNode(target, transform: transform, clip: frame, inherited: inherited, link: nil,
                                              viewport: viewport, resources: resources, resourceChain: visited, instance: instance)
            guard !layers.isEmpty else { return nil }
            return .fragment(layers, composer.setter)
        }

        private func clipPath(for value: String, bounds: CGRect, viewport: CGSize, transform: CGAffineTransform,
                              geometry: ReaderEPUBMaskImage.Geometry, margin: CGRect? = nil, em: CGFloat,
                              rightToLeft: Bool, resources: Resources) throws -> CGPath? {
            let coordinates = ReaderEPUBClipCoordinates(pageViewport: resources.pageViewport, em: em, rightToLeft: rightToLeft)
            return try clips.path(for: value, bounds: bounds, viewport: viewport, transform: transform,
                                  geometry: geometry, margin: margin, coordinates: coordinates) { scope, text, instance, style, viewport in
                try resources.clipTextLayout(scope).clipGeometry(for: text, instance: instance, style: style, viewport: viewport)
            }
        }

        private func svgMask(_ style: [String: String], bounds: CGRect, geometry: ReaderEPUBMaskImage.Geometry,
                             viewport: CGSize, transform: CGAffineTransform, clip: CGRect, em: CGFloat = 16,
                             resources: Resources, chain: Set<ReaderEPUBReference>) throws -> ReaderEPUBSVGMask? {
            guard let plans = masks.plans(for: style, objectBounds: bounds, viewport: viewport,
                                          transform: transform, visited: chain) else { return nil }
            let sources = try plans.map { entry -> ReaderEPUBSVGMask.MaskLayer in
                let plan: ReaderEPUBSVGMasks.DefinitionPlan
                switch entry.plan {
                case .svg(let definition):
                    plan = definition
                case .image(let reference, let mode, let placement, let svgIntrinsic):
                    let intrinsic = svgIntrinsic ?? resources.imageSize(reference).flatMap { size in
                        guard size.width > 0, size.height > 0 else { return nil }
                        return ReaderEPUBImageIntrinsicSize(width: size.width, height: size.height, ratio: size.width / size.height)
                    }
                    let content = intrinsic.flatMap {
                        placement.tiles(intrinsic: $0, geometry: geometry, transform: transform, visible: clip, em: em)
                    }.map { tiles in
                        ReaderEPUBSVGMask.Content(region: tiles.region, mode: mode, linearLuminance: false,
                                                  artwork: .image(tiles, reference))
                    }
                    return .init(content: content, composite: entry.composite)
                case .gradient(let gradient, let mode, let placement, let color):
                    let content = placement.tiles(intrinsic: nil, geometry: geometry, transform: transform, visible: clip, em: em)
                        .map { tiles in
                            ReaderEPUBSVGMask.Content(region: tiles.region, mode: mode, linearLuminance: false,
                                                      artwork: .gradient(tiles, gradient, color, em: em))
                        }
                    return .init(content: content, composite: entry.composite)
                case nil:
                    return .init(content: nil, composite: entry.composite)
                }
                let drawingClip = plan.region.boundingBoxOfPath.intersection(clip)
                guard !drawingClip.isEmpty else { return .init(content: nil, composite: entry.composite) }
                let composer = if plan.scope.chapter.reference.path == textLayout.chapter.reference.path {
                    self
                } else { try resources.resourceComposer(plan.scope) }
                var layers = try composer.svgNode(plan.element, transform: plan.transform, clip: drawingClip,
                    inherited: ReaderEPUBSVGMasks.inheritedPaint(for: plan.element, in: plan.scope, keys: svgInheritedStyles),
                    link: nil, viewport: plan.viewport, resources: resources, resourceChain: chain.union([plan.reference]), isMaskSource: true)
                for index in layers.indices {
                    layers[index].objectGeometry = nil
                    layers[index].anchorPaths = []
                }
                let content = ReaderEPUBSVGMask.Content(region: plan.region, mode: plan.mode, linearLuminance: plan.linearLuminance,
                                                        artwork: .svg(layers))
                return .init(content: content, composite: entry.composite)
            }
            return ReaderEPUBSVGMask(sources: sources)
        }
    }

    private struct SVGTextLayout {
        typealias PaintResolver = (String, String?, CGRect, CGRect, CGFloat) throws -> Vector.Paint.Source?
        let chapter: ReaderEPUBChapter
        let css: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]
        let text: NSAttributedString
        let source: NSString
        let definitionText: NSAttributedString
        let definitionSource: NSString
        let setter: CTFramesetter
        let definitionTypesetter: CTTypesetter?
        let svgTextInstance: ReaderEPUBTypography.SVGTextInstance
        let layoutRange: (Range<Int>) -> Range<Int>
        let svgResources: ReaderEPUBSVGResources?
        private let bitmapClips = BitmapGlyphClips()

        init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [ReaderEPUBChapter.Element]],
             text: NSAttributedString, definitionText: NSAttributedString,
             svgTextInstance: @escaping ReaderEPUBTypography.SVGTextInstance,
             layoutRange: @escaping (Range<Int>) -> Range<Int>, svgResources: ReaderEPUBSVGResources?) {
            self.chapter = chapter
            self.css = css
            self.children = children
            self.text = text
            source = chapter.text.string as NSString
            self.definitionText = definitionText
            definitionSource = definitionText.string as NSString
            setter = CTFramesetterCreateWithAttributedString(text)
            definitionTypesetter = definitionText.length > 0 ? CTTypesetterCreateWithAttributedString(definitionText) : nil
            self.svgTextInstance = svgTextInstance
            self.layoutRange = layoutRange
            self.svgResources = svgResources
        }

        func clipGeometry(for element: ReaderEPUBChapter.Element, instance: ReaderEPUBTypography.SVGInstance?, style: [String: String],
                          viewport: CGSize) throws -> (outline: CGPath, cells: CGPath, referenceBox: CGRect?) {
            let outline = CGMutablePath()
            let cells = CGMutablePath()
            let variables: ReaderEPUBCSS.Variables = switch instance {
            case .clip(let host): css.computedVariables(for: host)
            case .use(_, _, let variables): variables
            case nil: [:]
            }
            let layers = try self.layers(for: element, style: style, transform: .identity, clip: .infinite, link: nil,
                                         viewport: viewport, opacity: 1, asClip: true, instance: instance,
                                         instanceRoot: instance == nil ? nil : element.path, instanceVariables: variables)
            for layer in layers where layer.svgVisible {
                let text: PositionedText
                switch layer.content {
                case .positionedText(let value), .graphicText(let value, _): text = value
                default: continue
                }
                let (path, transform) = text.cellOutline
                if let clip = layer.pathClip {
                    let glyphs = CGMutablePath()
                    try text.appendOutline(to: glyphs, bitmapClips: bitmapClips)
                    outline.addPath(glyphs.intersection(clip))
                    cells.addPath(ReaderEPUBSVGClips.map(path, through: transform).intersection(clip))
                } else {
                    try text.appendOutline(to: outline, bitmapClips: bitmapClips)
                    cells.addPath(path, transform: transform)
                }
            }
            let referenceBox = try svgObjectTransformBox(style).map { box in
                try bounds(of: layers, in: viewport, includingStroke: box == .stroke)
            }
            return (outline, cells, referenceBox)
        }

        func bounds(of layers: [Layer], in viewport: CGSize, includingStroke: Bool) throws -> CGRect {
            let geometry = SVGObjectGeometry(includesStroke: includingStroke)
            try appendGeometry(of: layers, in: viewport, transform: .identity, to: geometry)
            return geometry.bounds(includingStroke: includingStroke)
        }

        func appendGeometry(of layers: [Layer], in viewport: CGSize, transform: CGAffineTransform,
                            to geometry: SVGObjectGeometry) throws {
            let paint = ReaderEPUBTypography.svgPaint.rawValue
            for layer in layers {
                try Task.checkCancellation()
                guard case .positionedText(let text) = layer.content else { continue }
                let (cell, map) = text.cellOutline
                geometry.fill.addPath(cell, transform: map.concatenating(transform))
                guard geometry.includesStroke else { continue }
                try text.glyphOutlines(where: { ($0[paint] as? [String: String])?["stroke"] != nil }) { path, attributes in
                    guard let style = attributes[paint] as? [String: String],
                          let value = attributes[kCTFontAttributeName] else { return }
                    let em = CTFontGetSize(value as! CTFont)
                    if let outline = strokeOutline(text.warp?.outline(path) ?? path, style: style, transform: transform,
                        viewport: viewport, em: em, includesDashPattern: false) {
                        geometry.stroke.addPath(outline.path, transform: outline.inHostSpace ? .identity : transform)
                    }
                }
            }
        }

        func layers(for element: ReaderEPUBChapter.Element, style: [String: String], transform: CGAffineTransform,
                    clip: CGRect, link: ReaderEPUBChapter.Link?, viewport: CGSize, viewBox: CGRect? = nil,
                    opacity: CGFloat, asClip: Bool = false,
                    instance: ReaderEPUBTypography.SVGInstance? = nil, instanceRoot: [Int]? = nil,
                    instanceVariables: ReaderEPUBCSS.Variables = [:], resolvePaint: PaintResolver? = nil) throws -> [Layer] {
            let determinant = transform.a * transform.d - transform.b * transform.c
            let inDefinition = element.svgDefinitionRange != nil
            let sourceRange = element.svgDefinitionRange ?? element.range
            guard !sourceRange.isEmpty, determinant.isFinite, determinant != 0 else { return [] }
            let cloned = try instance.flatMap { try svgTextInstance($0, element, .original) }
            if instance != nil, cloned == nil { return [] }
            let text = cloned ?? (inDefinition ? definitionText : self.text)
            let source = inDefinition ? definitionSource : self.source
            let layoutRange: (Range<Int>) -> Range<Int>
            let typesetter: CTTypesetter
            if let cloned {
                layoutRange = { ($0.lowerBound - sourceRange.lowerBound)..<($0.upperBound - sourceRange.lowerBound) }
                typesetter = CTTypesetterCreateWithAttributedString(cloned)
            } else {
                layoutRange = inDefinition ? { $0 } : self.layoutRange
                guard let original = inDefinition ? definitionTypesetter : CTFramesetterGetTypesetter(setter) else { return [] }
                typesetter = original
            }
            let sourceText = inDefinition ? chapter.svgDefinitionText : chapter.text
            func authoredRange(_ range: Range<Int>, for node: ReaderEPUBChapter.Element) -> Range<Int> {
                func ownsSpace(at offset: Int) -> Bool {
                    sourceText.sourcePoint(at: offset, affinity: .after)?.path.starts(with: node.path) == true
                }
                var start = range.lowerBound
                var end = range.upperBound
                // A collapsed space can be emitted while reading the next tspan. Its SVG position
                // still belongs to the first source text chunk that supplied the space.
                if sourceText.collapsedSpaces.contains(start), !ownsSpace(at: start) { start += 1 }
                if sourceText.collapsedSpaces.contains(end), ownsSpace(at: end) { end += 1 }
                return (start..<max(start, end)).clamped(to: sourceRange)
            }
            var positions: [(offset: Int, style: [String: String])] = [(sourceRange.lowerBound, style)]
            var nodes = [(element, sourceRange, style)]
            var opacitySpans: [(range: Range<Int>, opacity: CGFloat)] = []
            func collect(_ parent: ReaderEPUBChapter.Element, style: [String: String], opacity: CGFloat) throws {
                try Task.checkCancellation()
                for child in children[parent.path, default: []] {
                    let extracted = inDefinition ? child.svgDefinitionRange ?? 0..<0 : child.range
                    let range = authoredRange(extracted, for: child)
                    guard !range.isEmpty || ReaderEPUBMarkup.svgFlowBlocks.contains(child.name) else { continue }
                    let inherited = style.filter { svgInheritedStyles.contains($0.key) }
                    let declarations = css.svgDeclarations(for: child, instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    let values = svgProperties(child, css: declarations, inherited: inherited)
                    nodes.append((child, range, values))
                    let childOpacity = svgOpacity(values["opacity"], inheriting: opacity) ?? 1
                    if !asClip, childOpacity < 1 { opacitySpans.append((layoutRange(range), childOpacity)) }
                    if svgCoordinates.contains(where: { values[$0] != nil }) {
                        let start = range.lowerBound
                        if positions.last?.offset == start {
                            positions[positions.count - 1].style.merge(values) { _, new in new }
                        } else {
                            positions.append((start, values))
                        }
                    }
                    try collect(child, style: values, opacity: childOpacity)
                }
            }
            try collect(element, style: style, opacity: opacity)
            let paint = asClip || !nodes.contains {
                isSVGPaintReference($0.2["fill"]) || $0.2["stroke"].map { $0 != "none" } == true
            } ? nil : resolvePaint
            let styledRange = layoutRange(sourceRange)
            let mode = ReaderEPUBTypography.svgWritingMode(in: text, at: styledRange.lowerBound)
            let multiline = source.range(of: "\n", options: [], range: NSRange(sourceRange)).location != NSNotFound
            let box = viewBox ?? CGRect(origin: .zero, size: viewport)
            var wrapping: InlineWrap?
            var shape: ShapeFlow?
            if styledRange.lowerBound < text.length,
               !nodes.contains(where: { $0.0.name == "textpath" }) {
                let font = text.attribute(.init(kCTFontAttributeName as String), at: styledRange.lowerBound, effectiveRange: nil)
                let em = font.map { CTFontGetSize($0 as! CTFont) } ?? 16
                if element.name == "flowroot" {
                    let areas = try legacyFlowAreas(for: element, style: style, view: box, em: em,
                                                    instanceRoot: instanceRoot, instanceVariables: instanceVariables)
                    shape = ShapeFlow(areas: areas, alignment: FlowAlignment(style, mode: mode))
                } else {
                    shape = try shapeFlow(style, view: box, em: em, mode: mode)
                }
                if shape == nil, let value = style["inline-size"] {
                    wrapping = InlineWrap(value, style: style, mode: mode, viewport: box.size, em: em)
                }
            }
            var shiftedBaseline = false
            var hasInteractionStyles = false
            if styledRange.upperBound <= text.length {
                text.enumerateAttributes(in: NSRange(styledRange)) { attributes, _, stop in
                    shiftedBaseline = shiftedBaseline || (attributes[ReaderEPUBTypography.svgBaselineOffset] as? CGFloat ?? 0) != 0
                    hasInteractionStyles = hasInteractionStyles || attributes[ReaderEPUBTypography.svgPointerDisabled] as? Bool == true
                        || attributes[ReaderEPUBTypography.svgHidden] as? Bool == true
                    if shiftedBaseline && hasInteractionStyles { stop.pointee = true }
                }
            }
            if wrapping != nil || shape != nil || mode != .horizontal || multiline || shiftedBaseline || hasInteractionStyles
                || !opacitySpans.isEmpty || nodes.contains(where: { node, _, values in
                node.name == "textpath" || values["rotate"] != nil || textLength(values) != nil
                    || svgCoordinates.contains { textList(values[$0]).count > 1 }
            }) {
                let ellipsis = wrapping?.ellipsizes == true ? try svgTextInstance(instance, element, .ellipsis) : nil
                let (positioned, chunks, inlineClip, markers) = try svgPositionedClusters(in: sourceRange, nodes: nodes, typesetter: typesetter,
                                                                   source: source, text: text, layoutRange: layoutRange,
                                                                   transform: transform, clip: clip, link: link,
                                                                   viewBox: box, mode: mode, wrapping: wrapping, shape: shape, ellipsis: ellipsis,
                                                                   bitmapClips: asClip ? bitmapClips : nil)
                var layers = positioned
                var opacityRanges: [(Range<Int>, CGFloat)] = []
                if !opacitySpans.isEmpty {
                    let offsets = layers.map { layer in
                        if case .positionedText(let text) = layer.content { return text.cluster?.range.lowerBound ?? Int.max }
                        return Int.max
                    }
                    func layerIndex(at offset: Int) -> Int {
                        var lower = 0
                        var upper = offsets.count
                        while lower < upper {
                            let middle = (lower + upper) / 2
                            if offsets[middle] < offset { lower = middle + 1 }
                            else { upper = middle }
                        }
                        return lower
                    }
                    opacityRanges = opacitySpans.reversed().map {
                        (layerIndex(at: $0.range.lowerBound)..<layerIndex(at: $0.range.upperBound), $0.opacity)
                    }
                }
                let firstMarker = layers.count
                layers += markers.map { marker in
                    var layer = Layer(content: .positionedText(marker.text), clip: clip, link: link)
                    if instance == nil, !inDefinition, !asClip { layer.elidedText = marker.hidden }
                    return layer
                }
                setTextInteraction(in: &layers)
                if let paint {
                    let boundaries = Set(opacityRanges.flatMap { [$0.0.lowerBound, $0.0.upperBound] })
                    let paintChunks = firstMarker == layers.count ? chunks : chunks + [firstMarker..<layers.count]
                    try addPaints(to: &layers, chunks: paintChunks, viewport: viewport, transform: transform,
                                  splitAt: boundaries, resolve: paint)
                }
                for (range, opacity) in opacityRanges { Layer.composite(opacity, layers: &layers, in: range) }
                for index in firstMarker..<layers.count {
                    guard case .positionedText(let marker) = layers[index].content else { continue }
                    let (cell, map) = marker.cellOutline
                    layers[index].content = .graphicText(marker, cell: ReaderEPUBSVGClips.map(cell, through: map))
                }
                if let inlineClip { Layer.clip(&layers, to: inlineClip) }
                return layers
            }

            var layers: [Layer] = []
            var chunk: [PositionedText] = []
            var chunks: [Range<Int>] = []
            var cursor = CGPoint.zero
            var initialX: CGFloat = 0
            var anchor: CGFloat = 0
            var rightToLeft = false
            func finishChunk() {
                let start = layers.count
                let offset = (cursor.x - initialX) * anchor
                for var text in chunk {
                    text.baseline.x -= offset
                    layers.append(Layer(content: .positionedText(text), clip: clip, link: link))
                }
                if paint != nil, start < layers.count { chunks.append(start..<layers.count) }
                chunk.removeAll(keepingCapacity: true)
            }
            for (index, position) in positions.enumerated() {
                try Task.checkCancellation()
                let limit = index + 1 < positions.count ? positions[index + 1].offset : sourceRange.upperBound
                let range = layoutRange(position.offset..<limit)
                guard !range.isEmpty, range.upperBound <= text.length else { continue }
                let value = text.attribute(.init(kCTFontAttributeName as String), at: range.lowerBound, effectiveRange: nil)
                let em = value.map { CTFontGetSize($0 as! CTFont) } ?? 16
                let attributes = position.style
                let x = length(attributes["x"], relative: viewport.width, em: em)
                let y = length(attributes["y"], relative: viewport.height, em: em)
                let dx = length(attributes["dx"], relative: viewport.width, em: em) ?? 0
                let dy = length(attributes["dy"], relative: viewport.height, em: em) ?? 0
                if index == 0 || x != nil || y != nil {
                    finishChunk()
                    cursor = CGPoint(x: (x ?? cursor.x) + dx, y: (y ?? cursor.y) + dy)
                    initialX = cursor.x
                    anchor = switch attributes["text-anchor"] {
                    case "middle": 0.5
                    case "end": 1
                    default: 0
                    }
                    rightToLeft = attributes["direction"] == "rtl"
                } else {
                    cursor.x += dx
                    cursor.y += dy
                }
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
                let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                guard advance.isFinite else { continue }
                let baseline = CGPoint(x: rightToLeft ? cursor.x - advance : cursor.x, y: cursor.y)
                chunk.append(PositionedText(line: line, baseline: baseline, transform: transform))
                cursor.x += rightToLeft ? -advance : advance
            }
            finishChunk()
            setTextInteraction(in: &layers)
            if let paint {
                try addPaints(to: &layers, chunks: chunks, viewport: viewport, transform: transform, resolve: paint)
            }
            return layers
        }

        private func setTextInteraction(in layers: inout [Layer]) {
            for index in layers.indices {
                guard case .positionedText(let text) = layers[index].content else { continue }
                let run = text.cluster?.runs.first?.run ?? (CTLineGetGlyphRuns(text.line) as? [CTRun])?.first
                let attributes = run.map { CTRunGetAttributes($0) as NSDictionary }
                layers[index].svgVisible = attributes?[ReaderEPUBTypography.svgHidden.rawValue] as? Bool != true
                if attributes?[ReaderEPUBTypography.svgPointerDisabled.rawValue] as? Bool == true {
                    layers[index].pointerRegion = .excluded
                } else if text.warp != nil {
                    layers[index].pointerRegion = .paths(fill: text.cellOutline.0, rule: .winding)
                } else {
                    layers[index].pointerRegion = .content
                }
            }
        }

        private func addPaints(to layers: inout [Layer], chunks: [Range<Int>], viewport: CGSize,
                               transform: CGAffineTransform, splitAt boundaries: Set<Int> = [], resolve: PaintResolver) throws {
            let inverse = transform.inverted()
            // Paint servers on a tspan or textPath use the entire text element's glyph cells.
            let objectBounds = layers.reduce(CGRect.null) { bounds, layer in
                guard case .positionedText(let text) = layer.content else { return bounds }
                let (cell, map) = text.cellOutline
                return bounds.union(ReaderEPUBSVGClips.map(cell, through: map.concatenating(inverse)).boundingBoxOfPath)
            }
            for chunk in chunks {
                try addPaints(to: &layers, in: chunk, viewport: viewport, transform: transform, inverse: inverse,
                              objectBounds: objectBounds, splitAt: boundaries, resolve: resolve)
            }
        }

        private func addPaints(to layers: inout [Layer], in range: Range<Int>, viewport: CGSize,
                               transform: CGAffineTransform, inverse: CGAffineTransform, objectBounds: CGRect,
                               splitAt boundaries: Set<Int>, resolve: PaintResolver) throws {
            struct GlyphGroup {
                let style: [String: String]
                let em: CGFloat
                let outline = CGMutablePath()
                let first: Int
                var last: Int
            }
            let attribute = ReaderEPUBTypography.svgPaint.rawValue
            var groups: [GlyphGroup] = []
            var beginsGroup = true
            for index in range {
                if boundaries.contains(index) { beginsGroup = true }
                guard case .positionedText(let text) = layers[index].content else { continue }
                if !layers[index].svgVisible {
                    beginsGroup = true
                    continue
                }
                try text.glyphOutlines(where: { attributes in
                    if let style = attributes[attribute] as? [String: String], !style.isEmpty { return true }
                    beginsGroup = true
                    return false
                }) { path, attributes in
                    guard let style = attributes[attribute] as? [String: String] else { return }
                    let em = style["stroke"] != nil && style.values.contains { $0.contains("em") }
                        ? CTFontGetSize(attributes[kCTFontAttributeName] as! CTFont) : 16
                    if beginsGroup || groups.last?.style != style || groups.last?.em != em {
                        groups.append(GlyphGroup(style: style, em: em, first: index, last: index))
                        beginsGroup = false
                    }
                    let groupIndex = groups.count - 1
                    groups[groupIndex].outline.addPath(text.warp?.outline(path) ?? path, transform: inverse)
                    groups[groupIndex].last = index
                }
            }
            for group in groups where !group.outline.isEmpty {
                if let fill = group.style["fill"], let opacity = svgOpacity(group.style["fill-opacity"], inheriting: 1), opacity > 0,
                   let source = try resolve(fill, group.style["color"], objectBounds, group.outline.boundingBoxOfPath, opacity),
                   case .positionedText(var text) = layers[group.first].content {
                    let path = ReaderEPUBSVGClips.map(group.outline, through: transform)
                    text.glyphFills.append(Vector.Paint(path: path, source: source))
                    layers[group.first].content = .positionedText(text)
                }
                guard let stroke = group.style["stroke"],
                      let opacity = svgOpacity(group.style["stroke-opacity"], inheriting: 1), opacity > 0,
                      let outline = strokeOutline(group.outline, style: group.style, transform: transform,
                                                  viewport: viewport, em: group.em) else { continue }
                let ink = outline.inHostSpace
                    ? ReaderEPUBSVGClips.map(outline.path, through: inverse).boundingBoxOfPath : outline.path.boundingBoxOfPath
                guard let source = try resolve(stroke, group.style["color"], objectBounds, ink, opacity) else { continue }
                let path = outline.inHostSpace ? outline.path : ReaderEPUBSVGClips.map(outline.path, through: transform)
                let paint = Vector.Paint(path: path, source: source)
                let order = group.style["paint-order"].flatMap(Vector.PaintOperation.order) ?? Vector.PaintOperation.allCases
                let below = order.first(where: { $0 != .markers }) == .stroke
                let index = below ? group.first : group.last
                guard case .positionedText(var text) = layers[index].content else { continue }
                if below { text.strokesBelow.append(paint) }
                else { text.strokesAbove.append(paint) }
                layers[index].content = .positionedText(text)
            }
        }

        private struct TextPosition {
            let source: Range<Int>
            let layoutOffset: Int
            var x: CGFloat?
            var y: CGFloat?
            var delta = CGPoint.zero
            var angle: CGFloat = 0
            var anchor: CGFloat = 0
            var rightToLeft = false
            var path: Int?
        }

        private struct TextCluster {
            let glyphs: PositionedText.Cluster
            let line: CTLine
            let lineIndex: Int
            let blockOffset: CGFloat
            let position: TextPosition
            let carry: CGPoint
            let relativeX: CGFloat
            let baselineOffset: CGFloat
            let alignsLine: Bool
            var shift: CGFloat = 0
            var scale: CGFloat = 1

            var pivot: CGFloat { position.rightToLeft ? glyphs.bounds.maxX : glyphs.bounds.minX }
            var x: CGFloat { pivot + relativeX + shift }
            var cell: CGRect {
                let bounds = glyphs.bounds
                return CGRect(x: x + (bounds.minX - pivot) * scale, y: bounds.minY,
                              width: bounds.width * scale, height: bounds.height)
            }
        }

        private struct TextLength {
            let range: Range<Int>
            let advance: CGFloat
            let scaleGlyphs: Bool
            let rightToLeft: Bool
        }

        private struct InlineWrap {
            let width: CGFloat
            let clips: Bool
            let ellipsizes: Bool
            let anchor: CGFloat
            let rightToLeft: Bool

            init?(_ value: String, style: [String: String], mode: ReaderEPUBWritingMode, viewport: CGSize, em: CGFloat) {
                let axis = mode == .horizontal ? viewport.width : viewport.height
                let size = length(value, relative: axis, em: em)
                    ?? ReaderEPUBCSSMeasurement(value, nonnegative: true)?.resolve(relative: axis, em: em, viewport: viewport)
                guard let size, size.isFinite, size > 0, size <= 32_768 else { return nil }
                width = size
                ellipsizes = style["text-overflow"] == "ellipsis"
                clips = ellipsizes || ["hidden", "clip", "scroll", "auto"].contains(style["overflow"] ?? "")
                    || style["text-overflow"] == "clip"
                anchor = switch style["text-anchor"] {
                case "middle": 0.5
                case "end": 1
                default: 0
                }
                rightToLeft = mode == .horizontal && style["direction"] == "rtl"
            }
        }

        private struct LineRange {
            let drawing: Range<Int>
            let alignmentEnd: Int
            var origin: CGPoint? = nil
            var justificationWidth: CGFloat? = nil
            var alignment: FlowAlignment? = nil
        }

        private struct OverflowMarker {
            let text: PositionedText
            let hidden: [Range<Int>]
        }

        private struct ShapeFlow {
            let areas: [CGPath]
            let alignment: FlowAlignment
        }

        private struct FlowAlignment {
            let anchor: CGFloat
            let rightToLeft: Bool
            let justifies: Bool

            init(_ style: [String: String], mode: ReaderEPUBWritingMode) {
                let rtl = mode == .horizontal && style["direction"] == "rtl"
                let alignment = style["text-align"]
                rightToLeft = rtl
                justifies = alignment == "justify"
                anchor = switch alignment {
                case "center": 0.5
                case "left": 0
                case "right": 1
                case "end": rtl ? 0 : 1
                default: rtl ? 1 : 0
                }
            }
        }

        private struct FlowContour {
            let path: CGPath
            let edges: [(top: CGPoint, bottom: CGPoint)]

            init(_ path: CGPath) {
                self.path = path
                var edges: [(CGPoint, CGPoint)] = []
                var first: CGPoint?
                var current: CGPoint?
                func addEdge(to point: CGPoint) {
                    if let current, current != point {
                        edges.append(current.y <= point.y ? (current, point) : (point, current))
                    }
                    current = point
                }
                path.flattened(threshold: 0.01).applyWithBlock { raw in
                    let element = raw.pointee
                    switch element.type {
                    case .moveToPoint:
                        if let first { addEdge(to: first) }
                        first = element.points[0]
                        current = first
                    case .addLineToPoint: addEdge(to: element.points[0])
                    case .closeSubpath: if let first { addEdge(to: first) }
                    default: break
                    }
                }
                if let first { addEdge(to: first) }
                self.edges = edges
            }

            func spans(in band: CGRect) -> [Range<CGFloat>] {
                // Between projections of the contour edges, a vertical segment stays on the same
                // side of the boundary through the entire line band. Ignore ties at its top and bottom.
                let cuts: [Range<CGFloat>] = edges.compactMap { top, bottom in
                    guard top.y < band.maxY - 0.00001, bottom.y > band.minY + 0.00001 else { return nil }
                    if top.y == bottom.y { return min(top.x, bottom.x)..<max(top.x, bottom.x) }
                    let ratio = (bottom.x - top.x) / (bottom.y - top.y)
                    let x1 = top.x + (max(band.minY, top.y) - top.y) * ratio
                    let x2 = top.x + (min(band.maxY, bottom.y) - top.y) * ratio
                    return min(x1, x2)..<max(x1, x2)
                }.sorted { $0.lowerBound < $1.lowerBound }
                var start = band.minX
                var spans: [Range<CGFloat>] = []
                func append(to end: CGFloat) {
                    if end - start > 0.00001, path.contains(CGPoint(x: (start + end) / 2, y: band.midY)) {
                        spans.append(start..<end)
                    }
                }
                for cut in cuts {
                    append(to: min(cut.lowerBound, band.maxX))
                    start = max(start, cut.upperBound)
                }
                append(to: band.maxX)
                return spans
            }
        }

        private func shapeFlow(_ style: [String: String], view: CGRect, em: CGFloat,
                               mode: ReaderEPUBWritingMode) throws -> ShapeFlow? {
            guard let inside = style["shape-inside"], inside.utf8.count <= 16_384 else { return nil }
            let rtl = mode == .horizontal && style["direction"] == "rtl"
            let coords = ReaderEPUBClipCoordinates(pageViewport: chapter.fixedPageSize ?? view.size, em: em, rightToLeft: rtl)
            func shapes(_ value: String) -> [Substring] {
                ReaderEPUBCSS.components(value[...], separatedBy: ",").flatMap { ReaderEPUBCSS.words(in: $0) }
            }
            func outline(_ value: Substring) -> (CGPath, [String: String])? {
                if let url = ReaderEPUBCSS.address(in: value), url.rest.isEmpty {
                    guard let reference = textPathSource(url.url, in: chapter, css: css, resources: svgResources),
                          let path = svgShape(reference.element, viewport: view.size, attributes: reference.properties),
                          let map = svgTransform(reference.element, style: reference.properties, view: view,
                                                 em: em, cssTransform: reference.authoredTransform, shape: path,
                                                 pageViewport: coords.pageViewport) else { return nil }
                    let rule: CGPathFillRule = reference.properties["fill-rule"] == "evenodd" ? .evenOdd : .winding
                    return (ReaderEPUBSVGClips.map(path.normalized(using: rule), through: map), reference.properties)
                }
                guard let path = ReaderEPUBSVGClips.basicShape(String(value), in: view, coordinates: coords) else { return nil }
                return (path, [:])
            }
            func inset(_ path: CGPath, by distance: CGFloat) -> CGPath {
                guard distance != 0, !path.isEmpty else { return path }
                let edge = path.copy(strokingWithWidth: abs(distance) * 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
                return distance > 0 ? path.subtracting(edge) : path.union(edge)
            }
            var areas: [CGPath] = []
            let padding = max(0, length(style["shape-padding"], em: em) ?? 0)
            for token in shapes(inside).prefix(64) {
                try Task.checkCancellation()
                if let (path, _) = outline(token) { areas.append(inset(path, by: padding)) }
            }
            guard !areas.isEmpty else { return nil }
            var exclusions: CGPath = CGMutablePath()
            if let subtract = style["shape-subtract"], subtract.utf8.count <= 16_384 {
                for token in shapes(subtract).prefix(64) {
                    try Task.checkCancellation()
                    if let (path, properties) = outline(token) {
                        let margin = max(0, length(properties["shape-margin"] ?? style["shape-margin"], em: em) ?? 0)
                        exclusions = exclusions.union(inset(path, by: -margin))
                    }
                }
            }
            if !exclusions.isEmpty { areas = areas.map { $0.subtracting(exclusions) } }
            return ShapeFlow(areas: areas, alignment: FlowAlignment(style, mode: mode))
        }

        private func legacyFlowAreas(for element: ReaderEPUBChapter.Element, style: [String: String], view: CGRect,
                                     em: CGFloat, instanceRoot: [Int]?, instanceVariables: ReaderEPUBCSS.Variables) throws -> [CGPath] {
            let ownScope = ReaderEPUBSVGResources.Scope(chapter: chapter, css: css, children: children)
            let pageViewport = chapter.fixedPageSize ?? view.size
            typealias Element = ReaderEPUBChapter.Element
            typealias Scope = ReaderEPUBSVGResources.Scope
            typealias Instance = (root: [Int]?, variables: ReaderEPUBCSS.Variables)
            let instance = (instanceRoot, instanceVariables)

            func properties(_ node: Element, in scope: Scope, inherited: [String: String], instance: Instance)
                -> (style: [String: String], cssTransform: Bool) {
                let declarations = scope.css.svgDeclarations(for: node, instanceRoot: instance.root, instanceVariables: instance.variables)
                return (svgProperties(node, css: declarations, inherited: inherited), declarations["transform"] != nil)
            }
            func outline(_ node: Element, in scope: Scope, inherited: [String: String], instance: Instance,
                         visited: Set<ReaderEPUBReference>) throws -> CGPath? {
                try Task.checkCancellation()
                let (style, cssTransform) = properties(node, in: scope, inherited: inherited, instance: instance)
                let path = svgShape(node, viewport: view.size, attributes: style)
                guard let map = svgTransform(node, style: style, view: view, em: em, cssTransform: cssTransform,
                                             shape: path, pageViewport: pageViewport) else { return nil }
                if let path {
                    let rule: CGPathFillRule = style["fill-rule"] == "evenodd" ? .evenOdd : .winding
                    return ReaderEPUBSVGClips.map(path.normalized(using: rule), through: map)
                }
                let childStyle = style.filter { svgInheritedStyles.contains($0.key) }
                if node.name == "use" {
                    guard visited.count < 32,
                          let target = useTarget(style["href"], from: node, in: scope.chapter, resources: svgResources),
                          !visited.contains(target.reference) else { return nil }
                    let targetScope = target.scope ?? scope
                    let variables = scope.css.computedVariables(for: node, instanceRoot: instance.root, instanceVariables: instance.variables)
                    let translation = CGAffineTransform(translationX: svgGeometryLength(style["x"], relative: view.width, em: em) ?? 0,
                                                        y: svgGeometryLength(style["y"], relative: view.height, em: em) ?? 0)
                    let region = try outline(target.element, in: targetScope, inherited: childStyle,
                                             instance: (target.element.path, variables), visited: visited.union([target.reference]))
                    return region.map { ReaderEPUBSVGClips.map($0, through: translation.concatenating(map)) }
                }
                guard node.name == "g" || node.name == "flowregionexclude" else { return nil }
                var union: CGPath = CGMutablePath()
                for child in scope.children[node.path, default: []] {
                    if let shape = try outline(child, in: scope, inherited: childStyle, instance: instance, visited: visited) {
                        union = union.union(shape)
                    }
                }
                return ReaderEPUBSVGClips.map(union, through: map)
            }

            let nodes = children[element.path, default: []]
            let inherited = style.filter { svgInheritedStyles.contains($0.key) }
            var commonExclusion: CGPath = CGMutablePath()
            for node in nodes where node.name == "flowregionexclude" {
                if let shape = try outline(node, in: ownScope, inherited: inherited, instance: instance, visited: []) {
                    commonExclusion = commonExclusion.union(shape)
                }
            }
            var areas: [CGPath] = []
            for region in nodes where region.name == "flowregion" {
                try Task.checkCancellation()
                let (regionStyle, cssTransform) = properties(region, in: ownScope, inherited: inherited, instance: instance)
                guard let map = svgTransform(region, style: regionStyle, view: view, em: em,
                                             cssTransform: cssTransform, pageViewport: pageViewport) else { continue }
                let childStyle = regionStyle.filter { svgInheritedStyles.contains($0.key) }
                var include: [CGPath] = []
                var exclude = commonExclusion
                for node in children[region.path, default: []] {
                    guard let shape = try outline(node, in: ownScope, inherited: childStyle,
                                                  instance: instance, visited: []), !shape.isEmpty else { continue }
                    let path = ReaderEPUBSVGClips.map(shape, through: map)
                    if node.name == "flowregionexclude" { exclude = exclude.union(path) }
                    else { include.append(path) }
                }
                areas += exclude.isEmpty ? include : include.map { $0.subtracting(exclude) }
            }
            return areas
        }

        private typealias LineBreaker = (Int, CGFloat, Bool) throws -> (line: LineRange, next: Int)?

        private static func lineBreaker(for range: Range<Int>, typesetter: CTTypesetter,
                                        text: NSAttributedString, source: NSString, vertical: Bool) throws -> LineBreaker {
            guard !range.isEmpty else { return { _, _, _ in nil } }
            typealias Space = ReaderEPUBTextBuilder.Whitespace
            typealias Policy = ReaderEPUBTypography.SVGWrapPolicy
            func whitespace(at offset: Int) -> Space {
                let value = text.attribute(ReaderEPUBTypography.svgWhitespace, at: offset, effectiveRange: nil) as? Int
                return value.flatMap(Space.init(rawValue:)) ?? .normal
            }
            func policy(at offset: Int) -> Policy {
                .init(rawValue: text.attribute(ReaderEPUBTypography.svgWrapPolicy, at: offset, effectiveRange: nil) as? Int ?? 0)
            }
            func isSpace(at offset: Int) -> Bool {
                let unit = source.character(at: offset)
                return unit == 0x20 || unit == 0x09
            }
            func canWrap(at end: Int) -> Bool {
                whitespace(at: end - 1).wraps || whitespace(at: end).wraps
            }
            func isEastAsian(at offset: Int) -> Bool {
                let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                guard let scalar = source.substring(with: cluster).unicodeScalars.first else { return false }
                switch scalar.value {
                case 0x2e80...0x2fdf, 0x3005...0x3007, 0x3040...0x30ff, 0x3100...0x312f, 0x31a0...0x31bf,
                    0x31f0...0x31ff, 0x3400...0x9fff, 0xac00...0xd7ff, 0xf900...0xfaff, 0xff66...0xff9f, 0x20000...0x323af:
                    return true
                default: return false
                }
            }
            func lineRange(from start: Int, to end: Int) -> LineRange {
                var lower = start
                var upper = end
                while lower < upper, isSpace(at: lower), !whitespace(at: lower).preservesSpaces { lower += 1 }
                while upper > lower, isSpace(at: upper - 1), !whitespace(at: upper - 1).preservesSpaces { upper -= 1 }
                var alignmentEnd = upper
                while alignmentEnd > lower, isSpace(at: alignmentEnd - 1), whitespace(at: alignmentEnd - 1).hangsAtLineEnd {
                    alignmentEnd -= 1
                }
                return .init(drawing: lower..<upper, alignmentEnd: alignmentEnd)
            }

            var available: Set<Int> = [range.upperBound]
            if let tokenizer = CFStringTokenizerCreate(nil, source as CFString,
                CFRange(location: range.lowerBound, length: range.count), kCFStringTokenizerUnitLineBreak, nil) {
                while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
                    try Task.checkCancellation()
                    let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                    let end = token.location + token.length
                    guard range.lowerBound < end, end < range.upperBound, canWrap(at: end) else { continue }
                    let keep = policy(at: end - 1).contains(.keepAll) || policy(at: end).contains(.keepAll)
                    if !keep || !isEastAsian(at: end - 1) || !isEastAsian(at: end) { available.insert(end) }
                }
            }
            var emergency: Set<Int> = []
            text.enumerateAttributes(in: NSRange(range)) { attributes, span, stop in
                if Task.isCancelled {
                    stop.pointee = true
                    return
                }
                let policy = Policy(rawValue: attributes[ReaderEPUBTypography.svgWrapPolicy] as? Int ?? 0)
                let whitespace = (attributes[ReaderEPUBTypography.svgWhitespace] as? Int).flatMap(Space.init(rawValue:)) ?? .normal
                guard whitespace.wraps, whitespace == .breakSpaces || !policy.isDisjoint(with: [.breakAll, .emergency]) else { return }
                var offset = span.location
                while offset < NSMaxRange(span), !Task.isCancelled {
                    let end = NSMaxRange(source.rangeOfComposedCharacterSequence(at: offset))
                    offset = end
                    guard end <= NSMaxRange(span), end < range.upperBound, canWrap(at: end) else { continue }
                    if policy.contains(.breakAll) || (whitespace == .breakSpaces && isSpace(at: end - 1)) { available.insert(end) }
                    if policy.contains(.emergency) { emergency.insert(end) }
                }
            }
            try Task.checkCancellation()
            let breaks = available.sorted()
            let fallback = emergency.sorted()
            return { start, width, allowOverflow in
                guard start < range.upperBound else { return nil }
                try Task.checkCancellation()
                func afterStart(in candidates: [Int]) -> Int {
                    var lower = 0
                    var upper = candidates.count
                    while lower < upper {
                        let middle = (lower + upper) / 2
                        if candidates[middle] <= start { lower = middle + 1 }
                        else { upper = middle }
                    }
                    return lower
                }
                let next = afterStart(in: breaks)
                let nextFallback = afterStart(in: fallback)
                // The final authored boundary is always available, even for an overlong unbreakable word.
                let first = breaks[next]
                var measurements: [Int: CGFloat] = [:]
                func fits(_ end: Int) throws -> Bool {
                    if let cached = measurements[end] { return cached <= width + 0.01 }
                    let line = lineRange(from: start, to: end)
                    let measured = line.drawing.lowerBound..<line.alignmentEnd
                    let advance = try inlineAdvance(in: measured, typesetter: typesetter, source: source, vertical: vertical)
                    measurements[end] = advance
                    return advance <= width + 0.01
                }
                let end: Int
                if let candidate = try lastFittingBreak(in: breaks, from: next, before: range.upperBound + 1, fits: fits) {
                    end = candidate
                } else if let candidate = try lastFittingBreak(in: fallback, from: nextFallback, before: first, fits: fits) {
                    end = candidate
                } else if !allowOverflow {
                    return nil
                } else if nextFallback < fallback.count, fallback[nextFallback] < first {
                    // Advance by a whole grapheme even if it is wider than the available measure.
                    end = fallback[nextFallback]
                } else {
                    end = first
                }
                return (lineRange(from: start, to: end), end)
            }
        }

        private static func wrappedLines(_ range: Range<Int>, width: CGFloat, typesetter: CTTypesetter,
                                         text: NSAttributedString, source: NSString, vertical: Bool) throws -> [LineRange] {
            guard !range.isEmpty else { return [.init(drawing: range, alignmentEnd: range.upperBound)] }
            let nextLine = try lineBreaker(for: range, typesetter: typesetter, text: text, source: source, vertical: vertical)
            var lines: [LineRange] = []
            var start = range.lowerBound
            while let next = try nextLine(start, width, true) {
                lines.append(next.line)
                start = next.next
            }
            return lines
        }

        private static func shapeLines(_ hardLines: [Range<Int>], shape: ShapeFlow, axes: CGAffineTransform,
                                       mode: ReaderEPUBWritingMode, typesetter: CTTypesetter,
                                       text: NSAttributedString, source: NSString,
                                       paragraphAlignments: [Int: FlowAlignment], regionBreaks: [Int]) throws -> [LineRange] {
            let vertical = mode != .horizontal
            let reverse = mode == .verticalLeftToRight
            let advance: CGFloat = reverse ? -1 : 1
            var paragraph = 0
            var offset = hardLines[0].lowerBound
            var nextRegionBreak = regionBreaks.startIndex
            var alignment = shape.alignment
            var nextLine = try lineBreaker(for: hardLines[0], typesetter: typesetter, text: text, source: source, vertical: vertical)
            var result: [LineRange] = []
            // Very large authored transforms can leave long stretches that contain no available text line.
            var remainingBands = 32_768
            for path in shape.areas {
                try Task.checkCancellation()
                let area = ReaderEPUBSVGClips.map(path, through: axes.inverted())
                let bounds = area.boundingBoxOfPath
                guard !bounds.isEmpty, !bounds.isInfinite else { continue }
                let contour = FlowContour(area)
                var start = reverse ? bounds.maxY : bounds.minY
                var lastEmpty: CGFloat?
                while paragraph < hardLines.count, remainingBands > 0 {
                    if nextRegionBreak < regionBreaks.endIndex, offset >= regionBreaks[nextRegionBreak] {
                        nextRegionBreak += 1
                        break
                    }
                    remainingBands -= 1
                    try Task.checkCancellation()
                    let hardLine = hardLines[paragraph]
                    if let override = paragraphAlignments[hardLine.lowerBound] { alignment = override }
                    func fitBand(at begin: CGFloat) throws -> (lines: [LineRange], end: Int, height: CGFloat)? {
                        var metrics = lineMetrics(nil, at: offset..<offset, in: text, vertical: vertical)
                        while true {
                            let height = max(1, metrics.above + metrics.below)
                            let far = begin + advance * height
                            guard far >= bounds.minY - 0.001, far <= bounds.maxY + 0.001 else { return nil }
                            guard !hardLine.isEmpty else { return ([], offset, height) }
                            let band = CGRect(x: bounds.minX, y: min(begin, far), width: bounds.width, height: height)
                            let spans = contour.spans(in: band)
                            let ordered = alignment.rightToLeft ? Array(spans.reversed()) : spans
                            var actual = metrics
                            var next = offset
                            var lines: [LineRange] = []
                            for span in ordered where next < hardLine.upperBound {
                                let width = span.upperBound - span.lowerBound
                                guard let fitted = try nextLine(next, width, false) else { continue }
                                var row = fitted.line
                                let line = row.drawing.isEmpty ? nil
                                    : CTTypesetterCreateLine(typesetter, CFRange(location: row.drawing.lowerBound, length: row.drawing.count))
                                let measure = lineMetrics(line, at: row.drawing, in: text, vertical: vertical)
                                actual.above = max(actual.above, measure.above)
                                actual.below = max(actual.below, measure.below)
                                row.origin = CGPoint(x: span.lowerBound + width * alignment.anchor, y: begin + advance * metrics.above)
                                row.alignment = alignment
                                if alignment.justifies, !vertical, fitted.next < hardLine.upperBound { row.justificationWidth = width }
                                lines.append(row)
                                next = fitted.next
                            }
                            // Larger type can increase the row height and narrow the available spans.
                            if actual.above <= metrics.above + 0.001, actual.below <= metrics.below + 0.001 {
                                return (lines, next, height)
                            }
                            metrics = actual
                        }
                    }
                    guard var row = try fitBand(at: start) else { break }
                    if row.lines.isEmpty, !hardLine.isEmpty {
                        lastEmpty = start
                        start += advance * max(1, row.height / 4)
                        continue
                    }
                    if var empty = lastEmpty {
                        // Find the contour's first usable line band between the original probes.
                        while abs(start - empty) > 0.025 {
                            let middle = (empty + start) / 2
                            if let fitted = try fitBand(at: middle), !fitted.lines.isEmpty {
                                start = middle
                                row = fitted
                            } else {
                                empty = middle
                            }
                        }
                        lastEmpty = nil
                    }
                    result.append(contentsOf: row.lines)
                    offset = row.end
                    start += advance * row.height
                    if offset >= hardLine.upperBound {
                        paragraph += 1
                        if paragraph < hardLines.count {
                            offset = hardLines[paragraph].lowerBound
                            nextLine = try lineBreaker(for: hardLines[paragraph], typesetter: typesetter,
                                                       text: text, source: source, vertical: vertical)
                        }
                    }
                }
                if paragraph == hardLines.count || remainingBands == 0 { break }
            }
            return result
        }

        private static func lastFittingBreak(in breaks: [Int], from first: Int, before limit: Int,
                                             fits: (Int) throws -> Bool) rethrows -> Int? {
            var lower = first - 1
            var upper = first
            var step = 1
            // Look ahead only as far as this line can fit before refining the break.
            while upper < breaks.count, breaks[upper] < limit, try fits(breaks[upper]) {
                lower = upper
                upper = min(breaks.count, first + step)
                step *= 2
            }
            while upper - lower > 1 {
                let mid = (lower + upper) / 2
                if breaks[mid] < limit, try fits(breaks[mid]) { lower = mid }
                else { upper = mid }
            }
            return lower >= first ? breaks[lower] : nil
        }

        private static func inlineAdvance(in range: Range<Int>, typesetter: CTTypesetter, source: NSString,
                                          vertical: Bool) throws -> CGFloat {
            guard !range.isEmpty else { return 0 }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
            if !vertical { return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) }
            let clusters = try shapedClusters(on: line, in: range, string: source, measureAdvance: true, vertical: true)
            let bounds = clusters.reduce(CGRect.null) { $0.union($1.bounds) }
            let extra = clusters.reduce(CGFloat.zero) { $0 + $1.bounds.width * ($1.advanceScale - 1) }
            return bounds.isNull ? 0 : bounds.width + extra
        }

        private func textLength(_ style: [String: String]) -> String? {
            style["textLength"] ?? style["textlength"]
        }

        private func textPath(_ style: [String: String], viewBox: CGRect, em: CGFloat) -> TextPath? {
            if let inline = inlineTextPath(style, em: em) { return inline }
            guard let source = textPathSource(style["href"], in: chapter, css: css, resources: svgResources),
                  let shape = svgShape(source.element, viewport: viewBox.size, attributes: source.properties),
                  let transform = svgTransform(source.element, style: source.properties, view: viewBox,
                                               em: em, cssTransform: source.authoredTransform, shape: shape, pageViewport: chapter.fixedPageSize) else { return nil }
            // The curve uses the text viewport and carries only the referenced element's own transform.
            let geometry = ReaderEPUBSVGClips.map(shape, through: transform)
            return TextPath(path: geometry, startOffset: style["startOffset"], authorLength: source.authorLength,
                            em: em, reversed: style["side"] == "right")
        }

        private func svgPositionedClusters(in sourceRange: Range<Int>,
                                           nodes: [(ReaderEPUBChapter.Element, Range<Int>, [String: String])],
                                           typesetter: CTTypesetter, source: NSString, text: NSAttributedString,
                                           layoutRange: (Range<Int>) -> Range<Int>, transform: CGAffineTransform, clip: CGRect,
                                           link: ReaderEPUBChapter.Link?, viewBox: CGRect,
                                           mode: ReaderEPUBWritingMode, wrapping: InlineWrap?, shape: ShapeFlow?,
                                           ellipsis: NSAttributedString?, bitmapClips: BitmapGlyphClips?)
            throws -> ([Layer], [Range<Int>], CGPath?, [OverflowMarker]) {
            let viewport = viewBox.size
            let vertical = mode != .horizontal
            let automaticallyWrapped = wrapping != nil || shape != nil
            // Work in inline/cross coordinates so anchoring, text length and path layout share the same logic.
            let axes = vertical ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
            let range = layoutRange(sourceRange)
            guard !range.isEmpty, range.upperBound <= text.length else { return ([], [], nil, []) }
            let layoutSource = text.string as NSString
            var entries: [TextPosition] = []
            var hardLines: [Range<Int>] = []
            var start = sourceRange.lowerBound
            var offset = sourceRange.lowerBound
            for scalar in source.substring(with: NSRange(sourceRange)).unicodeScalars {
                let next = offset + (scalar.value > 0xffff ? 2 : 1)
                let span = offset..<next
                offset = next
                switch scalar.value {
                case 0x0a:
                    hardLines.append(layoutRange(start..<span.lowerBound))
                    start = span.upperBound
                case 0x00ad, 0x061c, 0x200e...0x200f, 0x202a...0x202e, 0x2066...0x2069: continue
                default: break
                }
                entries.append(.init(source: span, layoutOffset: layoutRange(span).lowerBound))
            }
            hardLines.append(layoutRange(start..<sourceRange.upperBound))
            func insertionIndex(for offset: Int, inLayout: Bool = false) -> Int {
                var low = 0
                var high = entries.count
                while low < high {
                    let mid = (low + high) / 2
                    let position = inLayout ? entries[mid].layoutOffset : entries[mid].source.lowerBound
                    if position < offset { low = mid + 1 }
                    else { high = mid }
                }
                return low
            }
            var textPaths: [Int: (path: TextPath, stretches: Bool)] = [:]
            var lengths: [TextLength] = []
            for (nodeIndex, (node, bounds, style)) in nodes.enumerated() where shape == nil {
                try Task.checkCancellation()
                let start = insertionIndex(for: bounds.lowerBound)
                let end = insertionIndex(for: bounds.upperBound)
                let lists = svgCoordinates.map { textList(style[$0]) }
                let rotations = textList(style["rotate"]).compactMap(textAngle)
                var glyphPositions: [Int: CGFloat]?
                if start < end, range.contains(entries[start].layoutOffset) {
                    let value = text.attribute(.init(kCTFontAttributeName as String), at: entries[start].layoutOffset,
                                               effectiveRange: nil)
                    let em = value.map { CTFontGetSize($0 as! CTFont) } ?? 16
                    if node.name == "textpath", let path = textPath(style, viewBox: viewBox, em: em) {
                        textPaths[nodeIndex] = (path, style["method"] == "stretch")
                    }
                    if wrapping == nil,
                       let advance = length(textLength(style), relative: vertical ? viewport.height : viewport.width, em: em), advance >= 0,
                       source.rangeOfCharacter(from: .newlines, range: NSRange(bounds)).location == NSNotFound {
                        let adjust = style["lengthAdjust"] ?? style["lengthadjust"]
                        lengths.append(TextLength(range: layoutRange(bounds), advance: advance,
                                                  scaleGlyphs: adjust?.lowercased() == "spacingandglyphs",
                                                  rightToLeft: !vertical && style["direction"] == "rtl"))
                    }
                    if !automaticallyWrapped, !vertical, (node.name == "text" || node.name == "tspan"),
                       style["direction"] != "rtl", style["text-anchor"] == nil || style["text-anchor"] == "start",
                       style["rotate"] == nil, textLength(style) == nil,
                       children[node.path, default: []].isEmpty,
                       lists[0].count >= 6, lists[0].count < end - start,
                       lists[1].count <= 1, lists[2].isEmpty, lists[3].isEmpty,
                       entries[(start + 1)..<end].allSatisfy({ $0.x == nil && $0.y == nil }) {
                        let span = layoutRange(bounds)
                        if !span.isEmpty, span.upperBound <= text.length,
                           layoutSource.rangeOfCharacter(from: .newlines, range: NSRange(span)).location == NSNotFound {
                            glyphPositions = try Self.authoredGlyphPositions(lists[0], in: span, source: layoutSource,
                                                                            typesetter: typesetter, em: em)
                        }
                    }
                }
                let endOfPositions = wrapping == nil ? end : min(end, 1)
                for index in start..<max(start, endOfPositions) {
                    let ordinal = index - start
                    let layout = entries[index].layoutOffset
                    guard range.contains(layout) else { continue }
                    let font = text.attribute(.init(kCTFontAttributeName as String), at: layout, effectiveRange: nil)
                    let em = font.map { CTFontGetSize($0 as! CTFont) } ?? 16
                    func coordinate(_ slot: Int, relative: CGFloat) -> CGFloat? {
                        guard lists[slot].indices.contains(ordinal) else { return nil }
                        return length(String(lists[slot][ordinal]), relative: relative, em: em)
                    }
                    let x = glyphPositions == nil ? coordinate(0, relative: viewport.width) : glyphPositions?[layout]
                    let y = coordinate(1, relative: viewport.height)
                    let inline = vertical ? y : x
                    let cross = vertical ? x.map { -$0 } : y
                    if let inline, wrapping == nil || entries[index].x == nil { entries[index].x = inline }
                    if let cross, wrapping == nil || entries[index].y == nil { entries[index].y = cross }
                    if wrapping == nil {
                        if let dx = coordinate(2, relative: viewport.width) {
                            if vertical { entries[index].delta.y = -dx }
                            else { entries[index].delta.x = dx }
                        }
                        if let dy = coordinate(3, relative: viewport.height) {
                            if vertical { entries[index].delta.x = dy }
                            else { entries[index].delta.y = dy }
                        }
                        if !rotations.isEmpty { entries[index].angle = rotations[min(ordinal, rotations.count - 1)] }
                    }
                    entries[index].anchor = switch style["text-anchor"] {
                    case "middle": 0.5
                    case "end": 1
                    default: 0
                    }
                    entries[index].rightToLeft = !vertical && style["direction"] == "rtl"
                    if node.name == "textpath" { entries[index].path = nodeIndex }
                }
            }

            var resolved: [TextCluster] = []
            var lineOffset: CGFloat = 0
            var previousBelow: CGFloat = 0
            let lines: [LineRange]
            if let shape {
                var alignments: [Int: FlowAlignment] = [:]
                var regionBreaks: [Int] = []
                for (node, bounds, style) in nodes where ReaderEPUBMarkup.svgFlowBlocks.contains(node.name) {
                    let span = layoutRange(bounds)
                    if node.name == "flowregionbreak" { regionBreaks.append(span.upperBound) }
                    else if !span.isEmpty { alignments[span.lowerBound] = FlowAlignment(style, mode: mode) }
                }
                lines = try Self.shapeLines(hardLines, shape: shape, axes: axes, mode: mode, typesetter: typesetter,
                                            text: text, source: layoutSource, paragraphAlignments: alignments,
                                            regionBreaks: regionBreaks.sorted())
            } else if let wrapping {
                lines = try hardLines.flatMap {
                    try Self.wrappedLines($0, width: wrapping.width, typesetter: typesetter,
                                          text: text, source: layoutSource, vertical: vertical)
                }
            } else {
                lines = hardLines.map { LineRange(drawing: $0, alignmentEnd: $0.upperBound) }
            }
            for (lineIndex, row) in lines.enumerated() {
                try Task.checkCancellation()
                let actual = row.drawing
                var line = actual.isEmpty ? nil : CTTypesetterCreateLine(typesetter, CFRange(location: actual.lowerBound, length: actual.count))
                if let original = line, let width = row.justificationWidth {
                    line = CTLineCreateJustifiedLine(original, 1, Double(width)) ?? original
                }
                if shape == nil, lines.count > 1 {
                    let metrics = Self.lineMetrics(line, at: actual, in: text, vertical: vertical)
                    if lineIndex > 0 { lineOffset += previousBelow + metrics.above }
                    previousBelow = metrics.below
                }
                guard var line else { continue }
                let measureAdvance = vertical || !lengths.isEmpty
                var clusters = try Self.shapedClusters(on: line, in: actual, string: layoutSource,
                                                       measureAdvance: measureAdvance, vertical: vertical)
                if !automaticallyWrapped {
                    var boundaries: [Int] = []
                    for cluster in clusters where cluster.range.count > 1 {
                        let start = insertionIndex(for: cluster.range.lowerBound + 1, inLayout: true)
                        let end = insertionIndex(for: cluster.range.upperBound, inLayout: true)
                        for entry in entries[start..<end] {
                            if entry.x != nil || (entry.y != nil && entry.path == nil),
                               layoutSource.rangeOfComposedCharacterSequence(at: entry.layoutOffset).location == entry.layoutOffset {
                                boundaries.append(entry.layoutOffset - actual.lowerBound)
                            }
                        }
                    }
                    if !boundaries.isEmpty {
                        // Keep shaping within a chunk, but prevent a ligature from crossing an authored position.
                        let rowText = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(actual)))
                        let local = 0..<rowText.length
                        let key = NSAttributedString.Key("ReaderSVGTextChunk")
                        for (index, start) in boundaries.enumerated() {
                            let end = index + 1 < boundaries.count ? boundaries[index + 1] : local.upperBound
                            rowText.addAttribute(key, value: index, range: NSRange(start..<end))
                        }
                        line = CTLineCreateWithAttributedString(rowText)
                        clusters = try Self.shapedClusters(on: line, in: local, string: rowText.string as NSString,
                                                           measureAdvance: measureAdvance, vertical: vertical)
                        let projection = ReaderEPUBLayout.InlineProjection(spans: [.init(local: local, original: actual)])
                        for index in clusters.indices {
                            let range = clusters[index].range
                            clusters[index].range = (range.lowerBound + actual.lowerBound)..<(range.upperBound + actual.lowerBound)
                            clusters[index].projection = projection
                        }
                    }
                }
                var offsets = [CGFloat](repeating: 0, count: clusters.count)
                if vertical, clusters.contains(where: { $0.advanceScale != 1 }) {
                    var advance: CGFloat = 0
                    for index in clusters.indices.sorted(by: { clusters[$0].bounds.minX < clusters[$1].bounds.minX }) {
                        let cluster = clusters[index]
                        offsets[index] = advance
                        advance += cluster.bounds.width * (cluster.advanceScale - 1)
                    }
                }
                // A combining mark or the trailing part of a ligature can pass a relative adjustment to the next cluster.
                var entryIndex = insertionIndex(for: actual.lowerBound, inLayout: true)
                let endIndex = insertionIndex(for: actual.upperBound, inLayout: true)
                var relativeX: CGFloat = 0
                for (index, cluster) in clusters.enumerated() {
                    try Task.checkCancellation()
                    guard entryIndex < endIndex else { break }
                    var carry = CGPoint.zero
                    while entryIndex + 1 < endIndex, entries[entryIndex].layoutOffset < cluster.range.lowerBound {
                        carry.x += entries[entryIndex].delta.x
                        carry.y += entries[entryIndex].delta.y
                        entryIndex += 1
                    }
                    let entry = entries[entryIndex]
                    relativeX += carry.x + entry.delta.x
                    let baseline = text.attribute(ReaderEPUBTypography.svgBaselineOffset, at: cluster.range.lowerBound,
                                                  effectiveRange: nil) as? CGFloat ?? 0
                    let block = mode == .verticalLeftToRight ? -lineOffset : lineOffset
                    resolved.append(TextCluster(glyphs: cluster, line: line, lineIndex: lineIndex, blockOffset: block,
                                                position: entry, carry: carry, relativeX: relativeX,
                                                baselineOffset: baseline, alignsLine: cluster.range.lowerBound < row.alignmentEnd,
                                                shift: offsets[index], scale: cluster.advanceScale))
                    entryIndex += 1
                }
            }
            if !lengths.isEmpty { try adjustTextLengths(lengths, clusters: &resolved) }

            var chunk: [(text: TextCluster, origin: CGPoint)] = []
            var layers: [Layer] = []
            var chunks: [Range<Int>] = []
            var markers: [OverflowMarker] = []
            var ellipsisGlyph: (line: CTLine, cluster: PositionedText.Cluster, baseline: CGFloat)?
            var enclosing = CGRect.null
            var cursor = CGPoint.zero
            var originX: CGFloat = 0
            var lineStart: CGFloat = 0
            var lengthShift: CGFloat = 0
            var anchor: CGFloat = 0
            var anchorDirection = false
            var activePath: Int?
            var activeLine: Int?
            // A kept line break counts in the author’s coordinate lists even though it draws no glyph.
            var blockOrigin = CGPoint(x: entries.first?.x ?? 0, y: entries.first?.y ?? 0)
            func finishChunk() throws {
                guard !chunk.isEmpty else { return }
                let start = layers.count
                var shift = enclosing.isNull ? 0 : originX - (enclosing.minX + enclosing.width * anchor)
                var retained: Set<Int>?
                if let wrapping, let ellipsis, enclosing.width > wrapping.width + 0.01 {
                    if ellipsisGlyph == nil {
                        let line = CTLineCreateWithAttributedString(ellipsis)
                        let clusters = try Self.shapedClusters(on: line, in: 0..<ellipsis.length,
                            string: ellipsis.string as NSString, measureAdvance: true, vertical: vertical)
                        if let cluster = clusters.first {
                            let baseline = ellipsis.attribute(ReaderEPUBTypography.svgBaselineOffset, at: 0, effectiveRange: nil)
                                as? CGFloat ?? 0
                            ellipsisGlyph = (line, cluster, baseline)
                        }
                    }
                    if let token = ellipsisGlyph {
                        let minimum = originX - wrapping.width * anchor
                        let maximum = minimum + wrapping.width
                        shift = anchorDirection ? maximum - enclosing.maxX : minimum - enclosing.minX
                        let width = token.cluster.bounds.width * token.cluster.advanceScale
                        let cells = chunk.map { text, origin in text.cell.offsetBy(dx: origin.x - text.x + shift, dy: 0) }
                        // Bidi runs use visual order so an overflowing run is elided at the line's inline end.
                        let order = chunk.indices.filter { chunk[$0].text.alignsLine }.sorted {
                            anchorDirection ? cells[$0].maxX > cells[$1].maxX : cells[$0].minX < cells[$1].minX
                        }
                        var visible: Set<Int> = []
                        var trailing = anchorDirection ? maximum : minimum
                        for index in order {
                            try Task.checkCancellation()
                            let cell = cells[index]
                            let edge = anchorDirection ? min(trailing, cell.minX) : max(trailing, cell.maxX)
                            let fits = anchorDirection ? edge - width >= minimum - 0.01 : edge + width <= maximum + 0.01
                            if !visible.isEmpty, !fits { break }
                            // Keep at least the first grapheme and let the wrapping area's clip trim it if needed.
                            visible.insert(index)
                            trailing = edge
                        }
                        if anchorDirection ? trailing > minimum : trailing < maximum {
                            let x = anchorDirection ? trailing - width : trailing
                            let map = CGAffineTransform(translationX: x, y: cursor.y + token.baseline)
                                .scaledBy(x: token.cluster.advanceScale, y: 1)
                                .translatedBy(x: -token.cluster.bounds.minX, y: 0)
                                .concatenating(axes).concatenating(transform)
                            let marker = PositionedText(line: token.line, baseline: .zero, transform: map, cluster: token.cluster)
                            var hidden: [Range<Int>] = []
                            for index in chunk.indices where !visible.contains(index) {
                                let range = chunk[index].text.glyphs.range
                                if let last = hidden.last, last.upperBound == range.lowerBound {
                                    hidden[hidden.count - 1] = last.lowerBound..<range.upperBound
                                } else {
                                    hidden.append(range)
                                }
                            }
                            markers.append(.init(text: marker, hidden: hidden))
                        }
                        retained = visible
                    }
                }
                for (index, entry) in chunk.enumerated() {
                    let (text, origin) = entry
                    guard text.scale > 0, retained?.contains(index) != false else { continue }
                    let cluster = text.glyphs
                    let pivot = text.pivot
                    let angle = text.position.angle
                    var map: CGAffineTransform
                    if let activePath {
                        let offset = (cluster.bounds.midX - pivot) * text.scale
                        let advance = origin.x + shift + offset
                        guard let placement = textPaths[activePath], let sample = placement.path.position(at: advance, anchor: anchor)
                            else { continue }
                        if placement.stretches, let subpath = placement.path.subpath(at: advance, anchor: anchor) {
                            let strip = CGAffineTransform(translationX: origin.x + shift, y: origin.y)
                                .rotated(by: angle).scaledBy(x: text.scale, y: 1).translatedBy(x: -pivot, y: 0)
                            let extent = cluster.bounds.applying(strip)
                            let warp = TextWarp(path: placement.path, subpath: subpath, stripTransform: strip,
                                                pageTransform: transform, advanceBounds: extent.minX...extent.maxX)
                            var positioned = PositionedText(line: text.line, baseline: .zero, transform: .identity, cluster: cluster)
                            var glyphs: [(CGPath, CGColor)] = []
                            try positioned.glyphOutlines(bitmapClips: bitmapClips) { outline, attributes in
                                let value = attributes[kCTForegroundColorAttributeName] as AnyObject?
                                let color = value.flatMap { CFGetTypeID($0) == CGColor.typeID ? ($0 as! CGColor) : nil }
                                glyphs.append((warp.outline(outline), color ?? CGColor(gray: 0, alpha: 1)))
                            }
                            if !glyphs.isEmpty {
                                positioned.warp = warp
                                positioned.warpedGlyphs = glyphs
                                layers.append(.init(content: .positionedText(positioned), clip: clip, link: link))
                                continue
                            }
                        }
                        map = CGAffineTransform(translationX: sample.point.x, y: sample.point.y)
                            .rotated(by: sample.angle).translatedBy(x: -offset, y: origin.y)
                    } else {
                        map = CGAffineTransform(translationX: origin.x + shift, y: origin.y)
                    }
                    map = map.rotated(by: angle).scaledBy(x: text.scale, y: 1)
                        .translatedBy(x: -pivot, y: 0)
                    if activePath == nil { map = map.concatenating(axes) }
                    map = map.concatenating(transform)
                    layers.append(.init(content: .positionedText(.init(line: text.line, baseline: .zero, transform: map,
                                                                         cluster: cluster)), clip: clip, link: link))
                }
                if start < layers.count { chunks.append(start..<layers.count) }
                chunk.removeAll(keepingCapacity: true)
                enclosing = .null
            }
            for text in resolved {
                try Task.checkCancellation()
                let entry = text.position
                let beginsLine = activeLine != text.lineIndex
                if beginsLine {
                    try finishChunk()
                    cursor = lines[text.lineIndex].origin ?? CGPoint(x: blockOrigin.x, y: blockOrigin.y + text.blockOffset)
                    activePath = nil
                    activeLine = text.lineIndex
                }
                cursor.x += text.carry.x
                cursor.y += text.carry.y
                let pathChanged = activePath != entry.path
                let startsPositionedChunk = !automaticallyWrapped && (entry.x != nil || (entry.y != nil && entry.path == nil))
                if chunk.isEmpty || pathChanged || startsPositionedChunk {
                    let trailing = enclosing.isNull ? cursor.x
                        : (anchorDirection ? enclosing.minX : enclosing.maxX)
                    try finishChunk()
                    if pathChanged {
                        let end = entry.path == nil ? activePath.flatMap { textPaths[$0]?.path.end } : nil
                        cursor = end.map { $0.applying(axes.inverted()) } ?? .zero
                        activePath = entry.path
                    } else {
                        cursor.x = trailing
                    }
                    let flow = lines[text.lineIndex].alignment
                    anchorDirection = flow?.rightToLeft ?? wrapping?.rightToLeft ?? entry.rightToLeft
                    let alignment = wrapping?.anchor ?? entry.anchor
                    anchor = flow?.anchor ?? (anchorDirection ? 1 - alignment : alignment)
                    lineStart = text.pivot
                    lengthShift = text.shift
                    if !automaticallyWrapped {
                        cursor.x = entry.x ?? cursor.x
                        if activePath == nil, let cross = entry.y {
                            cursor.y = cross
                            blockOrigin.y = cursor.y - text.blockOffset
                        }
                    }
                    originX = cursor.x + entry.delta.x
                }
                cursor.x += entry.delta.x
                cursor.y += entry.delta.y
                let origin = CGPoint(x: cursor.x + text.pivot - lineStart + text.shift - lengthShift,
                                     y: cursor.y + text.baselineOffset)
                if text.alignsLine { enclosing = enclosing.union(text.cell.offsetBy(dx: origin.x - text.x, dy: origin.y)) }
                chunk.append((text: text, origin: origin))
            }
            try finishChunk()
            var inlineClip: CGPath?
            if let shape, !layers.isEmpty {
                let area = shape.areas.reduce(CGMutablePath() as CGPath) { $0.union($1) }
                inlineClip = ReaderEPUBSVGClips.map(area, through: transform)
            } else if let wrapping, wrapping.clips, !layers.isEmpty {
                var map = axes.concatenating(transform)
                let inverse = map.inverted()
                let crossBounds = clip.isInfinite ? layers.reduce(CGRect.null) { bounds, layer in
                    guard case .positionedText(let text) = layer.content else { return bounds }
                    return bounds.union(text.cellBounds.applying(inverse))
                }.insetBy(dx: 0, dy: -32768) : clip.applying(inverse)
                let fraction = wrapping.rightToLeft ? 1 - wrapping.anchor : wrapping.anchor
                let strip = CGRect(x: blockOrigin.x - wrapping.width * fraction, y: crossBounds.minY,
                                   width: wrapping.width, height: crossBounds.height)
                inlineClip = CGPath(rect: strip, transform: &map)
            }
            return (layers, chunks, inlineClip, markers)
        }

        private static func lineMetrics(_ line: CTLine?, at range: Range<Int>, in text: NSAttributedString, vertical: Bool)
            -> (above: CGFloat, below: CGFloat) {
            let offset = min(range.lowerBound, text.length - 1)
            let heightKey = ReaderEPUBTypography.svgLineHeight
            var height = text.attribute(heightKey, at: offset, effectiveRange: nil) as? CGFloat ?? 16
            text.enumerateAttribute(heightKey, in: NSRange(range)) { value, _, _ in
                height = max(height, value as? CGFloat ?? 0)
            }
            guard !vertical else { return (height / 2, height / 2) }
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            if let line {
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            } else if let value = text.attribute(.init(kCTFontAttributeName as String), at: offset, effectiveRange: nil) {
                let font = value as! CTFont
                ascent = CTFontGetAscent(font)
                descent = CTFontGetDescent(font)
            }
            let leading = (height - ascent - descent) / 2
            return (ascent + leading, descent + leading)
        }

        private func adjustTextLengths(_ lengths: [TextLength], clusters: inout [TextCluster]) throws {
            struct Unit {
                var range: Range<Int>
                var bounds: CGRect
                let owner: Int?
            }

            func clusterIndex(_ offset: Int) -> Int {
                var lower = 0
                var upper = clusters.count
                while lower < upper {
                    let middle = (lower + upper) / 2
                    if clusters[middle].glyphs.range.lowerBound < offset { lower = middle + 1 }
                    else { upper = middle }
                }
                return lower
            }

            var owners = [Int?](repeating: nil, count: clusters.count)
            var advanceChanges = [CGFloat](repeating: 0, count: clusters.count + 1)
            for index in lengths.indices.reversed() {
                try Task.checkCancellation()
                let length = lengths[index]
                let range = clusterIndex(length.range.lowerBound)..<clusterIndex(length.range.upperBound)
                guard !range.isEmpty else { continue }

                var units: [Unit] = []
                var descendantChange: CGFloat = 0
                for i in range {
                    if i > range.lowerBound {
                        descendantChange += advanceChanges[i]
                        advanceChanges[i] = 0
                    }
                    clusters[i].shift += descendantChange
                    let cell = clusters[i].cell
                    if let owner = owners[i], units.last?.owner == owner {
                        let last = units.count - 1
                        units[last].bounds = units[last].bounds.union(cell)
                        units[last].range = units[last].range.lowerBound..<(i + 1)
                    } else {
                        units.append(Unit(range: i..<(i + 1), bounds: cell, owner: owners[i]))
                    }
                    owners[i] = index
                }

                // Descendants with their own length travel as units and keep their own typography.
                units.sort {
                    if $0.bounds.minX == $1.bounds.minX { return $0.range.lowerBound < $1.range.lowerBound }
                    return $0.bounds.minX < $1.bounds.minX
                }
                let bounds = units.reduce(CGRect.null) { $0.union($1.bounds) }
                var change: CGFloat = 0
                if length.scaleGlyphs {
                    let fixedWidth = units.reduce(CGFloat.zero) { $0 + ($1.owner == nil ? 0 : $1.bounds.width) }
                    let adjustable = bounds.width - fixedWidth
                    if adjustable > 0 {
                        let target = max(length.advance, fixedWidth)
                        let scale = (target - fixedWidth) / adjustable
                        if scale.isFinite {
                            var fixedPrefix: CGFloat = 0
                            for unit in units {
                                let left = unit.bounds.minX
                                let targetLeft = bounds.minX + (left - bounds.minX - fixedPrefix) * scale + fixedPrefix
                                let glyphScale = unit.owner == nil ? scale : 1
                                for i in unit.range {
                                    let x = clusters[i].x
                                    clusters[i].shift += targetLeft + (x - left) * glyphScale - x
                                    clusters[i].scale *= glyphScale
                                }
                                if unit.owner != nil { fixedPrefix += unit.bounds.width }
                            }
                            change = target - bounds.width
                        }
                    }
                } else if units.count > 1 {
                    change = length.advance - bounds.width
                    let leading = length.rightToLeft ? units.count - 1 : 0
                    let step = change / CGFloat(units.count - 1)
                    for (ordinal, unit) in units.enumerated() {
                        for i in unit.range { clusters[i].shift += CGFloat(ordinal - leading) * step }
                    }
                }
                advanceChanges[range.upperBound] += descendantChange + (length.rightToLeft ? -change : change)
            }

            var trailingShift: CGFloat = 0
            for index in clusters.indices {
                trailingShift += advanceChanges[index]
                clusters[index].shift += trailingShift
            }
        }

        private static func authoredGlyphPositions(_ list: [Substring], in range: Range<Int>, source: NSString,
                                                   typesetter: CTTypesetter, em: CGFloat) throws -> [Int: CGFloat]? {
            let coordinates = list.compactMap { Double($0) }
            guard coordinates.count == list.count, coordinates.allSatisfy(\.isFinite) else { return nil }
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
            let clusters = try shapedClusters(on: line, in: range, string: source, measureAdvance: false, vertical: false)
            guard clusters.count == coordinates.count,
                  let first = clusters.first, first.range.lowerBound == range.lowerBound else { return nil }
            var confirmsLigature = false
            var positions: [Int: CGFloat] = [:]
            let tolerance = max(0.015, em * 0.025)
            var authoredOrigin = coordinates[0]
            var shapedOrigin = first.bounds.minX
            var followsSpace = false
            for (index, cluster) in clusters.enumerated() {
                let coordinate = coordinates[index]
                if followsSpace {
                    // An export can bake justification into the absolute coordinates.
                    // Verify the glyph positions within each word against the shaped text.
                    guard coordinate >= coordinates[index - 1] else { return nil }
                    authoredOrigin = coordinate
                    shapedOrigin = cluster.bounds.minX
                }
                let authored = coordinate - authoredOrigin
                let shaped = cluster.bounds.minX - shapedOrigin
                guard cluster.runs.count == 1, cluster.runs[0].glyphs.count == 1,
                      abs(authored - shaped) <= tolerance else { return nil }
                if cluster.range.count > 1 {
                    let letters = source.substring(with: NSRange(cluster.range)).utf8
                    guard letters.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
                    // Require later glyph positions to corroborate the shared coordinate.
                    confirmsLigature = confirmsLigature || index + 2 < clusters.count
                }
                followsSpace = cluster.range.count == 1 && source.character(at: cluster.range.lowerBound) == 0x20
                positions[cluster.range.lowerBound] = coordinate
            }
            return confirmsLigature ? positions : nil
        }

        private static func shapedClusters(on line: CTLine, in range: Range<Int>, string: NSString,
                                           measureAdvance: Bool, vertical: Bool) throws
            -> [PositionedText.Cluster] {
            struct Shape {
                var bounds = CGRect.null
                var runs: [PositionedText.RunSlice] = []
                var nativeVertical = false
                var upright = false
                var verticalAdvance: CGFloat = 0

                mutating func append(_ run: CTRun, glyph: Int, bounds: CGRect,
                                     nativeVertical: Bool, upright: Bool, verticalAdvance: CGFloat) {
                    self.bounds = self.bounds.union(bounds)
                    self.nativeVertical = self.nativeVertical || nativeVertical
                    self.upright = self.upright || upright
                    self.verticalAdvance = max(self.verticalAdvance, verticalAdvance)
                    if let last = runs.last, last.run === run, last.glyphs.upperBound == glyph {
                        runs[runs.count - 1].glyphs = last.glyphs.lowerBound..<(glyph + 1)
                    } else {
                        runs.append(.init(run: run, glyphs: glyph..<(glyph + 1)))
                    }
                }
            }
            var shapes: [Int: Shape] = [:]
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { continue }
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let native = vertical && (attributes[kCTVerticalFormsAttributeName] as? Bool == true)
                let upright = vertical && (attributes[ReaderEPUBTypography.svgUprightGlyph.rawValue] as? Bool == true)
                var indices = [CFIndex](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                var advances = [CGSize](repeating: .zero, count: count)
                CTRunGetStringIndices(run, CFRange(), &indices)
                CTRunGetPositions(run, CFRange(), &positions)
                CTRunGetAdvances(run, CFRange(), &advances)
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTRunGetTypographicBounds(run, CFRange(), &ascent, &descent, nil)
                let font = attributes[kCTFontAttributeName] as! CTFont
                let em = CTFontGetSize(font)
                var verticalAdvances: [CGSize] = []
                var verticalTranslations: [CGSize] = []
                if native {
                    var glyphs = [CGGlyph](repeating: 0, count: count)
                    verticalAdvances = [CGSize](repeating: .zero, count: count)
                    verticalTranslations = [CGSize](repeating: .zero, count: count)
                    CTRunGetGlyphs(run, CFRange(), &glyphs)
                    CTFontGetAdvancesForGlyphs(font, .vertical, &glyphs, &verticalAdvances, count)
                    CTFontGetVerticalTranslationsForGlyphs(font, &glyphs, &verticalTranslations, count)
                }
                for glyph in 0..<count where range.contains(indices[glyph]) {
                    if glyph.isMultiple(of: 256) { try Task.checkCancellation() }
                    let offset = max(range.lowerBound, string.rangeOfComposedCharacterSequence(at: indices[glyph]).location)
                    let position = positions[glyph]
                    let advance = advances[glyph].width
                    guard position.x.isFinite, position.y.isFinite, advance.isFinite else { continue }
                    // Undo the font's vertical glyph offset to recover the shaped inline origin.
                    let start = native ? verticalTranslations[glyph].height - position.y : position.x
                    let top = native ? -em / 2 : -position.y - ascent
                    let height = native ? em : ascent + descent
                    let bounds = CGRect(x: min(start, start + advance), y: top, width: abs(advance), height: height)
                    let nativeAdvance = native ? abs(verticalAdvances[glyph].height) : 0
                    let inlineAdvance = nativeAdvance > 0 ? nativeAdvance : (native || upright ? em : 0)
                    shapes[offset, default: .init()].append(run, glyph: glyph, bounds: bounds,
                        nativeVertical: native, upright: upright, verticalAdvance: inlineAdvance)
                }
            }
            let starts = shapes.keys.sorted()
            return starts.enumerated().map { index, start in
                let end = index + 1 < starts.count ? starts[index + 1] : range.upperBound
                let shape = shapes[start]!
                var bounds = shape.bounds
                if measureAdvance, !shape.nativeVertical, shape.runs.reduce(0, { $0 + $1.glyphs.count }) > 1 {
                    // A mark can sit outside the character's advance even though it uses the same cell.
                    func caret(_ offset: Int) -> CGFloat {
                        var secondary: CGFloat = 0
                        let primary = CTLineGetOffsetForStringIndex(line, offset, &secondary)
                        let a = min(max(primary, bounds.minX), bounds.maxX)
                        let b = min(max(secondary, bounds.minX), bounds.maxX)
                        return abs(primary - a) <= abs(secondary - b) ? a : b
                    }
                    let a = caret(start)
                    let b = caret(end)
                    if a != b {
                        bounds.origin.x = min(a, b)
                        bounds.size.width = abs(b - a)
                    }
                }
                guard vertical else { return .init(range: start..<end, bounds: bounds, runs: shape.runs) }
                let flip = CGAffineTransform(scaleX: 1, y: -1)
                let turn = CGAffineTransform(rotationAngle: -.pi / 2)
                let scale = bounds.width > 0 && shape.verticalAdvance > 0 ? shape.verticalAdvance / bounds.width : 1
                let center = bounds.midX
                let placement: CGAffineTransform
                if shape.nativeVertical {
                    placement = flip.concatenating(turn)
                } else if shape.upright {
                    placement = flip.concatenating(.init(translationX: -center, y: -bounds.midY))
                        .concatenating(turn).concatenating(.init(translationX: center, y: 0))
                } else {
                    placement = flip.concatenating(.init(translationX: 0, y: -bounds.midY))
                }
                let correction = CGAffineTransform(translationX: center, y: 0).scaledBy(x: 1 / scale, y: 1)
                    .translatedBy(x: -center, y: 0)
                let cross = shape.upright ? max(shape.verticalAdvance, bounds.width) : bounds.height
                bounds.origin.y = -cross / 2
                bounds.size.height = cross
                return .init(range: start..<end, bounds: bounds, runs: shape.runs,
                             glyphPlacement: .init(transform: placement.concatenating(correction), nativeVertical: shape.nativeVertical),
                             advanceScale: scale)
            }
        }
    }

    private static func svgVector(_ path: CGPath, style: [String: String], transform: CGAffineTransform,
                                  viewport: CGSize, visible: Bool, events: SVGPointerEvents,
                                  source: (String, CGRect, CGFloat) throws -> Vector.Paint.Source?) throws -> (Vector, PointerRegion) {
        var map = transform
        let antialiasesEdges: Bool? = switch style["shape-rendering"]?.lowercased() {
        case "crispedges", "optimizespeed": false
        case "geometricprecision": true
        default: nil
        }
        func paint(_ key: String, outline: CGPath, inHostSpace: Bool = false) throws -> Vector.Paint? {
            let opacity = svgOpacity(style["\(key)-opacity"], inheriting: 1) ?? 1
            let ink = inHostSpace ? ReaderEPUBSVGClips.map(outline, through: transform.inverted()).boundingBoxOfPath
                : outline.boundingBoxOfPath
            let mapped = inHostSpace ? outline : outline.copy(using: &map)
            guard let mapped, !mapped.isEmpty, let paint = try source(key, ink, opacity) else { return nil }
            return Vector.Paint(path: mapped, source: paint, antialiasesEdges: antialiasesEdges)
        }
        let acceptsPointer = events.admits(visible: visible)
        let includesUnpaintedStroke = acceptsPointer && !events.requiresPaint && events.includesStroke && events != .boundingBox
        let outline = strokeOutline(path, style: style, transform: transform, viewport: viewport,
                                    includeUnpainted: includesUnpaintedStroke)
        let filled = try paint("fill", outline: path)
        let stroked = try outline.flatMap { try paint("stroke", outline: $0.path, inHostSpace: $0.inHostSpace) }
        let rule: CGPathFillRule = style["fill-rule"] == "evenodd" ? .evenOdd : .winding
        let region: PointerRegion
        if !acceptsPointer {
            region = .excluded
        } else if events == .boundingBox {
            region = .paths(fill: CGPath(rect: path.boundingBoxOfPath, transform: &map), rule: .winding)
        } else if events.requiresPaint {
            region = .paths(fill: filled?.path, rule: rule, stroke: stroked?.path)
        } else {
            let fill = events.includesFill ? filled?.path ?? path.copy(using: &map) : nil
            let stroke = events.includesStroke ? stroked?.path ?? outline.flatMap {
                $0.inHostSpace ? $0.path : $0.path.copy(using: &map)
            } : nil
            region = .paths(fill: fill, rule: rule, stroke: stroke)
        }
        func drawing(_ paint: Vector.Paint?) -> Vector.Paint? {
            if case .empty = paint?.source { return nil }
            return paint
        }
        let order = style["paint-order"].flatMap(Vector.PaintOperation.order) ?? Vector.PaintOperation.allCases
        return (Vector(fill: drawing(filled), stroke: drawing(stroked), fillRule: rule, order: order), region)
    }

    private static func strokeOutline(_ path: CGPath, style: [String: String], transform: CGAffineTransform,
                                      viewport: CGSize, em: CGFloat = 16,
                                      includeUnpainted: Bool = false, includesDashPattern: Bool = true) -> (path: CGPath, inHostSpace: Bool)? {
        let width = strokeWidth(style, viewport: viewport, em: em)
        guard width > 0, includeUnpainted || style["stroke"].map({ $0 != "none" }) == true else { return nil }
        let cap: CGLineCap = switch style["stroke-linecap"] {
        case "round": .round
        case "square": .square
        default: .butt
        }
        let join: CGLineJoin = switch style["stroke-linejoin"] {
        case "round": .round
        case "bevel": .bevel
        default: .miter
        }
        let limit = length(style["stroke-miterlimit"]).flatMap { $0 >= 1 ? $0 : nil } ?? 4
        let nonScaling = style["vector-effect"] == "non-scaling-stroke"
        let determinant = transform.a * transform.d - transform.b * transform.c
        guard !nonScaling || (determinant.isFinite && determinant != 0) else { return nil }
        // A non-scaling outline is measured in the host viewport while paint stays in user coordinates.
        let centerline = nonScaling ? ReaderEPUBSVGClips.map(path, through: transform) : path
        let diagonal = hypot(viewport.width, viewport.height) / sqrt(2)
        let dashed = includesDashPattern ? dashedSVGPath(centerline, style: style, diagonal: diagonal, em: em) : centerline
        let outline = dashed.copy(strokingWithWidth: width, lineCap: cap, lineJoin: join, miterLimit: limit)
        return (outline, nonScaling)
    }

    private static func strokeWidth(_ style: [String: String], viewport: CGSize, em: CGFloat = 16) -> CGFloat {
        let diagonal = hypot(viewport.width, viewport.height) / sqrt(2)
        return strokeLength(style["stroke-width"], relative: diagonal, em: em, nonnegative: true) ?? 1
    }

    private static func strokeLength(_ value: String?, relative: CGFloat, em: CGFloat, nonnegative: Bool = false) -> CGFloat? {
        if let scalar = length(value, relative: relative, em: em) { return scalar }
        guard let value, let calculation = ReaderEPUBCSSMeasurement(value, nonnegative: nonnegative)
            ?? ReaderEPUBCSSMeasurement(value, dimension: .number, nonnegative: nonnegative) else { return nil }
        let result = calculation.resolve(relative: relative, em: em)
        return abs(result) <= 32_768 ? result : nil
    }

    private static func dashedSVGPath(_ path: CGPath, style: [String: String], diagonal: CGFloat, em: CGFloat) -> CGPath {
        guard let value = style["stroke-dasharray"], value.lowercased() != "none" else { return path }
        let tokens = ReaderEPUBCSS.components(value[...], separatedBy: ",").flatMap(ReaderEPUBCSS.words(in:))
        guard !tokens.isEmpty else { return path }
        var pattern = tokens.compactMap {
            strokeLength(String($0), relative: diagonal, em: em, nonnegative: true)
        }
        guard pattern.count == tokens.count, pattern.allSatisfy({ $0 >= 0 }),
              let metric = TextPath(path: path, startOffset: nil, authorLength: nil, em: 16, reversed: false) else {
            return path
        }
        let authorLength = length(style["pathLength"] ?? style["pathlength"])
        let scale = authorLength.flatMap { $0 > 0 ? metric.length / $0 : nil } ?? 1
        if !pattern.count.isMultiple(of: 2) { pattern += pattern }
        pattern = pattern.map { $0 * scale }
        let period = pattern.reduce(0, +)
        guard period.isFinite, period > 0,
              metric.length / period * CGFloat(pattern.count) <= 131_072 else { return path }
        let offset = (strokeLength(style["stroke-dashoffset"], relative: diagonal, em: em) ?? 0) * scale
        let phase = offset.isFinite ? offset.truncatingRemainder(dividingBy: period) : 0
        return path.copy(dashingWithPhase: phase < 0 ? phase + period : phase, lengths: pattern)
    }

    static func svgShape(_ element: ReaderEPUBChapter.Element, viewport: CGSize,
                         attributes: [String: String]? = nil, markers: ReaderEPUBSVGMarkers.Path? = nil) -> CGPath? {
        let attributes = attributes ?? element.attributes
        func x(_ key: String) -> CGFloat { svgGeometryLength(attributes[key], relative: viewport.width) ?? 0 }
        func y(_ key: String) -> CGFloat { svgGeometryLength(attributes[key], relative: viewport.height) ?? 0 }
        let origin = CGPoint(x: x("x"), y: y("y"))
        let size = CGSize(width: max(0, x("width")), height: max(0, y("height")))
        let rect = CGRect(origin: origin, size: size)
        func radii() -> (x: CGFloat, y: CGFloat) {
            let rx = svgGeometryLength(attributes["rx"], relative: viewport.width).flatMap { $0 >= 0 ? $0 : nil }
            let ry = svgGeometryLength(attributes["ry"], relative: viewport.height).flatMap { $0 >= 0 ? $0 : nil }
            return (rx ?? ry ?? 0, ry ?? rx ?? 0)
        }
        let vector: CGPath?
        switch element.name {
        case "rect":
            guard !rect.isEmpty else { return CGMutablePath() }
            let radius = radii()
            let rx = min(rect.width / 2, radius.x)
            let ry = min(rect.height / 2, radius.y)
            markers?.rectangle(rect, rx: rx, ry: ry)
            if rx == 0 || ry == 0 {
                vector = CGPath(rect: rect, transform: nil)
            } else {
                vector = CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
            }
        case "circle", "ellipse":
            let radius = svgGeometryLength(attributes["r"], relative: hypot(viewport.width, viewport.height) / sqrt(2)) ?? 0
            let resolvedRadii = element.name == "circle" ? (x: radius, y: radius) : radii()
            guard resolvedRadii.x > 0, resolvedRadii.y > 0 else { return CGMutablePath() }
            let ellipse = CGRect(x: x("cx") - resolvedRadii.x, y: y("cy") - resolvedRadii.y,
                                 width: 2 * resolvedRadii.x, height: 2 * resolvedRadii.y)
            markers?.ellipse(ellipse)
            vector = CGPath(ellipseIn: ellipse, transform: nil)
        case "line", "polyline", "polygon":
            let points = element.name == "line" ? [x("x1"), y("y1"), x("x2"), y("y2")] : numbers(attributes["points"] ?? "")
            let shape = CGMutablePath()
            if points.count >= 4, points.count.isMultiple(of: 2) {
                let first = CGPoint(x: points[0], y: points[1])
                shape.move(to: first)
                markers?.move(to: first)
                for index in stride(from: 2, to: points.count, by: 2) {
                    let point = CGPoint(x: points[index], y: points[index + 1])
                    shape.addLine(to: point)
                    markers?.line(to: point)
                }
                if element.name == "polygon" {
                    shape.closeSubpath()
                    markers?.close()
                }
            }
            vector = shape
        case "path": vector = svgPath(attributes["d"] ?? "", markers: markers)
        default: vector = nil
        }

        return vector
    }

    private enum SVGTransformBox {
        case viewport, fill, stroke

        init?(_ value: String?, hasLayoutBox: Bool) {
            switch value?.lowercased() {
            case nil, "view-box", "initial", "unset", "revert", "revert-layer": self = .viewport
            case "content-box" where hasLayoutBox, "border-box" where hasLayoutBox: self = .viewport
            case "fill-box", "content-box": self = .fill
            case "stroke-box", "border-box": self = .stroke
            default: return nil
            }
        }
    }

    private static func svgObjectTransformBox(_ style: [String: String]) -> SVGTransformBox? {
        guard transformValue(style) != nil,
              let box = SVGTransformBox(style["transform-box"], hasLayoutBox: false), box != .viewport else { return nil }
        return box
    }

    static func supportsSVGTransform(_ element: ReaderEPUBChapter.Element, style: [String: String],
                                     outerViewport: Bool = false, allowsContainerBox: Bool = false) -> Bool {
        let viewport = CGRect(x: 0, y: 0, width: 100, height: 100)
        let frame = outerViewport ? viewport : nil
        let usesGeometry = element.name == "image" || ReaderEPUBMarkup.svgTextRoots.contains(element.name)
            || (allowsContainerBox && (element.name == "use" || Composer.isTransformGroup(element)))
        return svgTransform(element, style: style, view: viewport, em: 16,
                            cssTransform: false, outerFrame: frame,
                            shape: element.name == "foreignobject" ? CGPath(rect: viewport, transform: nil) : nil,
                            referenceBox: usesGeometry ? viewport : nil,
                            pageViewport: viewport.size, checking: true) != nil
    }

    private static func foreignViewport(_ style: [String: String], viewport: CGSize, em: CGFloat) -> CGRect {
        CGRect(x: svgGeometryLength(style["x"], relative: viewport.width, em: em) ?? 0,
               y: svgGeometryLength(style["y"], relative: viewport.height, em: em) ?? 0,
               width: max(0, svgGeometryLength(style["width"], relative: viewport.width, em: em) ?? 0),
               height: max(0, svgGeometryLength(style["height"], relative: viewport.height, em: em) ?? 0))
    }

    private static func svgImageViewport(_ style: [String: String], viewport: CGSize, natural: CGSize?) -> CGRect? {
        let width = svgGeometryLength(style["width"], relative: viewport.width)
        let height = svgGeometryLength(style["height"], relative: viewport.height)
        var size = CGSize(width: width ?? 0, height: height ?? 0)
        if let natural, natural.width > 0, natural.height > 0 {
            size.width = width ?? height.map { $0 * natural.width / natural.height } ?? natural.width
            size.height = height ?? width.map { $0 * natural.height / natural.width } ?? natural.height
        }
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
        return CGRect(x: svgGeometryLength(style["x"], relative: viewport.width) ?? 0,
                      y: svgGeometryLength(style["y"], relative: viewport.height) ?? 0,
                      width: size.width, height: size.height)
    }

    private static func transformValue(_ style: [String: String]) -> String? {
        guard let transform = style["transform"],
              !["none", "initial", "unset", "revert", "revert-layer"].contains(transform.lowercased()) else { return nil }
        return transform
    }

    private static func htmlTransform(_ value: String, style: [String: String], border: CGRect, content: CGRect,
                                      em: CGFloat, viewport: CGSize) -> CGAffineTransform? {
        let reference: CGRect
        switch style["transform-box"]?.lowercased() {
        case "content-box", "fill-box": reference = content
        case nil, "border-box", "stroke-box", "view-box", "initial", "unset", "revert", "revert-layer": reference = border
        default: return nil
        }
        return transformMatrix(value, origin: style["transform-origin"], reference: reference,
                               defaultOrigin: CGPoint(x: reference.midX, y: reference.midY), em: em, pageViewport: viewport)
    }

    static func svgTransform(_ element: ReaderEPUBChapter.Element, style: [String: String], view: CGRect,
                             em: CGFloat, cssTransform: Bool, outerFrame: CGRect? = nil, shape: CGPath? = nil,
                             referenceBox: CGRect? = nil, pageViewport: CGSize? = nil, checking: Bool = false) -> CGAffineTransform? {
        guard let value = transformValue(style) else { return .identity }
        guard let box = SVGTransformBox(style["transform-box"], hasLayoutBox: outerFrame != nil) else { return nil }
        let reference: CGRect
        switch box {
        case .viewport:
            reference = outerFrame ?? view
        case .fill, .stroke:
            if let referenceBox {
                reference = referenceBox
                break
            }
            guard svgShapeNames.contains(element.name) || shape != nil else { return nil }
            if checking {
                reference = view
            } else {
                guard let outline = shape ?? svgShape(element, viewport: view.size, attributes: style) else { return nil }
                let fill = outline.boundingBoxOfPath
                if box == .stroke, let stroke = strokeOutline(outline, style: style, transform: .identity, viewport: view.size,
                                                              em: em, includesDashPattern: false) {
                    reference = fill.union(stroke.path.boundingBoxOfPath)
                } else { reference = fill.isNull ? .zero : fill }
            }
        }
        let defaultOrigin: CGPoint
        if cssTransform, outerFrame != nil {
            defaultOrigin = CGPoint(x: reference.midX, y: reference.midY)
        } else if cssTransform || style["transform-box"] != nil {
            defaultOrigin = reference.origin
        } else {
            defaultOrigin = .zero
        }
        return transformMatrix(value, origin: style["transform-origin"], reference: reference, defaultOrigin: defaultOrigin,
                               em: em, pageViewport: pageViewport, defaultViewport: view.size)
    }

    private static func transformMatrix(_ value: String, origin: String?, reference: CGRect, defaultOrigin: CGPoint,
                                        em: CGFloat, pageViewport: CGSize?, defaultViewport: CGSize? = nil) -> CGAffineTransform? {
        guard let matrix = affine(value, reference: reference.size, em: em, pageViewport: pageViewport) else { return nil }
        let pivot: CGPoint
        if let origin, !["initial", "unset", "revert", "revert-layer"].contains(origin.lowercased()) {
            var positions = ReaderEPUBCSS.words(in: origin[...])
            if positions.count == 3 {
                let depth = positions.removeLast()
                guard !depth.contains("%"), let z = ReaderEPUBCSSMeasurement(String(depth)),
                      z.resolve(relative: 0, em: em) == 0
                else { return nil }
            }
            guard (1...2).contains(positions.count),
                  let position = ReaderEPUBMaskImage.Position.parse(positions.joined(separator: " "), forBasicShape: true)
            else { return nil }
            let viewport = pageViewport ?? defaultViewport ?? reference.size
            pivot = CGPoint(x: reference.minX + position.x.offset(freeSpace: reference.width, em: em, viewport: viewport),
                            y: reference.minY + position.y.offset(freeSpace: reference.height, em: em, viewport: viewport))
        } else {
            pivot = defaultOrigin
        }
        let transform = CGAffineTransform(translationX: -pivot.x, y: -pivot.y).concatenating(matrix)
            .concatenating(.init(translationX: pivot.x, y: pivot.y))
        return [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
            ? transform : nil
    }

    static func affine(_ source: String) -> CGAffineTransform? {
        affine(source, reference: .zero, em: 16, pageViewport: nil)
    }

    private static func affine(_ source: String, reference: CGSize, em: CGFloat, pageViewport: CGSize?) -> CGAffineTransform? {
        guard source.utf8.count <= 16_384 else { return nil }
        var result = CGAffineTransform.identity
        var rest = source.drop(while: { $0.isWhitespace || $0 == "," })
        func angle(_ value: Substring) -> CGFloat? {
            transformAngle(value) ?? ReaderEPUBCSSMeasurement(String(value), dimension: .angle)?.resolve(relative: 0, em: em)
        }
        func distance(_ value: Substring, relative: CGFloat) -> CGFloat? {
            length(String(value), relative: relative, em: em)
                ?? ReaderEPUBCSSMeasurement(String(value), allowsViewportUnits: pageViewport != nil)?
                    .resolve(relative: relative, em: em, viewport: pageViewport)
        }
        func number(_ value: Substring) -> CGFloat? {
            ReaderEPUBCSSMeasurement.numberOrPercentage(String(value))
        }
        while !rest.isEmpty {
            guard let function = ReaderEPUBCSS.filterFunction(in: rest) else { return nil }
            let name = function.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = ReaderEPUBCSS.components(function.arguments, separatedBy: ",")
            let split = parts.map(ReaderEPUBCSS.words)
            guard split.allSatisfy({ !$0.isEmpty }) else { return nil }
            let arguments = split.flatMap { $0 }
            let step: CGAffineTransform
            switch (name, arguments.count) {
            case ("matrix", 6):
                let values = arguments.compactMap(number)
                guard values.count == 6 else { return nil }
                step = .init(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            case ("translate", 1...2), ("translatex", 1):
                guard let x = distance(arguments[0], relative: reference.width),
                      let y = arguments.count == 1 ? 0 : distance(arguments[1], relative: reference.height) else { return nil }
                step = .init(translationX: x, y: y)
            case ("translatey", 1):
                guard let y = distance(arguments[0], relative: reference.height) else { return nil }
                step = .init(translationX: 0, y: y)
            case ("translate3d", 3):
                guard !arguments[2].contains("%"), distance(arguments[2], relative: 0) == 0,
                      let x = distance(arguments[0], relative: reference.width),
                      let y = distance(arguments[1], relative: reference.height) else { return nil }
                step = .init(translationX: x, y: y)
            case ("scale", 1...2):
                guard let x = number(arguments[0]), let y = number(arguments[arguments.count - 1]) else { return nil }
                step = .init(scaleX: x, y: y)
            case ("scalex", 1), ("scaley", 1):
                guard let scale = number(arguments[0]) else { return nil }
                step = name == "scalex" ? .init(scaleX: scale, y: 1) : .init(scaleX: 1, y: scale)
            case ("rotate", 1), ("rotatez", 1):
                guard let value = angle(arguments[0]) else { return nil }
                step = .init(rotationAngle: value)
            case ("rotate", 3):
                guard let value = angle(arguments[0]), let x = distance(arguments[1], relative: reference.width),
                      let y = distance(arguments[2], relative: reference.height) else { return nil }
                step = CGAffineTransform(translationX: x, y: y).rotated(by: value).translatedBy(x: -x, y: -y)
            case ("skew", 1...2), ("skewx", 1):
                guard let x = angle(arguments[0]),
                      let y = arguments.count == 1 ? 0 : angle(arguments[1]) else { return nil }
                step = .init(a: 1, b: tan(y), c: tan(x), d: 1, tx: 0, ty: 0)
            case ("skewy", 1):
                guard let y = angle(arguments[0]) else { return nil }
                step = .init(a: 1, b: tan(y), c: 0, d: 1, tx: 0, ty: 0)
            default: return nil
            }
            result = step.concatenating(result)
            guard [result.a, result.b, result.c, result.d, result.tx, result.ty].allSatisfy(\.isFinite) else { return nil }
            rest = function.rest.drop(while: { $0.isWhitespace || $0 == "," })
        }
        return result
    }

    static func supportsPathDataSize(_ source: String) -> Bool {
        source.utf8.count <= 256 * 1024
    }

    // CSS path() requires complete, valid geometry. SVG path data retains complete segments at an error.
    static func path(_ source: String) -> CGPath? {
        parsePath(source, markers: nil, recover: false)
    }

    private static func svgPath(_ source: String, markers: ReaderEPUBSVGMarkers.Path?) -> CGPath? {
        parsePath(source, markers: markers, recover: true)
    }

    private struct PathDataScanner {
        let bytes: [UInt8]
        var index = 0

        var next: UInt8? { index < bytes.count ? bytes[index] : nil }

        mutating func skipWhitespace() {
            while let next, next == 32 || next == 9 || next == 10 || next == 13 { index += 1 }
        }

        mutating func consume(_ byte: UInt8) -> Bool {
            guard next == byte else { return false }
            index += 1
            return true
        }

        mutating func command() -> Character? {
            guard let next, (65...90).contains(next) || (97...122).contains(next) else { return nil }
            index += 1
            return Character(UnicodeScalar(next))
        }

        private mutating func skipDigits() -> Bool {
            let start = index
            while let next, (48...57).contains(next) { index += 1 }
            return index > start
        }

        mutating func number() -> CGFloat? {
            let start = index
            _ = consume(43) || consume(45)
            var hasDigits = skipDigits()
            if consume(46) { hasDigits = skipDigits() || hasDigits }
            guard hasDigits else { return nil }
            if consume(69) || consume(101) {
                _ = consume(43) || consume(45)
                guard skipDigits() else { return nil }
            }
            guard let value = Double(String(decoding: bytes[start..<index], as: UTF8.self)), value.isFinite else { return nil }
            return CGFloat(value)
        }

        mutating func flag() -> CGFloat? {
            if consume(48) { return 0 }
            if consume(49) { return 1 }
            return nil
        }
    }

    private static func parsePath(_ source: String, markers: ReaderEPUBSVGMarkers.Path?, recover: Bool) -> CGPath? {
        guard supportsPathDataSize(source) else { return nil }
        var scanner = PathDataScanner(bytes: Array(source.utf8))
        let path = CGMutablePath()
        func invalid() -> CGPath? { recover ? path : nil }
        scanner.skipWhitespace()
        guard let firstCommand = scanner.next, firstCommand == 77 || firstCommand == 109 else { return invalid() }
        var current = CGPoint.zero
        var first = CGPoint.zero
        var command: Character = "M"
        var lastControl: CGPoint?
        var previous = ""
        var values: [CGFloat] = []
        values.reserveCapacity(7)
        while scanner.next != nil {
            let explicit = scanner.command()
            if let explicit { command = explicit }
            let operation = command.uppercased()
            let relative = String(command) != operation
            if operation == "Z" {
                path.closeSubpath()
                markers?.close()
                current = first
                command = " "
                previous = operation
                lastControl = nil
                scanner.skipWhitespace()
                continue
            }
            let count: Int
            switch operation {
            case "M", "L", "T": count = 2
            case "H", "V": count = 1
            case "Q", "S": count = 4
            case "C": count = 6
            case "A": count = 7
            default: return invalid()
            }
            values.removeAll(keepingCapacity: true)
            for parameter in 0..<count {
                scanner.skipWhitespace()
                if (explicit == nil || parameter > 0), scanner.consume(44) { scanner.skipWhitespace() }
                if operation == "A", parameter == 3 || parameter == 4 {
                    // Arc flags occupy one digit and can be packed together with the next number.
                    guard let flag = scanner.flag() else { return invalid() }
                    values.append(flag)
                } else {
                    guard let value = scanner.number() else { return invalid() }
                    if operation == "A", parameter == 2 {
                        values.append(value.truncatingRemainder(dividingBy: 360) * .pi / 180)
                    } else {
                        guard abs(value) <= 32_768 else { return invalid() }
                        values.append(value)
                    }
                }
            }
            let base = relative ? current : .zero
            func point(_ i: Int) -> CGPoint { CGPoint(x: base.x + values[i], y: base.y + values[i + 1]) }
            func reflectedControl() -> CGPoint {
                guard let lastControl else { return current }
                return CGPoint(x: current.x * 2 - lastControl.x, y: current.y * 2 - lastControl.y)
            }
            switch operation {
            case "M":
                current = point(0)
                path.move(to: current)
                markers?.move(to: current)
                first = current
                command = relative ? "l" : "L"
            case "L":
                current = point(0)
                path.addLine(to: current)
                markers?.line(to: current)
            case "H":
                current.x = base.x + values[0]
                path.addLine(to: current)
                markers?.line(to: current)
            case "V":
                current.y = base.y + values[0]
                path.addLine(to: current)
                markers?.line(to: current)
            case "C", "S":
                let first = operation == "C" ? point(0) : (previous == "C" || previous == "S") ? reflectedControl() : current
                let second = point(count - 4)
                current = point(count - 2)
                path.addCurve(to: current, control1: first, control2: second)
                markers?.curve(to: current, controls: [first, second])
                lastControl = second
            case "Q", "T":
                let control = operation == "Q" ? point(0) : (previous == "Q" || previous == "T") ? reflectedControl() : current
                current = point(count - 2)
                path.addQuadCurve(to: current, control: control)
                markers?.curve(to: current, controls: [control])
                lastControl = control
            case "A":
                let end = point(5)
                guard appendArc(to: path, from: current, end: end, radii: CGSize(width: values[0], height: values[1]),
                                rotation: values[2], large: values[3] == 1, sweep: values[4] == 1, markers: markers) else { return invalid() }
                current = end
            default: return invalid()
            }
            previous = operation
            scanner.skipWhitespace()
        }
        return path
    }

    /// Converts SVG endpoint parameters to a transformed Core Graphics circular arc.
    static func appendArc(to path: CGMutablePath, from start: CGPoint, end: CGPoint, radii: CGSize,
                          rotation: CGFloat, large: Bool, sweep: Bool, markers: ReaderEPUBSVGMarkers.Path? = nil) -> Bool {
        if start == end { return true }
        var rx = abs(radii.width)
        var ry = abs(radii.height)
        if rx == 0 || ry == 0 {
            path.addLine(to: end)
            markers?.line(to: end)
            return true
        }
        let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let local = CGPoint(x: start.x - midpoint.x, y: start.y - midpoint.y)
            .applying(CGAffineTransform(rotationAngle: -rotation))
        var x = local.x / rx
        var y = local.y / ry
        let scale = hypot(x, y)
        guard scale > 0, scale.isFinite else { return false }
        if scale > 1 {
            rx *= scale
            ry *= scale
            x /= scale
            y /= scale
        }
        let side: CGFloat = large == sweep ? -1 : 1
        let diagonal = min(1, scale)
        let distance = side * sqrt(max(0, 1 - diagonal * diagonal))
        let centerX = (y / diagonal) * distance
        let centerY = (-x / diagonal) * distance
        let center = CGPoint(x: centerX * rx, y: centerY * ry)
            .applying(CGAffineTransform(rotationAngle: rotation))
        guard rx.isFinite, ry.isFinite, center.x.isFinite, center.y.isFinite else { return false }
        let begin = atan2(y - centerY, x - centerX)
        let finish = atan2(-y - centerY, -x - centerX)
        var delta = finish - begin
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        let ellipse = CGAffineTransform(translationX: midpoint.x + center.x, y: midpoint.y + center.y)
            .rotated(by: rotation).scaledBy(x: rx, y: ry)
        path.addRelativeArc(center: .zero, radius: 1, startAngle: begin, delta: delta, transform: ellipse)
        if let markers {
            func tangent(at angle: CGFloat) -> CGFloat {
                let rotationMap = CGAffineTransform(rotationAngle: rotation)
                let direction = sweep ? CGFloat(1) : -1
                let point = CGPoint(x: -rx * sin(angle) * direction, y: ry * cos(angle) * direction).applying(rotationMap)
                return atan2(point.y, point.x)
            }
            markers.append(to: end, outgoing: tangent(at: begin), incoming: tangent(at: finish))
        }
        return true
    }
}
