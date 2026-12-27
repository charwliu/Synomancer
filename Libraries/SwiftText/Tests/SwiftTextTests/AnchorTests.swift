import Foundation
import Testing
import SwiftText

private func sample(_ text: String, policy: String = "plain/1") throws -> DocumentText {
    try DocumentText(identity: "same", revision: "1", count: 1) { _ in
        try TextUnit(text, policy: policy)
    }
}

@Test func staleOffsetsAndExplicitRecovery() async throws {
    let old = try sample("Left Right")
    let chunks = try await old.chunks(in: 0, maxUTF8Bytes: 4)
    let anchor = try #require(chunks.first).anchor
    let restored = try JSONDecoder().decode(TextAnchor.self, from: JSONEncoder().encode(anchor))
    #expect(try await old.resolve(restored) == "Left")
    let moved = try sample("Right Left")
    await #expect(throws: TextExtractionError.staleSource) { try await moved.resolve(anchor) }
    let fresh = try await moved.relocate(anchor)
    #expect(fresh.utf8 == 6..<10)
    #expect(try await moved.resolve(fresh) == "Left")
    let changed = try sample("Left Right", policy: "plain/2")
    await #expect(throws: TextExtractionError.staleSource) { try await changed.resolve(anchor) }
    let ambiguous = try sample("Left Left")
    await #expect(throws: TextExtractionError.ambiguousQuote) { try await ambiguous.relocate(anchor) }
    let absent = try sample("Missing")
    await #expect(throws: TextExtractionError.staleSource) { try await absent.relocate(anchor) }
}

@Test func hiddenAndDuplicateText() async throws {
    let text = "abc0123456789ABCDEFwordabcdefghijklmnopXYZ"
    let old = try sample(text)
    let full = try await old.chunks(in: 0, maxUTF8Bytes: 128)
    let anchor = try #require(full.first).source(forUTF16: NSRange(location: 19, length: 4))
    let duplicates = try sample("word " + text)
    #expect(try await duplicates.relocate(anchor).utf8 == 24..<28)
    let hidden = try DocumentText(identity: "same", revision: "1", count: 1) { _ in
        try TextUnit(text, visibleUTF16: [0..<19, 23..<42])
    }
    await #expect(throws: TextExtractionError.staleSource) { try await hidden.resolve(anchor) }
    await #expect(throws: TextExtractionError.staleSource) { try await hidden.relocate(anchor) }
}

@Test func richTextAndSpeechAgree() async throws {
    let document = try DocumentText(identity: "mixed", revision: "1", count: 1) { _ in
        try TextUnit("甲Hello乙", language: "zh", styles: [
            TextStyleRun(utf16: 0..<7, bold: true),
            TextStyleRun(utf16: 1..<6, italic: true, language: "en", link: URL(string: "https://example.org"))
        ])
    }
    let unit = try await document.unit(at: 0)
    #expect(try String(unit.attributedContent.characters) == unit.content)
    let speech = try speechFragments(in: unit)
    #expect(speech.map(\.language) == ["zh", "en", "zh"])
    let reader = try TextSegmenter(unit)
    let whole = try #require(try reader.next(in: reader.bounds, byLanguageRun: false))
    #expect(whole.text == "甲Hello乙")
    #expect(whole.range == 0..<7)
    let page = try #require(try reader.next(in: reader.bounds, byLanguageRun: false, pageEnd: { _ in 6 }))
    #expect(page.text == "甲Hello")
    #expect(page.range == 0..<6)
    let english = try #require(speech.first(where: { $0.language == "en" }))
    let chunks = try await document.chunks(in: 0, maxUTF8Bytes: 128)
    let chunk = try #require(chunks.first)
    let anchor = try chunk.source(forUTF16: NSRange(english.range))
    let rich = try await document.attributedText(for: anchor)
    #expect(String(rich.characters) == "Hello")
    #expect(rich.inlinePresentationIntent == [.stronglyEmphasized, .emphasized])
    #expect(rich.link?.host == "example.org")
    #expect(rich.languageIdentifier == "en")
}

@Test func tokenizerBudgetAndOverlap() async throws {
    let doc = try sample("0123456789")
    let windows = try await doc.windows(in: 0, contextTokens: 6, reservedTokens: 2,
                                        overlapChunks: 1, maxChunkBytes: 2) { $0.count }
    #expect(windows.map(\.text) == ["0123", "2345", "4567", "6789"])
    #expect(windows.allSatisfy { $0.tokens == 4 })
    let split = try await doc.windows(in: 0, contextTokens: 3, reservedTokens: 0) { $0.count }
    #expect(split.map(\.text).joined() == "0123456789")
    #expect(split.allSatisfy { $0.tokens <= 3 })
    await #expect(throws: TextExtractionError.tokenBudgetExceeded) {
        try await doc.windows(in: 0, contextTokens: 1, reservedTokens: 0) { _ in 2 }
    }
}

@Test func partiallyOverlappingStyles() throws {
    let value = try TextUnit("abcd", styles: [
        TextStyleRun(utf16: 0..<2, bold: true),
        TextStyleRun(utf16: 1..<4, italic: true)
    ])
    let rich = try value.attributedContent
    #expect(rich.runs.map { String(rich[$0.range].characters) } == ["a", "b", "cd"])
    #expect(rich.runs.map { $0.inlinePresentationIntent } == [
        .stronglyEmphasized, [.stronglyEmphasized, .emphasized], .emphasized
    ])
}
