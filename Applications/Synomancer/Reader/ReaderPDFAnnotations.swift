@_spi(PDFRendering) import PDFCore
@_spi(Rendering) import GraphicsCore
@_spi(PDFRendering) import PDFRenderer
import MVG
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import struct PDFCatalogCore.PDFCatalogAnnotation
import struct PDFCore.PDFSnapshotAnnotation
import struct PDFCore.PDFNativeSnapshot
import struct PDFCore.PDFSnapshotDrawing
import struct PDFCore.PDFAnnotationHatch
import struct PDFCore.PDFStampImage
import struct PDFCore.PDFVectorStamp
import struct PDFCore.PDFTextBoxStyle
import struct PDFCore.PDFInkColor
import struct PDFCore.PDFPenStyle
import enum PDFCore.PDFPageEdit
import enum PDFCore.PDFMarkupStyle
import enum PDFCore.PDFTextAnnotationIconType

#if os(macOS)
typealias AnnotationColor = NSColor
typealias AnnotationFont = NSFont
#else
typealias AnnotationColor = UIColor
typealias AnnotationFont = UIFont
#endif

private struct ReaderPDFAnnotationTextLayout {
    let lines: [PDFShapedText.Line]
    let height: Double

    init(_ string: String, font: AnnotationFont, width: Double) {
        lines = (try? PDFShapedText(string, font: font.fontName, size: font.pointSize, width: max(1, width)))?.lines ?? []
        height = lines.last.map { $0.origin.y + $0.descent } ?? font.pointSize
    }

    func append(to artwork: inout ReaderPDFToolArtwork, in frame: Rect2D, color: ReaderPDFToolArtwork.Color) {
        guard !frame.isEmpty else { return }
        let top = min(frame.maxY, frame.midY + height / 2)
        let clip = ReaderPDFToolGeometry.rectangle(frame)
        for line in lines {
            let offset = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: frame.minX, ty: top - line.origin.y)
            if let path = try? Geometry64.apply(offset, to: line.elements()) { artwork.fill(path, color, clip: clip) }
        }
    }
}

struct ReaderPDFUnderlineWave {
    let path: [PathElement2D]
    let stroke: Double

    init(region: CGRect) {
        stroke = min(0.6, min(region.width, region.height) / 4)
        let amplitude = min(0.75, region.height / 5)
        let left = region.minX + stroke / 2
        let width = region.width - stroke
        // Text quadrilaterals include the space below the glyphs.
        let inset = min(0.75, region.height * 0.055)
        let baseline = region.minY + inset - stroke / 2 - amplitude
        let waves = max(1, Int(min(128, width / 6).rounded()))
        let period = width / CGFloat(waves)
        let segments = waves * 2
        let wave = PathBuffer2D()
        wave.append(.move(Point2D(x: left, y: baseline)))
        for index in 0..<segments {
            let x = left + CGFloat(index) * period / 2
            let peak = (index.isMultiple(of: 2) ? 1 : -1) * amplitude * 4 / 3
            wave.append(.cubic(Point2D(x: x + period / 6, y: baseline + peak),
                               Point2D(x: x + period / 3, y: baseline + peak),
                               Point2D(x: x + period / 2, y: baseline)))
        }
        path = wave.elements
    }

    var paintedBounds: CGRect { ReaderPDFToolGeometry.bounds(path)?.insetBy(dx: -stroke / 2, dy: -stroke / 2).platform ?? .null }
}

private extension Point2D {
    init(_ p: CGPoint) { self.init(x: p.x, y: p.y) }
}

private extension Rect2D {
    init(_ r: CGRect) { self.init(x: r.minX, y: r.minY, width: r.width, height: r.height) }
    init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: Point2D(x: x, y: y), size: Size2D(width: width, height: height))
    }

    var minX: Double { origin.x }
    var minY: Double { origin.y }
    var maxX: Double { origin.x + size.width }
    var maxY: Double { origin.y + size.height }
    var midX: Double { origin.x + size.width / 2 }
    var midY: Double { origin.y + size.height / 2 }
    var width: Double { size.width }
    var height: Double { size.height }
    var isEmpty: Bool { width <= 0 || height <= 0 }
    var platform: CGRect { CGRect(x: minX, y: minY, width: width, height: height) }

    func insetBy(dx: Double, dy: Double) -> Self {
        Self(x: minX + dx, y: minY + dy, width: width - dx * 2, height: height - dy * 2)
    }

    func contains(_ point: Point2D) -> Bool {
        minX <= point.x && point.x <= maxX && minY <= point.y && point.y <= maxY
    }

    func intersection(_ other: Self) -> Self {
        let x = max(minX, other.minX), y = max(minY, other.minY)
        return Self(x: x, y: y, width: max(0, min(maxX, other.maxX) - x), height: max(0, min(maxY, other.maxY) - y))
    }

    func union(_ other: Self) -> Self {
        let x = min(minX, other.minX), y = min(minY, other.minY)
        return Self(x: x, y: y, width: max(maxX, other.maxX) - x, height: max(maxY, other.maxY) - y)
    }
}

private enum ReaderPDFToolGeometry {
    static func path(_ points: [Point2D], closed: Bool = false) -> [PathElement2D] {
        guard let first = points.first else { return [] }
        var path: [PathElement2D] = [.move(first)]
        path.append(contentsOf: points.dropFirst().map(PathElement2D.line))
        if closed { path.append(.close) }
        return path
    }

    static func bounds(_ elements: [PathElement2D]) -> Rect2D? {
        guard !elements.isEmpty else { return nil }
        return try? PathMeasure.bounds(of: elements, transformedBy: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
    }

    static func pen(_ width: Double, dash: [Double] = []) throws -> GraphicsCore.StrokeStyle {
        try GraphicsCore.StrokeStyle(width: width, join: .round, startCap: .round, endCap: .round,
                                     miterLimit: 1, dash: dash)
    }

    static func contains(_ point: Point2D, in path: [PathElement2D], stroke: Double? = nil) -> Bool {
        guard !path.isEmpty else { return false }
        do {
            let area = try stroke.map { try pen($0).strokeOutline(path) } ?? path
            return try PathMeasure(area, tolerance: 0.05).contains(point, rule: .nonZero)
        } catch { return false }
    }

    static func ellipse(_ rect: Rect2D) -> [PathElement2D] {
        let path = PathBuffer2D()
        path.ellipse(rect)
        return path.elements
    }

    static func rectangle(_ rect: Rect2D, radius: Double = 0) -> [PathElement2D] {
        let path = PathBuffer2D()
        path.rectangle(rect, radius: radius)
        return path.elements
    }
}

enum ReaderPDFPenDrawing {
    static func artwork(_ paths: [[CGPoint]], style: ReaderPDFPenStyle, smooth: Bool = true) -> ReaderPDFToolArtwork {
        let color = style.color ?? .init(red: 1, green: 0, blue: 0, alpha: 1)
        let path = (try? outlines(paths.map { $0.map(Point2D.init) }, width: style.width,
                                  variable: style.variableWidth, smooth: smooth)) ?? []
        return ReaderPDFToolArtwork().filling(path, with: color, opacity: style.opacity)
    }

    static func contains(_ point: CGPoint, in strokes: [[CGPoint]], width: Double) -> Bool {
        let path = (try? outlines(strokes.map { $0.map(Point2D.init) }, width: width, variable: false)) ?? []
        return ReaderPDFToolGeometry.contains(Point2D(point), in: path)
    }

    /// Keep pressure sections in one fill so a translucent nib never darkens at a joint.
    static func outlines(_ paths: [[Point2D]], width: Double, variable: Bool, smooth: Bool = true) throws -> [PathElement2D] {
        let pen = try ReaderPDFToolGeometry.pen(width)
        var result = [PathElement2D]()
        for points in paths where points.count > 1 {
            let first = points[0]
            if points.dropFirst().allSatisfy({ $0 == first }) {
                result += ReaderPDFToolGeometry.ellipse(Rect2D(x: first.x - width / 2, y: first.y - width / 2,
                                                                width: width, height: width))
                continue
            }
            let last = points.count - 1
            var curve: [PathElement2D] = [.move(first)]
            for index in 0..<last {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                let start = points[index], end = points[index + 1]
                let segment: PathElement2D
                if smooth && last > 1 {
                    let previous = points[max(0, index - 1)], next = points[min(last, index + 2)]
                    let p = Point2D(x: start.x + (end.x - previous.x) / 6, y: start.y + (end.y - previous.y) / 6)
                    let q = Point2D(x: end.x + (start.x - next.x) / 6, y: end.y + (start.y - next.y) / 6)
                    segment = .cubic(p, q, end)
                } else {
                    segment = .line(end)
                }
                if variable && last > 1 {
                    let t = (Double(index) + 0.5) / Double(last)
                    let nib = try ReaderPDFToolGeometry.pen(width * (0.5 + 0.5 * sin(t * .pi)))
                    result += try nib.strokeOutline([.move(start), segment])
                } else {
                    curve.append(segment)
                }
            }
            if curve.count > 1 { result += try pen.strokeOutline(curve) }
        }
        return result
    }
}

/// Native geometry shared by editing tools and the saved annotation appearance.
struct ReaderPDFToolArtwork {
    typealias Color = ReaderPDFAnnotationStyle.Color

    private struct Layer {
        let path: [PathElement2D]
        let paint: GraphicsCore.Paint
        let clip: [PathElement2D]?
    }

    private var layers: [Layer] = []
    private static let resources = Result { try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0) }

    func filling(_ path: [PathElement2D], with color: Color, opacity: Double = 1) -> Self {
        var copy = self
        copy.fill(path, color, opacity: opacity)
        return copy
    }

    mutating func fill(_ path: [PathElement2D], _ color: Color, opacity: Double = 1, clip: [PathElement2D]? = nil) {
        guard !path.isEmpty, (0...1).contains(opacity),
              let ink = try? SRGBA(color.red, color.green, color.blue, color.alpha * opacity),
              let paint = try? GraphicsCore.Paint(fill: .solid(ink)) else { return }
        layers.append(Layer(path: path, paint: paint, clip: clip))
    }

    mutating func stroke(_ path: [PathElement2D], _ color: Color, width: Double,
                         dash: [Double] = [], opacity: Double = 1, clip: [PathElement2D]? = nil) {
        guard !path.isEmpty, (0...1).contains(opacity),
              let ink = try? SRGBA(color.red, color.green, color.blue, color.alpha * opacity),
              let stroke = try? ReaderPDFToolGeometry.pen(width, dash: dash),
              let paint = try? GraphicsCore.Paint(fill: nil, stroke: .solid(ink), style: stroke) else { return }
        layers.append(Layer(path: path, paint: paint, clip: clip))
    }

    mutating func append(_ other: Self) { layers += other.layers }

    /// Read back just the artwork's intersection with the viewport on the view's pixel grid.
    func raster(in viewport: CGRect, scale: Double, yUp: Bool = false) throws -> (RasterPixels, CGRect)? {
        guard scale.isFinite, scale > 0, !viewport.isEmpty, !viewport.isInfinite else { return nil }
        let view = Rect2D(viewport)
        var extent: Rect2D?
        for layer in layers {
            guard var bounds = ReaderPDFToolGeometry.bounds(layer.path) else { continue }
            if let style = layer.paint.style {
                let r = style.width / 2
                bounds = bounds.insetBy(dx: -r, dy: -r)
            }
            if let clip = layer.clip, let region = ReaderPDFToolGeometry.bounds(clip) {
                bounds = bounds.intersection(region)
            }
            extent = extent.map { $0.union(bounds) } ?? bounds
        }
        guard let hit = extent?.insetBy(dx: -1, dy: -1).intersection(view), !hit.isEmpty else { return nil }
        let density = min(scale, 4094 / max(hit.width, hit.height))
        let left = floor(hit.minX * density), right = ceil(hit.maxX * density)
        let minY = yUp ? view.minY + view.maxY - hit.maxY : hit.minY
        let maxY = yUp ? view.minY + view.maxY - hit.minY : hit.maxY
        let top = floor(minY * density), bottom = ceil(maxY * density)
        let frame = Rect2D(x: left / density, y: top / density, width: (right - left) / density,
                           height: (bottom - top) / density)
        let transform = Affine2D(a: density, b: 0, c: 0, d: yUp ? -density : density, tx: -left,
                                 ty: yUp ? (view.minY + view.maxY) * density - top : -top)
        let recorder = try MVGRecorder(bounds: hit, resources: Self.resources.get())
        for layer in layers {
            if let clip = layer.clip {
                try recorder.save()
                try recorder.clip(clip, rule: .nonZero)
                try recorder.draw(path: layer.path, paint: layer.paint)
                try recorder.restore()
            } else {
                try recorder.draw(path: layer.path, paint: layer.paint)
            }
        }
        let list = try recorder.finish()
        let pixels = try PDFMetalDocument.rasterArtwork(list, pageToPixels: transform,
                                                        width: Int(right - left), height: Int(bottom - top))
        return (pixels, frame.platform)
    }

    static func polyline(_ points: [CGPoint], closed: Bool = false, color: Color, width: Double) -> Self {
        var result = Self()
        result.stroke(ReaderPDFToolGeometry.path(points.map(Point2D.init), closed: closed), color, width: width)
        return result
    }

    static func cloud(_ points: [CGPoint], spacing: Double, color: Color) -> Self {
        var result = Self()
        result.stroke(ReaderPDFShapeDrawing.cloudPath(points.map(Point2D.init), spacing: spacing), color, width: 1.25)
        return result
    }

    static func rectangle(_ rect: CGRect, color: Color, width: Double, oval: Bool = false) -> Self {
        var result = Self()
        let path = oval ? ReaderPDFToolGeometry.ellipse(Rect2D(rect)) : ReaderPDFToolGeometry.rectangle(Rect2D(rect))
        result.stroke(path, color, width: width)
        return result
    }

    static func signature(_ name: String, in rect: CGRect, color: Color) -> Self {
        guard let line = (try? PDFShapedText(name, font: "SnellRoundhand", size: 72))?.lines.first,
              let glyphs = try? line.elements(), let ink = ReaderPDFToolGeometry.bounds(glyphs), !ink.isEmpty,
              !rect.isEmpty else { return Self() }
        let scale = min(rect.width / ink.width, rect.height / ink.height)
        let placement = Affine2D(a: scale, b: 0, c: 0, d: -scale,
                                 tx: rect.midX - ink.midX * scale, ty: rect.midY + ink.midY * scale)
        guard let path = try? Geometry64.apply(placement, to: glyphs) else { return Self() }
        return Self().filling(path, with: color)
    }

    static func hatch(_ pattern: PDFAnnotationHatch, bounds: CGRect, color: Color) -> Self {
        var result = Self()
        let rect = Rect2D(bounds)
        let path = pattern.elements(in: rect)
        let clip = ReaderPDFToolGeometry.rectangle(rect)
        if pattern.filled { result.fill(path, color, clip: clip) }
        else { result.stroke(path, color, width: pattern.width, clip: clip) }
        return result
    }
}

enum ReaderPDFShapeDrawing {
    static func style(for mark: ReaderPDFMark, stroke: ReaderPDFAnnotationStyle.Color?) -> ReaderPDFShapeStyle {
        if let style = mark.shapeStyle { return style }
        let native = mark.nativeStyle
        let width = min(24, max(0.5, native?.lineWidth ?? 2))
        // Stored border styles use 1 for dashed and line endings use 0 for None.
        let line = ReaderPDFShapeStyle.Line.allCases.first { $0.dashes == native?.dashPattern }
            ?? (native?.borderStyle == 1 ? .dashed : .solid)
        let hasStart = native?.startLine.map { $0 != 0 } ?? false
        let hasEnd = native?.endLine.map { $0 != 0 } ?? true
        return ReaderPDFShapeStyle(width: width, line: line,
                                   ends: hasStart ? .doubleArrow : hasEnd ? .arrow : .none,
                                   stroke: native?.lineWidth == 0 ? nil : stroke, fill: native?.interiorColor)
    }

    static func contains(_ candidate: CGPoint, in mark: ReaderPDFMark, tolerance: Double) -> Bool {
        let point = Point2D(candidate)
        let bounds = Rect2D(mark.bounds).insetBy(dx: -tolerance, dy: -tolerance)
        guard bounds.contains(point) else { return false }
        let width = mark.shapeStyle?.width ?? mark.nativeStyle?.lineWidth ?? 2
        if mark.kind == .arrow {
            guard let endpoints = mark.paths?.first?.map(Point2D.init), endpoints.count == 2 else { return false }
            let heads = arrowheads(endpoints, ends: style(for: mark, stroke: nil).ends, width: width)
            return heads.contains { ReaderPDFToolGeometry.contains(point, in: $0) }
                || ReaderPDFToolGeometry.contains(point, in: ReaderPDFToolGeometry.path(endpoints) + heads.flatMap { $0 },
                                                   stroke: width + 2 * tolerance)
        }
        if mark.kind == .ellipse {
            return ReaderPDFToolGeometry.contains(point, in: ReaderPDFToolGeometry.ellipse(bounds))
        }
        return mark.kind == .rectangle
    }

    struct Contours {
        let path: [PathElement2D]
        let border: [PathElement2D]?
        let heads: [[PathElement2D]]
        let closed: Bool
        let dash: [Double]
    }

    static func contours(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle, bounds: Rect2D,
                         endpoints: [Point2D], vertex: ReaderPDFVertexShape? = nil) -> Contours {
        if let vertex {
            return Contours(path: ReaderPDFAnnotations.vertexOutline(vertex, style: style), border: nil,
                            heads: [], closed: vertex.closed, dash: style.line.dashes.map { Double($0) })
        }
        let path = outline(kind, style: style, bounds: bounds, endpoints: endpoints)
        let heads = kind == .arrow ? arrowheads(endpoints, ends: style.ends, width: style.width) : []
        let border: [PathElement2D]?
        if style.line == .scalloped, !(kind == .rectangle && style.cloud != nil),
           let ink = ReaderPDFToolGeometry.bounds(path) {
            let intensity = style.cloud.map { 1 + $0.intensity / 2 } ?? 1
            let spacing = max(4, style.width * 2 * intensity, max(bounds.width, bounds.height) / 120)
            border = scallopedBorder(kind, bounds: ink, endpoints: endpoints, spacing: spacing)
        } else {
            border = nil
        }
        return Contours(path: path, border: border, heads: heads, closed: kind != .arrow,
                        dash: style.line.dashes.map { Double($0 * max(1, style.width / 2)) })
    }

    static func artwork(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle,
                        bounds: CGRect, endpoints: [CGPoint] = [], vertex: ReaderPDFVertexShape? = nil) -> ReaderPDFToolArtwork {
        let geometry = contours(kind, style: style, bounds: Rect2D(bounds), endpoints: endpoints.map(Point2D.init), vertex: vertex)
        var result = ReaderPDFToolArtwork()
        if geometry.closed {
            if let color = style.fill { result.fill(geometry.path, color, opacity: style.opacity) }
            if style.pattern != .none, let bounds = ReaderPDFToolGeometry.bounds(geometry.path) {
                let hatch = PDFAnnotationHatch(.init(rawValue: style.pattern.rawValue) ?? .none, angle: style.patternRotation ?? 0)
                let path = hatch.elements(in: bounds)
                let stroke = style.stroke ?? .init(red: 0, green: 0, blue: 0, alpha: 1)
                let color = ReaderPDFToolArtwork.Color(red: stroke.red, green: stroke.green, blue: stroke.blue,
                                                       alpha: vertex == nil ? 1 : stroke.alpha)
                let opacity = style.opacity * (vertex == nil ? PDFAnnotationHatch.opacity : 1)
                if hatch.filled { result.fill(path, color, opacity: opacity, clip: geometry.path) }
                else { result.stroke(path, color, width: hatch.width, opacity: opacity, clip: geometry.path) }
            }
        }
        if let color = style.stroke {
            let border = geometry.border ?? geometry.path
            if geometry.heads.isEmpty {
                result.stroke(border, color, width: style.width, dash: geometry.dash, opacity: style.opacity)
            } else if let filled = try? PDFSnapshotDrawing.arrowOutline(border, heads: geometry.heads,
                                                                        width: style.width, dashes: geometry.dash) {
                result.fill(filled, color, opacity: style.opacity)
            }
        }
        return result
    }

    static func cloudRectangle(in bounds: CGRect, style: ReaderPDFShapeStyle) -> CGRect {
        cloudRectangle(in: Rect2D(bounds), style: style).platform
    }

    static func outline(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle,
                        bounds: Rect2D, endpoints: [Point2D]) -> [PathElement2D] {
        let path: [PathElement2D]
        if kind == .arrow {
            guard endpoints.count == 2 else { return [] }
            path = ReaderPDFToolGeometry.path(endpoints)
        } else {
            let inset = min(style.width / 2, min(bounds.width, bounds.height) / 4)
            let interior = style.line == .scalloped && style.cloud != nil
                ? cloudRectangle(in: bounds, style: style) : bounds.insetBy(dx: inset, dy: inset)
            if style.line == .scalloped && style.cloud != nil && kind == .rectangle {
                let corners = [Point2D(x: interior.minX, y: interior.minY), Point2D(x: interior.maxX, y: interior.minY),
                               Point2D(x: interior.maxX, y: interior.maxY), Point2D(x: interior.minX, y: interior.maxY)]
                let spacing = max(5, style.width * 2 * (1 + (style.cloud?.intensity ?? 2) / 2))
                path = cloudPath(corners, spacing: min(spacing, min(interior.width, interior.height)))
            } else {
                path = kind == .ellipse ? ReaderPDFToolGeometry.ellipse(interior) : ReaderPDFToolGeometry.rectangle(interior)
            }
        }
        return path
    }

    static func cloudRectangle(in bounds: Rect2D, style: ReaderPDFShapeStyle) -> Rect2D {
        let padding = style.width * 3 + 2
        let insets = style.cloud?.insets ?? Array(repeating: padding, count: 4)
        let left = min(insets[0], bounds.width / 3)
        let bottom = min(insets[1], bounds.height / 3)
        let right = min(insets[2], bounds.width / 3)
        let top = min(insets[3], bounds.height / 3)
        return Rect2D(x: bounds.minX + left, y: bounds.minY + bottom,
                      width: bounds.width - left - right, height: bounds.height - top - bottom)
    }

    static func cloudPath(_ points: [Point2D], spacing: Double) -> [PathElement2D] {
        let path = PathBuffer2D()
        guard let first = points.first else { return [] }
        let area = points.indices.reduce(Double.zero) { sum, i in
            let a = points[i], b = points[(i + 1) % points.count]
            return sum + a.x * b.y - a.y * b.x
        }
        let sign: Double = area < 0 ? -1 : 1
        path.append(.move(first))
        for index in points.indices {
            let a = points[index], b = points[(index + 1) % points.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let count = max(1, min(40, Int(min(40, ceil(hypot(dx, dy) / max(spacing, 0.01))))))
            for step in 0..<count {
                let t = Double(step) / Double(count), u = Double(step + 1) / Double(count)
                let end = Point2D(x: a.x + dx * u, y: a.y + dy * u)
                let lobe = (u - t) * sign * 0.67
                let firstControl = Point2D(x: a.x + dx * t - dx * (u - t) * 0.08 + dy * lobe,
                                           y: a.y + dy * t - dy * (u - t) * 0.08 - dx * lobe)
                let lastControl = Point2D(x: end.x + dx * (u - t) * 0.08 + dy * lobe,
                                          y: end.y + dy * (u - t) * 0.08 - dx * lobe)
                path.append(.cubic(firstControl, lastControl, end))
            }
        }
        path.append(.close)
        return path.elements
    }

    static func scallopedBorder(_ kind: ReaderPDFMark.Kind, bounds: Rect2D, endpoints: [Point2D],
                                spacing: Double) -> [PathElement2D] {
        let path = PathBuffer2D()
        func scallops(length: Double, point: (Double) -> Point2D) {
            let count = max(1, Int(min(4096, ceil(length / max(spacing, 0.01)))))
            path.append(.move(point(0)))
            for segment in 0..<count {
                let start = point(Double(segment) / Double(count))
                let end = point(Double(segment + 1) / Double(count))
                let control = Point2D(x: (start.x + end.x + start.y - end.y) / 2,
                                      y: (start.y + end.y + end.x - start.x) / 2)
                path.append(.quad(control, end))
            }
        }
        func edge(_ start: Point2D, _ end: Point2D) {
            scallops(length: hypot(end.x - start.x, end.y - start.y)) { t in
                Point2D(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            }
        }
        switch kind {
        case .ellipse:
            scallops(length: .pi * (bounds.width + bounds.height) / 2) { t in
                Point2D(x: bounds.midX + bounds.width / 2 * cos(t * 2 * .pi),
                        y: bounds.midY + bounds.height / 2 * sin(t * 2 * .pi))
            }
        case .arrow:
            if endpoints.count == 2 { edge(endpoints[0], endpoints[1]) }
        default:
            let corners = [Point2D(x: bounds.minX, y: bounds.minY), Point2D(x: bounds.maxX, y: bounds.minY),
                           Point2D(x: bounds.maxX, y: bounds.maxY), Point2D(x: bounds.minX, y: bounds.maxY)]
            for index in corners.indices { edge(corners[index], corners[(index + 1) % corners.count]) }
        }
        return path.elements
    }

    static func arrowheads(_ endpoints: [Point2D], ends: ReaderPDFShapeStyle.Ends, width: Double) -> [[PathElement2D]] {
        guard endpoints.count == 2, ends != .none, endpoints[0] != endpoints[1] else { return [] }
        let forward = arrowhead(from: endpoints[0], to: endpoints[1], width: width)
        return ends == .doubleArrow ? [forward, arrowhead(from: endpoints[1], to: endpoints[0], width: width)] : [forward]
    }

    private static func arrowhead(from start: Point2D, to end: Point2D, width: Double) -> [PathElement2D] {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = min(max(4, width * 3), hypot(end.x - start.x, end.y - start.y) / 3)
        let path = PathBuffer2D()
        path.append(.move(end))
        for turn in [-Double.pi / 6, .pi / 6] {
            path.append(.line(Point2D(x: end.x - length * cos(angle + turn), y: end.y - length * sin(angle + turn))))
        }
        path.append(.close)
        return path.elements
    }


}

enum ReaderPDFAnnotations {
    static let originalVersion = 1

    static func movedNoteBounds(_ bounds: CGRect, from start: CGPoint, to end: CGPoint, in page: CGRect) -> CGRect {
        let width = min(bounds.width, page.width)
        let height = min(bounds.height, page.height)
        let x = max(page.minX, min(bounds.minX + end.x - start.x, page.maxX - width))
        let y = max(page.minY, min(bounds.minY + end.y - start.y, page.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func transformingDrawing(_ mark: ReaderPDFMark, to bounds: CGRect) -> ReaderPDFMark? {
        guard mark.hasDrawingHandles, !mark.bounds.isEmpty, !bounds.isEmpty else { return nil }
        var updated = mark
        updated.bounds = bounds
        if var callout = mark.callout?.attached(to: mark.bounds) {
            let delta = CGPoint(x: bounds.minX - mark.bounds.minX, y: bounds.minY - mark.bounds.minY)
            for (index, point) in callout.points.enumerated() {
                callout.movePoint(index, to: CGPoint(x: point.x + delta.x, y: point.y + delta.y))
            }
            updated.callout = callout
        }
        if var shape = mark.vertexShape {
            let dx = bounds.minX - mark.bounds.minX
            let dy = bounds.minY - mark.bounds.minY
            shape.points = shape.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            updated.vertexShape = shape
        }
        updated.paths = mark.paths?.map { path in
            path.map { point in
                let x = (point.x - mark.bounds.minX) / mark.bounds.width
                let y = (point.y - mark.bounds.minY) / mark.bounds.height
                return CGPoint(x: min(bounds.maxX, bounds.minX + x * bounds.width),
                               y: min(bounds.maxY, bounds.minY + y * bounds.height))
            }
        }
        return updated.hasValidGeometry ? updated : nil
    }

    static func movingDrawing(_ mark: ReaderPDFMark, from origin: CGPoint, to destination: CGPoint,
                              in page: CGRect) -> ReaderPDFMark? {
        let footprint = drawingBounds(for: mark)
        let moved = movedNoteBounds(footprint, from: origin, to: destination, in: page)
        return transformingDrawing(mark, to: mark.bounds.offsetBy(dx: moved.minX - footprint.minX, dy: moved.minY - footprint.minY))
    }

    static func positionCallout(_ style: ReaderPDFCallout, around bounds: CGRect, in page: CGRect) -> ReaderPDFCallout {
        let x = bounds.minX
        let y = bounds.midY - page.minY > page.maxY - bounds.midY
            ? max(page.minY, bounds.midY - 24) : min(page.maxY, bounds.midY + 24)
        func horizontal(_ offset: CGFloat) -> CGFloat {
            x - page.minX >= 16 ? max(page.minX, x - offset) : min(page.maxX, x + offset)
        }
        var result = style
        result.tip = CGPoint(x: horizontal(60), y: y)
        result.knee = CGPoint(x: horizontal(27), y: x - page.minX >= 16 ? bounds.midY : y)
        result.attachment = CGPoint(x: x, y: bounds.midY)
        return result
    }

    static func resizingCallout(_ mark: ReaderPDFMark, by deltaX: CGFloat, fromMinimum: Bool,
                                in page: CGRect) -> ReaderPDFMark? {
        guard let callout = mark.callout else { return nil }
        guard deltaX != 0 else { return mark }
        let bounds = resizedTextBounds(mark.bounds, on: page, outwardBy: fromMinimum ? -deltaX : deltaX,
                                       sideways: false, fromMinimum: fromMinimum,
                                       minimumWidth: max(24, callout.width + 10))
        guard bounds != mark.bounds else { return mark }
        var updated = mark
        updated.bounds = bounds
        updated.callout = callout.attached(to: bounds)
        fitCalloutText(&updated, in: page)
        return updated.hasValidGeometry ? updated : nil
    }

    static func fitCalloutText(_ mark: inout ReaderPDFMark, in page: CGRect) {
        guard var callout = mark.callout?.attached(to: mark.bounds), !mark.bounds.isEmpty, !page.isEmpty else { return }
        let style = mark.textStyle ?? ReaderPDFTextStyle()
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) } ?? .systemFont(ofSize: style.size)
        let layout = ReaderPDFAnnotationTextLayout(mark.contents, font: font,
                                                width: mark.bounds.width - 2 * callout.textHorizontalInset(imported: mark.nativeOriginID != nil))
        let height = min(page.height, max(16, ceil(layout.height) + callout.width + 6))
        let top = min(page.maxY, max(mark.bounds.maxY, page.minY + height))
        let newBounds = CGRect(x: mark.bounds.minX, y: top - height, width: mark.bounds.width, height: height)
        let position = (callout.attachment.y - mark.bounds.minY) / mark.bounds.height
        if newBounds != mark.bounds {
            callout.attachment.y = newBounds.minY + position * height
        }
        mark.bounds = newBounds
        mark.callout = callout
    }

    static func calloutPreview(_ geometry: ReaderPDFCallout, style: ReaderPDFTextStyle, size: CGSize) -> ReaderPDFToolArtwork {
        let width = min(size.width * 0.66, max(70, style.size * 3.8 + geometry.width))
        let height = min(size.height * 0.63, max(32, style.size * 1.4 + geometry.width))
        let frame = Rect2D(x: (size.width - width) / 2, y: size.height - height - 9, width: width, height: height)
        var leader = geometry
        leader.attachment = CGPoint(x: frame.minX, y: frame.midY)
        leader.knee = CGPoint(x: frame.minX - 12, y: 16)
        leader.tip = CGPoint(x: max(9, frame.minX - 25), y: 16)
        let ink = style.foreground ?? .init(red: 0, green: 0, blue: 0, alpha: 1)
        let border = leader.borderColor ?? ink
        let thickness = max(0.5, leader.width)
        let dashes = (leader.borderLine?.dashes ?? []).map { Double($0) }
        let contour = ReaderPDFToolGeometry.rectangle(frame)
        var artwork = ReaderPDFToolArtwork()
        if let paper = style.background { artwork.fill(contour, paper) }
        artwork.stroke(vertexPath(leader.points, closed: false), border, width: thickness, dash: dashes)
        for head in calloutArrowhead(leader) {
            if leader.ending == .closedArrow { artwork.fill(head, border) }
            artwork.stroke(head, border, width: thickness)
        }
        if leader.width > 0 { artwork.stroke(contour, border, width: thickness, dash: dashes) }
        let textFrame = frame.insetBy(dx: leader.textHorizontalInset(imported: false), dy: leader.width / 2)
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) } ?? .systemFont(ofSize: style.size)
        let layout = ReaderPDFAnnotationTextLayout(String(appLocalized: "Sample"), font: font, width: textFrame.width)
        layout.append(to: &artwork, in: textFrame, color: ink)
        return artwork
    }

    static func movingDrawingEndpoint(_ mark: ReaderPDFMark, at index: Int, by delta: CGSize,
                                      in page: CGRect) -> ReaderPDFMark? {
        func moved(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(page.maxX, max(page.minX, point.x + delta.width)),
                    y: min(page.maxY, max(page.minY, point.y + delta.height)))
        }
        var updated = mark
        if var callout = mark.callout?.attached(to: mark.bounds) {
            guard index == 0 || index == 1 else { return nil }
            callout.movePoint(index, to: moved(callout.points[index]))
            updated.callout = callout
            return updated.hasValidGeometry ? updated : nil
        }
        if var shape = mark.vertexShape, shape.points.indices.contains(index) {
            shape.points[index] = moved(shape.points[index])
            updated.vertexShape = shape
            updated.bounds = vertexBounds(shape.points, width: Double(mark.shapeStyle?.width ?? 2))
            return updated.hasValidGeometry ? updated : nil
        }
        guard mark.kind == .arrow, let original = mark.paths?.first, original.count == 2,
              original.indices.contains(index) else { return nil }
        var points = original
        let old = points[index]
        points[index] = CGPoint(x: min(page.maxX, max(page.minX, old.x + delta.width)),
                                y: min(page.maxY, max(page.minY, old.y + delta.height)))
        let fixed = points[1 - index]
        guard hypot(fixed.x - points[index].x, fixed.y - points[index].y) >= 1 else { return nil }
        let left = min(original[0].x, original[1].x) - mark.bounds.minX
        let bottom = min(original[0].y, original[1].y) - mark.bounds.minY
        let right = mark.bounds.maxX - max(original[0].x, original[1].x)
        let top = mark.bounds.maxY - max(original[0].y, original[1].y)
        let x = min(points[0].x, points[1].x) - left
        let y = min(points[0].y, points[1].y) - bottom
        updated.bounds = CGRect(x: x, y: y, width: max(1, max(points[0].x, points[1].x) + right - x),
                                height: max(1, max(points[0].y, points[1].y) + top - y))
        updated.paths = [points]
        return updated.hasValidGeometry ? updated : nil
    }

    private static func vertexPath(_ points: [CGPoint], closed: Bool) -> [PathElement2D] {
        ReaderPDFToolGeometry.path(points.map(Point2D.init), closed: closed)
    }

    static func vertexBounds(_ points: [CGPoint], width: Double) -> CGRect {
        ReaderPDFToolGeometry.bounds(vertexPath(points, closed: false))?.insetBy(dx: -width / 2 - 1, dy: -width / 2 - 1).platform ?? .null
    }

    static func vertexOutline(_ shape: ReaderPDFVertexShape, style: ReaderPDFShapeStyle) -> [PathElement2D] {
        if shape.closed, style.line == .scalloped {
            return ReaderPDFShapeDrawing.cloudPath(shape.points.map(Point2D.init),
                spacing: max(5, style.width * 2 * (1 + (style.cloud?.intensity ?? 2) / 2)))
        }
        return vertexPath(shape.points, closed: shape.closed)
    }

    static func hatchingName(_ style: ReaderPDFShapeStyle) -> String? {
        guard style.pattern == .weave, (style.patternRotation ?? 0) == 0 else { return nil }
        return "Earth-0"
    }

    static func calloutArrowhead(_ callout: ReaderPDFCallout) -> [[PathElement2D]] {
        guard callout.ending != .none else { return [] }
        let tip = callout.tip
        let dx = callout.knee.x - tip.x, dy = callout.knee.y - tip.y
        let length = hypot(dx, dy)
        guard length > 0.01 else { return [] }
        let ux = dx / length, uy = dy / length
        let size = min(length, max(5, callout.width * 3.5))
        let base = CGPoint(x: tip.x + ux * size, y: tip.y + uy * size)
        let half = size * 0.45
        let head = PathBuffer2D()
        head.append(.move(Point2D(x: base.x - uy * half, y: base.y + ux * half)))
        head.append(.line(Point2D(tip)))
        head.append(.line(Point2D(x: base.x + uy * half, y: base.y - ux * half)))
        if callout.ending == .closedArrow { head.append(.close) }
        return [head.elements]
    }

    static func drawingBounds(for mark: ReaderPDFMark) -> CGRect {
        if let shape = mark.vertexShape {
            let style = mark.shapeStyle ?? ReaderPDFShapeDrawing.style(for: mark, stroke: nil)
            if let bounds = ReaderPDFToolGeometry.bounds(vertexOutline(shape, style: style)) {
                return bounds.insetBy(dx: -style.width / 2 - 1, dy: -style.width / 2 - 1).platform
            }
        }
        guard let callout = mark.callout?.attached(to: mark.bounds) else { return mark.bounds }
        let lines = vertexPath(callout.points, closed: false) + calloutArrowhead(callout).flatMap { $0 }
        let frame = Rect2D(mark.bounds)
        let bounds = ReaderPDFToolGeometry.bounds(lines).map { frame.union($0) } ?? frame
        return bounds.insetBy(dx: -callout.width / 2 - 1, dy: -callout.width / 2 - 1).platform
    }

    static func resizedTextBounds(_ bounds: CGRect, on page: CGRect, outwardBy delta: CGFloat,
                                  sideways: Bool, fromMinimum: Bool, minimumWidth: CGFloat = 24) -> CGRect {
        let start = sideways ? bounds.minY : bounds.minX
        let end = sideways ? bounds.maxY : bounds.maxX
        let limit = fromMinimum ? (sideways ? page.minY : page.minX) : (sideways ? page.maxY : page.maxX)
        let available = fromMinimum ? end - limit : limit - start
        let width = min(available, max(min(minimumWidth, available), end - start + delta))
        let origin = fromMinimum ? end - width : start
        if sideways {
            return CGRect(x: bounds.minX, y: origin, width: bounds.width, height: width)
        }
        return CGRect(x: origin, y: bounds.minY, width: width, height: bounds.height)
    }

    static func textResizeAnchor(_ displayed: CGRect, sideways: Bool) -> CGRect {
        guard sideways else { return displayed }
        // Storage uses width in text coordinates and maxY as the top anchor, even for rotated text.
        return CGRect(x: displayed.minX, y: displayed.maxY - displayed.width,
                      width: displayed.height, height: displayed.width)
    }

    static func textPlacement(at point: CGPoint, in page: CGRect) -> CGRect {
        let width = min(160, page.width)
        let height = min(34, page.height)
        return CGRect(x: min(max(page.minX, point.x), page.maxX - width),
                      y: min(max(page.minY, point.y - height), page.maxY - height),
                      width: width, height: height)
    }

    typealias Review = PDFCatalogAnnotation.Review

    static func reviewHistoriesForExport(_ marks: [ReaderPDFMark], order: ReaderPDFPageOrder) -> [String: [Review]] {
        var result = [String: [Review]]()
        for mark in marks where order.index(for: mark) != nil {
            var history = mark.reviewHistory ?? []
            if let completed = mark.completed {
                let latest = history.last
                if latest?.completed != completed || latest?.author != mark.reviewer || latest?.date != mark.reviewedAt {
                    history.append(Review(completed: completed, author: mark.reviewer, date: mark.reviewedAt))
                }
            }
            if !history.isEmpty { result[mark.id] = history }
        }
        return result
    }

    static func reviewsForExport(_ marks: [ReaderPDFMark], order: ReaderPDFPageOrder, defaults: [String: Review]) -> [Int: [String: Review]] {
        var result: [Int: [String: Review]] = [:]
        for mark in marks {
            guard let index = order.index(for: mark) else { continue }
            let original = mark.reviewHistory?.last ?? defaults[mark.id]
            guard let completed = mark.completed ?? original?.completed else { continue }
            let matchingOriginal = original?.completed == completed ? original : nil
            let state = matchingOriginal?.state ?? (completed ? .completed : .reset)
            result[index, default: [:]][mark.id] = Review(state: state,
                author: mark.reviewer ?? matchingOriginal?.author, date: mark.reviewedAt ?? matchingOriginal?.date)
        }
        return result
    }

    static func styledFont(_ style: String?, fallback: AnnotationFont?) -> AnnotationFont? {
        guard let style, style.utf8.count <= 8192 else { return fallback }
        for property in style.split(separator: ";") {
            let pair = property.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "font-family" else { continue }
            let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))
            for family in pair[1].split(separator: ",") {
                let name = family.trimmingCharacters(in: trim)
                guard !name.isEmpty, name.utf8.count <= 128 else { continue }
                if let font = AnnotationFont(name: name, size: fallback?.pointSize ?? 12) { return font }
            }
        }
        return fallback
    }

    // Some older editors stored the default appearance as a PDF name.
    static func legacyFreeTextAppearance(in dictionary: PDFObjectRef?) -> String? {
        guard let dictionary, let name = dictionary["DA"]?.name,
              let bytes = appearanceBytes(name) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }

    static func appearanceBytes(_ name: String) -> [UInt8]? {
        guard name.utf8.count <= 8192 else { return nil }
        // Older editors can serialize /DA as a Name and escape already-escaped text a second time.
        var decoded = Self.decodeName(Array(name.utf8))
        if !String(decoding: decoded, as: UTF8.self).contains(" Tf") { decoded = Self.decodeName(decoded) }
        guard String(decoding: decoded, as: UTF8.self).contains(" Tf") else { return nil }
        if decoded.first != 47 { decoded.insert(47, at: 0) }
        return decoded
    }

    static func decodeName(_ escaped: [UInt8]) -> [UInt8] {
        var decoded: [UInt8] = []
        var index = 0
        while index < escaped.count {
            if escaped[index] == 35, index + 2 < escaped.count,
               let byte = UInt8(String(decoding: escaped[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                decoded.append(byte)
                index += 3
            } else {
                decoded.append(escaped[index])
                index += 1
            }
        }
        return decoded
    }

    /// Import from the immutable PDF, before any view creates or mutates annotations.
    static func importedMark(_ record: PDFCatalogAnnotation, in dictionary: PDFObjectRef,
                             index: Int, scope: ReaderBookGeneration) -> ReaderPDFMark? {
        guard let kind = originalKind(record.subtype, legacyInk: false) else { return nil }
        let pageID = ReaderPDFAnchor.originalID(at: index)
        let origin = ReaderPDFMark.originalIdentity(pageID: pageID, annotation: record.identity)
        let bounds = record.bounds
        var mark = ReaderPDFMark(id: ReaderPDFMark.nativeID(origin, for: scope), bookID: scope.bookID,
            pageIndex: index, pageID: pageID, bounds: bounds, kind: kind, contents: record.contents,
            createdAt: record.created ?? record.modified ?? Date(timeIntervalSince1970: 0),
            libraryGeneration: scope.number == 0 ? nil : scope.number, nativeOriginID: origin,
            completed: record.review?.completed, modifiedAt: record.modified,
            reviewer: record.review?.author, reviewedAt: record.review?.date,
            reviewHistory: record.reviewHistory.isEmpty ? nil : record.reviewHistory)
        var style = ReaderPDFAnnotationStyle(color: pdfColor("C", in: dictionary),
            interiorColor: pdfColor("IC", in: dictionary), author: record.author,
            displayed: record.flags & 0x22 == 0, printed: record.flags & 4 != 0)
        if hasPDFArray("C", in: dictionary), style.color == nil {
            style.color = .init(red: 0, green: 0, blue: 0, alpha: 0)
        } else if let color = style.color, let alpha = pdfNumber("CA", in: dictionary) {
            style.color = .init(red: color.red, green: color.green, blue: color.blue, alpha: min(1, max(0, alpha)))
        }
        if let border = dictionary["BS"]?.matching(.dictionary) {
            style.lineWidth = pdfNumber("W", in: border) ?? 1
            style.borderStyle = ["S", "D", "B", "I", "U"].firstIndex(of: pdfName("S", in: border) ?? "S") ?? 0
            if hasPDFArray("D", in: border) { style.dashPattern = pdfNumbers("D", in: border) }
        } else {
            var width: CGFloat = 0
            if let legacy = dictionary["Border"]?.matching(.array), (legacy.count ?? 0) >= 3,
               pdfRead(legacy[2]?.number, &width) {
                style.lineWidth = width
                style.borderStyle = 0
                if (legacy.count ?? 0) > 3, let pattern = legacy[3]?.matching(.array),
                   (1...32).contains((pattern.count ?? 0)) {
                    var dash = [CGFloat](repeating: 0, count: (pattern.count ?? 0))
                    for i in dash.indices where !pdfRead(pattern[i]?.number, &dash[i]) { return nil }
                    style.dashPattern = dash
                    style.borderStyle = 1
                }
            }
        }
        func string(_ key: String) -> String? {
            guard let raw = dictionary[key]?.matching(.string),
                  (try? raw.stringData().count) ?? Int.max <= 16384 else { return nil }
            return raw.text
        }
        switch kind {
        case .highlight, .underline, .strikeOut, .squiggly:
            if hasPDFArray("QuadPoints", in: dictionary) { mark.quadrilateralPoints = pdfPoints("QuadPoints", in: dictionary) }
        case .note:
            let icon = PDFCore.PDFTextAnnotationIconType(name: pdfName("Name", in: dictionary) ?? "Note")
            style.noteIcon = (icon ?? .note).rawValue
        case .ink:
            if pdfNumber("SynoSignType", in: dictionary) == 1 || pdfNumber("SignType", in: dictionary) == 1
                || pdfNumber("SynomancerSignature", in: dictionary) == 1 {
                mark.kind = .signature
            }
            mark.paths = rawInkPaths(in: bounds, dictionary: dictionary).flatMap {
                normalizedInkPaths($0, in: bounds, lineWidth: style.lineWidth ?? 1, recoversOutsideBounds: true)
            }
        case .arrow:
            mark.paths = [pdfPoints("L", in: dictionary)]
            var ends: PDFObjectRef?
            func ending(_ index: Int) -> Int {
                guard let ends, (ends.count ?? 0) > index, let value = ends[index]?.name else { return 0 }
                let names = ["None", "Square", "Circle", "Diamond", "OpenArrow", "ClosedArrow"]
                return names.firstIndex(of: value) ?? 0
            }
            pdfRead(dictionary["LE"]?.matching(.array), &ends)
            style.startLine = ending(0)
            style.endLine = ending(1)
        case .stamp:
            let name = pdfName("Name", in: dictionary) ?? "Draft"
            let signed = name == "Signature" || pdfNumber("SynoSignType", in: dictionary) == 1
                || pdfNumber("SignType", in: dictionary) == 1 || pdfNumber("ReaddleSignType", in: dictionary) == 1
            setStamp(&mark, name: name, authoredText: string("ReaddleStampText"), signature: signed,
                     color: style.color)
        case .textBox:
            let appearance = string("DA") ?? legacyFreeTextAppearance(in: dictionary) ?? ""
            readTextStyle(appearance, css: string("DS"), into: &style)
            let alignment = pdfNumber("Q", in: dictionary)
            style.alignment = (alignment == 1 ? NSTextAlignment.center : alignment == 2 ? .right : .left).rawValue
        default: break
        }
        mark.nativeStyle = style
        return finishGeometry(mark, subtype: record.subtype, dictionary: dictionary)
    }

    /// Treat DA as data. Recognize font and fill operands only.
    private static func readTextStyle(_ appearance: String, css: String?, into style: inout ReaderPDFAnnotationStyle) {
        let words = appearance.split(whereSeparator: \.isWhitespace)
        var font = "Helvetica"
        var size: CGFloat = 12
        for i in words.indices {
            if words[i] == "Tf", i >= 2, words[i - 2].hasPrefix("/"), let n = Double(words[i - 1]) {
                if (1...300).contains(n) { size = CGFloat(n) }
                font = String(words[i - 2].dropFirst())
            }
            let count = ["g": 1, "rg": 3, "k": 4][String(words[i])] ?? 0
            guard count > 0, i >= count else { continue }
            let numbers = words[(i-count)..<i].compactMap { Double($0).map { CGFloat($0) } }
            if numbers.count == count { style.fontColor = pdfColor(numbers) }
        }
        let aliases = ["Helv": "Helvetica", "TiRo": "Times-Roman", "Cour": "Courier"]
        let fallback = AnnotationFont(name: aliases[font] ?? font, size: size) ?? AnnotationFont(name: "Helvetica", size: size)
        style.fontName = styledFont(css, fallback: fallback)?.fontName
        style.fontSize = size
    }

    static func setStamp(_ mark: inout ReaderPDFMark, name: String, authoredText: String?,
                                 signature: Bool, color: ReaderPDFAnnotationStyle.Color?) {
        let standardName = name.hasPrefix("SB") ? String(name.dropFirst(2)) : name
        let standard = ReaderPDFStamp.Standard(rawValue: standardName) ?? (name == "SHAccepted" ? .check : nil)
        let candidate = authoredText ?? standard?.label ?? (mark.contents.isEmpty ? name : mark.contents)
        let cleaned = String(String.UnicodeScalarView(candidate.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }.prefix(64))).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleaned.isEmpty ? (signature ? String(appLocalized: "Handwritten Signature") : String(appLocalized: "Stamp")) : cleaned
        let color = color.flatMap { $0.alpha > 0 ? $0 : nil }
            ?? standard?.color ?? ReaderPDFStamp.Standard.draft.color
        mark.contents = title
        mark.stamp = ReaderPDFStamp(text: title, standard: standard, color: color)
        mark.nativeStampName = name.isEmpty || name.utf8.count > 128 ? "Draft" : name
        mark.nativeStampSignature = signature ? true : nil
    }

    static func originalKind(_ subtype: String?, legacyInk: Bool) -> ReaderPDFMark.Kind? {
        let kind: ReaderPDFMark.Kind
        switch subtype {
        case "Highlight": kind = .highlight
        case "Underline": kind = .underline
        case "Squiggly": kind = .squiggly
        case "StrikeOut": kind = .strikeOut
        case "Text": kind = .note
        case "Ink": kind = .ink
        case "Square", "PolyLine", "Polygon": kind = .rectangle
        case "Circle": kind = .ellipse
        case "Line": kind = .arrow
        case "FreeText": kind = .textBox
        case "Stamp" where !legacyInk: kind = .stamp
        default: return nil
        }
        return kind
    }

    static func finishGeometry(_ source: ReaderPDFMark, subtype: String?,
                                       dictionary: PDFObjectRef?) -> ReaderPDFMark? {
        var mark = source
        let kind = mark.kind
        let bounds = mark.bounds
        let stroke = mark.nativeStyle?.color.flatMap { $0.alpha > 0 ? $0 : nil }
        if kind == .textBox, Self.pdfName("IT", in: dictionary) == "FreeTextCallout" {
            let points = Self.pdfPoints("CL", in: dictionary)
            if points.count == 2 || points.count == 3, let first = points.first, let last = points.last {
                let knee = points.count == 3 ? points[1] : CGPoint(x: (first.x + last.x) / 2, y: (first.y + last.y) / 2)
                mark.callout = .init(tip: first, knee: knee, attachment: last,
                                     width: min(24, mark.nativeStyle?.lineWidth ?? 1),
                                     ending: Self.pdfName("LE", in: dictionary).flatMap(ReaderPDFCallout.Ending.init(rawValue:)) ?? .none)
                let borderColor = Self.pdfNumbers("SynomancerBorderColor", in: dictionary)
                if borderColor.count == 4 {
                    mark.callout?.borderColor = .init(red: borderColor[0], green: borderColor[1], blue: borderColor[2], alpha: borderColor[3])
                }
                let line = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke).line
                mark.callout?.borderLine = line
                if let inner = Self.insetRectangle(bounds, insets: Self.pdfNumbers("RD", in: dictionary)) { mark.bounds = inner }
                mark.callout = mark.callout?.attached(to: mark.bounds)
                mark.textStyle = .init(fontName: mark.nativeStyle?.fontName,
                                       size: min(144, max(4, mark.nativeStyle?.fontSize ?? 12)),
                                       foreground: mark.nativeStyle?.fontColor, background: Self.pdfColor("C", in: dictionary))
            }
        } else if subtype == "PolyLine" || subtype == "Polygon" {
            var freeform = Int(0)
            if let dictionary { _ = pdfRead(dictionary["SynomancerFreeformCloud"]?.flag.map { $0 ? 1 : 0 }, &freeform) }
            let geometry = ReaderPDFVertexShape(points: Self.pdfPoints("Vertices", in: dictionary), closed: subtype == "Polygon",
                                                isFreeformCloud: freeform != 0 ? true : nil)
            guard geometry.isValid else { return nil }
            mark.vertexShape = geometry
            var style = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke ?? components(.black))
            if let dictionary, Self.hasPDFArray("C", in: dictionary) { style.stroke = Self.pdfColor("C", in: dictionary) }
            if let dictionary, Self.hasPDFArray("IC", in: dictionary) { style.fill = Self.pdfColor("IC", in: dictionary) }
            if let opacity = Self.pdfNumber("CA", in: dictionary) { style.opacity = min(1, max(0, opacity)) }
            if geometry.closed {
                style.cloud = Self.pdfCloud(in: dictionary, bounds: bounds)
                if style.cloud != nil { style.line = .scalloped }
                Self.readHatch(in: dictionary, into: &style)
            }
            mark.shapeStyle = style
        } else if kind == .rectangle || kind == .ellipse, let dictionary {
            if let cloud = Self.pdfCloud(in: dictionary, bounds: bounds) {
                var style = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke ?? components(.black))
                style.line = .scalloped
                style.cloud = cloud
                if Self.hasPDFArray("C", in: dictionary) { style.stroke = Self.pdfColor("C", in: dictionary) }
                if Self.hasPDFArray("IC", in: dictionary) { style.fill = Self.pdfColor("IC", in: dictionary) }
                if let opacity = Self.pdfNumber("CA", in: dictionary) { style.opacity = min(1, max(0, opacity)) }
                Self.readHatch(in: dictionary, into: &style)
                mark.shapeStyle = style
            }
        }
        return mark.hasValidGeometry ? mark : nil
    }

    private static func readHatch(in dictionary: PDFObjectRef?, into style: inout ReaderPDFShapeStyle) {
        let name = pdfName("ReaddleHatchingType", in: dictionary)
        if let pattern = pdfName("SynomancerHatch", in: dictionary).flatMap(ReaderPDFShapeStyle.Pattern.init(rawValue:)) {
            style.pattern = pattern
        } else if name?.hasPrefix("Earth-") == true { style.pattern = .weave }
        let angle = pdfNumber("SynomancerHatchRotation", in: dictionary)
            ?? name?.split(separator: "-").last.flatMap { Double($0) }.map { CGFloat($0) }
        if let angle, [0, 45, 90, 135].contains(angle) { style.patternRotation = Int(angle) }
    }

    private static func hasPDFArray(_ key: String, in dictionary: PDFObjectRef) -> Bool {
        dictionary[key]?.kind == .array
    }

    private static func pdfColor(_ key: String, in dictionary: PDFObjectRef?) -> ReaderPDFAnnotationStyle.Color? {
        pdfColor(pdfNumbers(key, in: dictionary))
    }

    private static func pdfColor(_ values: [CGFloat]) -> ReaderPDFAnnotationStyle.Color? {
        guard values.allSatisfy({ (0...1).contains($0) }) else { return nil }
        switch values.count {
        case 3: return .init(red: values[0], green: values[1], blue: values[2], alpha: 1)
        case 1: return .init(red: values[0], green: values[0], blue: values[0], alpha: 1)
        case 4:
            return .init(red: (1 - values[0]) * (1 - values[3]), green: (1 - values[1]) * (1 - values[3]),
                         blue: (1 - values[2]) * (1 - values[3]), alpha: 1)
        default: return nil
        }
    }

    static func pdfName(_ key: String, in dictionary: PDFObjectRef?) -> String? {
        dictionary?[key]?.name
    }

    private static func pdfNumber(_ key: String, in dictionary: PDFObjectRef?) -> CGFloat? {
        dictionary?[key]?.number.map { CGFloat($0) }
    }

    private static func pdfCloud(in dictionary: PDFObjectRef?, bounds: CGRect) -> ReaderPDFCloudBorder? {
        var effect: PDFObjectRef?
        guard let dictionary, pdfRead(dictionary["BE"]?.matching(.dictionary), &effect), pdfName("S", in: effect) == "C" else { return nil }
        let insets = pdfNumbers("RD", in: dictionary)
        return .init(intensity: min(2, max(0, pdfNumber("I", in: effect) ?? 0)),
                     insets: insetRectangle(bounds, insets: insets) == nil ? nil : insets)
    }

    private static func pdfNumbers(_ key: String, in dictionary: PDFObjectRef?) -> [CGFloat] {
        guard let dictionary, let array = dictionary[key]?.matching(.array) else { return [] }
        let count = (array.count ?? 0)
        guard count <= ReaderPDFMark.maximumPathPoints * 2 else { return [] }
        var result: [CGFloat] = []
        for index in 0..<count {
            var number: CGFloat = 0
            guard pdfRead(array[index]?.number, &number), number.isFinite else { return [] }
            result.append(number)
        }
        return result
    }

    private static func pdfPoints(_ key: String, in dictionary: PDFObjectRef?) -> [CGPoint] {
        let coordinates = pdfNumbers(key, in: dictionary)
        guard coordinates.count.isMultiple(of: 2) else { return [] }
        return stride(from: 0, to: coordinates.count, by: 2).map { CGPoint(x: coordinates[$0], y: coordinates[$0 + 1]) }
    }

    private static func insetRectangle(_ bounds: CGRect, insets: [CGFloat]) -> CGRect? {
        guard insets.count == 4, insets.allSatisfy({ $0 >= 0 }),
              bounds.width > insets[0] + insets[2], bounds.height > insets[1] + insets[3] else { return nil }
        return CGRect(x: bounds.minX + insets[0], y: bounds.minY + insets[1],
                      width: bounds.width - insets[0] - insets[2], height: bounds.height - insets[1] - insets[3])
    }

    /// File edits can translate an existing annotation and change its comment.
    /// Keep the library's richer appearance and stable page identity.
    static func fileRevision(of mark: ReaderPDFMark, record: PDFCatalogAnnotation) -> ReaderPDFMark? {
        let bounds = drawingBounds(for: mark)
        guard abs(bounds.width - record.bounds.width) < 0.01,
              abs(bounds.height - record.bounds.height) < 0.01 else { return nil }
        let dx = record.bounds.minX - bounds.minX, dy = record.bounds.minY - bounds.minY
        var result = mark
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            let moved = mark.bounds.offsetBy(dx: dx, dy: dy)
            if mark.hasDrawingHandles {
                guard let drawing = transformingDrawing(mark, to: moved) else { return nil }
                result = drawing
            } else {
                result.bounds = moved
                result.quadrilateralPoints = mark.quadrilateralPoints?.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            }
        }
        result.contents = record.contents
        if result != mark { result.modifiedAt = Date() }
        if let latest = record.review {
            // Old libraries only have the current completion flag. Do not
            // create a new revision for an unchanged, single legacy status.
            let sameLegacy = mark.reviewHistory == nil && record.reviewHistory.count == 1
                && (latest.state == .completed || latest.state == .reset)
                && mark.completed == latest.completed && mark.reviewer == latest.author
                && mark.reviewedAt == latest.date
            if !sameLegacy { result.reviewHistory = record.reviewHistory }
            result.completed = latest.completed
            result.reviewer = latest.author
            result.reviewedAt = latest.date
        }
        return result.hasValidGeometry ? result : nil
    }

    static func newFileMark(_ record: PDFCatalogAnnotation, in dictionary: PDFObjectRef,
                            pageID: String, index: Int, scope: ReaderBookGeneration) -> ReaderPDFMark? {
        var generated = Int(0)
        guard let id = record.name, UUID(uuidString: id)?.uuidString == id,
              record.identity == "name:" + id, record.subtype != "Stamp",
              pdfRead(dictionary["SynomancerFileMark"]?.flag.map { $0 ? 1 : 0 }, &generated), generated != 0,
              dictionary["IRT"] == nil,
              let imported = importedMark(record, in: dictionary, index: index, scope: scope),
              let style = imported.nativeStyle else { return nil }
        var mark = ReaderPDFMark(id: id, bookID: scope.bookID, pageIndex: index, pageID: pageID,
            bounds: imported.bounds, kind: imported.kind, contents: record.contents, paths: imported.paths,
            libraryGeneration: scope.number == 0 ? nil : scope.number, quadrilateralPoints: imported.quadrilateralPoints,
            vertexShape: imported.vertexShape, author: record.author, completed: imported.completed,
            reviewer: imported.reviewer, reviewedAt: imported.reviewedAt, reviewHistory: imported.reviewHistory)
        switch mark.kind {
        case .note:
            mark.noteStyle = .init(color: style.color)
        case .highlight, .underline, .strikeOut, .squiggly:
            mark.markupColor = style.color
        case .ink, .signature:
            mark.penStyle = .init(width: style.lineWidth ?? 2, color: style.color)
        case .rectangle, .ellipse, .arrow:
            let ends: ReaderPDFShapeStyle.Ends = style.endLine == 0 ? .none : .arrow
            mark.shapeStyle = imported.shapeStyle ?? .init(width: style.lineWidth ?? 2, ends: ends,
                                                           stroke: style.color, fill: style.interiorColor)
        case .textBox:
            mark.textStyle = imported.textStyle ?? .init(fontName: style.fontName, size: style.fontSize ?? 12,
                                                          foreground: style.fontColor)
            mark.callout = imported.callout
        case .stamp: return nil
        }
        return mark.hasValidGeometry ? mark : nil
    }

    /// Reuse the original appearance only when all visual properties match.
    static func nativeSnapshot(from old: ReaderPDFMark, to mark: ReaderPDFMark, record: PDFCatalogAnnotation,
                               page: Int) -> PDFNativeSnapshot? {
        guard old.kind == mark.kind, old.bounds.size == mark.bounds.size, mark.hasValidGeometry else { return nil }
        let delta = CGSize(width: mark.bounds.minX - old.bounds.minX, height: mark.bounds.minY - old.bounds.minY)
        var candidate = old
        if delta != .zero {
            if old.hasDrawingHandles {
                guard let moved = transformingDrawing(old, to: mark.bounds) else { return nil }
                candidate = moved
            } else {
                candidate.bounds = mark.bounds
                candidate.quadrilateralPoints = old.quadrilateralPoints?.map {
                    CGPoint(x: $0.x + delta.width, y: $0.y + delta.height)
                }
            }
        }
        candidate.contents = mark.contents
        candidate.createdAt = mark.createdAt
        candidate.modifiedAt = mark.modifiedAt
        candidate.author = mark.author
        candidate.completed = mark.completed
        candidate.reviewer = mark.reviewer
        candidate.reviewedAt = mark.reviewedAt
        candidate.reviewHistory = mark.reviewHistory
        guard candidate == mark else { return nil }
        return .init(page: page, original: record, identifier: mark.id, delta: delta,
                     comment: old.contents == mark.contents ? nil : mark.contents,
                     author: mark.author, modified: mark.modifiedAt)
    }

    /// Preserve the source appearance of an authored stamp when only its frame changes.
    /// Other edited drawings need a new appearance at the original object reference.
    static func redrawSnapshot(from old: ReaderPDFMark, to mark: ReaderPDFMark, record: PDFCatalogAnnotation,
                               page: Int) throws -> PDFNativeSnapshot? {
        guard old.kind == mark.kind, mark.hasValidGeometry else { return nil }
        if mark.kind == .stamp, old.stamp == mark.stamp, old.nativeStampName == mark.nativeStampName,
           old.nativeStampSignature == mark.nativeStampSignature {
            return .init(page: page, original: record, identifier: mark.id,
                         comment: old.contents == mark.contents ? nil : mark.contents,
                         author: mark.author, modified: mark.modifiedAt, stampBounds: mark.bounds)
        }
        guard let snapshot = try rebuiltSnapshot(mark, page: page) else { return nil }
        return .init(original: record, redrawing: snapshot)
    }

    static func rebuiltSnapshot(_ source: ReaderPDFMark, page: Int) throws -> PDFSnapshotAnnotation? {
        var mark = source
        if let style = mark.nativeStyle {
            switch mark.kind {
            case .ink, .signature:
                if mark.penStyle == nil { mark.penStyle = .init(width: style.lineWidth ?? 1, color: style.color) }
            case .rectangle, .ellipse, .arrow:
                if mark.shapeStyle == nil {
                    mark.shapeStyle = ReaderPDFShapeDrawing.style(for: mark, stroke: style.color ?? components(.black))
                }
            case .textBox:
                if mark.textStyle == nil {
                    mark.textStyle = .init(fontName: style.fontName, size: mark.fontSize ?? style.fontSize ?? 12,
                                           foreground: style.fontColor, background: style.color)
                }
            case .note:
                if mark.noteStyle == nil { mark.noteStyle = .init(color: style.color) }
            case .underline, .squiggly, .strikeOut, .highlight:
                if mark.markupColor == nil && mark.color == nil { mark.markupColor = style.color }
            case .stamp: break
            }
        }
        mark.nativeOriginID = nil
        mark.nativeStyle = nil
        mark.nativeStampName = nil
        mark.nativeStampSignature = nil
        var snapshot = try makeIndependentSnapshot(mark, page: page, preserveOutline: true)
        snapshot?.isHandwrittenSignature = source.isHandwrittenSignature
        if source.kind == .note, let raw = source.nativeStyle?.noteIcon,
           let icon = PDFCore.PDFTextAnnotationIconType(rawValue: raw) {
            snapshot?.noteIcon = icon
        }
        return snapshot
    }

    /// Describe library marks without constructing PDFKit pages or annotations.
    static func independentSnapshot(_ mark: ReaderPDFMark, page: Int) throws -> PDFSnapshotAnnotation? {
        guard mark.nativeOriginID == nil else { return nil }
        // A cloud conflict copy retains its native style but has its own identity.
        if mark.nativeStyle != nil { return try rebuiltSnapshot(mark, page: page) }
        var snapshot = try makeIndependentSnapshot(mark, page: page)
        snapshot?.isHandwrittenSignature = mark.isHandwrittenSignature
        return snapshot
    }

    private static func makeIndependentSnapshot(_ mark: ReaderPDFMark, page: Int, preserveOutline: Bool = false) throws -> PDFSnapshotAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        if mark.textStyle != nil || mark.callout != nil {
            func ink(_ color: ReaderPDFAnnotationStyle.Color) -> PDFTextBoxStyle.Ink {
                .init(.init(red: color.red, green: color.green, blue: color.blue), alpha: color.alpha)
            }
            let style = mark.textStyle ?? ReaderPDFTextStyle()
            let leader = mark.callout?.attached(to: mark.bounds)
            let ending = PDFTextBoxStyle.Ending(rawValue: leader?.ending.rawValue ?? "None") ?? .none
            let box = try PDFTextBoxStyle(font: style.fontName ?? "", size: style.size, rotation: style.rotation,
                ink: ink(style.foreground ?? .init(red: 0, green: 0, blue: 0, alpha: 1)),
                paper: style.background.map(ink), points: leader?.points ?? [], ending: ending,
                border: leader?.borderColor.map(ink), width: Double(leader?.width ?? 0),
                dash: (leader?.borderLine?.dashes ?? []).map { Double($0) }, autoFit: mark.isInlineNote)
            return .init(page: page, name: mark.id, bounds: drawingBounds(for: mark), contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: 1,
                         action: .styledText(in: mark.bounds, text: mark.contents, style: box))
        }
        if case .typed(let label) = mark.signatureAppearance {
            let ink = mark.signatureColor ?? mark.penStyle?.color ?? .init(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
            let signature = try PDFVectorStamp(name: "Signature", label: label, rotation: mark.signatureRotation ?? 0,
                                               color: .init(red: ink.red, green: ink.green, blue: ink.blue))
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: ink.alpha,
                         action: .vectorStamp(in: mark.bounds, stamp: signature))
        }
        if let stamp = mark.stamp, stamp.image == nil {
            let name = stamp.timestamp == nil ? stamp.standard?.rawValue ?? "Custom" : "Revised"
            let ink = stamp.color
            let design = try PDFVectorStamp(name: name, label: stamp.text, detail: stamp.revisionLine,
                                            rotation: stamp.rotation ?? 0,
                                            color: .init(red: ink.red, green: ink.green, blue: ink.blue))
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: ink.alpha,
                         action: .vectorStamp(in: mark.bounds, stamp: design))
        }
        if let appearance = mark.signatureAppearance ?? mark.stamp?.image {
            guard let image = appearance.image() else { return nil }
            let stamp = try PDFStampImage(image, tint: mark.signatureColor?.cgColor)
            let rotation = mark.signatureRotation ?? mark.stamp?.rotation ?? 0
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: 1,
                         action: .imageStamp(in: mark.bounds, image: stamp, signature: mark.kind == .signature, rotation: rotation))
        }
        let style = mark.shapeStyle
        let fallback: AnnotationColor = mark.isStickyNote && mark.color == nil ? .yellow : resolvedPreviewColor(for: mark)
        let stroke = mark.signatureColor ?? mark.penStyle?.color ?? style?.stroke ?? mark.noteStyle?.color
        guard let rgb = stroke ?? components(fallback) else { return nil }
        let color = PDFInkColor(red: Double(rgb.red), green: Double(rgb.green), blue: Double(rgb.blue))
        let opacity = rgb.alpha * (style?.opacity ?? mark.penStyle?.opacity ?? 1)
        let action: PDFPageEdit
        var drawing: PDFSnapshotDrawing?
        let bounds = drawingBounds(for: mark)
        switch mark.kind {
        case .note:
            action = .note(at: CGPoint(x: bounds.midX, y: bounds.midY), text: mark.contents, color: color)
        case .highlight, .underline, .strikeOut, .squiggly:
            let kind: PDFMarkupStyle = switch mark.kind {
            case .highlight: .highlight
            case .underline: .underline
            case .strikeOut: .strikeOut
            default: .squiggly
            }
            action = try PDFSnapshotAnnotation.markup(kind, points: markupQuadrilaterals(for: mark), color: color)
        case .ink, .signature:
            guard let paths = mark.paths else { return nil }
            let width = mark.penStyle?.width ?? (mark.kind == .signature ? 1.8 : 2.2)
            let nativePaths = paths.map { $0.map(Point2D.init) }
            action = .ink(paths: nativePaths, width: width, color: color)
            // Plain library pen strokes have no pressure samples. Native
            // redraws and signatures retain their authored outline below.
            if mark.kind == .ink && !preserveOutline && !mark.isHandwrittenSignature {
                var snapshot = PDFSnapshotAnnotation(page: page, name: mark.id, bounds: bounds, contents: mark.contents,
                    author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: opacity, action: action)
                snapshot.penStyle = PDFPenStyle(tip: mark.penStyle?.variableWidth == true ? .fountain : .round, width: width)
                return snapshot
            }
            let outline = try ReaderPDFPenDrawing.outlines(nativePaths, width: width, variable: mark.penStyle?.variableWidth == true)
            drawing = try PDFSnapshotDrawing(action: action, path: outline, stroke: true)
        case .rectangle, .ellipse, .arrow:
            let shape = style ?? ReaderPDFShapeStyle(width: 2, stroke: rgb)
            let width = shape.width
            let endpoints = (mark.paths?.first ?? []).map(Point2D.init)
            let geometry = ReaderPDFShapeDrawing.contours(mark.kind, style: shape, bounds: Rect2D(bounds),
                                                            endpoints: endpoints, vertex: mark.vertexShape)
            if let vertex = mark.vertexShape {
                action = .polyline(points: vertex.points.map(Point2D.init), closed: geometry.closed, width: width, color: color)
            } else if mark.kind == .arrow {
                guard endpoints.count == 2, endpoints[0] != endpoints[1] else { return nil }
                action = .line(from: endpoints[0], to: endpoints[1], arrow: !geometry.heads.isEmpty, width: width, color: color)
            } else {
                action = mark.kind == .rectangle ? .square(Rect2D(bounds), width: width, color: color)
                                                 : .ellipse(Rect2D(bounds), width: width, color: color)
            }
            let fill = geometry.closed ? shape.fill : nil
            let hatch = PDFAnnotationHatch(.init(rawValue: shape.pattern.rawValue) ?? .none, angle: shape.patternRotation ?? 0)
            let pattern = geometry.closed && hatch.pattern != .none
                ? ReaderPDFToolGeometry.bounds(geometry.path).map(hatch.elements(in:)) : nil
            guard shape.stroke != nil || fill != nil || pattern != nil else { return nil }
            drawing = try PDFSnapshotDrawing(action: action, path: geometry.path, border: geometry.border, heads: geometry.heads,
                stroke: shape.stroke != nil, fill: fill.map { .init(red: $0.red, green: $0.green, blue: $0.blue) },
                fillOpacity: shape.opacity * (fill?.alpha ?? 1), dashes: geometry.dash,
                cloud: shape.line == .scalloped ? shape.cloud.map { Double($0.intensity) } : nil, pattern: pattern,
                dots: hatch.filled, patternOpacity: mark.vertexShape == nil ? shape.opacity * PDFAnnotationHatch.opacity : opacity,
                hatch: hatch)
        case .textBox:
            if let size = mark.fontSize, !mark.contents.isEmpty {
                action = .freeText(in: bounds, text: mark.contents, size: size, color: color)
            } else {
                action = try .styledText(in: bounds, text: mark.contents,
                    style: PDFTextBoxStyle(size: mark.fontSize ?? 13, ink: .init(color, alpha: rgb.alpha)))
            }
        case .stamp: return nil
        }
        if let drawing {
            return .init(page: page, name: mark.id, bounds: bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: opacity, drawing: drawing)
        }
        return .init(page: page, name: mark.id, bounds: bounds, contents: mark.contents,
                     author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: opacity, action: action)
    }

    static func markupQuadrilaterals(for mark: ReaderPDFMark) -> [CGPoint] {
        let bounds = mark.bounds
        return mark.quadrilateralPoints ?? [
            CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY),
            CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY)
        ]
    }

    static func contains(_ point: CGPoint, in mark: ReaderPDFMark, bounds: CGRect, tolerance: CGFloat) -> Bool {
        let native = Point2D(point)
        if let callout = mark.callout?.attached(to: mark.bounds) {
            return Rect2D(mark.bounds).insetBy(dx: -tolerance, dy: -tolerance).contains(native)
                || ReaderPDFToolGeometry.contains(native, in: vertexPath(callout.points, closed: false),
                                                   stroke: callout.width + 2 * tolerance)
                || calloutArrowhead(callout).contains { ReaderPDFToolGeometry.contains(native, in: $0) }
        }
        if let shape = mark.vertexShape {
            let outline = vertexOutline(shape, style: mark.shapeStyle ?? ReaderPDFShapeStyle())
            if shape.closed, ReaderPDFToolGeometry.contains(native, in: outline) { return true }
            return ReaderPDFToolGeometry.contains(native, in: outline, stroke: Double(mark.shapeStyle?.width ?? 2) + 2 * tolerance)
        }
        switch mark.kind {
        case .note, .textBox, .stamp:
            return bounds.contains(point)
        case .rectangle, .ellipse, .arrow:
            return ReaderPDFShapeDrawing.contains(point, in: mark, tolerance: tolerance)
        case .signature where mark.signatureAppearance != nil:
            return bounds.contains(point)
        case .ink, .signature:
            let width = mark.penStyle?.width ?? mark.nativeStyle?.lineWidth ?? 2.2
            let margin = width / 2 + tolerance
            guard bounds.insetBy(dx: -margin, dy: -margin).contains(point), let paths = mark.paths else { return false }
            return ReaderPDFPenDrawing.contains(point, in: paths, width: width + 2 * tolerance)
        case .squiggly:
            return markupTextRegions(for: mark).contains {
                let painted = ReaderPDFUnderlineWave(region: $0).paintedBounds
                return $0.union(painted).insetBy(dx: -tolerance, dy: -tolerance).contains(point)
            }
        case .highlight, .underline, .strikeOut:
            return markupTextRegions(for: mark).contains { $0.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
        }
    }

    static func drawStamp(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext, showsFrame: Bool = true) {
        context.saveGState()
        defer { context.restoreGState() }
        let bounds = stampDrawingFrame(in: bounds, rotation: stamp.rotation ?? 0, context: context)
        if let image = stamp.image?.image() {
            context.draw(image, in: bounds)
            return
        }
        guard bounds.width > 2, bounds.height > 2 else { return }
        if stamp.timestamp != nil {
            drawRevisionStamp(stamp, in: bounds, context: context)
            return
        }
        if showsFrame {
            switch stamp.standard {
            case .check, .cross, .blackCheck, .blackCross:
                drawStampSymbol(stamp, in: bounds, context: context)
                return
            case .witness, .initialHere, .signHere:
                drawStampTag(stamp, in: bounds, context: context)
                return
            case .revised:
                drawRevisionStamp(stamp, in: bounds, context: context)
                return
            default:
                break
            }
        }

        let ink = stamp.color.cgColor
        let lineWidth = max(0.6, bounds.height * 0.045)
        let frame = bounds.insetBy(dx: lineWidth, dy: lineWidth)
        if showsFrame {
            let radius = frame.height * 0.18
            let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
            drawStampFrame(outline, fill: CGColor(srgbRed: 0.97, green: 0.97, blue: 0.96, alpha: 1),
                           border: ink, width: lineWidth, context: context)
        }
        drawStampText(stamp.text, size: frame.height * 0.55, color: ink,
                      in: frame.insetBy(dx: frame.width * 0.06, dy: 0), context: context)
    }

    static func stampDrawingFrame(in bounds: CGRect, rotation: Int, context: CGContext) -> CGRect {
        guard rotation != 0 else { return bounds }
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        let size = rotation.isMultiple(of: 180) ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
        return CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    }

    static func flippingArrow(_ mark: ReaderPDFMark) -> ReaderPDFMark? {
        guard mark.kind == .arrow, let endpoints = mark.paths?.first, endpoints.count == 2,
              ReaderPDFShapeDrawing.style(for: mark, stroke: nil).ends == .arrow else { return nil }
        var updated = mark
        updated.paths = [Array(endpoints.reversed())]
        return updated
    }

    private static func drawStampSymbol(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let size = min(bounds.width, bounds.height)
        context.translateBy(x: bounds.midX - size / 2, y: bounds.midY - size / 2)
        context.scaleBy(x: size / 100, y: size / 100)
        let symbol = CGMutablePath()
        let color = stamp.color.cgColor
        switch stamp.standard {
        case .check:
            symbol.addLines(between: [
                CGPoint(x: 10, y: 44), CGPoint(x: 24, y: 49), CGPoint(x: 36, y: 32),
                CGPoint(x: 77, y: 88), CGPoint(x: 92, y: 76), CGPoint(x: 35, y: 13)
            ])
            symbol.closeSubpath()
            drawStampFrame(symbol, fill: CGColor(srgbRed: 0.50, green: 0.67, blue: 0.32, alpha: 1),
                           border: color, width: 4.5, context: context)
        case .cross:
            symbol.addLines(between: [
                CGPoint(x: 15, y: 26), CGPoint(x: 39, y: 50), CGPoint(x: 15, y: 74), CGPoint(x: 26, y: 85),
                CGPoint(x: 50, y: 61), CGPoint(x: 74, y: 85), CGPoint(x: 85, y: 74), CGPoint(x: 61, y: 50),
                CGPoint(x: 85, y: 26), CGPoint(x: 74, y: 15), CGPoint(x: 50, y: 39), CGPoint(x: 26, y: 15)
            ])
            symbol.closeSubpath()
            drawStampFrame(symbol, fill: CGColor(srgbRed: 0.88, green: 0.29, blue: 0.22, alpha: 1),
                           border: color, width: 4.5, context: context)
        case .blackCheck:
            symbol.move(to: CGPoint(x: 22, y: 47))
            symbol.addQuadCurve(to: CGPoint(x: 28, y: 25), control: CGPoint(x: 22, y: 24))
            symbol.addQuadCurve(to: CGPoint(x: 79, y: 78), control: CGPoint(x: 48, y: 42))
            context.setStrokeColor(color)
            context.setLineWidth(13)
            context.setLineCap(.round)
            context.addPath(symbol)
            context.strokePath()
        case .blackCross:
            symbol.move(to: CGPoint(x: 22, y: 22))
            symbol.addLine(to: CGPoint(x: 78, y: 78))
            symbol.move(to: CGPoint(x: 22, y: 78))
            symbol.addLine(to: CGPoint(x: 78, y: 22))
            context.setStrokeColor(color)
            context.setLineWidth(9)
            context.addPath(symbol)
            context.strokePath()
        default:
            break
        }
    }

    private static func drawStampTag(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let width = max(0.5, bounds.height * 0.035)
        let frame = bounds.insetBy(dx: width, dy: width)
        let tip = min(frame.width * 0.24, frame.height * 0.62)
        let corner = min(frame.width * 0.16, frame.height * 0.23)
        let outline = CGMutablePath()
        outline.move(to: CGPoint(x: frame.minX, y: frame.midY))
        outline.addLine(to: CGPoint(x: frame.minX + tip, y: frame.maxY))
        outline.addLine(to: CGPoint(x: frame.maxX - corner, y: frame.maxY))
        outline.addQuadCurve(to: CGPoint(x: frame.maxX, y: frame.maxY - corner),
                             control: CGPoint(x: frame.maxX, y: frame.maxY))
        outline.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + corner))
        outline.addQuadCurve(to: CGPoint(x: frame.maxX - corner, y: frame.minY),
                             control: CGPoint(x: frame.maxX, y: frame.minY))
        outline.addLine(to: CGPoint(x: frame.minX + tip, y: frame.minY))
        outline.closeSubpath()
        let fill: CGColor = switch stamp.standard {
        case .witness: CGColor(srgbRed: 1, green: 0.92, blue: 0.53, alpha: 1)
        case .initialHere: CGColor(srgbRed: 0.76, green: 0.71, blue: 0.93, alpha: 1)
        default: CGColor(srgbRed: 1, green: 0.47, blue: 0.34, alpha: 1)
        }
        drawStampFrame(outline, fill: fill, border: stamp.color.cgColor, width: width, context: context)
        let label = CGRect(x: frame.minX + tip, y: frame.minY, width: frame.width - tip - corner * 0.6, height: frame.height)
        drawStampText(stamp.text, size: frame.height * 0.43, color: CGColor(gray: 0.06, alpha: 1),
                      in: label, context: context, trailing: true)
    }

    private static func drawRevisionStamp(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let width = max(0.5, bounds.height * 0.033)
        let frame = bounds.insetBy(dx: width, dy: width)
        let radius = min(frame.width, frame.height) * 0.17
        let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let ink = stamp.color.cgColor
        drawStampFrame(outline, fill: CGColor(srgbRed: 0.78, green: 0.82, blue: 0.91, alpha: 1),
                       border: ink, width: width, context: context)
        let label = frame.insetBy(dx: frame.width * 0.09, dy: frame.height * 0.10)
        guard let revisionLine = stamp.revisionLine else {
            drawStampText(stamp.text, size: frame.height * 0.43, color: ink, in: label, context: context)
            return
        }
        let title = CGRect(x: label.minX, y: label.midY, width: label.width, height: label.height * 0.50)
        let time = CGRect(x: label.minX, y: label.minY, width: label.width, height: label.height * 0.42)
        drawStampText(stamp.text, size: frame.height * 0.37, color: ink, in: title, context: context)
        drawStampText(revisionLine, size: frame.height * 0.23, color: ink, in: time, context: context)
    }

    private static func drawStampFrame(_ path: CGPath, fill: CGColor, border: CGColor, width: CGFloat,
                                       context: CGContext) {
        context.setFillColor(fill)
        context.setStrokeColor(border)
        context.setLineWidth(width)
        context.setLineJoin(.round)
        context.addPath(path)
        context.drawPath(using: .fillStroke)
    }

    private static func drawStampText(_ label: String, size: CGFloat, color: CGColor, in frame: CGRect,
                                      context: CGContext, trailing: Bool = false) {
        guard let line = try? PDFShapedText(label, font: "Helvetica-Bold", size: size).lines.first?.path() else { return }
        let textBounds = line.boundingBoxOfPath
        guard !textBounds.isEmpty, !frame.isEmpty else { return }
        let scale = min(1, frame.width / textBounds.width, frame.height / textBounds.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: trailing ? frame.maxX : frame.midX, y: frame.midY)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: trailing ? -textBounds.maxX : -textBounds.midX, y: -textBounds.midY)
        context.setFillColor(color)
        context.addPath(line)
        context.fillPath()
    }

    static func noteIcon(in bounds: CGRect, fill: ReaderPDFToolArtwork.Color) -> ReaderPDFToolArtwork {
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return ReaderPDFToolArtwork() }
        let transform = Affine2D(a: side, b: 0, c: 0, d: side,
                                 tx: bounds.midX - side / 2, ty: bounds.midY - side / 2)
        func point(_ x: Double, _ y: Double) -> Point2D { Point2D(x: x, y: y) }
        let tile = ReaderPDFToolGeometry.rectangle(Rect2D(x: 0.04, y: 0.04, width: 0.92, height: 0.92), radius: 0.05)
        let bubble: [PathElement2D] = [
            .move(point(0.31, 0.34)), .cubic(point(0.20, 0.39), point(0.15, 0.46), point(0.15, 0.55)),
            .cubic(point(0.15, 0.69), point(0.31, 0.80), point(0.50, 0.80)),
            .cubic(point(0.69, 0.80), point(0.85, 0.69), point(0.85, 0.55)),
            .cubic(point(0.85, 0.41), point(0.69, 0.30), point(0.48, 0.30)),
            .quad(point(0.38, 0.21), point(0.25, 0.19)), .quad(point(0.31, 0.26), point(0.31, 0.34)), .close
        ]
        var artwork = ReaderPDFToolArtwork()
        let black = ReaderPDFToolArtwork.Color(red: 0, green: 0, blue: 0, alpha: 1)
        let white = ReaderPDFToolArtwork.Color(red: 1, green: 1, blue: 1, alpha: 1)
        for (elements, color) in [(tile, fill), (bubble, white)] {
            if let path = try? Geometry64.apply(transform, to: elements) {
                artwork.fill(path, color)
                artwork.stroke(path, black, width: 0.033 * side)
            }
        }
        return artwork
    }

    static func markupTextRegions(for mark: ReaderPDFMark) -> [CGRect] {
        guard let points = mark.quadrilateralPoints, points.count.isMultiple(of: 4) else { return [mark.bounds] }
        let regions = stride(from: 0, to: points.count, by: 4).map { index in
            ReaderPDFStrokeGeometry.bounds(of: [Array(points[index..<(index + 4)])]).intersection(mark.bounds)
        }.filter { !$0.isEmpty }
        return regions.isEmpty ? [mark.bounds] : regions
    }

    static func previewColor(for mark: ReaderPDFMark) -> CGColor {
        resolvedPreviewColor(for: mark).cgColor
    }

    static func previewStyleColor(for mark: ReaderPDFMark) -> ReaderPDFAnnotationStyle.Color? {
        components(resolvedPreviewColor(for: mark))
    }

    static func markupToolColor(for kind: ReaderPDFMark.Kind, selection: ReaderPDFAnnotationStyle.Color?) -> CGColor {
        let color = selection.map(platformColor) ?? (kind == .highlight ? .yellow : .systemOrange)
        return (kind == .highlight ? readableHighlightColor(color) : color).cgColor
    }

    private static let highlightOpacity: CGFloat = 0.32

    static func readableHighlightColor(_ color: AnnotationColor) -> AnnotationColor {
        // A separately composited annotation cannot multiply against the PDF text underneath it.
        color.withAlphaComponent(min(color.cgColor.alpha, highlightOpacity))
    }

    enum MarkupColor: String, CaseIterable {
        case yellow, red, green, blue, purple

        var title: String {
            switch self {
            case .yellow: String(appLocalized: "Yellow")
            case .red: String(appLocalized: "Red")
            case .green: String(appLocalized: "Green")
            case .blue: String(appLocalized: "Blue")
            case .purple: String(appLocalized: "Purple")
            }
        }

        func applying(to mark: ReaderPDFMark) -> ReaderPDFMark {
            let alpha = mark.markupColor?.alpha ?? mark.nativeStyle?.color?.alpha ?? (mark.kind == .highlight ? highlightOpacity : 1)
            var updated = mark
            updated.markupColor = switch self {
            case .yellow: .init(red: 1, green: 0.83, blue: 0.09, alpha: alpha)
            case .red: .init(red: 1, green: 0.22, blue: 0.28, alpha: alpha)
            case .green: .init(red: 0.20, green: 0.72, blue: 0.40, alpha: alpha)
            case .blue: .init(red: 0.12, green: 0.51, blue: 0.94, alpha: alpha)
            case .purple: .init(red: 0.62, green: 0.35, blue: 0.91, alpha: alpha)
            }
            return updated
        }
    }

    static func filterColor(for mark: ReaderPDFMark) -> Int? {
        guard let color = mark.stamp?.color ?? mark.signatureColor ?? mark.noteStyle?.color
                ?? mark.shapeStyle?.stroke ?? mark.penStyle?.color ?? mark.textStyle?.foreground
                ?? previewStyleColor(for: mark) else { return nil }
        guard color.isValid else { return nil }
        let red = Int((color.red * 255).rounded())
        let green = Int((color.green * 255).rounded())
        let blue = Int((color.blue * 255).rounded())
        return red << 16 | green << 8 | blue
    }

    static func matchesSearch(_ query: String, mark: ReaderPDFMark, allowsCopying: Bool,
                              excerpt: @autoclosure () -> String?) -> Bool {
        if mark.kind.hasEditableText || (mark.kind.isTextMarkup && mark.nativeOriginID != nil) {
            if mark.contents.localizedStandardContains(query) { return true }
        }
        return allowsCopying && mark.kind.isTextMarkup && excerpt()?.localizedStandardContains(query) == true
    }

    private static func resolvedPreviewColor(for mark: ReaderPDFMark) -> AnnotationColor {
        let nativeColor = mark.color == nil ? mark.nativeStyle?.color : nil
        let color = (mark.markupColor ?? nativeColor).map(platformColor) ?? defaultColor(for: mark)
        return mark.kind == .highlight ? readableHighlightColor(color) : color
    }

    static func defaultColor(for mark: ReaderPDFMark) -> AnnotationColor {
        if let color = mark.markupColor { return platformColor(color) }
        return switch mark.color {
        case .black: .black
        case .blue: .systemBlue
        case .red: .systemRed
        case .green: .systemGreen
        case nil: mark.kind == .highlight ? .yellow : .systemOrange
        }
    }

    static func components(_ color: AnnotationColor) -> ReaderPDFAnnotationStyle.Color? {
        let rgb: AnnotationColor
        #if os(macOS)
        guard let converted = color.usingColorSpace(.sRGB) else { return nil }
        rgb = converted
        #else
        rgb = color
        #endif
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        #if os(macOS)
        rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        #else
        guard rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        #endif
        return .init(red: red, green: green, blue: blue, alpha: alpha)
    }

    static func platformColor(_ color: ReaderPDFAnnotationStyle.Color) -> AnnotationColor {
        AnnotationColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    static func rawInkPaths(in bounds: CGRect, dictionary: PDFObjectRef?,
                            fallback: () -> [[CGPoint]]? = { nil }) -> [[CGPoint]]? {
        if let dictionary, let subtype = dictionary["Subtype"]?.name, subtype == "Ink",
           let rect = dictionary["Rect"]?.matching(.array), (rect.count ?? 0) == 4,
           let raw = dictionary["InkList"]?.matching(.array), (1...64).contains((raw.count ?? 0)) {
            let edges = [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY]
            guard edges.indices.allSatisfy({ index in
                var value: CGFloat = 0
                return pdfRead(rect[index]?.number, &value) && abs(value - edges[index]) <= 0.002
            }) else { return nil }
            let count = (raw.count ?? 0)
            var remaining = ReaderPDFMark.maximumPathPoints
            var strokes: [[CGPoint]] = []
            for index in 0..<count {
                guard let stroke = raw[index]?.matching(.array) else { return nil }
                let coordinates = (stroke.count ?? 0)
                guard coordinates >= 2, coordinates.isMultiple(of: 2) else { return nil }
                let total = coordinates / 2
                let maximum = min(max(2, remaining / (count - index)), max(2, total))
                var samples: [CGPoint] = []
                for position in 0..<maximum {
                    let offset = 2 * (position * (total - 1) / (maximum - 1))
                    var x: CGFloat = 0
                    var y: CGFloat = 0
                    guard pdfRead(stroke[offset]?.number, &x), pdfRead(stroke[offset + 1]?.number, &y)
                    else { return nil }
                    samples.append(CGPoint(x: x, y: y))
                }
                strokes.append(samples)
                remaining -= maximum
            }
            return strokes
        }
        return fallback()
    }

    static func normalizedInkPaths(_ paths: [[CGPoint]], in bounds: CGRect, lineWidth: CGFloat,
                                           recoversOutsideBounds: Bool) -> [[CGPoint]]? {
        guard !bounds.isEmpty, paths.joined().allSatisfy({
            $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }) else { return nil }
        let margin = max(1, lineWidth / 2)
        let limit = bounds.insetBy(dx: -margin, dy: -margin)
        if paths.joined().allSatisfy({ $0.x >= limit.minX && $0.x <= limit.maxX
            && $0.y >= limit.minY && $0.y <= limit.maxY }) {
            return paths.map { stroke in
                stroke.map { CGPoint(x: min(bounds.maxX, max(bounds.minX, $0.x)),
                                     y: min(bounds.maxY, max(bounds.minY, $0.y))) }
            }
        }
        guard recoversOutsideBounds else { return nil }
        // An editor can update /Rect and /AP while leaving the authored /InkList in its old coordinate range.
        // Put the editable trace inside the visible annotation rectangle without dropping or clipping the stroke.
        let inset = min(margin, min(bounds.width, bounds.height) / 4)
        let target = bounds.insetBy(dx: inset, dy: inset)
        if let fitted = ReaderPDFStrokeGeometry.fit(paths, inside: target) { return fitted }
        let center = CGPoint(x: target.midX, y: target.midY)
        return paths.map { $0.map { _ in center } }
    }

    static func textSize(for text: String, in bounds: CGRect) -> CGFloat? {
        guard bounds.width > 10, bounds.height > 8 else { return nil }
        let usable = CGSize(width: bounds.width - 10, height: .greatestFiniteMagnitude)
        return stride(from: CGFloat(13), through: 8, by: -0.5).first { size in
            let rect = (text as NSString).boundingRect(with: usable,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: AnnotationFont.systemFont(ofSize: size)], context: nil)
            return rect.height.rounded(.up) + 8 <= bounds.height && rect.width <= usable.width
        }
    }

    static func inlineTextBounds(for text: String, style: ReaderPDFTextStyle, anchor: CGRect,
                                         in page: CGRect, resizeWidth: Bool) -> CGRect {
        let sideways = style.rotation % 180 != 0
        let available = sideways ? page.height : page.width
        let widthLimit = min(available, resizeWidth ? 360 : max(24, anchor.width))
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) }
            ?? .systemFont(ofSize: style.size)
        let size = styledTextSize(text, style: style, width: widthLimit)
        let textWidth = resizeWidth ? min(widthLimit, max(24, size.width.rounded(.up) + 12)) : widthLimit
        let lineHeight = (font.ascender + abs(font.descender) + font.leading).rounded(.up)
        let textHeight = min(sideways ? page.width : page.height,
                             max(24, max(size.height.rounded(.up), lineHeight) + 12))
        let width = sideways ? textHeight : textWidth
        let height = sideways ? textWidth : textHeight
        let x = min(max(anchor.minX, page.minX), page.maxX - width)
        let top = max(min(anchor.maxY, page.maxY), page.minY + height)
        return CGRect(x: x, y: top - height, width: width, height: height)
    }

    private static func styledTextSize(_ text: String, style: ReaderPDFTextStyle, width: CGFloat) -> CGSize {
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) }
            ?? .systemFont(ofSize: style.size)
        return (text as NSString).boundingRect(
            with: CGSize(width: max(1, width - 10), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).size
    }

}

enum ReaderPDFStrokeGeometry {
    static func erase(_ paths: [[CGPoint]], along gesture: [CGPoint], radius: CGFloat, first: CGPoint) -> [[CGPoint]] {
        let points = gesture.map(Point2D.init)
        let origin = Point2D(first)
        let eraserSegments = points.count == 1 ? [(origin, origin)] : Array(zip(points, points.dropFirst()))
        let squaredRadius = radius * radius
        var changed = false
        func hit(_ point: Point2D) -> Bool {
            eraserSegments.contains { start, end in
                let dx = end.x - start.x
                let dy = end.y - start.y
                let distance = dx * dx + dy * dy
                let fraction = distance == 0 ? 0 : min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / distance))
                let x = point.x - start.x - dx * fraction
                let y = point.y - start.y - dy * fraction
                return x * x + y * y <= squaredRadius
            }
        }
        let step = max(0.5, radius / 2)
        var fragments: [[Point2D]] = []
        for stroke in paths {
            let path = stroke.map(Point2D.init)
            var fragment: [Point2D] = []
            for (start, end) in zip(path, path.dropFirst()) {
                let count = min(256, max(1, Int(ceil(hypot(end.x - start.x, end.y - start.y) / step))))
                for sample in 0..<count {
                    let t = Double(sample) / Double(count)
                    let point = Point2D(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                    if hit(point) {
                        changed = true
                        if fragment.count > 1 { fragments.append(fragment) }
                        fragment.removeAll(keepingCapacity: true)
                    } else {
                        fragment.append(point)
                    }
                }
            }
            if let last = path.last {
                if hit(last) { changed = true } else { fragment.append(last) }
            }
            if fragment.count > 1 { fragments.append(fragment) }
        }
        guard changed else { return paths }
        let limit = ReaderPDFMark.maximumPathPoints / max(1, min(64, fragments.count))
        return fragments.prefix(64).map { fragment in
            sampled(fragment.map { CGPoint(x: $0.x, y: $0.y) }, maximum: limit)
        }
    }

    static func ink(_ paths: [[CGPoint]], in crop: CGRect, padding: CGFloat = 3)
        -> (bounds: CGRect, paths: [[CGPoint]])? {
        let clamped = paths.map { path in
            path.map { point in
                CGPoint(x: min(max(point.x, crop.minX), crop.maxX), y: min(max(point.y, crop.minY), crop.maxY))
            }
        }
        let trace = bounds(of: clamped)
        guard !trace.isNull, max(trace.width, trace.height) >= 0.5 else { return nil }
        return (trace.insetBy(dx: -padding, dy: -padding).intersection(crop), clamped)
    }

    static func bounds(of paths: [[CGPoint]]) -> CGRect {
        var left = Double.infinity, top = Double.infinity
        var right = -Double.infinity, bottom = -Double.infinity
        for point in paths.joined() {
            guard point.x.isFinite, point.y.isFinite else { return .null }
            left = min(left, point.x)
            top = min(top, point.y)
            right = max(right, point.x)
            bottom = max(bottom, point.y)
        }
        guard left.isFinite else { return .null }
        return Rect2D(x: left, y: top, width: right - left, height: bottom - top).platform
    }

    static func sampled(_ points: [CGPoint], maximum: Int) -> [CGPoint] {
        guard maximum >= 2, points.count >= 2 else { return [] }
        guard points.count > maximum else { return points }
        return (0..<maximum).map { index in
            points[index * (points.count - 1) / (maximum - 1)]
        }
    }

    static func fit(_ paths: [[CGPoint]], inside target: CGRect) -> [[CGPoint]]? {
        let source = bounds(of: paths)
        guard !source.isNull, !target.isEmpty, max(source.width, source.height) > 0 else { return nil }
        let scale = min(target.width / max(source.width, 1), target.height / max(source.height, 1))
        guard scale.isFinite, scale > 0 else { return nil }
        return paths.map { stroke in
            stroke.map { point in
                CGPoint(x: target.midX + (point.x - source.midX) * scale,
                        y: target.midY + (point.y - source.midY) * scale)
            }
        }
    }
}
