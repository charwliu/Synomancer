import Accelerate
import CoreGraphics
import Foundation
@_spi(Rendering) @_spi(PDFRendering) import GraphicsCore

@_spi(PDFRendering) public enum PDFPlatformImage {
    public static func make(_ pixels: RasterPixels, interpolate: Bool = true) throws -> CGImage {
        guard pixels.space == .sRGB, !pixels.isMask else { throw PDFUnsupported("sRGB image pixels") }
        let provider = try require(CGDataProvider(data: pixels.bytes as CFData))
        return try require(CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: pixels.bytesPerRow, space: try require(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: interpolate, intent: .defaultIntent))
    }

    public static func pixels(_ image: CGImage) throws -> RasterPixels {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w < 65536, h < 65536, w <= (64 << 20) / h else {
            throw PDFUnsupported("image dimensions")
        }
        let space = try require(CGColorSpace(name: CGColorSpace.sRGB))
        if image.colorSpace == space, image.bitsPerComponent == 8, image.bitsPerPixel == 32,
           image.alphaInfo == .premultipliedLast, image.decode == nil,
           [CGBitmapInfo(rawValue: 0), .byteOrder32Big].contains(image.bitmapInfo.intersection(.byteOrderMask)),
           let data = image.dataProvider?.data,
           let pixels = RasterPixels(width: w, height: h, bytesPerRow: image.bytesPerRow, bytes: data as Data) {
            return pixels
        }
        try Task.checkCancellation()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).union(.byteOrder32Big)
        guard var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                                               bitmapInfo: info, renderingIntent: .defaultIntent) else {
            throw PDFUnsupported("image pixel format")
        }
        var buffer = vImage_Buffer()
        let status = vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoFlags))
        defer { free(buffer.data) }
        guard status == kvImageNoError, let bytes = buffer.data, buffer.rowBytes <= Int.max / h,
              let pixels = RasterPixels(width: w, height: h, bytesPerRow: buffer.rowBytes,
                                        bytes: Data(bytes: bytes, count: buffer.rowBytes * h)) else {
            throw PDFUnsupported("image color conversion")
        }
        try Task.checkCancellation()
        return pixels
    }
}

extension PDFStampImage {
    public init(_ image: CGImage, tint: CGColor? = nil) throws {
        try Self.checkDimensions(width: image.width, height: image.height)
        let pixels = try PDFPlatformImage.pixels(image)
        guard let tint else {
            try self.init(pixels)
            return
        }
        let space = try require(CGColorSpace(name: CGColorSpace.sRGB))
        let color = try require(tint.converted(to: space, intent: .defaultIntent, options: nil)?.components)
        guard color.count == 4, color.allSatisfy(\.isFinite) else { throw PDFUnsupported("stamp tint") }
        let (rgb, mask) = try pixels.unassociatedSamples()
        var samples = rgb
        var alpha = mask ?? Array(repeating: 255, count: pixels.width * pixels.height)
        let channels = color.prefix(3).map { UInt8(clamping: Int(($0 * 255).rounded())) }
        for i in alpha.indices {
            if i.isMultiple(of: 16384) { try Task.checkCancellation() }
            alpha[i] = UInt8(clamping: Int((Double(alpha[i]) * color[3]).rounded()))
            for c in 0..<3 { samples[3*i + c] = alpha[i] == 0 ? 0 : channels[c] }
        }
        try self.init(width: pixels.width, height: pixels.height, samples: samples,
                      alpha: alpha.allSatisfy { $0 == 255 } ? nil : alpha)
    }
}

extension CGContext {
    func paintPixels(_ pixels: RasterPixels, in box: CGRect, interpolate: Bool) throws {
        draw(try PDFPlatformImage.make(pixels, interpolate: interpolate), in: box)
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
        try ramp.clipPrintRamp(to: self, paper: paper, bounds: bounds, opacity: opacity, pixels: &pixels)
    }
    func paintPixels(_ pixels: RasterPixels, in box: Rect2D, interpolate: Bool) throws {
        try paintPixels(pixels, in: box.platform, interpolate: interpolate)
    }
}

extension Gradient {
    /// The caller has already intersected the painted geometry with the
    /// retained region. Rebuild the ramp from colors, without source objects.
    func writeShading(to context: CGContext) throws {
        let ctm = context.ctm
        let clip = Rect2D(context.boundingBoxOfClipPath)
        var box = clip.applying(Affine2D(ctm)).integral
        // A vector print destination does not expose bitmap dimensions.
        if context.width > 0, context.height > 0 {
            box = box.intersection(Rect2D(x: 0, y: 0, width: Double(context.width), height: Double(context.height)))
        }
        guard !box.isEmpty else { return }
        guard box.width <= 4096, box.height <= 4096 else { throw PDFUnsupported("print ramp dimensions") }
        let grid = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: box.minX, ty: box.maxY)
        let map = try Geometry64.compose(Geometry64.inverse(PDFGeometry.transform(ctm)), grid)
        let pixels = try raster(width: Int(box.width), height: Int(box.height), pixelsToUser: map)
        context.saveGState()
        defer { context.restoreGState() }
        context.concatenate(ctm.inverted())
        try context.paintPixels(pixels, in: box, interpolate: false)
    }

    /// The restricted print path may only produce pixels. Build a DeviceGray
    /// clip on the destination pixel grid, without a vector PDF intermediate.
    func clipPrintRamp(to output: CGContext, paper: Rect2D, bounds: Rect2D,
                       opacity: Double, pixels: inout Int) throws {
        let sx = Double(output.width) / paper.width, sy = Double(output.height) / paper.height
        let scale = Affine2D(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0)
        let box = bounds.intersection(paper).applying(scale).integral
            .intersection(Rect2D(x: 0, y: 0, width: Double(output.width), height: Double(output.height)))
        guard !box.isEmpty, output.width <= 4096, output.height <= 4096 else {
            throw PDFUnsupported("print mask dimensions")
        }
        let width = Int(box.width), height = Int(box.height)
        pixels -= width * height
        guard pixels >= 0 else { throw PDFUnsupported("print mask pixel budget") }
        let grid = Affine2D(a: 1 / sx, b: 0, c: 0, d: -1 / sy, tx: box.minX / sx, ty: box.maxY / sy)
        let coverage = try raster(width: width, height: height, pixelsToUser: grid, luminosity: opacity)
        let provider = try require(CGDataProvider(data: coverage.bytes as CFData))
        let mask = try require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent), "print mask")
        output.clip(to: try box.applying(Geometry64.inverse(scale)).platform, mask: mask)
    }
}
