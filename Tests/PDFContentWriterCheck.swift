import CoreGraphics
import Foundation
@_spi(PDFRendering) import PDFCore

extension PDFLibraryMarksCheck {
    // The command test moved a newly inserted blank page to physical page 2.
    // Work on a separate copy so we also verify the original navigation fixture.
    static func checkContent(file: URL, pageID: String, output: URL) throws {
        typealias Content = ReaderPDFPageContent
        let target = output.appendingPathComponent("content-" + file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: target)
        func inspect() throws -> (text: String, items: [Content.Object]) {
            let bytes = try Data(contentsOf: target)
            guard let document = PDFDocument(data: bytes), document.pageCount == 3,
                  let page = document.page(at: 1), let ref = page.renderingPage else { throw PDFUnsupported("content reopen") }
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

        guard let bitmap = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PDFUnsupported("bitmap") }
        bitmap.setFillColor(red: 0.1, green: 0.5, blue: 0.8, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        guard let pixels = bitmap.makeImage() else { throw PDFUnsupported("pixels") }
        let region = Content.Region(pageID: pageID, bounds: .init(x: 55, y: 70, width: 32, height: 24))
        try Content.writeImage(.init(region: region, data: try Content.pngData(for: pixels)), on: 1, into: target)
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
              let page = document.page(at: 1)?.renderingPage else { throw PDFUnsupported("stale movement") }
        defer { withExtendedLifetime(document) {} }
        let decoded = try Content.imagePixels(for: id, on: page)
        guard decoded.width == 32, decoded.height == 24 else { throw PDFUnsupported("image resolution") }
        try Content.writeImage(.init(region: region, data: nil, target: id, removesTarget: true), on: 1, into: target)
        let final = try inspect()
        guard final.text == before.text, final.items.count == 1, final.items.first?.image == nil
        else { throw PDFUnsupported("image removal") }
        print("Verified body replacement, image editing, group movement and stale edits", file.lastPathComponent)
    }
}
