import CoreGraphics
import Foundation
@_spi(Rendering) import GraphicsCore

extension CGContext {
    func paintPixels(_ pixels: RasterPixels, in box: CGRect, interpolate: Bool) throws {
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("print pixel format") }
        let provider = try require(CGDataProvider(data: pixels.bytes as CFData))
        let image = try require(CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: pixels.bytesPerRow, space: try require(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: interpolate, intent: .defaultIntent))
        draw(image, in: box)
    }
}

@_spi(PDFRendering) extension PDFOutput {
    public func drawPage(in bounds: CGRect, _ draw: (PDFOutputPage) throws -> Void) throws {
        try drawPage(in: Rect2D(bounds), draw)
    }
}

@_spi(PDFRendering) extension PDFOutputPage {
    public var ctm: CGAffineTransform { transform.platform }
    public func concatenate(_ t: CGAffineTransform) { concatenate(Affine2D(t)) }
    public func clip(to rect: CGRect) { clip(to: Rect2D(rect)) }
    public func fill(_ rect: CGRect) { fill(Rect2D(rect)) }
    public func fill(_ rects: [CGRect]) { fill(rects.map(Rect2D.init)) }
    public func paintRaster(_ pixels: RasterPixels, in rect: CGRect) throws {
        try paintRaster(pixels, in: Rect2D(rect))
    }
    public func move(to point: CGPoint) { move(to: Point2D(point)) }
    public func addLine(to point: CGPoint) { addLine(to: Point2D(point)) }
    public func paintImage(_ image: CGImage, in rect: CGRect) throws {
        let (rgb, alpha) = try PDFStampImage.samples(image)
        try paintSamples(rgb, alpha: alpha, width: image.width, height: image.height,
                         interpolate: image.shouldInterpolate, in: Rect2D(rect))
    }
}

/// Only system drawing destinations receive a platform path or color.
extension CGContext: PDFReplayTarget {
    func concatenate(_ t: Affine2D) { concatenate(t.platform) }
    func appendContour(_ path: PDFContour) throws { addPath(try PDFGeometry.path(path.elements)) }
    func fill(_ boxes: [Rect2D]) { fill(boxes.map(\.platform)) }
    func clip(to box: Rect2D) { clip(to: box.platform) }
    func fillContour(_ rule: FillRule) { fillPath(using: rule == .evenOdd ? .evenOdd : .winding) }
    func clipContour(_ rule: FillRule) { clip(using: rule == .evenOdd ? .evenOdd : .winding) }
    func beginGroup(opacity: Double?, blend: PDFPaintBlend?) {
        if let opacity { setAlpha(opacity) }
        if let blend { setBlendMode(blend.cgMode) }
        beginTransparencyLayer(auxiliaryInfo: nil)
    }
    func setPaint(_ color: SRGBA, stroke: Bool) {
        let c = color.components
        if stroke { setStrokeColor(red: c.x, green: c.y, blue: c.z, alpha: c.w) }
        else { setFillColor(red: c.x, green: c.y, blue: c.z, alpha: c.w) }
    }
    func hairline(_ pen: StrokeStyle, trimmed: Bool) {
        setLineWidth(0)
        setLineCap(pen.startCap == .round ? .round : pen.startCap == .square ? .square : .butt)
        setLineJoin(pen.join == .round ? .round : pen.join == .miter ? .miter : .bevel)
        setMiterLimit(pen.miterLimit)
        if !trimmed { setLineDash(phase: pen.phase, lengths: pen.dash.map { CGFloat($0) }) }
    }
    func shade(_ ramp: Gradient, maskOpacity: Double?) throws {
        guard maskOpacity == nil else { throw PDFUnsupported("print mask needs bounds") }
        try ramp.writeShading(to: self)
    }
    func applyRamp(_ ramp: Gradient, paper: Rect2D, bounds: Rect2D, opacity: Double, pixels: inout Int) throws {
        try ramp.clipPrintRamp(to: self, paper: paper.platform, bounds: bounds.platform, opacity: opacity, pixels: &pixels)
    }
    func paintPixels(_ pixels: RasterPixels, in box: Rect2D, interpolate: Bool) throws {
        try paintPixels(pixels, in: box.platform, interpolate: interpolate)
    }
}
