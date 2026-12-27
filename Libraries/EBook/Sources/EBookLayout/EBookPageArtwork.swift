import CoreGraphics
import EBookStyles
import Foundation
import GraphicsCore
import GraphicsCoreCG
import SVG

package struct EBookPageArtwork: Sendable {
    package enum Command: Sendable {
        case save, restore
        case beginGroup(Rect2D, Double, EBookCSS.BlendMode)
        case endGroup
        case clip([PathElement2D])
        case transform(Affine2D)
        case fill(SRGBA, Rect2D)
        case fillPath(SRGBA, [PathElement2D])
        case text(TextBlob, SRGBA)
        case svg(SVGScene)
        case image(ImageID, Rect2D)
    }

    struct Hit: Sendable {
        let link: EBookChapter.Link?
        let contains: @Sendable (Point2D) -> Bool

        init(link: EBookChapter.Link?, contains: @escaping @Sendable (CGPoint) -> Bool) {
            self.link = link
            self.contains = { contains(CGPoint(x: $0.x, y: $0.y)) }
        }
    }

    package let bounds: Rect2D
    package let paper: Rect2D
    // Only the balanced body between underlays and the search overlay is reusable.
    package struct Body: Sendable {
        package let layoutScope: SIMD2<UInt64>
        package let page: Int
        package let tableOnly: Bool
        package let offset: Double?
        package let range: Range<Int>
        // Page-space runs inside each column clip, before any external inline
        // objects. Order includes empty columns so overlay changes never rekey them.
        package let baselines: [Double]
        package let columnInk: [Range<Int>]
    }
    // One-for-one replacements for outline commands. Decorations, clipping and
    // overlays keep their original order. Never mix incompatible face sets.
    package struct HBAtlas: Sendable {
        package let commands: [Command]
        package let resources: ResourceTable
    }
    // A variable face or synthetic style can be instantiated per shaped line.
    // Keep the exact provider for every used ID, including discretionary hyphens.
    private struct PageFonts: FontResources {
        var owners = [FontID: any FontResources]()
        var fonts: Set<FontID> { Set(owners.keys) }

        private func owner(_ id: FontID) throws -> any FontResources {
            guard let value = owners[id] else { throw FontError.invalidResource }
            return value
        }

        func face(_ id: FontID) throws -> FontFace { try owner(id).face(id) }
        func outline(_ glyph: GlyphID, in font: FontID) throws -> [PathElement2D]? {
            try owner(font).outline(glyph, in: font)
        }
        func bitmap(_ glyph: GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
            try owner(font).bitmap(glyph, in: font, pixelsPerEm: pixelsPerEm)
        }
    }

    package let hbAtlas: HBAtlas?
    package let body: Body?
    package let commands: [Command]
    package let resources: ResourceTable
    let hits: [Hit]

    package func link(atPagePoint point: Point2D) -> EBookChapter.Link? {
        guard point.x >= bounds.origin.x, point.y >= bounds.origin.y,
              point.x < bounds.origin.x + bounds.size.width, point.y < bounds.origin.y + bounds.size.height else { return nil }
        return hits.last { $0.contains(point) }?.link
    }

    struct Builder {
        private static let maxImageBytes = 32 << 20
        private let scope: SIMD2<UInt64>
        private var images: [EBookDecodedImages.Request: ImageResource] = [:]
        private var strikes = [ImageResource]()
        private var remainingImageBytes = Self.maxImageBytes
        var commands: [Command] = []
        var positionedRuns: [Int: TextBlob]? = nil

        mutating func position(_ blob: TextBlob, run index: Int, at origin: CGPoint) {
            guard positionedRuns != nil else { return }
            let source = blob.runs[index]
            guard source.glyphs.allSatisfy({ $0.transform == nil }),
                  let run = try? GlyphRun(font: source.font, fontSize: source.fontSize, glyphs: source.glyphs,
                        orientation: source.orientation, runToUser: Affine2D(a: 1, b: 0, c: 0, d: 1, tx: origin.x, ty: origin.y)),
                  let text = try? TextBlob(drawingOnly: [run], fonts: blob.fonts) else {
                positionedRuns = nil
                return
            }
            positionedRuns?[commands.count] = text
        }

        private func makeAtlas() -> HBAtlas? {
            guard let positionedRuns, !positionedRuns.isEmpty else { return nil }
            guard let scope = positionedRuns.values.first?.runs.first?.font.scope else { return nil }
            var fonts = PageFonts()
            var alternate = commands
            for (index, blob) in positionedRuns {
                guard case .fillPath(let ink, _) = commands[index], let font = blob.runs.first?.font,
                      font.scope == scope else { return nil }
                fonts.owners[font] = blob.fonts
                alternate[index] = .text(blob, ink)
            }
            // A capture owns its image IDs, whereas atlas runs share the
            // font scope. Rebind the image IDs without copying pixel storage.
            var rebound = [ImageResource]()
            var ids = [ImageID: ImageID]()
            for source in Array(images.values) + strikes {
                guard let id = try? ImageID(scope: scope, key: "\(source.id.scope)-\(source.id.key)", revision: source.id.revision),
                      let image = try? ImageResource(id: id, width: source.width, height: source.height,
                          rowBytes: source.rowBytes, format: source.format, space: source.space,
                          orientation: source.orientation, bytes: source.bytes) else { return nil }
                ids[source.id] = id
                rebound.append(image)
            }
            if !ids.isEmpty {
                for i in alternate.indices {
                    guard case .image(let old, let rect) = alternate[i] else { continue }
                    guard let id = ids[old] else { return nil }
                    alternate[i] = .image(id, rect)
                }
            }
            guard let resources = try? ResourceTable(scope: scope, images: rebound, fonts: fonts, maxImageBytes: Self.maxImageBytes)
            else { return nil }
            return HBAtlas(commands: alternate, resources: resources)
        }

        var hits: [Hit] = []

        init(scope: SIMD2<UInt64>? = nil) {
            self.scope = scope ?? withUnsafeBytes(of: UUID().uuid) { $0.loadUnaligned(as: SIMD2<UInt64>.self) }
        }

        mutating func clip(_ path: CGPath) throws {
            commands.append(.clip(try GraphicsCG.path(path)))
        }

        mutating func fill(_ color: CGColor, in rect: CGRect) throws {
            guard !rect.isEmpty else { return }
            commands.append(.fill(try Self.ink(color), rect.pageRect))
        }

        static func ink(_ color: CGColor) throws -> SRGBA {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let components = color.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  components.count == 4, components.allSatisfy(\.isFinite) else { throw ArtworkError.unsupported }
            // The snapshot targets bounded sRGB on both backends.
            let rgba = components.map { min(1, max(0, $0)) }
            return try SRGBA(rgba[0], rgba[1], rgba[2], rgba[3])
        }

        mutating func strike(_ glyph: GlyphImage, in rect: CGRect) throws {
            guard glyph.format == .premultipliedSRGBA8, glyph.bytes.count <= remainingImageBytes else {
                throw ArtworkError.capacity
            }
            let id = try ImageID(scope: scope, key: "strike-\(strikes.count)", revision: 0)
            strikes.append(try ImageResource(id: id, width: glyph.width, height: glyph.height, rowBytes: glyph.width * 4,
                                             format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: glyph.bytes))
            remainingImageBytes -= glyph.bytes.count
            commands.append(.image(id, rect.pageRect))
        }

        mutating func image(_ source: CGImage, request: EBookDecodedImages.Request) throws -> ImageID {
            if let existing = images[request] { return existing.id }
            try Task.checkCancellation()
            guard source.width > 0, source.height > 0,
                  source.width <= remainingImageBytes / 4 / source.height,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8,
                                         bytesPerRow: source.width * 4, space: space, bitmapInfo: Self.rgbaBitmapInfo),
                  let data = bitmap.data else { throw ArtworkError.capacity }
            let byteCount = source.width * source.height * 4
            bitmap.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
            try Task.checkCancellation()
            let id = try ImageID(scope: scope, key: String(images.count), revision: 0)
            images[request] = try ImageResource(id: id, width: source.width, height: source.height,
                                                rowBytes: source.width * 4, format: .premultipliedRGBA8,
                                                space: .sRGB, orientation: .up,
                                                bytes: Array(UnsafeRawBufferPointer(start: data, count: byteCount)))
            remainingImageBytes -= byteCount
            return id
        }

        func finish(bounds: CGRect, paper: CGRect, fonts: (any FontResources)? = nil, body: Body? = nil) throws -> EBookPageArtwork {
            let resources = try ResourceTable(scope: scope, images: Array(images.values) + strikes, fonts: fonts,
                                              maxImageBytes: Self.maxImageBytes)
            return EBookPageArtwork(bounds: bounds.pageRect, paper: paper.pageRect, hbAtlas: fonts == nil ? makeAtlas() : nil,
                                    body: body, commands: commands, resources: resources, hits: hits)
        }

        private static let rgbaBitmapInfo =
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    }

    package enum ArtworkError: Error { case unsupported, capacity }
}
