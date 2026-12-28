import struct GraphicsCore.Size2D
import CoreText
import Foundation
import Testing
import SwiftText
@testable import SwiftTextPDF
@_spi(Reader) import SwiftTextEBook
@_spi(Reader) import EBook

private func samplePDF() throws -> Data {
    let bytes = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 500, height: 500)
    let consumer = try #require(CGDataConsumer(data: bytes))
    let pdf = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
    func draw(_ value: String, _ x: CGFloat, _ y: CGFloat) {
        let font = CTFontCreateWithName((value == "One" ? "Helvetica-Bold" : value == "Two" ? "Helvetica-Oblique" : "Helvetica") as CFString, 12, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]))
        pdf.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, pdf)
    }
    pdf.beginPDFPage(nil)
    draw("One", 40, 440)
    draw("Two", 40, 425)
    pdf.setURL(URL(string: "https://example.com/two")! as CFURL, for: CGRect(x: 40, y: 422, width: 26, height: 14))
    draw("Three", 40, 393)
    pdf.endPDFPage()
    pdf.beginPDFPage(nil)
    pdf.endPDFPage()
    pdf.beginPDFPage(nil)
    draw("Right1", 300, 440)
    draw("Left1", 40, 440)
    draw("Right2", 300, 424)
    draw("Left2", 40, 424)
    pdf.endPDFPage()
    pdf.closePDF()
    return bytes as Data
}

@Test func pdfReadingOrder() async throws {
    let doc = try DocumentText.pdf(data: samplePDF(), identity: "test", revision: "one")
    #expect(doc.count == 3)
    let text = try await doc.fullText()
    let pages = text.components(separatedBy: "\u{c}")
    try #require(pages.count == 3)
    #expect(pages[0].hasPrefix("One\nTwo\n\n"))
    #expect(pages[0].hasSuffix("Three"))
    #expect(pages[1].isEmpty)
    #expect(pages[2] == "Left1\nLeft2\nRight1\nRight2")
    let custom = try await doc.fullText(pageBreak: "---")
    #expect(custom == pages.joined(separator: "---"))
    for index in pages.indices {
        let chunks = try await doc.chunks(in: index, maxUTF8Bytes: 4)
        #expect(chunks.map { $0.separatorBefore + $0.text }.joined() == pages[index])
        for chunk in chunks {
            let resolved = try await doc.resolve(chunk.anchor)
            #expect(resolved == chunk.text)
        }
        #expect(chunks.allSatisfy { $0.anchor.unit == index && $0.text.utf8.count <= 4 })
    }
}

@Test func mixedLineHeightsAndRotation() {
    // The large heading and smaller body have distinct baselines, even with overlapping ink boxes.
    let lines = [
        PageLine(range: 0..<1, bounds: CGRect(x: 0, y: 0, width: 30, height: 200), rotation: 90),
        PageLine(range: 1..<2, bounds: CGRect(x: 23, y: 0, width: 10, height: 50), rotation: 90),
        PageLine(range: 2..<3, bounds: CGRect(x: 23, y: 150, width: 10, height: 50), rotation: 90)
    ]
    let ordered = PageLine.ordered(lines.reversed())
    #expect(ordered.map { $0.0 } == [0..<1, 1..<2, 2..<3])
    #expect(ordered.map { $0.1 } == ["\n", "\n", "\n"])
}

@Test func cancellationStopsBeforeNextPage() async throws {
    let doc = try DocumentText(identity: "test", revision: "1", count: 2) { index in
        #expect(index == 0)
        withUnsafeCurrentTask { $0?.cancel() }
        return try TextUnit("cancelled")
    }
    let task = Task { try await doc.fullText() }
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func ocrOnlyForBlankPage() async throws {
    let doc = try DocumentText.pdf(data: samplePDF(), identity: "test", revision: "two") { index in
        #expect(index == 1)
        return "扫描页。下一句！"
    }
    let unit = try await doc.unit(at: 1)
    let speech = try speechFragments(in: unit, bySentence: true)
    #expect(speech.map(\.text) == ["扫描页。", "下一句！"])
    #expect(speech.map(\.range) == [0..<4, 4..<8])
    let chunks = try await doc.chunks(in: 1, maxUTF8Bytes: 64)
    #expect(chunks.map(\.anchor.origin) == [.ocr])
    #expect(chunks.map(\.text) == ["扫描页。下一句！"])
    let first = try await doc.unit(at: 0)
    #expect(first.content.contains("One"))
}

@Test func mappedUnicodeAndLimits() async throws {
    let doc = try DocumentText(identity: "note", revision: "1", count: 1) { _ in
        try TextUnit("x🙂e\u{301}y", visibleUTF16: [1..<5])
    }
    let chunks = try await doc.chunks(in: 0, maxUTF8Bytes: 4)
    #expect(chunks.map(\.text) == ["🙂", "e\u{301}"])
    let first = try #require(chunks.first)
    #expect(try first.source(forUTF16: NSRange(location: 1, length: 1)).utf8 == 1..<5)
    let changed = try DocumentText(identity: "note", revision: "2", count: 1) { _ in
        Issue.record("Unexpected read of a different revision")
        return try TextUnit("")
    }
    await #expect(throws: TextExtractionError.invalidDocument) { try await changed.resolve(first.anchor) }
    #expect(throws: TextExtractionError.invalidRange) { try TextUnit("🙂", visibleUTF16: [0..<1]) }
    await #expect(throws: TextExtractionError.oversizedGrapheme) {
        try await doc.chunks(in: 0, maxUTF8Bytes: 3)
    }
    await #expect(throws: TextExtractionError.invalidUnit) { try await doc.unit(at: 1) }
    await #expect(throws: TextExtractionError.invalidLimit) {
        try await doc.chunks(in: 0, maxUTF8Bytes: 0)
    }
}

@Test func epubChapter() async throws {
    let doc = try DocumentText.ebook(identity: "book", revision: "1", count: 2, language: "zh") { index in
        #expect(index == 1)
        let xml = #"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>第一段。</p><p>第二段！</p></body></html>"#
        var builder = EBookChapterBuilder(support: TextOnly.self, reference: .init(path: "chapter.xhtml"))
        try builder.read(Markup.read(Data(xml.utf8)), publicationLanguage: "zh")
        return builder.finish(spineIndex: index, packageSteps: [], imagePage: nil)
    }
    let unit = try await doc.unit(at: 1)
    let speech = try speechFragments(in: unit)
    #expect(speech.map(\.text) == ["第一段。", "第二段！"])
    #expect(speech.map(\.language) == ["zh", "zh"])
    let chunks = try await doc.chunks(in: 1, maxUTF8Bytes: 80)
    #expect(chunks.map(\.text) == speech.map(\.text))
    #expect(chunks.allSatisfy { $0.language == "zh" && $0.anchor.unit == 1 && $0.anchor.origin == .chapter })
}

private enum TextOnly: ChapterStyleSupport {
    static let formulaLabel = "Formula"
    static let additionalProperties = Set<String>()
    static func viewport(_ chapter: ParsedChapter, embeddedSVG: Bool) -> Size2D? { nil }
    static func objectImageProbe(_ publication: any ChapterResources) -> ((EBookReference) -> Bool)? { nil }
    static func supportsPathSize(_ value: String) -> Bool { false }
    static func supportsPath(_ value: String) -> Bool { false }
    static func supportsPaintOrder(_ value: String) -> Bool { false }
    static func supportsPointerEvents(_ value: String) -> Bool { false }
    static func supportsObjectPlacement(_ value: String, property: String) -> Bool { false }
    static func supportsShadow(_ value: String) -> Bool { false }
    static func supportsBackground(_ property: String, _ value: String) -> Bool { false }
    static func supportsSampling(_ value: String) -> Bool { false }
    static func clipValue(_ value: String) -> String? { nil }
    static func isShorthand(_ property: String) -> Bool { false }
    static func isFlexProperty(_ property: String) -> Bool { false }
    static func expand(_ property: String, value: String, pending: Bool) -> [String: String] { [property: value] }
}

@Test func nativeAndRegionalOCR() async throws {
    let doc = try DocumentText.pdf(data: samplePDF(), identity: "mixed", revision: "1",
                                   formatting: false, regions: { _ in
        let extra = PDFRecognizedLine(text: "Figure", bounds: CGRect(x: 40, y: 340, width: 40, height: 12))
        return [PDFRecognizedLine(text: "Duplicate", bounds: CGRect(x: 40, y: 439, width: 22, height: 11)),
                extra, extra]
    })
    let chunks = try await doc.chunks(in: 0, maxUTF8Bytes: 128)
    #expect(chunks.map(\.text) == ["One", "Two", "Three", "Figure"])
    let last = try #require(chunks.last)
    #expect(last.anchor.origin == .mixedPDF)
    #expect(try await doc.resolve(last.anchor) == "Figure")
}

@Test func attributedEPUB() async throws {
    let doc = try DocumentText.ebook(identity: "book", revision: "1", count: 1, language: "zh") { index in
        let xml = #"<html xmlns="http://www.w3.org/1999/xhtml"><body><p>甲<strong><em lang="en">Hello</em></strong>乙</p></body></html>"#
        var builder = EBookChapterBuilder(support: TextOnly.self, reference: .init(path: "chapter.xhtml"))
        try builder.read(Markup.read(Data(xml.utf8)), publicationLanguage: "zh")
        return builder.finish(spineIndex: index, packageSteps: [], imagePage: nil)
    }
    let unit = try await doc.unit(at: 0)
    let speech = try speechFragments(in: unit)
    let english = try #require(speech.first { $0.language == "en" })
    let chunks = try await doc.chunks(in: 0, maxUTF8Bytes: 100)
    let chunk = try #require(chunks.first)
    let rich = try await doc.attributedText(for: chunk.source(forUTF16: NSRange(english.range)))
    #expect(String(rich.characters) == "Hello")
    #expect(rich.inlinePresentationIntent == [.stronglyEmphasized, .emphasized])
}

@Test func pdfAttributedOrderAndTraits() async throws {
    let doc = try DocumentText.pdf(data: samplePDF(), identity: "traits", revision: "1")
    let unit = try await doc.unit(at: 2)
    #expect(try String(unit.attributedContent.characters) == "Left1\nLeft2\nRight1\nRight2")
    let chunks = try await doc.chunks(in: 0, maxUTF8Bytes: 64)
    let first = try #require(chunks.first)
    let bold = try await doc.attributedText(for: first.anchor)
    #expect(String(bold.characters) == "One")
    #expect(bold.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
    let second = try #require(chunks.first { $0.text == "Two" })
    let italic = try await doc.attributedText(for: second.anchor)
    #expect(italic.inlinePresentationIntent?.contains(.emphasized) == true)
    #expect(italic.link == URL(string: "https://example.com/two"))
}
