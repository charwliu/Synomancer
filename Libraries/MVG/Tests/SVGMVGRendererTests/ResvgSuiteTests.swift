import CoreText
import Foundation
import GraphicsCore
import ImageIO
import Metal
import MVG
import SVG
import SVGSystemRenderer
import SVGMVGRenderer
import XCTest

/// External fixtures only. Tests/run-resvg.py pins, validates and selects the inputs.
@MainActor
final class ResvgSuiteTests: XCTestCase {
    private struct Selection: Decodable {
        let root: String
        let cases: [String]
        let survey: Bool
    }

    private struct Result: Encodable {
        let name: String
        let backend: String
        let status: String
        var mean: Double?
        var outliers: Double?
        var detail: String?
        var meanOnWhite: Double?
        var outliersOnWhite: Double?
    }

    private func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
    }

    private func compare(_ bytes: [UInt8], reference: CGContext, name: String, backend: String) -> Result {
        let expected = reference.data!.assumingMemoryBound(to: UInt8.self)
        var sum = 0, outliers = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            var peak = 0
            for channel in i..<(i + 4) {
                let delta = abs(Int(bytes[channel]) - Int(expected[channel]))
                sum += delta
                peak = max(peak, delta)
            }
            if peak > 32 { outliers += 1 }
        }
        let mean = Double(sum) / Double(bytes.count)
        let fraction = Double(outliers * 4) / Double(bytes.count)
        var result = Result(name: name, backend: backend, status: mean < 3 && fraction < 0.055 ? "match" : "difference",
                            mean: mean, outliers: fraction)
        // Diagnose matte differences without replacing the raw RGBA verdict.
        if result.status == "difference" {
            var whiteSum = 0, whiteOutliers = 0
            for i in stride(from: 0, to: bytes.count, by: 4) {
                let alphaDelta = Int(bytes[i + 3]) - Int(expected[i + 3])
                var peak = 0
                for channel in i..<(i + 3) {
                    // Both inputs are premultiplied. Composited alpha is 255.
                    let delta = abs(Int(bytes[channel]) - Int(expected[channel]) - alphaDelta)
                    whiteSum += delta
                    peak = max(peak, delta)
                }
                if peak > 32 { whiteOutliers += 1 }
            }
            result.meanOnWhite = Double(whiteSum) / Double(bytes.count)
            result.outliersOnWhite = Double(whiteOutliers * 4) / Double(bytes.count)
        }
        return result
    }

    private func check(_ name: String, root: URL, resources: [String: SVGResource],
                       renderer: MVGRenderer) async throws -> [Result] {
        let url = root.appendingPathComponent("tests/" + name)
        let data = try Data(contentsOf: url)
        let png = url.deletingPathExtension().appendingPathExtension("png")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(png as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let w = image.width, h = image.height
        let reference = try bitmap(w, h)
        reference.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        reference.flush()

        var stage = "parse"
        let scene: SVGScene
        do {
            let doc = try SVGDocument(data: data, source: "tests/" + name, limits: SVGLimits())
            stage = "scene"
            scene = try doc.scene(resources: resources, text: SVGCoreTextProvider())
        } catch {
            try Task.checkCancellation()
            return ["system", "metal"].map { Result(name: name, backend: $0, status: stage, detail: String(describing: error)) }
        }

        let sx = Double(w) / scene.bounds.size.width, sy = Double(h) / scene.bounds.size.height
        var results = [Result]()
        let ctx = try bitmap(w, h)
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: sx, y: -sy)
        do {
            try SVGSystemRenderer.draw(scene, in: ctx)
            ctx.flush()
            results.append(compare(Array(UnsafeRawBufferPointer(start: ctx.data!, count: w * h * 4)),
                                   reference: reference, name: name, backend: "system"))
        } catch {
            try Task.checkCancellation()
            results.append(Result(name: name, backend: "system", status: "draw", detail: String(describing: error)))
        }
        stage = "record"
        do {
            let list = try SVGRecorder.record(scene)
            stage = "compile"
            let compiled = try await renderer.compile(list)
            stage = "render"
            let request = try RenderRequest(pageToPixels: .init(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0),
                                            region: .init(x: 0, y: 0, width: w, height: h))
            let tile = try await renderer.render(compiled, request: request)
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            bytes.withUnsafeMutableBytes {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            for i in stride(from: 0, to: bytes.count, by: 4) { bytes.swapAt(i, i + 2) }
            results.append(compare(bytes, reference: reference, name: name, backend: "metal"))
        } catch {
            try Task.checkCancellation()
            results.append(Result(name: name, backend: "metal", status: stage, detail: String(describing: error)))
        }
        return results
    }

    func testReferenceImages() async throws {
        guard let path = ProcessInfo.processInfo.environment["MVG_RESVG_MANIFEST"] else {
            throw XCTSkip("External resvg suite requires Tests/run-resvg.py")
        }
        let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertFalse(selection.cases.isEmpty)
        let root = URL(fileURLWithPath: selection.root)
        let fm = FileManager.default
        var resources = [String: SVGResource]()
        for file in try fm.contentsOfDirectory(at: root.appendingPathComponent("resources"), includingPropertiesForKeys: nil) {
            resources["resources/" + file.lastPathComponent] = SVGResource(bytes: try Data(contentsOf: file), revision: "pinned")
        }
        var registered = [URL]()
        defer { for font in registered { CTFontManagerUnregisterFontsForURL(font as CFURL, .process, nil) } }
        for font in try fm.contentsOfDirectory(at: root.appendingPathComponent("fonts"), includingPropertiesForKeys: nil)
            where font.pathExtension == "ttf" {
            if CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil) { registered.append(font) }
            else { print("RESVG_FONT_UNAVAILABLE " + font.lastPathComponent) }
        }
        let renderer = try MVGRenderer()
        for name in selection.cases {
            try Task.checkCancellation()
            let rows = try await check(name, root: root, resources: resources, renderer: renderer)
            for row in rows {
                let json = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
                FileHandle.standardOutput.write(Data(("RESVG_RESULT " + json + "\n").utf8))
                if !selection.survey { XCTAssertEqual(row.status, "match", json) }
            }
            await renderer.trim()
        }
    }
}
