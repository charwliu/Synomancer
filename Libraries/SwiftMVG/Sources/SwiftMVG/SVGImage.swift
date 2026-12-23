import Foundation
import ImageIO

private struct SVGImage: MVGResources {
    let id = ImageID(value: UUID())
    let pixels: CGImage

    func image(_ id: ImageID) throws -> CGImage {
        guard self.id == id else { throw MVGError.invalidResource }
        return pixels
    }

    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.invalidResource }
    func outline(font: FontID, glyph: UInt32) throws -> Path64? { throw MVGError.invalidResource }
    func bitmap(font: FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? {
        throw MVGError.invalidResource
    }
}

extension SVGRecording {
    private func embeddedImage(_ href: String) throws -> DisplayList {
        if let cached = images[href] { return cached }
        let types = ["data:image/png;base64": "public.png", "data:image/jpeg;base64": "public.jpeg"]
        guard let comma = href.firstIndex(of: ","),
              let type = types[String(href[..<comma]).lowercased()] else { throw MVGError.unsupportedFeature }
        let payload = href[href.index(after: comma)...].filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: payload),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type, CGImageSourceGetCount(source) == 1,
              let attrs = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = attrs[kCGImagePropertyPixelWidth as String] as? Int,
              let h = attrs[kCGImagePropertyPixelHeight as String] as? Int else { throw MVGError.invalidResource }
        guard (1...16384).contains(w), (1...16384).contains(h),
              w * h <= (16 << 20) - imagePixels else { throw MVGError.capacityExceeded }
        imagePixels += w * h
        guard let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil),
              pixels.width == w, pixels.height == h else { throw MVGError.invalidResource }
        let resource = SVGImage(pixels: pixels)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let child = try MVGRecorder(bounds: rect, resources: resource)
        try child.drawImage(resource.id, in: rect)
        let list = try child.finish()
        images[href] = list
        return list
    }

    func drawImage(_ a: SVGAttributes) throws {
        guard let href = a["href"] ?? a["xlink:href"] else { throw MVGError.invalidResource }
        let list = try embeddedImage(href)
        let rect = try CGRect(x: svgLength(a["x"], user.width), y: svgLength(a["y"], user.height),
                              width: svgLength(a["width"], user.width, list.bounds.width),
                              height: svgLength(a["height"], user.height, list.bounds.height))
        guard rect.size.width >= 0, rect.size.height >= 0 else { throw MVGError.invalidGeometry }
        if rect.isEmpty { return }
        let mapping = try svgMapping(list.bounds, rect.size, a["preserveAspectRatio"])
        try recorder.clip(rect.mvgPath, rule: .nonZero)
        try recorder.draw(list, transform: .init(translationX: rect.minX, y: rect.minY).compose(mapping), opacity: 1)
    }
}
