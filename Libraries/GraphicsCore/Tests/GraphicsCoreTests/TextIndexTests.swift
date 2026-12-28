import GraphicsCore
import XCTest

final class TextIndexTests: XCTestCase {
    func testBridgedChapterUsesContiguousUTF8WithoutChangingOffsets() throws {
        let paragraph = "Chapter 章节 𠀀 e\u{301} 👩‍💻\r\n"
        let original = String(repeating: paragraph, count: 1024)
        let units = Array(original.utf16)
        let bridged = NSString(characters: units, length: units.count) as String
        let map = TextIndexMap(bridged)
        XCTAssertTrue(map.text.isContiguousUTF8)
        XCTAssertTrue(map.text.utf8.elementsEqual(original.utf8))
        let last = try map.range((units.count - paragraph.utf16.count)..<units.count, in: .utf16)
        let bytes = try map.convert(last, to: .utf8)
        XCTAssertEqual(bytes.bounds, (original.utf8.count - paragraph.utf8.count)..<original.utf8.count)
        XCTAssertEqual(try map.convert(bytes, to: .utf16).bounds, last.bounds)
    }

    func testExactScalarBoundaries() throws {
        let empty = TextIndexMap("")
        XCTAssertTrue(try empty.graphemes(overlapping: empty.range(0..<0, in: .utf8)).isEmpty)
        XCTAssertThrowsError(try empty.range(0..<1, in: .utf16))
        let text = TextIndexMap("甲🙂乙")
        let emoji = try text.range(1..<2, in: .unicodeScalar)
        XCTAssertEqual(try text.convert(emoji, to: .utf8).bounds, 3..<7)
        XCTAssertEqual(try text.convert(emoji, to: .utf16).bounds, 1..<3)
        XCTAssertThrowsError(try text.range(2..<2, in: .utf16)) {
            XCTAssertEqual($0 as? TextIndexError, .splitScalar)
        }
        XCTAssertThrowsError(try text.range(0..<4, in: .utf8))
        XCTAssertThrowsError(try text.range(-1..<0, in: .unicodeScalar))
        XCTAssertThrowsError(try text.range(0..<Int.max, in: .utf8))
        XCTAssertThrowsError(try TextIndexMap(text.text).convert(emoji, to: .unicodeScalar)) {
            XCTAssertEqual($0 as? TextIndexError, .wrongSource)
        }
    }

    func testGraphemeAffinity() throws {
        let text = TextIndexMap("e\u{301}𠀀👨‍👩‍👧‍👦🇨🇳")
        let inner = try text.range(1..<1, in: .unicodeScalar)
        XCTAssertEqual(try text.convert(inner, to: .utf8).bounds, 1..<1)
        XCTAssertEqual(try text.caret(at: inner, affinity: .upstream).bounds, 0..<0)
        XCTAssertEqual(try text.caret(at: inner, affinity: .downstream).bounds, 2..<2)
        let partial = try text.range(1..<11, in: .unicodeScalar)
        XCTAssertThrowsError(try text.caret(at: partial, affinity: .upstream))
        let spans = try text.graphemes(overlapping: partial)
        XCTAssertEqual(spans.map(\.bounds), [0..<2, 2..<3, 3..<10, 10..<12])
        XCTAssertEqual(try text.convert(spans[2], to: .utf8).bounds.count, 25)
        XCTAssertEqual(try text.convert(spans[2], to: .utf16).bounds.count, 11)
        XCTAssertThrowsError(try TextIndexMap("é").convert(inner, to: .utf8))
    }

    func testLongParagraphRoundTrips() throws {
        let text = TextIndexMap(String(repeating: "中𠀀e\u{301}👨‍👩‍👧‍👦\r\n", count: 512))
        for index in 0...text.text.unicodeScalars.count {
            let point = try text.range(index..<index, in: .unicodeScalar)
            let bytes = try text.convert(point, to: .utf8)
            let units = try text.convert(bytes, to: .utf16)
            XCTAssertEqual(try text.convert(units, to: .unicodeScalar), point)
        }
    }

    func testProjectionAndAnchors() throws {
        let a = TextIndexMap("🙂abc"), b = TextIndexMap("xyz")
        func segment(_ s: Range<Int>, _ t: Range<Int>) throws -> ProjectionSegment {
            try ProjectionSegment(source: a.range(s, in: .utf16), target: b.range(t, in: .utf8))
        }
        let projection = try TextProjection([segment(0..<3, 2..<3), segment(3..<4, 0..<1),
                                             segment(4..<5, 1..<1), segment(3..<4, 0..<1)])
        let query = try a.range(0..<6, in: .utf8)
        XCTAssertEqual(try projection.forward(query, affinity: .upstream).map(\.bounds), [0..<1, 2..<3])
        let inner = try a.range(2..<2, in: .utf16)
        XCTAssertEqual(try projection.forward(inner, affinity: .upstream).map(\.bounds), [2..<2])
        XCTAssertEqual(try projection.forward(inner, affinity: .downstream).map(\.bounds), [3..<3])
        let boundary = try a.range(3..<3, in: .utf16)
        XCTAssertEqual(try projection.forward(boundary, affinity: .upstream).map(\.bounds), [3..<3])
        XCTAssertEqual(try projection.forward(boundary, affinity: .downstream).map(\.bounds), [0..<0])
        let target = try b.range(2..<3, in: .utf8)
        XCTAssertEqual(try projection.reverse(target, affinity: .upstream).map(\.bounds), [0..<3])
        XCTAssertThrowsError(try projection.forward(target, affinity: .upstream))
        XCTAssertThrowsError(try segment(0..<0, 0..<0))
        XCTAssertThrowsError(try TextProjection([segment(0..<3, 2..<3), ProjectionSegment(source: query, target: target)]))
    }

    func testInsertionAtSharedBoundary() throws {
        let original = TextIndexMap("ab"), expanded = TextIndexMap("a🙂b")
        func pair(_ input: Range<Int>, _ output: Range<Int>) throws -> ProjectionSegment {
            try ProjectionSegment(source: original.range(input, in: .unicodeScalar),
                                  target: expanded.range(output, in: .utf8))
        }
        let map = try TextProjection([pair(0..<1, 0..<1), pair(1..<1, 1..<5), pair(1..<2, 5..<6)])
        let point = try original.range(1..<1, in: .utf16)
        XCTAssertEqual(try map.forward(point, affinity: .upstream).map(\.bounds), [1..<1])
        XCTAssertEqual(try map.forward(point, affinity: .downstream).map(\.bounds), [5..<5])
        let insertion = try expanded.range(1..<3, in: .utf16)
        XCTAssertEqual(try map.reverse(insertion, affinity: .upstream).map(\.bounds), [1..<1])
    }
}
