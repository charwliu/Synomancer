import XCTest
@_spi(Reader) import EBook
import EBookLayout

final class KindlePageBreakTests: XCTestCase {
    private enum Styles: LayoutStyleSupport {
        static let formulaLabel = "Formula"
    }

    // Two Palm database records: MOBI6 header and uncompressed UTF-8 HTML.
    private func publication(_ markup: String) throws -> MOBI6Publication {
        let first = 96
        let header = 232
        let title = Data("Test".utf8)
        let offset = 16 + header
        var bytes = Data(repeating: 0, count: first + offset)
        func write(_ value: Int, at start: Int, width: Int = 4) {
            for i in 0..<width {
                bytes[start + i] = UInt8(truncatingIfNeeded: value >> (8 * (width - i - 1)))
            }
        }
        bytes.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
        write(2, at: 76, width: 2)
        write(first, at: 78)
        write(bytes.count + title.count, at: 86)
        write(1, at: first, width: 2)
        write(markup.utf8.count, at: first + 4)
        write(1, at: first + 8, width: 2)
        write(4096, at: first + 10, width: 2)
        bytes.replaceSubrange(first + 16..<first + 20, with: "MOBI".utf8)
        for (position, value) in [(20, header), (24, 2), (28, 65001), (32, 1), (36, 6),
                                  (84, offset), (88, title.count), (108, Int(UInt32.max)), (244, Int(UInt32.max))] {
            write(value, at: first + position)
        }
        bytes.append(title)
        bytes.append(contentsOf: markup.utf8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mobi")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try MOBI6Publication(file: KindleContainer(file: url), support: Styles.self)
    }

    func testPairedAndEmptyBreaksKeepTextAndOriginalByteOffsets() throws {
        let prefix = "<html><body><p>第一节</p>"
        for marker in ["<mbp:pagebreak></mbp:pagebreak>", "<PAGEBREAK> \n</pagebreak>", "<mbp:pagebreak/>"] {
            let book = try publication(prefix + marker + "<p>第二节</p></body></html>")
            XCTAssertEqual(book.spine.count, 2)
            XCTAssertEqual(book.spine[1].resource.id, "mobi6:1:\(prefix.utf8.count)")
            XCTAssertTrue(try book.parsedChapter(at: 1).text.string.contains("第二节"))
        }
    }

    func testLinkInsideClosingTagAndNonemptyBreak() throws {
        let prefix = "<html><body><a filepos='0000000000'>next</a><pagebreak>"
        let address = String(format: "%010d", prefix.utf8.count + 2)
        let markup = prefix.replacingOccurrences(of: "0000000000", with: address)
            + "</pagebreak><p>After</p><pagebreak>Keep</pagebreak><p>End</p></body></html>"
        let book = try publication(markup)
        let second = try book.parsedChapter(at: 1)
        XCTAssertNotNil(second.element(withFragment: "filepos" + address))
        XCTAssertTrue(second.text.string.contains("After"))
        XCTAssertTrue(try book.parsedChapter(at: 2).text.string.contains("Keep"))
    }
}
