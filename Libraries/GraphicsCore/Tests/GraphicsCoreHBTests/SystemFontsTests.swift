import Foundation
import GraphicsCore
@_spi(PDFText) @testable import GraphicsCoreHB
import CoreText
@_spi(PDFText) @_spi(QuartzText) import GraphicsCoreHBCG
import XCTest

final class SystemFontsTests: XCTestCase {
    func testExplicitSFProUsesTheSelectedSystemWeight() throws {
        let text = "A"
        let range = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
        let outlines = try [HBSystemFontWeight.regular, .bold].map { weight in
            let families = [weight.fontName, "Helvetica"]
            let fonts = try HBSystemFonts.pdfAuthoringFonts(for: text, families: families, preferred: weight.fontName)
            let request = try FontRequest(descriptor: .init(families: families), size: 32, style: .normal,
                                          language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
            let blob = try fonts.shape(range, request: request)
            let run = try XCTUnwrap(blob.runs.first)
            let glyph = try XCTUnwrap(run.glyphs.first)
            let expected = CTFontCopyPostScriptName(try XCTUnwrap(weight.coreTextFont(size: 32))) as String
            XCTAssertEqual(fonts.installedPostScriptName(run.font), expected)
            return try XCTUnwrap(fonts.outline(glyph.id, in: run.font))
        }
        XCTAssertNotEqual(outlines[0], outlines[1])
    }

    #if os(macOS)
    func testPDFBaseFontLookupKeepsExactStylesAndReusesFaces() throws {
        let regular = try HBSystemFonts.pdfFonts(postScriptNames: ["Helvetica"])
        let bold = try HBSystemFonts.pdfFonts(postScriptNames: ["Helvetica-Bold"])
        let a = try XCTUnwrap(regular.pdfFace(postScriptName: "Helvetica"))
        let b = try XCTUnwrap(bold.pdfFace(postScriptName: "Helvetica-Bold"))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(b, try HBSystemFonts.pdfFonts(postScriptNames: ["Helvetica-Bold"])
            .pdfFace(postScriptName: "Helvetica-Bold"))
        let catalog = HBSystemFonts.shared
        if FileManager.default.isReadableFile(atPath: "/System/Library/Fonts/Helvetica.ttc") {
            XCTAssertNotEqual(regular.scope, catalog.scope)
        }
        let full = try catalog.fonts(for: "", families: ["Helvetica-Bold"])
        let reference = try XCTUnwrap(full.pdfFace(postScriptName: "Helvetica-Bold"))
        XCTAssertEqual(try bold.nominalPDFAdvance(b, scalar: "A"), try full.nominalPDFAdvance(reference, scalar: "A"))
        let external = try HBSystemFonts.pdfFonts(postScriptNames: ["HelveticaNeue"])
        XCTAssertEqual(external.scope, HBSystemFonts.pdf.scope)
        XCTAssertNotEqual(external.scope, catalog.scope)
        XCTAssertNotNil(external.pdfFace(postScriptName: "HelveticaNeue"))
    }
    #endif

    private func shape(_ text: String, family: String, weight: Double) throws -> TextBlob {
        let catalog = HBSystemFonts.shared
        let fonts = try catalog.fonts(for: text, families: [family], languages: ["zh-Hans"])
        let request = try FontRequest(descriptor: .init(families: [family], weight: weight),
                                      size: 32, style: .normal, language: "zh-Hans", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        return try fonts.shape(TextIndexMap(text).range(0..<text.utf8.count, in: .utf8), request: request)
    }

    func testHeitiRejectsSubstitutionAndBoundsRetry() {
        let substitute = CTFontCreateWithName("PingFangSC-Light" as CFString, 32, nil)
        var attempts = [String]()
        for region in ["SC", "TC"] {
            for style in ["Light", "Medium"] {
                let name = "STHeiti\(region)-\(style)"
                attempts.removeAll()
                XCTAssertNil(InstalledFace(name) { key in
                    attempts.append(key)
                    return substitute
                })
                XCTAssertEqual(attempts, [name, "Heiti \(region) \(style)"])
            }
        }
    }

    func testConcurrentOutlineCallbacksKeepGlyphStorageIndependent() throws {
        let blob = try shape("中文直立 AOg", family: "PingFang SC", weight: 400)
        let samples = try blob.runs.flatMap { run in
            try run.glyphs.map { glyph in
                (run.font, glyph.id, try blob.fonts.outline(glyph.id, in: run.font))
            }
        }
        XCTAssertGreaterThan(Set(samples.compactMap { $0.2 }).count, 4)
        guard !samples.isEmpty else { return }
        DispatchQueue.concurrentPerform(iterations: 256) { i in
            let (face, glyph, expected) = samples[i % samples.count]
            do {
                let actual = try blob.fonts.outline(glyph, in: face)
                XCTAssertEqual(actual, expected)
            } catch {
                XCTFail(String(describing: error))
            }
        }
    }

    func testHeitiRetryAndShaping() throws {
        let catalog = HBSystemFonts.shared
        var checked = 0
        for region in ["SC", "TC"] {
            for (style, weight) in [("Light", 300.0), ("Medium", 500.0)] {
                let name = "STHeiti\(region)-\(style)"
                let full = "Heiti \(region) \(style)"
                let exact = CTFontCreateWithName(full as CFString, 32, nil)
                guard CTFontCopyPostScriptName(exact) as String == name else { continue }
                let recovered = InstalledFace(name) { key in
                    key == full ? exact : CTFontCreateWithName("PingFangSC-Light" as CFString, 32, nil)
                }
                XCTAssertEqual(recovered?.postScript, name)
                XCTAssertEqual(recovered?.weight, weight)
                for key in [name, full, "Heiti " + region] {
                    let blob = try shape("黑体黑體", family: key, weight: weight)
                    let run = try XCTUnwrap(blob.runs.first)
                    XCTAssertEqual(catalog.matches(name), [run.font], key)
                    XCTAssertEqual(blob.runs.count, 1)
                    XCTAssertEqual(run.glyphs.count, 4)
                    for glyph in run.glyphs {
                        XCTAssertNotEqual(glyph.id.value, 0)
                        XCTAssertFalse(try XCTUnwrap(blob.fonts.outline(glyph.id, in: run.font)).isEmpty)
                    }
                }
                checked += 1
            }
        }
        if checked == 0 { throw XCTSkip("Requires installed Heiti") }
    }

    func testInstalledNamedInstanceRetainsExactWeight() throws {
        let family = "PingFang SC"
        let fonts = try HBSystemFonts.shared.fonts(for: "字", families: [family])
        let base = try XCTUnwrap(fonts.ordered.first { $0.postScriptName == "pingfangsc-regular" })
        let request = try FontRequest(descriptor: .init(families: [family], weight: 700), size: 32,
                                      style: .normal, language: "zh-Hans", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        let bold = try base.instance(for: request, named: nil, embolden: 0.03)
        XCTAssertTrue(bold === base)
        XCTAssertEqual(fonts.drawingFont(bold.id)?.postScriptName as String?, "PingFangSC-Regular")
        XCTAssertEqual(fonts.graphicsFont(bold.id)?.postScriptName as String?, "PingFangSC-Regular")
    }

    func testInstalledNamedFaces() throws {
        let catalog = HBSystemFonts.shared
        let cases: [(String, Double, String)] = [
            ("Kaiti SC", 400, "STKaitiSC-Regular"), ("Kaiti SC", 700, "STKaitiSC-Bold"),
            ("Kaiti SC", 900, "STKaitiSC-Black"), ("Libian SC", 400, "STLibianSC-Regular")
        ] + ["Ultralight", "Thin", "Light", "Regular", "Medium", "Semibold"].enumerated().map {
            ("PingFang SC", Double($0.offset + 1) * 100, "PingFangSC-" + $0.element)
        }
        var checked = 0
        for (family, weight, name) in cases where !catalog.matches(name).isEmpty {
            let blob = try shape("汉", family: family, weight: weight)
            let run = try XCTUnwrap(blob.runs.first)
            XCTAssertEqual(catalog.matches(name), [run.font], name)
            let glyph = try XCTUnwrap(run.glyphs.first)
            XCTAssertFalse(try XCTUnwrap(blob.fonts.outline(glyph.id, in: run.font)).isEmpty)
            let fonts = try XCTUnwrap(blob.fonts as? HBFonts)
            XCTAssertEqual(fonts.graphicsFont(run.font)?.postScriptName as String?, name)
            checked += 1
        }
        if checked == 0 { throw XCTSkip("Requires installed Apple CJK fonts") }
    }

    func testHandwrittenTraditionalFallbackKeepsFamilyAndWeight() throws {
        let catalog = HBSystemFonts.shared
        var checked = 0
        for (family, regular, bold) in [("Hannotate", "W5", "W7"), ("HanziPen", "W3", "W5")] {
            for (weight, suffix) in [(400.0, regular), (700.0, bold)] {
                let tc = family + "TC-" + suffix
                let sc = family + "SC-" + suffix
                guard !catalog.matches(tc).isEmpty, !catalog.matches(sc).isEmpty else { continue }
                let expected = [catalog.matches(tc), catalog.matches(sc), catalog.matches(tc)]
                for name in [family + " TC", tc] {
                    let blob = try shape("繁简繁", family: name, weight: weight)
                    XCTAssertEqual(blob.runs.map { [$0.font] }, expected, name)
                    XCTAssertTrue(blob.runs.flatMap(\.glyphs).allSatisfy { $0.id.value != 0 })
                }
                checked += 1
            }
        }
        if checked == 0 { throw XCTSkip("Requires installed SC and TC handwriting faces") }
    }

    func testSimplifiedChineseWithoutInstalledFonts() throws {
        #if os(iOS)
        let catalog = HBSystemFonts.shared
        #else
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let catalog = HBSystemFonts(directories: [root.appendingPathComponent("Sources/GraphicsCoreCJK/Fonts")])
        #endif
        for (family, members) in [("Source Han Sans SC", 7), ("Source Han Serif SC", 7), ("Source Han Mono SC", 14)] {
            XCTAssertGreaterThanOrEqual(Set(catalog.matches(family)).count, members, family)
        }
        for name in ["SourceHanSansSC-Bold", "SourceHanSerifSC-Heavy", "SourceHanMonoSC-RegularIt"] {
            XCTAssertFalse(catalog.matches(name).isEmpty, name)
        }
        let text = "财务自由之路，资产总额、细节、情绪、买卖与投资。"
        let families = ["MYing Hei S", "黑体", "Georgia", "Helvetica"]
        let fonts = try catalog.fonts(for: text, families: families, languages: ["zh-Hans"])
        let request = try FontRequest(descriptor: FontDescriptor(families: families), size: 20,
                                      style: .normal, language: "zh-Hans", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        let input = try TextIndexMap(text).range(0..<text.utf16.count, in: .utf16)
        let blob = try fonts.shape(input, request: request)
        XCTAssertEqual(blob.runs.flatMap(\.glyphs).count, text.count)
        for run in blob.runs {
            for glyph in run.glyphs {
                XCTAssertNotEqual(glyph.id.value, 0)
                XCTAssertFalse(try XCTUnwrap(fonts.outline(glyph.id, in: run.font)).isEmpty)
            }
        }
    }

    func testSystemCollectionSurvivesCatalogRelease() throws {
        let source = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        guard FileManager.default.fileExists(atPath: source.path) else { throw XCTSkip("Requires Helvetica.ttc") }
        let fonts = try autoreleasepool {
            try HBSystemFonts(directories: [source.deletingLastPathComponent()]).fonts(for: "office", families: ["Helvetica"])
        }
        XCTAssertGreaterThan(fonts.fonts.count, 1)
        let input = try TextIndexMap("office").range(0..<6, in: .utf16)
        let request = try FontRequest(descriptor: FontDescriptor(families: ["Helvetica"]), size: 20,
                                      style: .normal, language: "en", script: nil,
                                      features: FontFeatures([:]), orientation: .horizontal)
        let result = try fonts.shape(input, request: request)
        XCTAssertFalse(result.runs.isEmpty)
        XCTAssertTrue(result.runs.flatMap(\.glyphs).allSatisfy { $0.id.value != 0 })
    }

    func testParallelCatalogKeepsFileAndCollectionOrder() throws {
        let source = URL(fileURLWithPath: "/System/Library/Fonts/Helvetica.ttc")
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw XCTSkip("Requires Helvetica.ttc") }
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        XCTAssertTrue(HBSystemFonts(directories: [root]).files.isEmpty)
        for name in ["z", "a", "m", "b"] {
            try fm.copyItem(at: source, to: root.appendingPathComponent(name + ".ttc"))
        }
        try Data([0]).write(to: root.appendingPathComponent("c.otf"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("y.ttc"),
                                  withDestinationURL: root.appendingPathComponent("a.ttc"))
        let catalog = HBSystemFonts(directories: [root, root])
        XCTAssertEqual(catalog.files.map(\.lastPathComponent), ["a.ttc", "b.ttc", "m.ttc", "z.ttc"])
        let ids = catalog.matches("Helvetica")
        XCTAssertEqual(Set(ids.map { $0.instance.x }).count, 4)
        XCTAssertEqual(ids, ids.sorted { lhs, rhs in
            (lhs.instance.x, lhs.instance.y) < (rhs.instance.x, rhs.instance.y)
        })
    }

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
        try Data().write(to: file)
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
