import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreHB
import Metal
import MVG
import SVG
import SVGRenderer
import SVGHBText
import MVGCG
import XCTest

@MainActor
final class NotoSerifCJKTests: XCTestCase {
    func testRegionalFacesAndVariableWeights() async throws {
        guard let path = ProcessInfo.processInfo.environment["MVG_NOTO_SERIF_CJK_VF"] else {
            throw XCTSkip("Set MVG_NOTO_SERIF_CJK_VF to the official NotoSerifCJK-VF.otf.ttc")
        }
        let url = URL(fileURLWithPath: path)
        let fonts = try HBFonts(files: [url])
        XCTAssertEqual(fonts.fonts.count, 5)
        // The collection orders its faces JP, KR, SC, TC, HK.
        let cases: [(language: String, suffix: String, index: UInt64)] = [
            ("zh-Hans", "SC", 2), ("zh-Hant", "TC", 3), ("zh-Hant-HK", "HK", 4),
            ("ja", "JP", 0), ("ko", "KR", 1)
        ]
        let text = "刃直海角骨入"
        let indexMap = TextIndexMap(text)
        let range = try indexMap.range(0..<text.utf8.count, in: .utf8)
        let weights = [200, 550, 900]
        for sample in cases {
            let blob = try fonts.shape(range, request: FontRequest(
                descriptor: .init(families: ["serif"], weight: 200),
                size: 32, style: .normal, language: sample.language, script: nil,
                features: FontFeatures([:]), orientation: .horizontal))
            let face = try XCTUnwrap(blob.runs.first?.font)
            XCTAssertEqual(face.instance.y, sample.index, sample.language)
            XCTAssertTrue(blob.runs.allSatisfy { $0.font == face })
            XCTAssertTrue(blob.runs.flatMap(\.glyphs).allSatisfy { $0.id.value != 0 })
        }

        let provider = try SVGHarfBuzzProvider(fontFiles: [url])
        let width = 630, height = 250
        let cellWidth = width / weights.count, cellHeight = height / cases.count
        func scene(explicitFamily: Bool) throws -> SVGScene {
            var elements: [String] = []
            for (row, sample) in cases.enumerated() {
                let family = explicitFamily ? "Noto Serif CJK \(sample.suffix)" : "serif"
                for (column, weight) in weights.enumerated() {
                    elements.append("""
                      <text x="\(column * cellWidth + 6)" y="\(row * cellHeight + 37)"
                            xml:lang="\(sample.language)" font-size="30" font-family="\(family)"
                            style="font-variation-settings: 'wght' \(weight)">\(text)</text>
                      """)
                }
            }
            let xml = "<svg width='\(width)' height='\(height)'>\(elements.joined())</svg>"
            return try SVGDocument(data: Data(xml.utf8), source: "noto-serif-cjk.svg", limits: SVGLimits()).scene(text: provider)
        }

        let automatic = try scene(explicitFamily: false)
        let explicit = try scene(explicitFamily: true)
        func exportPixels(_ scene: SVGScene) throws -> [UInt8] {
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            try SVGMetalCanvas.draw(scene, in: context)
            let data = try XCTUnwrap(context.data)
            return Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
        }

        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity,
                                        region: PixelRegion(x: 0, y: 0, width: width, height: height))
        func metalPixels(_ scene: SVGScene) async throws -> [UInt8] {
            let compiled = try await renderer.compile(SVGRecorder.record(scene))
            let output = try await renderer.render(compiled, request: request)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            pixels.withUnsafeMutableBytes {
                output.texture.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return pixels
        }

        let bitmapExport = try exportPixels(automatic)
        let metal = try await metalPixels(automatic)
        XCTAssertTrue(bitmapExport == (try exportPixels(explicit)), "Bitmap automatic fallback differs from explicit families")
        let explicitMetal = try await metalPixels(explicit)
        XCTAssertTrue(metal == explicitMetal, "Metal automatic fallback differs from explicit families")

        func coverage(_ pixels: [UInt8], row: Int) -> [Int] {
            weights.indices.map { column in
                var sum = 0
                for y in row * cellHeight..<(row + 1) * cellHeight {
                    for x in column * cellWidth..<(column + 1) * cellWidth {
                        sum += Int(pixels[(y * width + x) * 4 + 3])
                    }
                }
                return sum
            }
        }
        for (row, sample) in cases.enumerated() {
            let systemAlpha = coverage(bitmapExport, row: row)
            let metalAlpha = coverage(metal, row: row)
            for sums in [systemAlpha, metalAlpha] {
                XCTAssertGreaterThan(sums[0], 0, sample.language)
                XCTAssertLessThan(sums[0], sums[1], sample.language)
                XCTAssertLessThan(sums[1], sums[2], sample.language)
            }
            print("NOTO_SERIF_CJK \(sample.language) face=\(sample.index) weights=\(weights) bitmapExport=\(systemAlpha) metal=\(metalAlpha)")
        }
    }
}
