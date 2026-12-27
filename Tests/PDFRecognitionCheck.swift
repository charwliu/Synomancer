import CoreGraphics
import Foundation
import PDFPageProgram

// Only the host's error type is stubbed. Compile the actual recognition
// implementation in isolation and audit the executable for PDFKit imports.
enum ReaderFailure: Error { case unsupportedPDFEdit }

@main struct PDFRecognitionCheck {
    static func main() throws {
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
