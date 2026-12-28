import Foundation
@testable import SwiftText
import SwiftTextMarkdown
import SwiftTextPDF
import Testing

func speechFragments(in unit: TextUnit, bySentence: Bool = false) throws -> [TextSegmenter.Fragment] {
    let speech = try TextSegmenter(unit)
    let end = unit.text.utf16.count
    var position = 0
    var fragments: [TextSegmenter.Fragment] = []
    while let fragment = try speech.next(in: position..<end, bySentence: bySentence) {
        fragments.append(fragment)
        position = fragment.range.upperBound
    }
    return fragments
}

@Test func markdownSpeechRetainsProjectedCoordinates() throws {
    let projected = "甲👩🏽‍💻乙。\r\n\u{FFFC}\n末段"
    let text = projected as NSString
    let first = Range(text.range(of: "👩🏽‍💻乙。"))!
    let formula = Range(text.range(of: "\u{FFFC}"))!
    let result = try TextSegmenter(TextUnit.markdown(projected, readableUTF16: [first, formula]))
    let selection = try #require(try result.next(in: first))
    #expect(selection.text == "👩🏽‍💻乙。" && selection.range == first)
    let rendered = try #require(try result.next(in: first.upperBound..<text.length, render: { fragment in
        fragment.range == formula ? "one half" : ""
    }))
    #expect(rendered.text == "one half" && rendered.range == formula)
    let translation = try result.text(in: first.lowerBound..<text.length) {
        $0.range == formula ? "(1)/(2)" : $0.text
    }
    #expect(translation == "👩🏽‍💻乙。\n(1)/(2)")
    let utf8 = try result.utf8Range(for: first)
    #expect(String(decoding: Array(projected.utf8)[utf8], as: UTF8.self) == selection.text)
    #expect(throws: TextExtractionError.invalidRange) {
        try result.utf8Range(for: (first.lowerBound + 1)..<first.upperBound)
    }
    #expect(try result.next(in: formula.upperBound..<text.length) == nil)
}

@Test func pdfSpeechKeepsOrderedPassageBoundaries() throws {
    let text = try PDFTextSegmenter(passages: ["Leading text.", " ", "Recognized text."], hasOCR: true)
    #expect(try text.passage(at: 0)?.text == "Leading text.")
    #expect(try text.passage(at: 1) == nil)
    #expect(try text.passage(at: 2)?.text == "Recognized text.")
    #expect(try text.text() == "Leading text.\n \nRecognized text.")
}

@Test func sharedPDFSegmenterPreservesUTF16Origins() throws {
    let core = try SwiftText.PDFTextSegmenter(passages: ["甲😀", "co\u{00AD}op"], hasOCR: false)
    let reader: SwiftTextPDF.PDFTextSegmenter = core
    let fragment = try #require(try reader.passage(at: 1))
    #expect(fragment.range == 4..<9)
    #expect(fragment.text == "coop")
    #expect(try core.passage(at: -1) == nil)
    #expect(try reader.passage(at: 2) == nil)
}
