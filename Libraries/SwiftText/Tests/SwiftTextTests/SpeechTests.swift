import Foundation
import SwiftText
import SwiftTextMarkdown
import SwiftTextPDF
import Testing

@Test func markdownSpeechRetainsProjectedCoordinates() throws {
    let projected = "甲👩🏽‍💻乙。\r\n\u{FFFC}\n末段"
    let text = projected as NSString
    let first = Range(text.range(of: "👩🏽‍💻乙。"))!
    let formula = Range(text.range(of: "\u{FFFC}"))!
    let result = try SpeechText(TextUnit.markdown(projected, readableUTF16: [first, formula]))
    let selection = try #require(try result.next(in: first))
    #expect(selection.text == "👩🏽‍💻乙。" && selection.range == first)
    let rendered = try #require(try result.next(in: first.upperBound..<text.length, spokenText: { range in
        range == formula ? "one half" : ""
    }))
    #expect(rendered.text == "one half" && rendered.range == formula)
    #expect(try result.next(in: formula.upperBound..<text.length) == nil)
}

@Test func pdfSpeechKeepsOrderedPassageBoundaries() throws {
    let text = try PDFSpeechText(passages: ["Leading text.", " ", "Recognized text."], hasOCR: true)
    #expect(try text.passage(at: 0)?.text == "Leading text.")
    #expect(try text.passage(at: 1) == nil)
    #expect(try text.passage(at: 2)?.text == "Recognized text.")
}
