import CoreGraphics
import Foundation
import CoreText
@_spi(PDFRendering) import PDFCore
import PDFRenderer
import PDFViewer

// Only the host's error type is stubbed. Compile the actual recognition
// implementation in isolation and audit the executable for PDFKit imports.
enum ReaderFailure: Error { case unsupportedPDFEdit }

@main struct PDFRecognitionCheck {
    // Create a bitmap-only scan. Core Text is used only to draw the test fixture.
    static func scanFixture(secret: Bool = false) throws -> Data {
        var box = CGRect(x: 0, y: 0, width: 640, height: 240)
        let data = NSMutableData()
        guard let bitmap = CGContext(data: nil, width: 640, height: 240, bitsPerComponent: 8, bytesPerRow: 640,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let consumer = CGDataConsumer(data: data),
              let pdf = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw PDFUnsupported("scan") }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(box)
        bitmap.setFillColor(gray: 0, alpha: 1)
        bitmap.textPosition = CGPoint(x: 40, y: 136)
        let title = NSAttributedString(string: "RAVEN", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 72, nil)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(title), bitmap)
        if secret {
            bitmap.textPosition = CGPoint(x: 40, y: 25)
            let hidden = NSAttributedString(string: "SECRET", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 60, nil)
            ])
            CTLineDraw(CTLineCreateWithAttributedString(hidden), bitmap)
        }
        guard let image = bitmap.makeImage() else { throw PDFUnsupported("scan image") }
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: box)
        pdf.endPDFPage()
        pdf.closePDF()
        return data as Data
    }

    static func scanInput(_ data: Data) async throws -> PDFOCRInput {
        let reader = try PDFReadingDocument(data: data)
        PDFMetalDocument.installPageDrawing()
        let source = try PDFDocumentRef(data: data)
        guard let page = source.page(at: 1) else { throw PDFUnsupported("scan page") }
        let geometry = try await reader.geometry(1)
        let pixels = try PDFPageRaster.snapshot(page, geometry: geometry, annotations: .omitted, width: 640, height: 240)
        return try await PDFOCRInput(page: 1, pixels: pixels, geometry: geometry, words: reader.words(1))
    }

    static func main() async throws {
        if let output = ProcessInfo.processInfo.environment["PDF_READING_OUTPUT"] {
            let marked = try scanFixture(secret: true)
            let before = try await ReaderPDFRecognition.recognizeForViewer(scanInput(marked))
            guard before.contains(where: { $0.text.contains("SECRET") }) else { throw PDFUnsupported("missing control") }
            for native in [true, false] {
                let copy = try PDFRedactedCopy(source: marked, pageCount: 1,
                    regions: [1: [CGRect(x: 20, y: 5, width: 340, height: 83)]],
                    style: .blackout, resolution: native ? .native : .dpi300)
                let bytes = try await copy.searchableData() { input in
                    let lines = try await ReaderPDFRecognition.recognizeForViewer(input)
                    guard input.words.isEmpty, !lines.contains(where: { $0.text.contains("SECRET") }) else {
                        throw PDFUnsupported("unsanitized OCR input")
                    }
                    return lines + [PDFOCRLine(text: "REJECT", start: CGPoint(x: 0, y: 91),
                                                end: CGPoint(x: 400, y: 90), height: 20)]
                }
                let path = URL(fileURLWithPath: output).appendingPathComponent("redacted-ocr-\(native ? "native" : "300dpi").pdf")
                try bytes.write(to: path, options: .atomic)
                let saved = try Data(contentsOf: path)
                let reader = try PDFReadingDocument(data: saved)
                let reopened = try await scanInput(saved)
                let clean = try await scanInput(copy.data)
                guard try await reader.find("RAVEN").count == 1, try await reader.find("SECRET").isEmpty,
                      try await reader.find("REJECT").isEmpty, reopened.words.map(\.text) == ["RAVEN"],
                      reopened.pixels.bytes == clean.pixels.bytes else { throw PDFUnsupported("redaction OCR round trip") }
                print("Verified searchable redaction, filtered overlap and identical pixels", native)
            }
            let original = try scanFixture()
            let input = try await scanInput(original)
            let lines = try await ReaderPDFRecognition.recognizeForViewer(input)
            guard input.words.isEmpty, lines.first?.text == "RAVEN" else { throw PDFUnsupported("Vision scan") }
            let editor = try PDFEditingDocument(data: original)
            try await editor.addOCR(lines, page: 1, expected: editor.revision)
            let url = URL(fileURLWithPath: output).appendingPathComponent("scan-ocr.pdf")
            try await editor.data.write(to: url, options: .atomic)
            let reopened = try await scanInput(Data(contentsOf: url))
            guard reopened.words.first?.text == "RAVEN", let bounds = reopened.words.first?.bounds,
                  bounds.midY > 130, bounds.midX < 250,
                  input.pixels.bytes == reopened.pixels.bytes,
                  try await ReaderPDFRecognition.recognizeForViewer(reopened).isEmpty else {
                throw PDFUnsupported("saved scan, coordinates or duplicate suppression")
            }
            print("MVG + Vision scan saved, reopened, identical pixels, no duplicate text")
        }
        let profile = ReaderPDFRecognition.profile(for: ["en-US"])
        guard profile.cacheVersion == 4, profile.fallbacks.first?.cacheVersion == 3 else {
            throw PDFUnsupported("OCR cache migration")
        }
        for path in CommandLine.arguments.dropFirst() {
            guard let pdf = try? PDFDocumentRef(data: Data(contentsOf: URL(fileURLWithPath: path))),
                  pdf.numberOfPages > 0 else { throw PDFUnsupported("OCR fixture") }
            var count = 0
            for n in 1...pdf.numberOfPages {
                try autoreleasepool {
                    guard let page = pdf.page(at: n) else { throw PDFUnsupported("missing OCR page") }
                    let words = try PDFReadingPage.nativeWords(on: page)
                    let crop = page.getBoxRect(.cropBox).insetBy(dx: -0.001, dy: -0.001)
                    guard words.allSatisfy({ !$0.text.isEmpty && !$0.bounds.isEmpty && crop.contains($0.bounds) }) else {
                        throw PDFUnsupported("invalid native word")
                    }
                    count += words.count
                }
            }
            print("Independent native text for OCR", pdf.numberOfPages, "pages", count, "words")
        }
    }
}
