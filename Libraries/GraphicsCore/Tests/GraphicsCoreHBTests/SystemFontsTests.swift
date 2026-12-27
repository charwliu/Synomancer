import Foundation
import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB
@_spi(PDFText) import GraphicsCoreHBCG
import XCTest

final class SystemFontsTests: XCTestCase {
    func testCollectionCacheAndInvalidFiles() throws {
        let source = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Requires Helvetica.ttc") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("renamed.TTC")
        try FileManager.default.copyItem(at: source, to: file)
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("broken.otf"))
        let catalog = HBSystemFonts(directories: [root, root])
        XCTAssertEqual(catalog.files.count, 1)
        let bold = try XCTUnwrap(catalog.matches("Helvetica-Bold").first)
        let first = try catalog.fonts(for: "A", families: ["Helvetica"])
        XCTAssertTrue(first.fonts.contains(bold))
        XCTAssertGreaterThan(first.fonts.count, 1)
        let embedded = try catalog.embedded(Data(contentsOf: file))
            .assigning(family: "Book", unicodeRange: CharacterSet(charactersIn: "A"))
        let mixed = try catalog.fonts(for: "AB", families: ["Book", "Helvetica"], embedded: [embedded])
        let request = try FontRequest(descriptor: FontDescriptor(families: ["Book", "Helvetica"]), size: 20,
                                      style: .normal, language: "en", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        let blob = try mixed.shape(TextIndexMap("AB").range(0..<2, in: .utf16), request: request)
        XCTAssertEqual(blob.runs.count, 2)
        XCTAssertTrue(embedded.fonts.contains(try XCTUnwrap(blob.runs.first).font))
        XCTAssertTrue(first.fonts.contains(try XCTUnwrap(blob.runs.last).font))
        XCTAssertTrue(catalog.matches("Book").isEmpty)
        try FileManager.default.removeItem(at: file)
        let second = try catalog.fonts(for: "B", families: ["helvetica"])
        XCTAssertEqual(first.fonts, second.fonts)
        XCTAssertTrue(try XCTUnwrap(first.graphicsFont(bold)) === second.graphicsFont(bold))
        XCTAssertThrowsError(try HBSystemFonts(directories: [root]).fonts(for: "ABC", families: ["Helvetica"]))
    }

    func testLocalizedCollectionMembers() throws {
        let catalog = HBSystemFonts.shared
        guard !catalog.matches("PingFang SC").isEmpty else { throw XCTSkip("Requires PingFang") }
        XCTAssertEqual(Set(catalog.matches("苹方-简")), Set(catalog.matches("PingFang SC")))
        let fonts = try catalog.fonts(for: "骨", families: ["Helvetica"], languages: ["zh-Hans", "zh-Hant", "zh-HK"])
        for (language, family) in [("zh-Hans", " sc"), ("zh-Hant", " tc"), ("zh-HK", " hk")] {
            let request = try FontRequest(descriptor: FontDescriptor(families: ["Helvetica"]), size: 20,
                                          style: .normal, language: language, script: nil,
                                          features: FontFeatures([:]), orientation: .horizontal)
            let blob = try fonts.shape(TextIndexMap("骨").range(0..<1, in: .utf16), request: request)
            let run = try XCTUnwrap(blob.runs.first)
            let names = try XCTUnwrap(blob.fonts as? HBFonts).names(for: run.font)
            XCTAssertTrue(names.contains { $0.hasSuffix(family) }, "\(language) \(names)")
        }
    }

    func testSystemFallback() throws {
        let text = "English 中文 日本語かな 한글 العربية עברית हिन्दी ไทย"
        let catalog = HBSystemFonts.shared
        let fonts = try catalog.fonts(for: text, families: ["Helvetica"], languages: ["zh", "ja", "ko"])
        let request = try FontRequest(descriptor: FontDescriptor(families: ["Helvetica"]), size: 20,
                                      style: .normal, language: "zh", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        let input = try TextIndexMap(text).range(0..<text.utf16.count, in: .utf16)
        let blob = try fonts.shape(input, request: request)
        XCTAssertGreaterThan(Set(blob.runs.map(\.font)).count, 3)
        for run in blob.runs {
            let names = try XCTUnwrap(blob.fonts as? HBFonts).names(for: run.font)
            XCTAssertFalse(run.glyphs.contains { $0.id.value == 0 }, "\(names)")
        }
    }
}
