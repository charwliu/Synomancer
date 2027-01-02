import CoreGraphics
import Foundation
import PDFRenderer
import XCTest

#if os(macOS)
final class LegacyFontTests: XCTestCase {
    @MainActor func testLegacyChineseFontNamesAndTimesAliasRender() async throws {
        func document(song: String, hei: String, times: String) -> Data {
            func cid(_ name: String) -> String {
                """
                << /Type /Font /Subtype /Type0 /BaseFont /\(name) /Encoding /GBK-EUC-H
                /DescendantFonts [<< /Type /Font /Subtype /CIDFontType2 /BaseFont /\(name)
                /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 2 >>
                /DW 1000 /FontDescriptor << /FontName /\(name) /Ascent 880 /Descent -120 >> >>] >>
                """
            }
            return fixture("""
                BT /Song 11 Tf 1 0 0 1 15 58 Tm <D6D020CEC4> Tj
                /Hei 11 Tf 1 0 0 1 15 42 Tm <D6D020CEC4> Tj
                /Roman 11 Tf 1 0 0 1 15 26 Tm (A) Tj ET
                """, annotation: "/Resources << /Font << /Song 10 0 R /Hei 11 0 R /Roman 12 0 R >> >>",
                extraObjects: [cid(song), cid(hei), """
                    << /Type /Font /Subtype /TrueType /BaseFont /\(times) /Encoding /WinAnsiEncoding
                    /FirstChar 65 /LastChar 65 /Widths [722] /FontDescriptor << /FontName /\(times) >> >>
                    """])
        }
        func pixels(_ data: Data) async throws -> Data {
            let image = try await PDFMetalDocument(data: data).pageImage(page: 1, width: 160)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }

        let expected = try await pixels(document(song: "SimSun", hei: "SimHei,Bold", times: "TimesNewRomanPSMT"))
        XCTAssertTrue(expected.contains { $0 < 64 })
        let escaped = try await pixels(document(song: "#CB#CE#CC#E5", hei: "#BA#DA#CC#E5,Bold", times: "TimesNewRoman"))
        XCTAssertEqual(escaped, expected)

        // Keep every object's byte offset unchanged when inserting literal GBK bytes.
        var literal = document(song: "ABCD", hei: "WXYZ,Bold", times: "TimesNewRoman")
        for (placeholder, gbk) in [("/ABCD ", [0xcb, 0xce, 0xcc, 0xe5]), ("/WXYZ,", [0xba, 0xda, 0xcc, 0xe5])] {
            let token = Data(placeholder.utf8)
            var start = literal.startIndex
            while let range = literal.range(of: token, in: start..<literal.endIndex) {
                literal.replaceSubrange((range.lowerBound + 1)..<(range.lowerBound + 5), with: gbk.map(UInt8.init))
                start = range.upperBound
            }
        }
        let actual = try await pixels(literal)
        XCTAssertEqual(actual, expected)
    }

    @MainActor func testLegacyTimesNewRomanStylesRender() async throws {
        func pixels(_ names: [String]) async throws -> Data {
            let fonts = names.map { name in
                """
                << /Type /Font /Subtype /TrueType /BaseFont /\(name) /Encoding /WinAnsiEncoding
                /FirstChar 65 /LastChar 65 /Widths [722] /FontDescriptor << /FontName /\(name) >> >>
                """
            }
            let pdf = fixture("""
                BT /Bold 13 Tf 1 0 0 1 15 58 Tm (A) Tj
                /Italic 13 Tf 1 0 0 1 15 42 Tm (A) Tj
                /BoldItalic 13 Tf 1 0 0 1 15 26 Tm (A) Tj ET
                """, annotation: "/Resources << /Font << /Bold 10 0 R /Italic 11 0 R /BoldItalic 12 0 R >> >>",
                extraObjects: fonts)
            let image = try await PDFMetalDocument(data: pdf).pageImage(page: 1, width: 160)
            return try XCTUnwrap(image.dataProvider?.data) as Data
        }

        let expected = try await pixels(["TimesNewRomanPS-BoldMT", "TimesNewRomanPS-ItalicMT", "TimesNewRomanPS-BoldItalicMT"])
        XCTAssertTrue(expected.contains { $0 < 64 })
        let legacy = try await pixels(["TimesNewRoman,Bold", "TimesNewRoman,Italic", "TimesNewRoman,BoldItalic"])
        XCTAssertEqual(legacy, expected)
    }

    @MainActor func testInvalidLegacyICCUsesItsDeclaredRGBAlternate() async throws {
        let rectangle = "18 18 30 26 re f"
        let profile = """
            << /N 3 /Alternate /DeviceRGB /Length 6 >>
            stream
            broken
            endstream
            """
        let legacy = fixture("/OldRGB cs .25 .5 .75 scn " + rectangle,
            annotation: "/Resources << /ColorSpace << /OldRGB [/ICCBased 10 0 R] >> >>",
            extraObjects: [profile])
        let reference = fixture(".25 .5 .75 rg " + rectangle)
        let actual = try await PDFMetalDocument(data: legacy).pageImage(page: 1, width: 160)
        let expected = try await PDFMetalDocument(data: reference).pageImage(page: 1, width: 160)
        XCTAssertEqual(try XCTUnwrap(actual.dataProvider?.data) as Data,
                       try XCTUnwrap(expected.dataProvider?.data) as Data)
    }
}
#endif
