import CoreGraphics
@_spi(PDFRendering) import GraphicsCore
#if os(macOS)
import AppKit
#endif
import Foundation
@_spi(PDFRendering) import PDFCore

extension PDFLibraryMarksCheck {
    // The command test moved a newly inserted blank page to physical page 2.
    // Work on a separate copy so we also verify the original navigation fixture.
    @MainActor static func checkContent(file: URL, pageID: String, output: URL) throws {
        typealias Content = ReaderPDFPageContent
        let target = output.appendingPathComponent("content-" + file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: target)
        func inspect() throws -> (text: String, items: [Content.Object]) {
            let bytes = try Data(contentsOf: target)
            guard let document = PDFDocument(data: bytes), document.pageCount == 3,
                  let page = document.page(at: 1), let ref = page.pageRef else { throw PDFUnsupported("content reopen") }
            defer { withExtendedLifetime(document) {} }
            return (try page.readingPage().text, try Content.objects(on: ref))
        }
        let frame = CGRect(x: 55, y: 115, width: 200, height: 36)
        func edit(_ original: ReaderPDFBodyText.Line?, _ text: String) throws {
            try ReaderPDFBodyText.write(.init(pageID: pageID, original: original, text: text, frame: frame,
                                              style: .init(size: 14), alignment: .left), on: 1, into: target)
        }
        try edit(nil, "Draft")
        guard let row = try inspect().items.first(where: { $0.text == "Draft" }) else {
            throw PDFUnsupported("inserted text")
        }
        let line = ReaderPDFBodyText.Line(point: .init(x: row.bounds.midX, y: row.bounds.midY), string: "Draft")
        try edit(line, "校订版")
        let revised = try Data(contentsOf: target)
        do {
            try edit(line, "Stale")
            throw PDFUnsupported("stale text accepted")
        } catch ReaderFailure.unsupportedPDFBodyText {}
        guard try Data(contentsOf: target) == revised else { throw PDFUnsupported("stale edit modified file") }

        var imageCanvas = try RasterCanvas(width: 32, height: 24)
        let red = try RasterCanvas(width: 16, height: 12, background: SIMD4(128, 0, 0, 128))
        let blue = try RasterCanvas(width: 16, height: 12, background: SIMD4(0, 0, 255, 255))
        try imageCanvas.draw(red.pixels(), x: 0, y: 0)
        try imageCanvas.draw(blue.pixels(), x: 16, y: 12)
        let pixels = try imageCanvas.pixels()
        let region = Content.Region(pageID: pageID, bounds: .init(x: 55, y: 70, width: 32, height: 24))
        try Content.writeImage(.init(region: region, data: pixels.pngData()), on: 1, into: target)
        let before = try inspect()
        guard before.text.contains("校订版"), !before.text.contains("Draft"),
              let text = before.items.first(where: { $0.text == "校订版" }),
              let image = before.items.first(where: { $0.image != nil }), let id = image.image
        else { throw PDFUnsupported("text and image") }
        let move = Content.Translation(pageID: pageID, items: [text, image], dx: 10, dy: 5)
        try Content.translate(move, on: 1, into: target)
        let after = try inspect()
        guard after.text == before.text, after.items.count == 2 else { throw PDFUnsupported("moved contents") }
        for original in move.items {
            guard after.items.contains(where: {
                $0.text == original.text && $0.image == original.image &&
                abs($0.bounds.minX - original.bounds.minX - move.dx) < 0.1 &&
                abs($0.bounds.minY - original.bounds.minY - move.dy) < 0.1
            }) else { throw PDFUnsupported("moved position") }
        }
        let moved = try Data(contentsOf: target)
        do {
            try Content.translate(move, on: 1, into: target)
            throw PDFUnsupported("stale movement accepted")
        } catch ReaderFailure.unsupportedPDFEdit {}
        guard try Data(contentsOf: target) == moved, let document = PDFDocument(data: moved),
              let page = document.page(at: 1)?.pageRef else { throw PDFUnsupported("stale movement") }
        defer { withExtendedLifetime(document) {} }
        let decoded = try Content.imagePixels(for: id, on: page)
        guard decoded.width == 32, decoded.height == 24 else { throw PDFUnsupported("image resolution") }
        let rotated = Content.Region(pageID: pageID, bounds: .init(x: 80, y: 80, width: 24, height: 32))
        try Content.writeImage(.init(region: rotated, data: nil, target: id, quarterTurns: 1), on: 1, into: target)
        let reopened = try PDFDocumentRef(data: Data(contentsOf: target))
        guard let rotatedPage = reopened.page(at: 2), let placed = Content.placedImages(on: rotatedPage).first,
              placed.id == id,
              abs(placed.bounds.minX - rotated.bounds.minX) < 1e-6,
              abs(placed.bounds.minY - rotated.bounds.minY) < 1e-6,
              abs(placed.bounds.width - rotated.bounds.width) < 1e-6,
              abs(placed.bounds.height - rotated.bounds.height) < 1e-6 else {
            throw PDFUnsupported("rotated placement")
        }
        let raw = try Content.imagePixels(for: id, on: rotatedPage)
        let displayed = try placed.preview(using: raw, pageRotation: 0)
        let upright = try placed.preview(using: raw, pageRotation: 90)
        func sample(_ pixels: RasterPixels, _ x: Int, _ y: Int) -> [UInt8] {
            let offset = pixels.bytesPerRow * y + 4 * x
            return Array(pixels.bytes[offset..<offset + 4])
        }
        guard raw.bytes == decoded.bytes, displayed.width == 24, displayed.height == 32,
              sample(displayed, 6, 24) == [128, 0, 0, 128],
              sample(displayed, 18, 8) == [0, 0, 255, 255],
              sample(displayed, 6, 8) == [0, 0, 0, 0],
              upright.width == 32, upright.height == 24,
              sample(upright, 8, 6) == [128, 0, 0, 128],
              sample(upright, 24, 18) == [0, 0, 255, 255] else {
            throw PDFUnsupported("Metal image rotation, page rotation and transparency")
        }
        let mirrored = Content.PlacedImage(id: id, transform: CGAffineTransform(a: -32, b: 0, c: 8, d: 24, tx: 32, ty: 0))
        let skewed = try mirrored.preview(using: raw, pageRotation: 0)
        guard skewed.width == 32, skewed.height == 20, sample(skewed, 24, 5) == [128, 0, 0, 128],
              sample(skewed, 8, 15) == [0, 0, 255, 255], sample(skewed, 0, 0) == [0, 0, 0, 0] else {
            throw PDFUnsupported("mirrored and skewed preview")
        }
        #if os(macOS)
        try checkImagePasteboard(displayed)
        #endif
        try Content.writeImage(.init(region: region, data: nil, target: id, removesTarget: true), on: 1, into: target)
        let final = try inspect()
        guard final.text == before.text, final.items.count == 1, final.items.first?.image == nil
        else { throw PDFUnsupported("image removal") }
        print("Verified body replacement, image rotation, Metal preview, clipboard PNG, group movement and stale edits", file.lastPathComponent)
    }

    #if os(macOS)
    @MainActor private static func checkImagePasteboard(_ pixels: RasterPixels) throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let size = CGSize(width: 24.5, height: 32.5)
        try ReaderPDFPageContent.writeImage(pixels, size: size, to: pasteboard)
        guard let item = pasteboard.pasteboardItems?.first, let png = item.data(forType: .png),
              let metadata = item.data(forType: ReaderPDFPageContent.pasteboardImageSizeType),
              let copied = ImageDecoder.decode(png, mimeType: "image/png", maxSize: 32)?.pixels,
              try JSONDecoder().decode(CGSize.self, from: metadata) == size,
              copied.width == pixels.width, copied.height == pixels.height, copied.bytes == pixels.bytes else {
            throw PDFUnsupported("native PNG and PDF point size on pasteboard")
        }
    }
    #endif

}
