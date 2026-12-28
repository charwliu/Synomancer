import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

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

        func graphicsImage() throws -> CGImage {
            guard let data, !data.isEmpty, data.count <= Self.maximumBytes,
                  let image = ReaderPDFPageContent.decodeImage(data, maximumSide: 4096)
            else { throw ReaderFailure.storage(String(appLocalized: "Could not open this image.")) }
            return image
        }
    }

    static func pasteImage(_ data: Data, on pageID: String, in visible: CGRect,
                           pageRotation: Int, copiedSize: CGSize? = nil) throws -> Image {
        guard visible.width >= 1, visible.height >= 1,
              [visible.minX, visible.minY, visible.width, visible.height].allSatisfy(\.isFinite),
              let pixels = decodeImage(data, maximumSide: data.count <= Image.maximumBytes ? 4096 : 2048)
        else { throw ReaderFailure.storage(String(appLocalized: "Could not open this image.")) }
        let encoded = data.count <= Image.maximumBytes ? data : try pngData(for: pixels)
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
        guard let data = image.data, let pixels = decodeImage(data, maximumSide: 640) else {
            throw ReaderFailure.storage(String(appLocalized: "Could not create an image stamp."))
        }
        let turns = pageRotation % 360
        let transform = CGAffineTransform(scaleX: CGFloat(pixels.width), y: CGFloat(pixels.height))
            .concatenating(.init(rotationAngle: CGFloat(turns) * .pi / 180))
        let placement = PlacedImage(id: .init(name: "", occurrence: 0), transform: transform)
        let oriented = turns == 0 ? pixels : placement.preview(using: pixels, pageRotation: 0)
        guard let oriented, let appearance = ReaderPDFSignatureAppearance.importingImage(try pngData(for: oriented))
        else { throw ReaderFailure.storage(String(appLocalized: "Could not create an image stamp.")) }
        let label = String(appLocalized: "Image Stamp")
        let stamp = ReaderPDFStamp(text: label, standard: nil, color: ReaderPDFStamp.Standard.draft.color, image: appearance)
        return .init(bookID: bookID, pageIndex: pageIndex, pageID: image.region.pageID, bounds: image.region.bounds,
                     kind: .stamp, contents: label, stamp: stamp)
    }

    private static func decodeImage(_ data: Data, maximumSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSide,
        ] as CFDictionary)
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

        func preview(using pixels: CGImage, pageRotation: Int) -> CGImage? {
            let displayed = transform.concatenating(.init(rotationAngle: -CGFloat(pageRotation) * .pi / 180))
            let frame = Self.unitSquare.applying(displayed)
            let size = CGFloat(max(pixels.width, pixels.height))
            let scale = size / max(frame.width, frame.height)
            let width = max(1, Int(ceil(frame.width * scale)))
            let height = max(1, Int(ceil(frame.height * scale)))
            guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            bitmap.scaleBy(x: scale, y: scale)
            bitmap.translateBy(x: -frame.minX, y: -frame.minY)
            bitmap.concatenate(displayed)
            bitmap.draw(pixels, in: Self.unitSquare)
            return bitmap.makeImage()
        }

        func transformed(to region: CGRect, quarterTurns: Int, aspectRatio: CGFloat?) -> CGAffineTransform {
            var matrix = transform.concatenating(.init(translationX: -bounds.midX, y: -bounds.midY))
            if let aspectRatio {
                let x = hypot(matrix.a, matrix.b)
                let y = hypot(matrix.c, matrix.d)
                matrix = CGAffineTransform(scaleX: aspectRatio / x, y: 1 / y)
                    .concatenating(matrix)
                let center = Self.unitSquare.applying(matrix)
                matrix = matrix.concatenating(.init(translationX: -center.midX, y: -center.midY))
            }
            matrix = matrix.concatenating(.init(rotationAngle: CGFloat(quarterTurns % 4) * .pi / 2))
            let rotated = Self.unitSquare.applying(matrix)
            let sx = region.width / rotated.width
            let sy = region.height / rotated.height
            let scale = aspectRatio == nil ? CGAffineTransform(scaleX: sx, y: sy)
                : CGAffineTransform(scaleX: min(sx, sy), y: min(sx, sy))
            return matrix.concatenating(scale).concatenating(.init(translationX: region.midX, y: region.midY))
        }
    }

    static func pngData(for image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw ReaderFailure.unsupportedPDFEdit }
        return data as Data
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
