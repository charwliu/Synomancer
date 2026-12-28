import CoreGraphics
import Foundation
import CoreText
import Metal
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
        let renderer = try PDFMetalDocument(data: data)
        let tile = try await renderer.render(page: 1, pixels: CGSize(width: 640, height: 240), includeAnnotations: false)
        var bytes = Data(count: 640 * 240 * 4)
        bytes.withUnsafeMutableBytes {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: 640 * 4, from: MTLRegionMake2D(0, 0, 640, 240), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: 640, height: 240, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 640 * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw PDFUnsupported("scan pixels")
        }
        return try await PDFOCRInput(page: 1, image: image, geometry: reader.geometry(1), words: reader.words(1))
    }

    static func main() async throws {
        if let output = ProcessInfo.processInfo.environment["PDF_READING_OUTPUT"] {
            let marked = try scanFixture(secret: true)
            let before = try await ReaderPDFRecognition.recognizeForViewer(scanInput(marked))
            guard before.contains(where: { $0.text.contains("SECRET") }) else { throw PDFUnsupported("missing control") }
            for backend in [PDFDrawingBackend.mvg, .quartz] {
                let copy = try PDFRedactedCopy(source: marked, pageCount: 1,
                    regions: [1: [CGRect(x: 20, y: 5, width: 340, height: 83)]],
                    style: .blackout, resolution: backend == .mvg ? .native : .dpi300)
                let bytes = try await copy.searchableData(backend: backend) { input in
                    let lines = try await ReaderPDFRecognition.recognizeForViewer(input)
                    guard input.words.isEmpty, !lines.contains(where: { $0.text.contains("SECRET") }) else {
                        throw PDFUnsupported("unsanitized OCR input")
                    }
                    return lines + [PDFOCRLine(text: "REJECT", start: CGPoint(x: 0, y: 91),
                                                end: CGPoint(x: 400, y: 90), height: 20)]
                }
                let path = URL(fileURLWithPath: output).appendingPathComponent("redacted-ocr-\(backend.rawValue).pdf")
                try bytes.write(to: path, options: .atomic)
                let saved = try Data(contentsOf: path)
                let reader = try PDFReadingDocument(data: saved)
                let reopened = try await scanInput(saved)
                let clean = try await scanInput(copy.data)
                guard try await reader.find("RAVEN").count == 1, try await reader.find("SECRET").isEmpty,
                      try await reader.find("REJECT").isEmpty, reopened.words.map(\.text) == ["RAVEN"],
                      let first = reopened.image.dataProvider?.data, let second = clean.image.dataProvider?.data,
                      first as Data == second as Data else { throw PDFUnsupported("redaction OCR round trip") }
                print("Verified searchable redaction, filtered overlap and identical pixels", backend)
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
                  let originalPixels = input.image.dataProvider?.data, let newPixels = reopened.image.dataProvider?.data,
                  originalPixels as Data == newPixels as Data,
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
            guard let pdf = CGPDFDocument(URL(fileURLWithPath: path) as CFURL),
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
