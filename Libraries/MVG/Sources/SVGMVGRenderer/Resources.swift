import Foundation
import CoreGraphics
import GraphicsCore
import SVG
import MVG

// A custom font snapshot may use the same face ID for several run sizes.
private struct FontKey: Hashable {
    let face: GraphicsCore.FontID
    let pixelsPerEm: Double

    init(_ run: GraphicsCore.GlyphRun) {
        face = run.font
        pixelsPerEm = min(128, run.fontSize)
    }
}

private struct GlyphKey: Hashable {
    let font: MVG.FontID
    let glyph: UInt32
}

/// One immutable translation table per display list. UUIDs never escape this resource domain.
struct Resources: MVGResources {
    private var imageIDs: [GraphicsCore.ImageID: MVG.ImageID] = [:]
    private var images: [MVG.ImageID: CGImage] = [:]
    private var fontIDs: [FontKey: MVG.FontID] = [:]
    private var outlines: [GlyphKey: [PathElement2D]] = [:]
    private var bitmaps: [GlyphKey: GlyphBitmap] = [:]

    init(_ scene: SVGScene) throws {
        let snapshot = scene.resources
        for (id, item) in snapshot.images {
            try Task.checkCancellation()
            guard item.format == .premultipliedRGBA8, item.space == .sRGB, item.orientation == .up
            else { throw MVGError.unsupportedFeature }
            imageIDs[id] = try store(item.bytes, item.width, item.height, item.rowBytes)
        }
        for stream in [scene.commands] + scene.definitions.values {
            try Task.checkCancellation()
            for command in stream {
                guard case .glyphs(let layout, let paint) = command else { continue }
                for run in layout.text.runs {
                    guard let fonts = snapshot.fonts else { throw MVGError.invalidResource }
                    let font = FontKey(run)
                    let id = fontIDs[font] ?? MVG.FontID(value: UUID())
                    fontIDs[font] = id
                    for glyph in run.glyphs {
                        try Task.checkCancellation()
                        let key = GlyphKey(font: id, glyph: glyph.id.value)
                        if outlines[key] != nil { continue }
                        if bitmaps[key] != nil {
                            guard paint.stroke == nil else { throw MVGError.unsupportedFeature }
                            continue
                        }
                        if let vector = try fonts.outline(glyph.id, in: run.font) {
                            outlines[key] = vector
                        } else {
                            guard paint.stroke == nil else { throw MVGError.unsupportedFeature }
                            let image = try fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: font.pixelsPerEm)
                            guard image.format == .premultipliedSRGBA8 else { throw MVGError.unsupportedFeature }
                            let token = try store(image.bytes, image.width, image.height, 4 * image.width)
                            bitmaps[key] = GlyphBitmap(image: token, boundsInEm: rect(image.emBounds), isColor: true)
                        }
                    }
                }
            }
        }
    }

    private mutating func store(_ bytes: [UInt8], _ w: Int, _ h: Int, _ stride: Int) throws -> MVG.ImageID {
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stride, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw MVGError.invalidResource }
        let id = MVG.ImageID(value: UUID())
        images[id] = image
        return id
    }

    func imageID(_ id: GraphicsCore.ImageID) throws -> MVG.ImageID {
        guard let result = imageIDs[id] else { throw MVGError.invalidResource }
        return result
    }

    func fontID(_ run: GraphicsCore.GlyphRun) throws -> MVG.FontID {
        guard let result = fontIDs[FontKey(run)] else { throw MVGError.invalidResource }
        return result
    }

    func image(_ id: MVG.ImageID) throws -> CGImage {
        guard let result = images[id] else { throw MVGError.invalidResource }
        return result
    }

    func mask(_ id: MaskID) throws -> DisplayList { throw MVGError.unsupportedFeature }
    func outline(font: MVG.FontID, glyph: UInt32) throws -> [PathElement2D]? {
        outlines[GlyphKey(font: font, glyph: glyph)]
    }
    func bitmap(font: MVG.FontID, glyph: UInt32, pixelsPerEm: Int) throws -> GlyphBitmap? {
        bitmaps[GlyphKey(font: font, glyph: glyph)]
    }
}
