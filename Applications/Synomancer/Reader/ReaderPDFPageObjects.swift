@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) @_spi(Rendering) import GraphicsCore
import MVG
@_spi(PDFRendering) import PDFRenderer
import CoreGraphics
import Foundation
import ImageIO
#if os(macOS)
import AppKit
#endif

enum ReaderPDFPageContent {
    struct Region: Codable, Sendable, Hashable {
        let pageID: String
        let bounds: CGRect

        func clipped(to crop: CGRect) throws -> CGRect {
            guard [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({ $0.isFinite && abs($0) <= 1e7 }),
                  !bounds.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            let region = bounds.intersection(crop)
            guard region.width >= 1, region.height >= 1 else { throw ReaderFailure.unsupportedPDFEdit }
            return region
        }
    }

    struct Image: Codable, Sendable {
        static let maximumBytes = 24 * 1024 * 1024
        let region: Region
        let data: Data?
        var target: ImageID? = nil
        var name: String? = nil
        var quarterTurns: Int? = nil
        var preserveAspectRatio: Bool? = nil
        var removesTarget: Bool? = nil

        func rasterPixels() throws -> RasterPixels {
            guard let data, !data.isEmpty, data.count <= Self.maximumBytes,
                  let image = try ReaderPDFPageContent.decodePixels(data, maximumSide: 4096)
            else { throw ReaderFailure.storage(String(appLocalized: "Could not open this image.")) }
            return image
        }
    }

    static func pasteImage(_ data: Data, on pageID: String, in visible: CGRect,
                           pageRotation: Int, copiedSize: CGSize? = nil) throws -> Image {
        guard visible.width >= 1, visible.height >= 1,
              [visible.minX, visible.minY, visible.width, visible.height].allSatisfy(\.isFinite),
              let pixels = try decodePixels(data, maximumSide: data.count <= Image.maximumBytes ? 4096 : 2048)
        else { throw ReaderFailure.storage(String(appLocalized: "Could not open this image.")) }
        let encoded = data.count <= Image.maximumBytes ? data : try pixels.pngData()
        let sideways = !pageRotation.isMultiple(of: 180)
        let intrinsic = CGSize(width: sideways ? pixels.height : pixels.width, height: sideways ? pixels.width : pixels.height)
        let room = visible.insetBy(dx: min(12, visible.width * 0.05, (visible.width - 1) / 2),
                                   dy: min(12, visible.height * 0.05, (visible.height - 1) / 2))
        let defaultScale = min(room.width * 0.5 / intrinsic.width, room.height * 0.5 / intrinsic.height, 1)
        let desired: CGSize
        if let copiedSize, copiedSize.width.isFinite, copiedSize.height.isFinite,
           copiedSize.width > 0, copiedSize.height > 0 {
            desired = sideways ? CGSize(width: copiedSize.height, height: copiedSize.width) : copiedSize
        } else {
            desired = CGSize(width: intrinsic.width * defaultScale, height: intrinsic.height * defaultScale)
        }
        let fit = min(1, room.width / desired.width, room.height / desired.height)
        let width = max(1, desired.width * fit)
        let height = max(1, desired.height * fit)
        let bounds = CGRect(x: room.midX - width / 2, y: room.midY - height / 2, width: width, height: height)
        return Image(region: .init(pageID: pageID, bounds: bounds), data: encoded, name: ImageID.makeName())
    }

    static func imageStamp(from image: Image, bookID: String, pageIndex: Int, pageRotation: Int) throws -> ReaderPDFMark {
        guard let data = image.data else {
            throw ReaderFailure.storage(String(appLocalized: "Could not create an image stamp."))
        }
        guard let pixels = try decodePixels(data, maximumSide: 640),
              let appearance = try ReaderPDFSignatureAppearance.importingPixels(
            pixels.rotated(quarterTurns: -pageRotation / 90))
        else { throw ReaderFailure.storage(String(appLocalized: "Could not create an image stamp.")) }
        let label = String(appLocalized: "Image Stamp")
        let stamp = ReaderPDFStamp(text: label, standard: nil, color: ReaderPDFStamp.Standard.draft.color, image: appearance)
        return .init(bookID: bookID, pageIndex: pageIndex, pageID: image.region.pageID, bounds: image.region.bounds,
                     kind: .stamp, contents: label, stamp: stamp)
    }

    private static func decodePixels(_ data: Data, maximumSide: Int) throws -> RasterPixels? {
        if let pixels = ImageDecoder.decode(data, maxSize: maximumSide)?.pixels { return pixels }
        try Task.checkCancellation()
        // Preserve images imported through the system pasteboard, including HEIC.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maximumSide,
              ] as CFDictionary) else { return nil }
        return try PDFPlatformImage.pixels(image)
    }

    struct ImageID: Codable, Sendable, Equatable {
        let name: String
        let occurrence: Int

        static func makeName() -> String {
            "SynomancerImage" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
    }

    struct PlacedImage {
        let id: ImageID
        let transform: CGAffineTransform

        static let unitSquare = CGRect(x: 0, y: 0, width: 1, height: 1)
        var bounds: CGRect { Self.unitSquare.applying(transform) }

        func contains(_ point: CGPoint) -> Bool {
            Self.unitSquare.contains(point.applying(transform.inverted()))
        }

        private static let nativeUnit = Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 1, height: 1))

        private static func rotation(_ quarterTurns: Int) -> Affine2D {
            let (a, b): (Double, Double) = switch (quarterTurns % 4 + 4) % 4 {
            case 1: (0, 1)
            case 2: (-1, 0)
            case 3: (0, -1)
            default: (1, 0)
            }
            return Affine2D(a: a, b: b, c: -b, d: a, tx: 0, ty: 0)
        }

        private static func extent(_ matrix: Affine2D) throws -> Rect2D {
            try Geometry64.checked(Rect2D(
                origin: .init(x: matrix.tx + min(0, matrix.a) + min(0, matrix.c),
                              y: matrix.ty + min(0, matrix.b) + min(0, matrix.d)),
                size: .init(width: abs(matrix.a) + abs(matrix.c), height: abs(matrix.b) + abs(matrix.d))))
        }

        func preview(using pixels: RasterPixels, pageRotation: Int) throws -> RasterPixels {
            // PDF image coordinates are y-up, while MVG samples rows from the top.
            let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)
            let displayed = try Geometry64.compose(Self.rotation(-pageRotation / 90), PDFGeometry.transform(transform))
            let frame = try Self.extent(displayed)
            guard frame.size.width > 0, frame.size.height > 0, pixels.space == .sRGB, !pixels.isMask
            else { throw ReaderFailure.unsupportedPDFEdit }
            let side = max(pixels.width, pixels.height)
            let scale = Double(side) / max(frame.size.width, frame.size.height)
            guard scale.isFinite, side <= 8192 else { throw ReaderFailure.unsupportedPDFEdit }
            func pixelCount(_ extent: Double) -> Int {
                let length = extent * scale
                let nearest = length.rounded()
                // PDF serialization can leave an integral edge a fraction above its pixel.
                let edge = abs(length - nearest) < 1e-6 ? nearest : ceil(length)
                return max(1, Int(min(Double(side), edge)))
            }
            let width = pixelCount(frame.size.width), height = pixelCount(frame.size.height)
            let projection = Affine2D(a: scale, b: 0, c: 0, d: -scale, tx: -frame.origin.x * scale,
                                      ty: (frame.origin.y + frame.size.height) * scale)
            let scope = SIMD2<UInt64>(0, 0)
            let id = try GraphicsCore.ImageID(scope: scope, key: UUID().uuidString, revision: 0)
            let bytes = Array(pixels.bytes.prefix(pixels.bytesPerRow * pixels.height))
            let image = try ImageResource(id: id, width: pixels.width, height: pixels.height, rowBytes: pixels.bytesPerRow,
                                           format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: bytes)
            let resources = try ResourceTable(scope: scope, images: [image], fonts: nil, maxImageBytes: bytes.count)
            let recorder = try MVGRecorder(bounds: frame, resources: resources)
            try recorder.concat(Geometry64.compose(displayed, flip))
            try recorder.draw(image: id, in: Self.nativeUnit)
            let list = try recorder.finish()
            let rowsPerTile = (16 << 20) / width
            if height <= rowsPerTile {
                return try PDFMetalDocument.rasterArtwork(list, pageToPixels: projection, width: width, height: height)
            }

            // Large clipboard images can have a wider placed aspect than their source.
            var data = Data(capacity: width * height * 4)
            for y in stride(from: 0, to: height, by: rowsPerTile) {
                let tile = Affine2D(a: projection.a, b: 0, c: 0, d: projection.d,
                                    tx: projection.tx, ty: projection.ty - Double(y))
                data.append(try PDFMetalDocument.rasterArtwork(list, pageToPixels: tile, width: width,
                                                               height: min(rowsPerTile, height - y)).bytes)
            }
            guard let result = RasterPixels(width: width, height: height, bytesPerRow: width * 4, bytes: data)
            else { throw ReaderFailure.unsupportedPDFEdit }
            return result
        }

        func transformed(to region: Rect2D, quarterTurns: Int, aspectRatio: Double?) throws -> Affine2D {
            func centered(_ matrix: Affine2D) throws -> Affine2D {
                let frame = try Self.extent(matrix)
                return Affine2D(a: matrix.a, b: matrix.b, c: matrix.c, d: matrix.d,
                                tx: matrix.tx - frame.origin.x - frame.size.width / 2,
                                ty: matrix.ty - frame.origin.y - frame.size.height / 2)
            }
            var matrix = try centered(PDFGeometry.transform(transform))
            if let aspectRatio {
                let x = hypot(matrix.a, matrix.b), y = hypot(matrix.c, matrix.d)
                let axes = Affine2D(a: aspectRatio / x, b: 0, c: 0, d: 1 / y, tx: 0, ty: 0)
                matrix = try centered(Geometry64.compose(matrix, axes))
            }
            matrix = try Geometry64.compose(Self.rotation(quarterTurns), matrix)
            let rotated = try Self.extent(matrix)
            let sx = region.size.width / rotated.size.width
            let sy = region.size.height / rotated.size.height
            return try Geometry64.compose(Affine2D(a: aspectRatio == nil ? sx : min(sx, sy),
                b: 0, c: 0, d: aspectRatio == nil ? sy : min(sx, sy),
                tx: region.origin.x + region.size.width / 2, ty: region.origin.y + region.size.height / 2), matrix)
        }
    }

    struct Link: Codable, Sendable {
        enum Destination: Codable, Equatable, Sendable {
            case page(String)
            case web(URL)
        }

        let regions: [Region]
        let destination: Destination?
        var replacing: ExistingLink? = nil
        var preservesDestination: Bool? = nil

        static func moving(_ target: ExistingLink, to bounds: CGRect) -> Self {
            .init(regions: [.init(pageID: target.pageID, bounds: bounds)], destination: nil,
                  replacing: target, preservesDestination: true)
        }

        static func removing(_ target: ExistingLink) -> Self {
            .init(regions: [], destination: nil, replacing: target)
        }
    }

    struct ExistingLink: Codable, Equatable, Sendable {
        let pageID: String
        let bounds: CGRect
        let occurrence: Int
    }

    enum Redaction: String, CaseIterable, Identifiable, Sendable {
        case erase, blackout
        var id: Self { self }
        var title: LocalizedStringResource { self == .erase ? "Erase" : "Blackout" }
    }

    struct Object: Codable, Equatable, Sendable {
        let bounds: CGRect
        let text: String?
        let image: ImageID?

        var isForm: Bool { image?.name.hasPrefix("/form/") == true }
        var isChild: Bool { image?.name.hasPrefix("/child/") == true }
        var label: String {
            if let text { return text }
            if isForm { return "Form 组合对象" }
            if isChild { return "Form 内图片 · 单独移动" }
            return image?.name == "/inline" ? "内联图片" : "图片"
        }
    }

    struct Translation: Codable, Sendable {
        let pageID: String
        let items: [Object]
        let dx: CGFloat
        let dy: CGFloat
    }
}

#if os(macOS)
extension ReaderPDFPageContent {
    static let pasteboardImageSizeType = NSPasteboard.PasteboardType("com.synomancer.notebook.pdf-image-size")

    @MainActor
    static func writeImage(_ pixels: RasterPixels, size: CGSize, to pasteboard: NSPasteboard) throws {
        let item = NSPasteboardItem()
        guard item.setData(try pixels.pngData(), forType: .png),
              item.setData(try JSONEncoder().encode(size), forType: pasteboardImageSizeType) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw ReaderFailure.unsupportedPDFEdit }
    }
}
#endif
