import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum ReaderPDFPageContent {
    struct Region: Codable, Sendable, Hashable {
        let pageID: String
        let bounds: CGRect

        func clipped(to page: PDFPage) throws -> CGRect {
            try clipped(to: page.bounds(for: .cropBox))
        }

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

    // Resolve the displayed destination from the current PDF, including
    // native GoTo actions and links stored directly on the annotation.
    enum LinkTarget: Equatable {
        case page(Int)
        case web(URL)
        case unknown

        init(_ annotation: PDFAnnotation, in document: PDFDocument) {
            let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
            if let page = destination?.page, page.document === document {
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index) {
                    self = .page(index + 1)
                    return
                }
            }
            if let url = (annotation.action as? PDFActionURL)?.url ?? annotation.url {
                self = .web(url)
            } else {
                self = .unknown
            }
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

    static func addLink(_ edit: Link, to document: PDFDocument, pageIDs: [String]) throws {
        guard document.allowsDocumentChanges, edit.regions.count <= 512 else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let previous: (PDFPage, PDFAnnotation)?
        if let target = edit.replacing {
            guard let index = pageIDs.firstIndex(of: target.pageID), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == target.bounds }
            guard matches.indices.contains(target.occurrence) else { throw ReaderFailure.unsupportedPDFEdit }
            previous = (page, matches[target.occurrence])
        } else {
            previous = nil
        }
        guard let target = edit.destination else {
            guard let (page, annotation) = previous, edit.regions.isEmpty, edit.preservesDestination != true else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            page.removeAnnotation(annotation)
            return
        }
        guard !edit.regions.isEmpty,
              edit.replacing.map({ edit.regions.count == 1 && edit.regions.first?.pageID == $0.pageID }) ?? true else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        if edit.preservesDestination == true {
            guard let (page, annotation) = previous, let region = edit.regions.first else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            annotation.bounds = try region.clipped(to: page)
            return
        }
        let action: PDFActionURL?
        let destination: PDFDestination?
        switch target {
        case .web(let url):
            guard url.absoluteString.utf8.count <= 4096, ExternalLink.isWebURL(url) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            action = PDFActionURL(url: url)
            destination = nil
        case .page(let id):
            guard let index = pageIDs.firstIndex(of: id), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let box = page.bounds(for: .cropBox)
            let starts: [CGPoint] = [
                CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY),
            ]
            let quarterTurns = ((page.rotation / 90) % 4 + 4) % 4
            action = nil
            destination = PDFDestination(page: page, at: starts[quarterTurns])
        }
        let links = try edit.regions.map { region in
            guard let index = pageIDs.firstIndex(of: region.pageID), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let annotation = PDFAnnotation(bounds: try region.clipped(to: page), forType: .link, withProperties: nil)
            let border = PDFBorder()
            border.lineWidth = 0
            annotation.border = border
            if let action { annotation.action = action }
            if let destination { annotation.destination = destination }
            return (page, annotation)
        }
        if let (page, annotation) = previous { page.removeAnnotation(annotation) }
        for (page, annotation) in links { page.addAnnotation(annotation) }
    }

    @concurrent
    static func redactedCopy(of source: Data, pages: [String], regions: [Region], style: Redaction,
                             searchable: Bool = false) async throws -> Data {
        guard let document = PDFDocument(data: source), let raw = document.documentRef,
              !ReaderPDFEditing.isProtected(document), document.allowsDocumentChanges,
              document.pageCount == pages.count, !regions.isEmpty, regions.count <= 10_000
        else { throw ReaderFailure.unsupportedPDFEdit }
        let grouped = Dictionary(grouping: regions, by: \.pageID)
        guard Set(grouped.keys).isSubset(of: Set(pages)) else { throw ReaderFailure.unsupportedPDFEdit }

        // Create fresh pages from rendered pixels. No source objects or annotations enter this copy.
        let outputData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outputData as CFMutableData),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw ReaderFailure.unsupportedPDFEdit }
        var masks: [Int: [CGRect]] = [:]
        for (index, id) in pages.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = document.page(at: index), let source = raw.page(at: index + 1) else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                let box = page.bounds(for: .cropBox)
                let rotated = !page.rotation.isMultiple(of: 180)
                var paper = CGRect(origin: .zero, size: rotated ? CGSize(width: box.height, height: box.width) : box.size)
                guard paper.width.isFinite, paper.height.isFinite, !paper.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
                let scale = min(300 / 72, 4096 / max(paper.width, paper.height))
                let width = max(1, Int(ceil(paper.width * scale)))
                let height = max(1, Int(ceil(paper.height * scale)))
                guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw ReaderFailure.unsupportedPDFEdit }
                bitmap.scaleBy(x: CGFloat(width) / paper.width, y: CGFloat(height) / paper.height)
                bitmap.setFillColor(gray: 1, alpha: 1)
                bitmap.fill(paper)
                bitmap.saveGState()
                let transform = source.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true)
                bitmap.concatenate(transform)
                bitmap.clip(to: box)
                bitmap.drawPDFPage(source)
                bitmap.restoreGState()
                for annotation in page.annotations where annotation.shouldDisplay {
                    bitmap.saveGState()
                    annotation.draw(with: .cropBox, in: bitmap)
                    bitmap.restoreGState()
                }
                bitmap.setShouldAntialias(false)
                bitmap.setBlendMode(.copy)
                bitmap.setFillColor(gray: style == .blackout ? 0 : 1, alpha: 1)
                let margin = max(paper.width / CGFloat(width), paper.height / CGFloat(height))
                for region in grouped[id] ?? [] {
                    let rect = try region.clipped(to: page).applying(transform)
                    let mask = rect.insetBy(dx: -margin, dy: -margin)
                    bitmap.fill(mask)
                    if searchable { masks[index, default: []].append(mask) }
                }
                guard let image = bitmap.makeImage() else { throw ReaderFailure.unsupportedPDFEdit }
                let mediaBox = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
                output.draw(image, in: paper)
                output.endPDFPage()
            }
            guard outputData.length < 512 * 1024 * 1024 else { throw ReaderFailure.unsupportedPDFEdit }
        }
        output.closePDF()
        let bytes = outputData as Data
        guard let reopened = PDFDocument(data: bytes), reopened.pageCount == pages.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        guard searchable else { return bytes }
        return try reRecognizeRedactedPages(bytes, pages: pages, masks: masks)
    }

    private static func reRecognizeRedactedPages(_ pixels: Data, pages: [String], masks: [Int: [CGRect]]) throws -> Data {
        // The recognizer receives only the new, already masked raster pages.
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Redacted.pdf")
        try pixels.write(to: file, options: .atomic)
        let profile = ReaderPDFRecognition.profile(for: [])
        var recognized: [Int: [ReaderPDFRecognizedLine]] = [:]
        for (index, id) in pages.enumerated() {
            try Task.checkCancellation()
            let target = ReaderPDFRecognitionTarget(pageID: id, index: index, region: nil)
            let regions = masks[index, default: []]
            let lines = try ReaderPDFRecognition.recognize(source: file, target: target, profile: profile)
                .filter { line in !regions.contains { $0.intersects(line.bounds) } }
            if !lines.isEmpty { recognized[index] = lines }
        }
        guard !recognized.isEmpty else { return pixels }
        let bytes = try ReaderPDFTextLayer.write(into: pixels, lines: recognized)
        guard PDFDocument(data: bytes)?.pageCount == pages.count else { throw ReaderFailure.unsupportedPDFEdit }
        return bytes
    }
}
