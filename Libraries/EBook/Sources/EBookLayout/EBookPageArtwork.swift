import CoreGraphics
import EBookStyles
import Foundation
import GraphicsCore
import GraphicsCoreCG
import SVG

package struct EBookPageArtwork: Sendable {
    package enum Command: Sendable {
        case save, restore
        case beginGroup(CGRect, CGFloat, CGBlendMode)
        case endGroup
        case clip([PathElement2D])
        case transform(CGAffineTransform)
        case fill(SRGBA, CGRect)
        case fillPath(SRGBA, [PathElement2D])
        case text(TextBlob, SRGBA)
        case svg(SVGScene)
        case image(ImageID, CGRect)
    }

    struct Hit: Sendable {
        let link: EBookChapter.Link?
        let contains: @Sendable (CGPoint) -> Bool
    }

    package let bounds: CGRect
    package let paper: CGRect
    // Only the balanced body between underlays and the search overlay is reusable.
    package struct Body: Sendable {
        package let page: Int
        package let tableOnly: Bool
        package let offset: CGFloat?
        package let range: Range<Int>
        // Page-space runs inside each column clip, before any external inline
        // objects. Order includes empty columns so overlay changes never rekey them.
        package let columnInk: [Range<Int>]
    }
    package let body: Body?
    package let commands: [Command]
    package let resources: ResourceTable
    let hits: [Hit]

    package func link(at point: CGPoint) -> EBookChapter.Link? {
        guard bounds.contains(point) else { return nil }
        return hits.last { $0.contains(point) }?.link
    }

    struct Builder {
        private static let maxImageBytes = 32 << 20
        private let scope: SIMD2<UInt64>
        private var images: [EBookDecodedImages.Request: ImageResource] = [:]
        private var remainingImageBytes = Self.maxImageBytes
        var commands: [Command] = []
        var hits: [Hit] = []

        init(scope: SIMD2<UInt64>? = nil) {
            self.scope = scope ?? withUnsafeBytes(of: UUID().uuid) { $0.loadUnaligned(as: SIMD2<UInt64>.self) }
        }

        mutating func clip(_ path: CGPath) throws {
            commands.append(.clip(try GraphicsCG.path(path)))
        }

        mutating func fill(_ color: CGColor, in rect: CGRect) throws {
            guard !rect.isEmpty else { return }
            commands.append(.fill(try Self.ink(color), rect))
        }

        static func ink(_ color: CGColor) throws -> SRGBA {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let components = color.converted(to: space, intent: .defaultIntent, options: nil)?.components,
                  components.count == 4, components.allSatisfy(\.isFinite) else { throw ArtworkError.unsupported }
            // The snapshot targets bounded sRGB on both backends.
            let rgba = components.map { min(1, max(0, $0)) }
            return try SRGBA(rgba[0], rgba[1], rgba[2], rgba[3])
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
            let resources = try ResourceTable(scope: scope, images: Array(images.values), fonts: fonts,
                                              maxImageBytes: Self.maxImageBytes)
            return EBookPageArtwork(bounds: bounds, paper: paper, body: body, commands: commands, resources: resources, hits: hits)
        }

        private static let rgbaBitmapInfo =
            CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    }

    package enum ArtworkError: Error { case unsupported, capacity }
}
