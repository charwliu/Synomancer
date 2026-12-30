import Foundation
import Metal
import ImageIO
import GraphicsCore
@_spi(Rendering) import enum GraphicsCore.GaussianKernel
import GraphicsCoreHB
import SVG
import SVGHBText
import MVGCG
import SVGRenderer
import XCTest
@testable import MVG

@MainActor
final class ComparisonTests: XCTestCase {
    // A 3 × 3 synthetic PNG with distinct colors and alpha in both axes.
    private static let samplingPNG = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAADCAYAAABWKLW/AAAAJklEQVR4nGP4z8DQwPCf4QADw///YMQABEAqASTg8P///wVAEQUARaMRkj+lnKUAAAAASUVORK5CYII="

    private func scene(_ xml: String, limits: SVGLimits? = nil, provider: any SVGTextProvider = SVGHarfBuzzProvider()) throws -> SVGScene {
        let doc = try SVGDocument(data: Data(xml.utf8), source: "fixture.svg", limits: limits ?? SVGLimits())
        return try doc.scene(text: provider)
    }

    private func variableFont() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "TriangleVariable", withExtension: "ttf",
                                        subdirectory: "Fixtures"))
    }

    func testHarfBuzzVariableFontInstances() throws {
        let fonts = try HBFonts(files: [variableFont()])
        let family = "GC Test Triangle"
        let source = TextIndexMap("A")
        let range = try source.range(0..<1, in: .utf8)
        func shape(weight: Double = 400, width: Double = 1, style: FontStyle = .normal,
                   face: String? = nil, axes: [String: Double] = [:]) throws -> TextBlob {
            try fonts.shape(range, request: FontRequest(
                descriptor: .init(families: [family], face: face, weight: weight, width: width, variations: axes),
                size: 20, style: style, language: nil, script: nil,
                features: FontFeatures([:]), orientation: .horizontal))
        }
        func advance(_ blob: TextBlob) throws -> Double {
            try XCTUnwrap(blob.runs.first?.glyphs.first).advance.x
        }
        func outline(_ blob: TextBlob) throws -> [PathElement2D] {
            let run = try XCTUnwrap(blob.runs.first)
            let glyph = try XCTUnwrap(run.glyphs.first)
            return try XCTUnwrap(blob.fonts.outline(glyph.id, in: run.font))
        }
        let regular = try shape()
        let heavy = try shape(weight: 800)
        let midpoint = try shape(weight: 800, axes: ["wght": 600])
        let named = try shape(face: "TriangleGraphicsCore-Heavy")
        let subfamily = try shape(face: "Heavy")
        let clamped = try shape(axes: ["wght": 10_000])
        let defaultAxis = try shape(weight: 800, axes: ["wght": 400])
        let regularRun = try XCTUnwrap(regular.runs.first)
        let heavyRun = try XCTUnwrap(heavy.runs.first)
        XCTAssertEqual(regularRun.font.scope, heavyRun.font.scope)
        XCTAssertNotEqual(regularRun.font, heavyRun.font)
        XCTAssertEqual(try advance(heavy), 16, accuracy: 0.001)
        XCTAssertEqual(try advance(regular), 8, accuracy: 0.001)
        XCTAssertEqual(try advance(midpoint), 12, accuracy: 0.001)
        XCTAssertEqual(try advance(named), 16, accuracy: 0.001)
        XCTAssertEqual(try advance(subfamily), 16, accuracy: 0.001)
        XCTAssertEqual(try advance(clamped), 16, accuracy: 0.001)
        XCTAssertEqual(defaultAxis.runs.first?.font, regularRun.font)
        XCTAssertNotEqual(try outline(regular), try outline(heavy))
        XCTAssertEqual(try regular.fonts.face(regularRun.font).metrics.ascent, 0.8, accuracy: 0.001)
        XCTAssertEqual(try heavy.fonts.face(heavyRun.font).metrics.ascent, 0.9, accuracy: 0.001)

        let narrow = try shape(width: 0.75)
        let slantedNarrow = try shape(width: 0.75, style: .oblique(degrees: 20))
        let multidimensional = try shape(face: "Narrow Slanted")
        XCTAssertEqual(try advance(narrow), 6, accuracy: 0.001)
        XCTAssertEqual(try advance(multidimensional), 6, accuracy: 0.001)
        XCTAssertEqual(try outline(multidimensional), try outline(slantedNarrow))
        XCTAssertNotEqual(try outline(multidimensional), try outline(narrow))
        XCTAssertNotEqual(try outline(shape(style: .italic)), try outline(regular))
        let override = try shape(face: "TriangleGraphicsCore-NarrowSlanted", axes: ["wdth": 125])
        XCTAssertEqual(try advance(override), 10, accuracy: 0.001)
        XCTAssertEqual(try outline(override), try outline(shape(width: 1.25, style: .oblique(degrees: 20))))
        XCTAssertEqual(try advance(shape(width: 1.25, axes: ["wdth": 50, "TEST": 20])), 6, accuracy: 0.001)
    }

    func testHarfBuzzVariableAxesPreserveStaticFallback() throws {
        let file = try XCTUnwrap(HBSystemFonts.shared.files.first {
            $0.deletingPathExtension().lastPathComponent.lowercased() == "helvetica"
        })
        let fonts = try HBFonts(files: [variableFont(), file])
        let source = TextIndexMap("AΩ")
        let range = try source.range(0..<source.text.utf8.count, in: .utf8)
        func shape(axes: [String: Double]) throws -> TextBlob {
            try fonts.shape(range, request: FontRequest(
                descriptor: .init(families: ["GC Test Triangle", "Helvetica"], variations: axes),
                size: 20, style: .normal, language: nil, script: nil,
                features: FontFeatures([:]), orientation: .horizontal))
        }
        let normal = try shape(axes: [:])
        let varied = try shape(axes: ["wght": 800, "wdth": 75])
        XCTAssertEqual(normal.runs.count, 2)
        XCTAssertEqual(varied.runs.count, 2)
        XCTAssertNotEqual(normal.runs.first?.font, varied.runs.first?.font)
        XCTAssertEqual(normal.runs.last?.font, varied.runs.last?.font)
        XCTAssertEqual(normal.runs.last?.glyphs.first?.advance, varied.runs.last?.glyphs.first?.advance)
    }

    func testUprightGlyphsWithoutVerticalMetricsUseEmCells() throws {
        let provider = try SVGHarfBuzzProvider(fontFiles: [variableFont()])
        let drawing = try scene("""
        <svg width="120" height="160" font-family="GC Test Triangle" font-size="40">
          <text writing-mode="tb" glyph-orientation-vertical="0" x="60" y="8"
                font-variation-settings="'wght' 800">AAA</text>
        </svg>
        """, provider: provider)
        let runs = drawing.commands.compactMap { command -> SVGTextLayout? in
            if case let .glyphs(layout, _) = command { return layout }
            return nil
        }.flatMap { $0.text.runs }
        let glyphs = runs.flatMap(\.glyphs)
        XCTAssertEqual(glyphs.map(\.advance.y), [40, 40, 40])
        let origins = runs.map { $0.runToUser.ty + $0.glyphs[0].position.y }
        XCTAssertEqual(zip(origins.dropFirst(), origins).map { $0 - $1 }, [40, 40])
    }

    func testHarfBuzzVariationSVGBitmapAndMetal() async throws {
        let data = Data("""
            <svg width="144" height="60" font-size="40">
              <g font-family="GC Test Triangle">
                <text x="2" y="44" font-stretch="narrower" font-variation-settings="invalid">A</text>
                <text x="30" y="44" font-variation-settings="'wght' 800">A</text>
                <text x="106" y="44" font-stretch="75%">A</text>
              </g>
              <text x="68" y="44" font-family="Missing, TriangleGraphicsCore-Heavy">A</text>
            </svg>
            """.utf8)
        let document = try SVGDocument(data: data, source: "axis-variation.svg", limits: SVGLimits())
        let provider = try SVGHarfBuzzProvider(fontFiles: [variableFont()])
        let scene = try document.scene(text: provider)
        let bytes = try await compare(scene, label: "harfbuzz-variable-font", tolerance: 1)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[4 * (144 * y + x) + 3] }
        XCTAssertGreaterThan(alpha(9, 41), 200)
        XCTAssertEqual(alpha(24, 41), 0)
        XCTAssertGreaterThan(alpha(53, 41), 200)
        XCTAssertGreaterThan(alpha(91, 41), 200)
        XCTAssertGreaterThan(alpha(113, 41), 200)
        XCTAssertEqual(alpha(120, 41), 0)
    }

    private func bitmapPixels(_ scene: SVGScene, _ w: Int, _ h: Int,
                        transform: CGAffineTransform = .identity) throws -> [UInt8] {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(transform)
        try SVGMetalCanvas.draw(scene, in: ctx)
        ctx.flush()
        return Array(UnsafeRawBufferPointer(start: ctx.data, count: w * h * 4))
    }

    private func nowMS() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

    func testParis30k() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let file = env["MVG_PARIS"] else { throw XCTSkip("Set MVG_PARIS to paris-30k.svg") }
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let start = nowMS()
        let doc = try SVGDocument(data: data, source: "paris-30k.svg",
                                  limits: SVGLimits(inputBytes: 24 << 20, visits: 250_000, pathElements: 2_000_000))
        let parsed = nowMS()
        print("Paris bytes=\(data.count) parseMS=\(parsed-start)")
        let sceneStart = nowMS()
        let scene = try doc.scene(viewport: .init(width: 1096, height: 1060))
        print("Paris sceneMS=\(nowMS()-sceneStart)")
        let rgba = try await compare(scene, label: "paris", benchmark: true)
        if let path = env["MVG_PARIS_PNG"] {
            let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
            let image = try XCTUnwrap(CGImage(width: 1096, height: 1060, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: 1096 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }
    }

    private func compare(_ scene: SVGScene, label: String, tolerance: Double = 3, benchmark: Bool = false,
                         replayRegions: [PixelRegion]? = nil) async throws -> [UInt8] {
        let w = Int(scene.bounds.size.width), h = Int(scene.bounds.size.height)
        let start = nowMS()
        let list = try SVGRecorder.record(scene)
        if benchmark {
            XCTAssertEqual(list.commandCount, 50_690)
            print("Paris commands=\(list.commandCount) recordMS=\(nowMS()-start)")
        }
        let renderer = try MVGRenderer()
        let canvas = try PixelRegion(x: 0, y: 0, width: w, height: h)
        let sys = nowMS()
        let expected = try bitmapPixels(scene, w, h)
        let compileStart = nowMS()
        if benchmark { print("Paris bitmapMS=\(compileStart-sys)") }
        var full: [UInt8] = []
        let compiled = try await renderer.compile(list)
        if benchmark { print("Paris compileMS=\(nowMS()-compileStart)") }
        let regions = try replayRegions ?? [PixelRegion(x: w/4, y: h/4, width: w/2, height: h/2)]
        for region in [canvas] + regions {
            let request = try RenderRequest(pageToPixels: .identity, region: region)
            let first = nowMS()
            let output: RenderedTile
            if benchmark {
                let prepared = try await renderer.prepare(compiled, request: request)
                let ready = nowMS()
                let streams = prepared.work.plan.batches.map { $0.encoding }
                let used = streams.reduce(0) { $0 + $1.points.count * 4 }
                let reserved = streams.reduce(0) { $0 + $1.points.storageBytes }
                output = try await renderer.submit(prepared).result()
                let elapsed = nowMS() - first
                let usage = await renderer.usage()
                print("Paris prepareMS=\(ready-first) peakGPU=\(usage.peakGPUBytes) peakCPU=\(usage.peakCPUBytes)")
                print("Paris pointBytes=\(used) reserved=\(reserved) planBytes=\(prepared.work.plan.storageBytes)")
                var submits = [Double]()
                for _ in 0..<10 {
                    let t = nowMS()
                    _ = try await renderer.submit(prepared).result()
                    submits.append(nowMS() - t)
                }
                print("Paris submitMS=\(submits.sorted())")
                var cached = [Double]()
                for _ in 0..<10 {
                    let t = nowMS()
                    _ = try await renderer.render(compiled, request: request)
                    cached.append(nowMS() - t)
                }
                print("Paris cachedMS=\(cached.sorted())")
                var samples = [Double]()
                for _ in 0..<10 {
                    // Measure recomputation separately, even on identical requests.
                    await renderer.evictVectorPreparation()
                    let t = nowMS()
                    _ = try await renderer.render(compiled, request: request)
                    samples.append(nowMS() - t)
                }
                samples.sort()
                print("Paris width=\(region.width) firstMS=\(elapsed) warmMS=\(samples)")
            } else {
                output = try await renderer.render(compiled, request: request)
            }
            let texture = output.texture
            XCTAssertEqual(texture.pixelFormat, .bgra8Unorm)
            XCTAssertEqual(texture.width, region.width)
            XCTAssertEqual(texture.height, region.height)
            var bytes = [UInt8](repeating: 0, count: region.width * region.height * 4)
            bytes.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                    from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
            }
            var error = 0, mismatched = 0, tileError = 0
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let i = 4 * (y * region.width + x)
                    let j = 4 * ((region.y + y) * w + region.x + x)
                    bytes.swapAt(i, i + 2) // Compare BGRA and Core Graphics RGBA in the same order.
                    var peak = 0
                    for k in 0..<4 {
                        let d = abs(Int(bytes[i+k]) - Int(expected[j+k]))
                        peak = max(peak, d)
                        error += d
                        if !full.isEmpty { tileError += abs(Int(bytes[i+k]) - Int(full[j+k])) }
                    }
                    if peak > 32 { mismatched += 1 }
                }
            }
            let mean = Double(error) / Double(bytes.count)
            let fraction = Double(mismatched * 4) / Double(bytes.count)
            let seam = Double(tileError) / Double(bytes.count)
            print("SVG-Metal \(label) \(region) mean=\(mean) outliers=\(fraction) tileMean=\(seam)")
            XCTAssertLessThan(mean, tolerance)
            XCTAssertLessThan(fraction, 0.055)
            if !full.isEmpty { XCTAssertEqual(tileError, 0, "\(label) \(region)") }
            if full.isEmpty { full = bytes }
        }
        if benchmark { try await stressMap(list, canvas: canvas) }
        return full
    }

    private func stressMap(_ list: DisplayList, canvas: PixelRegion) async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let budget = try MVGBudget(cpuBytes: 96 << 20, gpuBytes: 512 << 20, inFlight: 3)
        let renderer = try MVGRenderer(device: device, budget: budget)
        func drawViews() async throws {
            let compiled = try await renderer.compile(list)
            try await withThrowingTaskGroup(of: Void.self) { group in
                for offset in [0, 32, 64] {
                    let region = try PixelRegion(x: offset, y: offset, width: canvas.width / 2, height: canvas.height / 2)
                    let request = try RenderRequest(pageToPixels: .identity, region: region)
                    group.addTask {
                        let tile = try await renderer.render(compiled, request: request)
                        XCTAssertEqual(tile.region, region)
                    }
                }
                try await group.waitForAll()
            }
        }
        try await drawViews()
        await renderer.trim()
        let usage = await renderer.usage()
        print("Paris views=3 peakCPU=\(usage.peakCPUBytes) peakGPU=\(usage.peakGPUBytes) remainingCPU=\(usage.cpuBytes) remainingGPU=\(usage.gpuBytes)")
        XCTAssertLessThanOrEqual(usage.peakCPUBytes, budget.cpuBytes)
        XCTAssertLessThanOrEqual(usage.peakGPUBytes, budget.gpuBytes)
        XCTAssertEqual(usage.inFlight, 0)
        XCTAssertEqual(usage.cpuBytes, 0)
        XCTAssertEqual(usage.gpuBytes, 0)
    }

    func testSharedViewportAndDecoration() async throws {
        let s = try scene("""
          <svg width="160" height="96">
            <svg x="10" y="20" width="60" height="20" viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice">
              <rect width="10" height="10" fill="blue"/>
            </svg>
            <text x="20" y="70" font-size="22" text-decoration="underline wavy red"
                  text-decoration-thickness="2px" text-underline-offset="8px">Sample</text>
          </svg>
          """)
        let pixels = try await compare(s, label: "shared-viewport")
        XCTAssertEqual(pixels[(10 * 160 + 40) * 4 + 3], 0)
        XCTAssertEqual(pixels[(30 * 160 + 40) * 4 + 2], 255)
        XCTAssertTrue((20..<80).contains { pixels[(78 * 160 + $0) * 4] > 100 })
    }

    func testScene() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Scene", withExtension: "svg", subdirectory: "Fixtures"))
        let s = try scene(String(contentsOf: url, encoding: .utf8))
        let output = try await compare(s, label: "scene")
        XCTAssertGreaterThan(output[4 * (10 * 128 + 2)], 235)
        XCTAssertEqual(Double(output[4 * (70 * 128 + 40) + 2]), 128, accuracy: 2)
        XCTAssertEqual(output[4 * (50 * 128 + 5) + 3], 0)
    }

    func testPatternAndImage() async throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 8, width: 16, height: 8))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let s = try scene("""
          <svg width="64" height="32">
            <defs><pattern id="p" width="16" height="16" patternUnits="userSpaceOnUse">
              <rect width="8" height="16" fill="blue"/>
            </pattern></defs>
            <rect width="32" height="32" fill="url(#p)"/>
            <image x="32" width="32" height="32" href="data:image/png;base64,\((data as Data).base64EncodedString())"/>
          </svg>
          """)
        let output = try await compare(s, label: "images")
        XCTAssertEqual(output[4 * (4 * 64 + 18) + 2], 255)
        XCTAssertEqual(output[4 * (4 * 64 + 40)], 255)
        XCTAssertEqual(output[4 * (24 * 64 + 40) + 3], 0)
    }

    func testFillContinuesFromClosedSubpathOrigin() async throws {
        let actual = try scene("""
        <svg width="200" height="200">
          <path fill="green" d="M10 10 L10 20 L20 10 z l90 90 l20 0"/>
        </svg>
        """)
        let expected = try scene("""
        <svg width="200" height="200">
          <path fill="green" d="M10 10 L10 20 L20 10 Z M10 10 L100 100 L120 100"/>
        </svg>
        """)
        let exportActual = try bitmapPixels(actual, 200, 200)
        let exportExpected = try bitmapPixels(expected, 200, 200)
        XCTAssertEqual(exportActual[(10 * 200 + 12) * 4 + 3], 255)
        XCTAssertEqual(exportActual[(11 * 200 + 19) * 4 + 3], 0)
        XCTAssertTrue(exportActual == exportExpected)
        let metalActual = try await compare(actual, label: "fill-after-close")
        let metalExpected = try await compare(expected, label: "fill-explicit-subpaths")
        XCTAssertTrue(metalActual == metalExpected)
    }

    private static let samplingTexels: [[UInt8]] = [
        [128, 0, 0, 128], [0, 192, 0, 192], [0, 0, 255, 255],
        [255, 255, 0, 255], [0, 0, 0, 0], [96, 0, 96, 96],
        [0, 64, 64, 64], [160, 160, 160, 160], [32, 0, 0, 32],
    ]

    private static let twoByTwoBitmap = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP4z8DQwPAfCBkY/oMBAELWCXg0hCrKAAAAAElFTkSuQmCC"

    func testNearestImageTexelBoundaries() async throws {
        let texels: [[UInt8]] = [
            [128, 0, 0, 128], [0, 255, 0, 255],
            [0, 0, 255, 255], [255, 255, 255, 255]
        ]
        // Replicate each texel 7×7. The source quadrants stay identical,
        // but 17/14 and 31/14 are not exactly representable in binary.
        var pixels = [UInt8]()
        for y in 0..<14 {
            for x in 0..<14 { pixels += texels[(y / 7) * 2 + x / 7] }
        }
        let png = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(width: 14, height: 14, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 56, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let replicated = "data:image/png;base64," + png.base64EncodedString(options: [])
        // The middle row and column are equidistant. Choose the first texel.
        // Include a crop crossing both boundaries and a one-pixel reduction.
        for size in [1, 3, 5, 7, 9, 11, 17, 31] {
            let bitmap = size > 11 ? replicated : Self.twoByTwoBitmap
            var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
            for y in 0..<size {
                for x in 0..<size {
                    let index = (y > size / 2 ? 2 : 0) + (x > size / 2 ? 1 : 0)
                    let start = ((8 + y) * 48 + 8 + x) * 4
                    expected[start..<(start + 4)] = texels[index][...]
                }
            }
            let frame = "x='8' y='8' width='\(size)' height='\(size)' image-rendering='crisp-edges'"
            try await checkImagePlacement(frame, bitmap: bitmap, expected: expected)
        }
    }

    func testFractionalNearestImageCoverage() async throws {
        // Pixel centers select a single texel. Only the outer edges
        // attenuate its premultiplied channels, including alpha.
        for shift in [0.25, 0.5, 0.75] {
            let indices = shift < 0.5 ? [0, 1, 2, 2] : [0, 0, 1, 2]
            let coverage = [1 - shift, 1, 1, shift]
            var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
            for y in 0..<4 {
                for x in 0..<4 {
                    let texel = Self.samplingTexels[indices[y] * 3 + indices[x]]
                    let start = ((8 + y) * 48 + 8 + x) * 4
                    for channel in texel.indices {
                        expected[start + channel] = UInt8((Double(texel[channel]) * coverage[x] * coverage[y]).rounded())
                    }
                }
            }
            for hint in ["crisp-edges", "optimizeSpeed"] {
                let frame = "x='\(8 + shift)' y='\(8 + shift)' width='3' height='3' image-rendering='\(hint)'"
                try await checkImagePlacement(frame, bitmap: "data:image/png;base64,\(Self.samplingPNG)", expected: expected)
            }
        }
    }

    func testNearestImagesSamplePixelCenters() async throws {
        let texels = Self.samplingTexels
        let clear: [UInt8] = [0, 0, 0, 0]
        let axisOrigin = 8
        let cases = [
            ("optimizeSpeed", 3, false), ("optimizeSpeed", 12, false), ("optimizeSpeed", 23, false),
            ("crisp-edges", 23, false), ("crisp-edges", 23, true),
        ]
        for (hint, extent, mirrored) in cases {
            let frame = "x=\"8\" y=\"8\" width=\"\(extent)\" height=\"\(extent)\""
            let sampling = """
            image-rendering=" \(hint) " href="data:image/png;base64,\(Self.samplingPNG)"
            """
            func imageColumn(_ x: Int) -> Int { mirrored ? 39 - x : x }
            let expected = (0..<40 * 40).flatMap { pixel in
                let x = imageColumn(pixel % 40) - axisOrigin, y = pixel / 40 - axisOrigin
                guard (0..<extent).contains(x), (0..<extent).contains(y) else { return clear }
                // Map (x + 0.5, y + 0.5) to the 3 × 3 source grid.
                let column = (2 * x + 1) * 3 / (2 * extent)
                let row = (2 * y + 1) * 3 / (2 * extent)
                return texels[row * 3 + column]
            }
            let image = "<image \(frame) \(sampling)/>"
            let filter = """
            <defs>
              <filter id="f" filterUnits="userSpaceOnUse" \(frame)>
                <feImage \(frame) \(sampling)/>
              </filter>
            </defs>
            <rect \(frame) filter="url(#f)"/>
            """
            for (name, content) in [("image", image), ("feImage", filter)] {
                let label = "\(hint)-\(name)-\(extent)" + (mirrored ? "-mirrored" : "")
                let body = mirrored ? #"<g transform="translate(40 0) scale(-1 1)">\#(content)</g>"# : content
                let imageScene = try scene("<svg width=\"40\" height=\"40\">\(body)</svg>")
                let exportActual = try bitmapPixels(imageScene, 40, 40)
                XCTAssertTrue(exportActual == expected, label)
                let region = try PixelRegion(x: 13, y: 11, width: 15, height: 17)
                let metalActual = try await compare(imageScene, label: label, replayRegions: [region])
                if extent == 23 {
                    let samples = [(23, 12), (12, 23), (23, 23)]
                    let alpha = samples.map { metalActual[($0.1 * 40 + imageColumn($0.0)) * 4 + 3] }
                    XCTAssertEqual(alpha, [255, 64, 32], label)
                }
                XCTAssertTrue(metalActual == expected, label)
            }
        }
    }

    func testImageRenderingUsesCascadeAndInstanceStyle() async throws {
        let frame = #"x="8" y="8" width="23" height="23""#
        let asset = #"\#(frame) href="data:image/png;base64,\#(Self.samplingPNG)""#
        let actual = try scene("""
        <svg width="120" height="80">
          <style>.nearest { image-rendering: CrIsP-EdGeS; image-rendering: invalid }</style>
          <defs>
            <image id="shared" \(asset)/>
            <filter id="f" filterUnits="userSpaceOnUse" class="nearest" \(frame)>
              <feImage style="image-rendering: inherit" \(asset)/>
            </filter>
          </defs>
          <g class="nearest"><image \(asset)/></g>
          <g transform="translate(40 0)"><rect \(frame) filter="url(#f)"/></g>
          <g transform="translate(80 0)">
            <image image-rendering="optimizeQuality" style="image-rendering: optimizeSpeed" \(asset)/>
          </g>
          <g class="nearest" transform="translate(0 40)">
            <use href="#shared"/>
            <use href="#shared" x="40" style="image-rendering: initial"/>
            <use href="#shared" x="80"/>
          </g>
        </svg>
        """)
        let nearest = #"<image image-rendering="optimizeSpeed" \#(asset)/>"#
        let expected = try scene("""
        <svg width="120" height="80">
          \(nearest)
          <g transform="translate(40 0)">\(nearest)</g>
          <g transform="translate(80 0)">\(nearest)</g>
          <g transform="translate(0 40)">\(nearest)</g>
          <g transform="translate(40 40)"><image \(asset)/></g>
          <g transform="translate(80 40)">\(nearest)</g>
        </svg>
        """)
        let exportActual = try bitmapPixels(actual, 120, 80)
        let exportExpected = try bitmapPixels(expected, 120, 80)
        XCTAssertTrue(exportActual == exportExpected)
        let metalActual = try await compare(actual, label: "image-rendering-css")
        let metalExpected = try await compare(expected, label: "image-rendering-attributes")
        XCTAssertTrue(metalActual == metalExpected)
        let nearestX = [23, 63, 103]
        for x in nearestX {
            XCTAssertEqual(exportActual[(12 * 120 + x) * 4 + 3], 255)
            XCTAssertEqual(metalActual[(12 * 120 + x) * 4 + 3], 255)
        }
        XCTAssertEqual(metalActual[(52 * 120 + 23) * 4 + 3], 255)
        XCTAssertLessThan(metalActual[(52 * 120 + 63) * 4 + 3], 255)
        XCTAssertEqual(metalActual[(52 * 120 + 103) * 4 + 3], 255)
    }

    func testEmbeddedSVGUsesImageAspectRatio() async throws {
        let source = """
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="10 20 20 20">
          <rect x="10" y="20" width="10" height="20" fill="red"/>
          <rect x="20" y="20" width="10" height="20" fill="blue"/>
        </svg>
        """
        let uri = "data:image/svg+xml;base64," + Data(source.utf8).base64EncodedString()
        let actual = try scene("""
        <svg width="96" height="48" xmlns="http://www.w3.org/2000/svg">
          <image x="4" y="4" width="40" height="40" href="\(uri)"/>
          <image x="52" y="4" width="40" height="40" href="\(uri)" preserveAspectRatio="none"/>
        </svg>
        """)
        // The image's default meet fits the intrinsic 40 × 20 shape at y = 14.
        // With none the 20 × 20 viewBox fills the entire 40 × 40 image.
        let expected = try scene("""
        <svg width="96" height="48" xmlns="http://www.w3.org/2000/svg">
          <rect x="4" y="14" width="20" height="20" fill="red"/>
          <rect x="24" y="14" width="20" height="20" fill="blue"/>
          <rect x="52" y="4" width="20" height="40" fill="red"/>
          <rect x="72" y="4" width="20" height="40" fill="blue"/>
        </svg>
        """)
        let exportActual = try bitmapPixels(actual, 96, 48)
        let exportExpected = try bitmapPixels(expected, 96, 48)
        XCTAssertTrue(exportActual == exportExpected)
        let metalActual = try await compare(actual, label: "embedded-svg-aspect-ratio")
        let metalExpected = try await compare(expected, label: "embedded-svg-explicit-rectangles")
        XCTAssertTrue(metalActual == metalExpected)

        let standalone = try bitmapPixels(scene(source), 40, 20)
        XCTAssertEqual(standalone[4 * (10 * 40 + 5) + 3], 0)
        XCTAssertEqual(standalone[4 * (10 * 40 + 15)], 255)
    }

    func testTiger() async throws {
        let url = ProcessInfo.processInfo.environment["MVG_TIGER"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.module.url(forResource: "tiger", withExtension: "svg", subdirectory: "Fixtures")
        guard let url else { throw XCTSkip("Supply tiger.svg via MVG_TIGER or Fixtures") }
        let s = try scene(String(contentsOf: url, encoding: .utf8))
        let output = try await compare(s, label: "tiger")
        let i = 4 * (130 * 495 + 400)
        XCTAssertEqual(Array(output[i..<i+4]), [204,114,38,255])
    }

    func testMaskAndTextPath() async throws {
        let s = try scene("""
          <svg width="128" height="64">
            <defs>
              <mask id="m"><rect x="12" width="40" height="24" fill="red"/></mask>
              <path id="p" d="M8 53 Q64 28 120 53"/>
            </defs>
            <rect width="64" height="24" fill="blue" mask="url(#m)"/>
            <text font-size="18"><textPath href="#p">Metal</textPath></text>
          </svg>
          """)
        let output = try await compare(s, label: "mask-text")
        XCTAssertEqual(output[4 * (8 * 128 + 4) + 3], 0)
        XCTAssertEqual(Double(output[4 * (8 * 128 + 16) + 3]), 54, accuracy: 2)
        XCTAssertTrue(output.suffix(128 * 32 * 4).contains { $0 > 128 })
    }

    func testTinyPatternUsesBoundedRecording() async throws {
        let pattern = try scene("""
          <svg width="64" height="64">
            <defs><pattern id="p" width="0.1" height="0.1" patternUnits="userSpaceOnUse">
              <rect width="1" height="1"/>
            </pattern></defs>
            <rect width="64" height="64" fill="url(#p)"/>
          </svg>
          """)
        XCTAssertEqual(try SVGRecorder.record(pattern).commandCount, 1)
        let pixels = try await compare(pattern, label: "tiny-pattern", replayRegions: [
            PixelRegion(x: 17, y: 19, width: 21, height: 24),
        ])
        XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 })
    }

    func testColorGlyphSizesIndependentOfOrder() async throws {
        let small = "<text x='2' y='18' font-size='12'>😀</text>"
        let large = "<text x='34' y='57' font-size='56'>😀</text>"
        let renderer = try MVGRenderer()
        let canvas = try PixelRegion(x: 0, y: 0, width: 128, height: 80)
        let request = try RenderRequest(pageToPixels: .identity, region: canvas)
        func render(_ body: String) async throws -> [UInt8] {
            let s = try scene("<svg width='128' height='80'>\(body)</svg>")
            let output = try await renderer.render(renderer.compile(SVGRecorder.record(s)), request: request)
            var bytes = [UInt8](repeating: 0, count: 128 * 80 * 4)
            bytes.withUnsafeMutableBytes {
                output.texture.getBytes($0.baseAddress!, bytesPerRow: 128 * 4,
                    from: MTLRegionMake2D(0, 0, 128, 80), mipmapLevel: 0)
            }
            return bytes
        }
        let a = try await render(small + large)
        let b = try await render(large + small)
        XCTAssertTrue(a.contains { $0 > 128 })
        XCTAssertTrue(a == b)
    }

    func testIgnoredGraphemeCoordinatePreservesTextPixels() async throws {
        func drawing(_ x: String, _ y: String) throws -> SVGScene {
            try scene("""
            <svg width="128" height="96">
              <text x="\(x)" y="\(y)" font-family="Times" font-size="36">ÅV</text>
            </svg>
            """)
        }
        let reference = try drawing("24", "80")
        let positioned = try drawing("24 100", "80 24")
        let baseline = try bitmapPixels(reference, 128, 96)
        XCTAssertTrue(baseline.contains { $0 != 0 })
        XCTAssertTrue(try baseline == bitmapPixels(positioned, 128, 96))
        let expected = try await compare(reference, label: "grapheme-reference")
        let actual = try await compare(positioned, label: "grapheme-coordinates")
        XCTAssertTrue(expected == actual)
    }

    func testEllipseDashStartsAtThreeOClock() async throws {
        let drawing = try scene("""
        <svg width="128" height="96">
          <g font-size="18" stroke-dasharray="1em 1000">
            <ellipse cx="60" cy="45" rx="28" ry="20" fill="none" stroke="green" stroke-width="4" font-size="32"/>
          </g>
        </svg>
        """)
        let rgba = try await compare(drawing, label: "ellipse-dash-start")
        func alpha(_ x: Int, _ y: Int) -> UInt8 { rgba[4 * (y * 128 + x) + 3] }
        XCTAssertGreaterThan(alpha(87, 49), 220)
        XCTAssertEqual(alpha(60, 25), 0)
        XCTAssertEqual(alpha(32, 45), 0)
        XCTAssertEqual(alpha(64, 65), 0)
    }

    func testTileRepeatsOffsetPixelsWithoutHalfCoveredSeams() async throws {
        let drawing = try scene("""
        <svg width="48" height="32">
          <filter id="tile" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
            <feFlood x="12" y="6" width="8" height="8" flood-color="lime" flood-opacity=".5"/>
            <feOffset dx="2.5" dy="-2.5" result="shifted"/>
            <feFlood flood-color="blue"/>
            <feTile in="shifted" x="3" y="3" width="34" height="19"/>
          </filter>
          <rect width="48" height="32" filter="url(#tile)"/>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "tile-offset-pixels")
        for y in 0..<32 {
            for x in 0..<48 {
                let inside = (3..<37).contains(x) && (3..<22).contains(y)
                let covered = inside && (x + 4) % 8 >= 3 && (y + 2) % 8 < 5
                let offset = (y * 48 + x) * 4 + 3
                XCTAssertEqual(Int(pixels[offset]), covered ? 128 : 0, accuracy: 1, "(\(x), \(y))")
            }
        }
    }

    func testOffsetAfterTilePreservesFractionalCoverage() async throws {
        let drawing = try scene("""
        <svg width="32" height="24">
          <filter id="tile" filterUnits="userSpaceOnUse" x="0" y="0" width="32" height="24">
            <feFlood x="4" y="4" width="8" height="8" flood-color="lime"/>
            <feTile x="4" y="4" width="16" height="8" result="tiles"/>
            <feOffset in="tiles" dx=".5" dy="-.5" x="0" y="0" width="32" height="24"/>
          </filter>
          <rect width="32" height="24" filter="url(#tile)"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "fractional-offset-after-tile", tolerance: 1)
        let bitmapExport = try bitmapPixels(drawing, 32, 24)
        let control = try scene(#"<svg width="32" height="24"><rect x="4.5" y="3.5" width="16" height="8" fill="lime"/></svg>"#)
        let expected = try self.bitmapPixels(control, 32, 24)
        for (backend, bytes) in [("bitmapExport", bitmapExport), ("Metal", metal)] {
            let maxError = zip(bytes, expected).map { abs(Int($0) - Int($1)) }.max()
            XCTAssertLessThanOrEqual(try XCTUnwrap(maxError), 1, backend)
            XCTAssertEqual(Int(bytes[(6 * 32 + 4) * 4 + 3]), 128, accuracy: 1, backend)
            XCTAssertEqual(Int(bytes[(6 * 32 + 20) * 4 + 3]), 128, accuracy: 1, backend)
        }
    }

    func testTransformOriginUsesFontAndLogicalViewportUnits() async throws {
        let drawing = try scene("""
        <svg width="120" height="80">
          <defs>
            <symbol id="glyph" width="120" height="80">
              <rect x="40" y="20" width="8" height="6" fill="green" transform="rotate(180)"
                    transform-origin="calc(1em + 10vw) 1em"/>
            </symbol>
          </defs>
          <use href="#glyph" font-size="24"/>
          <rect x="14" y="24" width="4" height="4" fill="blue" transform="rotate(180)"
                writing-mode="vertical-rl" transform-origin="25vi 25vb"/>
        </svg>
        """)
        // The origins are (36, 24) in the use instance and (20, 30)
        // for the vertical element in the 120 × 80 viewport.
        let control = try scene("""
        <svg width="120" height="80">
          <rect x="24" y="22" width="8" height="6" fill="green"/>
          <rect x="22" y="32" width="4" height="4" fill="blue"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "transform-origin-relative-units", tolerance: 1)
        let expected = try bitmapPixels(control, 120, 80)
        XCTAssertTrue(try bitmapPixels(drawing, 120, 80) == expected, "bitmapExport")
        XCTAssertTrue(metal == expected, "Metal")
        XCTAssertNotNil(drawing.hitTest(.init(x: 28, y: 25)))
        XCTAssertNotNil(drawing.hitTest(.init(x: 24, y: 34)))
    }

    func testZeroGapDashAtRectangleSeam() async throws {
        // stroke-dasharray/n-0.svg. With no phase every corner is a butt-cap
        // boundary. Half a dash later all four lie inside a run and have miters.
        for phase in [0, 20] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <rect x="40" y="40" width="120" height="120" fill="none" stroke="green"
                    stroke-width="20" stroke-dasharray="40 0" stroke-dashoffset="\(phase)"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "zero-gap-seam-\(phase)", replayRegions: [
                PixelRegion(x: 63, y: 67, width: 79, height: 74)
            ])
            // Integer boundaries: the union of four strips, plus the four
            // 25 × 25 exterior squares only for the continuous joins.
            var expected = [UInt8](repeating: 0, count: 500 * 500 * 4)
            for y in 75..<425 {
                for x in 75..<425 {
                    if (125..<375).contains(x) && (125..<375).contains(y) { continue }
                    if phase == 0 && !(100..<400).contains(x) && !(100..<400).contains(y) { continue }
                    let i = 4 * (500 * y + x)
                    expected[i + 1] = 128
                    expected[i + 3] = 255
                }
            }
            for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
                XCTAssertTrue(pixels == expected, "unexpected dash coverage at phase \(phase)")
            }
        }
    }

    func testCircularDashCoverage() async throws {
        // stroke-dashoffset/default.svg without the frame. Integrate an annulus
        // cut by radial butt caps, independently of the cubic path and dash expansion.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <circle cx="100" cy="100" r="70" fill="none" stroke="#39d"
                  stroke-width="10" stroke-dasharray="10 20"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "circle-dash", replayRegions: [
            PixelRegion(x: 247, y: 87, width: 210, height: 281)
        ])
        var peak = [Int](repeating: 0, count: 4)
        for y in 62..<438 {
            for x in 62..<438 {
                let dx = Double(x) - 250, dy = Double(y) - 250
                let radius = hypot(dx + 0.5, dy + 0.5)
                guard radius >= 161, radius <= 189 else { continue }
                var area = 0
                for j in 0..<32 {
                    for i in 0..<32 {
                        let u = dx + (Double(i) + 0.5) / 32, v = dy + (Double(j) + 0.5) / 32
                        let r = u*u + v*v
                        guard r >= 162.5 * 162.5, r <= 187.5 * 187.5 else { continue }
                        let angle = atan2(v, u)
                        let length = (angle < 0 ? angle + 2 * .pi : angle) * 175
                        if length.truncatingRemainder(dividingBy: 75) < 25 { area += 1 }
                    }
                }
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    let expected = Int((value * Double(area) / 1024).rounded())
                    peak[c] = max(peak[c], abs(Int(metal[4 * (500*y + x) + c]) - expected))
                }
            }
        }
        print("circular dash peak", peak)
        for (c, value) in [51.0, 153, 221, 255].enumerated() {
            XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
        }
    }

    // Build the control without SVG parsing, CSS, font measurement or SVGRecorder.
    func testExplicitStrokeMetalCoverage() async throws {
        let bounds = Rect2D(x: 0, y: 0, width: 80, height: 64)
        let resources = try ResourceTable(scope: .zero, images: [], fonts: nil, maxImageBytes: 0)
        let recorder = try MVGRecorder(bounds: bounds, resources: resources)
        let paint = try GraphicsCore.Paint(fill: nil, stroke: .solid(SRGBA(1, 0, 0)), style: .init(width: 8))
        for y in [8.0, 24, 40, 56] {
            try recorder.draw(path: [.move(.init(x: 0, y: y)), .line(.init(x: 80, y: y))], paint: paint)
        }
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(recorder.finish())
        for region in try [PixelRegion(x: 0, y: 0, width: 80, height: 64),
                           PixelRegion(x: 13, y: 7, width: 43, height: 49)] {
            let tile = try await renderer.render(compiled, request: RenderRequest(pageToPixels: .identity, region: region))
            var bgra = [UInt8](repeating: 0, count: region.width * region.height * 4)
            bgra.withUnsafeMutableBytes {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                    from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
            }
            for y in 0..<region.height {
                let v: UInt8 = (4..<12).contains((region.y + y) % 16) ? 255 : 0
                let start = y * region.width * 4
                let expected = Array(repeating: [0, 0, v, v], count: region.width).joined()
                XCTAssertTrue(bgra[start..<(start + region.width * 4)].elementsEqual(expected), "row \(region.y + y)")
            }
        }
    }

    func testMetricStrokeEndToEnd() async throws {
        // With no font provider, horizontal ex and ch fall back to half an em.
        let doc = try SVGDocument(data: Data("""
        <svg width="80" height="64" font-size="16" stroke="red">
          <g stroke-width="1ex"><path d="M0 8H80" font-size="24"/></g>
          <path d="M0 24H80" style="stroke-width:1ch"/>
          <path d="M0 40H80" stroke-width="calc(0.5ex + 0.25em)"/>
          <path d="M0 56H80" stroke-width="8" style="stroke-width:-1ex"/>
        </svg>
        """.utf8), source: "metrics.svg", limits: SVGLimits())
        let drawing = try doc.scene()
        let widths = drawing.commands.compactMap { command -> Double? in
            guard case let .path(_, paint, _) = command else { return nil }
            return paint.style?.width
        }
        XCTAssertEqual(widths, [8, 8, 8, 8])
        let pixels = try await compare(drawing, label: "metric strokes")
        for y in 0..<64 {
            let v: UInt8 = (4..<12).contains(y % 16) ? 255 : 0
            let expected = Array(repeating: [v, 0, 0, v], count: 80).joined()
            XCTAssertTrue(pixels[(y * 320)..<((y + 1) * 320)].elementsEqual(expected), "row \(y)")
        }
    }

    func testNestedStrokeViewportUnits() async throws {
        // The CSS viewport is 200 x 100. The nested normalized diagonal is 50,
        // and each local unit spans two device pixels.
        let drawing = try scene("""
        <svg width="200" height="100">
          <svg x="20" width="100" height="100" viewBox="0 0 50 50">
            <g stroke="red" fill="none">
              <path d="M0 5H50" stroke-width="2vw"/>
              <path d="M0 15H50" writing-mode="vertical-rl" stroke-width="4vi"/>
              <g font-size="12" stroke-width="calc(0.25em + 0.5vw)">
                <path font-size="20" d="M0 25H50"/>
              </g>
              <path d="M0 35H50" stroke-width="4vh"/>
              <path d="M0 45H50" stroke-width="8%"/>
            </g>
          </svg>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "nested stroke viewport")
        var mismatches = [Int](repeating: 0, count: 5)
        for y in 0..<100 {
            let row = y / 20
            for x in 0..<200 {
                let on = (20..<120).contains(x) && (6..<14).contains(y % 20)
                let value: UInt8 = on ? 255 : 0
                let i = (y * 200 + x) * 4
                if !pixels[i..<(i + 4)].elementsEqual([value, 0, 0, value]) { mismatches[row] += 1 }
            }
        }
        print("Nested stroke RGBA mismatches \(mismatches)")
        XCTAssertEqual(mismatches, [0, 0, 0, 0, 0])
    }

    func testNestedDashViewportUnits() async throws {
        // The CSS viewport is 200 x 100. The nested normalized diagonal is 50,
        // and each local unit spans two device pixels.
        let drawing = try scene("""
        <svg width="200" height="100">
          <svg x="20" width="100" height="100" viewBox="0 0 50 50">
            <g stroke="red" stroke-width="2" fill="none">
              <path d="M0 5H50" stroke-dasharray="5vw 5vh" stroke-dashoffset="1vw"/>
              <path d="M0 15H50" writing-mode="vertical-rl" stroke-dasharray="10vi 2.5vb" stroke-dashoffset="2vi"/>
              <g font-size="10" stroke-dasharray="calc(0.5em + 2.5vw) 10%" stroke-dashoffset="1vw">
                <path font-size="20" d="M0 25H50"/>
              </g>
              <path d="M0 35H50" stroke-dasharray="10vmin 2.5vmax" stroke-dashoffset="2%"/>
              <path d="M0 45H50" stroke-dasharray="20% 10%" stroke-dashoffset="4%"/>
            </g>
          </svg>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "nested dash viewport")
        var mismatches = [Int](repeating: 0, count: 5)
        for y in 0..<100 {
            let row = y / 20
            for x in 0..<200 {
                let phase = row == 3 ? 2 : 4
                let on = (20..<120).contains(x) && (8..<12).contains(y % 20) && (x - 20 + phase) % 30 < 20
                let value: UInt8 = on ? 255 : 0
                let i = (y * 200 + x) * 4
                if !pixels[i..<(i + 4)].elementsEqual([value, 0, 0, value]) { mismatches[row] += 1 }
            }
        }
        print("Nested dash RGBA mismatches \(mismatches)")
        XCTAssertEqual(mismatches, [0, 0, 0, 0, 0])
    }

    func testDashes() async throws {
        let s = try scene("""
          <svg width="128" height="64">
            <g fill="none" stroke="red" stroke-width="4" stroke-dasharray="8 8">
              <path d="M0 18 H128"/>
              <path d="M0 34 Q64 60 128 34" stroke-linecap="round" stroke-dasharray="9 4 5" stroke-dashoffset="-3"/>
            </g>
          </svg>
          """)
        let output = try await compare(s, label: "dash")
        XCTAssertEqual(output[4 * (18 * 128 + 4)], 255)
        XCTAssertEqual(output[4 * (18 * 128 + 12)], 0)
    }

    func testCompositeMask() async throws {
        for mode in ["luminance", "alpha"] {
            let s = try scene("""
              <svg width="96" height="64">
                <linearGradient id="g"><stop stop-color="black"/><stop offset="1" stop-color="white"/></linearGradient>
                <mask id="m" mask-type="\(mode)">
                  <rect width="96" height="64" fill="url(#g)"/>
                  <circle cx="48" cy="32" r="10" fill="black"/>
                </mask>
                <clipPath id="c"><rect width="50" height="64"/><circle cx="60" cy="32" r="25"/></clipPath>
                <rect width="96" height="64" fill="blue" clip-path="url(#c)" mask="url(#m)"/>
              </svg>
              """)
            let output = try await compare(s, label: mode)
            XCTAssertEqual(output[4 * (32 * 96 + 48) + 3], mode == "alpha" ? 255 : 0)
            XCTAssertEqual(output[4 * (32 * 96 + 90) + 3], 0)
            XCTAssertGreaterThan(output[4 * (32 * 96 + 70) + 3], 160)
        }
    }

    func testRotatedFilterGrid() async throws {
        let s = try scene("""
          <svg width="96" height="96">
            <filter id="f" filterUnits="userSpaceOnUse" x="8" y="8" width="80" height="80">
              <feOffset dx="2" dy="1"/>
            </filter>
            <g transform="rotate(27 48 48)">
              <path filter="url(#f)" stroke="red" stroke-width="4"
                    d="M18 18H78 M18 28H78 M18 38H78 M18 48H78 M18 58H78 M18 68H78"/>
            </g>
          </svg>
          """)
        _ = try await compare(s, label: "rotated-filter")
    }

    func testFilterChain() async throws {
        for mode in ["normal", "multiply", "screen"] {
            let s = try scene("""
              <svg width="96" height="64">
                <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
                  <feGaussianBlur stdDeviation="3 1.5" result="soft"/>
                  <feOffset dx="12" dy="5"/>
                  <feColorMatrix values="0 0 0 0 0  1 0 0 0 0  0 0 1 0 0  0 0 0 1 0"/>
                  <feBlend in2="soft" mode="\(mode)"/>
                </filter>
                <rect x="14" y="12" width="44" height="32" fill="red" filter="url(#f)"/>
              </svg>
              """)
            let output = try await compare(s, label: mode)
            XCTAssertGreaterThan(output[4 * (26 * 96 + 16)], 160)
            XCTAssertGreaterThan(output[4 * (26 * 96 + 66) + 1], 160)
            XCTAssertEqual(output[4 * (26 * 96 + 40)], mode == "screen" ? 255 : 0)
        }
    }

    func testCSSConicGradient() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <rect width="96" height="64" fill="conic-gradient(from 25deg, red, blue, green)"/>
        </svg>
        """)
        _ = try await compare(s, label: "conic")
    }

    func testGradientSpaces() async throws {
        for ramp in [
            "<radialGradient id='g' fx='30%' fy='40%' fr='8%'>",
            "<radialGradient id='g' fr='15%' r='36%' spreadMethod='reflect'>",
            "<radialGradient id='g' fx='10%' fy='50%' r='40%'>",
            "<radialGradient id='g' fx='0%' fy='50%' r='30%'>",
            "<linearGradient id='g' x2='100%' y2='100%' gradientTransform='skewX(15)'>",
            "<linearGradient id='g' color-interpolation='linearRGB'>"
        ] {
            let end = ramp.contains("radial") ? "radialGradient" : "linearGradient"
            let s = try scene("""
            <svg width="96" height="64">
              \(ramp)<stop stop-color="red"/><stop offset="1" stop-color="blue"/></\(end)>
              <rect width="96" height="64" fill="url(#g)"/>
            </svg>
            """)
            _ = try await compare(s, label: ramp)
        }
    }

    func testOffCenterShrinkingRadialGradientMatchesAnalyticPixels() async throws {
        let width = 96, height = 96
        let initialX = 40.5, row = 48
        let startRadius = 30.0, endRadius = 10.0
        let shrink = startRadius - endRadius
        func drawing(shift: Double, stops: String) throws -> SVGScene {
            try scene("""
            <svg width="\(width)" height="\(height)">
              <radialGradient id="g" gradientUnits="userSpaceOnUse" spreadMethod="pad"
                fx="\(initialX)" fy="48.5" fr="\(startRadius)" cx="\(initialX + shift)" cy="48.5" r="\(endRadius)">
                \(stops)
              </radialGradient>
              <rect width="\(width)" height="\(height)" fill="url(#g)"/>
            </svg>
            """)
        }
        for shift in [8.0, -8.0, 36.0] {
            let smooth = try drawing(shift: shift, stops: #"<stop stop-color="black"/><stop offset="1" stop-color="white"/>"#)
            let exported = try bitmapPixels(smooth, width, height)
            let metal = try await compare(smooth, label: "shrinking-radial-\(shift)")
            for x in [5, 18, 24, 34, 42, 50, 53, 58, 62, 66, 76, 86, 95] {
                let position = Double(x) + 0.5 - initialX
                // At y=48.5 the two circle boundaries are
                // shift*t ± (startRadius - shrink*t), in start-center coordinates.
                let roots = [(position + startRadius) / (shift + shrink),
                             (position - startRadius) / (shift - shrink)]
                let t = roots.filter { startRadius - shrink * $0 >= 0 }.max()
                let gray = UInt8((255 * min(1, max(0, t ?? 0))).rounded())
                let alpha: UInt8 = t == nil ? 0 : 255
                let offset = 4 * (row * width + x)
                for channel in 0..<3 {
                    XCTAssertEqual(Int(metal[offset + channel]), Int(gray), accuracy: 1, "shift \(shift), x \(x)")
                }
                XCTAssertEqual(metal[offset + 3], alpha, "shift \(shift), x \(x)")
                if t.map({ $0 < 0 || $0 > 1 }) ?? true {
                    XCTAssertEqual(Array(exported[offset..<(offset + 4)]), [gray, gray, gray, alpha], "shift \(shift), x \(x)")
                }
            }
        }
        // At t=1/2 a nested shrinking family splits into a black exterior
        // and an opaque white disk. Probe flat regions in both backends.
        let stepped = try drawing(shift: 8, stops: """
        <stop stop-color="black"/><stop offset="0.5" stop-color="black"/>
        <stop offset="0.5" stop-color="white"/><stop offset="1" stop-color="white"/>
        """)
        let exported = try bitmapPixels(stepped, width, height)
        let metal = try await compare(stepped, label: "shrinking-radial-midpoint")
        let midpointX = initialX + 4
        let midpointRadius = (startRadius + endRadius) / 2
        for (x, y) in [(18, 48), (22, 48), (27, 48), (44, 30), (44, 73), (62, 48), (71, 48)] {
            let distance = hypot(Double(x) + 0.5 - midpointX, Double(y - row))
            let gray: UInt8 = distance < midpointRadius ? 255 : 0
            let offset = 4 * (y * width + x)
            for pixels in [exported, metal] {
                XCTAssertEqual(Array(pixels[offset..<(offset + 4)]), [gray, gray, gray, 255], "\(x), \(y)")
            }
        }
    }

    func testCircleClipOnStrokedShapeMatchesExplicitPixels() async throws {
        func drawing(clip: String, definitions: String = "") throws -> SVGScene {
            try scene("""
            <svg width="120" height="120">
              \(definitions)
              <rect x="30" y="30" width="60" height="60" fill="green" stroke="blue"
                    stroke-width="20" clip-path="\(clip)"/>
            </svg>
            """)
        }
        for (clip, radius) in [("circle()", 40), ("circle() fill-box", 30)] {
            let actual = try drawing(clip: clip)
            let expected = try drawing(clip: "url(#disk)", definitions: """
            <clipPath id="disk"><rect x="\(60 - radius)" y="\(60 - radius)"
              width="\(2 * radius)" height="\(2 * radius)" rx="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, 120, 120)
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, 120, 120)), clip)
            let metalPixels = try await compare(actual, label: clip)
            let expectedMetal = try await compare(expected, label: "circle-reference-\(radius)")
            XCTAssertTrue(metalPixels == expectedMetal, clip)
            let probe = 4 * (23 * 120 + 60)
            let blue: UInt8 = radius == 40 ? 255 : 0
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(Array(pixels[probe..<(probe + 4)]), [0, 0, blue, blue], clip)
            }
        }
    }

    func testCircleClipOnStrokedSegmentMatchesExplicitPixels() async throws {
        for (shape, cap, centerY, radius) in [
            ("line x1='20' y1='60' x2='100' y2='60'", "butt", 60, 10),
            ("path d='M36 36 L84 72'", "round", 54, 28),
            ("path d='M36 36 L84 72'", "square", 54, 32),
            ("path d='M60 54 L60 54'", "square", 54, 10),
        ] {
            func drawing(clip: String, definitions: String = "") throws -> SVGScene {
                try scene("""
                <svg width="120" height="120">
                  \(definitions)
                  <\(shape) stroke="blue" stroke-width="20" stroke-linecap="\(cap)"
                         clip-path="\(clip)"/>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#clip)", definitions: """
            <clipPath id="clip"><circle cx="60" cy="\(centerY)" r="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, 120, 120)
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, 120, 120)), cap)
            let metalPixels = try await compare(actual, label: cap)
            let expectedMetal = try await compare(expected, label: "segment-reference-\(cap)")
            XCTAssertTrue(metalPixels == expectedMetal, cap)
            if cap == "butt" {
                for pixels in [exportPixels, metalPixels] {
                    XCTAssertEqual(pixels[4 * (60 * 120 + 37) + 3], 0)
                    XCTAssertEqual(pixels[4 * (60 * 120 + 60) + 3], 255)
                }
            }
        }
    }

    func testCircleClipOnNonScalingSegmentMatchesExplicitPixels() async throws {
        let width = 220, height = 128
        for (name, geometry, transform, cap, centerX, centerY, radius) in [
            ("scaled", "M20 20 L100 20", "scale(2 3)", "butt", 60, 20, 4.0),
            ("sheared-butt", "M32 24 L62 54", "matrix(2 -1 1 1 -23 72)", "butt", 47, 39, 19.0),
            ("sheared-round", "M32 24 L62 54", "matrix(2 -1 1 1 -23 72)", "round", 47, 39, 15 + 4 * sqrt(2.0)),
            ("reflected-square", "M32 24 L62 54", "translate(220 0) scale(-1 1) matrix(2 -1 1 1 -23 72)",
             "square", 47, 39, 23.0),
            ("sheared-point", "M47 39 L47 39", "matrix(2 -1 1 1 -23 72)", "square", 47, 39, 8.0),
        ] {
            func drawing(clip: String, definitions: String = "") throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  \(definitions)
                  <g transform="\(transform)">
                    <path d="\(geometry)" stroke="blue" stroke-width="24" stroke-linecap="\(cap)"
                          vector-effect="non-scaling-stroke" clip-path="\(clip)"/>
                  </g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#clip)", definitions: """
            <clipPath id="clip"><circle cx="\(centerX)" cy="\(centerY)" r="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "non-scaling-segment-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "non-scaling-segment-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            if name == "scaled" {
                for pixels in [exportPixels, metalPixels] {
                    XCTAssertEqual(pixels[4 * (60 * width + 95) + 3], 0)
                    XCTAssertEqual(pixels[4 * (60 * width + 120) + 3], 255)
                }
            }
        }
    }

    func testCircleClipOnNonScalingEllipseMatchesExplicitPixels() async throws {
        let width = 220, height = 160
        for (name, shape, transform, x, y, strokeWidth, radius) in [
            ("scaled-circle", "circle r='12'", "scale(2 4)", 30, 25, 20, 14.5),
            ("sheared-ellipse", "ellipse rx='8' ry='18'", "matrix(2 -1 1 1 2 46)", 50, 36, 24, 8 + 4 * sqrt(2.0)),
            ("reflected-ellipse", "ellipse rx='18' ry='7'", "translate(220 0) scale(-1 1) matrix(2 -1 1 1 2 46)",
             50, 36, 24, 7 + 4 * sqrt(5.0)),
        ] {
            func drawing(clip: String, definitions: String = "") throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  \(definitions)
                  <g transform="\(transform)">
                    <\(shape) cx="\(x)" cy="\(y)" stroke="blue" stroke-width="\(strokeWidth)"
                         vector-effect="non-scaling-stroke" clip-path="\(clip)"/>
                  </g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#clip)", definitions: """
            <clipPath id="clip"><circle cx="\(x)" cy="\(y)" r="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "non-scaling-ellipse-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "non-scaling-ellipse-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            if name == "scaled-circle" {
                for pixels in [exportPixels, metalPixels] {
                    XCTAssertEqual(pixels[4 * (100 * width + 92) + 3], 0)
                    XCTAssertEqual(pixels[4 * (100 * width + 85) + 3], 255)
                }
            }
        }
    }

    func testCircleClipOnNonScalingRectangleMatchesExplicitPixels() async throws {
        let width = 240, height = 180
        for (name, boxWidth, boxHeight, corner, transform, join, radius) in [
            ("scaled-miter", 24, 24, 0, "scale(2 4)", "miter", 15.0),
            ("sheared-bevel", 16, 36, 0, "matrix(2 -1 1 1 2 72)", "bevel", 8 + 4 * sqrt(2.0)),
            ("reflected-rounded", 36, 14, 5, "translate(240 0) scale(-1 1) matrix(2 -1 1 1 2 72)",
             "round", 7 + 4 * sqrt(5.0)),
        ] {
            func drawing(clip: String, definitions: String = "") throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  \(definitions)
                  <g transform="\(transform)">
                    <rect x="\(50 - boxWidth / 2)" y="\(24 - boxHeight / 2)" width="\(boxWidth)" height="\(boxHeight)"
                          rx="\(corner)" fill="green" stroke="blue" stroke-width="24" stroke-linejoin="\(join)"
                          vector-effect="non-scaling-stroke" clip-path="\(clip)"/>
                  </g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#clip)", definitions: """
            <clipPath id="clip"><circle cx="50" cy="24" r="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "non-scaling-rectangle-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "non-scaling-rectangle-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            if name == "scaled-miter" {
                for pixels in [exportPixels, metalPixels] {
                    XCTAssertEqual(pixels[4 * (96 * width + 133) + 3], 0)
                    XCTAssertEqual(pixels[4 * (96 * width + 126) + 3], 255)
                }
            }
        }
    }

    func testCircleClipOnDisconnectedSegmentsMatchesExplicitPixels() async throws {
        let width = 224, height = 144
        for (name, path, attributes, x, y, radius) in [
            ("horizontal", "M30 40 H90 M45 60 H75", "stroke-width='20'", 60.0, 50.0, 20.0),
            ("mixed-caps", "M36 36 L84 72 M100 40 V68", "stroke-width='20' stroke-linecap='square'", 66.0, 54.0, 32.0),
            ("scaled", "M20 20 H100 M36 28 V40", "stroke-width='24' transform='scale(2 3)' vector-effect='non-scaling-stroke'",
             60.0, 28.0, 12.0),
        ] {
            func drawing(clip: String, definitions: String = "") throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  \(definitions)
                  <path d="\(path)" fill="none" stroke="blue" \(attributes) clip-path="\(clip)"/>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#clip)", definitions: """
            <clipPath id="clip"><circle cx="\(x)" cy="\(y)" r="\(radius)"/></clipPath>
            """)
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "disconnected-segments-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "disconnected-segments-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            if name == "horizontal" {
                for pixels in [exportPixels, metalPixels] {
                    XCTAssertEqual(pixels[4 * (39 * width + 32) + 3], 0)
                    XCTAssertEqual(pixels[4 * (42 * width + 60) + 3], 255)
                }
            }
        }
    }

    func testCircleClipOnContainerMatchesExplicitPixels() async throws {
        let width = 224, height = 100
        func drawing(groupClip: String, useClip: String, circleDefinitions: String = "") throws -> SVGScene {
            try scene("""
            <svg width="\(width)" height="\(height)">
              <defs><g id="target">
                <line x1="10" y1="35" x2="70" y2="35" stroke="blue" stroke-width="20"/>
                <rect x="70" y="45" width="10" height="20"/>
              </g>\(circleDefinitions)</defs>
              <g clip-path="\(groupClip)"><g transform="translate(15 10)">
                <line x1="15" y1="40" x2="75" y2="40" stroke="blue" stroke-width="20"/>
              </g></g>
              <use href="#target" x="100" y="15" clip-path="\(useClip)"/>
            </svg>
            """)
        }
        let actual = try drawing(groupClip: "circle()", useClip: "circle() stroke-box")
        let expected = try drawing(groupClip: "url(#group)", useClip: "url(#instance)", circleDefinitions: """
        <clipPath id="group"><circle cx="60" cy="50" r="10"/></clipPath>
        <clipPath id="instance"><circle cx="45" cy="45" r="20"/></clipPath>
        """)
        let exportPixels = try bitmapPixels(actual, width, height)
        let metalPixels = try await compare(actual, label: "container-circle-clip")
        XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)))
        let expectedMetal = try await compare(expected, label: "container-circle-clip-reference")
        XCTAssertTrue(metalPixels == expectedMetal)
        for pixels in [exportPixels, metalPixels] {
            XCTAssertEqual(pixels[4 * (50 * width + 60) + 3], 255)
            XCTAssertEqual(pixels[4 * (50 * width + 40) + 3], 0)
            XCTAssertEqual(pixels[4 * (42 * width + 145) + 3], 255)
            XCTAssertEqual(pixels[4 * (42 * width + 120) + 3], 0)
        }
    }

    func testCircleClipOnAffineDescendantLinesMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        let cases = [
            ("rotated", "matrix(.6 .8 -.8 .6 70 -28)", "", 66, 22, 80, 69),
            ("sheared-non-scaling", "matrix(1 .5 .5 1 -25 -30)", "vector-effect='non-scaling-stroke'", 60, 20, 80, 59),
        ]
        for (name, transform, attributes, centerX, radius, outsideX, outsideY) in cases {
            func drawing(clip: String) throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    <line id="line" x1="40" y1="50" x2="80" y2="50" stroke="blue" stroke-width="20"
                          stroke-linecap="round" \(attributes)/>
                    <clipPath id="circle"><circle cx="\(centerX)" cy="50" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#line" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-descendant-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-descendant-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(pixels[4 * (50 * width + centerX) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (outsideY * width + outsideX) + 3], 0, name)
            }
        }
    }

    func testCircleClipOnAffineDescendantEllipsesMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        let cases = [
            ("rotated", "<ellipse id='shape' rx='30' ry='10' fill='none' stroke='blue' stroke-width='10'/>",
             "matrix(.6 .8 -.8 .6 64 50)", sqrt(388.0) + 5, 56, 56, 82, 74),
            ("reflected-non-scaling", """
            <ellipse id="shape" rx="20" ry="10" fill="none" stroke="blue" stroke-width="10"
                     vector-effect="non-scaling-stroke"/>
            """, "matrix(-1 0 1.5 3 64 50)", 30, 84, 50, 79, 80),
            ("sheared-fill", "<circle id='shape' r='12' fill='blue'/>", "matrix(.6 0 .8 2 64 50)", 12, 64, 50, 68, 64),
        ]
        for (name, shape, transform, radius, insideX, insideY, outsideX, outsideY) in cases {
            func drawing(clip: String) throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    \(shape)
                    <clipPath id="circle"><circle cx="64" cy="50" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-ellipse-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-ellipse-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(pixels[4 * (insideY * width + insideX) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (outsideY * width + outsideX) + 3], 0, name)
            }
        }
    }

    func testCircleClipOnAffineDescendantRoundedRectanglesMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        let cases = [
            ("rotated", """
            <rect id="shape" x="-30" y="-10" width="60" height="20" rx="8" ry="6"
                  fill="none" stroke="blue" stroke-width="10"/>
            """, "matrix(.6 .8 -.8 .6 64 50)", 21.4 + sqrt(46.08), 72, 44, 82, 74),
            ("reflected-non-scaling", """
            <rect id="shape" x="-20" y="-10" width="40" height="20" rx="8" ry="6"
                  fill="none" stroke="blue" stroke-width="10" vector-effect="non-scaling-stroke"/>
            """, "matrix(-1 0 1 3 64 50)", 31.0, 44, 50, 74, 80),
            ("clamped-fill", "<rect id='shape' x='-20' y='-10' width='40' height='20' rx='100' ry='6' fill='blue'/>",
             "matrix(.6 0 .8 2 64 50)", 3.2 + sqrt(167.04), 64, 50, 70, 67),
        ]
        for (name, shape, transform, radius, insideX, insideY, outsideX, outsideY) in cases {
            func drawing(clip: String) throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    \(shape)
                    <clipPath id="circle"><circle cx="64" cy="50" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-rounded-rect-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-rounded-rect-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(pixels[4 * (insideY * width + insideX) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (outsideY * width + outsideX) + 3], 0, name)
            }
        }
    }

    func testCircleClipOnAffineDescendantSharpRectanglesMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        let clippedMiter = 25.2 + 4.5 * sqrt(2.0)
        let cases = [
            ("bevel", "bevel", 4.0, 28.8, 73, 78, 0),
            ("round", "round", 4.0, 30.0, 72, 79, 0),
            ("miter", "miter", 4.0, 32.4, 72, 79, 255),
            ("miter-fallback", "miter", 1.25, 28.8, 73, 78, 0),
            ("miter-clip", "miter-clip", 1.25, clippedMiter, 70, 81, 0),
            ("arcs", "arcs", 1.25, clippedMiter, 70, 81, 0),
            ("reflected-non-scaling", "bevel", 4.0, 26 + 2 * sqrt(5.0), 49, 78, 0),
        ]
        for (name, join, limit, radius, sampleX, sampleY, alpha) in cases {
            let fixed = name == "reflected-non-scaling"
            let transform = fixed ? "matrix(-1 .75 .5 1 64 50)" : "matrix(.6 .8 -.8 .6 64 50)"
            let boxHalfWidth = fixed ? 20 : 24
            func drawing(clip: String) throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    <rect id="shape" x="\(-boxHalfWidth)" y="-12" width="\(2 * boxHalfWidth)" height="24"
                          fill="none" stroke="blue" stroke-width="\(fixed ? 10 : 12)"
                          stroke-linejoin="\(join)" stroke-miterlimit="\(limit)"
                          vector-effect="\(fixed ? "non-scaling-stroke" : "none")"/>
                    <clipPath id="circle"><circle cx="64" cy="50" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-sharp-rect-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-sharp-rect-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            let insideX = fixed ? 45 : 78, insideY = fixed ? 65 : 69
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(pixels[4 * (insideY * width + insideX) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (sampleY * width + sampleX) + 3], UInt8(alpha), name)
                if name == "round" || name == "miter" {
                    XCTAssertEqual(pixels[4 * (26 * width + 66) + 3], 255, name)
                    XCTAssertEqual(pixels[4 * (26 * width + 76) + 3], 0, name)
                }
            }
        }
    }

    // Projected triangle spans [40,88] × [20,52]. The sheared quadratic has
    // x = 40 + 80t - 40t² and y = 30 + 80t(1-t), hence [40,80] × [30,50].
    private func affineBoxControls() throws -> (
        cases: [(String, String, String, String, String, (Int, Int), (Int, Int))], windows: [PixelRegion]
    ) {
        let cases = [
            ("triangle", "polygon points='0,0 40,0 0,30'", ".6 .8 -.8 .6 64 20",
             "width='1' height='.5'", "x='40' y='20' width='48' height='16'", (64, 33), (64, 39)),
            ("arch", "path d='M0 0 Q0 40 40 0 Z'", "1 0 1 1 40 30",
             "width='.5' height='1'", "x='40' y='30' width='20' height='20'", (56, 36), (64, 36)),
        ]
        let windows = try [
            PixelRegion(x: 32, y: 25, width: 64, height: 50),
            PixelRegion(x: 17, y: 19, width: 92, height: 61),
        ]
        return (cases, windows)
    }

    private func redSquarePixels() -> [UInt8] {
        var expected = [UInt8](repeating: 0, count: 80 * 80 * 4)
        for y in 20..<60 {
            for x in 20..<60 {
                let i = 4 * (80 * y + x)
                expected[i] = 255
                expected[i + 3] = 255
            }
        }
        return expected
    }

    func testAffineTextClipBox() async throws {
        try await checkAffineTextClipBox(singleRun: false)
    }

    func testSingleRunTextClipBox() async throws {
        try await checkAffineTextClipBox(singleRun: true)
    }

    // Keep shaping identical while optionally withholding selection contours.
    private struct SelectionProvider: SVGTextProvider {
        var providesSelection = true

        struct Geometry: TextGeometry {
            let base: any TextGeometry
            let providesSelection: Bool
            var mapping: TextMapping { base.mapping }
            func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit? {
                try base.hitTest(point, nearest: nearest)
            }
            func carets(at point: GraphicsCore.TextRange) throws -> [TextCaret] { try base.carets(at: point) }
            func selection(_ range: GraphicsCore.TextRange) throws -> [TextSelectionGeometry] {
                providesSelection ? try base.selection(range) : []
            }
        }

        func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
            let layout = try SVGHarfBuzzProvider().layout(request)
            return try SVGTextLayout(text: layout.text, geometry: Geometry(base: layout.geometry, providesSelection: providesSelection))
        }
    }

    func testProviderTextClipBox() async throws {
        try await checkAffineTextClipBox(singleRun: true, provider: SelectionProvider())
    }

    func testOutlineTextClipBox() async throws {
        try await checkAffineTextClipBox(singleRun: true, provider: SelectionProvider(providesSelection: false))
    }

    private func checkAffineTextClipBox(singleRun: Bool, provider: any SVGTextProvider = SVGHarfBuzzProvider()) async throws {
        let reference = try scene("""
        <svg width="80" height="80">
          <clipPath id="c"><circle cx="40" cy="40" r="20"/></clipPath>
          <g clip-path="url(#c)"><rect x="20" y="10" width="40" height="60" fill="red"/></g>
        </svg>
        """)
        let exportedReference = try bitmapPixels(reference, 80, 80)
        let metalReference = try await compare(reference, label: "affine-text-reference")
        for (name, matrix, x, y) in [("shear", "1 0 -1 1", 40, 40), ("rotation", ".8 .6 -.6 .8", 24, 32)] {
            let text = singleRun ? """
            <text transform="matrix(\(matrix) 40 20)" dx="0 \(x)" dy="0 \(y)" font-size="4"
              visibility="hidden" stroke="blue" stroke-width="4">HH</text>
            """ : """
            <text transform="matrix(\(matrix) 40 20)" font-size="4" visibility="hidden"><tspan
              x="0" y="0" stroke="blue" stroke-width="4">H</tspan><tspan
              x="\(x)" y="\(y)">H</tspan></text>
            """
            for box in ["fill-box", "stroke-box"] {
                let drawing = try scene("""
                <svg width="80" height="80">
                  <g clip-path="circle() \(box)">
                    <rect x="20" y="10" width="40" height="60" fill="red"/>
                    \(text)
                  </g>
                </svg>
                """, provider: provider)
                let label = "affine-text-\(singleRun ? "single" : "spans")-\(name)-\(box)"
                let exported = try bitmapPixels(drawing, 80, 80)
                let metal = try await compare(drawing, label: label)
                XCTAssertTrue(exported == exportedReference, "Bitmap \(label)")
                XCTAssertTrue(metal == metalReference, "Metal \(label)")
                for pixels in [exported, metal] {
                    XCTAssertEqual(pixels[4 * (18 * 80 + 40) + 3], 0, label)
                    XCTAssertEqual(pixels[4 * (22 * 80 + 40) + 3], 255, label)
                }
            }
        }
    }

    func testSingleAxisImageMagnification() async throws {
        // Keep one axis at one pixel per texel, with either integral or
        // quarter-pixel placement. The other axis stretches 16 times.
        for horizontal in [true, false] {
            for shift in [0.0, 0.25] {
                try await checkImageFrame(width: horizontal ? 32 : 2, height: horizontal ? 2 : 32,
                                          dx: horizontal ? 0 : shift, dy: horizontal ? shift : 0)
            }
        }
    }

    func testFractionalUnitImage() async throws {
        for (dx, dy) in [(0.25, 0.0), (0.0, 0.25), (0.25, 0.75)] {
            try await checkImageFrame(width: 2, height: 2, dx: dx, dy: dy)
        }
    }

    func testShearedUnitImage() async throws {
        let bitmap = Self.twoByTwoBitmap
        // x' = x + y/2. The row centers shift by 1/4 and 3/4.
        // The edge trapezoids cover (3/4, 1/4) then (1/4, 3/4).
        // Center pixels interpolate the two premultiplied row colors.
        let rows: [[UInt8]] = [
            [96, 0, 0, 96], [32, 191, 0, 223], [0, 64, 0, 64],
            [0, 0, 64, 64], [64, 64, 255, 255], [191, 191, 191, 191]
        ]
        for vertical in [false, true] {
            let transform = vertical ? "matrix(1 .5 0 1 8 8)" : "matrix(1 0 .5 1 8 8)"
            var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
            for (index, pixel) in rows.enumerated() {
                // Transposing the source interchanges the green and blue texels.
                let x = 8 + (vertical ? index / 3 : index % 3)
                let y = 8 + (vertical ? index % 3 : index / 3)
                let start = (y * 48 + x) * 4
                expected.replaceSubrange(start..<start + 4, with: pixel)
                if vertical { expected.swapAt(start + 1, start + 2) }
            }
            let placement = "x='0' y='0' width='2' height='2' href='\(bitmap)'"
            for filtered in [false, true] {
                let label = "unit-shear-\(vertical)-\(filtered)"
                let element = filtered ? "<rect width='2' height='2' filter='url(#f)'/>" : "<image \(placement)/>"
                let drawing = try scene("""
                <svg width="48" height="48">
                  <filter id="f" filterUnits="userSpaceOnUse" x="-2" y="-2" width="6" height="6">
                    <feImage \(placement)/>
                  </filter>
                  <g transform="\(transform)">\(element)</g>
                </svg>
                """)
                try await checkImagePixels(drawing, label: label, expected: expected)
            }
        }
    }

    func testMixedScaleImage() async throws {
        // Magnify one axis 16× and compress the other to half size.
        for horizontal in [true, false] {
            for shift in [0.0, 0.125] {
                try await checkImageFrame(width: horizontal ? 32 : 1, height: horizontal ? 1 : 32,
                                          dx: horizontal ? 0 : shift, dy: horizontal ? shift : 0)
            }
        }
    }

    func testMagnifiedImageByteTies() async throws {
        // Eight magenta texels with alpha 40 + 21*i. The center of an
        // odd-sized frame samples texels 3 and 4 at equal weight (113.5).
        for horizontal in [true, false] {
            let png = horizontal
                ? "iVBORw0KGgoAAAANSUhEUgAAAAgAAAABCAYAAADjAO9DAAAAH0lEQVR4nGP4z/BfA4htgTgIiNOBuAaIJwLxMiDeDQA2jBN9hwKo1QAAAABJRU5ErkJggg=="
                : "iVBORw0KGgoAAAANSUhEUgAAAAEAAAAICAYAAAA4GpVBAAAAIUlEQVR4nGP4z/BfgwFI2IKIIBCRDiJqQMREELEMROwGAHdTE32dUrWuAAAAAElFTkSuQmCC"
            for length in [9, 11, 15, 19, 27, 31] {
                let width = horizontal ? length : 1, height = horizontal ? 1 : length
                let frame = "x='8' y='8' width='\(width)' height='\(height)'"
                var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
                for i in 0..<length {
                    let t = max(0, min(7, Double(2 * i + 1) * 4 / Double(length) - 0.5))
                    let f = t - floor(t)
                    let pitch = 8.0 / Double(length)
                    let weight = f + (1 - pitch * pitch) * f * (1 - f) * (2 * f - 1)
                    let value = UInt8((40 + 21 * (floor(t) + weight)).rounded())
                    let index = 4 * (horizontal ? 8 * 48 + 8 + i : (8 + i) * 48 + 8)
                    for channel in [0, 2, 3] { expected[index + channel] = value }
                }
                try await checkImagePlacement(frame, bitmap: "data:image/png;base64," + png, expected: expected)
            }
        }
    }

    func testSingleAxisImageReductionByteTies() async throws {
        // Eight magenta texels, alpha 40 + 21*i. At 8:7 each output
        // center falls exactly halfway between two premultiplied bytes.
        for horizontal in [true, false] {
            let png = horizontal
                ? "iVBORw0KGgoAAAANSUhEUgAAAAgAAAABCAYAAADjAO9DAAAAH0lEQVR4nGP4z/BfA4htgTgIiNOBuAaIJwLxMiDeDQA2jBN9hwKo1QAAAABJRU5ErkJggg=="
                : "iVBORw0KGgoAAAANSUhEUgAAAAEAAAAICAYAAAA4GpVBAAAAIUlEQVR4nGP4z/BfgwFI2IKIIBCRDiJqQMREELEMROwGAHdTE32dUrWuAAAAAElFTkSuQmCC"
            let frame = horizontal ? "x='8' y='9' width='7' height='1'" : "x='9' y='8' width='1' height='7'"
            var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
            for i in 0..<7 {
                let value = UInt8(42 + 24 * i)
                let index = 4 * (horizontal ? 9 * 48 + 8 + i : (8 + i) * 48 + 9)
                expected[index] = value
                expected[index + 2] = value
                expected[index + 3] = value
            }
            try await checkImagePlacement(frame, bitmap: "data:image/png;base64," + png, expected: expected)
        }
    }

    func testThreeToOneImageReduction() async throws {
        // A single destination center on a reduced axis maps exactly to
        // the middle texel of the three. The central texel is transparent.
        for (w, h, samples) in [
            (1, 3, [0,192,0,192, 0,0,0,0, 160,160,160,160]),
            (3, 1, [255,255,0,255, 0,0,0,0, 96,0,96,96]),
            (1, 1, [0,0,0,0])
        ] {
            var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
            for i in samples.indices {
                let pixel = (8 + i / 4 / w) * 48 + 8 + i / 4 % w
                expected[pixel * 4 + i % 4] = UInt8(samples[i])
            }
            let frame = "x='8' y='8' width='\(w)' height='\(h)'"
            try await checkImagePlacement(frame, bitmap: "data:image/png;base64,\(Self.samplingPNG)", expected: expected)
        }
    }

    func testReducedImage() async throws {
        for (width, height) in [(1, 2), (2, 1), (1, 1)] {
            for shift in [0.0, 0.125] {
                try await checkImageFrame(width: width, height: height,
                                          dx: width == 1 ? shift : 0, dy: height == 1 ? shift : 0)
            }
        }
    }

    private func checkImageFrame(width: Int, height: Int, dx: Double, dy: Double) async throws {
        let frame = "x='\(8 + dx)' y='\(8 + dy)' width='\(width)' height='\(height)'"
        let bitmap = Self.twoByTwoBitmap
        func sample(_ i: Int, length: Int, shift: Double) -> (weight: Double, coverage: Double) {
            if length == 32 {
                let t = max(0, min(1, (Double(i) + 0.5 - 16) / 16))
                return ((t + 255 * t * t * (3 - 2 * t)) / 256, 1)
            }
            if length == 1 {
                // The two centers are at 8.25+s and 8.75+s. The next
                // pixel samples the clamped far edge of the bitmap.
                switch i {
                case 8: return (0.5 - 2 * shift, 1 - shift)
                case 9: return (1, shift)
                default: return (0, 0)
                }
            }
            switch i {
            case 8: return (0, 1 - shift)
            case 9: return (1 - shift, 1)
            case 10: return (1, shift)
            default: return (0, 0)
            }
        }
        var expected = [UInt8](repeating: 0, count: 48 * 48 * 4)
        for y in 8..<40 {
            for x in 8..<40 {
                let (u, coveredX) = sample(x, length: width, shift: dx)
                let (v, coveredY) = sample(y, length: height, shift: dy)
                let red = 128 * (1 - u) * (1 - v) + 255 * u * v
                let alpha = 255 - 127 * (1 - u) * (1 - v)
                for (channel, value) in [red, 255 * u, 255 * v, alpha].enumerated() {
                    expected[(y * 48 + x) * 4 + channel] = UInt8((value * coveredX * coveredY).rounded())
                }
            }
        }
        try await checkImagePlacement(frame, bitmap: bitmap, expected: expected)
    }

    private func checkImagePlacement(_ frame: String, bitmap: String, expected: [UInt8]) async throws {
        let placement = "\(frame) preserveAspectRatio='none' href='\(bitmap)'"
        for filtered in [false, true] {
            let label = "\(frame)-\(filtered)"
            let element = filtered ? "<rect width='48' height='48' filter='url(#f)'/>" : "<image \(placement)/>"
            let drawing = try scene("""
            <svg width="48" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="2.25" y="2.25" width="44" height="44">
                <feImage \(placement)/>
              </filter>
              \(element)
            </svg>
            """)
            try await checkImagePixels(drawing, label: label, expected: expected)
        }
    }

    private func checkImagePixels(_ drawing: SVGScene, label: String, expected: [UInt8]) async throws {
        // The default central tile misses the 2×2 image near (8, 8).
        let metal = try await compare(drawing, label: label, replayRegions: [
            PixelRegion(x: 12, y: 12, width: 24, height: 24),
            PixelRegion(x: 7, y: 7, width: 6, height: 6)
        ])
        let exported = try bitmapPixels(drawing, 48, 48)
        for (name, bytes) in [("Metal", metal), ("Bitmap", exported)] {
            let differences = bytes.indices.filter { bytes[$0] != expected[$0] }
            if let k = differences.first {
                XCTFail("\(name) \(label): \(differences.count) differences, first at \(k/4%48),\(k/192) channel \(k%4): \(bytes[k]) vs \(expected[k])")
            }
        }
    }

    func testIntegralImageMagnification() async throws {
        // Red has alpha 128. Green, blue and white are opaque.
        let bitmap = Self.twoByTwoBitmap
        // The two texel centers land at 16 and 32. A unit pixel has
        // footprint 1/16 of the distance between them on either axis.
        func fraction(_ pixel: Int) -> Double {
            let t = max(0, min(1, (Double(pixel) + 0.5 - 16) / 16))
            return (t + 255 * t * t * (3 - 2 * t)) / 256
        }
        var reference = [UInt8](repeating: 0, count: 48 * 48 * 4)
        for y in 8..<40 {
            for x in 8..<40 {
                let u = fraction(x), v = fraction(y)
                let red = 128 * (1 - u) * (1 - v) + 255 * u * v
                let alpha = 255 - 127 * (1 - u) * (1 - v)
                let i = (y * 48 + x) * 4
                for (channel, value) in [red, 255 * u, 255 * v, alpha].enumerated() {
                    reference[i + channel] = UInt8(value.rounded())
                }
            }
        }
        let placement = "x='8' y='8' width='32' height='32' href='\(bitmap)'"
        for filtered in [false, true] {
            let element = filtered ? "<rect width='48' height='48' filter='url(#f)'/>" : "<image \(placement)/>"
            let drawing = try scene("""
            <svg width="48" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="2.25" y="2.25" width="44" height="44">
                <feImage \(placement)/>
              </filter>
              \(element)
            </svg>
            """)
            let metal = try await compare(drawing, label: "integral-image-\(filtered)")
            let exported = try bitmapPixels(drawing, 48, 48)
            for (name, bytes) in [("Metal", metal), ("Bitmap", exported)] {
                let differences = bytes.indices.filter { bytes[$0] != reference[$0] }
                if let k = differences.first {
                    XCTFail("\(name) filtered=\(filtered): \(differences.count) differences, first at \(k/4%48),\(k/192) channel \(k%4): \(bytes[k]) vs \(reference[k])")
                }
            }
        }
    }

    func testAxisImageSubregionCoverage() async throws {
        // 2x2 texels: half-alpha red and opaque green over blue and white.
        let bitmap = Self.twoByTwoBitmap
        let placement = "x='8.25' y='6.5' width='32' height='24' preserveAspectRatio='none'"
        let variants: [(String, (Int, Int) -> Int)] = [
            ("matrix(1 0 0 1 0 0)", { x, y in y * 48 + x }),
            ("matrix(-1 0 0 1 48 0)", { x, y in y * 48 + 47 - x }),
            ("matrix(0 1 -1 0 48 0)", { x, y in x * 48 + 47 - y })
        ]
        for (transform, pixel) in variants {
            var direct: (metal: [UInt8], exported: [UInt8])?
            for offset in [nil, 2.0, 2.25] {
                let origin = offset ?? 2
                let shape = offset != nil
                    ? "<rect width='48' height='48' filter='url(#f)'/>"
                    : "<image \(placement) href='\(bitmap)'/>"
                let drawing = try scene("""
                <svg width="48" height="48">
                  <filter id="f" filterUnits="userSpaceOnUse" x="\(origin)" y="\(origin)" width="44" height="44">
                    <feImage \(placement) href="\(bitmap)"/>
                  </filter>
                  <g transform="\(transform)">\(shape)</g>
                </svg>
                """)
                let metal = try await compare(drawing, label: "axis-image-\(transform)-\(origin)-\(offset != nil)")
                let exported = try bitmapPixels(drawing, 48, 48)
                let probes: [(Int, Int, [UInt8])] = [
                    // At (20.5,15.5) the weights before magnification are
                    // 17/64 and 1/4. Interpolate premultiplied color and alpha.
                    (20, 15, [96, 45, 40, 167]), (30, 21, [208, 246, 215, 254]),
                    (8, 6, [48, 0, 0, 48]), (9, 6, [64, 0, 0, 64]),
                    (8, 7, [96, 0, 0, 96]), (9, 7, [128, 0, 0, 128]),
                    (40, 7, [0, 64, 0, 64]), (40, 30, [32, 32, 32, 32]),
                    (9, 30, [0, 0, 128, 128]), (41, 30, [0, 0, 0, 0])
                ]
                for (x, y, color) in probes {
                    let start = pixel(x, y) * 4
                    for (name, pixels) in [("Metal", metal), ("Bitmap", exported)] {
                        XCTAssertEqual(Array(pixels[start..<(start + 4)]), color, "\(name) \(transform) \(origin)-\(offset != nil) \(x),\(y)")
                    }
                }
                if let direct {
                    XCTAssertTrue(direct.metal == metal, "Metal \(transform)")
                    XCTAssertTrue(direct.exported == exported, "Bitmap \(transform)")
                } else { direct = (metal, exported) }
            }
        }
    }

    func testRotatedImageSubregionCoverage() async throws {
        let bitmap = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQAQMAAAAlPW0iAAAABlBMVEUAAP8Y0D9eCaXUAAAAF0lEQVR4nGNgYGCo/wdCCWz4EEQNAwMA73QJ8fmGqzIAAAAASUVORK5CYII="
        // A two-texel green ring inset one texel from a 16x16 blue square.
        // Inverse rotation maps the pixel center to the source texel grid.
        func green(_ u: Int, _ v: Int) -> Double {
            let inset = min(u, 15 - u, v, 15 - v)
            return inset == 1 || inset == 2 ? 1 : 0
        }
        func weight(_ t: Double) -> Double {
            let footprint = 0.08 * 0.08
            return footprint * t + (1 - footprint) * t * t * (3 - 2 * t)
        }
        var expected = [UInt8](repeating: 0, count: 500 * 500 * 4)
        for row in 0..<500 {
            for col in 0..<500 {
                let x = Double(col) - 249.5, y = Double(row) - 249.5
                // Diamond coverage is the area of a right triangle or its complement.
                let d = 100 * sqrt(2.0) - abs(x) - abs(y)
                if d <= -1 { continue }
                let side = max(0, 1 - abs(d))
                let triangle = side * side / 2
                let coverage = d < 0 ? triangle : 1 - triangle
                let u = min(15, max(0, 7.5 + (x + y) * 0.08 / sqrt(2.0)))
                let v = min(15, max(0, 7.5 + (y - x) * 0.08 / sqrt(2.0)))
                let i = Int(u), j = Int(v)
                let a = weight(u - Double(i)), b = weight(v - Double(j))
                let top = green(i, j) * (1 - a) + green(i + 1, j) * a
                let bottom = green(i, j + 1) * (1 - a) + green(i + 1, j + 1) * a
                let t = top * (1 - b) + bottom * b
                let offset = (row * 500 + col) * 4
                for (channel, value) in [24 * t, 208 * t, 255 - 192 * t, 255].enumerated() {
                    expected[offset + channel] = UInt8((coverage * value).rounded())
                }
            }
        }
        for filtered in [false, true] {
            let shape = filtered
                ? "<rect x='40' y='40' width='120' height='120' filter='url(#f)'/>"
                : "<image x='60' y='60' width='80' height='80' href='\(bitmap)'/>"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <filter id="f" x="0" y="0" width="1" height="1">
                <feImage x="60" width="80" href="\(bitmap)"/>
              </filter>
              <g transform="rotate(45 100 100)">\(shape)</g>
            </svg>
            """)
            let rgba = try await compare(drawing, label: "rotated-tile-\(filtered)")
            let exported = try bitmapPixels(drawing, 500, 500)
            for (name, bytes) in [("Metal", rgba), ("Bitmap", exported)] {
                if let k = bytes.indices.first(where: { bytes[$0] != expected[$0] }) {
                    XCTFail("\(name) filtered=\(filtered) at \(k / 4 % 500),\(k / 2000) channel \(k % 4): \(bytes[k]) != \(expected[k])")
                }
            }
        }

        // Break the ring's rotational symmetry. The top red texel is
        // half-transparent and the diagonal cuts pixel (31, 0) in half.
        let corners = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFUlEQVR4nGP4z8DQwPAfCBkY/oMBAELWCXg0hCrKAAAAAElFTkSuQmCC"
        for mirrored in [false, true] {
            let matrix = mirrored ? "-1 1 1 1 32 0" : "1 1 -1 1 32 0"
            let xml = """
            <svg width="64" height="64">
              <image transform="matrix(\(matrix))" width="32" height="32" href="\(corners)"/>
            </svg>
            """
            let drawing = try scene(xml)
            let metal = try await compare(drawing, label: "rotated-corners-\(mirrored)")
            let exported = try bitmapPixels(drawing, 64, 64)
            let probes: [(Int, Int, [UInt8])] = [
                (31, 0, [64, 0, 0, 64]), (31, 10, [128, 0, 0, 128]),
                (53, 32, [0, 255, 0, 255]), (10, 32, [0, 0, 255, 255]), (31, 53, [255, 255, 255, 255])
            ]
            for (x, y, expected) in probes {
                let i = (64 * y + (mirrored ? 63 - x : x)) * 4
                XCTAssertEqual(Array(exported[i..<(i + 4)]), expected)
                XCTAssertEqual(Array(metal[i..<(i + 4)]), expected)
            }
            let limited = try scene(xml, limits: SVGLimits(surfaceBytes: 0))
            XCTAssertEqual(exported[(64 * 53 + 31) * 4 + 3], 255)
            // An export always needs an output bitmap, even for one image.
            XCTAssertThrowsError(try bitmapPixels(limited, 64, 64)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testAffineOffsetAndImagePrecision() async throws {
        let red = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
        var direct: [UInt8] = []
        for variant in ["direct", "offset", "image"] {
            let origin = variant == "offset" ? 4 : 8
            let filter = variant == "direct" ? "" : "filter='url(#\(variant))'"
            let drawing = try scene("""
            <svg width="48" height="32">
              <filter id="offset" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="32">
                <feOffset dx="4" dy="4"/>
              </filter>
              <filter id="image" filterUnits="userSpaceOnUse" x="8" y="0" width="32" height="32">
                <feImage width="16" href="\(red)"/>
              </filter>
              <rect transform="matrix(1 0 .5 1 0 0)" x="\(origin)" y="\(origin)"
                    width="16" height="16" fill="red" \(filter)/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "affine-shift-\(variant)")
            // Left edge x = 8 + y/2 covers 3/4 then 1/4 of successive rows.
            for (x, y, alpha) in [(14, 12, 191), (14, 13, 64), (30, 12, 64), (30, 13, 191), (20, 16, 255)] {
                let i = (y * 48 + x) * 4
                XCTAssertEqual(Array(pixels[i..<(i + 4)]), [UInt8(alpha), 0, 0, UInt8(alpha)], "\(variant) at \(x),\(y)")
            }
            if variant == "direct" { direct = pixels } else { XCTAssertTrue(pixels == direct, variant) }
        }

        // Offset the 100-unit square, then intersect with the default
        // [10,130] filter region before applying the skew.
        var control: [UInt8] = []
        for filtered in [false, true] {
            let shape = filtered
                ? "<rect x='20' y='20' width='100' height='100' filter='url(#f)'/>"
                : "<rect x='40' y='60' width='90' height='70'/>"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <filter id="f"><feOffset dx="20" dy="40"/></filter>
              <g fill="seagreen" transform="skewX(30) translate(-50)">\(shape)</g>
            </svg>
            """)
            let rgba = try await compare(drawing, label: "skew-offset-\(filtered)")
            for (row, alpha) in [(149, 0), (150, 255), (324, 255), (325, 0)] {
                XCTAssertEqual(Int(rgba[(500 * row + 200) * 4 + 3]), alpha)
            }
            if filtered { XCTAssertTrue(control == rgba) } else { control = rgba }
        }

        // 50% of the viewport is 24. Center the square in the 32-high
        // subregion and paint a 1/4-covered black edge over opaque red.
        for filtered in [false, true] {
            let shape = filtered
                ? "<rect width='32' height='32' filter='url(#f)'/>"
                : "<rect x='8' y='4' width='24' height='24' fill='red'/>"
            let drawing = try scene("""
            <svg width="48" height="32">
              <filter id="f" filterUnits="userSpaceOnUse" x="8" y="0" width="32" height="32">
                <feImage width="50%" href="\(red)"/>
              </filter>
              \(shape)
              <rect x="12.25" y="1" width="24" height="30" fill="none" stroke="black"/>
            </svg>
            """)
            let rgba = try await compare(drawing, label: "image-subregion-\(filtered)")
            let i = (48 * 12 + 11) * 4
            XCTAssertEqual(Array(rgba[i..<(i + 4)]), [191, 0, 0, 255])
            if filtered { XCTAssertTrue(control == rgba) } else { control = rgba }
        }

        // A 16x16 green bitmap with blue top and bottom rows. The image
        // occupies [70,320) x [125,375). Both black stroke edges cover 1/4
        // of a pixel. Compute the magnification weight before quantization.
        let stripes = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAHElEQVR4nGNgYPhPGpK4YE8SGtUwqmHgNJCavAHrBSIQLIpaewAAAABJRU5ErkJggg=="
        let striped = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <filter id="f"><feImage width="50%" href="\(stripes)"/></filter>
          <rect x="40" y="40" width="120" height="120" filter="url(#f)"/>
          <rect x="40" y="40" width="120" height="120" fill="none" stroke="black"/>
        </svg>
        """)
        let pixels = try await compare(striped, label: "image-subregion-color")
        let scale = 16.0 / 250
        for y in 133...148 {
            let t = min(1, (Double(y) + 0.5 - 125) * scale - 0.5)
            let weight = t + (t * t * (3 - 2 * t) - t) * (1 - scale * scale)
            let rgb = [24 * weight, 208 * weight, 255 - 192 * weight]
            let expected = rgb.map { UInt8(($0 * 0.75).rounded()) } + [255]
            for row in [y, 499 - y] {
                for x in [98, 101] {
                    let i = (500 * row + x) * 4
                    XCTAssertEqual(Array(pixels[i..<(i + 4)]), expected, "at \(x),\(row)")
                }
            }
        }

        // The 80-wide subregion is centered vertically in the 120-high
        // filter. Rotation must sample the bitmap just as a placed image.
        var exported: [UInt8] = []
        for filtered in [false, true] {
            let shape = filtered
                ? "<rect x='40' y='40' width='120' height='120' filter='url(#f)'/>"
                : "<image x='60' y='60' width='80' height='80' href='\(stripes)'/>"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <filter id="f" x="0" y="0" width="1" height="1">
                <feImage x="60" width="80" href="\(stripes)"/>
              </filter>
              <g transform="rotate(45 100 100)">\(shape)</g>
            </svg>
            """)
            let rgba = try await compare(drawing, label: "rotated-image-\(filtered)")
            let exportPixels = try bitmapPixels(drawing, 500, 500)
            if filtered {
                XCTAssertTrue(rgba == control)
                XCTAssertTrue(exportPixels == exported)
            } else {
                control = rgba
                exported = exportPixels
            }
        }
    }

    func testOffsetPaintPrecision() async throws {
        // Plain fills do not introduce opacity groups. At x=8 the blue edge
        // covers 9/16 of a pixel. Composite in premultiplied units, then round.
        for backdrop in [true, false] {
            var direct: [UInt8] = []
            for shifts in 0...2 {
                let dx = shifts * 4
                let effect = shifts > 0 ? "filter='url(#shift)'" : ""
                let blue = "<rect x='\(8-dx).4375' y='8' width='18.25' height='16' fill='blue' \(effect)/>"
                let layer = shifts == 2 ? "<g filter='url(#shift)'>\(blue)</g>" : blue
                let red = "<rect x='6' y='8' width='24' height='16' fill='red' fill-opacity='\(backdrop ? ".2" : ".8")'/>"
                let drawing = try scene("""
                <svg width="48" height="32">
                  <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
                    <feOffset dx="4"/>
                  </filter>
                  \(backdrop ? layer + red : red + layer)
                </svg>
                """)
                let pixels = try await compare(drawing, label: "offset-paint-\(backdrop)-\(shifts)")
                func rgba(_ x: Int) -> [UInt8] {
                    let i = (16 * 48 + x) * 4
                    return Array(pixels[i..<(i + 4)])
                }
                XCTAssertEqual(rgba(8), backdrop ? [51, 0, 115, 166] : [89, 0, 143, 233])
                XCTAssertEqual(rgba(16), backdrop ? [51, 0, 204, 255] : [0, 0, 255, 255])
                XCTAssertEqual(rgba(26), backdrop ? [51, 0, 140, 191] : [64, 0, 175, 239])
                if shifts > 0 { XCTAssertTrue(pixels == direct) } else { direct = pixels }
            }
        }
    }

    func testMarkerBackdropPrecision() async throws {
        // A 25% red marker over fractional blue coverage b leaves 0.75*b
        // in blue and 0.25 + 0.75*b in alpha. Round only after source-over.
        for variant in ["marker", "nested", "clip"] {
            let nested = variant == "nested"
            let foreground = variant == "clip"
                ? "<g clip-path='url(#box)'><rect width='48' height='32' opacity='.25' fill='red'/></g>"
                : "<path d='M4 16H16' marker-end='url(#tip)'/>"
            let opacity = nested ? ".5" : "1"
            var direct: [UInt8] = []
            for shifted in [false, true] {
                let dx = shifted ? 4 : 0
                let effect = shifted ? "filter='url(#shift)'" : ""
                let drawing = try scene("""
                <svg width="48" height="32">
                  <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
                    <feOffset dx="4"/>
                  </filter>
                  <marker id="tip" markerUnits="userSpaceOnUse" markerWidth="24" markerHeight="16" refX="12" refY="8">
                    <g opacity="\(opacity)"><rect width="24" height="16" fill="red" opacity="\(nested ? ".5" : ".25")"/></g>
                  </marker>
                  <clipPath id="box" clipPathUnits="objectBoundingBox">
                    <rect x="0.08333333333333333" y=".25" width=".5" height=".5"/>
                  </clipPath>
                  <path d="M\(8-dx).625 8 H\(26-dx).625 V24 H\(8-dx).4375 V12 H\(8-dx).625 Z"
                        fill="blue" \(effect)/>
                  \(foreground)
                </svg>
                """)
                let pixels = try await compare(drawing, label: "marker-backdrop-\(variant)-\(shifted)")
                func rgba(_ x: Int, _ y: Int = 16) -> [UInt8] {
                    let i = (y * 48 + x) * 4
                    return Array(pixels[i..<(i + 4)])
                }
                XCTAssertEqual(rgba(6), [64, 0, 0, 64])
                // At y=10 the left pixel has coverage 3/8 instead of 9/16.
                XCTAssertEqual(rgba(8, 10), [64, 0, 72, 135])
                XCTAssertEqual(rgba(8), [64, 0, 108, 171])
                XCTAssertEqual(rgba(16), [64, 0, 191, 255])
                XCTAssertEqual(rgba(26), [64, 0, 120, 183])
                if shifted { XCTAssertTrue(pixels == direct) } else { direct = pixels }
            }
        }
    }

    func testNestedGroupCoverage() async throws {
        // Save the blue backdrop on both the in-tile and spilled blend stack.
        // An inset red sibling must not change either fractional blue edge.
        for depth in [0, 5] {
            let start = String(repeating: "<g opacity='.9'>", count: depth)
            let end = String(repeating: "</g>", count: depth)
            var direct: [UInt8] = []
            for shifted in [false, true] {
                let dx = shifted ? 4 : 0
                let effect = shifted ? "filter='url(#shift)'" : ""
                let drawing = try scene("""
                <svg width="48" height="32">
                  <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
                    <feOffset dx="4"/>
                  </filter>
                  \(start)<g opacity=".75">
                    <rect x="\(8-dx).4375" y="8" width="18.1875" height="16" fill="blue" \(effect)/>
                    <g opacity=".5"><rect x="11" y="8" width="12" height="16" fill="red"/></g>
                  </g>\(end)
                </svg>
                """)
                let pixels = try await compare(drawing, label: "nested-coverage-\(depth)-\(shifted)")
                func rgba(_ x: Int) -> [UInt8] {
                    let i = (16 * 48 + x) * 4
                    return Array(pixels[i..<(i + 4)])
                }
                // Multiply 9/16, 10/16 and the opaque overlap by .75 * .9^depth
                // before converting to bytes. Red covers half the blue at x=16.
                XCTAssertEqual(rgba(8), depth == 0 ? [0, 0, 108, 108] : [0, 0, 64, 64])
                XCTAssertEqual(rgba(26), depth == 0 ? [0, 0, 120, 120] : [0, 0, 71, 71])
                XCTAssertEqual(rgba(16), depth == 0 ? [96, 0, 96, 191] : [56, 0, 56, 113])
                if shifted { XCTAssertTrue(pixels == direct) } else { direct = pixels }
            }
        }
    }

    func testTranslucentColorPrecision() async throws {
        var direct: [UInt8] = []
        for shifted in [false, true] {
            let dx = shifted ? 4 : 0
            let effect = shifted ? "filter='url(#shift)'" : ""
            let drawing = try scene("""
            <svg width="64" height="32">
              <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
                <feOffset dx="4"/>
              </filter>
              <g opacity=".5"><rect x="\(8-dx)" y="8" width="18" height="16" fill="#7f3fff" \(effect)/></g>
              <g opacity=".75"><path d="M\(44-dx) 4 l6 20 h-12 Z" fill="blue" \(effect)/></g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "color-precision-\(shifted)")
            func rgba(_ x: Int, _ y: Int) -> [UInt8] {
                let i = (y * 64 + x) * 4
                return Array(pixels[i..<(i + 4)])
            }
            XCTAssertEqual(rgba(12, 16), [64, 32, 128, 128])
            XCTAssertEqual(rgba(25, 16), [64, 32, 128, 128])
            // The two pixels at the marker tip each cover a triangle of area 6/40.
            for x in 43...44 { XCTAssertEqual(rgba(x, 4), [0, 0, 29, 29]) }
            if shifted { XCTAssertTrue(pixels == direct) } else { direct = pixels }
        }
    }

    func testTranslucentEdgePrecision() async throws {
        // Pixel centers on the gradient stops have pure blue and red.
        // Coverages 9/16 and 10/16 at 75% opacity round once to 108 and 120.
        for gradient in [false, true] {
            var direct: [UInt8] = []
            for shifted in [false, true] {
                let dx = shifted ? 4 : 0
                let effect = shifted ? "filter='url(#shift)'" : ""
                let drawing = try scene("""
                <svg width="48" height="32">
                  <linearGradient id="ink" gradientUnits="userSpaceOnUse" x1="\(8-dx).5" x2="\(32-dx).5">
                    <stop stop-color="blue"/><stop offset="1" stop-color="red"/>
                  </linearGradient>
                  <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
                    <feOffset dx="4"/>
                  </filter>
                  <g opacity=".75"><rect x="\(8-dx).4375" y="8" width="24.1875" height="16"
                    fill="\(gradient ? "url(#ink)" : "blue")" \(effect)/></g>
                </svg>
                """)
                let pixels = try await compare(drawing, label: "edge-precision-\(gradient)-\(shifted)")
                func rgba(_ x: Int) -> [UInt8] {
                    let i = (16 * 48 + x) * 4
                    return Array(pixels[i..<(i + 4)])
                }
                XCTAssertEqual(rgba(8), [0, 0, 108, 108])
                XCTAssertEqual(rgba(32), gradient ? [120, 0, 0, 120] : [0, 0, 120, 120])
                if shifted { XCTAssertTrue(pixels == direct) } else { direct = pixels }
            }
        }
    }

    func testGroupOpacityQuantization() async throws {
        // Full, 3/4 and 1/4 pixel coverage at half opacity, in premultiplied RGBA.
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for y in 8..<24 {
            for x in 18...42 {
                let alpha: UInt8 = x == 18 ? 96 : x == 42 ? 32 : 128
                let i = 4 * (y * 64 + x)
                expected[i + 2] = alpha
                expected[i + 3] = alpha
            }
        }
        for filtered in [false, true] {
            let x = filtered ? "2.25" : "18.25"
            let effect = filtered ? "filter='url(#shift)'" : ""
            let drawing = try scene("""
            <svg width="64" height="32">
              <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
                <feOffset dx="16"/>
              </filter>
              <g opacity=".5"><rect x="\(x)" y="8" width="24" height="16" fill="blue" \(effect)/></g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "half-opacity-\(filtered)")
            XCTAssertEqual(zip(pixels, expected).filter { $0 != $1 }.count, 0)
        }
    }

    func testInlineTextBackdrop() async throws {
        // An isolated span sees the first H, but not the blue rectangle outside it.
        for (input, color) in [("BackgroundImage", "lime"), ("BackgroundAlpha", "black")] {
            let drawing = try scene("""
            <svg width="96" height="48">
              <filter id="copy" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="48">
                <feOffset in="\(input)" dx="48"/>
              </filter>
              <rect x="2" y="2" width="8" height="8" fill="blue"/>
              <text font-size="24" fill="lime"><tspan style="isolation:isolate"><tspan x="8" y="36">H</tspan><tspan
                x="56" y="36" filter="url(#copy)" fill="red">H</tspan></tspan></text>
            </svg>
            """)
            let reference = try scene("""
            <svg width="96" height="48">
              <rect x="2" y="2" width="8" height="8" fill="blue"/>
              <text font-size="24" fill="lime"><tspan x="8" y="36">H</tspan><tspan
                x="56" y="36" fill="\(color)">H</tspan></text>
            </svg>
            """)
            let exported = try bitmapPixels(drawing, 96, 48)
            let control = try bitmapPixels(reference, 96, 48)
            let metal = try await compare(drawing, label: "inline-backdrop-\(input)")
            let explicit = try await compare(reference, label: "inline-copy-\(input)")
            for (actual, expected) in [(exported, control), (metal, explicit)] {
                XCTAssertEqual(zip(actual, expected).filter { $0 != $1 }.count, 0, input)
                XCTAssertEqual(actual[(6 * 96 + 54) * 4 + 3], 0)
            }
        }

        // A non-isolated span can still see the outer background. Its open
        // opacity group must not enter the copied stream or attenuate it twice.
        let source = try scene("""
        <svg width="96" height="48" enable-background="new">
          <filter id="copy" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="48">
            <feOffset in="BackgroundImage" dx="48"/>
          </filter>
          <rect x="2" y="2" width="8" height="8" fill="blue"/>
          <text font-size="24" fill="lime"><tspan opacity=".5"><tspan x="8" y="36">H</tspan><tspan
            x="56" y="36" filter="url(#copy)" fill="red">H</tspan></tspan></text>
        </svg>
        """)
        let copy = try scene("""
        <svg width="96" height="48">
          <rect x="2" y="2" width="8" height="8" fill="blue"/>
          <g opacity=".5"><rect x="50" y="2" width="8" height="8" fill="blue"/>
            <text font-size="24" fill="lime" x="8 56" y="36">HH</text>
          </g>
        </svg>
        """)
        let output = try await compare(source, label: "inline-backdrop-opacity")
        let direct = try await compare(copy, label: "inline-copy-opacity")
        XCTAssertEqual(zip(output, direct).filter { $0 != $1 }.count, 0)
        XCTAssertEqual(direct[(6 * 96 + 57) * 4 + 3], 128)
        XCTAssertEqual(output[(6 * 96 + 54) * 4 + 3], 128)
        let explicitFilter = try scene("""
        <svg width="96" height="48">
          <filter id="offset" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="48">
            <feOffset in="SourceGraphic" dx="48"/>
          </filter>
          <rect x="2" y="2" width="8" height="8" fill="blue"/>
          <g opacity=".5">
            <text font-size="24" fill="lime" x="8" y="36">H</text>
            <g filter="url(#offset)">
              <rect x="2" y="2" width="8" height="8" fill="blue"/>
              <text font-size="24" fill="lime" x="8" y="36">H</text>
            </g>
          </g>
        </svg>
        """)
        let filtered = try await compare(explicitFilter, label: "inline-explicit-offset")
        XCTAssertTrue(output == filtered)
        XCTAssertTrue(try bitmapPixels(source, 96, 48) == bitmapPixels(explicitFilter, 96, 48))
        XCTAssertTrue(try bitmapPixels(source, 96, 48) == bitmapPixels(copy, 96, 48))
    }

    func testInlineTextBlend() async throws {
        // Red screened over blue is magenta. In an isolated parent the child
        // screens over transparency instead and remains red.
        func document(_ span: String) throws -> SVGScene {
            try scene("""
            <svg width="80" height="80"><rect width="80" height="80" fill="blue"/>
              <text font-size="24" fill="red">\(span)<tspan x="52" y="65">H</tspan></text>
            </svg>
            """)
        }
        for (style, child, color) in [
            ("mix-blend-mode:screen", "", "magenta"),
            ("isolation:isolate", "mix-blend-mode:screen", "red")
        ] {
            let drawing = try document("""
            <tspan style="\(style)" x="8 52" y="30"><tspan style="\(child)">HH</tspan></tspan>
            """)
            let reference = try document("""
            <tspan x="8 52" y="30" fill="\(color)">HH</tspan>
            """)
            let exported = try bitmapPixels(drawing, 80, 80)
            let expected = try bitmapPixels(reference, 80, 80)
            let metal = try await compare(drawing, label: "inline-blend-\(color)")
            let explicit = try await compare(reference, label: "inline-explicit-\(color)")
            for (actual, control) in [(exported, expected), (metal, explicit)] {
                XCTAssertEqual(zip(actual, control).filter { $0 != $1 }.count, 0, style)
            }
        }
    }

    func testInlineTextMask() async throws {
        // The midpoint of the combined text box lies in the gap between the Hs.
        let reference = try scene("""
        <svg width="80" height="80"><text font-size="20" fill="red"><tspan x="8" y="30">H</tspan><tspan
          x="52" y="65">H</tspan></text></svg>
        """)
        let exportedReference = try bitmapPixels(reference, 80, 80)
        let metalReference = try await compare(reference, label: "inline-mask-reference")
        for (mode, content) in [("alpha", "HH"), ("luminance", "<tspan>H</tspan><tspan>H</tspan>")] {
            let drawing = try scene("""
            <svg width="80" height="80">
              <mask id="half" mask-type="\(mode)" maskContentUnits="objectBoundingBox"
                    maskUnits="userSpaceOnUse" x="0" y="0" width="80" height="80">
                <rect width=".5" height="1" fill="white"/>
              </mask>
              <text font-size="20" fill="red"><tspan x="8 52" y="30" mask="url(#half)">\(content)</tspan><tspan
                x="52" y="65">H</tspan></text>
            </svg>
            """)
            let exported = try bitmapPixels(drawing, 80, 80)
            let metal = try await compare(drawing, label: "inline-mask-\(mode)")
            XCTAssertTrue(exported == exportedReference, mode)
            XCTAssertTrue(metal == metalReference, mode)
            for pixels in [exported, metal] {
                func alpha(_ x: Int, _ y: Int) -> Int {
                    var sum = 0
                    for row in y..<(y + 20) {
                        for col in x..<(x + 20) { sum += Int(pixels[4 * (row * 80 + col) + 3]) }
                    }
                    return sum
                }
                XCTAssertEqual(alpha(52, 10), 0, mode)
                XCTAssertGreaterThan(alpha(8, 10), 0, mode)
                XCTAssertGreaterThan(alpha(52, 45), 0, mode)
            }
        }

        // A missing mask hides its descendants without clipping their hit regions.
        let missing = try scene("""
        <svg width="80" height="80"><text font-size="20" fill="red"><tspan x="8" y="30">H</tspan><tspan
          mask="url(#missing)"><tspan x="52" y="30">H</tspan></tspan><tspan x="52" y="65">H</tspan></text></svg>
        """)
        XCTAssertNotNil(missing.hitTest(.init(x: 58, y: 24)))
        let exported = try bitmapPixels(missing, 80, 80)
        let metal = try await compare(missing, label: "inline-mask-missing")
        XCTAssertTrue(exported == exportedReference)
        XCTAssertTrue(metal == metalReference)
    }

    func testInlineTextClipBox() async throws {
        // The left half-plane retains the first H and excludes the second.
        // A sibling outside the clipped span must remain visible.
        let reference = try scene("""
        <svg width="80" height="80"><text font-size="20" fill="red"><tspan x="8" y="30">H</tspan><tspan
          x="52" y="65">H</tspan></text></svg>
        """)
        let exportedReference = try bitmapPixels(reference, 80, 80)
        let metalReference = try await compare(reference, label: "inline-clip-reference")
        let drawing = try scene("""
        <svg width="80" height="80">
          <clipPath id="left"><rect width="40" height="80"/></clipPath>
          <text font-size="20" fill="red"><tspan clip-path="url(#left)"><tspan x="8" y="30">H</tspan><tspan
            x="52" y="30">H</tspan></tspan><tspan x="52" y="65">H</tspan></text>
        </svg>
        """)
        XCTAssertNotNil(drawing.hitTest(.init(x: 14, y: 24)))
        XCTAssertNil(drawing.hitTest(.init(x: 58, y: 24)))
        XCTAssertNotNil(drawing.hitTest(.init(x: 58, y: 59)))
        let exported = try bitmapPixels(drawing, 80, 80)
        let metal = try await compare(drawing, label: "inline-clip-descendants")
        XCTAssertTrue(exported == exportedReference)
        XCTAssertTrue(metal == metalReference)
        for pixels in [exported, metal] {
            func alpha(_ x: Int, _ y: Int) -> Int {
                (y..<(y + 20)).reduce(0) { sum, row in
                    sum + (x..<(x + 20)).reduce(0) { $0 + Int(pixels[4 * (row * 80 + $1) + 3]) }
                }
            }
            XCTAssertGreaterThan(alpha(8, 10), 0)
            XCTAssertEqual(alpha(52, 10), 0)
            XCTAssertGreaterThan(alpha(52, 45), 0)
        }
    }

    func testFixedTextClipBox() async throws {
        // A fixed 80-unit pen covers the square even when the text is shrunk.
        for transform in ["scale(.25)", "matrix(.25 .125 -.125 .25 0 0)", "scale(-.25 .5)"] {
            let drawing = try scene("""
            <svg width="80" height="80">
              <g clip-path="circle() stroke-box">
                <rect id="ink" x="20" y="20" width="40" height="40" fill="red"/>
                <text transform="translate(40 40) \(transform)" font-size="8" visibility="hidden"
                      vector-effect="non-scaling-stroke" stroke="blue" stroke-width="80">H</text>
              </g>
            </svg>
            """)
            // The small glyph sits within five units of (40,40). A round
            // 16-unit stroke reaches (45,40) but cannot reach (56,40).
            let visible = try scene("""
            <svg width="80" height="80">
              <text transform="translate(40 40) \(transform)" font-size="8" fill="none"
                    vector-effect="non-scaling-stroke" stroke="red" stroke-linejoin="round"
                    stroke-width="16">H</text>
            </svg>
            """)
            let visibleBitmap = try bitmapPixels(visible, 80, 80)
            let visibleMetal = try await compare(visible, label: "fixed-ink-\(transform)")
            for pixels in [visibleBitmap, visibleMetal] {
                XCTAssertEqual(pixels[4 * (40 * 80 + 45) + 3], 255, transform)
                XCTAssertEqual(pixels[4 * (40 * 80 + 56) + 3], 0, transform)
            }
            XCTAssertEqual(drawing.hitTest(.init(x: 21, y: 21))?.instance.node, "ink")
            let exported = try bitmapPixels(drawing, 80, 80)
            let metal = try await compare(drawing, label: "fixed-text-\(transform)")
            for pixels in [exported, metal] {
                XCTAssertTrue(pixels == redSquarePixels(), transform)
                XCTAssertEqual(pixels[4 * (21 * 80 + 21) + 3], 255)
            }
        }
    }

    func testTextStrokeClipBox() async throws {
        let expected = redSquarePixels()
        // The cell of a small H lies inside the square. Its 80-unit pen
        // expands the clip enough to include all four corners without painting.
        for visibility in ["hidden", "collapse"] {
            let drawing = try scene("""
            <svg width="80" height="80">
              <g clip-path="circle() stroke-box">
                <rect id="ink" x="20" y="20" width="40" height="40" fill="red"/>
                <text x="40" y="40" font-size="8" visibility="\(visibility)"><tspan
                  stroke="blue" stroke-width="80">H</tspan></text>
              </g>
            </svg>
            """)
            XCTAssertEqual(drawing.hitTest(.init(x: 21, y: 21))?.instance.node, "ink")
            XCTAssertTrue(drawing.accessibility.isEmpty)
            let exported = try bitmapPixels(drawing, 80, 80)
            let metal = try await compare(drawing, label: "text-stroke-box-\(visibility)")
            XCTAssertTrue(exported == expected, "Bitmap \(visibility)")
            XCTAssertTrue(metal == expected, "Metal \(visibility)")
        }
    }

    func testHiddenStrokeClipBox() async throws {
        // The hidden outline expands the box to [8,72]². Its inscribed circle
        // covers all four corners of the visible square (20√2 < 32).
        let expected = redSquarePixels()
        for visibility in ["hidden", "collapse"] {
            let drawing = try scene("""
            <svg width="80" height="80">
              <defs><rect id="box" width="20" height="20" stroke="context-stroke"
                          stroke-width="24" vector-effect="non-scaling-stroke"/></defs>
              <g clip-path="circle() stroke-box">
                <rect x="20" y="20" width="40" height="40" fill="red"/>
                <use href="#box" transform="translate(20 20) scale(2)" stroke="blue"
                     visibility="\(visibility)"/>
              </g>
            </svg>
            """)
            let exported = try bitmapPixels(drawing, 80, 80)
            let metal = try await compare(drawing, label: "stroke-box-\(visibility)")
            XCTAssertTrue(exported == expected, "Bitmap \(visibility)")
            XCTAssertTrue(metal == expected, "Metal \(visibility)")
        }
    }

    func testContextStrokeLineOrigin() async throws {
        // The second, unpainted rectangle gives the host height, even though
        // the recipient line alone has an empty object bounding box.
        for paint in ["g", "p"] {
            for onHost in [true, false] {
                let pivot = "transform-box='stroke-box' transform='scale(2)'"
                let drawing = try scene("""
                <svg width="128" height="96">
                  <defs>
                    <linearGradient id="g"><stop stop-color="red"/><stop offset="1" stop-color="red"/></linearGradient>
                    <pattern id="p" width="1" height="1" patternContentUnits="objectBoundingBox">
                      <rect width="1" height="1" fill="red" stroke="none"/>
                    </pattern>
                    <g id="target">
                      <line x1="40" y1="32" x2="56" y2="32" stroke="context-stroke" stroke-width="8"/>
                      <rect x="44" y="40" width="8" height="8" fill="none" stroke="none"/>
                    </g>
                    <use id="relay" href="#target" stroke="context-fill" \(onHost ? "" : pivot)/>
                  </defs>
                  <use href="#relay" fill="url(#\(paint))" \(onHost ? pivot : "")/>
                </svg>
                """)
                // Butt caps, pivot (40,28), scaled centerline y=36 and width 16.
                var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
                for y in 28..<44 {
                    for x in 40..<72 {
                        let i = 4 * (128 * y + x)
                        expected[i] = 255
                        expected[i + 3] = 255
                    }
                }
                let label = "line-\(paint)-host-\(onHost)"
                let exported = try bitmapPixels(drawing, 128, 96)
                let metal = try await compare(drawing, label: label)
                XCTAssertTrue(exported == expected, "Bitmap \(label)")
                XCTAssertTrue(metal == expected, "Metal \(label)")
            }
        }
    }

    func testContextStrokeOrigin() async throws {
        // The pen comes from the host, but its width belongs to the referenced rect.
        for (name, hostPaint, channel, onHost, pen) in [
            ("stroke", "stroke='red'", "context-stroke", false, true),
            ("fill", "fill='red'", "context-fill", true, true),
            ("gradient", "stroke='url(#g)'", "context-stroke", false, true),
            ("pattern", "stroke='url(#p)'", "context-stroke", true, true),
            ("none", "stroke='none'", "context-stroke", true, false),
            ("empty", "fill='url(#empty)'", "context-fill", false, false),
        ] {
            let transform = "transform-box='stroke-box' transform='scale(2)'"
            let drawing = try scene("""
            <svg width="128" height="96">
              <defs>
                <linearGradient id="g"><stop stop-color="red"/></linearGradient>
                <linearGradient id="empty"/>
                <pattern id="p" width="1" height="1" patternContentUnits="objectBoundingBox">
                  <rect width="1" height="1" fill="red" stroke="none"/>
                </pattern>
                <rect id="box" x="40" y="24" width="16" height="16" fill="red"
                      stroke="\(channel)" stroke-width="8" \(onHost ? "" : transform)/>
              </defs>
              <use href="#box" \(hostPaint) \(onHost ? transform : "")/>
            </svg>
            """)
            var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
            for y in (pen ? 20..<68 : 24..<56) {
                for x in (pen ? 36..<84 : 40..<72) {
                    let i = 4 * (y * 128 + x)
                    expected[i] = 255
                    expected[i + 3] = 255
                }
            }
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "context-origin-\(name)")
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }
    }

    func testStrokeServerOrigin() async throws {
        // The scaled fill begins at (40,24) without a pen. An 8-unit pen
        // instead keeps the outer top-left corner fixed at (36,20).
        for (name, stroke, pen) in [
            ("empty", "url(#empty) red", false), ("singular", "url(#singular)", false),
            ("singular-fallback", "url(#singular) red", true),
            ("negative", "url(#negative)", false), ("negative-fr", "url(#negative-fr)", true),
            ("zero", "url(#zero)", false),
            ("pattern-fallback", "url(#zero) red", true), ("inherited", "url(#derived)", true),
        ] {
            let onGroup = name == "zero" || name == "pattern-fallback"
            let transform = "transform-box='stroke-box' transform='scale(2)'"
            let drawing = try scene("""
            <svg width="128" height="96">
              <defs>
                <linearGradient id="empty"/>
                <linearGradient id="base"><stop stop-color="red"/><stop offset="1" stop-color="red"/></linearGradient>
                <linearGradient id="derived" href="#base"/>
                <linearGradient id="singular" href="#base" gradientTransform="scale(0)"/>
                <radialGradient id="negative" href="#base" r="-1"/>
                <radialGradient id="negative-fr" href="#base" fr="-1"/>
                <pattern id="zero" width="0" height="1"><rect width="1" height="1"/></pattern>
              </defs>
              <g \(onGroup ? transform : "")>
                <rect x="40" y="24" width="16" height="16" fill="red" stroke="\(stroke)" stroke-width="8"
                      \(onGroup ? "" : transform)/>
              </g>
            </svg>
            """)
            var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
            for y in (pen ? 20..<68 : 24..<56) {
                for x in (pen ? 36..<84 : 40..<72) {
                    let i = 4 * (y * 128 + x)
                    expected[i] = 255
                    expected[i + 3] = 255
                }
            }
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "stroke-server-\(name)")
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }
    }

    func testTspanTransformReference() async throws {
        func lettering(_ parent: String, _ span: String, _ stroke: String) throws -> SVGScene {
            try scene("""
            <svg width="128" height="96">
              <text x="40" y="56" font-size="16" \(parent)><tspan \(span) stroke="\(stroke)" stroke-width="8">A</tspan>B</text>
            </svg>
            """)
        }
        let parent = "transform-box='stroke-box' transform='scale(2 1)'"
        let span = "transform-box='fill-box' transform-origin='center' transform='skewX(30)'"
        for (name, source, expected, pivot) in [
            ("none", "none", "none", 40), ("absent", "url(#missing) none", "none", 40),
            ("color", "url(#missing) red", "red", 36),
        ] {
            let actual = try lettering(parent, span, source)
            let control = try lettering("transform='matrix(2 0 0 1 -\(pivot) 0)'", "", expected)
            let exported = try bitmapPixels(actual, 128, 96)
            XCTAssertTrue(exported.contains { $0 != 0 })
            XCTAssertTrue(try exported == bitmapPixels(control, 128, 96), "Bitmap \(name)")
            let a = try await compare(actual, label: "tspan-origin-\(name)")
            let b = try await compare(control, label: "tspan-explicit-\(name)")
            XCTAssertTrue(a == b, "Metal \(name)")
        }
    }

    func testContainerAndTextOrigins() async throws {
        let windows = try [PixelRegion(x: 17, y: 13, width: 72, height: 56)]
        // Fill union [32,64) × [24,40) doubles about (48,32). The gap remains transparent.
        for (name, body, intervals, rows) in [
            ("group", """
              <g transform-box="fill-box" transform-origin="center" transform="scale(2)" fill="red">
                <rect x="32" y="24" width="8" height="16"/>
                <g transform="translate(56 24)"><rect width="8" height="16"/></g>
              </g>
              """, [16..<32, 64..<80], 16..<48),
            ("pen", """
              <g transform-box="stroke-box" transform="scale(2)">
                <path d="M40 32H60" stroke-linecap="square" stroke="red" stroke-width="4"
                      vector-effect="non-scaling-stroke"/>
              </g>
              """, [39..<83], 31..<35),
        ] {
            let drawing = try scene("<svg width='128' height='96'>\(body)</svg>")
            var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
            for y in rows {
                for span in intervals {
                    for x in span {
                        let i = 4 * (y * 128 + x)
                        expected[i] = 255
                        expected[i + 3] = 255
                    }
                }
            }
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "container-origin-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }

        // Centered horizontal text keeps x=48 fixed regardless of the font advance.
        func lettering(_ attributes: String) throws -> SVGScene {
            try scene("""
                <svg width="128" height="96">
                  <text x="48" y="48" text-anchor="middle" font-size="16" \(attributes)>AB</text>
                </svg>
                """)
        }
        let actual = try lettering("transform-box='content-box' transform-origin='center' transform='scale(2 1)'")
        let control = try lettering("transform='matrix(2 0 0 1 -48 0)'")
        let exported = try bitmapPixels(actual, 128, 96)
        XCTAssertTrue(exported.contains { $0 != 0 })
        XCTAssertTrue(try exported == bitmapPixels(control, 128, 96))
        let a = try await compare(actual, label: "text-origin", replayRegions: windows)
        let b = try await compare(control, label: "text-explicit", replayRegions: windows)
        XCTAssertTrue(a == b)
    }

    func testStrokeBoxOriginMatchesExplicitPixels() async throws {
        let windows = try [PixelRegion(x: 13, y: 8, width: 64, height: 50),
                           PixelRegion(x: 43, y: 33, width: 76, height: 48)]
        // Scaling about the top left of the stroke keeps that corner fixed.
        // A non-scaling 4px pen extends just one local unit at scale 2.
        for (name, attributes, xRange, yRange) in [
            ("square", "transform-box='stroke-box'", 38..<86, 30..<38),
            ("fixed", "style='transform-box:border-box' vector-effect='non-scaling-stroke'", 39..<83, 31..<35),
            ("butt", "transform-box='stroke-box' stroke-linecap='butt'", 40..<80, 30..<38),
        ] {
            let drawing = try scene("""
            <svg width="128" height="96" stroke-linecap="square">
              <path d="M40 32H60" stroke="red" stroke-width="4" transform="scale(2)" \(attributes)/>
            </svg>
            """)
            var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
            for y in yRange {
                for x in xRange {
                    let i = 4 * (y * 128 + x)
                    expected[i] = 255
                    expected[i + 3] = 255
                }
            }
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "stroke-origin-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }
    }

    func testImageFillBoxOriginMatchesExplicitPixels() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='8'><rect width='8' height='8' fill='red'/></svg>"
        let windows = try [PixelRegion(x: 13, y: 8, width: 64, height: 50),
                           PixelRegion(x: 43, y: 33, width: 76, height: 48)]
        // The 32 × 16 target doubles about (56,32). Meet leaves its right half empty.
        for (name, source, attributes, endX) in [
            ("meet", "png;base64," + png, "transform-box='fill-box' preserveAspectRatio='xMinYMin meet'", 56),
            ("border", "png;base64," + png, "transform-box='border-box' stroke='blue' stroke-width='8' preserveAspectRatio='xMinYMin meet'", 56),
            ("slice", "png;base64," + png, "style='transform-box:content-box' preserveAspectRatio='xMidYMid slice'", 88),
            ("vector", "svg+xml;base64," + Data(svg.utf8).base64EncodedString(),
             "transform-box='fill-box' preserveAspectRatio='xMinYMin meet'", 56),
        ] {
            let drawing = try scene("""
            <svg width="128" height="96">
              <image x="40" y="24" width="32" height="16" href="data:image/\(source)"
                     transform-origin="50% 50%" transform="scale(2)" image-rendering="pixelated" \(attributes)/>
            </svg>
            """)
            var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
            for y in 16..<48 {
                for x in 24..<endX {
                    let i = 4 * (y * 128 + x)
                    expected[i] = 255
                    expected[i + 3] = 255
                }
            }
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "image-origin-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }
    }

    func testShapeFillBoxOriginMatchesExplicitPixels() async throws {
        let windows = try [PixelRegion(x: 13, y: 8, width: 64, height: 50),
                           PixelRegion(x: 43, y: 33, width: 76, height: 48)]
        // Scaling about (56,36) maps the rectangle to [24,88) × [12,60).
        var expected = [UInt8](repeating: 0, count: 128 * 96 * 4)
        for y in 12..<60 {
            for x in 24..<88 {
                let i = 4 * (y * 128 + x)
                expected[i + 2] = 255
                expected[i + 3] = 255
            }
        }
        for (name, attributes) in [
            ("fill", "transform-box='fill-box' transform-origin='center'"),
            ("content", "style='transform-box: content-box; transform-origin: 50% 50%'"),
            ("view", "transform-origin='56 36'"),
        ] {
            let drawing = try scene("""
            <svg width="128" height="96">
              <rect x="40" y="24" width="32" height="24" fill="blue" transform="scale(2)" \(attributes)/>
            </svg>
            """)
            let exported = try bitmapPixels(drawing, 128, 96)
            let metal = try await compare(drawing, label: "box-origin-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == expected, "Bitmap \(name)")
            XCTAssertTrue(metal == expected, "Metal \(name)")
        }
    }

    func testUseConicPatternMatchesExplicitPixels() async throws {
        let windows = try [PixelRegion(x: 13, y: 20, width: 64, height: 50),
                           PixelRegion(x: 43, y: 33, width: 76, height: 85)]
        // The conics have projected radius 52. The inner rectangle adds
        // 5 × 4 + 24 × 2 = 68 horizontally and 12 × 4 + 10 × 2 = 68 vertically.
        for (name, shape, matrix, radius) in [
            ("circle", "circle r='4'", "5 12 -12 5", 52),
            ("ellipse", "ellipse rx='4' ry='2'", "-5 12 24 10", 52),
            ("rounded", "rect x='-8' y='-4' width='16' height='8' rx='4' ry='2'", "5 12 24 10", 120),
        ] {
            let drawing = try scene("""
            <svg width="128" height="128">
              <defs>
                <pattern id="p" width=".25" height="1" patternContentUnits="objectBoundingBox">
                  <rect width=".125" height="1" fill="blue"/>
                </pattern>
                <g id="motif">
                  <\(shape) transform="matrix(\(matrix) 64 64)" fill="none"/>
                  <rect x="16" y="16" width="96" height="96" fill="context-fill"/>
                </g>
              </defs>
              <use href="#motif" fill="url(#p)"/>
            </svg>
            """)
            let exported = try bitmapPixels(drawing, 128, 128)
            let metal = try await compare(drawing, label: "use-\(name)-pattern", replayRegions: windows)
            let period = radius / 2
            let origin = 64 - radius
            var expected = [UInt8](repeating: 0, count: 128 * 128 * 4)
            for y in 16..<112 {
                for x in 16..<112 where (x - origin) % period < period / 2 {
                    let i = 4 * (y * 128 + x)
                    expected[i + 2] = 255
                    expected[i + 3] = 255
                }
            }
            XCTAssertTrue(exported == expected, "Bitmap stripe coverage: \(name)")
            XCTAssertTrue(metal == expected, "Metal stripe coverage: \(name)")
        }
    }

    func testAffineObjectBoxFilterMatchesExplicitPixels() async throws {
        let (cases, windows) = try affineBoxControls()
        for (name, shape, transform, unitRect, explicitRect, inside, outside) in cases {
            func drawing(_ area: String, _ primitive: String) throws -> SVGScene {
                try scene("""
                <svg width="128" height="100">
                  <defs>
                    <\(shape) id="shape" stroke="black" stroke-width="8" stroke-linejoin="round"/>
                    <filter id="f" \(area)><feFlood flood-color="blue" \(primitive)/></filter>
                  </defs>
                  <g filter="url(#f)"><use href="#shape" transform="matrix(\(transform))"/></g>
                </svg>
                """)
            }
            let canvas = "filterUnits='userSpaceOnUse' x='0' y='0' width='128' height='100'"
            // No filter or transformed geometry in the control.
            let reference = try scene("<svg width='128' height='100'><rect fill='blue' \(explicitRect)/></svg>")
            let exported = try bitmapPixels(reference, 128, 100)
            let metal = try await compare(reference, label: "filter-explicit-\(name)", replayRegions: windows)
            let region = try drawing("x='0' y='0' " + unitRect, "")
            let content = try drawing(canvas + " primitiveUnits='objectBoundingBox'", "x='0' y='0' " + unitRect)
            for (kind, actual) in [("region", region), ("primitive", content)] {
                let label = "filter-\(kind)-\(name)"
                let exportPixels = try bitmapPixels(actual, 128, 100)
                let metalPixels = try await compare(actual, label: label, replayRegions: windows)
                XCTAssertTrue(exportPixels == exported, label)
                XCTAssertTrue(metalPixels == metal, label)
                for pixels in [exportPixels, metalPixels] {
                    for (point, alpha) in [(inside, UInt8(255)), (outside, 0)] {
                        let i = 4 * (point.1 * 128 + point.0)
                        XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], label)
                    }
                }
            }
        }
    }

    func testAffineObjectBoxMaskMatchesExplicitPixels() async throws {
        let (cases, windows) = try affineBoxControls()
        for (name, shape, transform, unitRect, explicitRect, inside, outside) in cases {
            func drawing(_ area: String, _ content: String) throws -> SVGScene {
                try scene("""
                <svg width="128" height="100">
                  <defs>
                    <\(shape) id="shape" fill="blue" stroke="blue" stroke-width="8" stroke-linejoin="round"/>
                    <mask id="m" mask-type="alpha" \(area)>
                      <rect fill="white" \(content)/>
                    </mask>
                  </defs>
                  <g mask="url(#m)"><use href="#shape" transform="matrix(\(transform))"/></g>
                </svg>
                """)
            }
            let canvas = "maskUnits='userSpaceOnUse' x='0' y='0' width='128' height='100'"
            let reference = try drawing(canvas, explicitRect)
            let exported = try bitmapPixels(reference, 128, 100)
            let metal = try await compare(reference, label: "mask-explicit-\(name)", replayRegions: windows)
            // Exercise the default region units independently of the content mapping.
            let region = try drawing("x='0' y='0' " + unitRect, "width='128' height='100'")
            let content = try drawing(canvas + " maskContentUnits='objectBoundingBox'", unitRect)
            for (kind, actual) in [("region", region), ("content", content)] {
                let label = "mask-\(kind)-\(name)"
                let exportPixels = try bitmapPixels(actual, 128, 100)
                let metalPixels = try await compare(actual, label: label, replayRegions: windows)
                XCTAssertTrue(exportPixels == exported, label)
                XCTAssertTrue(metalPixels == metal, label)
                for pixels in [exportPixels, metalPixels] {
                    for (point, alpha) in [(inside, UInt8(255)), (outside, 0)] {
                        let i = 4 * (point.1 * 128 + point.0)
                        XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], label)
                    }
                }
            }
        }
    }

    func testAffineObjectBoxClipMatchesExplicitPixels() async throws {
        let (cases, windows) = try affineBoxControls()
        for (name, shape, transform, unitRect, explicitRect, inside, outside) in cases {
            func drawing(_ normalized: Bool) throws -> SVGScene {
                let units = normalized ? "objectBoundingBox" : "userSpaceOnUse"
                return try scene("""
                <svg width="128" height="100">
                  <defs>
                    <\(shape) id="shape" fill="blue" stroke="blue" stroke-width="8" stroke-linejoin="round"/>
                    <clipPath id="crop" clipPathUnits="\(units)"><rect \(normalized ? unitRect : explicitRect)/></clipPath>
                  </defs>
                  <g clip-path="url(#crop)"><use href="#shape" transform="matrix(\(transform))"/></g>
                </svg>
                """)
            }
            let actual = try drawing(true), reference = try drawing(false)
            let exported = try bitmapPixels(actual, 128, 100)
            let metal = try await compare(actual, label: "object-box-\(name)", replayRegions: windows)
            let explicit = try await compare(reference, label: "object-box-explicit-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == (try bitmapPixels(reference, 128, 100)), name)
            XCTAssertTrue(metal == explicit, name)
            for pixels in [exported, metal] {
                for (point, alpha) in [(inside, UInt8(255)), (outside, 0)] {
                    let i = 4 * (point.1 * 128 + point.0)
                    XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], name)
                }
            }
        }
    }

    func testCircleClipOnAffineFillBoxMatchesExplicitPixels() async throws {
        try await checkAffineCircleClip(withStroke: true)
    }

    func testCircleClipOnUnstrokedGeometryMatchesExplicitPixels() async throws {
        try await checkAffineCircleClip(withStroke: false)
    }

    private func checkAffineCircleClip(withStroke: Bool) async throws {
        let stroke = withStroke ? #"stroke="blue" stroke-width="8" stroke-linejoin="round""# : ""
        let clip = withStroke ? "circle() fill-box" : "circle()"
        let label = withStroke ? "fill-box" : "unstroked"
        let cases = [
            ("triangle", "polygon points='0,0 40,0 0,30'", ".6 .8 -.8 .6 64 20", 64, 36, 16, (64, 36), (46, 36)),
            ("arch", "path d='M0 0 Q0 40 40 0 Z'", "1 0 1 1 40 30", 60, 40, 10, (54, 36), (72, 36)),
        ]
        for (name, shape, transform, cx, cy, radius, inside, outside) in cases {
            func drawing(_ clip: String) throws -> SVGScene {
                try scene("""
                <svg width="128" height="100">
                  <defs>
                    <\(shape) id="shape" fill="blue" \(stroke)/>
                    <clipPath id="ref"><circle cx="\(cx)" cy="\(cy)" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="matrix(\(transform))"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip), reference = try drawing("url(#ref)")
            let exported = try bitmapPixels(actual, 128, 100)
            let windows = try [
                PixelRegion(x: 32, y: 25, width: 64, height: 50),
                PixelRegion(x: 32, y: 0, width: 64, height: 100),
                PixelRegion(x: 0, y: 25, width: 128, height: 50),
                PixelRegion(x: 17, y: 19, width: 92, height: 61),
            ]
            let metal = try await compare(actual, label: "\(label)-\(name)", replayRegions: windows)
            let explicit = try await compare(reference, label: "\(label)-reference-\(name)", replayRegions: windows)
            XCTAssertTrue(exported == (try bitmapPixels(reference, 128, 100)), name)
            XCTAssertTrue(metal == explicit, name)
            if !withStroke && name == "triangle" {
                // Relative to (64,20), the two edges are 3x+4y=0 and 4x-3y=0.
                // Inside the clip, their corner triangles have legs 1/2 and
                // 2/3. Check both sides of the tie and a non-tie trapezoid.
                let samples: [(Int, Int, Double)] = [
                    (53, 27, 1.0/6), (54, 27, 5.0/6), (50, 30, 5.0/6),
                    (68, 25, 1.0/6), (68, 26, 5.0/6), (71, 29, 1.0/6),
                    (74, 33, 1.0/6), (74, 34, 5.0/6), (55, 26, 5.0/8),
                ]
                for (x, y, area) in samples {
                    let i = 4 * (y * 128 + x)
                    let alpha = UInt8((area * 255).rounded(.toNearestOrEven))
                    for pixels in [metal, explicit] {
                        XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], "pixel (\(x), \(y))")
                    }
                }
            }
            for pixels in [exported, metal] {
                for ((px, py), covered) in [(inside, true), (outside, false)] {
                    let i = 4 * (py * 128 + px)
                    let alpha: UInt8 = covered ? 255 : 0
                    XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], name)
                }
            }
        }
    }

    func testCircleClipOnAffineDescendantPolylineAndPolygonMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        func localPath(_ clip: String) throws -> SVGScene {
            try scene("""
            <svg width="128" height="100">
              <clipPath id="local"><circle cx="64" cy="62" r="17"/></clipPath>
              <path d="M40 50 H88 V74" stroke="blue" stroke-width="10" stroke-linecap="square"
                    fill="none" clip-path="\(clip)"/>
            </svg>
            """)
        }
        let local = try localPath("circle() stroke-box")
        let reference = try localPath("url(#local)")
        let exported = try bitmapPixels(local, width, height)
        let metal = try await compare(local, label: "local-straight-path")
        let explicitMetal = try await compare(reference, label: "local-straight-path-reference")
        XCTAssertTrue(exported == (try bitmapPixels(reference, width, height)))
        XCTAssertTrue(metal == explicitMetal)
        for pixels in [exported, metal] {
            XCTAssertEqual(pixels[4 * (50 * width + 64) + 3], 255)
            XCTAssertEqual(pixels[4 * (50 * width + 42) + 3], 0)
        }
        let miterClip = 15.4 + 3.75 * sqrt(2.0)
        let cases = [
            ("bevel", "bevel", "butt", 4.0, 64.0, 57.7, 18.4),
            ("round", "round", "round", 4.0, 64.0, 57.2, 19.4),
            ("miter-square", "miter", "square", 4.0, 64.0, 57.2, 21.4),
            ("miter-clip", "miter-clip", "butt", 1.25, 64 + (miterClip - 18.4) / 2, 57.7, (miterClip + 18.4) / 2),
            ("polygon", "bevel", "square", 4.0, 70 + 5 / sqrt(5.0) - 5 / sqrt(13.0),
             51.5 + 7.5 / sqrt(13.0), 14.5 + 7.5 / sqrt(13.0)),
        ]
        for (name, join, cap, limit, centerX, centerY, radius) in cases {
            let closed = name == "polygon"
            let transform = closed ? "matrix(-1 0 1 2 76 42)" : "matrix(.6 .8 -.8 .6 64 50)"
            let tag = closed ? "polygon" : "polyline"
            let points = closed ? "0,0 24,0 0,12 0,0" : "-24,0 24,0 24,24"
            func drawing(clip: String, asPath: Bool = false) throws -> SVGScene {
                let d = closed ? "M0 0 H24 L0 12 Z" : "M-24 0 H24 V24"
                let geometry = asPath ? "path d='\(d)'" : "\(tag) points='\(points)'"
                return try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    <\(geometry) id="shape" fill="none" stroke="blue" stroke-width="10"
                            stroke-linejoin="\(join)" stroke-linecap="\(cap)" stroke-miterlimit="\(limit)"
                            vector-effect="\(closed ? "non-scaling-stroke" : "none")"/>
                    <clipPath id="circle"><circle cx="\(centerX)" cy="\(centerY)" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let windows = try [
                PixelRegion(x: 32, y: 25, width: 64, height: 50),
                PixelRegion(x: 32, y: 0, width: 64, height: 100),
                PixelRegion(x: 0, y: 25, width: 128, height: 50),
                PixelRegion(x: 17, y: 19, width: 92, height: 61),
            ]
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-straight-contour-\(name)", replayRegions: windows)
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-straight-contour-reference-\(name)", replayRegions: windows)
            XCTAssertTrue(metalPixels == expectedMetal, name)
            let path = try drawing(clip: "circle() stroke-box", asPath: true)
            let pathExport = try bitmapPixels(path, width, height)
            let pathMetal = try await compare(path, label: "affine-straight-path-\(name)", replayRegions: windows)
            XCTAssertTrue(pathExport == exportPixels, name)
            XCTAssertTrue(pathMetal == expectedMetal, name)
            if !closed {
                // The strip |4(x-64) - 3(y-50)| <= 25 cuts these cells
                // into triangles of area 1/6 and their complements.
                for (x, y, sixths) in [(66, 44, 1.0), (66, 45, 5.0), (55, 46, 5.0), (55, 47, 1.0)] {
                    let alpha = UInt8((255 * sixths / 6).rounded(.toNearestOrEven))
                    let i = 4 * (y * width + x)
                    for pixels in [metalPixels, expectedMetal, pathMetal] {
                        XCTAssertEqual(Array(pixels[i..<i+4]), [0, 0, alpha, alpha], name)
                    }
                }
            }
            let inside = closed ? (70, 42) : (68, 55)
            let outside = closed ? (55, 40) : (54, 36)
            for pixels in [exportPixels, metalPixels, pathExport, pathMetal] {
                XCTAssertEqual(pixels[4 * (inside.1 * width + inside.0) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (outside.1 * width + outside.0) + 3], 0, name)
            }
        }
    }

    func testCircleClipOnAffineDescendantBezierCurvesMatchesExplicitPixels() async throws {
        let width = 128, height = 100
        let caps = [("butt", 5 / sqrt(2.0)), ("round", 5.0), ("square", 5 * sqrt(2.0))]
        var cases = caps.map { cap, top in
            (cap, "M-14.4 19.2 Q-19.2 -14.4 14.4 -19.2", "matrix(.6 .8 -.8 .6 64 50)",
             64.0, 50 + (top - 17) / 2, (top + 17) / 2)
        }
        cases.append(("miter-clip", "M1 -17 C8.5 -9.5 -11 -2 -12 0 L23 14",
                      "matrix(-1 0 1 2 64 55)", 61.3125, 53.5, 20.3125))
        for (name, path, transform, centerX, centerY, radius) in cases {
            let clippedJoin = name == "miter-clip"
            func drawing(clip: String) throws -> SVGScene {
                try scene("""
                <svg width="\(width)" height="\(height)">
                  <defs>
                    <path id="shape" d="\(path)" fill="none" stroke="blue" stroke-width="10"
                          stroke-linecap="\(clippedJoin ? "butt" : name)" stroke-linejoin="\(clippedJoin ? "miter-clip" : "miter")"
                          stroke-miterlimit="1.125" vector-effect="\(clippedJoin ? "non-scaling-stroke" : "none")"/>
                    <clipPath id="circle"><circle cx="\(centerX)" cy="\(centerY)" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#shape" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing(clip: "circle()")
            let expected = try drawing(clip: "url(#circle)")
            let exportPixels = try bitmapPixels(actual, width, height)
            let metalPixels = try await compare(actual, label: "affine-bezier-\(name)")
            XCTAssertTrue(exportPixels == (try bitmapPixels(expected, width, height)), name)
            let expectedMetal = try await compare(expected, label: "affine-bezier-reference-\(name)")
            XCTAssertTrue(metalPixels == expectedMetal, name)
            let inside = clippedJoin ? (69, 66) : (64, 38)
            let outside = clippedJoin ? (51, 33) : (48, 43)
            for pixels in [exportPixels, metalPixels] {
                XCTAssertEqual(pixels[4 * (inside.1 * width + inside.0) + 3], 255, name)
                XCTAssertEqual(pixels[4 * (outside.1 * width + outside.0) + 3], 0, name)
            }
        }
    }

    func testCircleClipOnAffineDescendantArcJoinsMatchesExplicitPixels() async throws {
        let radius = 1600.0 / 28.8
        let tip = -0.6 * radius + sqrt(pow(radius - 5, 2) - pow(0.8 * radius, 2))
        func drawing(_ clip: String) throws -> SVGScene {
            try scene("""
            <svg width="128" height="100">
              <defs>
                <path id="shape" d="M38 8 Q20 8 0 0 Q-4 8 -22 8" fill="none" stroke="blue"
                      stroke-width="10" stroke-linejoin="arcs" vector-effect="non-scaling-stroke"/>
                <clipPath id="expected"><circle cx="64" cy="\(40 + (21 + tip) / 2)" r="\((21 - tip) / 2)"/></clipPath>
              </defs>
              <g clip-path="\(clip)"><use href="#shape" transform="matrix(-1 0 1 2 64 40)"/></g>
            </svg>
            """)
        }
        let actual = try drawing("circle()")
        let expected = try drawing("url(#expected)")
        let exported = try bitmapPixels(actual, 128, 100)
        let metal = try await compare(actual, label: "affine-arcs")
        let explicitMetal = try await compare(expected, label: "affine-arcs-reference")
        XCTAssertTrue(exported == (try bitmapPixels(expected, 128, 100)))
        XCTAssertTrue(metal == explicitMetal)
        for pixels in [exported, metal] {
            XCTAssertEqual(pixels[4 * (35 * 128 + 64) + 3], 255)
            XCTAssertEqual(pixels[4 * (55 * 128 + 40) + 3], 0)
        }
    }

    func testCircleClipOnAffineDescendantBezierPointCapsMatchesExplicitPixels() async throws {
        let curve = "M-14.4 19.2 Q-19.2 -14.4 14.4 -19.2"
        let rotation = "matrix(.6 .8 -.8 .6 64 50)"
        let cases = [
            ("butt", curve + " M8 6 L8 6", rotation, "none", 13.5),
            ("round", "M8 6 Q8 6 8 6 " + curve, rotation, "none", 16.0),
            ("square", curve + " M8 6 C8 6 8 6 8 6", rotation, "none", 17.0),
            ("square", "M24 0 Q-12 -12 -24 0 M5 5 L5 5", "matrix(-1 0 1 2 64 50)", "non-scaling-stroke", 16.0),
        ]
        for (cap, data, transform, effect, radius) in cases {
            func drawing(_ clip: String) throws -> SVGScene {
                try scene("""
                <svg width="128" height="100">
                  <defs>
                    <path id="curve" d="\(data)" stroke="blue" fill="none" stroke-width="10"
                          stroke-linecap="\(cap)" vector-effect="\(effect)"/>
                    <clipPath id="expected"><circle cx="64" cy="\(33 + radius)" r="\(radius)"/></clipPath>
                  </defs>
                  <g clip-path="\(clip)"><use href="#curve" transform="\(transform)"/></g>
                </svg>
                """)
            }
            let actual = try drawing("circle()")
            let expected = try drawing("url(#expected)")
            let label = "bezier-point-\(cap)-\(effect)"
            let exported = try bitmapPixels(actual, 128, 100)
            let regions = try [
                PixelRegion(x: 32, y: 25, width: 64, height: 50),
                PixelRegion(x: 32, y: 0, width: 64, height: 100),
                PixelRegion(x: 0, y: 25, width: 128, height: 50),
                PixelRegion(x: 17, y: 19, width: 92, height: 61),
            ]
            let metal = try await compare(actual, label: label, replayRegions: regions)
            if cap == "square", effect == "none" {
                let bare = try await compare(drawing("none"), label: label + "-unclipped", replayRegions: regions)
                // Rotate (±5, ±5) around the projected point (64, 60).
                // The curve cannot reach this window beneath the clip center.
                let polygon = try scene("""
                <svg width="128" height="100">
                  <polygon points="65,53 57,59 63,67 71,61" fill="blue"/>
                </svg>
                """)
                let reference = try await compare(polygon, label: label + "-polygon", replayRegions: regions)
                let clippedPolygon = try scene("""
                <svg width="128" height="100">
                  <clipPath id="c"><circle cx="64" cy="50" r="17"/></clipPath>
                  <polygon clip-path="url(#c)" points="65,53 57,59 63,67 71,61" fill="blue"/>
                </svg>
                """)
                let clipped = try await compare(clippedPolygon, label: label + "-clipped-polygon",
                                                replayRegions: regions)
                let exportedBare = try bitmapPixels(drawing("none"), 128, 100)
                let exportedPolygon = try bitmapPixels(polygon, 128, 100)
                let exportedClipped = try bitmapPixels(clippedPolygon, 128, 100)
                for y in 53...67 {
                    let row = 4 * (y * 128 + 55)..<4 * (y * 128 + 73)
                    XCTAssertEqual(exportedBare[row], exportedPolygon[row], "Bitmap unclipped row \(y)")
                    XCTAssertEqual(exported[row], exportedClipped[row], "Bitmap clipped row \(y)")
                    XCTAssertEqual(bare[row], reference[row], "unclipped row \(y)")
                    XCTAssertEqual(metal[row], clipped[row], "clipped row \(y)")
                }
                // A unit-high slice along (65,53) -> (71,61) forms
                // a right triangle with base 3/4 at each of these corners.
                let coverage = UInt8((255.0 * 3 / 8).rounded())
                for (x, y) in [(65, 53), (68, 57)] {
                    let start = 4 * (128 * y + x)
                    for pixels in [exported, exportedBare, exportedPolygon, exportedClipped, metal, bare] {
                        XCTAssertEqual(Array(pixels[start..<start+4]), [0, 0, coverage, coverage])
                    }
                }
                // Coincident ink belongs to a single stroke even at partial opacity.
                let overlap = try scene("""
                <svg width="128" height="100">
                  <path d="M40 60 H88 M64 60 L64 60" fill="none" stroke="blue"
                        stroke-width="10" stroke-opacity=".5" stroke-linecap="square"/>
                </svg>
                """)
                let center = 4 * (128 * 60 + 64)
                for pixels in [try bitmapPixels(overlap, 128, 100), try await compare(overlap, label: label + "-overlap")] {
                    XCTAssertEqual(Array(pixels[center..<center+4]), [0, 0, 128, 128])
                }
                // A quarter-pixel gap still puts both contours in column 63.
                // One fill covers 3/8 + 3/8, then applies stroke opacity once.
                let adjacent = try scene("""
                <svg width="128" height="100">
                  <path d="M40 60 H58.375 M68.625 60 L68.625 60" fill="none" stroke="blue"
                        stroke-width="10" stroke-opacity=".5" stroke-linecap="square"/>
                </svg>
                """)
                let shared = 4 * (128 * 60 + 63)
                for pixels in [try bitmapPixels(adjacent, 128, 100), try await compare(adjacent, label: label + "-adjacent")] {
                    XCTAssertEqual(Array(pixels[shared..<shared+4]), [0, 0, 96, 96])
                }
                // The upper edge rises 4/3 per column. Its first two partial
                // pixels in column 66 cover 1/6 and 5/6 of a blue pixel.
                for (y, sixths) in [(54, 1.0), (55, 5.0)] {
                    let alpha = UInt8((255 * sixths / 6).rounded(.toNearestOrEven))
                    let i = 4 * (128 * y + 66)
                    XCTAssertEqual(Array(metal[i..<i+4]), [0, 0, alpha, alpha])
                }
            }
            let explicitMetal = try await compare(expected, label: label + "-reference")
            XCTAssertTrue(exported == (try bitmapPixels(expected, 128, 100)), label)
            XCTAssertTrue(metal == explicitMetal, label)
            for pixels in [exported, metal] {
                XCTAssertEqual(pixels[4 * (38 * 128 + 64) + 3], 255, label)
                XCTAssertEqual(pixels[4 * (47 * 128 + 43) + 3], 0, label)
                XCTAssertEqual(pixels[4 * (60 * 128 + 64) + 3], cap == "butt" ? 0 : 255, label)
            }
        }
    }

    func testGradientStrokeAndFilterMaskOrder() async throws {
        let s = try scene("""
          <svg width="128" height="96">
            <radialGradient id="g" fx="35%" fr="5%">
              <stop stop-color="red"/><stop offset="1" stop-color="blue"/>
            </radialGradient>
            <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="128" height="96">
              <feOffset dx="20"/>
            </filter>
            <mask id="m" mask-type="alpha">
              <rect width="56" height="96" fill="white"/>
              <circle cx="74" cy="50" r="12" fill="white"/>
            </mask>
            <rect x="12" y="8" width="100" height="24" stroke="url(#g)" stroke-width="6" fill="none" stroke-dasharray="8 4"/>
            <g opacity="0.5" filter="url(#f)" mask="url(#m)">
              <rect x="14" y="38" width="60" height="34" fill="red"/>
            </g>
            <text x="5" y="89" font-size="14" fill="none" stroke="url(#g)">SVG</text>
          </svg>
          """)
        let pixels = try await compare(s, label: "gradient-stroke")
        XCTAssertEqual(pixels[4 * (50 * 128 + 60) + 3], 0)
        XCTAssertEqual(Double(pixels[4 * (50 * 128 + 74) + 3]), 128, accuracy: 2)
    }

    func testExpansionLimits() async throws {
        let s = try scene("""
          <svg width="64" height="64"><path d="M0 2 H64" stroke="red" stroke-dasharray="0.00001 0.00001"/></svg>
          """)
        XCTAssertThrowsError(try SVGRecorder.record(s)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }
        let huge = try scene("""
          <svg width="64" height="64">
            <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="48">
              <feGaussianBlur stdDeviation="1000"/>
            </filter>
            <rect width="32" height="32" filter="url(#f)"/>
          </svg>
          """)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let list = try SVGRecorder.record(huge)
        // The center alpha is visible in floating point but rounds to zero in RGBA8.
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 0, y: 0, width: 64, height: 64),
                                        output: .linearSRGB)
        let probe = try MVGRenderer(device: device)
        let prepared = try await probe.prepare(probe.compile(list), request: request)
        let plan = prepared.work.plan
        let scans = plan.effects.values.flatMap { $0 }.filter { $0.scanAxis != nil }
        XCTAssertEqual(scans.compactMap(\.scanAxis).sorted(), [0, 1])
        XCTAssertTrue(scans.allSatisfy { !$0.compensatedScan })
        XCTAssertEqual(Set(scans.map(\.target)).count, 1)
        for scan in scans {
            XCTAssertEqual(plan.surfaces[scan.target].descriptor.pixelFormat, .rgba32Float)
        }
        let allocation = try AllocationPlan(plan, device: device, growth: 1, external: false, request: request)
        let requiredBytes = allocation.bytes
        let fitting = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20,
                                      gpuBytes: requiredBytes, inFlight: 1))
        let tile = try await fitting.render(fitting.compile(list), request: request)
        XCTAssertEqual(tile.texture.pixelFormat, .rgba16Float)
        func alpha(_ x: Int, _ y: Int) -> Double {
            var pixel = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &pixel) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
            }
            return Double(pixel.w)
        }
        // The center collects about 32² / (2π · 1000²), with a small truncation correction.
        XCTAssertEqual(alpha(16, 16), 0.000164, accuracy: 0.000002)
        XCTAssertEqual(alpha(60, 60), 0)
        let admitted = await fitting.usage()
        XCTAssertEqual(admitted.peakGPUBytes, requiredBytes)
        XCTAssertEqual(admitted.inFlight, 0)

        let capped = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20,
                                     gpuBytes: requiredBytes - 1, inFlight: 1))
        let rejected = try await capped.prepare(capped.compile(list), request: request)
        do {
            _ = try await capped.submit(rejected)
            XCTFail("Expected Gaussian blur submission to exceed the GPU budget")
        } catch MVGError.capacityExceeded {}
        let denied = await capped.usage()
        XCTAssertEqual(denied.gpuBytes, 0)
        XCTAssertEqual(denied.peakGPUBytes, 0)
        XCTAssertEqual(denied.inFlight, 0)
    }
}

extension ComparisonTests {
    func testTransparentGradientMaskCoverage() async throws {
        // White at zero alpha must retain its color until interpolation. At
        // the midpoint, luminance coverage is 0.5 * 0.5, alpha coverage 0.5.
        for mode in ["luminance", "alpha", "linear"] {
            let attributes = mode == "linear" ? "color-interpolation='linearRGB'" : "mask-type='\(mode)'"
            for segmented in [false, true] {
                let last = segmented ? "0.5" : "1"
                let extra = segmented ? "<stop offset='1' stop-color='red'/>" : ""
                let s = try scene("""
                  <svg width="96" height="64">
                    <linearGradient id="g">
                      <stop offset="0" stop-color="white" stop-opacity="0"/>
                      <stop offset="\(last)" stop-color="black"/>\(extra)
                    </linearGradient>
                    <mask id="m" \(attributes) transform="translate(90 0)">
                      <rect width="96" height="64" fill="url(#g)"/>
                    </mask>
                    <rect width="96" height="64" fill="blue" mask="url(#m)"/>
                  </svg>
                  """)
                let pixels = try await compare(s, label: "transparent-\(mode)-\(segmented)")
                let x = segmented ? 24 : 48
                let i = (32 * 96 + x) * 4
                XCTAssertEqual(Int(pixels[i + 3]), mode == "alpha" ? 128 : (mode == "linear" ? 27 : 64), accuracy: 4)
                XCTAssertEqual(pixels[i + 2], pixels[i + 3])
            }
        }
    }

    func testPatternFixedStrokeUsesViewport() async throws {
        for (parent, pattern, nested) in [("scale(1)", "scale(2)", false),
                                           ("scale(1 2)", "scale(1)", false),
                                           ("scale(1 2)", "scale(1)", true)] {
            let stroke = "<path d='M0 8 H16' stroke='red' stroke-width='2' vector-effect='non-scaling-stroke'/>"
            let inner = nested ? "<rect width='16' height='16' fill='url(#inner)'/>" : stroke
            let s = try scene("""
              <svg width="64" height="64"><defs>
                <pattern id="inner" width="16" height="16" patternUnits="userSpaceOnUse">\(stroke)</pattern>
                <pattern id="p" width="16" height="16" patternUnits="userSpaceOnUse"
                         patternTransform="\(pattern)">\(inner)</pattern>
              </defs><g transform="\(parent)"><rect width="64" height="64" fill="url(#p)"/></g></svg>
              """)
            let pixels = try await compare(s, label: "fixed-\(parent)-\(pattern)-\(nested)")
            let rows = (0..<64).filter { pixels[($0 * 64 + 4) * 4 + 3] > 127 }
            XCTAssertEqual(rows, [15, 16, 47, 48])
        }
    }
}

extension ComparisonTests {
    private func checkReferencePixels(_ drawing: SVGScene, label: String, regions: [PixelRegion],
                                      expected: (Int, Int) -> [UInt8]) async throws {
        let w = Int(drawing.bounds.size.width), h = Int(drawing.bounds.size.height)
        let reference = (0..<h).flatMap { y in (0..<w).flatMap { x in expected(x, y) } }
        let metal = try await compare(drawing, label: label, tolerance: 0.5, replayRegions: regions)
        let native = try bitmapPixels(drawing, w, h)
        for (backend, actual) in [("Bitmap", native), ("Metal", metal)] {
            let errors = zip(actual, reference).map { abs(Int($0) - Int($1)) }
            let index = try XCTUnwrap(errors.indices.max { errors[$0] < errors[$1] })
            let start = index / 4 * 4
            XCTAssertLessThanOrEqual(errors[index], 1,
                "\(label) \(backend) at (\(index / 4 % w), \(index / 4 / w)): \(actual[start..<start+4]), expected \(reference[start..<start+4])")
        }
    }

    private func pixelCoverage(_ x: Int, _ y: Int, in box: CGRect) -> Double {
        let w = max(0, min(Double(x + 1), box.maxX) - max(Double(x), box.minX))
        let h = max(0, min(Double(y + 1), box.maxY) - max(Double(y), box.minY))
        return w * h
    }

    func testFilterImageClipsFractionalEdgesOnce() async throws {
        let redPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
        let sources = [("fragment", "#tile"), ("bitmap", "data:image/png;base64,\(redPNG)")]
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let inset = CGRect(x: 10.5, y: 10.5, width: 12, height: 12)
        let oversized = #"x="4" y="4" width="28" height="28""#
        let insetPlacement = #"x="10.5" y="10.5" width="12" height="12""#
        let flood = #"<feFlood flood-color="blue"/>"#
        let variants = [
            ("first", "", "", oversized, region),
            ("later", flood, "", oversized, region),
            ("inset", "", "", insetPlacement, inset),
            ("named", "", flood + #"<feOffset in="image"/>"#, insetPlacement, inset),
        ]
        let crops = [try PixelRegion(x: 7, y: 8, width: 12, height: 12),
                     try PixelRegion(x: 17, y: 18, width: 10, height: 10)]
        for (source, href) in sources {
            for (variant, before, after, placement, expected) in variants {
                let drawing = try scene("""
                <svg width="40" height="36">
                  <defs>
                    <rect id="tile" x="-50" y="-50" width="100" height="100" fill="red"/>
                    <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16">
                      \(before)
                      <feImage result="image" href="\(href)" \(placement) preserveAspectRatio="none"/>
                      \(after)
                    </filter>
                  </defs>
                  <rect x="6" y="6" width="22" height="22" fill="blue" filter="url(#f)"/>
                </svg>
                """)
                try await checkReferencePixels(drawing, label: "feImage-\(source)-\(variant)", regions: crops) { x, y in
                    let alpha = UInt8((255 * self.pixelCoverage(x, y, in: expected)).rounded())
                    return [alpha, 0, 0, alpha]
                }
            }
        }
    }

    func testFilterImageSkewMatchesExplicitGeometry() async throws {
        let actual = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <defs>
            <rect id="tile" x="-60" width="120" height="120" fill="green"/>
            <filter id="f" filterUnits="userSpaceOnUse" x="40" y="40" width="120" height="120">
              <feImage href="#tile"/>
            </filter>
          </defs>
          <rect x="40" y="40" width="120" height="120" filter="url(#f)"
                transform="skewX(50) translate(-90)"/>
        </svg>
        """)
        // The image covers [-20, 100] × [40, 160] before clipping to the filter.
        // Apply x′ = x - 90 + y tan(50°) to the four corners of the intersection.
        let expected = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <polygon fill="green" points="-2.329856296,40 57.670143704,40 200.680574816,160 140.680574816,160"/>
        </svg>
        """)
        let native = try bitmapPixels(actual, 500, 500)
        let nativeReference = try bitmapPixels(expected, 500, 500)
        let metal = try await compare(actual, label: "feImage-skew")
        let metalReference = try await compare(expected, label: "feImage-explicit-parallelogram")
        for (backend, pixels, reference) in [("Bitmap", native, nativeReference), ("Metal", metal, metalReference)] {
            let error = zip(pixels, reference).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(Double(error) / Double(reference.count), 0.1, backend)
        }
    }

    func testCompositePreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let inset = CGRect(x: 8.5, y: 10.5, width: 12, height: 12)
        let bounds = #"x="8.5" y="8.5" width="16" height="16""#
        let insetBounds = #"x="8.5" y="10.5" width="12" height="12""#
        let variants = [
            ("explicit", bounds, "", region, 1.0),
            ("implicit", "", "", region, 1.0),
            ("inset", insetBounds, "", inset, 0.4),
            ("named", bounds, #"<feFlood flood-color="red"/><feOffset in="ink"/>"#, region, 1.0),
            ("zero-blur", bounds, #"<feGaussianBlur stdDeviation="0"/>"#, region, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 8, width: 12, height: 12),
                     try PixelRegion(x: 17, y: 18, width: 10, height: 10)]
        for (label, placement, tail, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" \(bounds)>
                  <feComposite operator="arithmetic" k4="\(opacity)" result="ink" \(placement)/>
                  \(tail)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "feComposite-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testFloodPreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let inset = CGRect(x: 8.5, y: 10.5, width: 12, height: 12)
        let shifted = CGRect(x: 9.5, y: 10.5, width: 11, height: 12)
        let bounds = #"x="8.5" y="8.5" width="16" height="16""#
        let clipped = #"x="4.5" y="10.5" width="16" height="12""#
        let prior = #"<feFlood flood-color="red"/>"#
        let named = prior + #"<feOffset in="ink"/>"#
        let zeroBlur = #"<feGaussianBlur stdDeviation="0"/>"#
        let variants = [
            ("first", "", bounds, "", region, 1.0, 1.0),
            ("default", "", "", "", region, 1.0, 1.0),
            ("group-opacity", "", bounds, "", region, 1.0, 0.5),
            ("offset", "", clipped, #"<feOffset dx="1"/>"#, shifted, 1.0, 1.0),
            ("first-zero-blur", "", clipped, zeroBlur, inset, 0.5, 1.0),
            ("later", prior, bounds, "", region, 1.0, 1.0),
            ("later-inset", prior, clipped, "", inset, 0.5, 1.0),
            ("named-first", "", bounds, named, region, 1.0, 1.0),
            ("named-later", prior, clipped, named + zeroBlur, inset, 0.5, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 8, width: 12, height: 12),
                     try PixelRegion(x: 17, y: 18, width: 10, height: 10)]
        for (label, before, placement, after, expected, floodOpacity, groupOpacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" \(bounds)>
                  \(before)
                  <feFlood flood-color="white" flood-opacity="\(floodOpacity)" result="ink" \(placement)/>
                  \(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" opacity="\(groupOpacity)" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "feFlood-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * floodOpacity * groupOpacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testFilterPrimitiveCropsFractionalOutputOnce() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let clipped = CGRect(x: 8.5, y: 12.5, width: 12, height: 8)
        let area = #"x="6.5" y="12.5" width="14" height="8" result="ink""#
        // The first composite produces opaque white across the surface. The
        // crop stays more than three sigma away from either end of the blur axis.
        let white = #"<feComposite operator="arithmetic" k4="1"/>"#
        let blur = #"<feGaussianBlur stdDeviation="0 1" \#(area)/>"#
        let variants = [
            ("blur", blur, "", clipped),
            ("explicit-zero-blur", #"<feGaussianBlur stdDeviation="0" \#(area)/>"#, "", clipped),
            ("offset", #"<feOffset dx="-1" \#(area)/>"#, "", clipped),
            ("color-matrix", #"<feColorMatrix type="saturate" values="1" \#(area)/>"#, "", clipped),
            ("named", blur, #"<feFlood flood-color="red"/><feOffset in="ink"/><feGaussianBlur stdDeviation="0"/>"#, clipped),
            ("new-coverage", blur, white, region),
        ]
        let crops = [try PixelRegion(x: 7, y: 11, width: 9, height: 8),
                     try PixelRegion(x: 16, y: 15, width: 10, height: 8)]
        for (label, primitive, after, expected) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16">
                  \(white)\(primitive)\(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "primitive-crop-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testMergePreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let clipped = CGRect(x: 8.5, y: 10.5, width: 12, height: 8)
        let area = #"x="6.5" y="10.5" width="14" height="8""#
        let first = #"<feMergeNode in="first"/>"#
        let second = #"<feMergeNode in="second"/>"#
        let twoLayers = first + second
        let twoLayerAlpha = 0.25 + 0.5 * (1 - 0.25)
        let variants = [
            ("single", first, area, "", clipped, 0.5),
            ("multiple", twoLayers, area, "", clipped, twoLayerAlpha),
            ("named", twoLayers + first, area,
             #"<feFlood flood-color="red"/><feOffset in="merged"/><feGaussianBlur stdDeviation="0"/>"#,
             clipped, 0.5 + twoLayerAlpha * (1 - 0.5)),
            ("implicit", twoLayers, "", "", region, twoLayerAlpha),
            ("empty", "", area, "", clipped, 0.0),
            ("new-coverage", twoLayers, area, #"<feComposite operator="arithmetic" k4="1"/>"#, region, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 9, height: 9),
                     try PixelRegion(x: 16, y: 14, width: 10, height: 10)]
        for (label, nodes, placement, after, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16">
                  <feComposite operator="arithmetic" k4="0.5" result="first"/>
                  <feComposite operator="arithmetic" k4="0.25" result="second"/>
                  <feMerge \(placement) result="merged">\(nodes)</feMerge>
                  \(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "merge-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testBiasedConvolutionKeepsPatternAlpha() async throws {
        // bias=-0.5.svg without the frame. The analytic reference composites
        // both .75 opacity layers before linearizing and averaging nine taps.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <pattern id="p" patternUnits="userSpaceOnUse" width="40" height="40">
            <rect width="20" height="20" fill="blue" opacity=".75"/>
            <rect x="10" y="10" width="20" height="20" fill="yellow" opacity=".75"/>
          </pattern>
          <filter id="f">
            <feConvolveMatrix bias="-.5" kernelMatrix=".1 .1 .1 .1 .1 .1 .1 .1 .1"/>
          </filter>
          <rect x="20" y="20" width="160" height="160" fill="url(#p)" filter="url(#f)"/>
        </svg>
        """)
        let expected = try XCTUnwrap(ConvolutionReference.pixels("filters/feConvolveMatrix/bias=-0.5.svg",
            over: [UInt8](repeating: 0, count: 500 * 500 * 4)))
        let metal = try await compare(drawing, label: "biased-pattern", replayRegions: [
            PixelRegion(x: 93, y: 91, width: 94, height: 99)
        ])
        for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
            guard let i = pixels.indices.first(where: { pixels[$0] != expected[$0] }) else { continue }
            XCTFail("pixel (\(i / 4 % 500),\(i / 2000)) channel \(i % 4): \(pixels[i]) != \(expected[i])")
        }
    }

    func testConvolutionPreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let clipped = CGRect(x: 8.5, y: 10.5, width: 12, height: 8)
        let area = #"x="6.5" y="10.5" width="14" height="8""#
        let identity = #"order="1" kernelMatrix="1""#
        // The output lies inside the vertical kernel's support on the
        // constant input, so the normalized kernel keeps the source alpha.
        let vertical = #"order="1 3" kernelMatrix="1 2 1" edgeMode="none""#
        let variants = [
            ("valid", vertical, area, "", clipped, 1.0, 1.0),
            ("preserve-alpha", vertical + #" preserveAlpha="true""#, area, "", clipped, 0.5, 0.5),
            ("invalid-kernel", #"order="3" kernelMatrix="1""#, area, "", clipped, 1.0, 1.0),
            ("named", vertical, area,
             #"<feFlood flood-color="red"/><feOffset in="convolved"/><feGaussianBlur stdDeviation="0"/>"#,
             clipped, 0.5, 0.5),
            ("implicit", identity, "", "", region, 1.0, 1.0),
            ("new-coverage", vertical, area, #"<feComposite operator="arithmetic" k4="1"/>"#, region, 0.5, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 9, height: 9),
                     try PixelRegion(x: 16, y: 14, width: 10, height: 10)]
        for (label, kernel, placement, after, expected, inputAlpha, outputAlpha) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16">
                  <feComposite operator="arithmetic" k4="\(inputAlpha)"/>
                  <feConvolveMatrix \(kernel) \(placement) result="convolved"/>
                  \(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "convolution-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * outputAlpha * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testLightingPreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let clipped = CGRect(x: 8.5, y: 10.5, width: 12, height: 8)
        let area = #"x="6.5" y="10.5" width="14" height="8""#
        // A constant height has normal (0, 0, 1), aligned with the light.
        // Diffuse lighting is opaque while specular alpha equals its peak channel.
        let light = #"<feDistantLight elevation="90"/>"#
        let diffuse = #"<feDiffuseLighting diffuseConstant="0.75" \#(area) result="lit">\#(light)</feDiffuseLighting>"#
        let specular = #"<feSpecularLighting specularConstant="0.5" specularExponent="4" \#(area) result="lit">\#(light)</feSpecularLighting>"#
        let white = #"<feComposite operator="arithmetic" k4="1"/>"#
        let variants = [
            ("diffuse", diffuse, "", clipped, 0.75, 1.0),
            ("specular", specular, "", clipped, 0.5, 0.5),
            ("named", specular, #"<feFlood flood-color="red"/><feOffset in="lit"/><feGaussianBlur stdDeviation="0"/>"#,
             clipped, 0.5, 0.5),
            ("implicit", #"<feDiffuseLighting diffuseConstant="0.75">\#(light)</feDiffuseLighting>"#,
             "", region, 0.75, 1.0),
            ("invalid-exponent", #"<feSpecularLighting specularExponent="0" \#(area)>\#(light)</feSpecularLighting>"#,
             "", clipped, 0.0, 0.0),
            ("new-coverage", specular, white, region, 1.0, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 9, height: 9),
                     try PixelRegion(x: 16, y: 14, width: 10, height: 10)]
        for (label, lighting, after, expected, intensity, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16"
                        color-interpolation-filters="sRGB">
                  \(white)\(lighting)\(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "lighting-coverage-\(label)", regions: crops) { x, y in
                let coverage = self.pixelCoverage(x, y, in: expected)
                let channel = UInt8((255 * intensity * coverage).rounded())
                let alpha = UInt8((255 * opacity * coverage).rounded())
                return [channel, channel, channel, alpha]
            }
        }
    }

    func testTurbulenceClippedLatticeCoordinates() async throws {
        let reference = TurbulenceReference(seed: 1)
        for offset in [60000, -60000] {
            let drawing = try scene("""
            <svg width="48" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="\(offset)" y="\(-offset)" width="48" height="48">
                <feTurbulence x="\(Double(offset) + 3.25)" y="\(Double(-offset) + 4.5)" width="41.5" height="38.25"
                              baseFrequency="0.4" type="fractalNoise" numOctaves="2"/>
              </filter>
              <g transform="translate(\(-offset) \(offset))">
                <rect x="\(offset)" y="\(-offset)" width="48" height="48" filter="url(#f)"/>
              </g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "clipped lattice \(offset)", replayRegions: [
                PixelRegion(x: 2, y: 3, width: 21, height: 20),
                PixelRegion(x: 29, y: 31, width: 18, height: 14)
            ])
            var differences = [0, 0, 0, 0]
            for y in 0..<48 {
                for x in 0..<48 {
                    let left = max(Double(x), 3.25), right = min(Double(x + 1), 44.75)
                    let top = max(Double(y), 4.5), bottom = min(Double(y + 1), 42.75)
                    let area = max(0, right - left) * max(0, bottom - top)
                    let rgba = reference.rgba(x: (Double(offset) + (left + right) / 2) * 0.4,
                                              y: (Double(-offset) + (top + bottom) / 2) * 0.4,
                                              linear: true, octaves: 2, fractal: true)
                    for c in 0..<4 where Int(pixels[4 * (48 * y + x) + c]) != Int((255 * area * rgba[c]).rounded()) {
                        differences[c] += 1
                    }
                }
            }
            XCTAssertEqual(differences, [0, 0, 0, 0], "clipped lattice \(offset)")
        }
    }

    func testTurbulenceLargeLatticeCoordinates() async throws {
        let reference = TurbulenceReference(seed: 1)
        for offset in [60000, -60000] {
            let drawing = try scene("""
            <svg width="48" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="\(offset)" y="0" width="48" height="48">
                <feTurbulence baseFrequency="0.4" type="fractalNoise" numOctaves="2"/>
              </filter>
              <g transform="translate(\(-offset) 0)">
                <rect x="\(offset)" width="48" height="48" filter="url(#f)"/>
              </g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "noise lattice \(offset)", replayRegions: [
                PixelRegion(x: 7, y: 11, width: 31, height: 29)
            ])
            var differences = [0, 0, 0, 0]
            for i in 0..<(48 * 48) {
                let rgba = reference.rgba(x: (Double(offset + i % 48) + 0.5) * 0.4,
                                          y: (Double(i / 48) + 0.5) * 0.4,
                                          linear: true, octaves: 2, fractal: true)
                for c in 0..<4 where Int(pixels[4 * i + c]) != Int((255 * rgba[c]).rounded()) {
                    differences[c] += 1
                }
            }
            XCTAssertEqual(differences, [0, 0, 0, 0], "noise lattice \(offset)")
        }
    }

    func testTurbulenceIntermediatePrecision() async throws {
        let reference = TurbulenceReference(seed: 2)
        for space in ["linearRGB", "sRGB"] {
            let drawing = try scene("""
            <svg width="48" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="48">
                <feTurbulence baseFrequency="0.015625" seed="-1.5" color-interpolation-filters="\(space)" result="noise"/>
                <feComposite in="noise" in2="SourceGraphic" operator="arithmetic" k2="8" color-interpolation-filters="sRGB"/>
              </filter>
              <rect width="48" height="48" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "noise gain \(space)")
            var peak = [0, 0, 0, 0]
            for i in 0..<(48 * 48) {
                let rgba = reference.rgba(x: (Double(i % 48) + 0.5) / 64,
                                          y: (Double(i / 48) + 0.5) / 64, linear: space == "linearRGB")
                for c in 0..<4 {
                    let expected = Int((255 * min(1, 8 * rgba[c])).rounded())
                    peak[c] = max(peak[c], abs(expected - Int(pixels[4 * i + c])))
                }
            }
            print("noise gain \(space) RGBA peak \(peak)")
            XCTAssertLessThanOrEqual(peak.max()!, 1, space)
        }
    }

    func testTurbulencePreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 16, height: 16)
        let clipped = CGRect(x: 8.5, y: 10.5, width: 12, height: 8)
        let area = #"x="6.5" y="10.5" width="14" height="8""#
        let flat = #"type="fractalNoise" numOctaves="0" baseFrequency="0.08""#
        let variants = [
            ("explicit", flat, area, "", clipped, 0.5),
            ("implicit", #"type="fractalNoise" numOctaves="2" baseFrequency="0""#, "", "", region, 0.5),
            ("named", flat, area,
             #"<feFlood flood-color="red"/><feOffset in="noise"/><feGaussianBlur stdDeviation="0"/>"#, clipped, 0.5),
            ("negative-octaves", #"type="fractalNoise" numOctaves="-1""#, area, "", clipped, 0.0),
            ("zero-turbulence", #"numOctaves="0" baseFrequency="0.08""#, area, "", clipped, 0.0),
            ("new-coverage", flat, area, #"<feComposite operator="arithmetic" k4="1"/>"#, region, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 9, height: 9),
                     try PixelRegion(x: 16, y: 14, width: 10, height: 10)]
        for (label, noise, placement, after, expected, value) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="16" height="16"
                        color-interpolation-filters="sRGB">
                  <feTurbulence \(noise) \(placement) result="noise"/>
                  \(after)
                </filter>
              </defs>
              <rect x="7" y="7" width="25" height="25" fill="blue" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "noise-coverage-\(label)", regions: crops) { x, y in
                let coverage = self.pixelCoverage(x, y, in: expected)
                let channel = UInt8((255 * value * value * coverage).rounded())
                let alpha = UInt8((255 * value * coverage).rounded())
                return [channel, channel, channel, alpha]
            }
        }
    }

    func testStitchedTurbulencePreservesFractionalOutputCoverage() async throws {
        // 120 user units at the adjusted frequency 1/30 give four cells.
        // The fractional origin still selects lattice cell (1, 1).
        let area = CGRect(x: 40.5, y: 40.5, width: 120, height: 120)
        let drawing = try scene("""
        <svg width="176" height="176">
          <defs>
            <filter id="f" filterUnits="userSpaceOnUse" x="40.5" y="40.5" width="132" height="132"
                    color-interpolation-filters="sRGB">
              <feTurbulence baseFrequency="0.03" stitchTiles="stitch" x="40.5" y="40.5" width="120" height="120"/>
            </filter>
          </defs>
          <rect width="176" height="176" filter="url(#f)"/>
        </svg>
        """)
        let crops = [try PixelRegion(x: 38, y: 38, width: 25, height: 27),
                     try PixelRegion(x: 144, y: 145, width: 23, height: 24)]
        try await checkReferencePixels(drawing, label: "noise-coverage-stitched", regions: crops) { x, y in
            let coverage = self.pixelCoverage(x, y, in: area)
            guard coverage > 0 else { return [0, 0, 0, 0] }
            let centerX = (max(Double(x), area.minX) + min(Double(x + 1), area.maxX)) * 0.5
            let centerY = (max(Double(y), area.minY) + min(Double(y + 1), area.maxY)) * 0.5
            let color = StitchedNoise.sample(latticeX: centerX / 30, latticeY: centerY / 30)
            let alpha = min(1, color.w) * coverage
            return (0..<3).map { UInt8((255 * min(1, color[$0]) * alpha).rounded()) }
                + [UInt8((255 * alpha).rounded())]
        }
    }

    func testTilePreservesFractionalOutputCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 24, height: 24)
        let clipped = CGRect(x: 8.5, y: 10.5, width: 14, height: 14)
        // The one-unit offset leaves the first row of the four-unit tile
        // transparent. The other three rows carry the white fill's alpha.
        let stripe = """
        <feFlood x="12" y="12" width="4" height="4" flood-color="white" flood-opacity="0.5"/>
        <feOffset dy="1" result="shifted"/>
        """
        let area = #"x="6.5" y="10.5" width="16" height="14""#
        let tile = #"<feTile in="shifted" \#(area) result="tiles"/>"#
        let variants = [
            ("explicit", stripe, tile, "", clipped, true, 0.5),
            ("implicit", stripe, #"<feTile in="shifted"/>"#, "", region, true, 0.5),
            ("named", stripe, tile,
             #"<feFlood flood-color="red"/><feGaussianBlur in="tiles" stdDeviation="0"/>"#, clipped, true, 0.5),
            ("passthrough", #"<feComposite operator="arithmetic" k4="0.5"/>"#, "<feTile/>", "", region, false, 0.5),
            ("empty", stripe, #"<feTile in="shifted" width="0"/>"#, "", region, false, 0.0),
            ("new-coverage", stripe, tile, #"<feComposite in2="SourceGraphic" operator="arithmetic" k4="1"/>"#,
             region, false, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, source, primitive, after, expected, repeatsStripe, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(source)\(primitive)\(after)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "tile-coverage-\(label)", regions: crops) { x, y in
                guard !repeatsStripe || y % 4 != 0 else { return [0, 0, 0, 0] }
                let coverage = self.pixelCoverage(x, y, in: expected)
                let alpha = UInt8((255 * opacity * coverage).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testZeroRadiusBlurKeepsExistingFractionalCoverage() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 24, height: 24)
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let blur = #"<feGaussianBlur \#(area) stdDeviation="0"/>"#
        let opaque = #"<feComposite operator="arithmetic" k4="1"/>"#
        let variants = [
            ("same", flood + blur, painted, 0.5),
            ("enclosing", flood + #"<feGaussianBlur x="7" y="9.5" width="26" height="20" stdDeviation="0"/>"#,
             painted, 0.5),
            ("named", flood + #"<feFlood flood-color="red"/><feOffset in="paint" result="alias"/>"#
             + #"<feFlood flood-color="blue"/><feGaussianBlur in="alias" \#(area) stdDeviation="0"/>"# + blur,
             painted, 0.5),
            ("narrower", flood + #"<feGaussianBlur x="10.5" y="12.5" width="7" height="5" stdDeviation="0"/>"#,
             inner, 0.5),
            ("unclipped-input", opaque + blur, painted, 1.0),
            ("new-coverage", flood + blur + opaque, region, 1.0),
            ("paint-chain-merge", #"<feGaussianBlur in="FillPaint" stdDeviation="1"/>"# + flood + blur
             + "<feMerge><feMergeNode/></feMerge>", painted, 0.5),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "zero-blur-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testZeroRadiusMorphologyKeepsExistingFractionalCoverage() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let integral = CGRect(x: 12, y: 12, width: 12, height: 10)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let integralArea = #"x="12" y="12" width="12" height="10""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let integralFlood = #"<feFlood \#(integralArea) flood-color="white" flood-opacity="0.5"/>"#
        let dilate = #"<feMorphology \#(area) operator="dilate" radius="0"/>"#
        let variants = [
            ("same", flood + dilate, painted, 0.5),
            ("enclosing", flood + #"<feMorphology x="7" y="9.5" width="26" height="20" radius="0 0"/>"#,
             painted, 0.5),
            ("named", flood + #"<feFlood flood-color="red"/><feMorphology in="paint" \#(area) radius="-1"/>"#
             + dilate, painted, 0.5),
            ("narrower", flood + #"<feMorphology x="10.5" y="12.5" width="7" height="5"/>"#, inner, 0.5),
            ("unclipped-input", #"<feComposite operator="arithmetic" k4="1"/>"# + dilate, painted, 1.0),
            ("active-x", integralFlood + #"<feMorphology \#(integralArea) operator="dilate" radius="2 0"/>"#,
             integral, 0.5),
            ("active-y", integralFlood + #"<feMorphology \#(integralArea) operator="dilate" radius="0 2"/>"#,
             integral, 0.5),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "zero-morphology-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testErosionKeepsCoverageOfAlreadyClippedInput() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 11.5, y: 13.5, width: 6, height: 4)
        let dilated = CGRect(x: 10.5, y: 12, width: 13, height: 10)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let narrower = #"x="11.5" y="13.5" width="6" height="4""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let integralFlood = #"<feFlood x="12" y="12" width="12" height="10" flood-color="white" flood-opacity="0.5"/>"#
        func erode(_ radius: String, _ attributes: String = "") -> String {
            #"<feMorphology radius="\#(radius)" \#(attributes)/>"#
        }
        let selectInk = #"<feFlood flood-color="lime"/><feGaussianBlur in="ink" \#(enclosing) stdDeviation="0"/>"#
        // Min over integer translations of a constant rectangle equals the
        // coverage of its inset. An inactive axis leaves its edge untouched.
        let cases: [(String, String, CGRect)] = [
            ("vertical", flood + erode("0 2", area), painted.insetBy(dx: 0, dy: 2)),
            ("horizontal", flood + erode("2 0", area), painted.insetBy(dx: 2, dy: 0)),
            ("two-axes", flood + erode("2 1", area), painted.insetBy(dx: 2, dy: 1)),
            ("implicit", flood + erode("0 2"), painted.insetBy(dx: 0, dy: 2)),
            ("named", flood + #"<feFlood flood-color="lime"/>"# +
                erode("0 2", #"in="paint" \#(enclosing) result="ink""#) + selectInk, painted.insetBy(dx: 0, dy: 2)),
            ("narrower", flood + erode("2 1", narrower), inner),
            ("unclipped-input", #"<feComposite operator="arithmetic" k4="0.5"/>"# + erode("2 1", narrower), inner),
            ("dilate", integralFlood + #"<feMorphology operator="dilate" radius="2 0" x="10.5" y="11" width="13" height="12"/>"#,
             dilated),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, bounds) in cases {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "erosion-input-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * 0.5 * self.pixelCoverage(x, y, in: bounds)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testAlphaPreservingColorMatrixKeepsFractionalCoverage() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let enclosing = #"x="7" y="9.5" width="26" height="20""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        let flood = #"<feFlood \#(area) flood-color="red" flood-opacity="0.5" result="paint"/>"#
        let redToGreen = #"values="0 0 0 0 0 1 0 0 0 0 0 0 0 0 0 0 0 0 1 0""#
        let opaqueGreen = #"values="0 0 0 0 0 0 0 0 0 1 0 0 0 0 0 0 0 0 0 1""#
        let matrix = #"<feColorMatrix \#(area) \#(redToGreen)/>"#
        let variants = [
            ("same", flood + matrix, painted, 0.5),
            ("enclosing", flood + #"<feColorMatrix \#(enclosing) \#(redToGreen)/>"#, painted, 0.5),
            ("implicit", flood + #"<feColorMatrix \#(redToGreen)/>"#, painted, 0.5),
            ("named", flood + #"<feFlood flood-color="blue"/>"#
             + #"<feColorMatrix in="paint" \#(area) \#(redToGreen) result="tint"/>"#
             + #"<feFlood flood-color="red"/><feGaussianBlur in="tint" \#(area) stdDeviation="0"/>"#, painted, 0.5),
            ("narrower", flood + #"<feColorMatrix \#(narrower) \#(redToGreen)/>"#, inner, 0.5),
            ("unclipped-input", #"<feComposite operator="arithmetic" k4="1"/>"# + matrix, painted, 1.0),
            ("new-alpha", flood + #"<feColorMatrix \#(area) \#(opaqueGreen)/>"#, painted, 1.0),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "color-matrix-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [0, alpha, 0, alpha]
            }
        }
    }

    func testAlphaPreservingComponentTransferKeepsFractionalCoverage() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let enclosing = #"x="7" y="9.5" width="26" height="20""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        let flood = #"<feFlood \#(area) flood-color="red" flood-opacity="0.5" result="paint"/>"#
        let green = """
        <feFuncR type="linear" slope="0"/>
        <feFuncG type="linear" slope="0" intercept="1"/>
        <feFuncB type="linear" slope="0"/>
        """
        func transfer(_ attributes: String, alpha: String = "") -> String {
            "<feComponentTransfer \(attributes)>\(green)\(alpha)</feComponentTransfer>"
        }
        let identity = #"<feFuncA type="identity"/>"#
        let linear = #"<feFuncA type="linear" slope="1" intercept="0"/>"#
        let gamma = #"<feFuncA type="gamma" amplitude="1" exponent="1" offset="0"/>"#
        let table = #"<feFuncA type="table" tableValues="0 .25 .5 .75 1"/>"#
        let opaque = #"<feFuncA type="linear" slope="0" intercept="1"/>"#
        let discrete = #"<feFuncA type="discrete" tableValues="0 1"/>"#
        let selectPaint = #"in="paint" \#(area) result="tint""#
        let selectTint = #"<feFlood flood-color="red"/><feGaussianBlur in="tint" \#(area) stdDeviation="0"/>"#
        let variants = [
            ("default-alpha", flood + transfer(area), painted, 0.5, false),
            ("enclosing", flood + transfer(enclosing, alpha: identity), painted, 0.5, false),
            ("implicit-region", flood + transfer("", alpha: linear), painted, 0.5, false),
            ("named", flood + #"<feFlood flood-color="blue"/>"# + transfer(selectPaint, alpha: gamma) + selectTint,
             painted, 0.5, false),
            ("linear-table", flood + transfer(area, alpha: table), painted, 0.5, false),
            ("narrower", flood + transfer(narrower), inner, 0.5, false),
            ("unclipped-input", #"<feComposite operator="arithmetic" k4="1"/>"# + transfer(area), painted, 1.0, false),
            ("new-alpha", flood + transfer(area, alpha: opaque), painted, 1.0, false),
            ("discrete-alpha", flood + transfer(area, alpha: discrete), painted, 1.0, true),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, expected, opacity, thresholdsAlpha) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "component-transfer-coverage-\(label)", regions: crops) { x, y in
                let coverage = self.pixelCoverage(x, y, in: expected)
                if thresholdsAlpha, coverage < 1 { return [0, 0, 0, 0] }
                let alpha = UInt8((255 * opacity * coverage).rounded())
                return [0, alpha, 0, alpha]
            }
        }
    }

    func testHalfAlphaKeepsCoverageOfAlreadyClippedInput() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 11.5, y: 13.5, width: 6, height: 4)
        let expanded = CGRect(x: 8.5, y: 9.5, width: 24, height: 16)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let narrower = #"x="11.5" y="13.5" width="6" height="4""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let selectInk = #"<feFlood flood-color="lime"/><feGaussianBlur in="ink" \#(enclosing) stdDeviation="0"/>"#
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for kind in ["matrix", "transfer"] {
            func effect(_ attributes: String, gain: Double = 0.5, bias: Double = 0) -> String {
                if kind == "matrix" {
                    return #"<feColorMatrix \#(attributes) values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  0 0 0 \#(gain) \#(bias)"/>"#
                }
                return #"<feComponentTransfer \#(attributes)><feFuncA type="linear" slope="\#(gain)" intercept="\#(bias)"/></feComponentTransfer>"#
            }
            let cases: [(String, String, CGRect, Bool)] = [
                ("same", flood + effect(area), painted, false),
                ("implicit", flood + effect(""), painted, false),
                ("named", flood + #"<feFlood flood-color="lime"/>"# +
                    effect(#"in="paint" \#(enclosing) result="ink""#) + selectInk, painted, false),
                ("narrower", flood + effect(narrower), inner, false),
                ("unclipped", effect(narrower), inner, false),
                ("generates-alpha", flood + effect(enclosing, gain: 0, bias: 0.25), expanded, true),
            ]
            for (label, primitives, bounds, generatesAlpha) in cases {
                let drawing = try scene("""
                <svg width="44" height="40">
                  <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                    \(primitives)
                  </filter>
                  <rect width="44" height="40" fill="white" fill-opacity="0.5" filter="url(#f)"/>
                </svg>
                """)
                try await checkReferencePixels(drawing, label: "half-alpha-\(kind)-\(label)", regions: crops) { x, y in
                    let alpha = UInt8((255 * 0.25 * self.pixelCoverage(x, y, in: bounds)).rounded())
                    let rgb = generatesAlpha && self.pixelCoverage(x, y, in: painted) == 0 ? 0 : alpha
                    return [rgb, rgb, rgb, alpha]
                }
            }
        }
    }

    func testAlphaFiltersIntersectExistingFractionalCrop() async throws {
        let input = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let sharedEdge = CGRect(x: 8.5, y: 12.5, width: 12, height: 6)
        let fractionalInset = CGRect(x: 8.75, y: 10.75, width: 11.5, height: 9.5)
        let overlap = CGRect(x: 8.75, y: 9.5, width: 7.75, height: 16)
        let secondCrop = CGRect(x: 7.5, y: 12.5, width: 6.25, height: 12)
        let sliver = CGRect(x: 10.25, y: 10.5, width: 0.25, height: 10)
        let adjacent = CGRect(x: 10.5, y: 10.5, width: 8, height: 10)
        func area(_ box: CGRect) -> String {
            #"x="\#(box.minX)" y="\#(box.minY)" width="\#(box.width)" height="\#(box.height)""#
        }
        func flood(_ box: CGRect) -> String {
            #"<feFlood \#(area(box)) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        }
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for kind in ["matrix", "transfer"] {
            func halve(_ region: CGRect, _ attributes: String = "") -> String {
                if kind == "matrix" {
                    return #"<feColorMatrix \#(area(region)) \#(attributes) values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  0 0 0 0.5 0"/>"#
                }
                return #"<feComponentTransfer \#(area(region)) \#(attributes)><feFuncA type="linear" slope="0.5"/></feComponentTransfer>"#
            }
            let cases: [(String, String, CGRect, Double)] = [
                ("shared-edge", flood(input) + halve(sharedEdge), input.intersection(sharedEdge), 0.25),
                ("inset-in-same-pixel", flood(input) + halve(fractionalInset), input.intersection(fractionalInset), 0.25),
                ("overlap", flood(input) + halve(overlap), input.intersection(overlap), 0.25),
                ("named-chain", flood(input) + halve(overlap, #"result="half""#) + #"<feFlood flood-color="lime"/>"# +
                    halve(secondCrop, #"in="half""#), input.intersection(overlap).intersection(secondCrop), 0.125),
                ("touching-in-same-pixel", flood(sliver) + halve(adjacent), .zero, 0.25),
            ]
            for (label, primitives, box, opacity) in cases {
                let drawing = try scene("""
                <svg width="44" height="40">
                  <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                    \(primitives)
                  </filter>
                  <rect width="44" height="40" filter="url(#f)"/>
                </svg>
                """)
                try await checkReferencePixels(drawing, label: "alpha-crop-intersection-\(kind)-\(label)", regions: crops) { x, y in
                    let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: box)).rounded())
                    return [alpha, alpha, alpha, alpha]
                }
            }
        }
    }

    func testDisplacementIntermediatePrecision() async throws {
        // For an integer-aligned solid rectangle, bilinear sampling is
        // exactly the overlap of the translated pixel with the rectangle.
        func coverage(_ x: Double, _ y: Double) -> Double {
            max(0, min(x + 1, 44) - max(x, 20)) * max(0, min(y + 1, 40) - max(y, 16))
        }
        for scale in [64, -64, 0] {
            let arithmetic = scale == 0
            let consumer = arithmetic
                ? #"<feComposite in="moved" in2="SourceAlpha" operator="arithmetic" k2="8" k4="-2.75"/>"#
                : #"<feDisplacementMap in="SourceGraphic" in2="moved" scale="\#(scale)" xChannelSelector="A" yChannelSelector="A"/>"#
            let drawing = try scene("""
            <svg width="64" height="56">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="56" color-interpolation-filters="sRGB">
                <feFlood flood-color="red" result="control"/>
                <feDisplacementMap in="SourceGraphic" in2="control" scale="\(arithmetic ? 0.75 : 1.0)"
                                   xChannelSelector="R" yChannelSelector="G" result="moved"/>
                \(consumer)
              </filter>
              <rect x="20" y="16" width="24" height="24" fill="red" filter="url(#f)"/>
            </svg>
            """)
            let label = arithmetic ? "displaced arithmetic" : "displaced map \(scale)"
            let bytes = try await compare(drawing, label: label)
            var peak = [0, 0, 0, 0]
            for pixel in 0..<(64 * 56) {
                let x = Double(pixel % 64), y = Double(pixel / 64)
                let alpha: Double
                if arithmetic {
                    alpha = min(1, max(0, 8 * coverage(x + 0.375, y - 0.375) - 2.75))
                } else {
                    let delta = Double(scale) * (coverage(x + 0.5, y - 0.5) - 0.5)
                    alpha = coverage(x + delta, y + delta)
                }
                let value = Int((alpha * 255).rounded())
                for (channel, expected) in [value, 0, 0, value].enumerated() {
                    peak[channel] = max(peak[channel], abs(Int(bytes[4 * pixel + channel]) - expected))
                }
            }
            print("\(label) RGBA peak \(peak)")
            XCTAssertEqual(peak, [0, 0, 0, 0], label)
        }
    }

    func testReducedCheckerDisplacement() async throws {
        // A 48x48 checker of opaque red and transparent 3x3 squares.
        let checker = "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAiElEQVR4nO3PIRIAMQDCwP7/0z1bj0huQGBWhXPPuc/Os1+4LqjyAB6R+A7QrohIXBdUeQCPSHwHaFdEJK4LqjyARyS+A7QrIhLXBVUewCMS3wHaFRGJ64IqD+ARie8A7YqIxHVBlQfwiMR3gHZFROK6oMoDeETiO0C7IiJxXVDlATwi8R2g/QPcTHNErQ3KLAAAAABJRU5ErkJggg=="
        let map = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAABGdBTUEAAYagMeiWXwAAAAxJREFUeJxjaJjJAAACtgEaTN8ZVwAAAABJRU5ErkJggg=="
        let xml = """
        <svg width="24" height="24">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="24" height="24">
            <feImage href="map.png" result="map"/>
            <feImage href="checker.png" result="source"/>
            <feDisplacementMap in="source" in2="map" scale="64" xChannelSelector="R" yChannelSelector="G"/>
          </filter>
          <rect width="24" height="24" filter="url(#f)"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "test.svg", limits: SVGLimits())
        let drawing = try doc.scene(resources: [
            "checker.png": SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: checker)), revision: "1"),
            "map.png": SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: map)), revision: "1")
        ], text: SVGHarfBuzzProvider())
        let actual = try await compare(drawing, label: "reduced-checker")
        // Integrate the 2x2 footprint, then interpolate at (x + 32/255, y + 6.4).
        func tap(_ x: Int, _ y: Int) -> Double {
            guard x < 24, y < 24 else { return 0 }
            var sum = 0.0
            for j in 0...1 {
                for i in 0...1 where ((2*x+i)/3 + (2*y+j)/3).isMultiple(of: 2) { sum += 0.25 }
            }
            return sum
        }
        var mismatches = 0
        for y in 0..<24 {
            for x in 0..<24 {
                func row(_ j: Int) -> Double { 223 * tap(x, j) + 32 * tap(x + 1, j) }
                let a = UInt8((0.6 * row(y + 6) + 0.4 * row(y + 7)).rounded())
                let index = 4 * (24 * y + x)
                if !actual[index..<index+4].elementsEqual([a, 0, 0, a]) { mismatches += 1 }
            }
        }
        XCTAssertEqual(Array(actual.prefix(4)), [194, 0, 0, 194])
        XCTAssertEqual(mismatches, 0)
    }

    func testLinearPNGDisplacementCoordinates() async throws {
        // External 1x1 PNGs with gAMA=100000, straight R=128, G=153.
        // The selected RGB components must be independent of map opacity.
        for (name, encoded) in [
            ("opaque", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAABGdBTUEAAYagMeiWXwAAAAxJREFUeJxjaJjJAAACtgEaTN8ZVwAAAABJRU5ErkJggg=="),
            ("translucent", "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAABGdBTUEAAYagMeiWXwAAAA1JREFUeJxjaJjJEAsABC0Bd7Hj3T4AAAAASUVORK5CYII=")
        ] {
            let xml = """
            <svg width="44" height="40">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="44" height="40">
                <feImage href="map.png" preserveAspectRatio="none" result="map"/>
                <feDisplacementMap in="SourceGraphic" in2="map" scale="64" color-interpolation-filters="linearRGB"
                                   xChannelSelector="R" yChannelSelector="G"/>
              </filter>
              <rect x="12" y="16" width="16" height="8" fill="red" filter="url(#f)"/>
            </svg>
            """
            let document = try SVGDocument(data: Data(xml.utf8), source: "fixture.svg", limits: SVGLimits())
            let drawing = try document.scene(resources: [
                "map.png": SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: encoded)), revision: name)
            ], text: SVGHarfBuzzProvider())
            let moved = CGRect(x: 12 - 32.0 / 255, y: 16 - 6.4, width: 16, height: 8)
            let regions = [try PixelRegion(x: 7, y: 7, width: 12, height: 11),
                           try PixelRegion(x: 21, y: 12, width: 16, height: 16)]
            try await checkReferencePixels(drawing, label: "linear-png-\(name)", regions: regions) { x, y in
                let alpha = UInt8((255 * self.pixelCoverage(x, y, in: moved)).rounded())
                return [alpha, 0, 0, alpha]
            }
        }
    }

    func testDisplacementMapMatchesIndependentPixelGeometry() async throws {
        typealias Coverage = (Int, Int) -> Double
        let source = CGRect(x: 12, y: 12, width: 16, height: 8)
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let cropped = CGRect(x: 12.5, y: 15.5, width: 7, height: 3)
        let clamp = #"x="12.5" y="15.5" width="7" height="3""#
        let redMap = #"<feFlood flood-color="red" flood-opacity="0.5" result="map"/>"#
        let blueMap = #"<feFlood width="16" flood-color="blue" result="map"/>"#
        let clippedFlood = #"<feFlood x="8.5" y="10.5" width="12" height="10" flood-color="red" flood-opacity="0.5" result="paint"/>"#
        let selectMove = #"<feFlood flood-color="lime"/><feGaussianBlur in="moved" stdDeviation="0"/>"#
        func displaced(dx: Double, dy: Double, clip: CGRect? = nil) -> Coverage {
            let moved = source.offsetBy(dx: dx, dy: dy)
            return { x, y in
                let window = clip.map { self.pixelCoverage(x, y, in: $0) } ?? 1
                return self.pixelCoverage(x, y, in: moved) * window
            }
        }
        let linearGray = pow((128.0 / 255 + 0.055) / 1.055, 2.4)
        let cases: [(String, String, String, Bool, Coverage)] = [
            // A neutral channel must not move the rectangle. At scale 64,
            // rounding 1/2 to 128/255 moves both edges by 32/255 pixels.
            ("neutral-alpha", "userSpaceOnUse", redMap + #"<feDisplacementMap in="SourceGraphic" in2="map" scale="64"/>"#,
             false, displaced(dx: 0, dy: 0)),
            ("neutral-rg", "userSpaceOnUse", redMap + """
              <feColorMatrix in="map" values="0 0 0 0 .5  0 0 0 0 .5  0 0 0 0 0  0 0 0 1 0" result="neutral"/>
              <feDisplacementMap in="SourceGraphic" in2="neutral" scale="64" xChannelSelector="R" yChannelSelector="G"/>
              """, false, displaced(dx: 0, dy: 0)),
            ("quarter-alpha", "userSpaceOnUse", redMap + """
              <feComponentTransfer in="map" result="quarter"><feFuncA type="linear" slope=".5"/></feComponentTransfer>
              <feDisplacementMap in="SourceGraphic" in2="quarter" scale="-16"/>
              """, false, displaced(dx: -4, dy: -4)),
            ("straight-map", "userSpaceOnUse", redMap + #"<feDisplacementMap in="SourceGraphic" in2="map" scale="4" xChannelSelector="R" yChannelSelector="G"/>"#,
             false, displaced(dx: -2, dy: 2)),
            ("bilinear-clip", "userSpaceOnUse", redMap + #"<feDisplacementMap in="SourceGraphic" in2="map" scale="3" xChannelSelector="R" yChannelSelector="G" \#(clamp) result="moved"/>"# + selectMove,
             false, displaced(dx: -1.5, dy: 1.5, clip: cropped)),
            ("bilinear-edge", "userSpaceOnUse", redMap + #"<feDisplacementMap in="SourceGraphic" in2="map" scale="3" xChannelSelector="R" yChannelSelector="G"/>"#,
             false, displaced(dx: -1.5, dy: 1.5)),
            ("box-units", "objectBoundingBox", redMap + #"<feDisplacementMap in="SourceGraphic" in2="map" scale="0.25" xChannelSelector="R" yChannelSelector="G"/>"#,
             false, displaced(dx: -2, dy: 1)),
            ("linear-map", "userSpaceOnUse", ##"<feFlood flood-color="#808080" result="map"/><feDisplacementMap in="SourceGraphic" in2="map" scale="4" xChannelSelector="R" yChannelSelector="G" color-interpolation-filters="linearRGB"/>"##,
             false, displaced(dx: 2 - 4 * linearGray, dy: 2 - 4 * linearGray)),
            ("transparent-map-texels", "userSpaceOnUse", blueMap + #"<feDisplacementMap in="SourceAlpha" in2="map" scale="-4" xChannelSelector="B"/>"#,
             true, { x, y in displaced(dx: x < 16 ? 2 : -2, dy: x < 16 ? 2 : -2)(x, y) }),
            ("implicit-inputs", "userSpaceOnUse", #"<feDisplacementMap scale="4"/>"#, false, { x, y in
                let direction = self.pixelCoverage(x, y, in: source) > 0 ? -2.0 : 2.0
                return displaced(dx: direction, dy: direction)(x, y)
            }),
            ("zero-scale", "userSpaceOnUse", clippedFlood + #"<feDisplacementMap in="paint" scale="0" x="8.5" y="10.5" width="12" height="10" result="moved"/>"# + selectMove,
             false, { x, y in 0.5 * self.pixelCoverage(x, y, in: painted) }),
            ("invalid-scale", "userSpaceOnUse", #"<feDisplacementMap scale="4px"/>"#,
             false, displaced(dx: 0, dy: 0)),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (name, units, primitives, alphaOnly, coverage) in cases {
            let drawing = try scene("""
            <svg width="44" height="40">
              <filter id="f" filterUnits="userSpaceOnUse" primitiveUnits="\(units)" x="0" y="0" width="44" height="40"
                      color-interpolation-filters="sRGB">
                \(primitives)
              </filter>
              <rect x="12" y="12" width="16" height="8" fill="red" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "displacement-\(name)", regions: crops) { x, y in
                let alpha = UInt8((255 * coverage(x, y)).rounded())
                return [alphaOnly ? 0 : alpha, 0, 0, alpha]
            }
        }
        let chained = try scene("""
        <svg width="44" height="40">
          <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8" width="24" height="24"
                  color-interpolation-filters="sRGB">
            <feFlood flood-color="red" result="map"/>
            <feDisplacementMap in="SourceGraphic" in2="map" scale="8" xChannelSelector="R" yChannelSelector="G"/>
            <feOffset dx="3"/>
          </filter>
          <rect x="12" y="12" width="16" height="8" fill="red" filter="url(#f)"/>
        </svg>
        """)
        let moved = CGRect(x: 11.5, y: 16, width: 15.5, height: 8)
        try await checkReferencePixels(chained, label: "displacement-default-clip-before-offset", regions: crops) { x, y in
            let alpha = UInt8((255 * self.pixelCoverage(x, y, in: moved)).rounded())
            return [alpha, 0, 0, alpha]
        }
    }

    func testZeroOffsetKeepsExistingFractionalCoverage() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let moved = CGRect(x: 16.5, y: 13, width: 7, height: 10)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let offset = #"<feOffset \#(area) dx="0" dy="0"/>"#
        let integralFlood = #"<feFlood x="12" y="12" width="12" height="10" flood-color="white" flood-opacity="0.5"/>"#
        let variants = [
            ("same", flood + offset, painted, 0.5),
            ("enclosing", flood + #"<feOffset x="7" y="9.5" width="26" height="20"/>"#, painted, 0.5),
            ("named", flood + #"<feFlood flood-color="blue"/><feOffset in="paint" \#(area) result="stationary"/>"#
             + #"<feFlood flood-color="red"/><feGaussianBlur in="stationary" \#(area) stdDeviation="0"/>"#, painted, 0.5),
            ("narrower", flood + #"<feOffset x="10.5" y="12.5" width="7" height="5"/>"#, inner, 0.5),
            ("unclipped-input", #"<feComposite operator="arithmetic" k4="1"/>"# + offset, painted, 1.0),
            ("explicit-movement", integralFlood + #"<feOffset dx="3" dy="1" x="16.5" y="11" width="7" height="13"/>"#,
             moved, 0.5),
            ("later-movement", flood + offset + #"<feOffset dx="2"/>"#, painted.offsetBy(dx: 2, dy: 0), 0.5),
            ("folded-movement", flood + #"<feOffset dx="2"/>"#, painted.intersection(painted.offsetBy(dx: 2, dy: 0)), 0.5),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, expected, opacity) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "zero-offset-coverage-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * opacity * self.pixelCoverage(x, y, in: expected)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testZeroSpatialFiltersIntersectExistingFractionalCrop() async throws {
        let input = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let sharedEdge = CGRect(x: 8.5, y: 12.5, width: 12, height: 6)
        let inset = CGRect(x: 8.75, y: 10.75, width: 11.5, height: 9.5)
        let narrow = CGRect(x: 8.75, y: 13.25, width: 8, height: 4)
        let sliver = CGRect(x: 10.25, y: 10.5, width: 0.25, height: 10)
        let adjacent = CGRect(x: 10.5, y: 10.5, width: 8, height: 10)
        let interior = CGRect(x: 11.5, y: 13.5, width: 6, height: 4)

        func area(_ box: CGRect) -> String {
            #"x="\#(box.minX)" y="\#(box.minY)" width="\#(box.width)" height="\#(box.height)""#
        }
        func flood(_ box: CGRect) -> String {
            #"<feFlood \#(area(box)) flood-color="white" flood-opacity="0.5"/>"#
        }
        let filters = [
            ("feOffset", #"dx="0" dy="0""#),
            ("feGaussianBlur", #"stdDeviation="0""#),
            ("feMorphology", #"operator="dilate" radius="0""#),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (name, parameters) in filters {
            func apply(_ box: CGRect, _ attributes: String = "") -> String {
                "<\(name) \(parameters) \(area(box)) \(attributes)/>"
            }
            let cases: [(String, String, CGRect)] = [
                ("shared-edge", flood(input) + apply(sharedEdge), input.intersection(sharedEdge)),
                ("inset-in-same-pixel", flood(input) + apply(inset), input.intersection(inset)),
                ("touching-in-same-pixel", flood(sliver) + apply(adjacent), .zero),
                ("named-chain", flood(input) + apply(sharedEdge, #"result="first""#) + #"<feFlood flood-color="lime"/>"# +
                    apply(narrow, #"in="first""#), input.intersection(sharedEdge).intersection(narrow)),
                ("required-clip", apply(interior), interior),
            ]
            for (label, primitives, box) in cases {
                let drawing = try scene("""
                <svg width="44" height="40">
                  <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                    \(primitives)
                  </filter>
                  <rect width="44" height="40" fill="white" fill-opacity="0.5" filter="url(#f)"/>
                </svg>
                """)
                try await checkReferencePixels(drawing, label: "zero-spatial-intersection-\(name)-\(label)", regions: crops) { x, y in
                    let alpha = UInt8((255 * 0.5 * self.pixelCoverage(x, y, in: box)).rounded())
                    return [alpha, alpha, alpha, alpha]
                }
            }
        }
    }

    func testMergeKeepsCoverageOfAlreadyClippedInputs() async throws {
        let region = CGRect(x: 8.5, y: 8.5, width: 24, height: 24)
        let first = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let second = CGRect(x: 14.5, y: 12.5, width: 10, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let canvas = CGRect(x: 0, y: 0, width: 44, height: 40)
        let same = #"x="8.5" y="10.5" width="12" height="10""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        let back = #"<feMergeNode in="first"/>"#
        let front = #"<feMergeNode in="second"/>"#
        let singleLayer = [(first, 0.5)]
        let twoLayers = singleLayer + [(second, 0.25)]
        let open = #"<feComposite in="SourceGraphic" operator="arithmetic" k4="0.25" result="open"/>"#
        let selectMerged = #"<feFlood flood-color="red"/><feGaussianBlur in="merged" \#(enclosing) stdDeviation="0"/>"#
        let variants: [(String, String, [(CGRect, Double)], CGRect?)] = [
            ("single", #"<feMerge \#(same)>\#(back)</feMerge>"#, singleLayer, nil),
            ("multiple", #"<feMerge \#(enclosing)>\#(back)\#(front)</feMerge>"#, twoLayers, nil),
            ("implicit-region", #"<feMerge>\#(back)\#(front)</feMerge>"#, twoLayers, nil),
            ("named", #"<feMerge \#(enclosing) result="merged">\#(back)\#(front)</feMerge>"# + selectMerged, twoLayers, nil),
            ("narrower", #"<feMerge \#(narrower)>\#(back)</feMerge>"#, singleLayer, inner),
            ("unclipped-branch", open + #"<feMerge \#(narrower)>\#(back)<feMergeNode in="open"/></feMerge>"#,
             singleLayer + [(canvas, 0.25)], inner),
            ("new-coverage", #"<feMerge \#(enclosing)>\#(back)\#(front)</feMerge>"#
             + #"<feComposite operator="arithmetic" k4="1"/>"#, [(canvas, 1)], region),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, layers, clip) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  <feFlood \(same) flood-color="white" flood-opacity="0.5" result="first"/>
                  <feFlood x="14.5" y="12.5" width="10" height="10" flood-color="white" flood-opacity="0.25" result="second"/>
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "merge-input-coverage-\(label)", regions: crops) { x, y in
                let opacity = layers.reduce(0.0) { backdrop, layer in
                    let front = layer.1 * self.pixelCoverage(x, y, in: layer.0)
                    return front + backdrop * (1 - front)
                }
                let coverage = clip.map { self.pixelCoverage(x, y, in: $0) } ?? 1
                let alpha = UInt8((255 * opacity * coverage).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testCompositeKeepsCoverageOfAlreadyClippedInputs() async throws {
        typealias Layer = (bounds: CGRect, opacity: Double)
        let first: Layer = (CGRect(x: 8.5, y: 10.5, width: 12, height: 10), 0.5)
        let second: Layer = (CGRect(x: 14.5, y: 12.5, width: 10, height: 10), 0.25)
        let open: Layer = (CGRect(x: 0, y: 0, width: 44, height: 40), 0.25)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let same = #"x="8.5" y="10.5" width="12" height="10""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        func composite(_ operation: String, _ source: String, _ backdrop: String, _ attributes: String = "") -> String {
            #"<feComposite operator="\#(operation)" in="\#(source)" in2="\#(backdrop)" \#(attributes)/>"#
        }
        let copy = composite("arithmetic", "first", "open", #"\#(same) k2="1" result="ink""#)
        let selectInk = #"<feFlood flood-color="red"/><feGaussianBlur in="ink" \#(same) stdDeviation="0"/>"#
        let variants: [(String, String, Layer, Layer, CGRect?, (Double, Double) -> Double)] = [
            ("over", composite("over", "first", "second", enclosing), first, second, nil, { $0 + $1 * (1 - $0) }),
            ("xor", composite("xor", "first", "second"), first, second, nil, { $0 * (1 - $1) + $1 * (1 - $0) }),
            ("in-source", composite("in", "first", "open", same), first, open, nil, { $0 * $1 }),
            ("in-backdrop", composite("in", "open", "first", same), open, first, nil, { $0 * $1 }),
            ("out", composite("out", "first", "open", same), first, open, nil, { $0 * (1 - $1) }),
            ("atop", composite("atop", "open", "first", same), open, first, nil, { _, backdrop in backdrop }),
            ("named-copy", copy + selectInk, first, open, nil, { source, _ in source }),
            ("copy-backdrop", composite("arithmetic", "open", "first", #"\#(same) k3="1""#),
             open, first, nil, { _, backdrop in backdrop }),
            ("arithmetic-product", composite("arithmetic", "open", "first", #"\#(same) k1="1""#),
             open, first, nil, { $0 * $1 }),
            ("arithmetic-both", composite("arithmetic", "first", "second", #"\#(enclosing) k2="0.5" k3="0.5""#),
             first, second, nil, { 0.5 * ($0 + $1) }),
            ("unclipped-input", composite("over", "first", "open", same), first, open, first.bounds, { $0 + $1 * (1 - $0) }),
            ("constant-alpha", composite("arithmetic", "first", "second", #"\#(enclosing) k4="0.75""#),
             first, second, CGRect(x: 8.5, y: 9.5, width: 24, height: 16), { _, _ in 0.75 }),
            ("narrower", composite("arithmetic", "first", "open", #"\#(narrower) k2="1""#),
             first, open, inner, { source, _ in source }),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitive, source, backdrop, clip, compositeAlpha) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                  <feFlood \(same) flood-color="white" flood-opacity="0.5" result="first"/>
                  <feFlood x="14.5" y="12.5" width="10" height="10" flood-color="white" flood-opacity="0.25" result="second"/>
                  <feComposite in="SourceGraphic" operator="arithmetic" k4="0.25" result="open"/>
                  \(primitive)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "composite-input-coverage-\(label)", regions: crops) { x, y in
                let a = source.opacity * self.pixelCoverage(x, y, in: source.bounds)
                let b = backdrop.opacity * self.pixelCoverage(x, y, in: backdrop.bounds)
                let coverage = clip.map { self.pixelCoverage(x, y, in: $0) } ?? 1
                let alpha = UInt8((255 * compositeAlpha(a, b) * coverage).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testFilterCopiesIntersectExistingFractionalCrop() async throws {
        let input = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let sharedEdge = CGRect(x: 8.5, y: 12.5, width: 12, height: 6)
        let overlap = CGRect(x: 8.75, y: 9.5, width: 7.75, height: 16)
        let sliver = CGRect(x: 10.25, y: 10.5, width: 0.25, height: 10)
        let adjacent = CGRect(x: 10.5, y: 10.5, width: 8, height: 10)
        let extra = CGRect(x: 9.5, y: 11.5, width: 10, height: 8)
        func area(_ box: CGRect) -> String {
            #"x="\#(box.minX)" y="\#(box.minY)" width="\#(box.width)" height="\#(box.height)""#
        }
        func flood(_ box: CGRect, opacity: Double = 0.5, result: String = "paint") -> String {
            #"<feFlood \#(area(box)) flood-color="white" flood-opacity="\#(opacity)" result="\#(result)"/>"#
        }
        func merge(_ box: CGRect, input: String = "paint", result: String = "ink") -> String {
            #"<feMerge \#(area(box)) result="\#(result)"><feMergeNode in="\#(input)"/></feMerge>"#
        }
        func stationary(_ box: CGRect, input: String = "paint", result: String = "ink") -> String {
            #"<feDisplacementMap \#(area(box)) in="\#(input)" scale="0" result="\#(result)"/>"#
        }
        func arithmetic(_ box: CGRect, _ attributes: String) -> String {
            #"<feComposite \#(area(box)) operator="arithmetic" \#(attributes)/>"#
        }
        func alpha(_ bounds: CGRect, opacity: Double) -> (Int, Int) -> Double {
            { x, y in opacity * self.pixelCoverage(x, y, in: bounds) }
        }
        let nonempty = alpha(input.intersection(sharedEdge), opacity: 0.5)
        let halfOverlap = alpha(input.intersection(overlap), opacity: 0.25)
        let empty = alpha(.zero, opacity: 0)
        let paint = flood(input)
        let unrelated = #"<feFlood flood-color="lime" result="other"/>"#
        let cases: [(String, String, (Int, Int) -> Double)] = [
            ("single-merge", paint + merge(sharedEdge), nonempty),
            ("zero-displacement", paint + stationary(sharedEdge), nonempty),
            ("source-only", paint + unrelated + arithmetic(overlap, #"in="paint" in2="other" k2="0.5""#), halfOverlap),
            ("backdrop-only", paint + unrelated + arithmetic(overlap, #"in="other" in2="paint" k3="0.5""#), halfOverlap),
            ("merge-empty-intersection", flood(sliver) + merge(adjacent), empty),
            ("displacement-empty-intersection", flood(sliver) + stationary(adjacent), empty),
            ("arithmetic-empty-intersection", flood(sliver) + arithmetic(adjacent, #"in="paint" k2="1""#), empty),
            ("named-chain", paint + merge(overlap, result: "merged") + unrelated + stationary(sharedEdge, input: "merged") +
                arithmetic(extra, #"in="other" in2="ink" k3="0.5""#),
             alpha(input.intersection(overlap).intersection(sharedEdge).intersection(extra), opacity: 0.25)),
            ("constant-creates-alpha", paint + arithmetic(overlap, #"in="paint" k2="0.25" k4="0.25""#), { x, y in
                let source = self.pixelCoverage(x, y, in: input) * 0.5
                return (source * 0.25 + 0.25) * self.pixelCoverage(x, y, in: overlap)
            }),
            ("uses-both-inputs", paint + flood(extra, opacity: 0.25, result: "second") +
                arithmetic(overlap, #"in="paint" in2="second" k2="0.5" k3="0.5""#), { x, y in
                let source = self.pixelCoverage(x, y, in: input) * 0.5
                let backdrop = self.pixelCoverage(x, y, in: extra) * 0.25
                return (source + backdrop) * 0.5 * self.pixelCoverage(x, y, in: overlap)
            }),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, alphaAt) in cases {
            let drawing = try scene("""
            <svg width="44" height="40">
              <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24">
                \(primitives)
              </filter>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "filter-copy-intersection-\(label)", regions: crops) { x, y in
                let alpha = UInt8((255 * alphaAt(x, y)).rounded())
                return [alpha, alpha, alpha, alpha]
            }
        }
    }

    func testBlendKeepsCoverageOfAlreadyClippedInputs() async throws {
        typealias Color = SIMD3<Double>
        typealias Layer = (bounds: CGRect, opacity: Double, color: Color)
        typealias Blend = (Color, Color) -> Color
        let region = CGRect(x: 8.5, y: 8.5, width: 24, height: 24)
        let canvas = CGRect(x: 0, y: 0, width: 44, height: 40)
        let first: Layer = (CGRect(x: 8.5, y: 10.5, width: 12, height: 10), 0.5, .init(1, 0, 0))
        let second: Layer = (CGRect(x: 14.5, y: 12.5, width: 10, height: 10), 0.25, .init(0, 0, 1))
        let open: Layer = (canvas, 0.25, .init(repeating: 1))
        let opaque: Layer = (canvas, 1, .init(repeating: 1))
        let inner = CGRect(x: 16.5, y: 14.5, width: 2, height: 2)
        let firstRegion = #"x="8.5" y="10.5" width="12" height="10""#
        let secondRegion = #"x="14.5" y="12.5" width="10" height="10""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let narrower = #"x="16.5" y="14.5" width="2" height="2""#
        func blend(_ mode: String, _ source: String, _ backdrop: String, _ attributes: String = "") -> String {
            #"<feBlend mode="\#(mode)" in="\#(source)" in2="\#(backdrop)" \#(attributes)/>"#
        }
        let normal: Blend = { source, _ in source }
        let multiply: Blend = { $0 * $1 }
        let screen: Blend = { $0 + $1 - $0 * $1 }
        let selectInk = #"<feFlood flood-color="lime"/><feGaussianBlur in="ink" \#(enclosing) stdDeviation="0"/>"#
        let variants: [(String, String, Layer, Layer, CGRect?, Blend)] = [
            ("normal", blend("normal", "first", "second", enclosing), first, second, nil, normal),
            ("implicit-multiply", blend("multiply", "first", "second"), first, second, nil, multiply),
            ("named-screen", blend("screen", "first", "second", #"\#(enclosing) result="ink""#) + selectInk,
             first, second, nil, screen),
            ("reverse", blend("normal", "second", "first", enclosing), second, first, nil, normal),
            ("narrower", blend("multiply", "first", "second", narrower), first, second, inner, multiply),
            ("unclipped-backdrop", blend("normal", "first", "open", firstRegion), first, open, first.bounds, normal),
            ("unclipped-source", blend("screen", "open", "second", secondRegion), open, second, second.bounds, screen),
            ("new-coverage", blend("normal", "first", "second", enclosing) + #"<feComposite operator="arithmetic" k4="1"/>"#,
             opaque, open, region, normal),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitive, source, backdrop, clip, mix) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24"
                        color-interpolation-filters="sRGB">
                  <feFlood \(firstRegion) flood-color="red" flood-opacity="0.5" result="first"/>
                  <feFlood \(secondRegion) flood-color="blue" flood-opacity="0.25" result="second"/>
                  <feComposite in="SourceGraphic" operator="arithmetic" k4="0.25" result="open"/>
                  \(primitive)
                </filter>
              </defs>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "blend-input-coverage-\(label)", regions: crops) { x, y in
                let a = source.opacity * self.pixelCoverage(x, y, in: source.bounds)
                let b = backdrop.opacity * self.pixelCoverage(x, y, in: backdrop.bounds)
                let coverage = clip.map { self.pixelCoverage(x, y, in: $0) } ?? 1
                let rgb = source.color * (a * (1 - b)) + backdrop.color * (b * (1 - a))
                    + mix(source.color, backdrop.color) * (a * b)
                let alpha = a + b * (1 - a)
                return [rgb.x, rgb.y, rgb.z, alpha].map { UInt8((255 * $0 * coverage).rounded()) }
            }
        }
    }

    func testDropShadowKeepsCoverageWhenItCannotExpandInput() async throws {
        typealias Alpha = (Int, Int) -> Double
        let canvas = CGRect(x: 0, y: 0, width: 44, height: 40)
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let integral = CGRect(x: 12, y: 12, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let constrained = CGRect(x: 11, y: 11, width: 13.5, height: 12)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let constraint = #"x="11" y="11" width="13.5" height="12""#
        let flood = #"<feFlood \#(area) flood-color="red" flood-opacity="0.5" result="paint"/>"#
        let integralFlood = #"<feFlood x="12" y="12" width="12" height="10" flood-color="red" flood-opacity="0.5"/>"#
        func shadow(_ attributes: String, dx: Int = 0, dy: Int = 0, deviation: String = "0", opacity: String = "0.75") -> String {
            #"<feDropShadow dx="\#(dx)" dy="\#(dy)" stdDeviation="\#(deviation)" flood-color="blue" flood-opacity="\#(opacity)" \#(attributes)/>"#
        }
        func alpha(_ bounds: CGRect, opacity: Double) -> Alpha {
            { x, y in opacity * self.pixelCoverage(x, y, in: bounds) }
        }
        let foreground = alpha(painted, opacity: 0.5)
        let mask = alpha(painted, opacity: 0.375)
        let integralForeground = alpha(integral, opacity: 0.5)
        let weights = (-3...3).map { exp(-0.5 * Double($0 * $0)) }
        let totalWeight = weights.reduce(0, +)
        let blurred: Alpha = { x, y in
            zip(-3...3, weights).reduce(0.0) { sum, sample in
                sum + 0.375 * self.pixelCoverage(x + sample.0, y, in: integral) * sample.1 / totalWeight
            }
        }
        let selectInk = #"<feFlood flood-color="lime"/><feGaussianBlur in="ink" \#(enclosing) stdDeviation="0"/>"#
        let variants: [(String, String, Alpha, Alpha, CGRect?)] = [
            ("same", flood + shadow(area), foreground, mask, nil),
            ("implicit-region", flood + shadow(""), foreground, mask, nil),
            ("named", flood + #"<feFlood flood-color="lime"/>"# + shadow(#"in="paint" \#(enclosing) result="ink""#) + selectInk,
             foreground, mask, nil),
            ("transparent", flood + shadow(area, dx: 2, dy: -2, deviation: "1.5", opacity: "0"), foreground, { _, _ in 0 }, nil),
            ("narrower", flood + shadow(narrower), foreground, mask, inner),
            ("unclipped-input", shadow(narrower), alpha(canvas, opacity: 0.5), alpha(canvas, opacity: 0.375), inner),
            ("offset", integralFlood + shadow(constraint, dx: 3),
             integralForeground, alpha(integral.offsetBy(dx: 3, dy: 0), opacity: 0.375), constrained),
            ("blur", integralFlood + shadow(constraint, deviation: "1 0"), integralForeground, blurred, constrained),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, sourceAlpha, shadowAlpha, clip) in variants {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24"
                        color-interpolation-filters="sRGB">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" fill="red" fill-opacity="0.5" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "shadow-input-coverage-\(label)", regions: crops) { x, y in
                let red = sourceAlpha(x, y)
                let blue = shadowAlpha(x, y) * (1 - red)
                let coverage = clip.map { self.pixelCoverage(x, y, in: $0) } ?? 1
                return [red, 0, blue, red + blue].map { UInt8((255 * $0 * coverage).rounded()) }
            }
        }
    }

    func testNonExpandingDropShadowIntersectsExistingFractionalCrop() async throws {
        let input = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let sharedEdge = CGRect(x: 8.5, y: 12.5, width: 12, height: 6)
        let inset = CGRect(x: 8.75, y: 10.75, width: 11.5, height: 9.5)
        let narrow = CGRect(x: 8.75, y: 13.25, width: 8, height: 4)
        let sliver = CGRect(x: 10.25, y: 10.5, width: 0.25, height: 10)
        let adjacent = CGRect(x: 10.5, y: 10.5, width: 8, height: 10)
        let solid = CGRect(x: 12, y: 12, width: 8, height: 8)
        let shadowOnly = CGRect(x: 20.5, y: 11.5, width: 4, height: 9)

        func area(_ box: CGRect) -> String {
            #"x="\#(box.minX)" y="\#(box.minY)" width="\#(box.width)" height="\#(box.height)""#
        }
        func flood(_ box: CGRect) -> String {
            #"<feFlood \#(area(box)) flood-color="red" flood-opacity="0.5"/>"#
        }
        func shadow(_ box: CGRect, dx: Int = 0, sigma: Int = 0, opacity: Double = 0.75, result: String = "ink") -> String {
            #"<feDropShadow \#(area(box)) dx="\#(dx)" dy="0" stdDeviation="\#(sigma)" flood-color="blue" flood-opacity="\#(opacity)" result="\#(result)"/>"#
        }
        typealias Pixel = (Int, Int) -> [UInt8]
        func expected(_ foreground: CGRect, output: CGRect, shadowOffset: Double = 0, opacity: Double = 0.75) -> Pixel {
            let shifted = foreground.offsetBy(dx: shadowOffset, dy: 0)
            return { x, y in
                let inputCoverage = self.pixelCoverage(x, y, in: foreground)
                let outputCoverage = self.pixelCoverage(x, y, in: output)
                let red = 0.5 * inputCoverage
                let blue = 0.5 * opacity * self.pixelCoverage(x, y, in: shifted) * (1 - red)
                let weight = shadowOffset == 0 ? (inputCoverage == 0 ? 0 : outputCoverage / inputCoverage) : outputCoverage
                return [red, 0, blue, red + blue].map { UInt8((255 * $0 * weight).rounded()) }
            }
        }
        let cases: [(String, String, Pixel)] = [
            ("shared-edge", flood(input) + shadow(sharedEdge), expected(input, output: input.intersection(sharedEdge))),
            ("inset-in-same-pixel", flood(input) + shadow(inset), expected(input, output: input.intersection(inset))),
            ("touching-in-same-pixel", flood(sliver) + shadow(adjacent), expected(sliver, output: .zero)),
            ("transparent-shared-edge", flood(input) + shadow(sharedEdge, dx: 3, sigma: 2, opacity: 0),
             expected(input, output: input.intersection(sharedEdge), opacity: 0)),
            ("transparent-empty", flood(sliver) + shadow(adjacent, dx: 3, sigma: 2, opacity: 0),
             expected(sliver, output: .zero, opacity: 0)),
            ("named-chain", flood(input) + shadow(sharedEdge) + #"<feFlood flood-color="lime"/>"# +
                #"<feGaussianBlur in="ink" \#(area(narrow)) stdDeviation="0"/>"#,
             expected(input, output: input.intersection(sharedEdge).intersection(narrow))),
            ("expanding-shadow", flood(solid) + shadow(shadowOnly, dx: 3), expected(solid, output: shadowOnly, shadowOffset: 3)),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, pixel) in cases {
            let drawing = try scene("""
            <svg width="44" height="40">
              <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24"
                      color-interpolation-filters="sRGB">
                \(primitives)
              </filter>
              <rect width="44" height="40" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "shadow-crop-intersection-\(label)", regions: crops, expected: pixel)
        }
    }

    func testConvolutionKeepsCoverageOfAlreadyClippedInput() async throws {
        let painted = CGRect(x: 8.5, y: 10.5, width: 12, height: 10)
        let inner = CGRect(x: 10.5, y: 12.5, width: 7, height: 5)
        let expanded = CGRect(x: 8.5, y: 9.5, width: 24, height: 16)
        let area = #"x="8.5" y="10.5" width="12" height="10""#
        let narrower = #"x="10.5" y="12.5" width="7" height="5""#
        let enclosing = #"x="7" y="9.5" width="26" height="16""#
        let flood = #"<feFlood \#(area) flood-color="white" flood-opacity="0.5" result="paint"/>"#
        let identity = #"order="1" kernelMatrix="2""#
        let preserveAlpha = #"order="3 1" kernelMatrix="0 1 0" divisor="4" preserveAlpha="true""#
        let invalid = #"order="3" kernelMatrix="1""#
        let bias = #"order="1" kernelMatrix="0" bias="1""#
        func convolution(_ kernel: String, _ attributes: String = "") -> String {
            #"<feConvolveMatrix \#(kernel) \#(attributes)/>"#
        }
        let selectInk = #"<feFlood flood-color="lime"/><feGaussianBlur in="ink" \#(enclosing) stdDeviation="0"/>"#
        let cases: [(String, String, CGRect, Double, Double)] = [
            ("same", flood + convolution(identity, area), painted, 0.5, 1),
            ("implicit", flood + convolution(identity), painted, 0.5, 1),
            ("named", flood + #"<feFlood flood-color="lime"/>"# +
                convolution(identity, #"in="paint" \#(enclosing) result="ink" kernelUnitLength="0.75 1.5" edgeMode="wrap""#) +
                selectInk, painted, 0.5, 1),
            ("preserve-alpha", flood + convolution(preserveAlpha, area), painted, 0.5, 0.25),
            ("invalid", flood + convolution(invalid, #"\#(area) result="ink""#) + selectInk, painted, 0.5, 1),
            ("narrower", flood + convolution(identity, narrower), inner, 0.5, 1),
            ("unclipped-input", convolution(identity, narrower), inner, 0.5, 1),
            ("new-coverage", flood + convolution(bias, enclosing), expanded, 1, 1),
        ]
        let crops = [try PixelRegion(x: 7, y: 9, width: 12, height: 11),
                     try PixelRegion(x: 18, y: 18, width: 16, height: 16)]
        for (label, primitives, bounds, opacity, channel) in cases {
            let drawing = try scene("""
            <svg width="44" height="40">
              <defs>
                <filter id="f" filterUnits="userSpaceOnUse" x="8.5" y="8.5" width="24" height="24"
                        color-interpolation-filters="sRGB">
                  \(primitives)
                </filter>
              </defs>
              <rect width="44" height="40" fill="white" fill-opacity="0.5" filter="url(#f)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "convolution-input-coverage-\(label)", regions: crops) { x, y in
                let alpha = 255 * opacity * self.pixelCoverage(x, y, in: bounds)
                let color = UInt8((alpha * channel).rounded())
                return [color, color, color, UInt8(alpha.rounded())]
            }
        }
    }

    // Integrate the Gaussian over the digital stripe samples on one device
    // axis. The perpendicular samples have a constant response.
    private func blurredStripe(_ coordinate: Int, period: Int, sigma: Double) -> Double {
        let radius = Int(ceil(3 * sigma))
        var sum = 0.0, covered = 0.0
        for i in -radius...radius {
            let weight = exp(-0.5 * pow(Double(i) / sigma, 2))
            let folded = ((coordinate + i) % period + period) % period
            sum += weight
            if folded < period / 2 { covered += weight }
        }
        return covered / sum
    }

    func testPaintBlurChainFractionalFilterBoundary() async throws {
        let source = """
        <svg width="96" height="48">
          <filter id="chain" filterUnits="userSpaceOnUse" x="4.25" y="3.5" width="48.25" height="36.5">
            <feGaussianBlur in="FillPaint" stdDeviation="3 5" x="3" y="2" width="20.5" height="16" result="a"/>
            <feGaussianBlur in="StrokePaint" stdDeviation="2 4" x="33.25" y="25.75" width="24" height="19" result="b"/>
            <feMerge x="4.25" y="3.5" width="48.25" height="36.5"><feMergeNode in="a"/><feMergeNode in="b"/></feMerge>
          </filter>
          <rect x="8" y="8" width="32" height="24" fill="lime" stroke="blue" filter="url(#chain)"
                transform="matrix(TRANSFORM)" style="mix-blend-mode:BLEND"/>
        </svg>
        """
        // The transform maps the two clipped rectangles to these device bounds.
        // Constant paint has a constant Gaussian response. Only pixel coverage varies.
        let upper = CGRect(x: 10.875, y: 8.75, width: 28.875, height: 10.875)
        let lower = CGRect(x: 54.375, y: 25.4375, width: 28.875, height: 10.6875)
        // Color dodge over a transparent backdrop preserves the source color and alpha.
        for (label, reflected, blend) in [("normal", false, "normal"), ("reflected", true, "normal"),
                                          ("color-dodge", false, "color-dodge")] {
            let transform = reflected ? "-1.5 0 0 .75 91.5 6.125" : "1.5 0 0 .75 4.5 6.125"
            let xml = source.replacingOccurrences(of: "TRANSFORM", with: transform)
                .replacingOccurrences(of: "BLEND", with: blend)
            let regions = try [(8, 7, 13, 11), (34, 13, 29, 19), (70, 28, 18, 12)].map { x, y, w, h in
                try PixelRegion(x: reflected ? 96 - x - w : x, y: y, width: w, height: h)
            }
            try await checkReferencePixels(scene(xml), label: "paint-blur-fractional-filter-boundary-\(label)",
                                           regions: regions) { x, y in
                let x = reflected ? 95 - x : x
                let green = UInt8((255 * pixelCoverage(x, y, in: upper)).rounded())
                let blue = UInt8((255 * pixelCoverage(x, y, in: lower)).rounded())
                return [0, green, blue, max(green, blue)]
            }
        }
    }

    func testPaintBlurChainAnisotropicFractionalSampling() async throws {
        let s = try scene("""
        <svg width="96" height="48">
          <pattern id="vertical" patternUnits="userSpaceOnUse" width="8" height="16">
            <rect x="4" width="4" height="16" fill="blue"/><rect width="4" height="16" fill="red"/>
          </pattern>
          <pattern id="horizontal" patternUnits="userSpaceOnUse" width="8" height="16">
            <rect y="8" width="8" height="8" fill="blue"/><rect width="8" height="8" fill="lime"/>
          </pattern>
          <filter id="chain" filterUnits="userSpaceOnUse" x="2" y="4" width="40" height="60" color-interpolation-filters="sRGB">
            <feGaussianBlur in="FillPaint" stdDeviation="2 4" x="6.5" y="9.5" width="13" height="40" result="a"/>
            <feGaussianBlur in="StrokePaint" stdDeviation="2 4" x="25.25" y="9.5" width="13" height="40" result="b"/>
            <feMerge><feMergeNode in="a"/><feMergeNode in="b"/></feMerge>
          </filter>
          <rect x="8" y="12" width="30" height="24" fill="url(#vertical)" stroke="url(#horizontal)"
                filter="url(#chain)" transform="matrix(1.75 0 0 .5 8 10)"/>
        </svg>
        """)
        let left = CGRect(x: 19.375, y: 14.75, width: 22.75, height: 20)
        let right = CGRect(x: 52.1875, y: 14.75, width: 22.75, height: 20)
        try await checkReferencePixels(s, label: "paint-blur-anisotropic-sampling", regions: [
            PixelRegion(x: 18, y: 13, width: 12, height: 13),
            PixelRegion(x: 37, y: 20, width: 22, height: 16),
            PixelRegion(x: 63, y: 13, width: 14, height: 24),
        ]) { x, y in
            let l = pixelCoverage(x, y, in: left), r = pixelCoverage(x, y, in: right)
            let red = l * blurredStripe(x - 8, period: 14, sigma: 3.5)
            let green = r * blurredStripe(y - 10, period: 8, sigma: 2)
            return [red, green, l + r - red - green, l + r].map { UInt8((255 * $0).rounded()) }
        }
    }

    func testOverlappingPatternGaussianBlur() async throws {
        let ordinary = """
        <filter id="blur" filterUnits="userSpaceOnUse" x="17.25" y="-4.5" width="29" height="68"
                color-interpolation-filters="sRGB"><feGaussianBlur stdDeviation="2 4"/></filter>
        <clipPath id="output"><rect x="25.25" y="9.5" width="13" height="40"/></clipPath>
        <g clip-path="url(#output)">
          <rect x="17.25" y="-4.5" width="29" height="68" fill="url(#stripes)" filter="url(#blur)"/>
        </g>
        """
        let chain = """
        <filter id="blur" filterUnits="userSpaceOnUse" x="2" y="4" width="40" height="60"
                color-interpolation-filters="sRGB">
          <feGaussianBlur in="StrokePaint" stdDeviation="2 4" x="25.25" y="9.5" width="13" height="40" result="paint"/>
          <feMerge><feMergeNode in="paint"/></feMerge>
        </filter>
        <rect x="8" y="12" width="30" height="24" fill="none" stroke="url(#stripes)" filter="url(#blur)"/>
        """
        // The opaque base and overlay form a fully opaque tile. Their composite
        // is blue and green stripes, each four device pixels high.
        let output = CGRect(x: 52.1875, y: 14.75, width: 22.75, height: 20)
        for (label, body) in [("source", ordinary), ("paint", chain)] {
            let drawing = try scene("""
            <svg width="96" height="48">
              <pattern id="stripes" patternUnits="userSpaceOnUse" width="8" height="16">
                <rect width="8" height="16" fill="blue"/><rect width="8" height="8" fill="lime"/>
              </pattern>
              <g transform="matrix(1.75 0 0 .5 8 10)">\(body)</g>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "overlapping-pattern-blur-\(label)", regions: [
                PixelRegion(x: 49, y: 13, width: 13, height: 12),
                PixelRegion(x: 62, y: 19, width: 16, height: 18),
            ]) { x, y in
                let coverage = pixelCoverage(x, y, in: output)
                let green = coverage * blurredStripe(y - 10, period: 8, sigma: 2)
                return [0, green, coverage - green, coverage].map { UInt8((255 * $0).rounded()) }
            }
        }
    }

    private func overlappingPattern(width: Int, height: Int, period: CGSize, phase: CGPoint,
                                    mirror: Bool, blueAlpha: Double = 1) throws -> SVGScene {
        try scene("""
        <svg width="\(width)" height="\(height)">
          <pattern id="p" width="\(period.width)" height="\(period.height)" patternUnits="userSpaceOnUse"
                   patternTransform="matrix(\(mirror ? -1 : 1) 0 0 \(mirror ? -1 : 1) \(phase.x) \(phase.y))">
            <rect width="\(period.width)" height="\(period.height)" fill="blue" fill-opacity="\(blueAlpha)"/>
            <rect width="\(period.width / 2)" height="\(period.height / 2)" fill="lime"/>
          </pattern>
          <rect width="100%" height="100%" fill="url(#p)"/>
        </svg>
        """)
    }

    // Calculate the area of the green half in each bitmap texel, then sample
    // the periodic signal between its pixel centers, including at the join.
    private func halfTileResponse(_ coordinate: Double, period: Double, texelCount: Double? = nil) -> Double {
        let count = texelCount ?? ceil(period)
        let offset = coordinate - floor(coordinate / period) * period
        let sample = offset * count / period - 0.5
        let left = floor(sample)
        func coverage(_ index: Double) -> Double {
            let texel = index - floor(index / count) * count
            return min(1, max(0, count / 2 - texel))
        }
        let weight = sample - left
        return coverage(left) * (1 - weight) + coverage(left + 1) * weight
    }

    func testAffinePeriodicPatternSampling() async throws {
        let side = 384
        let tie = 0.5 + 1.0 / 512
        let cases: [(String, CGAffineTransform, Double, Double)] = [
            ("rotation", CGAffineTransform(a: 0.8, b: 0.6, c: -0.6, d: 0.8, tx: 0.375, ty: 0.625), 8, 8),
            ("rotation-weight-tie", CGAffineTransform(a: 0.8, b: 0.6, c: -0.6, d: 0.8,
                    tx: 0.5 - (0.8 * tie - 0.6 * 0.25), ty: 0.5 - (0.6 * tie + 0.8 * 0.25)), 8, 8),
            ("rotation-30", CGAffineTransform(a: sqrt(3) / 2, b: 0.5, c: -0.5, d: sqrt(3) / 2,
                                              tx: 0.25, ty: 0.625), 8, 8),
            ("shear", CGAffineTransform(a: 1, b: 0, c: 0.75, d: 1, tx: 0.25, ty: 0.5), 8, 10),
            ("anisotropic", CGAffineTransform(a: 1.2, b: 0.9, c: -0.45, d: 0.6, tx: 0.25, ty: 0.5), 12, 6),
            ("odd-sheared-mirror", CGAffineTransform(a: -1, b: -0.5, c: 0.7, d: 1, tx: 0.75, ty: 0.25), 9, 10),
        ]
        for (label, transform, columns, rows) in cases {
            let drawing = try scene("""
            <svg width="\(side)" height="\(side)">
              <pattern id="p" width="8" height="8" patternUnits="userSpaceOnUse"
                       patternTransform="matrix(\(transform.a) \(transform.b) \(transform.c) \(transform.d) \(transform.tx) \(transform.ty))">
                <rect width="8" height="8" fill="blue"/>
                <rect width="4" height="4" fill="lime"/>
              </pattern>
              <rect width="100%" height="100%" fill="url(#p)"/>
            </svg>
            """)
            let renderer = try MVGRenderer()
            let compiled = try await renderer.compile(SVGRecorder.record(drawing))
            let inverse = transform.inverted()
            let whole = try PixelRegion(x: 0, y: 0, width: side, height: side)
            func pixels(in region: PixelRegion) async throws -> [UInt8] {
                let request = try RenderRequest(pageToPixels: .identity, region: region)
                let tile = try await renderer.render(compiled, request: request)
                var bytes = [UInt8](repeating: 0, count: region.width * region.height * 4)
                bytes.withUnsafeMutableBytes {
                    tile.texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                        from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
                }
                return bytes
            }
            let full = try await pixels(in: whole)
            var maxError = 0
            for y in 0..<side {
                for x in 0..<side {
                    let sample = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5).applying(inverse)
                    let green = halfTileResponse(sample.x, period: 8, texelCount: columns)
                        * halfTileResponse(sample.y, period: 8, texelCount: rows)
                    let expected = [Int(((1 - green) * 255).rounded()), Int((green * 255).rounded()), 0, 255]
                    let index = 4 * (y * side + x)
                    for channel in 0..<4 { maxError = max(maxError, abs(Int(full[index + channel]) - expected[channel])) }
                }
            }
            XCTAssertLessThanOrEqual(maxError, 1, label)
            for region in [try PixelRegion(x: 7, y: 11, width: 32, height: 31),
                           try PixelRegion(x: 341, y: 332, width: 26, height: 27)] {
                let crop = try await pixels(in: region)
                var different = 0
                for y in 0..<region.height {
                    let offset = 4 * (y * region.width)
                    let reference = 4 * ((region.y + y) * side + region.x)
                    for i in 0..<(4 * region.width) where crop[offset + i] != full[reference + i] { different += 1 }
                }
                print("Affine periodic \(label) maxError=\(maxError) cropDifferences=\(different)")
                XCTAssertEqual(different, 0, label)
            }
        }
    }

    func testOverlappingPatternFractionalRepeat() async throws {
        let variants: [(String, Int, CGSize, CGPoint, Bool, Double)] = [
            ("translated", 64, CGSize(width: 8, height: 8), CGPoint(x: 0.25, y: 0.5), false, 1),
            ("translated-mirror", 64, CGSize(width: 8, height: 8), CGPoint(x: 64.25, y: 64.5), true, 1),
            ("fractional-period", 64, CGSize(width: 7.5, height: 5.25), CGPoint(x: 0.25, y: 0.5), false, 1),
            ("fractional-period-mirror", 64, CGSize(width: 7.5, height: 5.25), CGPoint(x: 64.25, y: 64.5), true, 1),
            ("translucent", 64, CGSize(width: 7.5, height: 5.25), CGPoint(x: 0.25, y: 0.5), false, 0.5),
            ("dense-mirror", 448, CGSize(width: 1.25, height: 1.25), CGPoint(x: 448.25, y: 448.5), true, 1),
        ]
        for (label, side, period, phase, mirror, blueAlpha) in variants {
            let drawing = try overlappingPattern(width: side, height: side, period: period, phase: phase,
                                                 mirror: mirror, blueAlpha: blueAlpha)
            XCTAssertEqual(try SVGRecorder.record(drawing).commandCount, 1, label)
            let direction = mirror ? -1.0 : 1.0
            try await checkReferencePixels(drawing, label: "periodic-pattern-\(label)", regions: [
                PixelRegion(x: 5, y: side / 2 - 5, width: 17, height: 16),
                PixelRegion(x: side - 21, y: side - 19, width: 18, height: 16),
            ]) { x, y in
                let horizontal = halfTileResponse(direction * (Double(x) + 0.5 - phase.x), period: period.width)
                let vertical = halfTileResponse(direction * (Double(y) + 0.5 - phase.y), period: period.height)
                let green = horizontal * vertical
                let blue = (1 - green) * (255 * blueAlpha).rounded()
                return [0, 255 * green, blue, 255 * green + blue].map { UInt8($0.rounded()) }
            }
        }
    }

    func testOverlappingPatternAlignedMirrorReplay() async throws {
        let side = 64
        let period = CGSize(width: 4, height: 4)
        let drawing = try overlappingPattern(width: side, height: side, period: period,
                                             phase: CGPoint(x: 65, y: 65), mirror: true)
        try await checkReferencePixels(drawing, label: "overlapping-pattern-aligned-mirror", regions: [
            PixelRegion(x: 15, y: 9, width: 19, height: 20),
            PixelRegion(x: 36, y: 37, width: 17, height: 16),
        ]) { x, y in
            let green = (side - x) % 4 < 2 && (side - y) % 4 < 2
            return green ? [0, 255, 0, 255] : [0, 0, 255, 255]
        }
    }

    func testOversizedPatternUsesBoundedVectorReplay() async throws {
        let drawing = try overlappingPattern(width: 64, height: 48, period: CGSize(width: 20_000, height: 4),
                                             phase: .zero, mirror: false)
        try await checkReferencePixels(drawing, label: "oversized-pattern", regions: [
            PixelRegion(x: 15, y: 9, width: 19, height: 20),
        ]) { _, y in
            y % 4 < 2 ? [0, 255, 0, 255] : [0, 0, 255, 255]
        }
    }

    func testOversizedRotatedPatternReplay() async throws {
        let drawing = try scene("""
        <svg width="64" height="48">
          <pattern id="p" width="20000" height="4" patternUnits="userSpaceOnUse"
                   patternTransform="matrix(0 1 -.5 0 64 0)">
            <rect width="20000" height="4" fill="blue"/>
            <rect width="10000" height="2" fill="lime"/>
          </pattern>
          <rect width="100%" height="100%" fill="url(#p)"/>
        </svg>
        """)
        try await checkReferencePixels(drawing, label: "oversized-rotated-pattern", regions: [
            PixelRegion(x: 9, y: 13, width: 19, height: 17),
            PixelRegion(x: 37, y: 28, width: 22, height: 19),
        ]) { x, _ in
            x.isMultiple(of: 2) ? [0, 0, 255, 255] : [0, 255, 0, 255]
        }
    }

    func testOversizedShearedPatternReplayBudget() async throws {
        let drawing = try scene("""
        <svg width="1024" height="1024">
          <pattern id="p" width="1" height="1" patternUnits="userSpaceOnUse">
            <rect width="1" height="1" fill="blue"/>
            <rect width=".5" height=".5" fill="lime"/>
          </pattern>
          <rect width="100%" height="100%" fill="url(#p)"/>
        </svg>
        """)
        let list = try SVGRecorder.record(drawing)
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(list)
        let plan = try XCTUnwrap(compiled.storage as? PagePlan)
        let region = try PixelRegion(x: 13, y: 17, width: 22, height: 18)
        // The page is compact at recording time. A later device transform
        // produces the oversized, almost parallel tile axes.
        let transform = Affine2D(a: 20_000, b: 20_000, c: 20_000, d: 20_000.1,
                                 tx: 0.25 - 40_000 * 512, ty: 0.5 - 40_000.1 * 512)
        let request = try RenderRequest(pageToPixels: transform, region: region)
        let options = try request.options()
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)
        let atlas = GlyphAtlasCache(pool: try ResourcePool(budget))

        // The inverse bounding box covers about 160,000 cells. Only the
        // diagonal strip through it intersects this small device viewport.
        let deviceBounds = Rect2D(x: Double(region.x), y: Double(region.y),
                                  width: Double(region.width), height: Double(region.height))
        let oldBounds = try deviceBounds.applying(transform.inverted()).integral
        XCTAssertGreaterThan(oldBounds.width * oldBounds.height, 100_000)
        let probe = PatternFallbackBudget(limit: 3_000)
        let replay = PageReplay(options: options, indexed: true, atlas: atlas, patternFallbackBudget: probe)
        try replay.record(plan)
        let cost = 3_000 - probe.remaining
        print("Oversized sheared pattern visible replay cost=\(cost)")
        XCTAssertGreaterThan(cost, 0)
        XCTAssertLessThan(cost, 3_000)
        XCTAssertTrue(replay.textures.isEmpty)

        let exactBudget = PatternFallbackBudget(limit: cost)
        let exact = PageReplay(options: options, indexed: true, atlas: atlas, patternFallbackBudget: exactBudget)
        try exact.record(plan)
        XCTAssertEqual(exactBudget.remaining, 0)
        let short = PageReplay(options: options, indexed: true, atlas: atlas,
                               patternFallbackBudget: .init(limit: cost - 1))
        XCTAssertThrowsError(try short.record(plan)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }

        let prepared = try await renderer.prepare(compiled, request: request)
        XCTAssertTrue(prepared.work.plan.surfaces.isEmpty)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let allocation = try AllocationPlan(prepared.work.plan, device: device,
                                            growth: 1, external: false, request: request)
        let capped = try MVGRenderer(device: device, budget: .init(cpuBytes: 16 << 20,
                                      gpuBytes: allocation.bytes - 1, inFlight: 1))
        do {
            _ = try await capped.render(capped.compile(list), request: request)
            XCTFail("Expected GPU budget rejection")
        } catch MVGError.capacityExceeded {}
        let usage = await capped.usage()
        XCTAssertEqual(usage.inFlight, 0)
        XCTAssertEqual(usage.gpuBytes, 0)
    }

    func testOversizedNestedPatternChargesTransitiveWork() async throws {
        let drawing = try scene("""
        <svg width="16" height="4">
          <pattern id="ink" width="2" height="2" patternUnits="userSpaceOnUse">
            <rect width="2" height="2" fill="blue"/><rect width="1" height="1" fill="lime"/>
          </pattern>
          <pattern id="large" width="20000" height="8" patternUnits="userSpaceOnUse">
            <rect width="20000" height="8" fill="url(#ink)"/>
          </pattern>
          <rect width="100%" height="100%" fill="url(#large)"/>
        </svg>
        """)
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(SVGRecorder.record(drawing))
        let plan = try XCTUnwrap(compiled.storage as? PagePlan)
        guard case .pattern(let pattern) = plan.recording.commands.first else {
            return XCTFail("Expected a recorded pattern")
        }
        // One outer fill and two commands to rasterize its nested pattern.
        XCTAssertEqual(pattern.replayCost, 3)
        let request = try RenderRequest(pageToPixels: .identity,
                                        region: PixelRegion(x: 0, y: 0, width: 16, height: 4))
        let budget = try MVGBudget(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)
        let atlas = GlyphAtlasCache(pool: try ResourcePool(budget))
        let exactBudget = PatternFallbackBudget(limit: 3)
        let exact = PageReplay(options: try request.options(), indexed: true, atlas: atlas, patternFallbackBudget: exactBudget)
        try exact.record(plan)
        XCTAssertEqual(exactBudget.remaining, 0)
        let short = PageReplay(options: try request.options(), indexed: true, atlas: atlas,
                               patternFallbackBudget: .init(limit: 2))
        XCTAssertThrowsError(try short.record(plan)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testOversizedNestedPatternInsideComplexClips() async throws {
        let drawing = try scene("""
        <svg width="64" height="40">
          <defs>
            <pattern id="inner" patternUnits="userSpaceOnUse" width="20000" height="2">
              <rect width="20000" height="2" fill="blue"/>
              <rect width="20000" height="1" fill="lime"/>
            </pattern>
            <pattern id="outer" patternUnits="userSpaceOnUse" width="20000" height="6">
              <rect width="20000" height="6" fill="red"/>
              <rect width="20000" height="4" fill="url(#inner)"/>
            </pattern>
            <clipPath id="hole">
              <path clip-rule="evenodd" d="M3 3H61V37H3Z M19 14H45V26H19Z"/>
            </clipPath>
            <clipPath id="bands">
              <rect x="6" y="6" width="45" height="12"/>
              <rect x="13" y="21" width="45" height="13"/>
            </clipPath>
          </defs>
          <g clip-path="url(#hole)">
            <g clip-path="url(#bands)">
              <rect width="64" height="40" fill="url(#outer)" opacity=".5"/>
            </g>
          </g>
        </svg>
        """)
        try await checkReferencePixels(drawing, label: "oversized-nested-complex-clips", regions: [
            PixelRegion(x: 15, y: 10, width: 21, height: 15),
            PixelRegion(x: 34, y: 21, width: 25, height: 15),
            PixelRegion(x: 19, y: 14, width: 26, height: 12),
        ]) { x, y in
            let inBand = ((6..<51).contains(x) && (6..<18).contains(y))
                || ((13..<58).contains(x) && (21..<34).contains(y))
            let inHole = (19..<45).contains(x) && (14..<26).contains(y)
            guard inBand && !inHole else { return [0, 0, 0, 0] }
            if y % 6 >= 4 { return [128, 0, 0, 128] }
            return y.isMultiple(of: 2) ? [0, 128, 0, 128] : [0, 0, 128, 128]
        }
    }

    func testOversizedNestedPatternBudgetWithClipStack() async throws {
        let drawing = try scene("""
        <svg width="48" height="400">
          <pattern id="inner" width="20000" height="1" patternUnits="userSpaceOnUse">
            <rect width="20000" height="1" fill="blue"/>
            <rect width="10000" height="1" fill="lime"/>
          </pattern>
          <pattern id="outer" width="20000" height="2" patternUnits="userSpaceOnUse">
            <rect y="-250" width="20000" height="900" fill="url(#inner)"/>
          </pattern>
          <clipPath id="upper">
            <path clip-rule="evenodd" d="M4 10H42V14H4Z M18 10H30V14H18Z"/>
          </clipPath>
          <clipPath id="lower">
            <rect x="8" y="270" width="32" height="2"/>
          </clipPath>
          <g clip-path="url(#upper)"><rect width="48" height="400" fill="url(#outer)"/></g>
          <g clip-path="url(#lower)"><rect width="48" height="400" fill="url(#outer)"/></g>
        </svg>
        """)
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(SVGRecorder.record(drawing))
        let plan = try XCTUnwrap(compiled.storage as? PagePlan)
        let atlas = GlyphAtlasCache(pool: try ResourcePool(.init(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)))
        let region = try PixelRegion(x: 0, y: 0, width: 48, height: 400)
        let request = try RenderRequest(pageToPixels: .identity, region: region)
        let options = try request.options()
        // Three outer tiles cost three commands each. The inner fill extends
        // beyond every parent tile, but only two inner rows per tile count.
        let budget = PatternFallbackBudget(limit: 21)
        let exact = PageReplay(options: options, indexed: true, atlas: atlas, patternFallbackBudget: budget)
        try exact.record(plan)
        XCTAssertEqual(budget.remaining, 0)
        XCTAssertTrue(exact.textures.isEmpty)
        let short = PageReplay(options: options, indexed: true, atlas: atlas,
                               patternFallbackBudget: .init(limit: 20))
        XCTAssertThrowsError(try short.record(plan)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }
        let narrow = try PixelRegion(x: 12, y: 268, width: 21, height: 6)
        let localBudget = PatternFallbackBudget(limit: 7)
        let local = PageReplay(options: try RenderRequest(pageToPixels: .identity, region: narrow).options(),
                               indexed: true, atlas: atlas, patternFallbackBudget: localBudget)
        try local.record(plan)
        XCTAssertEqual(localBudget.remaining, 0)
        XCTAssertTrue(local.textures.isEmpty)
    }

    func testOversizedPatternBudgetIsSharedWithOffscreenClip() async throws {
        let drawing = try scene("""
        <svg width="32" height="8">
          <pattern id="p" width="20000" height="2" patternUnits="userSpaceOnUse">
            <rect width="20000" height="2" fill="blue"/>
            <rect width="10000" height="1" fill="lime"/>
          </pattern>
          <clipPath id="union">
            <rect width="5" height="8"/><rect x="8" width="8" height="8"/>
          </clipPath>
          <g clip-path="url(#union)"><rect width="16" height="8" fill="url(#p)"/></g>
          <rect x="16" width="16" height="8" fill="url(#p)"/>
        </svg>
        """)
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(SVGRecorder.record(drawing))
        let plan = try XCTUnwrap(compiled.storage as? PagePlan)
        let region = try PixelRegion(x: 0, y: 0, width: 32, height: 8)
        let options = try RenderRequest(pageToPixels: .identity, region: region).options()
        let atlas = GlyphAtlasCache(pool: try ResourcePool(.init(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)))
        let budget = PatternFallbackBudget(limit: 16)
        let exact = PageReplay(options: options, atlas: atlas, patternFallbackBudget: budget)
        try exact.record(plan)
        XCTAssertEqual(budget.remaining, 0)
        XCTAssertEqual(exact.textures.count, 1)
        let short = PageReplay(options: options, atlas: atlas, patternFallbackBudget: .init(limit: 15))
        XCTAssertThrowsError(try short.record(plan)) {
            guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testOversizedPatternInsideWideMaskUsesLocalSurface() async throws {
        for mode in ["alpha", "luminance"] {
            let drawing = try scene("""
            <svg width="64" height="36">
              <defs>
                <pattern id="ink" width="20000" height="4" patternUnits="userSpaceOnUse">
                  <rect width="20000" height="4" fill="blue"/>
                  <rect width="20000" height="2" fill="lime"/>
                </pattern>
                <pattern id="veil" width="20000" height="6" patternUnits="userSpaceOnUse">
                  <rect width="20000" height="2" fill="white"/>
                  <rect y="2" width="20000" height="2" fill="black"/>
                  <rect y="4" width="20000" height="2" fill="white" opacity=".5"/>
                </pattern>
                <mask id="m" mask-type="\(mode)" maskUnits="userSpaceOnUse" x="0" y="6" width="20000" height="24">
                  <rect y="6" width="20000" height="24" fill="url(#veil)"/>
                </mask>
              </defs>
              <rect y="6" width="20000" height="24" fill="url(#ink)" mask="url(#m)"/>
            </svg>
            """)
            try await checkReferencePixels(drawing, label: "oversized-pattern-wide-mask-\(mode)", regions: [
                PixelRegion(x: 9, y: 11, width: 22, height: 9),
                PixelRegion(x: 45, y: 23, width: 16, height: 10),
            ]) { _, y in
                guard (6..<30).contains(y) else { return [0, 0, 0, 0] }
                let alpha: UInt8
                switch y % 6 {
                case 0, 1: alpha = 255
                case 2, 3: alpha = mode == "alpha" ? 255 : 0
                default: alpha = 128
                }
                return y % 4 < 2 ? [0, alpha, 0, alpha] : [0, 0, alpha, alpha]
            }
            let renderer = try MVGRenderer()
            let page = try await renderer.compile(SVGRecorder.record(drawing))
            let crop = try PixelRegion(x: 9, y: 11, width: 22, height: 9)
            let prepared = try await renderer.prepare(page, request: RenderRequest(pageToPixels: .identity, region: crop))
            let surfaces = prepared.work.plan.surfaces
            XCTAssertEqual(surfaces.count, 3)
            XCTAssertTrue(surfaces.allSatisfy { $0.width == 24 && $0.height == 11 })
        }
    }

    private enum AffineMaskInput {
        case plain, paintBlur, shiftedBlur, bandedBlur, wideBlur
    }

    func testOversizedPatternInsideAffineMask() async throws {
        try await checkOversizedPatternInsideAffineMask(.plain)
    }

    func testOversizedPatternInsideFilteredAffineMask() async throws {
        try await checkOversizedPatternInsideAffineMask(.paintBlur)
        try await checkOversizedPatternInsideAffineMask(.shiftedBlur)
    }

    func testOversizedPatternInsideSummedBoxAffineMask() async throws {
        try await checkOversizedPatternInsideAffineMask(.bandedBlur)
        try await checkOversizedPatternInsideAffineMask(.wideBlur)
    }

    func testWideSummedBoxAffineMaskReplay() async throws {
        for output in [ColorSpace.linearSRGB, .displayP3] {
            try await checkOversizedPatternInsideAffineMask(.bandedBlur, output: output)
            try await checkOversizedPatternInsideAffineMask(.wideBlur, output: output)
        }
    }

    func testWideDualAxisSummedBoxAffineMaskReplay() async throws {
        try await checkWideTwoAxisAffineMask(deviation: .init(24, 31))
    }

    func testWideMixedGaussianAffineMaskReplay() async throws {
        try await checkWideTwoAxisAffineMask(deviation: .init(4, 31), directAxis: 0)
        try await checkWideTwoAxisAffineMask(deviation: .init(24, 4), directAxis: 1)
    }

    private func checkWideTwoAxisAffineMask(deviation: SIMD2<Double>, directAxis: Int? = nil) async throws {
        let patches: [(CGRect, SIMD4<Double>)] = [
            (.init(x: 667, y: 528, width: 92, height: 96), .init(1.22494, -0.042057, -0.019638, 1)),
            (.init(x: 759, y: 528, width: 100, height: 96), .init(-0.22494, 1.042057, -0.078636, 1)),
            (.init(x: 667, y: 624, width: 92, height: 76), .init(-0.22494, 1.042057, -0.078636, 1)),
            (.init(x: 759, y: 624, width: 100, height: 76), .init(1.22494, -0.042057, -0.019638, 1) * 0.75),
        ]
        let mask: [(CGRect, Double)] = [
            (.init(x: 620, y: 480, width: 150, height: 240), 0.5),
            (.init(x: 770, y: 496, width: 150, height: 192), 1),
        ]
        let extent = CGSize(width: 1536, height: 1280)
        let drawing = try scene("""
        <svg width="1536" height="1280">
          <defs>
            <mask id="veil" mask-type="alpha" maskUnits="userSpaceOnUse" x="0" y="0" width="1536" height="1280">
              <rect x="620" y="480" width="150" height="240" fill="white" opacity=".5"/>
              <rect x="770" y="496" width="150" height="192" fill="white"/>
            </mask>
            <filter id="soft" filterUnits="userSpaceOnUse" x="0" y="0" width="1536" height="1280"
                    color-interpolation-filters="linearRGB">
              <feGaussianBlur stdDeviation="\(deviation.x) \(deviation.y)"/>
            </filter>
          </defs>
          <g filter="url(#soft)" mask="url(#veil)">
            <rect x="667" y="528" width="92" height="96" fill="color(display-p3 1 0 0)"/>
            <rect x="759" y="528" width="100" height="96" fill="color(display-p3 0 1 0)"/>
            <rect x="667" y="624" width="92" height="76" fill="color(display-p3 0 1 0)"/>
            <rect x="759" y="624" width="100" height="76" fill="color(display-p3 1 0 0)" opacity=".75"/>
          </g>
        </svg>
        """)
        let transforms: [(String, CGAffineTransform, SIMD2<Double>)] = [
            ("rotation", .init(a: 0.6, b: 0.8, c: -0.8, d: 0.6, tx: 39.125, ty: 34.375), .init(1, 1)),
            ("shear", .init(a: 1, b: 0, c: 0.75, d: 1, tx: 39.125, ty: 34.375), .init(1, 1.25)),
        ]
        let viewport = try PixelRegion(x: 0, y: 0, width: 80, height: 72)
        let regions = [viewport, try PixelRegion(x: 44, y: 12, width: 14, height: 13),
                       try PixelRegion(x: 7, y: 45, width: 17, height: 18),
                       try PixelRegion(x: 63, y: 52, width: 15, height: 16)]
        for (name, placement, scale) in transforms {
            let sigma = deviation * scale
            let rx = Int(ceil(3 * sigma.x)), ry = Int(ceil(3 * sigma.y))
            let x = directAxis == 0 ? directGaussianWeights(sigma: sigma.x, radius: rx)
                : summedBoxWeights(sigma: sigma.x, radius: rx)
            let y = directAxis == 1 ? directGaussianWeights(sigma: sigma.y, radius: ry)
                : summedBoxWeights(sigma: sigma.y, radius: ry)
            var boxRadii = [0: rx, 1: ry]
            var directRadii = [Int: Int]()
            var label = name
            if let directAxis {
                directRadii[directAxis] = boxRadii.removeValue(forKey: directAxis)
                label += directAxis == 0 ? " direct-x" : " direct-y"
            }
            // Precompute each rectangle's independent one-axis convolutions.
            // The product gives the 2D coverage without replaying either shader.
            func convolved(_ low: Double, _ high: Double, count: Int, radius: Int, weights: [Double]) -> [Double] {
                let start = Int(low), end = Int(high)
                return (0..<count).map { position in
                    let first = max(start - position, -radius), last = min(end - position - 1, radius)
                    guard first <= last else { return 0 }
                    return weights[(first + radius)...(last + radius)].reduce(0, +)
                }
            }
            let ink = patches.map { rect, color in
                (convolved(rect.minX * scale.x, rect.maxX * scale.x, count: Int(extent.width * scale.x),
                           radius: rx, weights: x),
                 convolved(rect.minY * scale.y, rect.maxY * scale.y, count: Int(extent.height * scale.y),
                           radius: ry, weights: y), color)
            }
            func texel(_ x: Int, _ y: Int) -> SIMD4<Double> {
                let center = CGPoint(x: (Double(x) + 0.5) / scale.x, y: (Double(y) + 0.5) / scale.y)
                guard let alpha = mask.first(where: { $0.0.contains(center) })?.1 else { return .zero }
                return ink.reduce(.zero) { $0 + $1.2 * ($1.0[x] * $1.1[y] * alpha) }
            }
            for output in [ColorSpace.linearSRGB, .displayP3] {
                try await checkWideAffineMask(drawing, label: label, output: output,
                    transform: placement.translatedBy(x: -754, y: -608), regions: regions,
                    scale: scale, radii: boxRadii, directRadii: directRadii, texel: texel)
            }
        }
    }

    private func directGaussianWeights(sigma: Double, radius: Int) -> [Double] {
        let taps = (-radius...radius).map { (8192 * exp(-0.5 * pow(Double($0) / sigma, 2))).rounded() }
        let total = taps.reduce(0, +)
        return taps.map { $0 / total }
    }

    private func summedBoxWeights(sigma: Double, radius: Int) -> [Double] {
        let support = ceil(3 * sigma)
        let stride = radius / 48 + 1
        let normalization = sqrt(2 * Double.pi) * sigma * erf((support + 0.5) / (sqrt(2) * sigma))
        return (-radius...radius).map { offset in
            let low = abs(offset) / stride * stride
            let high = min(low + stride - 1, radius)
            let center = Double(low + high) / 2
            return exp(-0.5 * pow(center / sigma, 2)) / normalization
        }
    }

    func testLocalGaussianUsesReferenceKernelWithinWorkBudget() throws {
        let reference = 4_000_000
        XCTAssertNil(GaussianKernel(sigma: 320, length: 128, pixels: reference))
        guard case .summedBoxes(let boxes)? = GaussianKernel(sigma: 320, length: 128,
                    referencePixels: reference, workPixels: 20_000) else {
            return XCTFail("Expected a reference box kernel for the smaller dispatch")
        }
        XCTAssertEqual(boxes.first?.radius, 127)
        XCTAssertNil(GaussianKernel(sigma: 320, length: 128, referencePixels: reference, workPixels: 3_000_000))
    }

    private func checkOversizedPatternInsideAffineMask(_ input: AffineMaskInput,
                                                      output: ColorSpace = .sRGB) async throws {
        let filtered = input != .plain
        let floating = output != .sRGB
        let shifted = input == .shiftedBlur
        let summed = input == .bandedBlur || input == .wideBlur
        let width = summed ? 19_600 : 20_000
        let filterY = summed ? 0 : (shifted ? 4 : 9)
        let filterHeight = summed ? 128 : (shifted ? 136 : 126)
        let deviation = input == .wideBlur ? 320.0 : (summed ? 18.0 : 0.8)
        let primitives: String
        switch input {
        case .plain, .paintBlur:
            primitives = #"<feGaussianBlur in="FillPaint" stdDeviation="0 .8"/>"#
        case .shiftedBlur:
            primitives = #"<feGaussianBlur in="SourceGraphic" stdDeviation="0 .8" result="blur"/><feOffset in="blur" dy="4"/>"#
        case .bandedBlur, .wideBlur:
            primitives = #"<feGaussianBlur in="SourceGraphic" stdDeviation="0 \#(deviation)"/>"#
        }
        let cases: [(String, CGAffineTransform, Int, Int, (plain: Int, paint: Int, shifted: Int))] = [
            ("quarter-turn", .init(a: 0, b: 1, c: -1, d: 0, tx: 39.125, ty: 34.375), 16, 17, (16, 0, 0)),
            ("rotation", .init(a: 0.6, b: 0.8, c: -0.8, d: 0.6, tx: 39.125, ty: 34.375), 21, 22, (21, 35, 30)),
            ("shear", .init(a: 1, b: 0, c: 0.75, d: 1, tx: 39.125, ty: 34.375), 27, 19, (14, 31, 23)),
        ]
        let crop = try PixelRegion(x: 44, y: 12, width: 14, height: 13)
        let viewport = try PixelRegion(x: 0, y: 0, width: 80, height: 72)
        let regions = [crop, try PixelRegion(x: 7, y: 45, width: 17, height: 18),
                       try PixelRegion(x: 63, y: 52, width: 15, height: 16)]
        for (name, placement, sampleWidth, sampleHeight, costs) in cases.dropFirst(filtered ? 1 : 0) {
            let label = summed ? "summed-\(Int(deviation)) \(name)" : (shifted ? "shifted \(name)" : (filtered ? "filtered \(name)" : name))
            let filter = filtered ? #"filter="url(#soft)""# : ""
            let lowerColor = floating ? "color(display-p3 1 0 0)" : "blue"
            let upperColor = floating ? "color(display-p3 0 1 0)" : "lime"
            let filterSpace = floating ? "linearRGB" : "sRGB"
            let drawing = try scene("""
            <svg width="\(width)" height="144">
              <defs>
                <pattern id="ink" patternUnits="userSpaceOnUse" width="\(width)" height="8">
                  <rect width="\(width)" height="8" fill="\(lowerColor)"/>
                  <rect width="\(width)" height="4" fill="\(upperColor)"/>
                </pattern>
                <pattern id="veil" patternUnits="userSpaceOnUse" width="\(width)" height="12">
                  <rect width="\(width)" height="4" fill="white"/>
                  <rect y="4" width="\(width)" height="4" fill="black"/>
                  <rect y="8" width="\(width)" height="4" fill="white" opacity=".5"/>
                </pattern>
                <mask id="m" mask-type="luminance" maskUnits="userSpaceOnUse" x="0" y="0" width="\(width)" height="144">
                  <rect width="\(width)" height="144" fill="url(#veil)"/>
                </mask>
                <filter id="soft" color-interpolation-filters="\(filterSpace)" filterUnits="userSpaceOnUse"
                        x="0" y="\(filterY)" width="\(width)" height="\(filterHeight)">
                  \(primitives)
                </filter>
              </defs>
              <rect width="\(width)" height="144" fill="url(#ink)" mask="url(#m)" \(filter)/>
            </svg>
            """, limits: SVGLimits(surfaceBytes: 192 << 20))
            let transform = placement.translatedBy(x: -9_000, y: summed ? -64 : -72)
            let inverse = transform.inverted()
            let texelsPerY = (name == "shear") ? 1.25 : 1.0
            let offset = shifted ? Int(4 * texelsPerY) : 0
            // The standalone FillPaint blur adds ceil(3 × .8) + 2 rows
            // to either side in user space, before scaling the texel grid.
            let sourceBox = CGRect(x: 0, y: filtered && !summed ? 4 : 0, width: width,
                                   height: summed ? 128 : (filtered ? 136 : 144))
            let sourceHeight = Int(sourceBox.height * texelsPerY)
            let sigma = deviation * texelsPerY
            let support = Int(ceil(3 * sigma))
            let radius = summed ? min(support, sourceHeight - 1) : (filtered ? support : 0)
            let weights: [Double]
            if summed {
                // Independently evaluate each coefficient at its band's
                // midpoint. The normalization covers the unclipped support.
                weights = summedBoxWeights(sigma: sigma, radius: radius)
            } else {
                let raw = (-radius...radius).map { exp(-0.5 * pow(Double($0) / sigma, 2)) }
                let sum = raw.reduce(0, +)
                weights = raw.map { $0 / sum }
            }
            func userRow(_ row: Int) -> Int {
                Int(floor((Double(row) + 0.5) / texelsPerY + sourceBox.minY))
            }
            func bands(_ row: Int) -> (green: Double, covered: Double, mask: Double) {
                let y = userRow(row)
                let veilRow = (y % 12 + 12) % 12
                let alpha: Double = veilRow < 4 ? 1 : (veilRow < 8 ? 0 : (floating ? 0.5 : 128.0 / 255))
                var green = 0.0, covered = 0.0
                for (i, weight) in weights.enumerated() {
                    let tap = row + i - radius - offset
                    guard (0..<sourceHeight).contains(tap) else { continue }
                    let sourceRow = userRow(tap)
                    covered += weight
                    if (sourceRow % 8 + 8) % 8 < 4 { green += weight }
                }
                return (green, covered, alpha)
            }
            if floating {
                let texels = (0..<sourceHeight).map { row -> SIMD4<Double> in
                    let (coverage, covered, mask) = bands(row)
                    let alpha = covered * mask
                    let green = coverage * mask
                    let red = alpha - green
                    // D65 Display P3 primaries expressed in extended linear sRGB.
                    let rgb = red * SIMD3(1.22494, -0.042057, -0.019638)
                        + green * SIMD3(-0.22494, 1.042057, -0.078636)
                    return .init(rgb.x, rgb.y, rgb.z, alpha)
                }
                try await checkWideAffineMask(drawing, label: label, output: output, transform: transform,
                    regions: [viewport] + regions, scale: .init(1, texelsPerY), radii: [1: radius]) { _, y in texels[y] }
                continue
            }
            func texel(_ row: Int) -> [UInt8] {
                let (green, covered, mask) = bands(row)
                let alpha = mask * 255
                func channel(_ value: Double) -> UInt8 {
                    let premultiplied = (255 * min(1, max(0, value))).rounded()
                    return UInt8((premultiplied * alpha / 255).rounded())
                }
                return [0, channel(green), channel(covered - green), channel(covered)]
            }
            let bitmap = try bitmapPixels(drawing, viewport.width, viewport.height, transform: transform)
            let renderer = try MVGRenderer()
            let page = try await renderer.compile(SVGRecorder.record(drawing))
            let mapping = Affine2D(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                   tx: transform.tx, ty: transform.ty)
            var full = [UInt8]()
            var boxParameters: [Float]?
            for region in [viewport] + regions {
                let request = try RenderRequest(pageToPixels: mapping, region: region)
                let prepared = try await renderer.prepare(page, request: request)
                if region == crop {
                    let surfaces = prepared.work.plan.surfaces
                    XCTAssertEqual(surfaces.count, shifted || summed ? 5 : (filtered ? 6 : 3), label)
                    let expectedHeight = summed
                        ? (input == .wideBlur ? sourceHeight : (name == "shear" ? 138 : 110))
                        : sampleHeight + 2 * (radius + offset)
                    XCTAssertTrue(surfaces.allSatisfy { $0.width == sampleWidth && $0.height == expectedHeight }, label)
                }
                if summed {
                    let passes = prepared.work.plan.effects.values.flatMap { $0 }
                    let box = try XCTUnwrap(passes.first { $0.values.first == 19 }, label)
                    XCTAssertEqual(passes.count { $0.values.first == 18 }, 1, label)
                    XCTAssertEqual(box.values[4], Float(radius), label)
                    if let boxParameters { XCTAssertEqual(box.values, boxParameters, label) }
                    else { boxParameters = box.values }
                }
                let tile = try await renderer.submit(prepared).result()
                var bytes = [UInt8](repeating: 0, count: region.width * region.height * 4)
                bytes.withUnsafeMutableBytes {
                    tile.texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                        from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
                }
                var metalError = 0, cropError = 0
                for y in 0..<region.height {
                    for x in 0..<region.width {
                        let pageX = x + region.x, pageY = y + region.y
                        let source = CGPoint(x: Double(pageX) + 0.5, y: Double(pageY) + 0.5).applying(inverse)
                        let coordinate = (source.y - sourceBox.minY) * texelsPerY - 0.5
                        let row = Int(floor(coordinate))
                        let fraction = coordinate - Double(row)
                        let weight = summed ? (fraction * 256).rounded() / 256 : fraction
                        let interpolated = zip(texel(row), texel(row + 1)).map {
                            Double($0) * (1 - weight) + Double($1) * weight
                        }
                        let offset = 4 * (y * region.width + x)
                        let fullOffset = 4 * (pageY * viewport.width + pageX)
                        bytes.swapAt(offset, offset + 2)
                        for channel in 0..<4 {
                            let actual = Int(bytes[offset + channel])
                            let reference = interpolated[channel]
                            metalError = max(metalError, abs(actual - Int(reference.rounded())))
                            if !full.isEmpty {
                                let delta = abs(actual - Int(full[fullOffset + channel]))
                                cropError = max(cropError, delta)
                            }
                        }
                    }
                }
                print("Affine mask \(label) \(region) metalError=\(metalError) cropError=\(cropError)")
                XCTAssertLessThanOrEqual(metalError, 1, label)
                XCTAssertEqual(cropError, 0, label)
                if full.isEmpty {
                    XCTAssertTrue(bitmap == bytes, "Bitmap export diverged from Metal: \(label)")
                    full = bytes
                }
            }

            let plan = try XCTUnwrap(page.storage as? PagePlan)
            let atlas = GlyphAtlasCache(pool: try ResourcePool(.init(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)))
            let options = try RenderRequest(pageToPixels: mapping, region: crop).options()
            let cost: Int
            switch input {
            case .plain: cost = costs.plain
            case .paintBlur: cost = costs.paint
            case .shiftedBlur: cost = costs.shifted
            case .bandedBlur: cost = 78
            case .wideBlur: cost = 87
            }
            let budget = PatternFallbackBudget(limit: cost)
            try PageReplay(options: options, indexed: true, atlas: atlas, patternFallbackBudget: budget).record(plan)
            XCTAssertEqual(budget.remaining, 0, label)
            print("Affine mask \(label) patternCost=\(cost)")
            let short = PageReplay(options: options, indexed: true, atlas: atlas,
                                   patternFallbackBudget: .init(limit: cost - 1))
            XCTAssertThrowsError(try short.record(plan), label) {
                guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    private func checkWideAffineMask(_ drawing: SVGScene, label: String, output: ColorSpace,
                                     transform: CGAffineTransform, regions: [PixelRegion],
                                     scale: SIMD2<Double>, radii: [Int: Int], directRadii: [Int: Int] = [:],
                                     texel: (Int, Int) -> SIMD4<Double>) async throws {
        let renderer = try MVGRenderer()
        let list = try SVGRecorder.record(drawing)
        let page = try await renderer.compile(list)
        let mapping = Affine2D(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                               tx: transform.tx, ty: transform.ty)
        let inverse = transform.inverted()
        let viewport = try XCTUnwrap(regions.first)
        var full = [SIMD4<Float16>]()
        let twoAxis = radii.count + directRadii.count == 2
        var gaussianParameters: [[Float]]?
        for region in regions {
            let request = try RenderRequest(pageToPixels: mapping, region: region, output: output)
            let prepared = try await renderer.prepare(page, request: request)
            let plan = prepared.work.plan
            let passes = plan.effects.keys.sorted().flatMap { plan.effects[$0, default: []] }
            let boxes = passes.filter { $0.values.first == 20 }
            let direct = passes.filter { $0.values.first == 4 }
            let scans = passes.filter(\.compensatedScan)
            XCTAssertEqual(boxes.map { Int($0.values[1]) }, radii.keys.sorted(), label)
            XCTAssertEqual(direct.map { Int($0.values[1]) }, directRadii.keys.sorted(), label)
            XCTAssertEqual(scans.count, boxes.count, label)
            for (scan, box) in zip(scans, boxes) {
                XCTAssertEqual(scan.other, box.other)
                XCTAssertEqual(scan.target, box.input)
                XCTAssertEqual(plan.surfaces[scan.other].descriptor.pixelFormat, .rgba32Float)
                XCTAssertEqual(Int(box.values[4]), radii[Int(box.values[1])])
            }
            let residuals = Set(scans.map(\.other))
            XCTAssertEqual(residuals.count, 1, label)
            for convolution in direct {
                XCTAssertEqual(Int(convolution.values[2]), directRadii[Int(convolution.values[1])], label)
                XCTAssertEqual(plan.surfaces[convolution.target].descriptor.pixelFormat, .rgba32Float, label)
                if convolution.values[1] == 1, radii[0] != nil {
                    let box = try XCTUnwrap(boxes.first)
                    XCTAssertEqual(convolution.input, box.target, label)
                    XCTAssertEqual(convolution.target, box.other, label)
                    XCTAssertNotEqual(convolution.target, convolution.input, label)
                    XCTAssertNotEqual(convolution.target, box.input, label)
                    XCTAssertEqual(plan.surfaces.count, 6, label)
                } else {
                    XCTAssertFalse(residuals.contains(convolution.target), label)
                }
            }
            let gaussian = passes.filter { $0.values.first == 4 || $0.values.first == 20 }
            XCTAssertEqual(gaussian.map { Int($0.values[1]) }, (Array(radii.keys) + directRadii.keys).sorted(), label)
            if directRadii[0] != nil && radii[1] != nil {
                let convolution = try XCTUnwrap(direct.first)
                let scan = try XCTUnwrap(scans.first)
                let box = try XCTUnwrap(boxes.first)
                XCTAssertEqual(convolution.target, scan.input, label)
                XCTAssertEqual(box.target, convolution.target, label)
                XCTAssertNotEqual(box.target, box.input, label)
                XCTAssertNotEqual(box.target, box.other, label)
                XCTAssertEqual(plan.surfaces.count, 6, label)
            }
            if radii.count == 2 {
                let firstScan = try XCTUnwrap(scans.first)
                let secondScan = try XCTUnwrap(scans.last)
                let firstBox = try XCTUnwrap(boxes.first)
                XCTAssertEqual(secondScan.input, firstBox.target, label)
                XCTAssertEqual(secondScan.target, firstScan.target, label)
                XCTAssertNotEqual(secondScan.target, secondScan.input, label)
                XCTAssertNotEqual(secondScan.target, secondScan.other, label)
                XCTAssertEqual(plan.surfaces[secondScan.target].descriptor.pixelFormat, .rgba32Float, label)
                XCTAssertEqual(plan.surfaces.count, 7, label)
            }
            if let gaussianParameters { XCTAssertEqual(gaussian.map(\.values), gaussianParameters) }
            else { gaussianParameters = gaussian.map(\.values) }
            let tile: RenderedTile
            if twoAxis, output == .displayP3, region == regions[1] {
                let scan = try XCTUnwrap(scans.first)
                tile = try await renderWithResidualBudget(list, request: request, prepared: prepared,
                    device: renderer.backend.device, residual: plan.surfaces[scan.other], label: label,
                    kind: directRadii.isEmpty ? "Dual-axis" : "Mixed-axis")
            } else {
                tile = try await renderer.submit(prepared).result()
            }
            XCTAssertEqual(tile.texture.pixelFormat, .rgba16Float)
            var pixels = [SIMD4<Float16>](repeating: .zero, count: region.width * region.height)
            pixels.withUnsafeMutableBytes {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 8,
                    from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
            }
            var referenceError = 0.0, cropError = 0.0, differences = 0
            var referenceOverage = 0.0
            var extended = false, aboveOne = false
            for y in 0..<region.height {
                for x in 0..<region.width {
                    let pageX = x + region.x, pageY = y + region.y
                    let source = CGPoint(x: Double(pageX) + 0.5, y: Double(pageY) + 0.5).applying(inverse)
                    let sx = source.x * scale.x - 0.5, sy = source.y * scale.y - 0.5
                    let col = Int(floor(sx)), row = Int(floor(sy))
                    let tx = sx - Double(col), ty = sy - Double(row)
                    let left = texel(col, row) * (1 - ty) + texel(col, row + 1) * ty
                    let right = texel(col + 1, row) * (1 - ty) + texel(col + 1, row + 1) * ty
                    let linear = left * (1 - tx) + right * tx
                    let reference: SIMD4<Double>
                    if output == .displayP3, linear.w > 0 {
                        let rgb = SIMD3(linear.x, linear.y, linear.z) / linear.w
                        let p3 = SIMD3(0.822462 * rgb.x + 0.177538 * rgb.y,
                                       0.033194 * rgb.x + 0.966806 * rgb.y,
                                       0.017083 * rgb.x + 0.072397 * rgb.y + 0.910520 * rgb.z)
                        func encode(_ value: Double) -> Double {
                            let v = min(1, max(0, value))
                            return (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055) * linear.w
                        }
                        reference = .init(encode(p3.x), encode(p3.y), encode(p3.z), linear.w)
                    } else {
                        reference = linear
                    }
                    let pixel = pixels[y * region.width + x]
                    extended = extended || pixel.x < 0 || pixel.y < 0 || pixel.z < 0
                    for channel in 0..<4 {
                        let value = Double(pixel[channel])
                        let expected = reference[channel]
                        let error = value.isFinite ? abs(value - expected) : .infinity
                        referenceError = max(referenceError, error)
                        // Keep the existing tolerance in [−1, 1]. At larger
                        // magnitudes the RGBA16Float resolve may lose a wider
                        // representable step, plus affine interpolation error.
                        let extraStep = abs(expected) > 1 ? Double(Float16(expected).ulp - Float16(0.5).ulp) : 0
                        let tolerance = 0.0006 + extraStep
                        referenceOverage = max(referenceOverage, error - tolerance)
                        aboveOne = aboveOne || value > 1
                        if !full.isEmpty {
                            let original = full[pageY * viewport.width + pageX][channel]
                            if pixel[channel].bitPattern != original.bitPattern {
                                differences += 1
                                cropError = max(cropError, abs(value - Double(original)))
                            }
                        }
                    }
                }
            }
            if output == .linearSRGB && region == viewport {
                XCTAssertTrue(extended, label)
                if directRadii[1] != nil { XCTAssertTrue(aboveOne, label) }
            }
            let kind = directRadii.isEmpty ? (twoAxis ? "Dual-axis affine mask" : "Wide affine mask") : "Mixed-axis affine mask"
            print("\(kind) \(label) \(output) \(region) referenceError=\(referenceError) cropError=\(cropError) differences=\(differences)")
            XCTAssertEqual(referenceOverage, 0, label)
            XCTAssertEqual(differences, 0, "\(label) \(output) \(region)")
            if full.isEmpty { full = pixels }
        }
    }

    private func renderWithResidualBudget(_ list: DisplayList, request: RenderRequest, prepared: PreparedScene,
                                          device: any MTLDevice, residual: Surface, label: String,
                                          kind: String) async throws -> RenderedTile {
        let allocation = try AllocationPlan(prepared.work.plan, device: device, growth: prepared.work.hint.value,
                                            external: false, request: request)
        let bytes = allocation.bytes
        let fitting = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20, gpuBytes: bytes, inFlight: 1))
        let tile = try await fitting.render(fitting.compile(list), request: request)
        let admitted = await fitting.usage()
        XCTAssertEqual(admitted.peakGPUBytes, bytes, label)
        XCTAssertEqual(admitted.inFlight, 0, label)

        let capped = try MVGRenderer(device: device, budget: .init(cpuBytes: 8 << 20, gpuBytes: bytes - 1, inFlight: 1))
        let rejected = try await capped.prepare(capped.compile(list), request: request)
        do {
            _ = try await capped.submit(rejected)
            XCTFail("Expected the dual-axis blur to exceed the GPU budget")
        } catch MVGError.capacityExceeded {}
        let denied = await capped.usage()
        XCTAssertEqual(denied.peakGPUBytes, 0, label)
        XCTAssertEqual(denied.inFlight, 0, label)

        let textureBytes = device.heapTextureSizeAndAlign(descriptor: residual.descriptor).size
        let pageMask = Int(getpagesize()) - 1
        let residualBytes = (textureBytes + pageMask) & ~pageMask
        print("\(kind) residual \(label) \(residual.width)x\(residual.height) bytes=\(residualBytes) total=\(bytes)")
        return tile
    }

    func testMaskedOversizedPatternFilterSamplesOutsideReplayRegion() async throws {
        let drawing = try scene("""
        <svg width="64" height="48">
          <defs>
            <pattern id="ink" width="20000" height="8" patternUnits="userSpaceOnUse">
              <rect width="12000" height="4" fill="lime"/>
              <rect x="10000" width="10000" height="4" fill="lime"/>
            </pattern>
            <filter id="blur" filterUnits="userSpaceOnUse" x="4" y="2" width="56" height="44"
                    color-interpolation-filters="sRGB">
              <feGaussianBlur in="SourceGraphic" stdDeviation="0 1.5" result="soft"/>
              <feOffset in="soft" dy="2"/>
            </filter>
            <mask id="m" mask-type="alpha" maskUnits="userSpaceOnUse" x="7" y="9" width="50" height="30">
              <rect x="7" y="9" width="50" height="30" fill="white" opacity=".5"/>
            </mask>
          </defs>
          <g mask="url(#m)"><rect width="64" height="48" fill="url(#ink)" filter="url(#blur)"/></g>
        </svg>
        """)
        try await checkReferencePixels(drawing, label: "oversized-pattern-masked-filter", regions: [
            PixelRegion(x: 13, y: 11, width: 11, height: 2),
            PixelRegion(x: 18, y: 22, width: 12, height: 3),
            PixelRegion(x: 50, y: 36, width: 11, height: 5),
        ]) { x, y in
            guard (7..<57).contains(x), (9..<39).contains(y) else { return [0, 0, 0, 0] }
            let alpha = UInt8((128 * blurredStripe(y - 2, period: 8, sigma: 1.5)).rounded())
            return [0, alpha, 0, alpha]
        }
    }

    func testOversizedPatternBudgetAcrossMaskAndFilterInputs() async throws {
        let drawing = try scene("""
        <svg width="16" height="12">
          <pattern id="p" width="20000" height="2" patternUnits="userSpaceOnUse">
            <rect width="20000" height="2" fill="white"/>
            <rect width="10000" height="1" fill="lime"/>
          </pattern>
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="2" width="16" height="8">
            <feGaussianBlur in="FillPaint" stdDeviation="0 1"/>
          </filter>
          <mask id="m" mask-type="alpha" maskUnits="userSpaceOnUse" x="0" y="2" width="16" height="8">
            <rect y="2" width="16" height="8" fill="url(#p)"/>
          </mask>
          <clipPath id="left"><rect width="4" height="12"/></clipPath>
          <clipPath id="right"><rect x="8" width="4" height="12"/></clipPath>
          <g clip-path="url(#left)"><g clip-path="url(#right)">
            <rect width="16" height="12" fill="url(#p)" filter="url(#f)" mask="url(#m)"/>
          </g></g>
          <rect width="16" height="12" fill="url(#p)" filter="url(#f)" mask="url(#m)"/>
        </svg>
        """)
        let renderer = try MVGRenderer()
        let page = try await renderer.compile(SVGRecorder.record(drawing))
        let plan = try XCTUnwrap(page.storage as? PagePlan)
        let atlas = GlyphAtlasCache(pool: try ResourcePool(.init(cpuBytes: 8 << 20, gpuBytes: 32 << 20, inFlight: 1)))
        for region in [try PixelRegion(x: 0, y: 0, width: 16, height: 12),
                       try PixelRegion(x: 2, y: 5, width: 9, height: 2)] {
            let options = try RenderRequest(pageToPixels: .identity, region: region).options()
            // Both regions need the complete filter inputs. The effect under
            // the disjoint clips must not allocate a surface or consume budget.
            let exact = PatternFallbackBudget(limit: 40)
            let replay = PageReplay(options: options, atlas: atlas, patternFallbackBudget: exact)
            try replay.record(plan)
            XCTAssertEqual(exact.remaining, 0)
            guard replay.textures.count == 1, case .effect(let effect) = replay.textures[0] else {
                return XCTFail("Expected a single visible effect")
            }
            // The eight output rows need three Gaussian taps and two
            // edge-coverage rows on either side of the paint input.
            XCTAssertEqual(effect.height, 8 + 2 * (3 + 2))
            XCTAssertNotNil(effect.mask)
            XCTAssertFalse(effect.filterInputs.isEmpty)
            let short = PageReplay(options: options, atlas: atlas, patternFallbackBudget: .init(limit: 39))
            XCTAssertThrowsError(try short.record(plan)) {
                guard case MVGError.capacityExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testBlurReadsPaintBeyondFilterRegion() async throws {
        let drawing = try scene("""
        <svg width="80" height="40">
          <filter id="fill" filterUnits="userSpaceOnUse" x="4" y="4" width="24" height="20">
            <feGaussianBlur in="FillPaint" stdDeviation="3 2"/>
          </filter>
          <filter id="stroke" filterUnits="userSpaceOnUse" x="36" y="4" width="32" height="32">
            <feGaussianBlur in="StrokePaint" stdDeviation="2" x="40" y="8" width="20" height="16"/>
          </filter>
          <circle cx="16" cy="14" r="4" fill="lime" filter="url(#fill)"/>
          <circle cx="50" cy="16" r="4" fill="none" stroke="blue" filter="url(#stroke)"/>
        </svg>
        """)
        let control = try scene("""
        <svg width="80" height="40">
          <rect x="4" y="4" width="24" height="20" fill="lime"/>
          <rect x="40" y="8" width="20" height="16" fill="blue"/>
        </svg>
        """)
        let expected = try bitmapPixels(control, 80, 40)
        let metal = try await compare(drawing, label: "continuous-filter-paint")
        for (backend, actual) in [("Bitmap", try bitmapPixels(drawing, 80, 40)), ("Metal", metal)] {
            let edge = (4 * 80 + 4) * 4
            XCTAssertEqual(actual[edge..<edge+4], [0, 255, 0, 255], backend)
            XCTAssertTrue(actual == expected, backend)
        }
    }

    func testPaintBlurChainReusesCroppedNamedResults() async throws {
        let source = #"<rect x="0" y="36" width="12" height="9" fill="lime" stroke="blue" stroke-width="2"/>"#
        let drawing = try scene("""
        <svg width="88" height="52">
          <filter id="chain" filterUnits="userSpaceOnUse" x="4" y="4" width="72" height="42">
            <feGaussianBlur in="FillPaint" stdDeviation="3 2" x="4" y="8" width="28" height="16" result="upper"/>
            <feFlood flood-color="red" x="4" y="8" width="8" height="16" result="bar"/>
            <feGaussianBlur in="StrokePaint" stdDeviation="5" x="52" y="4" width="24" height="16" result="right"/>
            <feGaussianBlur in="FillPaint" stdDeviation="1 2" x="38" y="28" width="16" height="12" result="lower"/>
            <feOffset in="upper" dx="8" result="shifted"/>
            <feOffset in="SourceGraphic" dx="12" result="graphic"/>
            <feGaussianBlur in="FillPaint" stdDeviation="80000" width="0" result="empty"/>
            <feMerge>
              <feMergeNode in="upper"/><feMergeNode in="shifted"/><feMergeNode in="right"/>
              <feMergeNode in="lower"/><feMergeNode in="bar"/><feMergeNode in="graphic"/><feMergeNode in="empty"/>
            </feMerge>
          </filter>
          <g filter="url(#chain)" fill="lime" stroke="blue">\(source)</g>
        </svg>
        """)
        let control = try scene("""
        <svg width="88" height="52">
          <clipPath id="source-crop"><rect x="4" y="4" width="72" height="42"/></clipPath>
          <rect x="4" y="8" width="28" height="16" fill="lime"/>
          <rect x="52" y="4" width="24" height="16" fill="blue"/>
          <rect x="38" y="28" width="16" height="12" fill="lime"/>
          <rect x="4" y="8" width="8" height="16" fill="red"/>
          <g transform="translate(12 0)" clip-path="url(#source-crop)">\(source)</g>
        </svg>
        """)
        let expected = try bitmapPixels(control, 88, 52)
        let metal = try await compare(drawing, label: "named-paint-blur", tolerance: 0.5)
        for (backend, actual) in [("Bitmap", try bitmapPixels(drawing, 88, 52)), ("Metal", metal)] {
            func pixel(_ x: Int, _ y: Int) -> ArraySlice<UInt8> {
                let i = 4 * (y * 88 + x)
                return actual[i..<i+4]
            }
            XCTAssertEqual(pixel(12, 8), [0, 255, 0, 255], backend)
            XCTAssertEqual(pixel(32, 10), [0, 0, 0, 0], backend)
            XCTAssertEqual(pixel(15, 40), [0, 0, 0, 0], backend)
            XCTAssertEqual(pixel(52, 4), [0, 0, 255, 255], backend)
            XCTAssertTrue(actual == expected, backend)
        }
    }

    func testPaintBlurChainKeepsPaintCoordinatesAndColorSpace() async throws {
        let pattern = """
        <pattern id="stripes" patternUnits="userSpaceOnUse" width="12" height="12">
          <rect width="12" height="12" fill="blue"/>
          <rect width="6" height="12" fill="lime"/>
        </pattern>
        """
        let stops = #"<stop stop-color="white"/><stop offset="1" stop-color="seagreen"/>"#
        let drawing = try scene("""
        <svg width="112" height="64">
          \(pattern)
          <linearGradient id="ramp">\(stops)</linearGradient>
          <filter id="chain" filterUnits="userSpaceOnUse" x="8" y="8" width="96" height="48" primitiveUnits="objectBoundingBox">
            <feGaussianBlur in="StrokePaint" stdDeviation=".05 .0625" x=".5" y="0" width=".5" height="1"
                            color-interpolation-filters="sRGB" result="stripes"/>
            <feGaussianBlur in="FillPaint" stdDeviation=".125 .0625" x="0" y="0" width=".5" height="1" result="ramp"/>
            <feMerge><feMergeNode in="ramp"/><feMergeNode in="stripes"/></feMerge>
          </filter>
          <rect x="16" y="16" width="80" height="32" fill="url(#ramp)" stroke="url(#stripes)" filter="url(#chain)"/>
        </svg>
        """)
        // Draw the paints in user space over an oversized rectangle. Blur the
        // two ordinary images independently and then clip their visible halves.
        let control = try scene("""
        <svg width="112" height="64">
          \(pattern)
          <linearGradient id="ramp" gradientUnits="userSpaceOnUse" x1="16" y1="16" x2="96" y2="16">\(stops)</linearGradient>
          <clipPath id="left"><rect x="16" y="16" width="40" height="32"/></clipPath>
          <clipPath id="right"><rect x="56" y="16" width="40" height="32"/></clipPath>
          <filter id="ramp-blur" filterUnits="userSpaceOnUse" x="-24" y="0" width="160" height="64">
            <feGaussianBlur stdDeviation="10 2"/>
          </filter>
          <filter id="stripe-blur" filterUnits="userSpaceOnUse" x="-24" y="0" width="160" height="64">
            <feGaussianBlur stdDeviation="4 2" color-interpolation-filters="sRGB"/>
          </filter>
          <g clip-path="url(#left)"><rect x="-24" width="160" height="64" fill="url(#ramp)" filter="url(#ramp-blur)"/></g>
          <g clip-path="url(#right)"><rect x="-24" width="160" height="64" fill="url(#stripes)" filter="url(#stripe-blur)"/></g>
        </svg>
        """)
        let metal = try await compare(drawing, label: "paint-blur-coordinates", tolerance: 1)
        let expectedMetal = try await compare(control, label: "paint-blur-coordinate-control", tolerance: 1)
        for (backend, actual, expected) in [("Bitmap", try bitmapPixels(drawing, 112, 64), try bitmapPixels(control, 112, 64)),
                                            ("Metal", metal, expectedMetal)] {
            let errors = zip(actual, expected).map { abs(Int($0) - Int($1)) }
            XCTAssertLessThanOrEqual(errors.max() ?? 0, 1, backend)
        }
    }

    func testInlineTextFiltersCompositeDescendants() async throws {
        let filter = #"filter="url(#shift)""#
        let pathText = #"<tspan fill="red">A</tspan><tspan fill="blue">B</tspan>"#
        let definitions = """
        <svg width="192" height="112" font-size="20">
          <defs>
            <path id="guide" d="M8 80H120"/>
            <filter id="shift" x="0" y="0" width="192" height="112" filterUnits="userSpaceOnUse">
              <feOffset dx="24" dy="8"/>
            </filter>
          </defs>
        """
        let drawing = try scene(definitions + """
          <text x="8" y="30"><tspan \(filter)><tspan>A</tspan><tspan x="68">B</tspan></tspan><tspan x="140">C</tspan></text>
          <text><textPath href="#guide" \(filter)>\(pathText)</textPath></text>
        </svg>
        """)
        let control = try scene(definitions + """
          <g \(filter)><text x="8" y="30"><tspan>A</tspan><tspan x="68">B</tspan></text></g>
          <text x="140" y="30">C</text>
          <g \(filter)><text><textPath href="#guide">\(pathText)</textPath></text></g>
        </svg>
        """)
        let metal = try await compare(drawing, label: "inline-text-filters")
        let expectedMetal = try await compare(control, label: "grouped-text-filters")
        XCTAssertTrue(metal == expectedMetal, "Metal")
        XCTAssertTrue(try bitmapPixels(drawing, 192, 112) == bitmapPixels(control, 192, 112), "Bitmap")
    }

    func testBackgroundInputUsesValidContainerScopes() async throws {
        let drawing = try scene("""
        <svg width="96" height="48">
          <filter id="image" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="48">
            <feOffset in="BackgroundImage" dx="40"/>
          </filter>
          <filter id="alpha" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="48">
            <feOffset in="BackgroundAlpha" dx="40"/>
          </filter>
          <g style="enable-background: NeW 8 4 8 12">
            <rect x="4" y="4" width="16" height="12" fill="lime"/>
            <g filter="url(#image)"/>
          </g>
          <g enable-background="new">
            <rect x="8" y="28" width="8" height="12" fill="blue" fill-opacity=".5"/>
            <rect x="76" y="28" width="8" height="12" fill="red" enable-background="new" filter="url(#alpha)"/>
            <g enable-background="new" filter="url(#image)"/>
          </g>
        </svg>
        """)
        let control = try scene("""
        <svg width="96" height="48">
          <rect x="4" y="4" width="16" height="12" fill="lime"/>
          <rect x="48" y="4" width="8" height="12" fill="lime"/>
          <rect x="8" y="28" width="8" height="12" fill="blue" fill-opacity=".5"/>
          <rect x="48" y="28" width="8" height="12" fill="black" fill-opacity=".5"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "background-container-scopes", tolerance: 1)
        let expected = try bitmapPixels(control, 96, 48)
        for (backend, actual) in [("bitmapExport", try bitmapPixels(drawing, 96, 48)), ("Metal", metal)] {
            func pixel(_ x: Int, _ y: Int) -> ArraySlice<UInt8> {
                let offset = (y * 96 + x) * 4
                return actual[offset..<offset + 4]
            }
            XCTAssertEqual(pixel(50, 10), [0, 255, 0, 255], backend)
            XCTAssertEqual(pixel(50, 34), [0, 0, 0, 128], backend)
            XCTAssertTrue(actual == expected, backend)
        }
    }

    func testBackdropInsideMaskIsCapturedBeforeMasking() async throws {
        let mask = """
          <mask id="m" maskUnits="userSpaceOnUse" x="0" y="0" width="80" height="36" mask-type="alpha">
            <rect width="80" height="36" fill="white" fill-opacity=".5"/>
          </mask>
        """
        let green = #"<rect x="4" y="4" width="16" height="16" fill="lime"/>"#
        let blue = #"<rect x="12" y="12" width="16" height="16" fill="blue"/>"#
        let filtered = try scene("""
        <svg width="80" height="36">\(mask)
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="80" height="36">
            <feOffset in="BackgroundImage" dx="40"/>
          </filter>
          <g enable-background="new">\(green)
            <g mask="url(#m)">\(blue)<g filter="url(#f)"/></g>
          </g>
        </svg>
        """)
        let explicit = try scene("""
        <svg width="80" height="36">\(mask)\(green)
          <g mask="url(#m)">\(blue)
            <g transform="translate(40)">\(green)\(blue)</g>
          </g>
        </svg>
        """)
        let metal = try await compare(filtered, label: "masked-background-input")
        let expectedMetal = try await compare(explicit, label: "masked-background-explicit")
        for (actual, expected) in [(metal, expectedMetal), (try bitmapPixels(filtered, 80, 36), try bitmapPixels(explicit, 80, 36))] {
            XCTAssertTrue(actual == expected)
            func pixel(_ x: Int, _ y: Int) -> ArraySlice<UInt8> {
                let i = (80 * y + x) * 4
                return actual[i..<i + 4]
            }
            XCTAssertEqual(pixel(8, 8), [0, 255, 0, 255])
            XCTAssertEqual(pixel(48, 8), [0, 128, 0, 128])
            XCTAssertEqual(pixel(56, 16), [0, 0, 128, 128])
            XCTAssertEqual(pixel(72, 16), [0, 0, 0, 0])
        }
    }

    func testSingularPatternTransformUsesFallbackAndKeepsStroke() async throws {
        let patterned = try scene("""
        <svg width="72" height="24">
          <pattern id="singular" patternUnits="userSpaceOnUse" width="8" height="8"
                   patternTransform="matrix(1 2 2 4 4 6)">
            <rect width="4" height="8" fill="blue"/>
          </pattern>
          <pattern id="inherited" href="#singular"/>
          <pattern id="reflected" href="#singular" patternTransform="scale(-1 1)"/>
          <rect x="4" y="4" width="16" height="16" fill="url(#singular)" stroke="red" stroke-width="2"/>
          <rect x="28" y="4" width="16" height="16" fill="url(#inherited) lime" fill-opacity=".5"/>
          <rect x="48" y="4" width="16" height="16" fill="url(#reflected) lime"/>
        </svg>
        """)
        let explicit = try scene("""
        <svg width="72" height="24">
          <rect x="4" y="4" width="16" height="16" fill="none" stroke="red" stroke-width="2"/>
          <rect x="28" y="4" width="16" height="16" fill="lime" fill-opacity=".5"/>
          <rect x="52" y="4" width="4" height="16" fill="blue"/>
          <rect x="60" y="4" width="4" height="16" fill="blue"/>
        </svg>
        """)
        let metal = try await compare(patterned, label: "singular-pattern-fallback")
        let expectedMetal = try await compare(explicit, label: "singular-pattern-explicit")
        XCTAssertTrue(metal == expectedMetal)
        XCTAssertTrue(try bitmapPixels(patterned, 72, 24) == bitmapPixels(explicit, 72, 24))
    }

    func testPatternCellClipsSpillBeforeRepeatingAtNonzeroOrigin() async throws {
        // Paint only the intersection with each 8 × 8 cell, then with the target.
        // The red and blue shapes spill in opposite horizontal directions.
        let explicit = try scene("""
        <svg width="32" height="28">
          <path fill="red" d="M6 6h2v4h-2z M12 6h4v4h-4z M20 6h4v4h-4z
            M6 14h2v4h-2z M12 14h4v4h-4z M20 14h4v4h-4z
            M6 22h2v2h-2z M12 22h4v2h-4z M20 22h4v2h-4z"/>
          <path fill="blue" d="M10 4h2v2h-2z M18 4h2v2h-2z
            M10 12h2v2h-2z M18 12h2v2h-2z M10 20h2v2h-2z M18 20h2v2h-2z"/>
        </svg>
        """)
        let expectedSystem = try bitmapPixels(explicit, 32, 28)
        let expectedMetal = try await compare(explicit, label: "pattern-spill-explicit")
        for overflow in ["", #"overflow="hidden""#, #"overflow="visible""#] {
            let patterned = try scene("""
            <svg width="32" height="28">
              <pattern id="p" x="4" y="4" width="8" height="8" patternUnits="userSpaceOnUse" \(overflow)>
                <rect x="-3" y="2" width="7" height="4" fill="red"/>
                <rect x="6" width="5" height="2" fill="blue"/>
              </pattern>
              <rect x="6" y="4" width="20" height="20" fill="url(#p)"/>
            </svg>
            """)
            let metal = try await compare(patterned, label: "pattern-spill-\(overflow)")
            XCTAssertTrue(metal == expectedMetal, overflow)
            XCTAssertTrue(try bitmapPixels(patterned, 32, 28) == expectedSystem, overflow)
        }
    }

    func testUsePaintBoundsFromTransformedGeometry() async throws {
        let painted = try scene("""
        <svg width="160" height="92">
          <defs>
            <pattern id="tile" width=".25" height=".5" patternContentUnits="objectBoundingBox">
              <rect width=".125" height=".25" fill="green"/>
              <rect x=".125" y=".25" width=".125" height=".25" fill="blue"/>
            </pattern>
            <linearGradient id="ramp">
              <stop offset=".65" stop-color="red"/><stop offset=".65" stop-color="lime"/>
            </linearGradient>
            <rect id="right" x="80" y="20" width="60" height="40" fill="context-fill" stroke="none"/>
            <g id="host" transform="rotate(-45)">
              <g transform="rotate(45)">
                <rect x="20" y="20" width="60" height="40" fill="context-fill" stroke="none"/>
                <use href="#right" fill="context-stroke"/>
              </g>
            </g>
          </defs>
          <use href="#host" x="8" y="12" fill="url(#tile)" stroke="url(#ramp)"/>
        </svg>
        """)
        // The rotations cancel. Before the use translation, the union is
        // [20, 140] × [20, 60]. The tile is 30 × 20 and the ramp splits at x=98.
        let explicit = try scene("""
        <svg width="160" height="92">
          <path fill="green" d="M28 32h15v10h-15z M58 32h15v10h-15z
            M28 52h15v10h-15z M58 52h15v10h-15z"/>
          <path fill="blue" d="M43 42h15v10h-15z M73 42h15v10h-15z
            M43 62h15v10h-15z M73 62h15v10h-15z"/>
          <rect x="88" y="32" width="18" height="40" fill="red"/>
          <rect x="106" y="32" width="42" height="40" fill="lime"/>
        </svg>
        """)
        let metal = try await compare(painted, label: "transformed-use-paints", tolerance: 0.15)
        let expectedMetal = try await compare(explicit, label: "explicit-use-paints", tolerance: 0.05)
        for (actual, expected) in [(metal, expectedMetal), (try bitmapPixels(painted, 160, 92), try bitmapPixels(explicit, 160, 92))] {
            let error = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(Double(error) / Double(actual.count), 0.08)
            for (x, y) in [(35, 35), (51, 46), (62, 35), (95, 50), (108, 50), (130, 50)] {
                let offset = (160 * y + x) * 4
                XCTAssertEqual(actual[offset..<offset + 4], expected[offset..<offset + 4])
            }
        }
    }

    func testMarkerPlacementAgainstExplicitGeometry() async throws {
        let actual = try scene("""
        <svg width="160" height="112">
          <marker id="start" orient="auto-start-reverse" overflow="visible">
            <rect x="1" y="-2" width="6" height="4" fill="blue"/>
          </marker>
          <marker id="mid" orient="auto-start-reverse" overflow="visible">
            <rect x="1" y="-2" width="6" height="4" fill="green"/>
          </marker>
          <marker id="end" orient="auto-start-reverse" overflow="visible">
            <rect x="1" y="-2" width="6" height="4" fill="red"/>
          </marker>
          <path d="M30 35H60 M80 35V65" fill="none"
             marker-start="url(#start)" marker-mid="url(#mid)" marker-end="url(#end)"/>
          <marker id="stretch" viewBox="3 6 14 20" refX="center" refY="center"
            markerUnits="userSpaceOnUse" markerWidth="28" markerHeight="20" preserveAspectRatio="none">
            <rect x="3" y="6" width="14" height="20" fill="red"/>
            <rect x="7" y="10" width="2" height="2" fill="lime"/>
          </marker>
          <path d="M40 85H73" fill="none" marker-start="url(#stretch)"/>
          <marker id="slice" viewBox="0 0 20 10" refX="right" refY="bottom" orient="90"
            markerWidth="20" markerHeight="20" preserveAspectRatio="xMaxYMin slice">
            <rect width="20" height="10" fill="blue"/>
            <rect x="8" y="3" width="3" height="3" fill="lime"/>
          </marker>
          <path d="M120 100H140" fill="none" marker-start="url(#slice)"/>
        </svg>
        """)
        let explicit = try scene("""
        <svg width="160" height="112">
          <rect x="23" y="33" width="6" height="4" fill="blue"/>
          <rect x="61" y="33" width="6" height="4" fill="green"/>
          <rect x="78" y="36" width="4" height="6" fill="green"/>
          <rect x="78" y="66" width="4" height="6" fill="red"/>
          <rect x="32" y="81" width="28" height="20" fill="red"/>
          <rect x="40" y="85" width="4" height="2" fill="lime"/>
          <rect x="120" y="80" width="20" height="20" fill="blue"/>
          <rect x="128" y="80" width="6" height="2" fill="lime"/>
        </svg>
        """)
        let actualMetal = try await compare(actual, label: "marker-vertices-and-viewboxes", tolerance: 0.05)
        let expectedMetal = try await compare(explicit, label: "marker-placement-polygons", tolerance: 0.05)
        for (rendered, expected) in [(actualMetal, expectedMetal), (try bitmapPixels(actual, 160, 112), try bitmapPixels(explicit, 160, 112))] {
            let sum = zip(rendered, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(Double(sum) / Double(rendered.count), 0.01)
            func pixel(_ x: Int, _ y: Int) -> ArraySlice<UInt8> {
                let offset = (160 * y + x) * 4
                return rendered[offset..<offset + 4]
            }
            XCTAssertEqual(Array(pixel(63, 34)), [0, 128, 0, 255])
            XCTAssertEqual(Array(pixel(80, 39)), [0, 128, 0, 255])
            XCTAssertEqual(Array(pixel(40, 85)), [0, 255, 0, 255])
            XCTAssertEqual(Array(pixel(130, 80)), [0, 255, 0, 255])
            XCTAssertEqual(pixel(130, 79).last, 0)
        }
    }

    func testSquarePointCapsAndStrokePaintFallback() async throws {
        let drawing = try scene("""
        <svg width="128" height="96">
          <linearGradient id="unusable"><stop stop-color="red"/></linearGradient>
          <linearGradient id="empty"/>
          <path d="M16 24 H64 M32 24 L32 24 M96 24 L96 24 M112 24" fill="none"
            stroke="green" stroke-width="16" stroke-linecap="square" stroke-opacity=".5"/>
          <path d="M16 56 H72" stroke="url(#unusable) currentColor" color="blue"
            stroke-width="8" stroke-opacity=".5"/>
          <path d="M16 80 H72" stroke="url(#empty) red" stroke-width="8"/>
        </svg>
        """)
        let explicit = try scene("""
        <svg width="128" height="96">
          <path d="M8 16H72V32H8Z M88 16H104V32H88Z" fill="green" fill-opacity=".5"/>
          <path d="M16 52H72V60H16Z" fill="blue" fill-opacity=".5"/>
        </svg>
        """)
        let actualMetal = try await compare(drawing, label: "square-points-and-fallback", tolerance: 0.05)
        let expectedMetal = try await compare(explicit, label: "square-points-and-fallback-shapes", tolerance: 0.05)
        for (actual, expected) in [(actualMetal, expectedMetal), (try bitmapPixels(drawing, 128, 96), try bitmapPixels(explicit, 128, 96))] {
            let delta = zip(actual, expected).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            XCTAssertLessThan(Double(delta) / Double(actual.count), 0.01)
            func alpha(_ x: Int, _ y: Int) -> Int { Int(actual[4 * (128 * y + x) + 3]) }
            XCTAssertEqual(alpha(32, 24), 128, accuracy: 1, "The overlapping point and segment paint once")
            XCTAssertEqual(alpha(89, 17), 128, accuracy: 1, "The square keeps its corner")
            XCTAssertEqual(alpha(96, 14), 0, "The old diamond extended above the square")
            XCTAssertEqual(alpha(112, 24), 0, "A move-only subpath has no cap")
            XCTAssertEqual(alpha(24, 56), 128, accuracy: 1, "Paint fallback retains stroke opacity")
            XCTAssertEqual(alpha(24, 80), 0, "A valid empty gradient remains transparent")
        }
    }

    func testMiterClipAgainstExplicitPolygons() async throws {
        let clipped = "M28 56 H70.142135623731 L72 57.857864376269 V100 H56 V72 H28 Z"
        let cases = [
            ("clipped", "M28 64 H64 V100", 1.25, "", clipped),
            ("mirrored-turn", "M64 100 V64 H28", 1.25, "", clipped),
            ("unclipped", "M28 64 H64 V100", 2, "", "M28 56 H72 V100 H56 V72 H28 Z"),
            ("short-limit", "M28 64 H64 V100", 0.5, "",
             "M28 56 H64 V58.343145750508 L69.656854249492 64 H72 V100 H56 V72 H28 Z"),
            ("zero-limit-square-cap", "M28 64 H64 V100", 0, #"stroke-linecap="square""#,
             "M20 56 H64 V64 H72 V108 H56 V72 H20 Z"),
            ("reversing-tangent", "M28 64 H64 H28", 1.25, "", "M28 56 H74 V72 H28 Z"),
            ("closed", "M32 32 H96 V96 H32 Z", 1.25, "",
             "M24 25.857864376269 L25.857864376269 24 H102.142135623731 L104 25.857864376269"
                + " V102.142135623731 L102.142135623731 104 H25.857864376269 L24 102.142135623731 Z M40 40 H88 V88 H40 Z"),
            ("dash-crosses-join", "M28 64 H64 V100", 1.25, #"stroke-dasharray="48 40""#,
             "M28 56 H70.142135623731 L72 57.857864376269 V76 H56 V72 H28 Z"),
            ("dash-gap-at-join", "M28 64 H64 V100", 1.25, #"stroke-dasharray="28 16""#,
             "M28 56 H56 V72 H28 Z M56 72 H72 V100 H56 Z"),
            ("non-scaling", "M14 64 H32 V100", 1.25,
             #"transform="scale(2 1)" vector-effect="non-scaling-stroke""#, clipped),
        ]
        for (label, path, limit, attributes, polygon) in cases {
            func svg(_ body: String) throws -> SVGScene {
                try scene("""
                <svg width="256" height="256" viewBox="0 0 128 128">
                  <g opacity=".5">\(body)</g>
                </svg>
                """)
            }
            // The non-scaling pen is measured in the 256-pixel viewport.
            let width = label == "non-scaling" ? 32 : 16
            let actual = try svg("""
            <path d="\(path)" fill="none" stroke="green" stroke-width="\(width)"
                  stroke-linejoin="miter-clip" stroke-miterlimit="\(limit)" \(attributes)/>
            """)
            let reference = try svg("<path fill='green' fill-rule='evenodd' d='\(polygon)'/>")
            let metal = try await compare(actual, label: label, tolerance: 0.15)
            let expectedMetal = try await compare(reference, label: label + "-polygon", tolerance: 0.15)
            for (rendered, expected) in [(metal, expectedMetal), (try bitmapPixels(actual, 256, 256), try bitmapPixels(reference, 256, 256))] {
                let differences = zip(rendered, expected).map { abs(Int($0.0) - Int($0.1)) }
                XCTAssertLessThan(Double(differences.reduce(0, +)) / Double(rendered.count), 0.02, label)
                if label == "clipped" || label == "unclipped" || label == "short-limit" {
                    func alpha(_ x: Int, _ y: Int) -> Int { Int(rendered[(256 * y + x) * 4 + 3]) }
                    XCTAssertEqual(alpha(137, 117), label == "short-limit" ? 0 : 128, accuracy: 1, label)
                    XCTAssertEqual(alpha(142, 112), label == "unclipped" ? 128 : 0, accuracy: 1, label)
                }
            }
        }
    }

    func testNativeP3PrimariesAndNeutralAxis() throws {
        let conversion = try InputConversion(from: .displayP3, to: .linearSRGB)
        // P3 and sRGB have the same blue chromaticity and D65 white.
        for (input, expected) in [(SIMD4<Float>(0, 0, 1, 0.5), SIMD4<Float>(0, 0, 1.0982736, 0.5)),
                                  (.init(1, 1, 1, 1), .init(1, 1, 1, 1)),
                                  (.init(1, 0, 0, 1), .init(1.2249402, -0.042057, -0.0196376, 1))] {
            let actual = try conversion.apply(input)
            for i in 0..<4 { XCTAssertEqual(actual[i], expected[i], accuracy: 0.000001) }
        }
    }

    func testOpacityOnAlignedStrokeAndFill() async throws {
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <rect x="30" y="30" width="140" height="140" fill="green" opacity=".5"
                fill-opacity=".5" stroke="black" stroke-width="20"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "opacity-aligned-stroke")
        for bytes in [try bitmapPixels(drawing, 500, 500), metal] {
            var expected = [UInt8](repeating: 0, count: bytes.count)
            for y in 50..<450 {
                for x in 50..<450 {
                    let fill = (100..<400).contains(x) && (100..<400).contains(y)
                    let i = 4 * (500 * y + x)
                    expected[i + 1] = fill ? 32 : 0
                    expected[i + 3] = fill ? 64 : 128
                }
            }
            XCTAssertEqual(zip(bytes, expected).filter { $0 != $1 }.count, 0)
        }
    }

    func testCodirectedIconAndClipEdges() async throws {
        // resources/image.svg at 4× with a 50 px inset. Above the V tip
        // both outside boundaries are lines, so midpoint integration is exact
        // for these three pixels where no boundary crosses a pixel corner.
        let icon = try scene("""
        <svg width="500" height="500">
          <rect width="500" height="500" fill="white"/>
          <path d="M230.328 262.02L249.68 355.368L269.02 262.02"
                stroke="black" stroke-width="2.014" fill="none"/>
        </svg>
        """)
        let pixels = try await compare(icon, label: "icon-v-overlap")
        for (x, y) in [(248, 353), (248, 354), (250, 354)] {
            let slope = (x == 248 ? 4.838 : -4.835) / 23.337
            let center = 249.68 + (Double(y) + 0.5 - 355.368) * slope
            let halfWidth = 1.007 * hypot(1, slope)
            let white = x == 248 ? center - halfWidth - 248 : 251 - center - halfWidth
            let gray = Int((white * 255).rounded())
            let i = 4 * (500 * y + x)
            XCTAssertEqual(pixels[i..<(i + 4)].map(Int.init), [gray, gray, gray, 255])
        }

        // The two upward edges on the left of the star first enter
        // the filled region at the smaller x. The right side is its mirror.
        let clipped = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <clipPath id="star"><path d="M100 15l50 160 -130 -100 160 0 -130 100Z"/></clipPath>
          <rect width="200" height="200" fill="green" clip-path="url(#star)"/>
        </svg>
        """)
        let star = try await compare(clipped, label: "star-clip-intersection")
        var area = 0.0
        for i in 0..<512 {
            let y = 282 + (Double(i) + 0.5) / 512
            let boundary = min(250 - (y - 37.5) / 3.2, 50 + 1.3 * (y - 187.5))
            area += max(0, min(1, 174 - boundary)) / 512
        }
        for x in [173, 326] {
            let i = 4 * (500 * 282 + x)
            XCTAssertEqual(star[i..<(i + 4)].map(Int.init),
                           [0, Int((128 * area).rounded()), 0, Int((255 * area).rounded())])
        }
    }

    func testPolygonMarkerCrossingCoverage() async throws {
        // marker-on-polygon.svg, in a 500 × 500 viewport. The two strokes
        // through the center have equations 3x+y=0 and x-y=0 relative to
        // (250,250). Integrate the union of their horizontal intervals.
        func area(_ column: Int, _ row: Int) -> Double {
            let x = Double(column - 250)
            let a = 1.25 * sqrt(10.0) / 3
            let b = 1.25 * sqrt(2.0)
            func width(_ lo: Double, _ hi: Double) -> Double {
                max(0, min(x + 1, hi) - max(x, lo))
            }
            var sum = 0.0
            for i in 0..<512 {
                let y = Double(row - 250) + (Double(i) + 0.5) / 512
                let left = -y / 3 - a, right = -y / 3 + a
                sum += width(left, right) + width(y - b, y + b)
                sum -= width(max(left, y - b), min(right, y + b))
            }
            return sum / 512
        }
        for reverse in [false, true] {
            let points = reverse ? "160 160 120 40 80 160 40 40" : "40 40 80 160 120 40 160 160"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <marker id="m" refX="10" refY="10" markerWidth="20" markerHeight="20">
                <path d="M10 0 16 20H4Z" fill="blue" opacity=".75"/>
              </marker>
              <polygon points="\(points)" stroke="green" fill="none"
                       marker-start="url(#m)" marker-mid="url(#m)" marker-end="url(#m)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "polygon-crossing-\(reverse)")
            for y in 245..<255 {
                for x in 245..<255 {
                    let fraction = area(x, y)
                    let index = (y * 500 + x) * 4
                    let expected = [0, Int((128 * fraction).rounded()), 0, Int((255 * fraction).rounded())]
                    for c in 0..<4 {
                        XCTAssertLessThanOrEqual(abs(Int(pixels[index + c]) - expected[c]), 1,
                                                 "reverse=\(reverse) (\(x),\(y)) channel \(c)")
                    }
                }
            }
        }
    }

    func testCubicCornerIntersectionsAndTerminalKnots() async throws {
        // Device coordinates. In these windows the offset is monotone in y.
        // Solve for x directly on the cubic, independent of Euler subdivision.
        typealias Point = SIMD2<Double>
        func offsetX(_ p: [Point], _ radius: Double, _ y: Double) -> Double {
            var lo = 0.0, hi = 0.25, x = 0.0
            for _ in 0..<36 {
                let t = (lo + hi) / 2, u = 1 - t
                let a = u * p[0] + t * p[1]
                let b = u * p[1] + t * p[2]
                let c = u * p[2] + t * p[3]
                let d = u * a + t * b, e = u * b + t * c
                let tangent = e - d
                let normal = Point(-tangent.y, tangent.x) / hypot(tangent.x, tangent.y)
                let edge = (u * d + t * e) + radius * normal
                x = edge.x
                if (edge.y < y) == (p[3].y > p[0].y) { lo = t } else { hi = t }
            }
            return x
        }
        func integral(_ row: Int, _ width: (Double) -> Double) -> Double {
            var area = 0.0
            for i in 0..<512 {
                area += max(0, min(1, width(Double(row) + (Double(i) + 0.5) / 512)))
            }
            return area / 512
        }
        func check(_ pixels: [UInt8], _ x: Int, _ y: Int, _ rgba: [Double]) {
            for channel in 0..<4 {
                let actual = Int(pixels[(500 * y + x) * 4 + channel])
                XCTAssertLessThanOrEqual(abs(actual - Int(rgba[channel].rounded())), 1,
                                         "(\(x),\(y)) channel \(channel), got \(actual), expected \(rgba)")
            }
        }

        // orient=auto-on-M-L-C and M-C-C-3. Integrate the uncovered gap
        // between the offsets, so that overlapping stroke area counts once.
        let lineCurve = [Point(250, 150), Point(250, 275), Point(300, 350), Point(425, 350)]
        let slope = 70.0 / 80
        let lc = 1 - integral(153) { y in
            let line = 250 - slope * (y - 150) + 1.25 * hypot(1, slope)
            return min(249, offsetX(lineCurve, 1.25, y)) - max(248, line)
        }
        let left = [Point(250, 100), Point(237.5, 262.5), Point(237.5, 350), Point(100, 387.5)]
        let right = [Point(250, 100), Point(262.5, 262.5), Point(262.5, 350), Point(400, 400)]
        for marked in [false, true] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <marker id="m" refX="10" refY="10" markerWidth="20" markerHeight="20" orient="auto">
                <path d="M20 10L0 16V4Z" fill="blue" opacity=".5"/>
              </marker>
              <g stroke="green" fill="none" marker-mid="\(marked ? "url(#m)" : "none")">
                <path d="M30 140L100 60C100 110 120 140 170 140"/>
                <path d="M40 155C95 140 95 105 100 40C105 105 105 140 160 160"/>
              </g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "cubic-marker-\(marked)")
            // The blue marker covers all of (248,153) and none of row 116.
            let blue = marked ? 0.5 : 0.0
            check(pixels, 248, 153, [0, 128 * lc * (1 - blue), 255 * blue, 255 * (blue + lc * (1 - blue))])
            for x in [249, 250] {
                let area = 1 - integral(116) { y in
                    min(Double(x + 1), offsetX(right, 1.25, y)) - max(Double(x), offsetX(left, -1.25, y))
                }
                check(pixels, x, 116, [0, 128 * area, 0, 255 * area])
            }
        }

        // The changed outlier in all three embedded variants is the S
        // terminal at (201,306). This row lies above the horizontal stroke.
        let terminal = [Point(202.952, 308.696), Point(202.952, 282.908),
                        Point(182.068, 262.008), Point(156.284, 262.008)]
        let white = integral(306) { y in offsetX(terminal, -1.007, y) - 201 }
        let icon = try scene("""
        <svg width="500" height="500">
          <rect width="500" height="500" fill="white"/>
          <path d="M156.284 262.008C182.068 262.008 202.952 282.908 202.952 308.696H175.624"
                fill="none" stroke="black" stroke-width="2.014"/>
        </svg>
        """)
        let gray = white * 255
        let iconPixels = try await compare(icon, label: "icon-s-terminal")
        check(iconPixels, 201, 306, [gray, gray, gray, 255])

        // Upper right of G in resources/image.svg. Reverse the cubic to
        // exercise the same corner at both ends of the subdivision sequence.
        let g = [Point(389.744, 308.704), Point(389.744, 282.904), Point(368.848, 262), Point(343.012, 262)]
        for path in ["M343.012 262C368.848 262 389.744 282.904 389.744 308.704H362.348",
                     "M362.348 308.704H389.744C389.744 282.904 368.848 262 343.012 262"] {
            let drawing = try scene("""
            <svg width="500" height="500">
              <path d="\(path)" fill="none" stroke="green" stroke-width="2.014"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "icon-terminal-\(path.prefix(4))")
            for row in [306, 307] {
                let area = 1 - integral(row) { y in
                    y < 308.704 - 1.007 ? offsetX(g, -1.007, y) - 388 : 0
                }
                check(pixels, 388, row, [0, 128 * area, 0, 255 * area])
            }
        }
    }

    func testInnerStrokeCornersAndStarCoverage() async throws {
        // The five image.svg / image.svgz variants map the 100-unit icon
        // to [50,450]². Isolate the inner corners of the S and V in device
        // coordinates, independently of image decoding and the fixed PNG.
        let radius = 0.5035 * 4 / 2
        let corners = """
          <path d="M203 308.696 H175.624 C175.624 298 166.952 289.348 156.284 289.348"/>
          <path d="M296.352 262.02 L263.376 421.416 H235.976"/>
        """
        // Above the S terminal, integrate the exposed width to the right
        // of its cubic offset. The horizontal stroke covers the lower strip.
        func boundary(_ t: Double) -> (Double, Double) {
            let u = 1 - t
            let x = 175.624 - 3 * u * t * t * 8.672 - 19.34 * t * t * t
            let y = 308.696 - 3 * t * u * u * 10.696 - 19.348 * t * t * (3 - 2 * t)
            let dx = -2 * u * t * 8.672 - t * t * 10.668
            let dy = -u * u * 10.696 - 2 * u * t * 8.652
            let scale = radius / hypot(dx, dy)
            return (x - dy * scale, y + dx * scale)
        }
        let height = 308.696 - radius - 307
        var sArea = 0.0
        for row in 0..<128 {
            let y = 307 + (Double(row) + 0.5) * height / 128
            var lo = 0.0, hi = 0.125
            for _ in 0..<36 {
                let mid = (lo + hi) / 2
                if boundary(mid).1 > y { lo = mid } else { hi = mid }
            }
            sArea += (177 - boundary(lo).0) * height / 128
        }
        // The V has a straight offset. Its mean x is exactly the x at mid-height.
        let slope = 8.244 / 39.849
        let h = 421.416 - radius - 420
        let vArea = h * (1.376 + slope * (radius + h / 2) - radius * hypot(1, slope))
        for white in [false, true] {
            let drawing = try scene("""
            <svg width="500" height="500">
              \(white ? "<rect width='500' height='500' fill='white'/>" : "")
              <g stroke="black" stroke-width="2.014" fill="none">\(corners)</g>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "icon-inner-corners-\(white)")
            for (x, y, area) in [(176, 307, sArea), (262, 420, vArea)] {
                let index = (y * 500 + x) * 4
                let gray = Int((area * 255).rounded())
                let expected = white ? [gray, gray, gray, 255] : [0, 0, 0, 255 - gray]
                for c in 0..<4 {
                    XCTAssertLessThanOrEqual(abs(Int(pixels[index + c]) - expected[c]), 1,
                                             "white=\(white), x=\(x), channel=\(c)")
                }
            }
        }

        // Shared by the clipPath and marker cases. The transparent trapezoid
        // in each crossing pixel has height 1/2 and widths 9/32 and 1/8.
        let star = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <path fill="green" d="M100 15 l50 160 -130 -100 160 0 -130 100z"/>
        </svg>
        """)
        let pixels = try await compare(star, label: "star-winding")
        let area = 1 - (9.0 / 32 + 0.125) / 4
        for x in [203, 296] {
            let i = (187 * 500 + x) * 4
            XCTAssertEqual(pixels[i..<(i + 4)].map(Int.init),
                           [0, Int((128 * area).rounded()), 0, Int((255 * area).rounded())])
        }
    }

    func testFoldedStrokeCoverage() async throws {
        // control-points-clamping-1.svg, measured in the 500 × 500 reference grid.
        let bends: [(Double, Double, Double)] = [
            (175, 175, 20), (140, 140, 10), (120, 115, 5),
            (100, 95, 2.5), (85, 80, 1), (70, 65, 0.5)
        ]
        let paths = bends.map { x, y, width in
            "<path d='M\(x) 15 C\(x) 30 \(x + 0.1) \(y) \(x) \(y) H15' stroke-width='\(width)'/>"
        }.joined()
        // Above the return's horizontal edge, intersect the incoming cubic's
        // inner normal offset with a scanline. Below it, the return already
        // covers the whole pixel, regardless of the overlapping winding.
        func coverage(_ x: Double, _ y: Double, _ r: Double) -> Double {
            func inner(_ t: Double) -> (Double, Double) {
                let u = 1 - t
                let px = x + 0.75 * u * t * t
                let py = 37.5 * u * u * u + 225 * t * u * u + y * t * t * (3 - 2 * t)
                let dx = 0.25 * t * (2 - 3 * t)
                let dy = 37.5 * u * u + 2 * (y - 75) * u * t
                let k = r / hypot(dx, dy)
                return (px - k * dy, py + k * dx)
            }
            let height = y - r - floor(y - r)
            var area = 1 - height
            for i in 0..<128 {
                let row = floor(y - r) + height * (Double(i) + 0.5) / 128
                var lo = 0.0, hi = 0.99
                for _ in 0..<40 {
                    let mid = (lo + hi) / 2
                    if inner(mid).1 < row { lo = mid } else { hi = mid }
                }
                let length = floor(x - r) + 1 - inner(lo).0
                area += height * max(0, min(1, length)) / 128
            }
            return area
        }
        for flip in [false, true] {
            let transform = flip ? "translate(200 200) scale(-1 -1)" : "translate(0)"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <g transform="\(transform)" fill="none" stroke="green" stroke-linejoin="bevel">\(paths)</g>
            </svg>
            """)
            let metal = try await compare(drawing, label: "folded-stroke-\(flip)")
            for (x, y, width) in bends {
                let r = 1.25 * width
                let area = coverage(2.5 * x, 2.5 * y, r)
                let col = Int(2.5 * x - r), row = Int(2.5 * y - r)
                let i = 4 * (flip ? 499 - row : row) * 500 + 4 * (flip ? 499 - col : col)
                let expected = [0, Int((128 * area).rounded()), 0, Int((255 * area).rounded())]
                let actual = metal[i..<(i + 4)].map(Int.init)
                for c in 0..<4 {
                    XCTAssertLessThanOrEqual(abs(actual[c] - expected[c]), [0, 1, 0, 1][c],
                                             "width=\(width), flipped=\(flip), channel=\(c)")
                }
            }
        }
    }

    // Exact area of a unit pixel in the first quadrant of a disk.
    private func diskCoverage(radius: Double, left: Double, bottom: Double) -> Double {
        if left >= radius || bottom >= radius { return 0 }
        func edge(_ x: Double) -> Double { sqrt(max(0, radius * radius - x * x)) }
        func integral(_ x: Double) -> Double {
            0.5 * (x * edge(x) + radius * radius * asin(x / radius))
        }
        let a = min(left + 1, max(left, edge(bottom + 1)))
        let b = min(left + 1, max(left, edge(bottom)))
        return a - left + integral(b) - integral(a) - bottom * (b - a)
    }

    func testClipIgnoresGroupButKeepsChildReference() async throws {
        // g-is-not-a-valid-child.svg: only the direct rect contributes.
        // Its sibling group's circle remains available to an external use.
        let drawing = try scene("""
        <svg width="96" height="48">
          <clipPath id="c">
            <rect x="4" y="4" width="24" height="40"/>
            <g><circle id="disk" cx="48" cy="24" r="12"/></g>
          </clipPath>
          <rect width="96" height="48" fill="#39d" clip-path="url(#c)"/>
          <use href="#disk" x="32" fill="#39d"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "invalid-clip-group")
        for pixels in [try bitmapPixels(drawing, 96, 48), metal] {
            for y in 0..<48 {
                for x in 0..<64 {
                    let i = 4 * (96*y + x)
                    let inside = (4..<28).contains(x) && (4..<44).contains(y)
                    XCTAssertEqual(Array(pixels[i..<i+4]), inside ? [51, 153, 221, 255] : [0, 0, 0, 0])
                }
            }
            let center = 4 * (96*24 + 80)
            XCTAssertEqual(Array(pixels[center..<center+4]), [51, 153, 221, 255])
        }
    }

    func testOverlappingCircleClipCoverage() async throws {
        // overlapped-shapes-with-evenodd.svg. Each child's rule applies to
        // its own contour; the clip is the union of the three disks.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <clipPath id="c" clip-rule="evenodd">
            <circle cx="100" cy="70" r="40"/>
            <circle cx="70" cy="110" r="40"/>
            <circle cx="130" cy="110" r="40"/>
          </clipPath>
          <rect width="200" height="200" fill="#39d" clip-path="url(#c)"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "disk-clip-union", replayRegions: [
            PixelRegion(x: 93, y: 69, width: 318, height: 145),
            PixelRegion(x: 77, y: 211, width: 342, height: 176)
        ])
        // Integrate the union of horizontal chords. Merge intervals before
        // accumulating area so overlap never contributes twice.
        let centers = [(250.0, 175.0), (175.0, 275.0), (325.0, 275.0)]
        var peak = [Int](repeating: 0, count: 4)
        for y in 0..<500 {
            var row = [Double](repeating: 0, count: 500)
            for sample in 0..<128 {
                let sy = Double(y) + (Double(sample) + 0.5) / 128
                var intervals = [(Double, Double)]()
                for (cx, cy) in centers where abs(sy - cy) < 100 {
                    let dx = sqrt(10000 - (sy - cy) * (sy - cy))
                    intervals.append((cx - dx, cx + dx))
                }
                var right = 0.0
                for (a, b) in intervals.sorted(by: { $0.0 < $1.0 }) where b > right {
                    let left = max(a, right)
                    for x in Int(left)..<Int(ceil(b)) {
                        row[x] += (min(Double(x+1), b) - max(Double(x), left)) / 128
                    }
                    right = b
                }
            }
            for x in row.indices {
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    let expected = Int((value * row[x]).rounded())
                    peak[c] = max(peak[c], abs(Int(metal[4 * (500*y + x) + c]) - expected))
                }
            }
        }
        print("disk union peak", peak)
        for (c, value) in [51.0, 153, 221, 255].enumerated() {
            XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
        }
    }

    func testCircleClippedStarEdges() async throws {
        // clip-path-on-child and clip-path-on-self differ only in where
        // the disk is applied. The star cannot cut a pixel that lies
        // entirely inside it, so those pixels have analytic disk coverage.
        let points: [(Double, Double)] = [(250,37.5), (375,437.5), (50,187.5),
                                          (450,187.5), (125,437.5), (250,37.5)]
        for onChild in [true, false] {
            let clip = #"clip-path="url(#disk)""#
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <clipPath id="disk"><circle cx="100" cy="100" r="60"/></clipPath>
              <clipPath id="star" \(onChild ? "" : clip)>
                <path d="M100 15L150 175 20 75 180 75 50 175Z" clip-rule="evenodd" \(onChild ? clip : "")/>
              </clipPath>
              <rect width="200" height="200" fill="#39d" clip-path="url(#star)"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "star-disk-child-\(onChild)")
            let exportPixels = try bitmapPixels(drawing, 500, 500)
            var count = 0
            for y in 99..<401 {
                for x in 99..<401 {
                    let u = Double(x) + 0.5, v = Double(y) + 0.5
                    guard abs(hypot(u - 250, v - 250) - 150) < 0.71 else { continue }
                    var inside = false
                    var touchesEdge = false
                    for ((a,b), (c,d)) in zip(points, points.dropFirst()) {
                        let cross = (u-a)*(d-b) - (v-b)*(c-a)
                        if abs(cross) <= (abs(d-b) + abs(c-a)) / 2 { touchesEdge = true; break }
                        if (v > b) != (v > d), (cross < 0) == (d > b) { inside.toggle() }
                    }
                    guard inside && !touchesEdge else { continue }
                    count += 1
                    let area = diskCoverage(radius: 150, left: abs(u-250)-0.5, bottom: abs(v-250)-0.5)
                    let i = 4 * (500*y + x)
                    for pixels in [exportPixels, metal] {
                        for (c, value) in [51.0, 153, 221, 255].enumerated() {
                            let error = abs(Int(pixels[i+c]) - Int((area * value).rounded()))
                            XCTAssertLessThanOrEqual(error, Int(ceil(value * sqrt(2.0) / 16)), "\(x),\(y) channel \(c)")
                        }
                    }
                    if x == 340 && y == 369 {
                        print("star disk alpha", onChild, exportPixels[i+3], metal[i+3], (area*255).rounded())
                    }
                }
            }
            XCTAssertEqual(count, 314)
        }
    }

    func testCircularMaskCoverage() async throws {
        // masking/mask/with-clip-path and on-a-small-object. A neutral
        // sRGB mask scales premultiplied RGBA by its gray level.
        for (radius, gray, geometry) in [
            (150, 128, """
            <mask id="m"><circle cx="100" cy="100" r="60" fill="gray"/></mask>
            <clipPath id="c"><rect x="50" y="50" width="100" height="100"/></clipPath>
            <rect width="200" height="200" mask="url(#m)" clip-path="url(#c)"/>
            """),
            (125, 211, """
            <mask id="m" maskUnits="objectBoundingBox" maskContentUnits="objectBoundingBox">
              <circle cx=".5" cy=".5" r=".5" fill="lightgray"/>
            </mask>
            <rect x="50" y="50" width="100" height="100" mask="url(#m)"/>
            """)
        ] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200" fill="#39d">\(geometry)</svg>
            """)
            let metal = try await compare(drawing, label: "disk-mask-\(radius)", replayRegions: [
                PixelRegion(x: 77, y: 98, width: 139, height: 191),
                PixelRegion(x: 303, y: 251, width: 132, height: 157)
            ])
            for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
                var peak = [Int](repeating: 0, count: 4)
                for y in 0..<500 {
                    for x in 0..<500 {
                        let inside = (125..<375).contains(x) && (125..<375).contains(y)
                        let area = inside ? diskCoverage(radius: Double(radius),
                            left: abs(Double(x) - 249.5) - 0.5,
                            bottom: abs(Double(y) - 249.5) - 0.5) : 0
                        let alpha = area * Double(gray) / 255
                        for (c, value) in [51.0, 153, 221, 255].enumerated() {
                            let error = Int(pixels[4 * (500 * y + x) + c]) - Int((alpha * value).rounded())
                            peak[c] = max(peak[c], abs(error))
                        }
                    }
                }
                print("disk mask peak", radius, peak)
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
                }
            }
        }
    }

    func testTranslucentGroupDiskCoverage() async throws {
        // painting/opacity/group-opacity.svg without the frame. Composite
        // the three opaque disks in order, then halve the entire group.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <g opacity=".5">
            <circle cx="100" cy="60" fill="#f00" r="40"/>
            <circle cx="70" cy="100" fill="#0f0" r="40"/>
            <circle cx="130" cy="100" fill="#00f" r="40"/>
          </g>
        </svg>
        """)
        let metal = try await compare(drawing, label: "group-disks", replayRegions: [
            PixelRegion(x: 93, y: 69, width: 318, height: 145),
            PixelRegion(x: 77, y: 211, width: 342, height: 176)
        ])
        for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
            var peak = [Int](repeating: 0, count: 4)
            for y in 0..<500 {
                for x in 0..<500 {
                    func disk(_ cx: Double, _ cy: Double) -> Double {
                        diskCoverage(radius: 100, left: abs(Double(x) + 0.5 - cx) - 0.5,
                                     bottom: abs(Double(y) + 0.5 - cy) - 0.5)
                    }
                    let blue = disk(325, 250)
                    let middle = disk(175, 250)
                    let green = middle * (1 - blue)
                    let red = disk(250, 150) * (1 - middle) * (1 - blue)
                    for (c, value) in [red, green, blue, red + green + blue].enumerated() {
                        let expected = Int((127.5 * value).rounded())
                        let error = abs(Int(pixels[4 * (500 * y + x) + c]) - expected)
                        peak[c] = max(peak[c], error)
                    }
                }
            }
            print("group disk peak", peak)
            for error in peak {
                XCTAssertLessThanOrEqual(error, Int(ceil(127.5 * sqrt(2.0) / 16)))
            }
        }
    }

    func testNestedSVGDiskAndTranslatedUseCoverage() async throws {
        // structure/use/xlink-to-svg-element-with-x-y-on-use.svg, without
        // the frame. The translated instance is disjoint from the original.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200" xmlns:xlink="http://www.w3.org/1999/xlink">
          <svg id="s"><circle cx="50" cy="50" r="40" fill="#39d"/></svg>
          <use xlink:href="#s" x="100" y="100"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "translated-disks", replayRegions: [
            PixelRegion(x: 37, y: 17, width: 191, height: 154),
            PixelRegion(x: 287, y: 267, width: 191, height: 154)
        ])
        for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
            var peak = [Int](repeating: 0, count: 4)
            for y in 0..<500 {
                for x in 0..<500 {
                    let center = y < 250 ? 125.0 : 375.0
                    let area = diskCoverage(radius: 100, left: abs(Double(x) + 0.5 - center) - 0.5,
                                            bottom: abs(Double(y) + 0.5 - center) - 0.5)
                    for (c, value) in [51.0, 153, 221, 255].enumerated() {
                        let expected = Int((area * value).rounded())
                        let error = abs(Int(pixels[4 * (500 * y + x) + c]) - expected)
                        peak[c] = max(peak[c], error)
                    }
                }
            }
            print("translated disk peak", peak)
            for (c, value) in [51.0, 153, 221, 255].enumerated() {
                XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
            }
        }
    }

    func testSmallTranslucentMarkerCoverage() async throws {
        try await checkSmallMarkerCoverage(attribute: "opacity", alpha: 0.8)
    }

    func testSmallOpaqueMarkerCoverage() async throws {
        try await checkSmallMarkerCoverage(attribute: "opacity", alpha: 1)
    }

    func testSmallFillOpacityMarkerCoverage() async throws {
        try await checkSmallMarkerCoverage(attribute: "fill-opacity", alpha: 0.8)
    }

    private func checkSmallMarkerCoverage(attribute: String, alpha: Double) async throws {
        // painting/shape-rendering/path-with-marker.svg. Remove the star's
        // fill and frame to isolate all five half-pixel marker placements.
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <marker id="m" refX="10" refY="10" markerWidth="20" markerHeight="20">
            <circle cx="10" cy="10" r="6" fill="#39d" \(attribute)="\(alpha)"/>
          </marker>
          <path d="M100 15l50 160-130-100 160 0-130 100" fill="none"
                marker-start="url(#m)" marker-mid="url(#m)" marker-end="url(#m)"
                shape-rendering="optimizeSpeed"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "small-marker-\(attribute)-\(alpha)", replayRegions: [
            PixelRegion(x: 231, y: 19, width: 39, height: 38),
            PixelRegion(x: 109, y: 417, width: 283, height: 41)
        ])
        // Integrate horizontal disk chords independently of cubic flattening.
        var expected = [UInt8](repeating: 0, count: 500 * 500 * 4)
        for (cx, row) in [(250, 37), (375, 437), (50, 187), (450, 187), (125, 437)] {
            for y in (row - 15)...(row + 15) {
                var coverage = [Double](repeating: 0, count: 30)
                for sample in 0..<128 {
                    let dy = Double(y - row) + (Double(sample) + 0.5) / 128 - 0.5
                    let halfWidth = sqrt(max(0, 225 - dy * dy))
                    for i in coverage.indices {
                        let left = Double(i - 15)
                        coverage[i] += max(0, min(left + 1, halfWidth) - max(left, -halfWidth)) / 128
                    }
                }
                for i in coverage.indices {
                    let offset = 4 * (500 * y + cx - 15 + i)
                    for (c, value) in [51.0, 153, 221, 255].enumerated() {
                        expected[offset + c] = UInt8((value * alpha * coverage[i]).rounded())
                    }
                }
            }
        }
        for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
            var peak = [Int](repeating: 0, count: 4)
            for i in expected.indices {
                peak[i % 4] = max(peak[i % 4], abs(Int(pixels[i]) - Int(expected[i])))
            }
            print("small marker peak", attribute, alpha, peak)
            for (c, value) in [51.0, 153, 221, 255].enumerated() {
                XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * alpha * sqrt(2.0) / 16)))
            }
        }
    }

    func testSmallCircularClipCoverage() async throws {
        // Scale the circle() and stroke-box fixtures down to a 15 px radius.
        // A separate clipPath cuts an oversized fill at the same boundary.
        let cases = [
            #"<rect x="17" y="17" width="30" height="30" clip-path="circle()"/>"#,
            ##"<rect x="19" y="19" width="26" height="26" stroke="#39d" stroke-width="4" clip-path="circle() stroke-box"/>"##,
            """
            <clipPath id="c"><circle cx="32" cy="32" r="15"/></clipPath>
            <rect width="64" height="64" clip-path="url(#c)"/>
            """
        ]
        // Analytic disk area in the first quadrant, reflected across both axes.
        for (index, body) in cases.enumerated() {
            for alpha in [1.0, 0.8] {
                let drawing = try scene("""
                <svg width="64" height="64"><g fill="#39d" opacity="\(alpha)">\(body)</g></svg>
                """)
                let label = "small-clip-\(index)-\(alpha)"
                try await checkSmallDisk(drawing, label: label, alpha: alpha)
            }
        }
    }

    func testSmallCircularMaskCoverage() async throws {
        // The same device disk produced by a user-space or object-box mask.
        // A black alpha mask distinguishes alpha sampling from luminance.
        for objectBox in [false, true] {
            let units = objectBox ? "objectBoundingBox" : "userSpaceOnUse"
            let circle = objectBox ? #"cx=".5" cy=".5" r=".5""# : #"cx="32" cy="32" r="15""#
            for (mode, ink, opacity, alpha) in [
                ("luminance", "lightgray", 1.0, 211.0 / 255),
                ("luminance", "white", 0.8, 0.8),
                ("alpha", "black", 1.0, 1.0),
                ("alpha", "black", 0.8, 0.8)
            ] {
                let drawing = try scene("""
                <svg width="64" height="64">
                  <mask id="m" mask-type="\(mode)" maskContentUnits="\(units)">
                    <circle \(circle) fill="\(ink)" fill-opacity="\(opacity)"/>
                  </mask>
                  <rect x="17" y="17" width="30" height="30" fill="#39d" mask="url(#m)"/>
                </svg>
                """)
                try await checkSmallDisk(drawing, label: "small-mask-\(units)-\(mode)-\(opacity)", alpha: alpha)
            }
        }
    }

    func testSmallOffsetDiskCoverage() async throws {
        // Integer translations move the samples without changing their area.
        for alpha in [1.0, 0.8] {
            var direct = [UInt8]()
            for steps in 0...2 {
                let filter = steps == 0 ? "" : "filter='url(#shift)'"
                let circle = "<circle cx='\(32 - 5 * steps)' cy='\(32 + 3 * steps)' r='15' fill='#39d' fill-opacity='\(alpha)' \(filter)/>"
                let drawing = try scene("""
                <svg width="64" height="64">
                  <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
                    <feOffset dx="5" dy="-3"/>
                  </filter>
                  \(steps == 2 ? "<g filter='url(#shift)'>\(circle)</g>" : circle)
                </svg>
                """)
                let label = "small-offset-\(steps)-\(alpha)"
                let pixels = try await checkSmallDisk(drawing, label: label, alpha: alpha)
                if steps == 0 { direct = pixels }
                else { XCTAssertTrue(pixels == direct, label) }
            }
        }
    }

    func testSmallColorFilterDiskCoverage() async throws {
        // Swapping red and blue maps #d93 to #39d. Neither the permutation
        // nor an identity transfer changes the disk's geometry or alpha.
        let swap = #"<feColorMatrix values="0 0 1 0 0  0 1 0 0 0  1 0 0 0 0  0 0 0 1 0"/>"#
        let identity = #"<feComponentTransfer><feFuncA type="linear" slope="1"/></feComponentTransfer>"#
        let shift = #"<feOffset dx="5" dy="-3"/>"#
        let zero = #"<feOffset dx="0" dy="0"/>"#
        // Discard a red/blue swap so selecting the previous surface instead
        // of the saved result would also fail in fully covered pixels.
        let saved = #"<feOffset result="saved"/>"#
        let restore = #"<feComponentTransfer in="saved"><feFuncA type="identity"/></feComponentTransfer>"#
        let restoreSource = #"<feOffset in="SourceGraphic"/>"#
        let savedShift = #"<feOffset dx="5" dy="-3" result="saved"/>"#
        for alpha in [1.0, 0.8] {
            var direct = [UInt8]()
            for (name, ink, steps, shifted) in [
                ("direct", "#39d", "", false), ("swap", "#d93", swap, false),
                ("zero", "#39d", zero, false), ("implicit-zero", "#39d", "<feOffset/>", false),
                ("zero-swap", "#d93", zero + swap, false), ("swap-zero", "#d93", swap + zero, false),
                ("zero-transfer", "#39d", zero + identity, false),
                ("transfer-zero", "#39d", identity + zero, false),
                ("zero-mixed", "#d93", swap + zero + identity, false),
                ("named", "#39d", saved + swap + restore, false),
                ("named-shift", "#39d", savedShift + swap + restore, true),
                ("named-matrix", "#d93", saved + swap + restore + swap, false),
                ("source", "#39d", swap + restoreSource, false),
                ("source-shift", "#39d", swap + restoreSource + shift, true),
                ("transfer", "#39d", identity, false), ("chain", "#d93", swap + identity, false),
                ("shift-swap", "#d93", shift + swap, true), ("swap-shift", "#d93", swap + shift, true),
                ("shift-transfer", "#39d", shift + identity, true),
                ("transfer-shift", "#39d", identity + shift, true),
                ("mixed", "#d93", swap + shift + identity, true)
            ] {
                // Compensate for the integer translation to keep the same analytic disk.
                let center = shifted ? #"cx="27" cy="35""# : #"cx="32" cy="32""#
                let filter = steps.isEmpty ? "" : "filter='url(#color)'"
                let drawing = try scene("""
                <svg width="64" height="64">
                  <filter id="color" color-interpolation-filters="sRGB"
                          filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
                    \(steps)
                  </filter>
                  <circle \(center) r="15" fill="\(ink)" fill-opacity="\(alpha)" \(filter)/>
                </svg>
                """)
                let label = "small-color-\(name)-\(alpha)"
                let pixels = try await checkSmallDisk(drawing, label: label, alpha: alpha)
                if steps.isEmpty { direct = pixels }
                else { XCTAssertTrue(pixels == direct, label) }
            }
        }
    }

    func testSmallBackgroundOffsetDiskCoverage() async throws {
        for alpha in [1.0, 0.8] {
            for input in ["BackgroundImage", "BackgroundAlpha"] {
                let alphaOnly = input == "BackgroundAlpha"
                let ink: SIMD4<Double> = alphaOnly ? [0, 0, 0, 255] : [51, 153, 221, 255]
                for (dx, dy) in [(64.0, 0.0), (64.5, 0.0), (64.5, -0.5)] {
                    let drawing = try scene("""
                    <svg width="128" height="64">
                      <filter id="move" filterUnits="userSpaceOnUse" x="0" y="0" width="128" height="64">
                        <feOffset in="\(input)" dx="\(dx)" dy="\(dy)"/>
                      </filter>
                      <g style="isolation:isolate">
                        <circle cx="32" cy="32" r="15" fill="#39d" fill-opacity="\(alpha)"/>
                        <rect width="128" height="64" fill="red" filter="url(#move)"/>
                      </g>
                    </svg>
                    """)
                    let label = "small-background-\(input)-\(alpha)-\(dx)-\(dy)"
                    let metal = try await compare(drawing, label: label, replayRegions: [
                        PixelRegion(x: 77, y: 21, width: 26, height: 29)
                    ])
                    for pixels in [try bitmapPixels(drawing, 128, 64), metal] {
                        var peak = [Int](repeating: 0, count: 4)
                        var changes = 0
                        let integral = dx == 64 && dy == 0
                        for y in 0..<64 {
                            for x in 0..<64 {
                                // Average the exact source areas on each half-shifted axis.
                                func cell(_ i: Int, _ j: Int) -> Double {
                                    diskCoverage(radius: 15, left: abs(Double(i) - 31.5) - 0.5,
                                                 bottom: abs(Double(j) - 31.5) - 0.5)
                                }
                                func row(_ j: Int) -> Double {
                                    dx == 64 ? cell(x, j) : (cell(x, j) + cell(x - 1, j)) / 2
                                }
                                let coverage = dy == 0 ? row(y) : (row(y) + row(y + 1)) / 2
                                let source = (y * 128 + x) * 4
                                for c in ink.indices {
                                    let value = Int(pixels[source + 64 * 4 + c])
                                    let expected = Int((ink[c] * alpha * coverage).rounded())
                                    peak[c] = max(peak[c], abs(value - expected))
                                    if integral && value != (alphaOnly && c != 3 ? 0 : Int(pixels[source + c])) {
                                        changes += 1
                                    }
                                }
                            }
                        }
                        print(label, "peak", peak, "changes", changes)
                        XCTAssertEqual(changes, 0, label)
                        for c in ink.indices {
                            XCTAssertLessThanOrEqual(peak[c], Int(ceil(ink[c] * alpha * sqrt(2.0) / 16)), label)
                        }
                    }
                }
            }
        }
    }

    func testSmallBackgroundMergeDiskCoverage() async throws {
        try await checkSmallBackgroundDisks("merge", """
            <feMerge><feMergeNode in="copy"/><feMergeNode in="SourceGraphic"/></feMerge>
            """)
    }

    func testSmallBackgroundBlendDiskCoverage() async throws {
        for mode in ["normal", "multiply", "screen", "darken", "lighten", "color-burn", "hue"] {
            for (front, back) in [("SourceGraphic", "copy"), ("copy", "SourceGraphic")] {
                try await checkSmallBackgroundDisks("blend-\(mode)-\(front)", """
                    <feBlend in="\(front)" in2="\(back)" mode="\(mode)"/>
                    """)
            }
        }
    }

    func testSmallBackgroundCompositeDiskCoverage() async throws {
        // Disjoint inputs make out select the front disk and atop the back.
        for op in ["over", "out", "atop", "xor"] {
            for (front, back, column) in [("copy", "SourceGraphic", 1), ("SourceGraphic", "copy", 2)] {
                let visible: Set<Int> = switch op {
                case "out": [column]
                case "atop": [3 - column]
                default: [1, 2]
                }
                try await checkSmallBackgroundDisks("composite-\(op)-\(front)", """
                    <feComposite in="\(front)" in2="\(back)" operator="\(op)"/>
                    """, visible: visible)
            }
        }
        // An opaque rectangle over the copy makes "in" preserve its entire edge.
        try await checkSmallBackgroundDisks("composite-in", """
            <feComposite in="copy" in2="SourceGraphic" operator="in"/>
            """, visible: [1], maskColor: "black")
    }

    func testSmallBackgroundArithmeticDiskCoverage() async throws {
        for (front, back) in [("SourceGraphic", "copy"), ("copy", "SourceGraphic")] {
            // Addition preserves disjoint disks. Multiplication by opaque white
            // preserves the copy, including partially covered pixels.
            try await checkSmallBackgroundDisks("arithmetic-sum-\(front)", """
                <feComposite in="\(front)" in2="\(back)" operator="arithmetic" k2="1" k3="1"/>
                """)
            try await checkSmallBackgroundDisks("arithmetic-product-\(front)", """
                <feComposite in="\(front)" in2="\(back)" operator="arithmetic" k1="1"/>
                """, visible: [1], maskColor: "white")
        }
    }

    private func checkSmallBackgroundDisks(_ operation: String, _ combine: String,
                                           visible: Set<Int> = [1, 2], maskColor: String? = nil) async throws {
        for alpha in [1.0, 0.8] {
            for input in ["BackgroundImage", "BackgroundAlpha"] {
                let foreground = if let maskColor {
                    "<rect x='64' width='64' height='64' fill='\(maskColor)' filter='url(#combine)'/>"
                } else {
                    "<circle cx='160' cy='32' r='15' fill='#39d' fill-opacity='\(alpha)' filter='url(#combine)'/>"
                }
                let drawing = try scene("""
                <svg width="192" height="64">
                  <filter id="combine" filterUnits="userSpaceOnUse" x="0" y="0" width="192" height="64">
                    <feOffset in="\(input)" dx="64" result="copy"/>
                    \(combine)
                  </filter>
                  <g style="isolation:isolate">
                    <circle cx="32" cy="32" r="15" fill="#39d" fill-opacity="\(alpha)"/>
                    \(foreground)
                  </g>
                </svg>
                """)
                let label = "small-background-\(operation)-\(input)-\(alpha)"
                let metal = try await compare(drawing, label: label, replayRegions: [
                    PixelRegion(x: 77, y: 21, width: 92, height: 29)
                ])
                for pixels in [try bitmapPixels(drawing, 192, 64), metal] {
                    for column in [1, 2] {
                        if !visible.contains(column) {
                            for y in 0..<64 {
                                let start = (y * 192 + column * 64) * 4
                                XCTAssertTrue(pixels[start..<(start + 64 * 4)].allSatisfy { $0 == 0 }, label)
                            }
                            continue
                        }
                        let alphaOnly = column == 1 && input == "BackgroundAlpha"
                        let ink: SIMD4<Double> = alphaOnly ? [0, 0, 0, 255] : [51, 153, 221, 255]
                        var peak = [Int](repeating: 0, count: 4)
                        var changes = 0
                        for y in 0..<64 {
                            for x in 0..<64 {
                                let coverage = diskCoverage(radius: 15, left: abs(Double(x) - 31.5) - 0.5,
                                                            bottom: abs(Double(y) - 31.5) - 0.5)
                                let source = (y * 192 + x) * 4
                                for c in ink.indices {
                                    let value = Int(pixels[source + column * 64 * 4 + c])
                                    let expected = Int((ink[c] * alpha * coverage).rounded())
                                    peak[c] = max(peak[c], abs(value - expected))
                                    if value != (alphaOnly && c != 3 ? 0 : Int(pixels[source + c])) { changes += 1 }
                                }
                            }
                        }
                        print(label, column, "peak", peak, "changes", changes)
                        XCTAssertEqual(changes, 0, label)
                        for c in ink.indices {
                            XCTAssertLessThanOrEqual(peak[c], Int(ceil(ink[c] * alpha * sqrt(2.0) / 16)), label)
                        }
                    }
                }
            }
        }
    }

    func testSmallArithmeticCopyDiskCoverage() async throws {
        // A lone k2 or k3 selects exactly one surface. Make the other
        // transparent so selecting the wrong input also fails at the center.
        let clear = #"<feComponentTransfer result="empty"><feFuncA type="linear" slope="0"/></feComponentTransfer>"#
        for (alpha, weight) in [(1.0, 1.0), (0.8, 1.0), (1.0, 0.5), (0.8, 0.5), (1.0, 0.25), (0.8, 0.25)] {
            for alphaOnly in [false, true] {
                let input = alphaOnly ? "SourceAlpha" : "SourceGraphic"
                let color = alphaOnly ? "black" : "#39d"
                let rgba: SIMD4<Double> = alphaOnly ? [0, 0, 0, 255] : [51, 153, 221, 255]
                var direct = [UInt8]()
                var cases = [
                    ("direct", ""),
                    ("front", clear + #"<feComposite in="\#(input)" in2="empty" operator="arithmetic" k2="\#(weight)"/>"#),
                    ("back", clear + #"<feComposite in="empty" in2="\#(input)" operator="arithmetic" k3="\#(weight)"/>"#)
                ]
                let front = clear + #"<feComposite in="\#(input)" in2="empty" operator="arithmetic" k2="0.5" result="half"/>"#
                var translated: [(String, String)] = []
                if weight == 0.25 {
                    let back = clear + #"<feComposite in="empty" in2="\#(input)" operator="arithmetic" k3="0.5" result="half"/>"#
                    let copy = #"<feComposite in="half" in2="empty" operator="arithmetic" k2="1" result="copy"/>"#
                    let shift = #"<feOffset in="half" dx="5" dy="-3" result="moved"/>"#
                    let undo = #"<feOffset dx="-5" dy="3" result="restored"/>"#
                    let finish = #"<feComposite in="restored" in2="empty" operator="arithmetic" k2="0.5"/>"#
                    translated.append(("one-way", front + shift + #"<feComposite in="moved" in2="empty" operator="arithmetic" k2="0.5"/>"#))
                    cases += [
                        ("round-trip", front + shift + undo + finish),
                        ("round-trip-reuse", back + shift + #"<feOffset in="empty"/><feOffset in="moved"/>"# + undo + finish),
                        ("round-trip-copy", front + copy + #"<feOffset in="copy" dx="5" dy="-3"/>"# + undo + finish),
                        ("front-back", front + #"<feComposite in="empty" in2="half" operator="arithmetic" k3="0.5"/>"#),
                        ("back-front", back + #"<feComposite in="half" in2="empty" operator="arithmetic" k2="0.5"/>"#),
                        ("copy-back", front + copy + #"<feComposite in="empty" in2="copy" operator="arithmetic" k3="0.5"/>"#),
                        ("reuse", front + #"<feOffset in="empty"/><feOffset in="half" result="alias"/><feComposite in="alias" in2="empty" operator="arithmetic" k2="0.5"/>"#)
                    ]
                }
                if weight == 0.5 {
                    // A sibling consumes the precise half result before the final offset reads it.
                    let sibling = #"<feComposite in="half" in2="empty" operator="arithmetic" k2="0.5"/>"#
                    translated.append(("shared", front + sibling + #"<feOffset in="half" dx="5" dy="-3"/>"#))
                }
                // A one-way shift also checks direction, which a round trip cannot distinguish.
                let centered = cases.map { ($0.0, $0.1, 32, 32) }
                let shifted = translated.map { ($0.0, $0.1, 27, 35) }
                for (name, steps, x, y) in centered + shifted {
                    let paint = steps.isEmpty ? "fill='\(color)'" : "fill='#39d' filter='url(#copy)'"
                    // Attenuate after rasterizing the paint, just as the filter does.
                    let disk = #"<circle cx="\#(x)" cy="\#(y)" r="15" \#(paint) fill-opacity="\#(alpha)"/>"#
                    let content = steps.isEmpty && weight < 1 ? #"<g opacity="\#(weight)">\#(disk)</g>"# : disk
                    let drawing = try scene("""
                    <svg width="64" height="64">
                      <filter id="copy" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
                        \(steps)
                      </filter>
                      \(content)
                    </svg>
                    """)
                    let label = "small-copy-\(input)-\(name)-\(alpha)-\(weight)"
                    let pixels = try await checkSmallDisk(drawing, label: label, alpha: alpha * weight, rgba: rgba)
                    if steps.isEmpty { direct = pixels }
                    else if pixels.count != direct.count {
                        XCTFail("\(label) unexpected byte count \(pixels.count), expected \(direct.count)")
                    } else if pixels != direct {
                        let changed = pixels.indices.filter { pixels[$0] != direct[$0] }
                        let alphaChanges = changed.filter { $0 % 4 == 3 }.count
                        let peak = changed.map { abs(Int(pixels[$0]) - Int(direct[$0])) }.max() ?? 0
                        XCTFail("\(label) changed=\(changed.count) alpha=\(alphaChanges) peak=\(peak)")
                    }
                }
            }
        }
    }

    func testSmallSourceAlphaDiskCoverage() async throws {
        // SourceAlpha must erase every color channel without changing coverage.
        let extract = #"<feOffset in="SourceAlpha"/>"#
        let shift = #"<feOffset in="SourceAlpha" dx="5" dy="-3"/>"#
        let transfer = #"<feComponentTransfer in="SourceAlpha"><feFuncA type="identity"/></feComponentTransfer>"#
        let clear = #"<feComponentTransfer><feFuncA type="linear" slope="0"/></feComponentTransfer>"#
        for alpha in [1.0, 0.8] {
            var direct = [UInt8]()
            for (name, steps, shifted) in [
                ("direct", "", false), ("extract", extract, false), ("shift", shift, true),
                ("transfer", transfer, false), ("restore", clear + extract, false),
                ("reuse", extract + clear + shift, true)
            ] {
                let center = shifted ? #"cx="27" cy="35""# : #"cx="32" cy="32""#
                let paint = steps.isEmpty ? "fill='black'" : "fill='#39d' filter='url(#alpha)'"
                let drawing = try scene("""
                <svg width="64" height="64">
                  <filter id="alpha" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
                    \(steps)
                  </filter>
                  <circle \(center) r="15" \(paint) fill-opacity="\(alpha)"/>
                </svg>
                """)
                let label = "small-source-alpha-\(name)-\(alpha)"
                let pixels = try await checkSmallDisk(drawing, label: label, alpha: alpha, rgba: [0, 0, 0, 255])
                if steps.isEmpty { direct = pixels }
                else { XCTAssertTrue(pixels == direct, label) }
            }
        }
    }

    func testSmallTileDiskCoverage() async throws {
        try await checkTiledDisks("tile", [
            (0, 0, "feOffset dx='0' dy='0'"),
            (5, -8, "feOffset dx='5' dy='-8'")
        ])
    }

    func testSmallConvolutionTileDiskCoverage() async throws {
        // SVG reverses the kernel. Opposite corner taps translate the disk
        // by one kernel unit per axis before the primitive clips its result.
        let pass = "feConvolveMatrix order='3' kernelUnitLength='5 8' color-interpolation-filters='sRGB'"
        try await checkTiledDisks("convolution-tile", [
            (0, 0, "\(pass) kernelMatrix='0 0 0 0 1 0 0 0 0'"),
            (5, -8, "\(pass) kernelMatrix='0 0 1 0 0 0 0 0 0'"),
            (-5, 8, "\(pass) kernelMatrix='0 0 0 0 0 0 1 0 0'")
        ])
    }

    func testSmallDisplacementTileDiskCoverage() async throws {
        // SourceAlpha has zero red and green even inside the disk. Sampling
        // at -scale/2 on both axes moves the image by +scale/2 before tiling.
        let pass = "feDisplacementMap in='SourceGraphic' in2='SourceAlpha' xChannelSelector='R' yChannelSelector='G'"
        try await checkTiledDisks("displacement-tile", [
            (0, 0, "\(pass) scale='0'"),
            (8, 8, "\(pass) scale='16'"),
            (-8, -8, "\(pass) scale='-16'")
        ])
    }

    func testSmallFloodDisplacementTileDiskCoverage() async throws {
        // Straight red stays (1, 0) in R/G even at half opacity. The map
        // therefore moves the image by (-scale/2, +scale/2) before clipping.
        let pass = "feDisplacementMap in='SourceGraphic' in2='map' xChannelSelector='R' yChannelSelector='G'"
        try await checkTiledDisks("flood-displacement-tile", [
            (-8, 8, "\(pass) scale='16'"),
            (8, -8, "\(pass) scale='-16'")
        ], setup: "<feFlood flood-color='red' flood-opacity='0.5' result='map'/>")
    }

    func testSmallNoiseDisplacementTileDiskCoverage() async throws {
        // Convert varying noise to alpha only. Both selected color channels
        // are zero, so the disk must move by scale/2 regardless of the noise.
        let pass = "feDisplacementMap in='SourceGraphic' in2='map' xChannelSelector='R' yChannelSelector='G'"
        try await checkTiledDisks("noise-displacement-tile", [
            (8, 8, "\(pass) scale='16'"),
            (-8, -8, "\(pass) scale='-16'")
        ], setup: """
            <feTurbulence type="fractalNoise" baseFrequency="0.07 0.11" numOctaves="2" seed="7"/>
            <feColorMatrix type="luminanceToAlpha" result="map"/>
            """)
    }

    func testSmallImageDisplacementTileDiskCoverage() async throws {
        // The referenced lime rectangle has R=0 and G=1. The original
        // disk must move by (+scale/2, -scale/2) before clipping and tiling.
        let pass = "feDisplacementMap in='SourceGraphic' in2='map' xChannelSelector='R' yChannelSelector='G'"
        try await checkTiledDisks("image-displacement-tile", [
            (8, -8, "\(pass) scale='16'"),
            (-8, 8, "\(pass) scale='-16'")
        ], setup: "<feImage href='#lime' result='map'/>",
           definitions: "<rect id='lime' width='128' height='96' fill='lime'/>")
    }

    func testSmallFilteredImageDisplacementTileDiskCoverage() async throws {
        // Swap lime's red and green before using the named result. Reading
        // the unprocessed image would reverse both displacement directions.
        let pass = "feDisplacementMap in='SourceGraphic' in2='map' xChannelSelector='R' yChannelSelector='G'"
        try await checkTiledDisks("filtered-image-displacement-tile", [
            (-8, 8, "\(pass) scale='16'"),
            (8, -8, "\(pass) scale='-16'")
        ], setup: """
            <feImage href="#lime" result="image"/>
            <feColorMatrix in="image" values="0 1 0 0 0  1 0 0 0 0  0 0 1 0 0  0 0 0 1 0" result="map"/>
            """, definitions: "<rect id='lime' width='128' height='96' fill='lime'/>")
    }

    func testSmallImageCompositeTileDiskCoverage() async throws {
        // An opaque image keeps the full source coverage under "in".
        // Its unrelated color must never appear in the translated tile.
        try await checkTiledDisks("image-composite-tile", [
            (-8, 8, "feOffset in='disk' dx='-8' dy='8'"),
            (8, -8, "feOffset in='disk' dx='8' dy='-8'")
        ], setup: """
            <feImage href="#lime" result="image"/>
            <feComposite in="SourceGraphic" in2="image" operator="in" result="disk"/>
            """, definitions: "<rect id='lime' width='128' height='96' fill='lime'/>")
    }

    func testSmallImageBlendTileDiskCoverage() async throws {
        // The image paints only the top-left corner, outside either tile's
        // source footprint. Both blend orders must preserve the original disk.
        for (name, front, back) in [("front", "SourceGraphic", "image"),
                                   ("back", "image", "SourceGraphic")] {
            try await checkTiledDisks("image-blend-\(name)-tile", [
                (-8, 8, "feOffset in='disk' dx='-8' dy='8'"),
                (8, -8, "feOffset in='disk' dx='8' dy='-8'")
            ], setup: """
                <feImage href="#corner" result="image"/>
                <feBlend in="\(front)" in2="\(back)" mode="multiply" result="disk"/>
                """, definitions: "<rect id='corner' width='12' height='12' fill='lime'/>")
        }
    }

    func testSmallMultipleImageTileDiskCoverage() async throws {
        // Two independent image slots. Only the opaque image overlaps the
        // tile footprint, and "in" uses its alpha without changing the ink.
        try await checkTiledDisks("multiple-image-tile", [
            (-8, 8, "feOffset in='disk' dx='-8' dy='8'"),
            (8, -8, "feOffset in='disk' dx='8' dy='-8'")
        ], setup: """
            <feImage href="#opaque" result="matte"/>
            <feImage href="#corner" result="corner"/>
            <feComposite in="SourceGraphic" in2="matte" operator="in" result="masked"/>
            <feBlend in="masked" in2="corner" mode="multiply" result="disk"/>
            """, definitions: """
            <rect id="opaque" width="128" height="96" fill="lime"/>
            <rect id="corner" width="12" height="12" fill="red"/>
            """)
    }

    func testSmallReplacementImageTileDiskCoverage() async throws {
        // The disk comes from an image slot, never from the opaque SourceGraphic.
        // Swap declaration order without changing the named operands.
        let ink = "<feImage href='#ink' result='ink'/>"
        let corner = "<feImage href='#corner' result='corner'/>"
        for (order, images) in [("first", ink + corner), ("last", corner + ink)] {
            try await checkTiledDisks("replacement-image-\(order)-tile", [
                (-8, 8, "feOffset in='disk' dx='-8' dy='8'"),
                (8, -8, "feOffset in='disk' dx='8' dy='-8'")
            ], setup: """
                \(images)
                <feComposite in="ink" in2="SourceGraphic" operator="in" result="masked"/>
                <feBlend in="masked" in2="corner" mode="multiply" result="disk"/>
                """, definitions: "<rect id='corner' width='12' height='12' fill='red'/>", diskAsImage: true)
        }
    }

    func testSmallClippedImageTileDiskCoverage() async throws {
        try await checkBoundedImageTile(.clipped)
    }

    func testSmallMaskedImageTileDiskCoverage() async throws {
        try await checkBoundedImageTile(.alpha)
        try await checkBoundedImageTile(.luminance)
    }

    private enum TileBoundary: String {
        case clipped, alpha, luminance
    }

    private func checkBoundedImageTile(_ boundary: TileBoundary) async throws {
        // Cut across a repeated disk, leaving the tile source intact.
        for replacement in [false, true] {
            let image = replacement ? "ink" : "opaque"
            let (ink, matte) = replacement ? ("image", "SourceGraphic") : ("SourceGraphic", "image")
            try await checkTiledDisks("\(boundary.rawValue)-\(image)-tile", [
                (-8, 8, "feOffset in='disk' dx='-8' dy='8'"),
                (8, -8, "feOffset in='disk' dx='8' dy='-8'")
            ], setup: """
                <feImage href="#\(image)" result="image"/>
                <feImage href="#corner" result="corner"/>
                <feComposite in="\(ink)" in2="\(matte)" operator="in" result="masked"/>
                <feBlend in="masked" in2="corner" mode="multiply" result="disk"/>
                """, definitions: """
                <rect id="opaque" width="128" height="96" fill="lime"/>
                <rect id="corner" width="12" height="12" fill="red"/>
                """, diskAsImage: replacement, boundary: boundary)
        }
    }

    private func checkTiledDisks(_ name: String, _ cases: [(Int, Int, String)],
                                 setup: String = "", definitions: String = "", diskAsImage: Bool = false,
                                 boundary: TileBoundary? = nil) async throws {
        let clip: String
        let attribute: String
        switch boundary {
        case nil:
            clip = ""
            attribute = ""
        case .clipped:
            clip = "<clipPath id='crop'><rect width='103' height='96'/></clipPath>"
            attribute = "clip-path='url(#crop)'"
        case .some(let mode):
            // Opaque black passes an alpha mask but blocks a luminance mask.
            let shapes = mode == .alpha
                ? "<rect width='103' height='96' fill='black'/>"
                : "<rect width='128' height='96' fill='black'/><rect width='103' height='96' fill='white'/>"
            clip = """
                <mask id="crop" mask-type="\(mode.rawValue)" maskUnits="userSpaceOnUse"
                      x="0" y="0" width="128" height="96">\(shapes)</mask>
                """
            attribute = "mask='url(#crop)'"
        }
        let ink: SIMD4<Double> = [51, 153, 221, 255]
        for alpha in [1.0, 0.8] {
            let disk = #"<circle cx="64" cy="48" r="15" fill='#39d' fill-opacity="\#(alpha)"/>"#
            let images = diskAsImage ? "<g id='ink'>\(disk)</g>" : ""
            let sourceGraphic = diskAsImage ? "<rect width='128' height='96' fill='lime'/>" : disk
            let original = try scene("<svg width='128' height='96'>\(disk)</svg>")
            let direct = [try bitmapPixels(original, 128, 96),
                          try await compare(original, label: "tile-source-\(alpha)")]
            for (dx, dy, primitive) in cases {
                let label = "small-\(name)-\(dx)-\(dy)-\(alpha)"
                let drawing = try scene("""
                <svg width="128" height="96">
                  <defs>\(definitions)\(images)\(clip)</defs>
                  <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="128" height="96">
                    \(setup)
                    <\(primitive) x="43" y="27" width="40" height="40" result="cell"/>
                    <feTile in="cell"/>
                  </filter>
                  <g filter="url(#f)" \(attribute)>\(sourceGraphic)</g>
                </svg>
                """)
                let metal = try await compare(drawing, label: label, replayRegions: [
                    PixelRegion(x: 71, y: 14, width: 41, height: 39)
                ])
                for (pixels, source) in zip([try bitmapPixels(drawing, 128, 96), metal], direct) {
                    var peak = [Int](repeating: 0, count: 4)
                    var changes = 0
                    for y in 0..<96 {
                        for x in 0..<128 {
                            // Wrap into the declared cell before undoing the translation.
                            let i = 43 + (x - 43 + 2 * 40) % 40 - dx
                            let j = 27 + (y - 27 + 40) % 40 - dy
                            let visible = boundary == nil || x < 103
                            let area = visible ? diskCoverage(radius: 15, left: abs(Double(i) - 63.5) - 0.5,
                                                              bottom: abs(Double(j) - 47.5) - 0.5) : 0
                            for c in ink.indices {
                                let value = pixels[(y * 128 + x) * 4 + c]
                                if value != (visible ? source[(j * 128 + i) * 4 + c] : 0) { changes += 1 }
                                let expected = Int((ink[c] * alpha * area).rounded())
                                peak[c] = max(peak[c], abs(Int(value) - expected))
                            }
                        }
                    }
                    print(label, "peak", peak, "changes", changes)
                    XCTAssertEqual(changes, 0, label)
                    for c in ink.indices {
                        XCTAssertLessThanOrEqual(peak[c], Int(ceil(ink[c] * alpha * sqrt(2.0) / 16)), label)
                    }
                }
            }
        }
    }

    func testLightingIntermediatePrecision() async throws {
        // An integer-aligned rectangle sampled with a fractional displacement
        // gives a known height field, independent of the rendered source.
        func height(_ x: Int, _ y: Int) -> Double {
            let u = Double(x) + 0.375, v = Double(y) - 0.375
            return 5 * max(0, min(u + 1, 44) - max(u, 20)) * max(0, min(v + 1, 40) - max(v, 16))
        }
        for specular in [false, true] {
            let tag = specular ? "feSpecularLighting" : "feDiffuseLighting"
            let options = specular ? "specularConstant='0.25' specularExponent='4'" : "diffuseConstant='0.25'"
            let drawing = try scene("""
            <svg width="64" height="56">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="56" color-interpolation-filters="sRGB">
                <feFlood flood-color="red" result="control"/>
                <feDisplacementMap in="SourceGraphic" in2="control" scale="0.75"
                                   xChannelSelector="R" yChannelSelector="G" result="moved"/>
                <\(tag) in="moved" surfaceScale="5" \(options) result="lit">
                  <feDistantLight azimuth="0" elevation="30"/>
                </\(tag)>
                <feComposite in="lit" in2="SourceGraphic" operator="arithmetic" k2="4" k4="-0.25"/>
              </filter>
              <rect x="20" y="16" width="24" height="24" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "lighting gain \(tag)")
            // The halfway vector has elevation 60 degrees for this light.
            let angle = specular ? Double.pi / 3 : Double.pi / 6
            var peak = [0, 0, 0, 0]
            for i in 0..<(64 * 56) {
                let x = i % 64, y = i / 64
                var nx = 0.0, ny = 0.0
                for d in -1...1 {
                    let weight = d == 0 ? 0.5 : 0.25
                    nx += weight * (height(x - 1, y + d) - height(x + 1, y + d))
                    ny += weight * (height(x + d, y - 1) - height(x + d, y + 1))
                }
                let cosine = max(0, (nx * cos(angle) + sin(angle)) / sqrt(1 + nx * nx + ny * ny))
                let intensity = specular ? pow(cosine, 4) : cosine
                let gray = Int((255 * max(0, intensity - 0.25)).rounded())
                for c in 0..<4 {
                    let expected = c == 3 && !specular ? 255 : gray
                    peak[c] = max(peak[c], abs(Int(pixels[4 * i + c]) - expected))
                }
            }
            print("lighting gain \(tag) RGBA peak \(peak)")
            XCTAssertEqual(peak, [0, 0, 0, 0], tag)
        }
    }

    func testSmallLightingDiskCoverage() async throws {
        // At azimuth and elevation 45 degrees, the light has equal x/y
        // components. The specular half-vector has elevation 67.5 degrees.
        for alpha in [1.0, 0.8] {
            let disk = #"<circle cx="32" cy="32" r="15" fill='#39d' fill-opacity="\#(alpha)"/>"#
            let original = try scene("<svg width='64' height='64'>\(disk)</svg>")
            let direct = [try bitmapPixels(original, 64, 64),
                          try await checkSmallDisk(original, label: "lighting-source-\(alpha)", alpha: alpha)]
            for specular in [false, true] {
                let tag = specular ? "feSpecularLighting" : "feDiffuseLighting"
                let exponent = specular ? "specularExponent='4'" : ""
                let elevation = specular ? 3 * Double.pi / 8 : Double.pi / 4
                let lateral = cos(elevation) / sqrt(2.0)
                let vertical = sin(elevation)
                let label = "small-lighting-\(tag)-\(alpha)"
                let drawing = try scene("""
                <svg width="64" height="64">
                  <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64"
                          color-interpolation-filters="sRGB">
                    <\(tag) surfaceScale="10" \(exponent)>
                      <feDistantLight azimuth="45" elevation="45"/>
                    </\(tag)>
                  </filter>
                  <g filter="url(#f)">\(disk)</g>
                </svg>
                """)
                let metal = try await compare(drawing, label: label, replayRegions: [
                    PixelRegion(x: 13, y: 21, width: 26, height: 29)
                ])
                for (pixels, source) in zip([try bitmapPixels(drawing, 64, 64), metal], direct) {
                    var peak = [Int](repeating: 0, count: 4)
                    for y in 0..<64 {
                        for x in 0..<64 {
                            // The disk has a transparent margin wider than the Sobel stencil.
                            func height(_ i: Int, _ j: Int) -> Double {
                                guard (0..<64).contains(i), (0..<64).contains(j) else { return 0 }
                                return 10 * Double(source[(j * 64 + i) * 4 + 3]) / 255
                            }
                            var nx = 0.0, ny = 0.0
                            for d in -1...1 {
                                let weight = d == 0 ? 0.5 : 0.25
                                nx += weight * (height(x - 1, y + d) - height(x + 1, y + d))
                                ny += weight * (height(x + d, y - 1) - height(x + d, y + 1))
                            }
                            let cosine = (lateral * (nx + ny) + vertical) / sqrt(nx * nx + ny * ny + 1)
                            let intensity = pow(max(0, cosine), specular ? 4.0 : 1.0)
                            let gray = Int((255 * intensity).rounded())
                            for c in peak.indices {
                                let expected = c == 3 && !specular ? 255 : gray
                                peak[c] = max(peak[c], abs(Int(pixels[(y * 64 + x) * 4 + c]) - expected))
                            }
                        }
                    }
                    print(label, "peak", peak)
                    for c in peak.indices {
                        XCTAssertEqual(peak[c], 0, label)
                    }
                }
            }
        }
    }

    func testSmallBackgroundGaussianDiskCoverage() async throws {
        // Convolve the directly drawn left half in Double, independently
        // of the renderer's kernel planner, offscreen surfaces and GPU.
        func weights(_ sigma: Int) -> [Double] {
            guard sigma > 0 else { return [1] }
            let radius = 3 * sigma
            let taps = (-radius...radius).map { i in
                exp(-0.5 * Double(i * i) / Double(sigma * sigma))
            }
            let sum = taps.reduce(0, +)
            return taps.map { $0 / sum }
        }
        func blur(_ src: [SIMD4<Double>], _ sigma: Int, horizontal: Bool) -> [SIMD4<Double>] {
            guard sigma > 0 else { return src }
            let taps = weights(sigma)
            var dst = Array(repeating: SIMD4<Double>.zero, count: src.count)
            for i in src.indices {
                let coord = horizontal ? i % 64 : i / 64
                for (j, weight) in taps.enumerated() {
                    let delta = j - taps.count / 2
                    if (0..<64).contains(coord + delta) {
                        dst[i] += src[i + (horizontal ? delta : delta * 64)] * weight
                    }
                }
            }
            return dst
        }
        for (sx, sy) in [(1, 0), (0, 1), (4, 4)] {
            for input in ["BackgroundImage", "BackgroundAlpha"] {
                for alpha in [1.0, 0.8] {
                    let label = "small-background-gaussian-\(input)-\(sx)-\(sy)-\(alpha)"
                    let drawing = try scene("""
                    <svg width="128" height="64">
                      <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="128" height="64">
                        <feOffset in="\(input)" dx="64"/>
                        <feGaussianBlur stdDeviation="\(sx) \(sy)" color-interpolation-filters="sRGB"/>
                      </filter>
                      <g style="isolation:isolate">
                        <circle cx="32" cy="32" r="15" fill="#39d" fill-opacity="\(alpha)"/>
                        <rect width="128" height="64" fill="red" filter="url(#f)"/>
                      </g>
                    </svg>
                    """)
                    let metal = try await compare(drawing, label: label, replayRegions: [
                        PixelRegion(x: 73, y: 11, width: 35, height: 36)
                    ])
                    for pixels in [try bitmapPixels(drawing, 128, 64), metal] {
                        let source = (0..<4096).map { i -> SIMD4<Double> in
                            let start = (i / 64 * 128 + i % 64) * 4
                            var rgba = SIMD4<Double>.zero
                            for c in rgba.indices where c == 3 || input == "BackgroundImage" {
                                rgba[c] = Double(pixels[start + c])
                            }
                            return rgba
                        }
                        let expected = blur(blur(source, sx, horizontal: true), sy, horizontal: false)
                        var peak = [Int](repeating: 0, count: 4)
                        for i in expected.indices {
                            let start = (i / 64 * 128 + i % 64 + 64) * 4
                            for c in peak.indices {
                                let error = Int(pixels[start + c]) - Int(expected[i][c].rounded())
                                peak[c] = max(peak[c], abs(error))
                            }
                        }
                        print(label, "peak", peak)
                        for c in peak.indices {
                            XCTAssertLessThanOrEqual(peak[c], input == "BackgroundAlpha" && c < 3 ? 0 : 1, label)
                        }
                    }
                }
            }
        }
    }

    func testSmallMorphologyDiskCoverage() async throws {
        let ink: SIMD4<Double> = [51, 153, 221, 255]
        for alpha in [1.0, 0.8] {
            let disk = #"<circle cx="32" cy="32" r="15" fill='#39d' fill-opacity="\#(alpha)"/>"#
            let original = try scene("<svg width='64' height='64'>\(disk)</svg>")
            let direct = [try bitmapPixels(original, 64, 64),
                          try await checkSmallDisk(original, label: "morphology-source-\(alpha)", alpha: alpha)]
            for (rx, ry) in [(10, 0), (0, 10), (3, 5)] {
                for op in ["erode", "dilate"] {
                    let label = "small-morphology-\(op)-\(rx)-\(ry)-\(alpha)"
                    let drawing = try scene("""
                    <svg width="64" height="64">
                      <filter id="m" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64">
                        <feMorphology operator="\(op)" radius="\(rx) \(ry)" color-interpolation-filters="sRGB"/>
                      </filter>
                      <g filter="url(#m)">\(disk)</g>
                    </svg>
                    """)
                    let metal = try await compare(drawing, label: label, replayRegions: [
                        PixelRegion(x: 5, y: 11, width: 37, height: 34)
                    ])
                    for (pixels, source) in zip([try bitmapPixels(drawing, 64, 64), metal], direct) {
                        var peak = [Int](repeating: 0, count: 4)
                        var changes = 0
                        for y in 0..<64 {
                            for x in 0..<64 {
                                // Disk coverage decreases with distance on either axis.
                                func edge(_ i: Int, _ r: Int) -> Double {
                                    let distance = abs(Double(i) - 31.5) - 0.5
                                    return op == "erode" ? distance + Double(r) : max(0, distance - Double(r))
                                }
                                let area = diskCoverage(radius: 15, left: edge(x, rx), bottom: edge(y, ry))
                                for c in ink.indices {
                                    var extreme = op == "erode" ? 255 : 0
                                    for j in (y - ry)...(y + ry) {
                                        for i in (x - rx)...(x + rx) {
                                            let sample = (0..<64).contains(i) && (0..<64).contains(j)
                                                ? Int(source[(j * 64 + i) * 4 + c]) : 0
                                            extreme = op == "erode" ? min(extreme, sample) : max(extreme, sample)
                                        }
                                    }
                                    let value = Int(pixels[(y * 64 + x) * 4 + c])
                                    if value != extreme { changes += 1 }
                                    peak[c] = max(peak[c], abs(value - Int((ink[c] * alpha * area).rounded())))
                                }
                            }
                        }
                        print(label, "peak", peak, "changes", changes)
                        XCTAssertEqual(changes, 0, label)
                        for c in ink.indices {
                            XCTAssertLessThanOrEqual(peak[c], Int(ceil(ink[c] * alpha * sqrt(2.0) / 16)), label)
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private func checkSmallDisk(_ drawing: SVGScene, label: String, alpha: Double,
                                rgba: SIMD4<Double> = [51, 153, 221, 255]) async throws -> [UInt8] {
        let metal = try await compare(drawing, label: label, replayRegions: [
            PixelRegion(x: 13, y: 21, width: 26, height: 29)
        ])
        for pixels in [try bitmapPixels(drawing, 64, 64), metal] {
            var peak = [Int](repeating: 0, count: 4)
            for y in 0..<64 {
                for x in 0..<64 {
                    let coverage = diskCoverage(radius: 15, left: abs(Double(x) - 31.5) - 0.5,
                                                bottom: abs(Double(y) - 31.5) - 0.5)
                    for c in rgba.indices {
                        let expected = Int((rgba[c] * alpha * coverage).rounded())
                        peak[c] = max(peak[c], abs(Int(pixels[4 * (64 * y + x) + c]) - expected))
                    }
                }
            }
            print(label, "peak", peak)
            for c in rgba.indices {
                XCTAssertLessThanOrEqual(peak[c], Int(ceil(rgba[c] * alpha * sqrt(2.0) / 16)), label)
            }
        }
        return metal
    }

    func testLargeCircularClipCoverage() async throws {
        // For the viewport disk, the intersections with the square have
        // offsets 150 and 200 from its center (a 3:4:5 triangle).
        let cases = [
            // Isolate the outer disk in nested-clip-path.svg at 2.5x.
            (0, 150, """
            <clipPath id="c"><circle cx="250" cy="250" r="150"/></clipPath>
            <g clip-path="url(#c)"><rect width="500" height="500"/></g>
            """),
            (50, 200, #"<rect x="50" y="50" width="400" height="400" clip-path="circle()"/>"#),
            (75, 175, #"<rect x="75" y="75" width="350" height="350" clip-path="circle() stroke-box"/>"#),
            (50, 250, #"<rect x="50" y="50" width="400" height="400" clip-path="circle() view-box"/>"#),
            (50, 250, """
            <path d="M100 50H400A250 250 0 0 1 450 100V400A250 250 0 0 1 400 450
                     H100A250 250 0 0 1 50 400V100A250 250 0 0 1 100 50Z"/>
            """)
        ]
        for (index, item) in cases.enumerated() {
            let (inset, radius, shape) = item
            let drawing = try scene("""
            <svg width="500" height="500" fill="#39d">\(shape)</svg>
            """)
            let metal = try await compare(drawing, label: "disk-clip-\(index)", replayRegions: [
                PixelRegion(x: 319, y: 57, width: 113, height: 92)
            ])
            for pixels in [try bitmapPixels(drawing, 500, 500), metal] {
                var peak = [Int](repeating: 0, count: 4)
                for y in inset..<(500 - inset) {
                    for x in inset..<(500 - inset) {
                        let area = diskCoverage(radius: Double(radius),
                                                left: abs(Double(x) - 249.5) - 0.5,
                                                bottom: abs(Double(y) - 249.5) - 0.5)
                        let i = 4 * (500 * y + x)
                        for (c, value) in [51.0, 153, 221, 255].enumerated() {
                            peak[c] = max(peak[c], abs(Int(pixels[i+c]) - Int((area * value).rounded())))
                        }
                    }
                }
                print("disk clip peak", index, peak)
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
                }
            }
        }
    }

    func testRoundedCornerFillCoverage() async throws {
        // shapes/rect/em-values and percentage-values-2, without the frame.
        for (name, height, attributes, radius) in [
            ("em", 500, #"x="1em" y="1em" width="8em" height="8em" rx="2em""#, 100),
            ("percent", 250, #"x="10%" y="10%" width="80%" height="80%" ry="20%""#, 50)
        ] {
            let drawing = try scene("""
            <svg width="500" height="\(height)" viewBox="0 0 200 \(height * 2 / 5)">
              <rect font-size="20" \(attributes) fill="#39d"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "rounded-\(name)", replayRegions: [
                PixelRegion(x: 327, y: 17, width: 145, height: height - 33)
            ])
            checkRoundedCoverage(metal, name: name, height: height, insetX: 50,
                                 insetY: height / 10, radius: radius)
        }
    }

    func testRoundedCornerClipCoverage() async throws {
        // masking/clipPath/clipPathUnits=objectBoundingBox.svg without the frame.
        // Both descriptions give a 300 x 300 clip with 50-pixel corner radii.
        var first: [UInt8]?
        for (units, attributes) in [
            ("objectBoundingBox", #"x=".2" y=".2" width=".6" height=".6" rx=".1" ry=".1""#),
            ("userSpaceOnUse", #"x="40" y="40" width="120" height="120" rx="20" ry="20""#)
        ] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <clipPath id="c" clipPathUnits="\(units)"><rect \(attributes)/></clipPath>
              <rect width="200" height="200" fill="#39d" clip-path="url(#c)"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "rounded-clip-\(units)", replayRegions: [
                PixelRegion(x: 87, y: 91, width: 89, height: 318),
                PixelRegion(x: 331, y: 79, width: 83, height: 342)
            ])
            checkRoundedCoverage(metal, name: units, height: 500, insetX: 100, insetY: 100, radius: 50)
            if let first { XCTAssertTrue(metal == first, "clip coordinate systems differ") }
            else { first = metal }
        }
    }

    private func checkRoundedCoverage(_ metal: [UInt8], name: String, height: Int,
                                      insetX: Int, insetY: Int, radius: Int) {
        // Fold all four corners onto a quarter disk. Integrate the disk
        // across each pixel, including the fully covered part of a row.
        let r = Double(radius)
        func edge(_ y: Double) -> Double { sqrt(max(0, r*r - y*y)) }
        func integral(_ x: Double) -> Double { (x * edge(x) + r*r * asin(x / r)) / 2 }
        var peak = [Int](repeating: 0, count: 4)
        for y in 0..<height {
            for x in 0..<500 {
                let u = Double(insetX + radius - 1 - min(x, 499 - x))
                let v = Double(insetY + radius - 1 - min(y, height - 1 - y))
                let area: Double
                if u >= r || v >= r { area = 0 }
                else if u < 0 || v < 0 { area = 1 }
                else {
                    let a = min(u + 1, max(u, edge(v + 1)))
                    let b = min(u + 1, max(u, edge(v)))
                    area = a - u + integral(b) - integral(a) - v * (b - a)
                }
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    let expected = Int((value * area).rounded())
                    peak[c] = max(peak[c], abs(Int(metal[4 * (500*y + x) + c]) - expected))
                }
            }
        }
        print("rounded corner peak", name, peak)
        for (c, value) in [51.0, 153, 221, 255].enumerated() {
            XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
        }
    }

    func testLargeEllipticalFillCoverage() async throws {
        try await checkEllipseCoverage(#"<ellipse cx="90" cy="100" rx="80" ry="60"/>"#,
                                       cx: 225, cy: 250, ry: 150, label: "large-ellipse")
        // rx resolves to both radii before each is clamped to half the corresponding side.
        try await checkEllipseCoverage(#"<rect x="20" y="20" width="160" height="80" rx="200"/>"#,
                                       cx: 250, cy: 150, ry: 100, label: "clamped-ellipse")
        try await checkEllipseCoverage(#"<ellipse cx="50%" cy="50%" rx="40%" ry="10%"/>"#,
                                       cx: 250, cy: 250, ry: 50, label: "flat-ellipse")
    }

    private func checkEllipseCoverage(_ shape: String, cx: Int, cy: Int, ry: Int, label: String) async throws {
        let drawing = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200" fill="#39d">\(shape)</svg>
        """)
        let metal = try await compare(drawing, label: label, replayRegions: [
            PixelRegion(x: 319, y: cy - ry + 11, width: 105, height: 98)
        ])
        let radius = Double(ry)
        // Integrate the upper edge of the ellipse over each first-quadrant
        // pixel, splitting off the part completely covered by the ellipse.
        func edge(_ y: Double) -> Double { 200 * sqrt(max(0, 1 - y * y / (radius * radius))) }
        func integral(_ x: Double) -> Double {
            let u = x / 200
            return 100 * radius * (u * sqrt(max(0, 1 - u * u)) + asin(u))
        }
        for (backend, pixels) in [try bitmapPixels(drawing, 500, 500), metal].enumerated() {
            var peak = [Int](repeating: 0, count: 4)
            for y in (cy - ry)..<(cy + ry) {
                let bottom = abs(Double(y) - (Double(cy) - 0.5)) - 0.5
                for x in (cx - 200)..<(cx + 200) {
                    let left = abs(Double(x) - (Double(cx) - 0.5)) - 0.5
                    let a = min(left + 1, max(left, edge(bottom + 1)))
                    let b = min(left + 1, max(left, edge(bottom)))
                    let area = a - left + integral(b) - integral(a) - bottom * (b - a)
                    let i = 4 * (500 * y + x)
                    for (c, value) in [51.0, 153, 221, 255].enumerated() {
                        peak[c] = max(peak[c], abs(Int(pixels[i+c]) - Int((area * value).rounded())))
                    }
                }
            }
            print(label, "peak", backend, peak)
            for (c, value) in [51.0, 153, 221, 255].enumerated() {
                XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 16)), "channel \(c)")
            }
        }
    }

    func testLargeCircularFillCoverage() async throws {
        for (index, shape) in [
            #"<circle cx="100" cy="100" r="80"/>"#,
            #"<rect x="20" y="20" width="160" height="160" rx="200" ry="80"/>"#
        ].enumerated() {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200" fill="#39d">
              \(shape)
            </svg>
            """)
            let metal = try await compare(drawing, label: "large-circle-\(index)", replayRegions: [
                PixelRegion(x: 319, y: 57, width: 113, height: 92)
            ])
            for (backend, pixels) in [try bitmapPixels(drawing, 500, 500), metal].enumerated() {
                var deficit = [Int](repeating: 0, count: 4)
                var excess = deficit
                for y in 50..<450 {
                    for x in 50..<450 {
                        let left = abs(Double(x) - 249.5) - 0.5
                        let bottom = abs(Double(y) - 249.5) - 0.5
                        let area = diskCoverage(radius: 200, left: left, bottom: bottom)
                        let i = 4 * (500 * y + x)
                        for (c, value) in [51.0, 153, 221, 255].enumerated() {
                            let delta = Int(pixels[i+c]) - Int((area * value).rounded())
                            deficit[c] = max(deficit[c], -delta)
                            excess[c] = max(excess[c], delta)
                        }
                    }
                }
                // The standard cubic bulges outward by up to 0.000273 r.
                // Metal chord error is bounded separately from that bulge.
                for (c, value) in [51.0, 153, 221, 255].enumerated() {
                    let inward = backend == 0 ? 1.0 / 16 : 1.0 / 64
                    XCTAssertLessThanOrEqual(deficit[c], Int(ceil(value * sqrt(2.0) * inward)))
                    XCTAssertLessThanOrEqual(excess[c], Int(ceil(value * sqrt(2.0) * 0.000273 * 200)))
                }
            }
        }
    }

    func testUpscaledCirclePatternCoverage() async throws {
        // Interior of tiny-pattern-upscaled.svg, without the frame and stroke.
        let drawing = try scene("""
        <svg width="150" height="100" viewBox="0 0 60 40">
          <pattern id="p" patternUnits="userSpaceOnUse" patternTransform="scale(10)" width="2" height="2">
            <circle cx="1" cy="1" r="1" fill="green"/>
          </pattern>
          <rect width="60" height="40" fill="url(#p)"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "upscaled-circle-tile", replayRegions: [
            PixelRegion(x: 33, y: 18, width: 81, height: 67)
        ])
        for pixels in [try bitmapPixels(drawing, 150, 100), metal] {
            var peak = [Int](repeating: 0, count: 4)
            for y in 0..<100 {
                for x in 0..<150 {
                    let left = abs(Double(x % 50) - 24.5) - 0.5
                    let bottom = abs(Double(y % 50) - 24.5) - 0.5
                    let area = diskCoverage(radius: 25, left: left, bottom: bottom)
                    let i = 4 * (150 * y + x)
                    for (c, value) in [0.0, 128, 0, 255].enumerated() {
                        peak[c] = max(peak[c], abs(Int(pixels[i+c]) - Int((area * value).rounded())))
                    }
                }
            }
            for (c, value) in [0.0, 128, 0, 255].enumerated() {
                XCTAssertLessThanOrEqual(peak[c], Int(ceil(value * sqrt(2.0) / 32)), "channel \(c)")
            }
        }
    }

    func testCoincidentRoundCapsCoverDiskOnce() async throws {
        // open-path-with-round.svg and its reverse. The upper right quadrant
        // is outside the fill and both straight bodies. Only the disk at
        // (375,125) contributes, even where the two semicircles overlap.
        for (index, path) in ["M150 50v80l-100 -40 100 -40",
                              "M150 50l-100 40 100 40V50", "M150 50h0"].enumerated() {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <path d="\(path)" fill="green" stroke="#39D" stroke-width="20" stroke-linecap="round"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "coincident-caps-\(index)", replayRegions: [
                PixelRegion(x: 355, y: 93, width: 53, height: 49)
            ])
            for y in 100..<125 {
                for x in 375..<400 {
                    let area = diskCoverage(radius: 25, left: Double(x - 375), bottom: Double(124 - y))
                    let i = 4 * (500 * y + x)
                    for (channel, value) in [51.0, 153, 221, 255].enumerated() {
                        let delta = abs(Int(pixels[i + channel]) - Int((area * value).rounded()))
                        // Same 1/32 px chord sagitta bound as testRoundStrokeArcCoverage.
                        let limit = Int(ceil(value * sqrt(2.0) / 32))
                        XCTAssertLessThanOrEqual(delta, limit, "path \(index) pixel (\(x),\(y)) channel \(channel)")
                    }
                }
            }
        }
    }

    func testRoundStrokeArcCoverage() async throws {
        // The three windows are wholly within exposed sweeps of the start cap
        // and the two joins of control-points-clamping-2, away from the body.
        let curve = try scene("""
        <svg width="500" height="500" viewBox="0 0 200 200">
          <path fill="none" stroke="green" stroke-linecap="round" stroke-linejoin="round"
                stroke-width="30" d="M170 30 L30.553378 99.048418
                C30.563658 99.066835 30.546308 99.280724 30.557592 99.305282 L170 170"/>
        </svg>
        """)
        let pixels = try await compare(curve, label: "round-stroke-arcs", replayRegions: [
            PixelRegion(x: 125, y: 125, width: 250, height: 250),
            PixelRegion(x: 21, y: 19, width: 456, height: 450),
            PixelRegion(x: 32, y: 208, width: 72, height: 80),
            PixelRegion(x: 387, y: 32, width: 80, height: 90)
        ])
        // The central crop crosses the outgoing straight side. Integrate
        // its lower boundary over one pixel, independently of tessellation.
        let slope = (425.0 - 248.263205) / (425.0 - 76.39398)
        let offset = 37.5 * hypot(1, slope)
        func ramp(_ t: Double) -> Double {
            let positive = max(0, t)
            return positive * positive / 2
        }
        func checkSide(_ x: Int, _ y: Int) {
            let t = 425 + (Double(x) - 425) * slope + offset - Double(y)
            let area = (ramp(t + slope) - ramp(t) - ramp(t + slope - 1) + ramp(t - 1)) / slope
            let i = 4 * (500 * y + x)
            let expected: [UInt8] = [0, UInt8((128 * area).rounded()), 0, UInt8((255 * area).rounded())]
            XCTAssertEqual(Array(pixels[i..<(i + 4)]), expected, "straight side (\(x),\(y))")
        }
        checkSide(223, 365)
        checkSide(139, 322)
        checkSide(149, 327)
        checkSide(278, 392)
        checkSide(327, 417)
        checkSide(374, 441)
        checkSide(381, 445)

        // Independently integrate horizontal slices of each ellipse over the
        // pixel. No path flattening or renderer is used for the expected RGBA.
        func check(_ bytes: [UInt8], width: Int, x: Range<Int>, y: Range<Int>,
                   cx: Double, cy: Double, rx: Double, ry: Double) {
            var peak = [Int](repeating: 0, count: 4)
            var edgeCount = 0
            for row in y {
                for col in x {
                    var sum = 0.0
                    for sample in 0..<512 {
                        let dy = (Double(row) + (Double(sample) + 0.5) / 512 - cy) / ry
                        let half = rx * sqrt(max(0, 1 - dy * dy))
                        sum += max(0, min(Double(col + 1), cx + half) - max(Double(col), cx - half))
                    }
                    let area = sum / 512
                    if area > 0 && area < 1 { edgeCount += 1 }
                    let farX = (abs(Double(col) + 0.5 - cx) + 0.5) / rx
                    let farY = (abs(Double(row) + 0.5 - cy) + 0.5) / ry
                    let interior = hypot(farX, farY) < 1 - 1 / (32 * min(rx, ry))
                    let i = (row * width + col) * 4
                    for (channel, value) in [0.0, 128, 0, 255].enumerated() {
                        let delta = abs(Int(bytes[i + channel]) - Int((value * area).rounded()))
                        if area == 0 || interior { XCTAssertEqual(delta, 0, "pixel (\(col),\(row))") }
                        peak[channel] = max(peak[channel], delta)
                    }
                }
            }
            XCTAssertGreaterThan(edgeCount, 0)
            // Maximum chord sagitta × pixel diagonal, plus byte rounding.
            for (channel, value) in [0.0, 128, 0, 255].enumerated() {
                XCTAssertLessThanOrEqual(peak[channel], Int(ceil(value * sqrt(2.0) / 32)))
            }
        }
        check(pixels, width: 500, x: 446..<464, y: 37..<113, cx: 425, cy: 75, rx: 37.5, ry: 37.5)
        check(pixels, width: 500, x: 37..<48, y: 225..<242,
              cx: 76.383445, cy: 247.621045, rx: 37.5, ry: 37.5)
        check(pixels, width: 500, x: 37..<48, y: 255..<271,
              cx: 76.39398, cy: 248.263205, rx: 37.5, ry: 37.5)

        let stretched = try scene("""
        <svg width="256" height="64">
          <path transform="scale(6 1)" d="M14 32 H28" stroke="green" stroke-width="20" stroke-linecap="round"/>
        </svg>
        """)
        let ellipse = try await compare(stretched, label: "stretched-caps")
        check(ellipse, width: 256, x: 20..<84, y: 21..<43, cx: 84, cy: 32, rx: 60, ry: 10)
        check(ellipse, width: 256, x: 168..<232, y: 21..<43, cx: 168, cy: 32, rx: 60, ry: 10)
    }

    func testArcAndIndependentPointCapCoverage() async throws {
        let drawing = try scene("""
        <svg width="256" height="256" viewBox="32 40 64 64">
          <path d="M44 74 Q54 64 64 64 V94 M84 52 h0" fill="none" stroke="red"
                stroke-width="16" stroke-linejoin="arcs" stroke-linecap="square" opacity=".5"/>
        </svg>
        """)
        let metal = try await compare(drawing, label: "arc-and-square")
        // The quadratic ends with radius 20 at (64,64). Its outer offset
        // continues on the radius-28 circle about (64,84) until x = 72.
        for pixels in [try bitmapPixels(drawing, 256, 256), metal] {
            func check(_ x: Int, _ y: Int, _ inside: Bool) {
                let i = 4 * (256 * y + x)
                XCTAssertEqual(Array(pixels[i..<(i + 4)]), inside ? [128, 0, 0, 128] : [0, 0, 0, 0],
                               "pixel (\(x),\(y))")
            }
            for x in 130..<159 {
                for y in 56..<88 {
                    let radius = hypot(Double(x) + 0.5 - 128, Double(y) + 0.5 - 176)
                    if abs(radius - 112) > 1 { check(x, y, radius < 112) }
                }
            }
            for x in 172..<244 {
                for y in 12..<84 { check(x, y, (176..<240).contains(x) && (16..<80).contains(y)) }
            }
        }
    }

    func testArcLineJoinsAgainstExplicitCircularGeometry() async throws {
        let cases = [
            ("line-and-curve", "M44 74 Q54 64 64 64 V104", 4.0,
             "M64 64 V56 A28 28 0 0 1 72 57.167184270003 V64 Z", ""),
            ("intersecting-circles", "M44 74 Q54 64 64 64 Q64 74 54 84", 4.0,
             "M64 64 V56 A28 28 0 0 1 71.088007490635 56.911992509365 A28 28 0 0 1 72 64 Z", ""),
            ("adjusted-circles", "M44 54 Q54 64 64 64 Q64 74 74 84", 4.0,
             "M64 64 V56 A19.313708498985 19.313708498985 0 0 0 77.656854249492 50.343145750508"
                + " A19.313708498985 19.313708498985 0 0 0 72 64 Z", ""),
            ("contained-circle", "M40 76 Q52 64 64 64 Q64 74 84 84", 4.0,
             "M64 64 V56 A29.420577856662 29.420577856662 0 0 1 78.898415872068 60.051155200188"
                + " A4.579422143338 4.579422143338 0 0 0 72 64 Z", ""),
            ("clipped-circles", "M44 54 Q54 64 64 64 Q64 74 74 84", 1.25,
             "M64 64 V56 A19.313708498985 19.313708498985 0 0 0 77.656854249492 50.343145750508"
                + " A19.313708498985 19.313708498985 0 0 0 72 64 Z", "url(#limit)"),
            ("clipped-lines", "M28 64 H64 V100", 1.25,
             "M64 64 V56 H70.142135623731 L72 57.857864376269 V64 Z", ""),
        ]
        for (label, path, limit, patch, clip) in cases {
            let common = """
            <clipPath id="limit"><path d="M0 0 H14.142135623731 L128 113.857864376269 V128 H0 Z"/></clipPath>
            """
            func svg(_ join: String, _ extra: String = "") throws -> SVGScene {
                try scene("""
                <svg width="256" height="256" viewBox="0 0 128 128">\(common)
                  <g opacity=".5">
                    <path d="\(path)" fill="none" stroke="green" stroke-width="16"
                          stroke-linejoin="\(join)" stroke-miterlimit="\(limit)"/>
                    \(extra)
                  </g>
                </svg>
                """)
            }
            let actual = try svg("arcs")
            let reference = try svg("bevel", "<path fill='green' d='\(patch)' clip-path='\(clip.isEmpty ? "none" : clip)'/>")
            let metal = try await compare(actual, label: label, tolerance: 0.15)
            let expectedMetal = try await compare(reference, label: label + "-control", tolerance: 0.15)
            for (rendered, expected) in [(metal, expectedMetal), (try bitmapPixels(actual, 256, 256), try bitmapPixels(reference, 256, 256))] {
                let differences = zip(rendered, expected).map { abs(Int($0.0) - Int($0.1)) }
                XCTAssertLessThan(Double(differences.reduce(0, +)) / Double(rendered.count), 0.02, label)
                XCTAssertLessThan(differences.filter { $0 > 32 }.count, 120, label)
                if label == "adjusted-circles" || label == "clipped-circles" {
                    let alpha = Int(rendered[(110 * 256 + 146) * 4 + 3])
                    XCTAssertEqual(alpha, label == "adjusted-circles" ? 128 : 0, accuracy: 1, label)
                }
            }
        }
    }

    func testBlendingBackdropAndIsolation() async throws {
        let s = try scene("""
          <svg width="96" height="64">
            <style>.mix { mix-blend-mode: multiply }</style>
            <rect width="96" height="64" fill="red" fill-opacity=".5"/>
            <g><rect class="mix" width="32" height="64" fill="blue" fill-opacity=".5"/></g>
            <g style="isolation:isolate">
              <rect class="mix" x="32" width="32" height="64" fill="blue" fill-opacity=".5"/>
            </g>
            <g opacity=".5">
              <rect class="mix" x="64" width="32" height="64" fill="blue"/>
            </g>
          </svg>
          """)
        let pixels = try await compare(s, label: "blend-backdrop")
        // Only the first blue rectangle sees red when computing the product.
        for (x, blue) in [(28, 64), (48, 128), (68, 128)] {
            let i = (32 * 96 + x) * 4
            for (channel, value) in [64, 0, blue, 191].enumerated() {
                XCTAssertEqual(Int(pixels[i + channel]), value, accuracy: 2)
            }
        }
    }

    func testMaskedGroupBlendsAfterEffects() async throws {
        let s = try scene("""
          <svg width="64" height="64">
            <mask id="m"><rect width="48" height="64" fill="white" fill-opacity=".5"/></mask>
            <rect width="64" height="64" fill="red"/>
            <g style="mix-blend-mode:screen" mask="url(#m)" opacity=".5">
              <rect width="64" height="64" fill="blue"/>
              <rect width="32" height="64" fill="lime"/>
            </g>
          </svg>
          """)
        let pixels = try await compare(s, label: "blend-mask")
        for (x, green, blue) in [(20, 64, 0), (40, 0, 64), (56, 0, 0)] {
            let i = (32 * 64 + x) * 4
            for (channel, value) in [255, green, blue, 255].enumerated() {
                XCTAssertEqual(Int(pixels[i + channel]), value, accuracy: 2)
            }
        }
    }
}

extension ComparisonTests {
    func testBurnAndDodgeChannels() async throws {
        let s = try scene("""
          <svg width="64" height="32">
            <rect width="64" height="32" fill="#008000"/>
            <rect width="32" height="32" fill="yellow" style="mix-blend-mode:color-burn"/>
            <rect x="32" width="32" height="32" fill="yellow" fill-opacity=".5" style="mix-blend-mode:color-dodge"/>
          </svg>
          """)
        let renderer = try MVGRenderer()
        let compiled = try await renderer.compile(SVGRecorder.record(s))
        let region = try PixelRegion(x: 16, y: 15, width: 32, height: 1)
        let output = try await renderer.render(compiled, request: RenderRequest(pageToPixels: .identity, region: region))
        var row = [UInt8](repeating: 0, count: 32 * 4)
        row.withUnsafeMutableBytes {
            output.texture.getBytes($0.baseAddress!, bytesPerRow: $0.count,
                                    from: MTLRegionMake2D(0, 0, 32, 1), mipmapLevel: 0)
        }
        let exportPixels = try bitmapPixels(s, 64, 32)
        for (x, green) in [(0, 128), (31, 192)] {
            for (c, value) in [0, green, 0, 255].enumerated() {
                XCTAssertEqual(Int(row[x * 4 + c]), value, accuracy: 1)
                XCTAssertEqual(Int(exportPixels[(15 * 64 + 16 + x) * 4 + c]), value, accuracy: 1)
            }
        }
    }

    func testDodgeUsesPremultipliedSourceOverInAnIsolatedLayer() async throws {
        let s = try scene("""
          <svg width="64" height="32">
            <rect width="64" height="32" fill="blue"/>
            <g style="isolation:isolate" transform="translate(7 3)">
              <rect width="32" height="20" fill="#008000" fill-opacity=".5"/>
              <rect x="5" width="38" height="20" fill="yellow" opacity=".5" style="mix-blend-mode:color-dodge"/>
            </g>
          </svg>
          """)
        let pixels = try await compare(s, label: "dodge-isolated", tolerance: 1)
        // The isolated overlap is (64,160,0,191) before drawing over blue.
        for (x, rgba) in [(9, [0, 64, 127, 255]), (24, [64, 160, 64, 255]),
                          (45, [128, 128, 127, 255]), (56, [0, 0, 255, 255])] {
            let i = (12 * 64 + x) * 4
            for (channel, value) in rgba.enumerated() {
                XCTAssertEqual(Int(pixels[i + channel]), value, accuracy: 2)
            }
        }
    }
}

extension ComparisonTests {
    func testTextPathStrokeWithoutGlyphs() async throws {
        // Isolate the visible guide curve from shaping and glyph coverage.
        let s = try scene("""
          <svg width="500" height="500" viewBox="0 0 200 200">
            <path d="M20 100C35 135 85 135 100 100C115 65 165 65 180 100" fill="none" stroke="gray"/>
          </svg>
          """)
        let pixels = try await compare(s, label: "text-path-guide", tolerance: 0.5)
        // The two cubic midpoints are at (60,126.25) and (140,73.75).
        for (x, y) in [(150,315), (350,184)] {
            XCTAssertGreaterThan(pixels[(y * 500 + x) * 4 + 3], 200)
        }
    }
}

extension ComparisonTests {
    func testVerticalMixedPath() async throws {
        let s = try scene("""
        <svg width="320" height="240">
          <text x="55" y="20" writing-mode="tb" font-size="32">漢字Text</text>
          <text writing-mode="vertical-rl" font-size="32" text-decoration="underline">
            <textPath path="M100 100Q175 200 290 80">日本ABC</textPath>
          </text>
        </svg>
        """)
        let pixels = try await compare(s, label: "vertical-mixed")
        for range in [0..<90, 90..<320] {
            XCTAssertTrue((0..<240).contains { y in
                range.contains { x in pixels[(y * 320 + x) * 4 + 3] > 128 }
            })
        }
    }
}

extension ComparisonTests {
    func testStretchWarpAndTileReplay() async throws {
        func letter(_ method: String) throws -> SVGScene {
            try scene("""
            <svg width="360" height="240">
              <text font-family="Helvetica" font-size="90" text-anchor="middle"><textPath
                path="M40 220Q180 -20 320 220" method="\(method)" startOffset="50%">H</textPath></text>
            </svg>
            """)
        }
        let bent = try await compare(letter("stretch"), label: "stretch", tolerance: 0.8)
        let rigid = try bitmapPixels(letter("align"), 360, 240)
        func outerInk(_ pixels: [UInt8], _ columns: Range<Int>) -> Int {
            var count = 0
            for y in 25..<80 {
                for x in columns where pixels[(y * 360 + x) * 4 + 3] > 128 { count += 1 }
            }
            return count
        }
        // Both stems fan out beyond the rigid advance box. Check each
        // independently so a translation cannot satisfy the regression.
        let reference = try bitmapPixels(letter("stretch"), 360, 240)
        for columns in [115..<142, 218..<245] {
            XCTAssertEqual(outerInk(rigid, columns), 0)
            let expected = outerInk(reference, columns)
            XCTAssertGreaterThan(expected, 0)
            XCTAssertEqual(outerInk(bent, columns), expected, accuracy: 3)
        }
    }
}

extension ComparisonTests {
    func testLegacyVerticalSpanOffsetAndRotation() async throws {
        let s = try scene("""
        <svg width="320" height="240">
          <g writing-mode="tb-rl" font-family="Helvetica" font-size="36">
            <text x="240" y="45" rotate="-45" text-decoration="underline">H<tspan
              dx="-120" y="45">H</tspan></text>
          </g>
        </svg>
        """)
        let pixels = try await compare(s, label: "vertical-legacy")
        for x in [120, 240] {
            XCTAssertTrue((40..<90).contains { y in
                (x-20..<x+30).contains { col in pixels[(y * 320 + col) * 4 + 3] > 128 }
            })
        }
    }

    func testVerticalRTLSpanKeepsChunkAnchor() async throws {
        let width = 160, height = 200
        let actual = try scene("""
        <svg width="\(width)" height="\(height)" font-family="Helvetica" font-size="32">
          <text writing-mode="vertical-rl" x="100" y="70">A<tspan direction="rtl" fill="red">B</tspan><tspan
            y="150" direction="rtl" fill="blue">C</tspan></text>
        </svg>
        """)
        let source = TextIndexMap("AC")
        let fonts = try HBSystemFonts.shared.fonts(for: "AC", families: ["Helvetica"])
        let measured = try fonts.shape(source.range(0..<2, in: .utf8), request: FontRequest(
            descriptor: .init(families: ["Helvetica"]), size: 32, style: .normal, language: nil,
            script: nil, features: FontFeatures(["kern": 0]), orientation: .horizontal))
        let advances = measured.runs.flatMap(\.glyphs).map(\.advance)
        guard advances.count == 2 else { return XCTFail("Expected two Helvetica glyphs") }
        let expected = try scene("""
        <svg width="\(width)" height="\(height)" font-family="Helvetica" font-size="32" writing-mode="vertical-rl">
          <text x="100" y="70">A</text>
          <text x="100" y="\(70 + advances[0].x)" fill="red">B</text>
          <text x="100" y="\(150 - advances[1].x)" fill="blue">C</text>
        </svg>
        """)
        XCTAssertEqual(try bitmapPixels(actual, width, height), try bitmapPixels(expected, width, height))
        let actualMetal = try await compare(actual, label: "vertical-rtl-chunk")
        let expectedMetal = try await compare(expected, label: "vertical-rtl-explicit")
        XCTAssertEqual(actualMetal, expectedMetal)
    }

    func testTextViewportUnitsMatchExplicitPixelsInNestedSVG() async throws {
        func drawing(_ body: String) throws -> SVGScene {
            try scene("""
            <svg width="400" height="240" font-family="Helvetica" font-size="12">
              <svg x="20" y="10" width="200" height="120" viewBox="0 0 100 60">\(body)</svg>
            </svg>
            """)
        }
        let actual = try drawing("""
        <rect writing-mode="vertical-rl" x="30vi" y="5vb" width="5vb" height="10vi" fill="green"/>
        <text writing-mode="vertical-rl" x="10vi" y="25%" dx="2vb" dy="5vh"
          textLength="calc(25% + 10vi)" lengthAdjust="spacingAndGlyphs">AB</text>
        <text fill="blue"><textPath path="M10 50H90" startOffset="calc(50% + 5vi)">C</textPath></text>
        """)
        // Viewport units use 400 × 240. Percentages use the 100 × 60 viewBox
        // for text placement and the 80-unit guide for the path offset.
        let expected = try drawing("""
        <rect x="72" y="20" width="20" height="24" fill="green"/>
        <text writing-mode="vertical-rl" x="32" y="27" textLength="39" lengthAdjust="spacingAndGlyphs">AB</text>
        <text fill="blue"><textPath path="M10 50H90" startOffset="60">C</textPath></text>
        """)
        XCTAssertEqual(try bitmapPixels(actual, 400, 240), try bitmapPixels(expected, 400, 240))
        let actualMetal = try await compare(actual, label: "text-viewport-units")
        let expectedMetal = try await compare(expected, label: "text-viewport-explicit")
        XCTAssertEqual(actualMetal, expectedMetal)
    }
}

extension ComparisonTests {
    func testFloodSourceBlendAndTileReplay() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feFlood flood-color="#00f" flood-opacity=".5"/>
            <feBlend in2="SourceGraphic"/>
          </filter>
          <rect x="32" y="16" width="32" height="32" fill="red" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "flood-source", tolerance: 0.8)
        for (x, expected) in [(16, [0, 0, 128, 128]), (48, [187, 0, 188, 255])] {
            for i in 0..<4 {
                XCTAssertEqual(Int(pixels[(32 * 96 + x) * 4 + i]), expected[i], accuracy: 1)
            }
        }
    }
}

extension ComparisonTests {
    func testFilterInterpolationAndPartialAlpha() async throws {
        for (attribute, expected) in [("", 167), ("color-interpolation-filters='sRGB'", 192),
                                      ("style='color-interpolation-filters:linearRGB'", 167)] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" \(attribute)>
                <feFlood flood-color="#808080"/>
                <feBlend mode="screen" in2="SourceGraphic"/>
              </filter>
              <rect x="16" y="16" width="64" height="32" fill="#808080" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "screen-\(expected)", tolerance: 0.8)
            XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48)]), expected, accuracy: 1)
        }
        let translucent = try scene("""
        <svg width="96" height="64">
          <filter id="f" color-interpolation-filters="sRGB">
            <feFlood flood-color="blue" flood-opacity=".5"/>
            <feBlend in2="SourceGraphic" style="color-interpolation-filters:linearRGB"/>
          </filter>
          <rect x="16" y="16" width="64" height="32" fill="red" fill-opacity=".5" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(translucent, label: "linear-alpha", tolerance: 0.8)
        // Straight linear RGB (1/3, 0, 2/3), encoded then premultiplied by 0.75.
        for (i, value) in [117, 0, 160, 192].enumerated() {
            XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + i]), value, accuracy: 2)
        }
    }
}

extension ComparisonTests {
    func testMatrixInterpolationAndLinearOutput() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        // Scaling straight white by 0.25 and adding 0.25 before applying alpha gives 94 in linear mode,
        // 64 in encoded mode. A premultiplied matrix would give a different result.
        for (attributes, byte, wide) in [("", 94, 0.25), ("color-interpolation-filters='sRGB'", 64, 0.10702)] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" \(attributes)>
                <feColorMatrix values=".25 0 0 0 .25  0 .25 0 0 .25  0 0 .25 0 .25  0 0 0 1 0"/>
              </filter>
              <rect x="16" y="16" width="64" height="32" fill="white" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "matrix-\(byte)", tolerance: 1)
            let i = 4 * (32 * 96 + 48)
            XCTAssertEqual(Int(pixels[i]), byte, accuracy: 1)
            XCTAssertEqual(Int(pixels[i + 3]), 128, accuracy: 1)
            let page = try await renderer.compile(SVGRecorder.record(s))
            let tile = try await renderer.render(page, request: request)
            XCTAssertEqual(tile.texture.pixelFormat, .rgba16Float)
            var sample = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &sample) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(sample.x), wide, accuracy: 0.001)
            XCTAssertEqual(Double(sample.w), 0.5, accuracy: 0.001)
        }
    }
}

extension ComparisonTests {
    func testGaussianInterpolationAndFloatingReplay() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        // At the black side of a step edge, the positive half of a sigma-2
        // kernel contributes ~40%. sRGB and linear filtering must differ.
        for (filter, attributes, expected, wide) in [
            ("url(#b)", "", 170, 0.400),
            ("url(#b)", "color-interpolation-filters='sRGB'", 102, 0.133),
            ("blur(2px)", "", 102, 0.133)
        ] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="b" \(attributes)><feGaussianBlur stdDeviation="2"/></filter>
              <g filter="\(filter)">
                <rect x="8" y="8" width="40" height="48" fill="black"/>
                <rect x="48" y="8" width="40" height="48" fill="white"/>
              </g>
            </svg>
            """)
            let pixels = try await compare(s, label: "gaussian-\(filter)-\(expected)", tolerance: 0.8)
            let index = 4 * (32 * 96 + 47)
            XCTAssertEqual(Int(pixels[index]), expected, accuracy: 1)
            XCTAssertEqual(pixels[index + 3], 255)
            let page = try await renderer.compile(SVGRecorder.record(s))
            let tile = try await renderer.render(page, request: request)
            var sample = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &sample) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(23, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(sample.x), wide, accuracy: 0.002)
            XCTAssertEqual(Double(sample.w), 1, accuracy: 0.001)
        }
    }
}

extension ComparisonTests {
    func testCSSFilterOrderAndWideClamping() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        // White doubled then halved is 50% sRGB after intermediate clipping.
        // Reversing the order yields white. Opacity applies to alpha only.
        for (filter, byte, linear) in [
            ("brightness(2) brightness(.5)", 64, 0.107),
            ("brightness(.5) brightness(2)", 128, 0.5)
        ] {
            let s = try scene("""
            <svg width="96" height="64">
              <rect x="10" y="10" width="76" height="44" fill="white"
                    filter="\(filter) blur(1px) opacity(50%)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: filter, tolerance: 1)
            let index = 4 * (32 * 96 + 48)
            XCTAssertEqual(Int(pixels[index]), byte, accuracy: 1)
            XCTAssertEqual(Int(pixels[index + 3]), 128, accuracy: 1)
            let page = try await renderer.compile(SVGRecorder.record(s))
            let tile = try await renderer.render(page, request: request)
            var sample = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &sample) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(sample.x), linear, accuracy: 0.002)
            XCTAssertEqual(Double(sample.w), 0.5, accuracy: 0.001)
        }
    }
}

extension ComparisonTests {
    func testDropShadowReusesEachInput() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <rect x="28" y="24" width="12" height="16" fill="red"
                filter="drop-shadow(blue 8 0) drop-shadow(20 0 rgba(0, 255, 0, .5))"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "shadow-chain", tolerance: 0.5)
        func sample(_ x: Int) -> [UInt8] {
            let i = 4 * (32 * 96 + x)
            return Array(pixels[i..<i+4])
        }
        XCTAssertEqual(sample(37), [255, 0, 0, 255]) // original over blue
        XCTAssertEqual(sample(44), [0, 0, 255, 255])
        XCTAssertEqual(sample(64), [0, 128, 0, 128]) // green cast by blue
        XCTAssertEqual(sample(69), [0, 0, 0, 0])

        let renderer = try MVGRenderer()
        let page = try await renderer.compile(SVGRecorder.record(s))
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        let tile = try await renderer.render(page, request: request)
        var wide = SIMD4<Float16>.zero
        withUnsafeMutableBytes(of: &wide) {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(40, 16, 1, 1), mipmapLevel: 0)
        }
        XCTAssertEqual(Double(wide.y), 0.5, accuracy: 0.002)
        XCTAssertEqual(Double(wide.w), 0.5, accuracy: 0.002)
    }
}

extension ComparisonTests {
    func testRepeatedAndMixedFilterReferences() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="shift" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feOffset in="SourceGraphic" dx="8"/>
          </filter>
          <rect x="16" y="16" width="12" height="32" fill="red" opacity=".5"
                filter="invert() url(#shift) url(#shift) opacity(.5)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "repeat-reference", tolerance: 0.5)
        func sample(_ x: Int) -> [UInt8] {
            let i = 4 * (32 * 96 + x)
            return Array(pixels[i..<i+4])
        }
        XCTAssertEqual(sample(20), [0, 0, 0, 0])
        XCTAssertEqual(sample(28), [0, 0, 0, 0])
        XCTAssertEqual(sample(40), [0, 64, 64, 64])

        let blur = try scene("""
        <svg width="96" height="64">
          <filter id="b"><feGaussianBlur stdDeviation="2"/></filter>
          <rect x="12" y="12" width="72" height="40" fill="seagreen" filter="url(#b) grayscale()"/>
        </svg>
        """)
        // CSS grayscale operates on encoded sRGB, even after a linear SVG blur.
        let output = try await compare(blur, label: "url-grayscale", tolerance: 1)
        let i = 4 * (32 * 96 + 48)
        for c in 0..<3 { XCTAssertEqual(Int(output[i + c]), 116, accuracy: 1) }
        XCTAssertEqual(output[i + 3], 255)
    }

    func testFilterStageClippingAndSourceReplacement() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="crop" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="64">
            <feOffset dx="8"/>
          </filter>
          <filter id="back" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feOffset dx="-8"/>
          </filter>
          <filter id="solid" x="0" y="0" width="1" height="1"><feFlood flood-color="blue"/></filter>
          <rect x="24" y="16" width="32" height="32" fill="red" filter="url(#crop) url(#back)"/>
          <rect x="60" y="16" width="12" height="32" fill="red" filter="opacity(0) url(#solid) invert()"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "per-url-region", tolerance: 0.5)
        func sample(_ x: Int) -> [UInt8] {
            let i = 4 * (32 * 96 + x)
            return Array(pixels[i..<i+4])
        }
        XCTAssertEqual(sample(28), [255, 0, 0, 255])
        XCTAssertEqual(sample(36), [0, 0, 0, 0])
        XCTAssertEqual(sample(65), [255, 255, 0, 255])
    }
}

extension ComparisonTests {
    func testSVGShadowInterpolationAndFloatingReplay() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        // Half-opaque red over its half-opaque blue shadow. At zero offset
        // the foreground contributes 1/2 and the backdrop contributes 1/4.
        for (attribute, expected, red, blue) in [
            ("", [160, 0, 117, 192], 0.5, 0.25),
            ("color-interpolation-filters='sRGB'", [128, 0, 64, 192], 0.3015, 0.0681)
        ] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" \(attribute)>
                <feDropShadow dx="0" dy="0" stdDeviation="0" flood-color="blue"/>
              </filter>
              <rect x="18" y="12" width="60" height="40" fill="red" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "svg-shadow-\(red)", tolerance: 1)
            for (channel, value) in expected.enumerated() {
                XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + channel]), value, accuracy: 2)
            }
            let page = try await renderer.compile(SVGRecorder.record(s))
            let tile = try await renderer.render(page, request: request)
            var wide = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &wide) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(wide.x), red, accuracy: 0.002)
            XCTAssertEqual(Double(wide.z), blue, accuracy: 0.002)
            XCTAssertEqual(Double(wide.w), 0.75, accuracy: 0.002)
        }
    }

    func testSVGShadowTintAndClip() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <style>feDropShadow { flood-color: rgba(0, 128, 255, .5); flood-opacity: .5 }</style>
          <filter id="f" filterUnits="userSpaceOnUse" x="12" y="8" width="44" height="48">
            <feDropShadow dx="12" dy="0" stdDeviation="0" result="shadow"/>
            <feOffset in="shadow"/>
          </filter>
          <rect x="24" y="16" width="24" height="32" fill="red" fill-opacity=".5" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "shadow-opacity", tolerance: 0.6)
        for (channel, value) in [0, 16, 32, 32].enumerated() {
            XCTAssertEqual(Int(pixels[4 * (32 * 96 + 53) + channel]), value, accuracy: 1)
        }
        XCTAssertEqual(pixels[4 * (32 * 96 + 58) + 3], 0)
    }
}

extension ComparisonTests {
    func testCompositePremultipliedChannels() async throws {
        for (op, expected) in [
            ("over", [128, 0, 32, 160]), ("in", [32, 0, 0, 32]), ("out", [96, 0, 0, 96]),
            ("atop", [32, 0, 32, 64]), ("xor", [96, 0, 32, 128]), ("arithmetic", [64, 0, 0, 64])
        ] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" color-interpolation-filters="sRGB">
                <feFlood flood-color="blue" flood-opacity=".25" result="b"/>
                <feFlood flood-color="green"/>
                <feComposite in="SourceGraphic" in2="b" operator="\(op)" k2="1" k3="-1"/>
              </filter>
              <rect width="96" height="64" fill="red" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "composite-\(op)", tolerance: 1)
            for (i, value) in expected.enumerated() {
                XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + i]), value, accuracy: 2, op)
            }
        }
    }

    func testCompositeConstantClippedBeforeOffset() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feComposite in="SourceAlpha" in2="SourceGraphic" operator="arithmetic"
                         k4=".25" x="20" y="12" width="36" height="16"/>
            <feOffset dx="8"/>
          </filter>
          <rect width="8" height="8" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "composite-clip", tolerance: 1)
        for i in 0..<4 {
            XCTAssertEqual(Int(pixels[4 * (18 * 96 + 32) + i]), 64, accuracy: 1)
        }
        XCTAssertEqual(pixels[4 * (18 * 96 + 24) + 3], 0)
        XCTAssertEqual(pixels[4 * (40 * 96 + 32) + 3], 0)
    }

    func testCompositeAlphaAndFloatingReplay() async throws {
        let renderer = try MVGRenderer()
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        for (front, back, red) in [("SourceAlpha", "SourceGraphic", 0.25), ("SourceGraphic", "SourceAlpha", 0.5)] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f"><feComposite in="\(front)" in2="\(back)"/></filter>
              <rect width="96" height="64" fill="red" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            _ = try await compare(s, label: "composite-\(front)", tolerance: 1)
            let page = try await renderer.compile(SVGRecorder.record(s))
            let tile = try await renderer.render(page, request: request)
            var wide = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &wide) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(wide.x), red, accuracy: 0.002)
            XCTAssertEqual(Double(wide.w), 0.75, accuracy: 0.002)
        }
    }
}

extension ComparisonTests {
    func testGradientAlphaTransferThresholds() async throws {
        let drawing = try scene("""
        <svg width="384" height="12">
          <linearGradient id="g">
            <stop stop-color="red" stop-opacity="0"/>
            <stop offset="1" stop-color="red"/>
          </linearGradient>
          <filter id="f" x="0" y="0" width="1" height="1">
            <feComponentTransfer>
              <feFuncA type="discrete" tableValues="0 .4 1"/>
            </feComponentTransfer>
          </filter>
          <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
        </svg>
        """)
        let bytes = try await compare(drawing, label: "gradient-alpha-transfer")
        var mismatches = 0
        for i in 0..<(384 * 12) {
            let alpha: UInt8 = [0, 102, 255][(i % 384) / 128]
            if !bytes[4*i..<4*i+4].elementsEqual([alpha, 0, 0, alpha]) { mismatches += 1 }
        }
        XCTAssertEqual(mismatches, 0)
    }

    func testArithmeticFloatingIntermediateKeepsLinearRGB() async throws {
        let drawing = try scene("""
        <svg width="32" height="16">
          <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="linearRGB">
            <feComposite operator="arithmetic" in="SourceGraphic" in2="SourceAlpha"
                         k2="2" k4="-.125" result="first"/>
            <feComposite operator="arithmetic" in="first" in2="SourceAlpha" k2="1.5"/>
          </filter>
          <rect width="32" height="16" fill="#608090" filter="url(#f)"/>
        </svg>
        """)
        let bytes = try await compare(drawing, label: "arithmetic-linear")
        var expected = [Int]()
        for code in [96.0, 128.0, 144.0] {
            let linear = pow((code / 255 + 0.055) / 1.055, 2.4)
            let result = 1.5 * (2 * linear - 0.125)
            expected.append(Int(((1.055 * pow(result, 1 / 2.4) - 0.055) * 255).rounded()))
        }
        expected.append(255)
        var peak = 0
        for (i, byte) in bytes.enumerated() {
            peak = max(peak, abs(Int(byte) - expected[i % 4]))
        }
        XCTAssertLessThanOrEqual(peak, 1)
    }

    func testPorterDuffFeedingArithmeticPrecision() async throws {
        for op in ["over", "in", "out", "atop", "xor"] {
            for reversed in [false, true] {
                let inputs = reversed ? #"in="half" in2="SourceGraphic""# : #"in="SourceGraphic" in2="half""#
                let drawing = try scene("""
                <svg width="384" height="12">
                  <linearGradient id="g">
                    <stop stop-color="red" stop-opacity="0"/>
                    <stop offset="1" stop-color="red"/>
                  </linearGradient>
                  <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="sRGB">
                    <feFlood flood-color="blue" flood-opacity=".5" result="half"/>
                    <feComposite \(inputs) operator="\(op)" result="mixed"/>
                    <feComposite operator="arithmetic" in="mixed" in2="SourceAlpha" k2="4" k4="-.25"/>
                  </filter>
                  <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
                </svg>
                """)
                let label = "porter-duff-\(op)-\(reversed)"
                let bytes = try await compare(drawing, label: label)
                var peak = [0, 0, 0, 0]
                func gain(_ v: Double) -> Int { Int((255 * min(1, max(0, 4*v - 0.25))).rounded()) }
                for x in 0..<384 {
                    let t = (Double(x) + 0.5) / 384
                    let a = reversed ? 0.5 : t, b = reversed ? t : 0.5
                    let (front, back) = porterDuffWeights(op, a, b)
                    let red = gain(reversed ? back : front)
                    let blue = gain(reversed ? front : back)
                    let expected = [red, 0, blue, gain(front + back)]
                    for y in 0..<12 {
                        for c in 0..<4 {
                            peak[c] = max(peak[c], abs(Int(bytes[4 * (y * 384 + x) + c]) - expected[c]))
                        }
                    }
                }
                print("\(label) peak=\(peak)")
                XCTAssertEqual(peak, [0, 0, 0, 0], label)
            }
        }
    }

    func testClipUnionOccludesMatchingFills() async throws {
        func draw(_ bottom: String, _ label: String, width: Int = 96,
                  extra: String = "", clip: String = "both") async throws -> [UInt8] {
            let s = try scene("""
            <svg width="96" height="64">
              <defs>
                <circle id="disk" cx="50" cy="32" r="25"/>
                <circle id="other" cx="30" cy="32" r="25"/>
                <clipPath id="first"><use href="#disk"/></clipPath>
                <clipPath id="second"><use href="#other"/></clipPath>
                <clipPath id="both"><use href="#other" clip-path="url(#first)"/>
                  <rect x="4" y="4" width="10" height="12"/></clipPath>
              </defs>
              \(bottom)
              <rect width="\(width)" height="64" fill="blue" clip-path="url(#\(clip))" \(extra)/>
            </svg>
            """)
            return try await compare(s, label: label, replayRegions: [
                try PixelRegion(x: 5, y: 7, width: 76, height: 49)
            ])
        }
        let lower = ##"<use href="#disk" fill="red" clip-path="url(#second)"/>"##
        let only = try await draw("", "clip-union-only")
        let both = try await draw(lower, "clip-union-over")
        XCTAssertTrue(both == only)
        func red(_ bytes: [UInt8], _ x: Int) -> UInt8 { bytes[4 * (96 * 32 + x)] }
        XCTAssertEqual(both[4 * (96 * 32 + 40) + 2], 255)
        let narrow = try await draw(lower, "clip-narrow", width: 38)
        XCTAssertEqual(red(narrow, 45), 255)
        let partial = try await draw(lower, "clip-partial", extra: "fill-opacity='.5'")
        XCTAssertGreaterThan(red(partial, 40), 0)
        let shifted = try await draw(lower, "clip-shifted", extra: "transform='translate(10 0)'")
        XCTAssertEqual(red(shifted, 28), 255)
        let different = try await draw(#"<circle cx="50" cy="32" r="25" fill="red"/>"#,
                                       "clip-different", clip: "second")
        XCTAssertEqual(red(different, 65), 255)
    }

    func testCoincidentOpaqueStrokes() async throws {
        func render(_ body: String, _ label: String) async throws -> [UInt8] {
            let drawing = try scene("""
            <svg width="96" height="64" fill="none" stroke-width="3">
              \(body)
            </svg>
            """)
            return try await compare(drawing, label: label,
                                     replayRegions: [try PixelRegion(x: 7, y: 5, width: 83, height: 54)])
        }
        let red = #"<path stroke="red" d="M8 16H48H88 M8 48Q28 24 48 48 Q68 24 88 48"/>"#
        let black = #"<path stroke="black" d="M8 16H48 88 M8 48Q28 24 48 48 68 24 88 48"/>"#
        let pair = try await render(red + black, "coincident-pair")
        let single = try await render(black, "coincident-single")
        XCTAssertTrue(pair == single)
        func pixel(_ bytes: [UInt8], _ y: Int) -> [UInt8] {
            let i = 4 * (96 * y + 24)
            return Array(bytes[i..<(i + 4)])
        }
        XCTAssertEqual(pixel(pair, 14), [0, 0, 0, 128])
        let twice = try await render(black + black, "coincident-same-ink")
        XCTAssertGreaterThan(pixel(twice, 14)[3], pixel(single, 14)[3])
        for (attribute, row) in [("stroke-opacity='.5'", 15), ("transform='translate(0 3)'", 15),
                                 ("stroke-width='1'", 14), ("stroke-dasharray='10 20'", 15),
                                 ("opacity='.5'", 15)] {
            let top = black.replacingOccurrences(of: "<path ", with: "<path \(attribute) ")
            let result = try await render(red + top, "distinct-\(attribute.prefix(8))")
            XCTAssertGreaterThan(pixel(result, row)[0], 0, attribute)
        }
    }

    func testLinearNormalFloodPrecision() async throws {
        for frontIsFlood in [false, true] {
            for (front, back) in [(0.999, 1.0), (0.5, 0.5), (0.25, 0.999)] {
                let inputs = frontIsFlood ? #"in="green" in2="SourceGraphic""# : #"in="SourceGraphic" in2="green""#
                let drawing = try scene("""
                <svg width="64" height="24">
                  <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="linearRGB">
                    <feFlood flood-color="lime" flood-opacity="\(frontIsFlood ? front : back)" result="green"/>
                    <feBlend \(inputs) mode="normal"/>
                  </filter>
                  <rect width="64" height="24" fill="blue" fill-opacity="\(frontIsFlood ? back : front)" filter="url(#f)"/>
                </svg>
                """)
                let label = "linear-normal-\(frontIsFlood)-\(front)-\(back)"
                let pixels = try await compare(drawing, label: label,
                                               replayRegions: [try PixelRegion(x: 7, y: 3, width: 49, height: 19)])
                // Source-over in linear light, then encode straight RGB and premultiply.
                let visible = (1 - front) * back
                let alpha = front + visible
                func channel(_ light: Double) -> Int {
                    let v = light / alpha
                    let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
                    return Int((255 * alpha * encoded).rounded())
                }
                let expected = [0, channel(frontIsFlood ? front : visible),
                                channel(frontIsFlood ? visible : front), Int((255 * alpha).rounded())]
                var peak = [0, 0, 0, 0]
                for i in pixels.indices {
                    let c = i % 4
                    peak[c] = max(peak[c], abs(Int(pixels[i]) - expected[c]))
                }
                XCTAssertEqual(peak, [0, 0, 0, 0], label)
            }
        }
    }

    func testLinearBlendInputPrecision() async throws {
        for (source, flood) in [(1.0, 0.999), (0.999, 1.0), (0.5, 0.5)] {
            let drawing = try scene("""
            <svg width="64" height="24">
              <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="linearRGB">
                <feFlood flood-color="lime" flood-opacity="\(flood)" result="green"/>
                <feBlend in="SourceGraphic" in2="green" mode="multiply"/>
              </filter>
              <rect width="64" height="24" fill="blue" fill-opacity="\(source)" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "linear-multiply-\(source)-\(flood)",
                                           replayRegions: [try PixelRegion(x: 7, y: 3, width: 49, height: 19)])
            // Blue times green is black. Only the two non-overlapping fractions contribute.
            let alpha = source + flood - source * flood
            func channel(_ light: Double) -> Int {
                let v = light / alpha
                let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
                return Int((255 * alpha * encoded).rounded())
            }
            let expected = [0, channel(flood * (1 - source)), channel(source * (1 - flood)), Int((255 * alpha).rounded())]
            var peak = [0, 0, 0, 0]
            for i in pixels.indices {
                let c = i % 4
                peak[c] = max(peak[c], abs(Int(pixels[i]) - expected[c]))
            }
            XCTAssertEqual(peak, [0, 0, 0, 0], "source=\(source) flood=\(flood)")
        }
    }

    func testBlendFeedingArithmeticPrecision() async throws {
        for mode in ["multiply", "screen"] {
            for reversed in [false, true] {
                let inputs = reversed ? #"in="half" in2="SourceGraphic""# : #"in="SourceGraphic" in2="half""#
                let drawing = try scene("""
                <svg width="384" height="12">
                  <linearGradient id="g">
                    <stop stop-color="red" stop-opacity="0"/>
                    <stop offset="1" stop-color="red"/>
                  </linearGradient>
                  <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="sRGB">
                    <feFlood flood-color="magenta" flood-opacity=".5" result="half"/>
                    <feBlend \(inputs) mode="\(mode)" result="mixed"/>
                    <feComposite operator="arithmetic" in="mixed" in2="SourceAlpha" k2="4" k4="-1.75"/>
                  </filter>
                  <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
                </svg>
                """)
                let label = "blend-arithmetic-\(mode)-\(reversed)"
                let bytes = try await compare(drawing, label: label)
                var peak = [0, 0, 0, 0]
                func byte(_ v: Double) -> Int { Int((255 * min(1, max(0, v))).rounded()) }
                for x in 0..<384 {
                    let t = (Double(x) + 0.5) / 384
                    // Red covers the union. Only multiply removes blue from the overlap.
                    let alpha = byte(0.25 + 2*t)
                    let blue = byte(mode == "multiply" ? 0.25 - 2*t : 0.25)
                    let expected = [alpha, 0, blue, alpha]
                    for y in 0..<12 {
                        for c in 0..<4 {
                            peak[c] = max(peak[c], abs(Int(bytes[4 * (y * 384 + x) + c]) - expected[c]))
                        }
                    }
                }
                print("\(label) peak=\(peak)")
                XCTAssertEqual(peak, [0, 0, 0, 0], label)
            }
        }
    }

    func testArithmeticGradientPrecision() async throws {
        // Both operand orders produce the same premultiplied red and alpha.
        // The flood has exactly half coverage before storage.
        for reverse in [false, true] {
            let inputs = reverse
                ? #"in="half" in2="SourceGraphic" k2="-2" k3="1""#
                : #"in="SourceGraphic" in2="half" k2="1" k3="-2""#
            let drawing = try scene("""
            <svg width="384" height="12">
              <linearGradient id="g">
                <stop stop-color="red" stop-opacity="0"/>
                <stop offset="1" stop-color="red"/>
              </linearGradient>
              <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="sRGB">
                <feFlood flood-color="red" flood-opacity=".5" result="half"/>
                <feComposite operator="arithmetic" k1="2" \(inputs) result="combined"/>
                <feComposite operator="arithmetic" in="combined" in2="SourceAlpha" k2="3" k4="-.5"/>
              </filter>
              <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "arithmetic-gradient-\(reverse)")
            var peak = [0, 0, 0, 0]
            for x in 0..<384 {
                let t = (Double(x) + 0.5) / 384
                // 2*t*0.5 + t - 2*0.5 = 2*t - 1. Clamp each stage.
                let combined = max(0, 2*t - 1)
                let a = Int((255 * min(1, max(0, 3*combined - 0.5))).rounded())
                let expected = [a, 0, 0, a]
                for y in 0..<12 {
                    for c in 0..<4 {
                        peak[c] = max(peak[c], abs(Int(bytes[4 * (y * 384 + x) + c]) - expected[c]))
                    }
                }
            }
            print("Arithmetic gradient reverse=\(reverse) peak=\(peak)")
            XCTAssertEqual(peak, [0, 0, 0, 0])
        }
    }

    func testGradientMatrixPrecision() async throws {
        let drawing = try scene("""
        <svg width="384" height="12">
          <linearGradient id="g"><stop stop-color="black"/><stop offset="1" stop-color="white"/></linearGradient>
          <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="sRGB">
            <feColorMatrix values="16 0 0 0 -7.5  0 -8 0 0 4.5  0 0 1 0 0  0 0 12 0 -5.5"/>
          </filter>
          <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
        </svg>
        """)
        let bytes = try await compare(drawing, label: "gradient-matrix")
        var peak = [0, 0, 0, 0]
        func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
        for x in 0..<384 {
            let t = (Double(x) + 0.5) / 384
            let alpha = clamp(12*t - 5.5)
            let rgba = [clamp(16*t - 7.5), clamp(4.5 - 8*t), t, 1]
            for y in 0..<12 {
                for c in 0..<4 {
                    let expected = Int((rgba[c] * alpha * 255).rounded())
                    peak[c] = max(peak[c], abs(Int(bytes[4 * (y * 384 + x) + c]) - expected))
                }
            }
        }
        print("Gradient matrix peak=\(peak)")
        XCTAssertLessThanOrEqual(peak.max() ?? 255, 1)
    }

    func testGradientTransferThresholds() async throws {
        let drawing = try scene("""
        <svg width="384" height="12">
          <linearGradient id="g"><stop stop-color="black"/><stop offset="1" stop-color="white"/></linearGradient>
          <filter id="f" x="0" y="0" width="1" height="1" color-interpolation-filters="sRGB">
            <feComponentTransfer>
              <feFuncR type="discrete" tableValues="0 .5 1"/>
              <feFuncG type="table" tableValues="0 1 0 1"/>
              <feFuncB type="gamma" exponent="5" amplitude="2"/>
            </feComponentTransfer>
          </filter>
          <rect width="384" height="12" fill="url(#g)" filter="url(#f)"/>
        </svg>
        """)
        let bytes = try await compare(drawing, label: "gradient-transfer")
        var peak = [0, 0, 0, 0]
        for x in 0..<384 {
            let t = (Double(x) + 0.5) / 384
            let table = t < 1/3.0 ? 3*t : (t < 2/3.0 ? 2 - 3*t : 3*t - 2)
            let rgba = [Double(x / 128) / 2, table, min(1, 2 * pow(t, 5)), 1]
            for y in 0..<12 {
                for c in 0..<4 {
                    let difference = Int(bytes[4 * (y * 384 + x) + c]) - Int((rgba[c] * 255).rounded())
                    peak[c] = max(peak[c], abs(difference))
                }
            }
        }
        print("Gradient transfer peak=\(peak)")
        XCTAssertEqual(peak[0], 0)
        XCTAssertLessThanOrEqual(peak[1], 1)
        XCTAssertLessThanOrEqual(peak[2], 1)
        XCTAssertEqual(peak[3], 0)
    }

    func testColorMatrixAlphaFromStraightRGB() async throws {
        // The alpha row reads straight red. All three sources have identical
        // straight color even though their premultiplied channels differ.
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64"
                  color-interpolation-filters="sRGB">
            <feColorMatrix values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  1 0 0 0 0"/>
          </filter>
          <g filter="url(#f)" fill="#4080c0">
            <rect width="32" height="64" fill-opacity=".01"/>
            <rect x="32" width="32" height="64" fill-opacity=".1"/>
            <rect x="64" width="32" height="64"/>
          </g>
        </svg>
        """)
        let pixels = try await compare(s, label: "matrix-alpha-from-rgb", replayRegions: [
            try PixelRegion(x: 7, y: 5, width: 81, height: 53)
        ])
        let expected = [64, 128, 192, 255].map { Int((Double($0) * 64 / 255).rounded()) }
        var peak = [0, 0, 0, 0]
        for i in pixels.indices {
            let c = i % 4
            peak[c] = max(peak[c], abs(Int(pixels[i]) - expected[c]))
        }
        XCTAssertEqual(peak, [0, 0, 0, 0])
    }

    func testTransferRectangleCoverage() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" x="0" y="0" width="100%" height="100%" color-interpolation-filters="sRGB">
            <feComponentTransfer><feFuncG type="linear" slope="0" intercept="1"/></feComponentTransfer>
          </filter>
          <rect x="10.25" y="8.5" width="60.5" height="45.75" fill="red" fill-opacity=".8" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "transfer-rectangle", replayRegions: [
            try PixelRegion(x: 7, y: 5, width: 71, height: 53)
        ])
        var peak = 0
        for y in 0..<64 {
            let h = max(0, min(Double(y + 1), 54.25) - max(Double(y), 8.5))
            for x in 0..<96 {
                let w = max(0, min(Double(x + 1), 70.75) - max(Double(x), 10.25))
                let alpha = Int((204 * w * h).rounded())
                for (c, value) in [alpha, alpha, 0, alpha].enumerated() {
                    peak = max(peak, abs(Int(pixels[4 * (96 * y + x) + c]) - value))
                }
            }
        }
        XCTAssertLessThanOrEqual(peak, 1)
    }

    func testComponentTransferStraightChannels() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" color-interpolation-filters="sRGB">
            <feComponentTransfer result="adjusted">
              <feFuncR type="identity"/>
              <feFuncR type="table" tableValues="1,0"/>
              <feFuncG type="gamma" exponent="2"/>
              <feFuncB type="discrete" tableValues="0 .75"/>
              <feFuncA type="linear" slope=".5"/>
            </feComponentTransfer>
            <feOffset in="adjusted" dx="1"/>
          </filter>
          <rect width="96" height="64" fill="#4080ff" fill-opacity=".5" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "transfer-straight", tolerance: 1)
        for (i, value) in [48, 16, 48, 64].enumerated() {
            XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + i]), value, accuracy: 2)
        }
    }

    func testComponentTransferTransparentAndFloating() async throws {
        let values = String(repeating: "0 ", count: 999) + "1"
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feComponentTransfer>
              <feFuncR type="table" tableValues="\(values)"/>
              <feFuncB type="gamma" exponent="0" amplitude=".5"/>
              <feFuncA type="linear" slope="0" intercept=".5"/>
            </feComponentTransfer>
          </filter>
          <rect x="32" y="16" width="32" height="32" fill="red" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "transfer-constant", tolerance: 1)
        for (i, value) in [0, 0, 94, 128].enumerated() {
            XCTAssertEqual(Int(pixels[4 * (8 * 96 + 8) + i]), value, accuracy: 1)
        }
        let renderer = try MVGRenderer()
        let page = try await renderer.compile(SVGRecorder.record(s))
        let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                        output: .linearSRGB)
        let tile = try await renderer.render(page, request: request)
        var wide = SIMD4<Float16>.zero
        withUnsafeMutableBytes(of: &wide) {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
        }
        XCTAssertEqual(Double(wide.x), 0.5, accuracy: 0.002)
        XCTAssertEqual(Double(wide.z), 0.25, accuracy: 0.002)
        XCTAssertEqual(Double(wide.w), 0.5, accuracy: 0.002)
    }
}

extension ComparisonTests {
    func testMorphologyChangingRadiusStroke() async throws {
        // Two adjacent cubics from the spiral, traversed in either direction.
        // Only the first arc in the forward path intersects the rectangle here.
        let paths = [
            "M39.942 36.68 C39.942 18.402 54.526 3.585 72.518 3.585 C86.912 3.585 98.579 15.439 98.579 30.06",
            "M98.579 30.06 C98.579 15.439 86.912 3.585 72.518 3.585 C54.526 3.585 39.942 18.402 39.942 36.68"
        ]
        for (index, path) in paths.enumerated() {
            let drawing = try scene("""
            <svg width="112" height="64">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="112" height="64">
                <feMorphology operator="dilate" radius="1"/>
              </filter>
              <g stroke-width="7.1711" filter="url(#f)" fill="none">
                <rect x="3.585" y="13.539" width="77.818" height="40" stroke="#6666ff"/>
                <path d="\(path)" stroke="yellow"/>
              </g>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "spiral direction \(index)",
                replayRegions: [PixelRegion(x: 41, y: 5, width: 19, height: 23)])
            let k = (8 * 112 + 48) * 4
            XCTAssertEqual(Array(bytes[k..<k+4]), [255, 255, 38, 255])
        }
    }

    func testLinearMorphologyFractionalEdge() async throws {
        // The last red column covers 1/512 of a pixel. Dilation can take
        // red from this column and alpha from the adjacent opaque black.
        for space in ["linearRGB", "sRGB"] {
            let drawing = try scene("""
            <svg width="64" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="48" color-interpolation-filters="\(space)">
                <feMorphology operator="dilate" radius="2 1"/>
              </filter>
              <g filter="url(#f)">
                <rect x="8" y="8" width="22.001953125" height="32" fill="red"/>
                <rect x="32" y="8" width="24" height="32" fill="black"/>
              </g>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "fractional dilation \(space)", tolerance: .leastNonzeroMagnitude)
            var peak = [0, 0, 0, 0]
            for y in 0..<48 {
                for x in 0..<64 {
                    let inside = (7..<41).contains(y)
                    let alpha = inside && (6..<58).contains(x) ? 255 : 0
                    // 1/512 is below the sRGB transfer curve's linear breakpoint.
                    let edge = Int((255.0 * (space == "linearRGB" ? 12.92 : 1) / 512).rounded())
                    let red = inside && (6..<32).contains(x) ? 255 : (inside && x == 32 ? edge : 0)
                    for (c, value) in [red, 0, 0, alpha].enumerated() {
                        peak[c] = max(peak[c], abs(Int(bytes[4 * (y * 64 + x) + c]) - value))
                    }
                }
            }
            XCTAssertEqual(peak, [0, 0, 0, 0], space)
        }
    }

    func testMorphologyIntermediatePrecision() async throws {
        // Halfway between consecutive Float16 values near 3/8. Both byte
        // storage and half precision change the downstream arithmetic result.
        let shift = 0.3751220703125
        for op in ["erode", "dilate"] {
            for space in ["sRGB", "linearRGB"] {
                let drawing = try scene("""
                <svg width="64" height="56">
                  <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="56" color-interpolation-filters="sRGB">
                    <feFlood flood-color="red" result="control"/>
                    <feDisplacementMap in="SourceGraphic" in2="control" scale="\(2 * shift)"
                                       xChannelSelector="R" yChannelSelector="G" result="moved"/>
                    <feMorphology in="moved" operator="\(op)" radius="2 1" color-interpolation-filters="\(space)" result="edges"/>
                    <feComposite in="edges" in2="SourceAlpha" operator="arithmetic" k2="64" k4="-23.75"/>
                  </filter>
                  <rect x="20" y="16" width="24" height="24" fill="red" filter="url(#f)"/>
                </svg>
                """)
                let label = "morphology precision \(op) \(space)"
                let bytes = try await compare(drawing, label: label)
                var peak = [0, 0, 0, 0]
                for pixel in 0..<(64 * 56) {
                    // Evaluate the full 5x3 neighborhood independently of the
                    // separable GPU passes. Pure red and alpha have equal coverage.
                    var a = op == "erode" ? 1.0 : 0.0
                    for dy in -1...1 {
                        for dx in -2...2 {
                            let x = Double(pixel % 64 + dx) + shift
                            let y = Double(pixel / 64 + dy) - shift
                            let w = max(0, min(x + 1, 44) - max(x, 20))
                            let h = max(0, min(y + 1, 40) - max(y, 16))
                            a = op == "erode" ? min(a, w * h) : max(a, w * h)
                        }
                    }
                    let value = Int((255 * min(1, max(0, 64 * a - 23.75))).rounded())
                    for (channel, expected) in [value, 0, 0, value].enumerated() {
                        peak[channel] = max(peak[channel], abs(Int(bytes[4 * pixel + channel]) - expected))
                    }
                }
                print("\(label) RGBA peak \(peak)")
                XCTAssertEqual(peak, [0, 0, 0, 0], label)
            }
        }
    }

    func testMorphologyExtentAndTransparentEdges() async throws {
        for (op, radius, left, top, width, height) in [
            ("erode", "3 2", 35, 18, 26, 28), ("dilate", "3 2", 29, 14, 38, 36),
            ("erode", "0 4", 32, 20, 32, 24), ("dilate", "4 0", 28, 16, 40, 32),
            ("erode", "9999", 0, 0, 0, 0), ("dilate", "9999", 0, 0, 96, 64),
            ("erode", "0", 32, 16, 32, 32)
        ] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
                <feMorphology operator="\(op)" radius="\(radius)"/>
              </filter>
              <rect x="32" y="16" width="32" height="32" fill="red" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "morph-\(op)-\(radius)", tolerance: 0.5)
            for y in 0..<64 {
                for x in 0..<96 {
                    let inside = x >= left && x < left + width && y >= top && y < top + height
                    if pixels[4 * (96 * y + x) + 3] != (inside ? 255 : 0) {
                        return XCTFail("\(op) \(radius) at \(x), \(y)")
                    }
                }
            }
        }
    }

    func testMorphologyPremultipliedColor() async throws {
        for (space, red) in [("sRGB", 128), ("linearRGB", 188)] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f" color-interpolation-filters="\(space)">
                <feMorphology operator="dilate" radius="2" result="edge"/>
                <feOffset in="edge" dx="1"/>
              </filter>
              <g filter="url(#f)">
                <rect x="16" y="16" width="32" height="32" fill="red" fill-opacity=".5"/>
                <rect x="48" y="16" width="32" height="32" fill="blue"/>
              </g>
            </svg>
            """)
            let pixels = try await compare(s, label: "morph-color-\(space)", tolerance: 1)
            for (i, value) in [red, 0, 255, 255].enumerated() {
                XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + i]), value, accuracy: 2)
            }
            let renderer = try MVGRenderer()
            let page = try await renderer.compile(SVGRecorder.record(s))
            let request = try RenderRequest(pageToPixels: .identity, region: .init(x: 24, y: 16, width: 48, height: 32),
                                            output: .linearSRGB)
            let tile = try await renderer.render(page, request: request)
            var wide = SIMD4<Float16>.zero
            withUnsafeMutableBytes(of: &wide) {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: 8, from: MTLRegionMake2D(24, 16, 1, 1), mipmapLevel: 0)
            }
            XCTAssertEqual(Double(wide.x), space == "sRGB" ? 0.214 : 0.5, accuracy: 0.003)
            XCTAssertEqual(Double(wide.z), 1, accuracy: 0.002)
            XCTAssertEqual(Double(wide.w), 1, accuracy: 0.002)
        }
    }
}

extension ComparisonTests {
    func testMergeOrderAndImplicitInput() async throws {
        for (space, rgb) in [("sRGB", [32, 0, 192]), ("linearRGB", [92, 0, 209])] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f">
                <feFlood flood-color="blue" flood-opacity=".5"/>
                <feMerge color-interpolation-filters="\(space)" result="stack">
                  <feMergeNode in="SourceGraphic"/>
                  <feMergeNode/>
                  <feMergeNode/>
                </feMerge>
                <feOffset in="stack" dx="2"/>
              </filter>
              <rect width="96" height="64" fill="red" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "merge-\(space)", tolerance: 1)
            for (i, value) in (rgb + [224]).enumerated() {
                XCTAssertEqual(Int(pixels[4 * (32 * 96 + 48) + i]), value, accuracy: 2)
            }
        }
    }

    func testMergeBranchesAndClipping() async throws {
        let s = try scene("""
        <svg width="96" height="64">
          <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">
            <feOffset dx="16" result="first"/>
            <feOffset in="SourceGraphic" dx="48" result="second"/>
            <feOffset in="first" dx="16" result="third"/>
            <feMerge x="20" y="12" width="48" height="30" result="group">
              <feMergeNode in="third"/>
              <feMergeNode in="first"/>
              <feMergeNode in="second"/>
            </feMerge>
            <feMerge/>
            <feMerge><feMergeNode in="group"/></feMerge>
            <feOffset dy="8"/>
          </filter>
          <rect x="8" y="16" width="8" height="32" fill="red" filter="url(#f)"/>
        </svg>
        """)
        let pixels = try await compare(s, label: "merge-branches", tolerance: 1)
        for x in [28, 44, 60] {
            XCTAssertEqual(pixels[4 * (32 * 96 + x) + 3], 255)
            XCTAssertEqual(pixels[4 * (52 * 96 + x) + 3], 0)
        }
        XCTAssertEqual(pixels[4 * (32 * 96 + 12) + 3], 0)
    }

    func testMergeAlphaAndEmpty() async throws {
        for (nodes, alpha) in [("", 0), ("<feMergeNode in='SourceAlpha'/>", 128),
                               ("<feMergeNode in='SourceAlpha'/><feMergeNode in='SourceAlpha'/>", 192)] {
            let s = try scene("""
            <svg width="96" height="64">
              <filter id="f"><feMerge>\(nodes)</feMerge></filter>
              <rect width="96" height="64" fill="red" fill-opacity=".5" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(s, label: "merge-alpha-\(alpha)", tolerance: 1)
            let center = 4 * (32 * 96 + 48)
            XCTAssertEqual(pixels[center], 0)
            XCTAssertEqual(Int(pixels[center + 3]), alpha, accuracy: 1)
        }
    }
}

extension ComparisonTests {
    func testDeviceCurveFilterAndPaintPrecision() async throws {
        for radius in [11, 12, 15, 24] {
            func drawing(_ paint: String, _ filter: String = "") throws -> SVGScene {
                try scene("""
                <svg width="64" height="64">
                  <defs>
                    <linearGradient id="g" gradientUnits="userSpaceOnUse" x1="0" x2="64">
                      <stop stop-color="#f00"/><stop offset="1" stop-color="#fff"/>
                    </linearGradient>
                    <filter id="pass" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="64"
                            color-interpolation-filters="sRGB">
                      <feOffset dx="0" dy="0" result="original"/>
                      <feFlood flood-color="blue"/>
                      <feComposite in="original" in2="SourceGraphic" operator="arithmetic" k2="1"/>
                    </filter>
                  </defs>
                  <circle cx="32" cy="32" r="\(radius)" fill="\(paint)" \(filter)/>
                </svg>
                """)
            }
            let color = try await compare(drawing("#39d"), label: "curve-solid-\(radius)")
            let gradient = try await compare(drawing("url(#g)"), label: "curve-gradient-\(radius)")
            let filtered = try await compare(drawing("#39d", #"filter="url(#pass)""#),
                                             label: "curve-filter-\(radius)")
            XCTAssertTrue(color == filtered, "filtered RGBA r=\(radius)")
            var peak = 0
            for y in 0..<64 {
                for x in 0..<64 {
                    let i = 4 * (64 * y + x)
                    let area = diskCoverage(radius: Double(radius), left: abs(Double(x) - 31.5) - 0.5,
                                            bottom: abs(Double(y) - 31.5) - 0.5)
                    for (c, level) in [51, 153, 221, 255].enumerated() {
                        peak = max(peak, abs(Int(color[i+c]) - Int((Double(level) * area).rounded())))
                    }
                    XCTAssertEqual(color[i+3], gradient[i+3], "r=\(radius) x=\(x) y=\(y)")
                }
            }
            print("Device disk peak", radius, peak)
            XCTAssertLessThanOrEqual(peak, Int(ceil(255.0 * sqrt(2.0) / 16)))
        }
    }
}

extension ComparisonTests {
    func testShadowDeviceEdgeCompositing() async throws {
        // Exact half-pixel source coverage. The blue shadow is visible
        // through the uncovered fraction of the red foreground.
        for dx in [0, 8] {
            let drawing = try scene("""
            <svg width="64" height="48">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="48"
                      color-interpolation-filters="sRGB">
                <feDropShadow dx="\(dx)" dy="0" stdDeviation="0" flood-color="blue" flood-opacity=".5"/>
              </filter>
              <rect x="12.5" y="8" width="28" height="32" fill="red" filter="url(#f)"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "shadow-half-\(dx)", replayRegions: [
                PixelRegion(x: 10, y: 7, width: 42, height: 35)
            ])
            func coverage(_ x: Int) -> Double {
                max(0, min(40.5, Double(x + 1)) - max(12.5, Double(x)))
            }
            var peak = 0
            for y in 0..<48 {
                for x in 0..<64 {
                    let front = (8..<40).contains(y) ? coverage(x) : 0
                    let back = (8..<40).contains(y) ? coverage(x - dx) * 0.5 * (1 - front) : 0
                    for (c, v) in [front, 0, back, front + back].enumerated() {
                        let expected = Int((v * 255).rounded(.toNearestOrEven))
                        peak = max(peak, abs(Int(metal[4 * (y * 64 + x) + c]) - expected))
                    }
                }
            }
            print("Shadow edge", dx, Array(metal[4*(64*20+12)..<4*(64*20+13)]))
            XCTAssertEqual(peak, 0)
        }
    }
}

extension ComparisonTests {
    func testShadowDeviceDiskCoverage() async throws {
        // 200-unit resvg disk at 2.5x. Use sRGB primaries so the red
        // channel measures the foreground and blue the visible shadow.
        let side = 500
        let disk = (0..<(side * side)).map { i in
            diskCoverage(radius: 150, left: abs(Double(i % side) - 249.5) - 0.5,
                         bottom: abs(Double(i / side) - 249.5) - 0.5)
        }
        func blur(_ input: [Double], horizontal: Bool) -> [Double] {
            // sigma = 15 device pixels. Independent normalized Double kernel.
            let taps = (-45...45).map { exp(-Double($0 * $0) / 450) }
            let sum = taps.reduce(0, +)
            let stride = horizontal ? 1 : side
            var output = [Double](repeating: 0, count: input.count)
            for i in input.indices {
                let coordinate = horizontal ? i % side : i / side
                guard (45..<(side - 45)).contains(coordinate) else { continue }
                var value = 0.0
                for j in taps.indices { value += input[i + (j - 45) * stride] * taps[j] }
                output[i] = value / sum
            }
            return output
        }
        let blurred = blur(blur(disk, horizontal: true), horizontal: false)
        for (sigma, dx, dy) in [(0, 15, 15), (15, 25, 50)] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="200" height="200"
                      color-interpolation-filters="sRGB">
                <feDropShadow dx="\(dx * 2 / 5)" dy="\(dy * 2 / 5)" stdDeviation="\(sigma * 2 / 5)"
                              flood-color="blue" flood-opacity=".5"/>
              </filter>
              <circle cx="100" cy="100" r="60" fill="red" filter="url(#f)"/>
            </svg>
            """)
            let metal = try await compare(drawing, label: "shadow-disk-\(sigma)", replayRegions: [
                PixelRegion(x: 277, y: 312, width: 155, height: 163)
            ])
            let shadow = sigma == 0 ? disk : blurred
            for pixels in [try bitmapPixels(drawing, side, side), metal] {
                var peak = SIMD4<Int>.zero
                for i in disk.indices {
                    let front = disk[i]
                    let behind = i % side >= dx && i / side >= dy ? shadow[i - dy * side - dx] : 0
                    let visible = 0.5 * behind * (1 - front)
                    let expected = SIMD4(front, 0, visible, front + visible)
                    for c in 0..<4 {
                        peak[c] = max(peak[c], abs(Int(pixels[4*i+c]) - Int((255 * expected[c]).rounded())))
                    }
                }
                print("Shadow disk peak", sigma, peak)
                XCTAssertLessThanOrEqual(peak.max(), Int(ceil(255.0 * sqrt(2.0) / 16)))
                XCTAssertEqual(peak.y, 0)
            }
        }
    }
}

extension ComparisonTests {
    func testShadowGaussianAxisPrecision() async throws {
        // At y=64 the vertical support is entirely inside the rectangle.
        // Integrate the visible shadow row directly, without reading a
        // rendered source or using the GPU's quantized kernel weights.
        for sigma in [15, 16] {
            let drawing = try scene("""
            <svg width="400" height="128">
              <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="400" height="128">
                <feDropShadow dx="176" dy="0" stdDeviation="\(sigma)" flood-color="blue"/>
              </filter>
              <rect x="48" y="8" width="128" height="112" fill="red" filter="url(#f)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "shadow-axis-\(sigma)", replayRegions: [
                PixelRegion(x: 217, y: 48, width: 154, height: 32)
            ])
            let radius = 3 * sigma
            let weights = (-radius...radius).map { exp(-0.5 * pow(Double($0) / Double(sigma), 2)) }
            let total = weights.reduce(0, +)
            for x in 176..<400 {
                var sum = 0.0
                for j in weights.indices where (224..<352).contains(x + j - radius) {
                    sum += weights[j]
                }
                let value = UInt8((255 * sum / total).rounded())
                let i = 4 * (64 * 400 + x)
                XCTAssertEqual(Array(pixels[i..<(i+4)]), [0, 0, value, value], "sigma=\(sigma) x=\(x)")
            }
        }
    }
}

extension ComparisonTests {
    func testShadowReferenceDiskProfiles() async throws {
        // The eight 500px fixtures share a disk. Use red to separate
        // foreground coverage from a black or blue shadow. All lengths
        // in the numeric control below are device pixels.
        let cases: [(String, String, Int, Int, Int)] = [
            ("only-stdDeviation", "stdDeviation='6'", 5, 5, 15),
            ("stdDeviation=0", "stdDeviation='0' dx='6' dy='6'", 15, 15, 0),
            ("with-flood-color", "stdDeviation='6' flood-color='blue'", 5, 5, 15),
            ("with-offset-clipped", "stdDeviation='6' dx='20' dy='30'", 50, 75, 15),
            ("with-offset", "stdDeviation='6' dx='10' dy='20'", 25, 50, 15),
            ("with-percent-offset", "stdDeviation='6' dx='10%' dy='20%'", 5, 5, 15),
            ("em-values", "drop-shadow(blue 0.2em 0.3em 0.1em)", 32, 48, 16),
            ("filter-region", "drop-shadow(blue 0 0 30)", 0, 0, 75)
        ]
        let disk = (0..<250000).map {
            diskCoverage(radius: 150, left: abs(Double($0 % 500) - 249.5) - 0.5,
                         bottom: abs(Double($0 / 500) - 249.5) - 0.5)
        }
        for (name, spec, dx, dy, sigma) in cases {
            let css = spec.hasPrefix("drop-shadow")
            let clipped = name == "with-offset-clipped"
            let region = clipped ? "" : "filterUnits='userSpaceOnUse' x='0' y='0' width='200' height='200'"
            let filter = css ? "" : "<filter id='f' \(region)><feDropShadow \(spec)/></filter>"
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              \(filter)
              <circle cx="100" cy="100" r="60" fill="red" font-size="64" filter="\(css ? spec : "url(#f)")"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "shadow-profile-\(name)")
            let radius = 3 * sigma
            let weights = (-radius...radius).map {
                sigma == 0 ? 1.0 : exp(-0.5 * pow(Double($0) / Double(sigma), 2))
            }
            let total = weights.reduce(0, +)
            var peak = SIMD4<Int>.zero
            // Evaluate vertical first, opposite to the Metal pass order.
            for y in [104, 215, 250, 395, 430] {
                var column = [Double](repeating: 0, count: 500)
                for j in weights.indices {
                    let row = y - dy + j - radius
                    guard (0..<500).contains(row) else { continue }
                    for x in 100..<400 { column[x] += disk[row * 500 + x] * weights[j] }
                }
                for x in 0..<500 {
                    var shadow = 0.0
                    for j in weights.indices {
                        let source = x - dx + j - radius
                        if (100..<400).contains(source) { shadow += column[source] * weights[j] }
                    }
                    if clipped && (!(70..<430).contains(x) || !(70..<430).contains(y)) { shadow = 0 }
                    let front = disk[y * 500 + x]
                    let back = (1 - front) * shadow / (total * total)
                    let alpha = front + back
                    func channel(_ c: Double) -> Double {
                        guard !css, alpha > 0 else { return c }
                        let v = c / alpha
                        return alpha * (v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055)
                    }
                    let expected = SIMD4(channel(front), 0, spec.contains("blue") ? channel(back) : 0, alpha)
                    for c in 0..<4 {
                        let error = Int(pixels[4 * (y * 500 + x) + c]) - Int((255 * expected[c]).rounded())
                        peak[c] = max(peak[c], abs(error))
                    }
                }
            }
            print("Shadow profile", name, peak)
            XCTAssertEqual(peak.y, 0, name)
            XCTAssertLessThanOrEqual(peak.max(), Int(ceil(255.0 * sqrt(2.0) / 16)), name)
        }
    }
}

extension ComparisonTests {
    func testDeviceGridReplay() async throws {
        let windows = try [
            PixelRegion(x: 47, y: 13, width: 899, height: 364),
            PixelRegion(x: 319, y: 101, width: 653, height: 237),
            PixelRegion(x: 512, y: 160, width: 490, height: 219)
        ]
        // Integrate the part of each unit pixel below the sloping edge.
        // The remaining three sides lie on pixel boundaries.
        for (a, b) in [(16.125, 335.625), (352.375, 29.875)] {
            let drawing = try scene("""
            <svg width="1024" height="400">
              <path fill="magenta" d="M32 \(a)L992 \(b)V384H32Z"/>
            </svg>
            """)
            let rgba = try await compare(drawing, label: "grid-\(a)", replayRegions: windows)
            let slope = abs(b - a) / 960
            func integral(_ z: Double) -> Double {
                if z <= 0 { return 0 }
                if z >= slope { return z - slope / 2 }
                return z * z / (2 * slope)
            }
            var peak = 0
            for x in 32..<992 {
                let low = min(a, b) + Double(b > a ? x - 32 : 991 - x) * slope
                for y in (Int(low)-1)...(Int(low)+2) {
                    let z = Double(y) - low
                    let alpha = Int(((integral(z + 1) - integral(z)) * 255).rounded())
                    let i = 4 * (y * 1024 + x)
                    for c in 0..<4 {
                        peak = max(peak, abs(Int(rgba[i+c]) - (c == 1 ? 0 : alpha)))
                    }
                }
            }
            XCTAssertLessThanOrEqual(peak, 1)
        }
        let mixed = try scene("""
        <svg width="1024" height="400">
          <path fill="cyan" d="M32.125 81.375C213 11 334 390 580.375 222.125L933.25 312.625Q587 400 32.125 81.375Z"/>
        </svg>
        """)
        _ = try await compare(mixed, label: "grid-mixed", replayRegions: windows)
    }
}

extension ComparisonTests {
    func testAxisAlignedStrokeReturnAcrossTile() async throws {
        // Two sloping sides of a letter meet a horizontal bar. At y = 199.6
        // the bar's inner edge crosses x = 272 (tile boundary). Its right
        // intersection with the inset diagonal lies in column 276.
        let slope = 138.0 / 202.0
        let inset = 5 * hypot(1.0, slope)
        let x = 279.55 + 5 * slope - inset
        let gap = 277 - x
        XCTAssertTrue((0...0.4).contains(gap / slope))
        // Above the return the bar covers the full pixel. Below it, only
        // the triangle to the right of the diagonal is inside the stroke.
        let alpha = 255 * (0.6 + gap * gap / (2 * slope))
        let windows = try [
            PixelRegion(x: 251, y: 177, width: 77, height: 81),
            PixelRegion(x: 272, y: 192, width: 32, height: 32)
        ]
        for kind in ["linear", "radial"] {
            let coordinates = kind == "linear"
                ? "x1=\"200\" x2=\"353\"" : "cx=\"200\" cy=\"199.5\" r=\"153\""
            let drawing = try scene("""
            <svg width="360" height="260">
              <defs><\(kind)Gradient id="g" gradientUnits="userSpaceOnUse" \(coordinates)>
                <stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue"/>
              </\(kind)Gradient></defs>
              <path d="M292.3 233.9 L264.55 194.6 H279.55 L300.25 224.9"
                    fill="none" stroke="url(#g)" stroke-width="10"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "axis-return-\(kind)", replayRegions: windows)
            let index = (199 * 360 + 276) * 4
            // Both gradients are halfway between the two stops at pixel center.
            for (c, expected) in [alpha / 2, 0, alpha / 2, alpha].enumerated() {
                XCTAssertEqual(Double(bytes[index + c]), expected, accuracy: 1, "\(kind) channel \(c)")
            }
        }
    }
}

extension ComparisonTests {
    func testOrthogonalStrokeFoldsAndSaturatedDodge() async throws {
        let drawing = try scene("""
        <svg width="500" height="500">
          <defs><linearGradient id="g">
            <stop stop-color="white" stop-opacity="0"/>
            <stop offset="1" stop-color="yellow"/>
          </linearGradient></defs>
          <rect x="50" y="50" width="350" height="350" fill="green"/>
          <rect x="100" y="100" width="350" height="350" fill="url(#g)"
                style="mix-blend-mode:color-dodge"/>
          <rect x="5" y="5" width="490" height="490" fill="none" stroke="blue" stroke-width="5"/>
        </svg>
        """)
        let windows = try [
            PixelRegion(x: 3, y: 4, width: 493, height: 491),
            PixelRegion(x: 97, y: 79, width: 320, height: 240)
        ]
        let bytes = try await compare(drawing, label: "orthogonal-dodge", replayRegions: windows)
        // The inner boundary cuts each corner pixel in half on both axes.
        // Three quarters, not the sum of two half strips, belong to the stroke.
        for y in [7, 492] {
            for x in [7, 492] {
                let i = (y * 500 + x) * 4
                XCTAssertEqual(Array(bytes[i..<(i + 4)]), [0, 0, 191, 191])
            }
        }
        // Green saturates under dodge. Red and blue have zero backdrop.
        // Test the complete first row of the overlap, including tile seams.
        for x in 100..<400 {
            let opacity = (Double(x) + 0.5 - 100) / 350
            let i = (100 * 500 + x) * 4
            XCTAssertEqual(bytes[i], 0)
            XCTAssertEqual(Double(bytes[i + 1]), 128 + 127 * opacity, accuracy: 1, "x=\(x)")
            XCTAssertEqual(bytes[i + 2], 0)
            XCTAssertEqual(bytes[i + 3], 255)
        }
    }
}

// The clipped half-strokes on adjacent cells form a continuous
// stripe. Compute its intersection with each pixel, independent of MVG.
func checkGridInterior(_ bytes: [UInt8], name: String, rows: Range<Int> = 55..<445,
                       phaseX: Double = 0, phaseY: Double = 0,
                       halfWidth: Double = 1.25, halfHeight: Double = 1.25,
                       file: StaticString = #filePath, line: UInt = #line) {
    func overlap(_ index: Int, period: Double, phase: Double, radius: Double) -> Double {
        let start = Double(index) - phase
        let center = ((start + 0.5) / period).rounded() * period
        return max(0, min(start + 1, center + radius) - max(start, center - radius))
    }
    for y in rows {
        let v = overlap(y, period: 62.5, phase: phaseY, radius: halfHeight)
        for x in 105..<395 {
            let u = overlap(x, period: 100, phase: phaseX, radius: halfWidth)
            let area = u + v - u * v
            let i = (y * 500 + x) * 4
            let expected: [UInt8] = [0, UInt8((128 * area).rounded()), 0, UInt8((255 * area).rounded())]
            if !bytes[i..<(i + 4)].elementsEqual(expected) {
                XCTFail("\(name) (\(x),\(y)) \(bytes[i..<(i + 4)]) expected \(expected)", file: file, line: line)
                return
            }
        }
    }
}

extension ComparisonTests {
    func testFractionalStrokeGridAfterPatternRecursion() async throws {
        let windows = try [
            PixelRegion(x: 87, y: 47, width: 311, height: 280),
            PixelRegion(x: 97, y: 113, width: 215, height: 287)
        ]
        var control: [UInt8]?
        for fill in ["none", "url(#grid)"] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <pattern id="grid" patternUnits="userSpaceOnUse" width="40" height="25">
                <rect width="40" height="25" fill="\(fill)" stroke="green"/>
              </pattern>
              <rect x="20" y="20" width="160" height="160" rx="20" fill="url(#grid)" stroke="darkblue"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "stroke-grid-\(fill)", replayRegions: windows)
            checkGridInterior(bytes, name: fill)
            if let control { XCTAssertTrue(bytes == control) }
            control = bytes
        }
    }
}

extension ComparisonTests {
    func testNestedBoundaryGrid() async throws {
        let windows = try [
            PixelRegion(x: 88, y: 47, width: 311, height: 280),
            PixelRegion(x: 97, y: 113, width: 215, height: 287)
        ]
        for (label, x, y, fill) in [("nested", 0.0, 0.0, "url(#inner)"),
                                    ("translated", 40.0, 25.0, "none"),
                                    ("fractional", -1.5, 2.5, "none")] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <pattern id="inner" patternUnits="userSpaceOnUse" width="40" height="25">
                <rect width="40" height="25" fill="url(#outer)" stroke="green"/>
              </pattern>
              <pattern id="outer" patternUnits="userSpaceOnUse" width="40" height="25" x="\(x)" y="\(y)">
                <rect width="40" height="25" fill="\(fill)" stroke="green"/>
              </pattern>
              <rect x="20" y="20" width="160" height="160" fill="url(#outer)"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "boundary-grid-\(label)", replayRegions: windows)
            checkGridInterior(bytes, name: label, phaseX: x * 2.5, phaseY: y * 2.5)
            if y.truncatingRemainder(dividingBy: 25) == 0 {
                let exported = try bitmapPixels(drawing, 500, 500)
                let edge = (55 * 500 + 198) * 4
                let gap = (60 * 500 + 105) * 4
                XCTAssertEqual(Array(exported[edge..<(edge + 4)]), [0, 32, 0, 64])
                XCTAssertEqual(Array(exported[gap..<(gap + 4)]), [0, 0, 0, 0])
            }
        }
    }
}

extension ComparisonTests {
    func testVisibleNestedGridInkIsPreserved() async throws {
        // Interior samples avoid antialiasing. Red must remain visible when
        // the outer blue frame is too narrow, translucent or out of phase.
        for (label, width, opacity, phase, sample) in [
            ("width", 8, 1.0, 0, 23), ("opacity", 4, 0.5, 0, 20), ("phase", 4, 1.0, 5, 25)
        ] {
            let drawing = try scene("""
            <svg width="80" height="80">
              <pattern id="inner" x="\(phase)" patternUnits="userSpaceOnUse" width="20" height="20">
                <rect width="20" height="20" fill="none" stroke="red" stroke-width="\(width)"/>
              </pattern>
              <pattern id="outer" patternUnits="userSpaceOnUse" width="20" height="20">
                <rect width="20" height="20" fill="url(#inner)" stroke="blue"
                      stroke-width="4" stroke-opacity="\(opacity)"/>
              </pattern>
              <rect width="80" height="80" fill="url(#outer)"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "visible-grid-\(label)")
            let i = (30 * 80 + sample) * 4
            XCTAssertEqual(bytes[i + 3], 255)
            XCTAssertEqual(bytes[i + 1], 0)
            if opacity == 1 {
                XCTAssertEqual(bytes[i], 255)
                XCTAssertEqual(bytes[i + 2], 0)
            } else {
                XCTAssertEqual(Double(bytes[i]), 127.5, accuracy: 0.5)
                XCTAssertEqual(Double(bytes[i + 2]), 127.5, accuracy: 0.5)
            }
        }
    }
}

extension ComparisonTests {
    func testScaledBoundaryGrid() async throws {
        let windows = try [
            PixelRegion(x: 88, y: 47, width: 311, height: 280),
            PixelRegion(x: 97, y: 113, width: 215, height: 287)
        ]
        for (label, viewport, transform, w, h, rx, ry) in [
            ("viewBox", "viewBox='0 0 20 25' preserveAspectRatio='none'", "translate(0 0)", 20, 25, 2.5, 1.25),
            ("mirror", "", "translate(40 0) scale(-2 1)", 20, 25, 2.5, 1.25),
            ("vertical", "", "translate(0 25) scale(1 -0.5)", 40, 50, 1.25, 0.625)
        ] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <pattern id="p" patternUnits="userSpaceOnUse" width="40" height="25" \(viewport)>
                <g transform="\(transform)">
                  <rect width="\(w)" height="\(h)" fill="none" stroke="green"/>
                </g>
              </pattern>
              <rect x="20" y="20" width="160" height="160" fill="url(#p)"/>
            </svg>
            """)
            let bytes = try await compare(drawing, label: "scaled-grid-\(label)", replayRegions: windows)
            checkGridInterior(bytes, name: label, halfWidth: rx, halfHeight: ry)
            let exported = try bitmapPixels(drawing, 500, 500)
            for (x, y) in [(105, 60), (105, 61), (198, 55), (198, 61), (198, 123)] {
                let i = 4 * (y * 500 + x)
                for channel in 0..<4 {
                    XCTAssertEqual(Double(exported[i + channel]), Double(bytes[i + channel]), accuracy: 1,
                                   "\(label) (\(x),\(y)) channel \(channel)")
                }
            }
        }
    }
}

extension ComparisonTests {
    func testTransposedBoundaryGrid() async throws {
        let windows = try [
            PixelRegion(x: 88, y: 47, width: 311, height: 280),
            PixelRegion(x: 97, y: 113, width: 215, height: 287)
        ]
        for (label, mapping, content, w, h) in [
            ("quarter", "", "translate(40 0) rotate(90) scale(1 2)", 40, 25),
            ("transpose", "", "matrix(0 1 2 0 0 0)", 40, 25),
            ("placement", "translate(0 25) rotate(-90) scale(1 2)", "", 25, 20)
        ] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <pattern id="p" patternUnits="userSpaceOnUse" width="\(w)" height="\(h)"
                       patternTransform="\(mapping)">
                <g transform="\(content)">
                  <rect width="25" height="20" fill="none" stroke="green"/>
                </g>
              </pattern>
              <rect x="20" y="20" width="160" height="160" fill="url(#p)"/>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "transposed-grid-\(label)", replayRegions: windows)
            checkGridInterior(pixels, name: label, halfWidth: 2.5, halfHeight: 1.25)
            let exported = try bitmapPixels(drawing, 500, 500)
            for (x, y) in [(105, 60), (105, 61), (197, 55), (197, 61), (197, 123)] {
                let i = 4 * (y * 500 + x)
                for c in 0..<4 {
                    XCTAssertEqual(Double(exported[i + c]), Double(pixels[i + c]), accuracy: 1,
                                   "\(label) (\(x),\(y)) channel \(c)")
                }
            }
        }
    }
}

extension ComparisonTests {
    func testAffineFloodTileArea() async throws {
        // feTile/complex-transform.svg, without the two unrelated black frames.
        // The filter starts at (31,22.5). Clip the flood before translating it
        // and intersect the offset result with the original primitive region.
        let filter = """
        <filter id="f">
          <feFlood flood-color="seagreen" x="28" y="28" width="10" height="10"/>
          <feOffset dx="5" dy="5"/><feTile/>
        </filter>
        <rect x="40" y="30" width="90" height="75" filter="url(#f)"/>
        """
        let windows = try [
            PixelRegion(x: 93, y: 83, width: 143, height: 181),
            PixelRegion(x: 307, y: 321, width: 103, height: 96)
        ]
        // Independent device-space integral. X = 5x/√3,
        // Y = √3 X/4 + 5√3 y/4. Integrate the portion of each pixel below
        // each sloped boundary, then subtract to obtain the parallelogram.
        let root = sqrt(3.0), slope = root / 4
        var expected = [UInt8](repeating: 0, count: 500 * 500 * 4)
        var area = 0.0
        var rectangles = ""
        for row in 0..<9 {
            let y = 23 + 10 * row
            let top = 1.25 * root * Double(y)
            for column in 0..<11 {
                let x = 36 + 10 * column
                rectangles += #"<rect x="\#(x)" y="\#(y)" width="2" height="5" fill="seagreen"/>"#
                let left = 5 * Double(x) / root, right = 5 * Double(x + 2) / root
                for i in Int(left)..<Int(ceil(right)) {
                    let l = max(left, Double(i)), r = min(right, Double(i + 1))
                    let lower = slope * l + top, upper = slope * r + top + 6.25 * root
                    for j in Int(lower)..<Int(ceil(upper)) {
                        func ramp(_ value: Double) -> Double {
                            let h = max(0, value)
                            return h * h / (2 * slope)
                        }
                        func integral(_ edge: Double) -> Double {
                            let a = slope * l + edge - Double(j), b = slope * r + edge - Double(j)
                            return ramp(b) - ramp(b - 1) - ramp(a) + ramp(a - 1)
                        }
                        let fraction = integral(top + 6.25 * root) - integral(top)
                        area += fraction
                        for (c, channel) in [46.0, 139, 87, 255].enumerated() {
                            expected[4 * (500 * j + i) + c] = UInt8((channel * fraction).rounded())
                        }
                    }
                }
            }
        }
        XCTAssertEqual(area, 6187.5, accuracy: 1e-7)
        for (label, body) in [("filter", filter), ("vector", rectangles)] {
            let drawing = try scene("""
            <svg width="500" height="500" viewBox="0 0 200 200">
              <g transform="skewX(30) rotate(30)">\(body)</g>
            </svg>
            """)
            let metal = try await compare(drawing, label: "affine-tile-\(label)", replayRegions: windows)
            for (name, bytes) in [("Bitmap", try bitmapPixels(drawing, 500, 500)), ("Metal", metal)] {
                var error = 0, alpha = 0, outliers = 0
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    var peak = 0
                    for c in 0..<4 {
                        let delta = abs(Int(bytes[i + c]) - Int(expected[i + c]))
                        error += delta
                        peak = max(peak, delta)
                    }
                    if peak > 32 { outliers += 1 }
                    alpha += Int(bytes[i + 3])
                }
                let coverage = Double(alpha) / 255
                print("affine-tile \(label) \(name) area=\(coverage) sum=\(error) outliers=\(outliers)")
                XCTAssertEqual(coverage, area, accuracy: 1)
                XCTAssertEqual(outliers, 0)
                XCTAssertLessThan(error, 10_000)
            }
        }
    }
}

extension ComparisonTests {
    func testInheritedSpacingPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
          </font></defs>
          <text font-family="Boxes" font-size="20" fill="blue" fill-opacity=".5"
                letter-spacing=".2em" word-spacing=".3em">
            <tspan x="8" y="26" font-size="40">A A</tspan>
            <tspan font-size="10"><tspan x="8" y="58" font-size="40"
              word-spacing="inherit" letter-spacing="inherit">A A</tspan></tspan>
            <tspan x="8" y="90" font-size="40" letter-spacing=".2em" word-spacing=".3em">A A</tspan>
          </text>
        </svg>
        """)
        // Inherited gaps total 4 + 6 + 4, redeclared gaps total 8 + 12 + 8.
        try await checkSpacingPixels(drawing, label: "inherited spacing", rows: [(26, 8, 52), (58, 8, 52), (90, 8, 66)])
    }

    func testContainerSpacingPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96" fill="blue" fill-opacity=".5">
          <defs><font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
          </font>
          <text id="label" x="8" font-family="Boxes" font-size="40" letter-spacing="inherit">A A</text></defs>
          <g font-size="20" letter-spacing=".2em">
            <g font-size="10" word-spacing="-.3em">
              <text x="8" y="26" font-family="Boxes" font-size="40"><tspan>A A</tspan></text>
            </g>
          </g>
          <use href="#label" y="58" font-size="20" letter-spacing=".2em" word-spacing=".3em"/>
          <use href="#label" y="90" font-size="30" letter-spacing=".2em" word-spacing=".3em"/>
        </svg>
        """)
        // Independent group declarations add 4 - 3 + 4. The two instances
        // contribute 0.7 times their respective font sizes, 20 and 30.
        try await checkSpacingPixels(drawing, label: "container spacing", rows: [(26, 8, 43), (58, 8, 52), (90, 8, 59)])
    }

    func testAnchoredKerningPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x="80" text-anchor="end" font-family="Boxes" font-size="40" kerning="inherit">AA</text>
          </defs>
          <g font-size="20" kerning=".2em">
            <text x="48" y="26" text-anchor="middle" font-family="Boxes" font-size="40">AA</text>
            <text x="8" y="90" font-family="Boxes" font-size="40" kerning=".2em">AA</text>
          </g>
          <use href="#pair" y="58" font-size="30" kerning=".2em"/>
        </svg>
        """)
        // Center 44 units at 48, end 46 units at 80, start 48 units at 8.
        try await checkSpacingPixels(drawing, label: "anchored kerning", rows: [(26, 26, 50), (58, 34, 60), (90, 8, 36)])
    }

    func testRelativeAnchorPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="letter">A</text>
          </defs>
          <g font-family="Boxes" font-size="40">
            <text x="8" y="26">A<tspan dx="4" text-anchor="end">A</tspan></text>
            <text x="8" y="58">A<tref href="#letter" dx="8" text-anchor="middle"/></text>
            <text x="8" y="90">A<tspan x="80" text-anchor="end">A</tspan></text>
          </g>
        </svg>
        """)
        try await checkSpacingPixels(drawing, label: "relative anchor", rows: [(26, 8, 32), (58, 8, 36), (90, 8, 60)])
    }

    func testPathFontOffsetPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <path id="rail" d="M4 26H84"/>
          </defs>
          <g font-family="Boxes" font-size="40">
            <text><textPath href="#rail" startOffset=".5em">AA</textPath></text>
            <text><textPath path="M4 58H84" font-size="24" startOffset="calc(25% + .5em)"><tspan font-size="40" dx="calc(1em - 36px), -4">AA</tspan></textPath></text>
            <text><textPath path="M4 90H84" font-size="32" startOffset="calc(75% - .5em)"><tspan font-size="40">AA</tspan></textPath></text>
          </g>
        </svg>
        """)
        try await checkSpacingPixels(drawing, label: "path font offset", rows: [(26, 24, 44), (58, 40, 56), (90, 48, 68)])
    }

    func testFontRelativeTextLengthPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="20" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
              <glyph unicode="B" d="M0 0V500H200V0Z"/>
            </font>
          </defs>
          <g font-family="Boxes" font-size="40">
            <text x="8" y="26" textLength="3rem">AA</text>
            <text x="8" y="58"><tspan textLength="calc(25% + 1rem)">AA</tspan></text>
            <text x="8" y="90" textLength="3rem" lengthAdjust="spacingAndGlyphs">BB</text>
          </g>
        </svg>
        """)
        // Spacing adds 20 or 4. Scaling stretches 8-unit B ink to 12 and advances to 30.
        try await checkSpacingPixels(drawing, label: "font relative textLength", rows: [(26, 8, 48), (58, 8, 32), (90, 8, 38)])
    }

    func testArabicJoinedSpanPixels() async throws {
        func rows(_ body: String) throws -> SVGScene {
            try scene("""
            <svg width="200" height="120" font-size="36" font-family="Geeza Pro" direction="rtl"
                 text-anchor="middle" fill="blue" fill-opacity=".5">\(body)</svg>
            """)
        }
        let actual = try rows("""
          <text x="100" y="34">ب<tspan fill="blue">ب</tspan>ب</text>
          <text x="100" y="72">س<tspan>ل<tspan>ا</tspan></tspan>م</text>
          <text x="100" y="110">س<tspan fill="red">ل<tspan fill="green">ا</tspan></tspan>م</text>
        """)
        // The first two controls have no span boundaries. The third assigns
        // the entire lam-alef cluster the paint of its first logical scalar.
        let control = try rows("""
          <text x="100" y="34">ببب</text>
          <text x="100" y="72">سلام</text>
          <text x="100" y="110">س<tspan fill="red">لا</tspan>م</text>
        """)
        let pixels = try await compare(actual, label: "Arabic joined spans")
        let expected = try await compare(control, label: "Arabic continuous controls")
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
        for row in [0..<38, 38..<76, 76..<120] {
            let alpha = stride(from: row.lowerBound * 800 + 3, to: row.upperBound * 800, by: 4)
            XCTAssertTrue(alpha.contains { pixels[$0] == 128 })
            XCTAssertTrue(alpha.allSatisfy { pixels[$0] == expected[$0] })
        }
    }

    func testBidiStyledSpanPixels() async throws {
        func rows(_ body: String) throws -> SVGScene {
            try scene("""
            <svg width="160" height="96" font-size="24" font-family="sans-serif" fill="blue"
              fill-opacity=".5" text-anchor="middle">\(body)</svg>
            """)
        }
        let actual = try rows("""
          <text x="80" y="26" direction="rtl">א<tspan fill="red" letter-spacing="8">ב<tspan fill="green" letter-spacing="0">ג</tspan></tspan>ד</text>
          <text x="80" y="58">Aא<tspan fill="red">ב</tspan>גB</text>
          <text x="80" y="90">A<tspan direction="rtl" unicode-bidi="bidi-override">B<tspan fill="red">C</tspan>D</tspan>E</text>
        """)
        let explicit = try rows("""
          <text x="80" y="26" unicode-bidi="bidi-override">ד<tspan fill="green">ג</tspan><tspan fill="red" letter-spacing="8">ב</tspan>א</text>
          <text x="80" y="58" unicode-bidi="bidi-override">Aג<tspan fill="red">ב</tspan>אB</text>
          <text x="80" y="90">A<tspan>D</tspan><tspan fill="red">C</tspan><tspan>B</tspan>E</text>
        """)
        let pixels = try await compare(actual, label: "bidi spans")
        let control = try await compare(explicit, label: "bidi spans explicit")
        XCTAssertTrue(pixels.contains(128))
        XCTAssertEqual(pixels.count, control.count)
        XCTAssertNil(zip(pixels, control).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testBidiVisualOrderPixels() async throws {
        func rows(_ body: String) throws -> SVGScene {
            try scene("""
            <svg width="160" height="96" font-size="24" font-family="sans-serif" fill="blue"
              fill-opacity=".5" text-anchor="middle">\(body)</svg>
            """)
        }
        let actual = try rows("""
          <text x="80" y="26" direction="rtl">ABאבCD</text>
          <text x="80" y="58" unicode-bidi="bidi-override">ABאבCD</text>
          <text x="80" y="90" style="direction:rtl;unicode-bidi:bidi-override">ABאבCD</text>
        """)
        // Ordinary LTR layout reverses the two Hebrew letters only.
        let explicit = try rows("""
          <text x="80" y="26">CDאבAB</text>
          <text x="80" y="58">ABבאCD</text>
          <text x="80" y="90">DCאבBA</text>
        """)
        let pixels = try await compare(actual, label: "bidi direction")
        let control = try await compare(explicit, label: "bidi explicit")
        XCTAssertTrue(pixels.contains(128))
        XCTAssertNil(zip(pixels, control).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testInlineOutlineKerningPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="SpanPairs" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="SpanPairs" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" d="M0 0V500H200V0Z"/>
              <hkern u1="A" u2="B" k="100"/>
              <hkern u1="B" u2="A" k="-100"/>
            </font>
          </defs>
          <text x="48" y="26">A<tspan fill="red">B</tspan></text>
          <text x="48" y="58"><tspan fill="red">B</tspan>A</text>
          <text x="48" y="90">A<tspan fill="red" kerning="0">B</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "inline outline kerning")
        // The A ink is blue, the B ink is red. Kerning moves both around x=48.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (bottom, blue, red) in [(26, 30, 46), (58, 50, 26), (90, 28, 48)] {
            for (start, channel) in [(blue, 2), (red, 0)] {
                for y in (bottom - 20)..<bottom {
                    for x in start..<(start + 8) {
                        let i = (y * 96 + x) * 4
                        expected[i + channel] = 128
                        expected[i + 3] = 128
                    }
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testOutlineKerningPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Pairs" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Pairs" units-per-em="1000"/>
              <glyph unicode="A" glyph-name="a" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" glyph-name="b" d="M0 0V500H200V0Z"/>
              <glyph unicode="C" glyph-name="c" d="M0 0V500H200V0Z"/>
              <hkern u1="A, C" u2="U+0042" k="100"/>
              <hkern g1="b, c" g2="a, c" k="-100"/>
            </font>
          </defs>
          <text x="48" y="26">AB</text>
          <text x="48" y="58">BC</text>
          <text x="48" y="90" style="font-feature-settings:'kern' 0">CB</text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "outline kerning selectors")
        // Pair widths 36, 44 and 40 centered at 48. Each glyph inks 8x20.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (bottom, starts) in [(26, [30, 46]), (58, [26, 50]), (90, [28, 48])] {
            for x0 in starts {
                for y in (bottom - 20)..<bottom {
                    for x in x0..<(x0 + 8) {
                        let i = (y * 96 + x) * 4
                        expected[i + 2] = 128
                        expected[i + 3] = 128
                    }
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testOutlineFontStretchPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Widths" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Widths" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H400V0Z"/></font>
            <font horiz-adv-x="300"><font-face font-family="Widths" font-stretch="condensed" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/></font>
            <font horiz-adv-x="700"><font-face font-family="Widths" font-stretch="expanded" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H600V0Z"/></font>
            <text id="wide" x="48" y="90">A</text>
          </defs>
          <text x="48" y="26">A</text>
          <text x="48" y="58" font-stretch="semi-condensed" font-weight="bold">A</text>
          <use href="#wide" style="font-stretch:112.5%"/>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "outline font stretch")
        // Center each advance on x=48. Ink stops four units before its end.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (baseline, ink) in [(26, 38..<54), (58, 42..<50), (90, 34..<58)] {
            for y in (baseline - 20)..<baseline {
                for x in ink {
                    let index = (y * 96 + x) * 4
                    expected[index + 2] = 128
                    expected[index + 3] = 128
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testRootLigaturePixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" text-anchor="middle"
             fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
              <glyph unicode="AA" horiz-adv-x="800" d="M0 0V500H800V0Z"/>
            </font>
            <text id="pair" x="48" y="58">AA</text>
          </defs>
          <style>.split { font-variant-ligatures: no-common-ligatures }</style>
          <text class="split" x="48" y="26">AA</text>
          <use href="#pair" style="font-variant-ligatures:none"/>
          <text class="split" x="48" y="90"><tspan style="font-variant-ligatures:normal">AA</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "root ligature choices")
        // Each separate A advances 20 with 12 units of ink. The AA ligature
        // advances 32 and fills its entire width. All rows center on x=48.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (baseline, ranges) in [(26, [28..<40, 48..<60]), (58, [28..<40, 48..<60]), (90, [32..<64])] {
            for y in (baseline - 20)..<baseline {
                for range in ranges {
                    for x in range {
                        let offset = (y * 96 + x) * 4
                        expected[offset + 2] = 128
                        expected[offset + 3] = 128
                    }
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testInlineLineHeightPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x=".5lh" y="90" letter-spacing=".25lh">AA</text>
          </defs>
          <g font-size="20" line-height="2">
            <text x=".25lh" y="36" font-size="40"><tspan baseline-shift=".125lh">AA</tspan></text>
          </g>
          <text x="8" y="68"><tspan line-height="50px" baseline-shift=".2lh" textLength="1.2lh">AA</tspan></text>
          <use href="#pair" line-height="32px"/>
        </svg>
        """)
        // 80, 50 and 32 units per lh. Two 20-unit advances with a
        // 60-unit textLength leave a gap of 20 in the middle row.
        try await checkSpacingPixels(drawing, label: "inline line height",
                                     rows: [(26, 20, 40), (58, 8, 48), (90, 16, 44)])
    }

    func testReferencedGuideTransformPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <path id="a" d="M24 26H64" transform="scale(2 1)" transform-box="fill-box"
                  transform-origin="center" pathLength="40"/>
            <line id="b" x1="26" x2="66" y1="58" y2="58" transform="scale(2 1)" transform-origin="50% 0"/>
            <path id="c" d="M20 90H60" transform="scale(2 1)" transform-box="stroke-box"
                  stroke="black" stroke-width="8" stroke-linecap="square"/>
          </defs>
          <text><textPath href="#a" startOffset="10">AA</textPath></text>
          <text><textPath href="#b" startOffset="25%">AA</textPath></text>
          <text><textPath href="#c" startOffset="20">AA</textPath></text>
        </svg>
        """)
        // The transformed starts are 4, 4 and 24. Each offset adds 20.
        try await checkSpacingPixels(drawing, label: "guide transform origin",
                                     rows: [(26, 24, 44), (58, 24, 44), (90, 44, 64)])
    }

    func testCalibratedPathOffsetPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <path id="a" pathLength="40" d="M4 26H84"/>
            <path id="b" pathLength="160" d="M4 58H84"/>
            <path id="c" pathLength="40" d="M4 90H84"/>
          </defs>
          <text><textPath href="#a" startOffset="10">AA</textPath></text>
          <text><textPath href="#b" startOffset="25%">AA</textPath></text>
          <text><textPath href="#c" startOffset="calc(25% + .25em)">AA</textPath></text>
        </svg>
        """)
        // Each guide spans 80. Offsets in measured units are 20, 20 and 40.
        try await checkSpacingPixels(drawing, label: "calibrated path offset",
                                     rows: [(26, 24, 44), (58, 24, 44), (90, 44, 64)])
    }

    func testLigatureDeltaPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" fill="blue" fill-opacity=".5">
          <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
            <glyph unicode="A" d="M0 0H3V5H0Z"/><glyph unicode="AA" d="M0 0H3V5H0Z"/>
          </font></defs>
          <g text-anchor="middle">
            <text x="48" y="26" dx="0 6 2" dy="0 3 -1" textLength="68">AAA</text>
            <text x="48" y="58" dx="0 6 2" dy="0 3 -1" textLength="68"
              lengthAdjust="spacingAndGlyphs">AA<tspan fill="red">A</tspan></text>
            <text x="48" y="90" dx="0 6 2" dy="0 3 -1">AA<tspan fill="red">A</tspan></text>
          </g>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "ligature delta")
        // The two 20-unit advances enclose dx=8. For a 68-unit span,
        // distribute the extra 20 into the gap or scale both glyphs by 1.5.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (x, baseline, width, channel) in [(14, 26, 12, 2), (62, 28, 12, 2),
                                              (14, 58, 18, 2), (52, 60, 18, 0),
                                              (24, 90, 12, 2), (52, 92, 12, 0)] {
            for y in (baseline - 20)..<baseline {
                for column in x..<(x + width) {
                    let offset = (96 * y + column) * 4
                    expected[offset + channel] = 128
                    expected[offset + 3] = 128
                }
            }
        }
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testInheritedXMLSpacePixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-family="Boxes" font-size="40" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
            </font>
            <text id="pair" x="48" y="26" text-anchor="middle"> A  A </text>
          </defs>
          <g xml:space="preserve">
            <text x="48" y="26" text-anchor="middle"> A  A </text>
            <use href="#pair" y="32"/>
            <use href="#pair" y="64" xml:space="default"/>
          </g>
        </svg>
        """)
        // Preserved advance 80 with a leading space, collapsed advance 50.
        try await checkSpacingPixels(drawing, label: "inherited xml space",
                                     rows: [(26, 18, 58), (58, 18, 58), (90, 23, 53)])
    }

    func testRTLVisualDeltaPixels() async throws {
        func rows(_ body: String) throws -> SVGScene {
            try scene("""
            <svg width="200" height="128" font-size="24" fill="blue" fill-opacity=".5">\(body)</svg>
            """)
        }
        let actual = try rows("""
          <text direction="rtl" x="100" y="30" text-anchor="middle" dx="-3 6 9">אבג</text>
          <text direction="rtl" x="100" y="70" textLength="72" text-anchor="middle"
            dx="-3 6 9">א<tspan fill="red">ב</tspan>ג</text>
          <text direction="rtl"><textPath path="M0 110H200" startOffset="150"><tspan dx="-3 6 9">אבג</tspan></textPath></text>
        """)
        // Explicit LTR order with the leading displacement baked into x.
        let control = try rows("""
          <text unicode-bidi="bidi-override" x="109" y="30" text-anchor="middle" dx="0 6 -3">גבא</text>
          <text unicode-bidi="bidi-override" x="109" y="70" textLength="72" text-anchor="middle"
            dx="0 6 -3">ג<tspan fill="red">ב</tspan>א</text>
          <text text-anchor="end"><textPath path="M0 110H200" startOffset="159"><tspan
            unicode-bidi="bidi-override" dx="0 6 -3">גבא</tspan></textPath></text>
        """)
        let pixels = try await compare(actual, label: "RTL visual dx")
        let reference = try await compare(control, label: "explicit visual dx")
        XCTAssertEqual(pixels.count, reference.count)
        for row in [0..<40, 40..<80, 80..<128] {
            let bytes = (row.lowerBound * 800)..<(row.upperBound * 800)
            XCTAssertTrue(pixels[bytes].elementsEqual(reference[bytes]), "RGBA \(row)")
            let alpha = stride(from: bytes.lowerBound + 3, to: bytes.upperBound, by: 4)
            XCTAssertTrue(alpha.contains { pixels[$0] == 128 })
            XCTAssertTrue(alpha.allSatisfy { pixels[$0] == reference[$0] }, "Alpha \(row)")
        }
    }

    func testHorizontalRTLAnchorPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x="8" y="58" text-anchor="end">AA</text>
          </defs>
          <g font-family="Boxes" font-size="40" direction="rtl">
            <text x="48" y="26">A<tspan direction="ltr">A</tspan></text>
            <use href="#pair"/>
            <text x="28" y="90" text-anchor="middle">AA</text>
          </g>
        </svg>
        """)
        // A 40-unit chunk has right, left and middle anchors at 48, 8 and 28.
        try await checkSpacingPixels(drawing, label: "horizontal rtl", rows: [(26, 8, 28), (58, 8, 28), (90, 8, 28)])
    }

    func testRelativeSizePixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="20" font-family="Boxes" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x="8" y="58" font-size="50%">AA</text>
          </defs>
          <g font-size="2em"><text x="8" y="26">AA</text></g>
          <use href="#pair" font-size="80"/>
          <text x="8" y="90" font-size="10"><tspan font-size="2rem">AA</tspan></text>
        </svg>
        """)
        // Each computation gives 40 units per em, 12 × 20 ink and 20 advance.
        try await checkSpacingPixels(drawing, label: "relative size", rows: [(26, 8, 28), (58, 8, 28), (90, 8, 28)])
    }

    func testRelativeWeightPixels() async throws {
        // Equal ink, distinct advances of 15, 20, 25 and 30 at size 40.
        let faces = [(100, 375), (400, 500), (700, 625), (900, 750)].map { weight, advance in
            """
            <font horiz-adv-x="\(advance)"><font-face font-family="Boxes" units-per-em="1000" font-weight="\(weight)"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            """
        }.joined()
        let drawing = try scene("""
        <svg width="96" height="96" fill="blue" fill-opacity=".5">
          <defs>\(faces)<text id="pair" x="8" y="90" font-weight="lighter">AA</text></defs>
          <g font-family="Boxes" font-size="40">
            <g font-weight="bold"><text x="8" y="26" font-weight="lighter">AA</text></g>
            <g font-weight="700"><g font-weight="bolder"><text x="8" y="58">AA</text></g></g>
            <use href="#pair" font-weight="900"/>
          </g>
        </svg>
        """)
        try await checkSpacingPixels(drawing, label: "relative weight", rows: [(26, 8, 28), (58, 8, 38), (90, 8, 33)])
    }

    func testRootRelativeBaselineAndSpacingPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="20" fill="blue" fill-opacity=".5">
          <defs><font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
          </font></defs>
          <g font-family="Boxes" font-size="40">
            <text x="8" y="46" letter-spacing="calc(.5em - .5rem)"><tspan baseline-shift="1rem">AA</tspan></text>
            <text x="8" y="58"><tspan word-spacing="1rem">A A</tspan></text>
            <text x="8" y="90" kerning=".5rem">AA</text>
          </g>
        </svg>
        """)
        // A advances 20, space advances 10. Added gaps are 10, 20 and 10.
        try await checkSpacingPixels(drawing, label: "root spacing", rows: [(26, 8, 38), (58, 8, 58), (90, 8, 38)])
    }

    func testPositionFontUnitsPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="20" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
          </defs>
          <g font-family="Boxes" font-size="40">
            <text x="1rem" y="calc(1rem + 6px)">AA</text>
            <text x="8" y="58"><tspan dx="0 1rem">AA</tspan></text>
            <text x="8" y="70" dx="calc(.5em - .5rem)" dy="1rem">AA</text>
          </g>
        </svg>
        """)
        try await checkSpacingPixels(drawing, label: "position units", rows: [(26, 20, 40), (58, 8, 48), (90, 18, 38)])
    }

    private func checkSpacingPixels(_ drawing: SVGScene, label: String, rows: [(Int, Int, Int)]) async throws {
        let pixels = try await compare(drawing, label: label)
        // 12 by 20 ink. At 40px the A and space advance 20 and 10.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for (baseline, first, last) in rows {
            for x in [first, last] {
                for y in (baseline - 20)..<baseline {
                    for column in x..<(x + 12) {
                        let offset = (96 * y + column) * 4
                        expected[offset + 2] = 128
                        expected[offset + 3] = 128
                    }
                }
            }
        }
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testDecorationFontRelativePixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="32" font-family="Boxes" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="1000"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H500V0Z"/></font>
            <text id="pair" x="40" y="80" font-size="16" text-decoration="underline"
              text-decoration-thickness=".125rem" text-underline-offset=".25rem">A</text>
          </defs>
          <text x="40" y="16" font-size="16" text-decoration="underline"
            text-decoration-thickness=".125rem" text-underline-offset=".25rem">A</text>
          <text x="40" y="48" text-decoration="underline" text-decoration-thickness=".125em"
            text-underline-offset=".25em"><tspan font-size="16">A</tspan></text>
          <use href="#pair" font-size="12"/>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "decoration relative lengths")
        // The glyph is 8x8 at 16px. The 32px root / declaring font puts
        // a 16x4 underline eight units below each baseline.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for baseline in [16, 48, 80] {
            for (rows, columns) in [((baseline - 8)..<baseline, 40..<48),
                                    ((baseline + 6)..<(baseline + 10), 40..<56)] {
                for y in rows {
                    for x in columns {
                        let i = (y * 96 + x) * 4
                        expected[i + 2] = 128
                        expected[i + 3] = 128
                    }
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testExplicitDecorationMetricsAndOpacityPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96" font-size="20" font-family="Boxes" fill="blue">
          <defs>
            <font horiz-adv-x="1000"><font-face font-family="Boxes" units-per-em="1000"
              underline-position="-300" underline-thickness="200"/>
              <glyph unicode="A" d="M0 0V500H500V0Z"/></font>
            <text id="pair" x="38" y="80" text-decoration="underline red from-font"><tspan
              fill-opacity="1">A</tspan></text>
          </defs>
          <text x="38" y="16" fill-opacity=".5" text-decoration="underline red from-font"><tspan
            fill-opacity="1">A</tspan></text>
          <text x="38" y="48" text-decoration="underline red from-font"><tspan
            fill-opacity=".5">A</tspan></text>
          <use href="#pair" fill-opacity=".5"/>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "explicit decoration metrics and opacity")
        // 20px/em: glyph 10x10, advance 20, underline centered at +6 with
        // thickness 4. The glyph and decoration have opposite opacity.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for baseline in [16, 48, 80] {
            let glyph: UInt8 = baseline == 48 ? 128 : 255
            let line: UInt8 = baseline == 48 ? 255 : 128
            for y in (baseline - 10)..<baseline {
                for x in 38..<48 {
                    let i = (y * 96 + x) * 4
                    expected[i + 2] = glyph
                    expected[i + 3] = glyph
                }
            }
            for y in (baseline + 4)..<(baseline + 8) {
                for x in 38..<58 {
                    let i = (y * 96 + x) * 4
                    expected[i] = line
                    expected[i + 3] = line
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testContinuousStrikeForegroundPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            strikethrough-position="3" strikethrough-thickness="2"/>
            <glyph unicode="A" d="M0 0V6H5V0Z"/></font></defs>
          <text x="18" y="48" font-family="Boxes" font-size="20" text-decoration="line-through"
            fill="none" stroke="lime" stroke-width="2"><tspan fill="red" fill-opacity=".5"
            stroke="none">A<tspan fill="blue">A</tspan>A</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "continuous strike foreground")
        // Paint the three translucent glyphs first, then a single opaque green rim.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for y in 36..<48 {
            for x in 17..<79 {
                let i = (y * 96 + x) * 4
                let rim = (39..<45).contains(y) && (!(19..<77).contains(x) || !(41..<43).contains(y))
                if rim {
                    expected[i + 1] = 255
                    expected[i + 3] = 255
                } else if (18..<78).contains(x), (x - 18) % 20 < 10 {
                    expected[i + ((38..<48).contains(x) ? 2 : 0)] = 128
                    expected[i + 3] = 128
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testOutlineDecorationBandPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            overline-position="10" overline-thickness="3" underline-position="-4" underline-thickness="3"/>
            <glyph unicode="A" d="M0 0V5H5V0Z"/></font></defs>
          <text x="18" y="48" font-family="Boxes" font-size="20" text-decoration="underline overline"
            fill="none" stroke="lime" stroke-width="2" stroke-opacity=".5"><tspan fill="red"
            stroke="none">A<tspan fill="blue">A</tspan>A</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "outline decoration bands")
        // Both bands have transparent interiors and a half-opaque, two-pixel rim.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for y in 0..<96 {
            for x in 17..<79 {
                let i = (y * 96 + x) * 4
                if (38..<48).contains(y), x >= 18, (x - 18) % 20 < 10, x < 78 {
                    expected[i + ((38..<48).contains(x) ? 2 : 0)] = 255
                    expected[i + 3] = 255
                }
                for center in [28, 56] where (center - 4..<center + 4).contains(y) {
                    if (19..<77).contains(x) && (center - 2..<center + 2).contains(y) { continue }
                    expected[i + 1] = 128
                    expected[i + 3] = 128
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testContinuousDecorationBandPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            underline-position="-4" underline-thickness="3"/>
            <glyph unicode="A" d="M0 0V5H5V0Z"/></font></defs>
          <text x="18" y="40" font-family="Boxes" font-size="20" text-decoration="underline"
            fill="blue" fill-opacity=".5" stroke="lime" stroke-width="2"><tspan fill="red" stroke="none">A</tspan><tspan
            stroke="none">A</tspan><tspan fill="red" stroke="none">A</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "continuous decoration bands")
        // Three 10×10 glyphs, 20px advance. One closed 60×6 band with a centred 2px pen.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for y in 0..<96 {
            for x in 0..<96 {
                let i = (y * 96 + x) * 4
                if (30..<40).contains(y), (18..<78).contains(x), (x - 18) % 20 < 10 {
                    expected[i + ((38..<48).contains(x) ? 2 : 0)] = 128
                    expected[i + 3] = 128
                } else if (17..<79).contains(x), (44..<52).contains(y) {
                    let inside = (19..<77).contains(x) && (46..<50).contains(y)
                    expected[i + (inside ? 2 : 1)] = inside ? 128 : 255
                    expected[i + 3] = inside ? 128 : 255
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testDecorationBandPixels() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="112" height="64">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
             underline-position="-5" underline-thickness="3"/>
             <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
          <text x="8" y="28" font-family="Boxes" font-size="20" text-decoration="underline"
            fill="blue" fill-opacity=".5" stroke="lime" stroke-width="2" stroke-opacity=".5"
            >A<tspan x="40" fill="red" stroke="none" fill-opacity="1">A</tspan><tspan x="72"
            fill="yellow" text-decoration="underline">A</tspan></text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "decoration bands")
        // 20 units advance, centre 28 + 5*2, thickness 6, pen 2.
        // 8-bit premultiplied source-over at the inner rim gives 128 + 64.
        for y in 32..<46 {
            for x in 0..<112 {
                let u = x % 32
                let inside = x < 96 && (8..<28).contains(u) && (35..<41).contains(y)
                let rim = x < 96 && (7..<29).contains(u) && (34..<42).contains(y)
                    && !((9..<27).contains(u) && (36..<40).contains(y))
                let f: UInt8 = inside ? (rim ? 64 : 128) : 0
                let s: UInt8 = rim ? 128 : 0
                let expected: [UInt8] = x >= 64 ? [f, f + s, 0, f + s] : [0, s, f, f + s]
                let i = (y * 112 + x) * 4
                let actual = Array(pixels[i..<(i + 4)])
                if actual != expected { return XCTFail("decoration at \(x),\(y): \(actual) != \(expected)") }
            }
        }
    }

    func testTextOpacityLayers() async throws {
        let drawing = try scene("""
        <svg width="64" height="128">
          <defs><font horiz-adv-x="8"><font-face font-family="Boxes" units-per-em="10"/>
            <glyph unicode="A" d="M0 0H6V6H0Z"/>
          </font></defs>
          <g font-family="Boxes" font-size="30" fill="blue" stroke="fuchsia" stroke-width="4">
            <text x="16" y="24">A</text>
            <text x="16" y="56" fill-opacity=".5">A</text>
            <text x="16" y="88" stroke-opacity=".5">A</text>
            <text x="16" y="120" opacity=".5">A</text>
          </g>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "opacity layers")
        var expected = [UInt8]()
        for y in 0..<128 {
            let row = y / 32, v = y % 32
            for x in 0..<64 {
                let ink = (16..<34).contains(x) && (6..<24).contains(v)
                let edge = (14..<36).contains(x) && (4..<26).contains(v)
                    && !((18..<32).contains(x) && (8..<22).contains(v))
                let fill = ink ? (row == 1 ? 0.5 : 1.0) : 0
                let stroke = edge ? (row == 2 ? 0.5 : 1.0) : 0
                let group = row == 3 ? 0.5 : 1.0
                let alpha = UInt8(((stroke + fill * (1 - stroke)) * group * 255).rounded())
                expected += [UInt8((stroke * group * 255).rounded()), 0, alpha, alpha]
            }
        }
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testStretchedPatternGlyphPixels() async throws {
        try await checkPatternGlyphPixels(stretch: true)
    }

    func testTranslucentTileGlyphPixels() async throws {
        for stroke in [false, true] {
            let ink = stroke ? "fill='none' stroke='url(#ink)' stroke-width='4'" : "fill='url(#ink)'"
            let drawing = try scene("""
            <svg width="96" height="96">
              <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
                <glyph unicode="A" d="M0 0H6V6H0Z"/></font>
                <pattern id="ink" width="8" height="8" patternUnits="userSpaceOnUse">
                  <rect width="8" height="8" fill="blue" fill-opacity="0.3333333333333333"/>
                </pattern>
              </defs>
              <text font-family="Boxes" font-size="30" \(ink)><tspan x="26" y="51">AA</tspan></text>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "translucent tile stroke=\(stroke)")
            var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
            for y in 31..<53 {
                for x in 24..<55 {
                    var alpha = 0.0
                    for left in [26, 35] {
                        let fill = (left..<(left + 18)).contains(x) && (33..<51).contains(y)
                        let outer = ((left - 2)..<(left + 20)).contains(x)
                        let inner = ((left + 2)..<(left + 16)).contains(x) && (35..<49).contains(y)
                        if stroke ? (outer && !inner) : fill { alpha += (1 - alpha) / 3 }
                    }
                    let i = (y * 96 + x) * 4
                    expected[i + 2] = UInt8((alpha * 255).rounded())
                    expected[i + 3] = expected[i + 2]
                }
            }
            XCTAssertEqual(pixels.count, expected.count)
            XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 }, "stroke=\(stroke)")
        }
    }

    func testPatternGlyphPixels() async throws {
        try await checkPatternGlyphPixels(stretch: false)
    }

    private func checkPatternGlyphPixels(stretch: Bool) async throws {
        for mode in ["fill-only", "normal", "stroke", "fixed"] {
            let fixed = mode == "fixed"
            let attributes = mode == "fill-only" ? "fill-opacity='.5'" :
                "stroke='url(#pen)' stroke-width='4' opacity='.5' paint-order='\(mode == "stroke" ? "stroke" : "normal")'"
            let guide = fixed ? "M13 25.5H45" : "M26 51H90"
            let effect = fixed ? "vector-effect='non-scaling-stroke'" : ""
            let drawing = try scene("""
            <svg width="96" height="96">
              <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
                <glyph unicode="A" d="M0 0H6V6H0Z"/></font>
                <pattern id="ink" width="8" height="8" patternUnits="userSpaceOnUse">
                  <rect width="4" height="8" fill="red"/><rect x="4" width="4" height="8" fill="blue"/>
                </pattern>
                <pattern id="pen" width="8" height="8" patternUnits="userSpaceOnUse">
                  <rect width="8" height="8" fill="lime"/>
                </pattern>
              </defs>
              <text font-family="Boxes" font-size="\(fixed ? 15 : 30)" fill="url(#ink)"
                transform="scale(\(fixed ? 2 : 1))" \(attributes)>\(stretch
                    ? "<textPath path='\(guide)' method='stretch' \(effect)>AA</textPath>"
                    : "<tspan x='\(fixed ? 13 : 26)' y='\(fixed ? 25.5 : 51)' \(effect)>AA</tspan>")</text>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "\(stretch ? "stretch" : "inline") pattern \(mode)")
            if mode == "fill-only" {
                let control = try scene("""
                <svg width="96" height="96">
                  <g opacity=".5"><rect x="26" y="33" width="18" height="18"/></g>
                  <g opacity=".5"><rect x="35" y="33" width="18" height="18"/></g>
                </svg>
                """)
                let boxes = try await compare(control, label: "independent pattern opacity groups")
                XCTAssertTrue(stride(from: 3, to: boxes.count, by: 4).allSatisfy { boxes[$0] == pixels[$0] })
            }
            var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
            for left in [26, 35] {
                for y in 31..<53 {
                    for x in (left - 2)..<(left + 20) {
                        let i = (y * 96 + x) * 4
                        let inside = (33..<51).contains(y) && (left..<(left + 18)).contains(x)
                        let stripe = (x / (fixed ? 8 : 4)).isMultiple(of: 2) ? 0 : 2
                        if mode == "fill-only" {
                            guard inside else { continue }
                            // Pattern opacity is a floating group multiplier. Quantize only the final composite.
                            let layers = (35..<44).contains(x) ? 2 : 1
                            let alpha = UInt8(((1 - pow(0.5, Double(layers))) * 255).rounded())
                            expected[i + stripe] = alpha
                            expected[i + 3] = alpha
                        } else {
                            let inner = (35..<49).contains(y) && ((left + 2)..<(left + 16)).contains(x)
                            let fill = mode == "stroke" ? inside : inner
                            expected[i + stripe] = fill ? 128 : 0
                            expected[i + 1] = fill ? 0 : 128
                            expected[i + 3] = 128
                        }
                    }
                }
            }
            XCTAssertEqual(pixels.count, expected.count)
            XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 }, mode)
        }
    }

    func testStretchedGlyphPairPixels() async throws {
        for mode in ["fill-only", "normal", "stroke", "fixed"] {
            let attributes = mode == "fill-only" ? "fill-opacity='.5'" :
                "stroke='lime' stroke-width='4' opacity='.5' paint-order='\(mode == "stroke" ? "stroke" : "normal")'"
            let fixed = mode == "fixed"
            let effect = fixed ? "vector-effect='non-scaling-stroke'" : ""
            let guide = fixed ? "M13 25.5H45" : "M26 51H90"
            let drawing = try scene("""
            <svg width="96" height="96">
              <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
                <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
              <text font-family="Boxes" font-size="\(fixed ? 15 : 30)" fill="blue"
                transform="scale(\(fixed ? 2 : 1))" \(attributes)><textPath
                path="\(guide)" method="stretch" \(effect)>AA</textPath></text>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "stretched glyph pair \(mode)")
            var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
            for left in [26, 35] {
                for y in 31..<53 {
                    for x in (left - 2)..<(left + 20) {
                        let i = (y * 96 + x) * 4
                        let inside = (33..<51).contains(y) && (left..<(left + 18)).contains(x)
                        if mode == "fill-only" {
                            guard inside else { continue }
                            let alpha = UInt8(128 + (Int(expected[i + 3]) * 127 + 127) / 255)
                            expected[i + 2] = alpha
                            expected[i + 3] = alpha
                        } else {
                            let inner = (35..<49).contains(y) && ((left + 2)..<(left + 16)).contains(x)
                            let blue = mode == "stroke" ? inside : inner
                            expected[i + 1] = blue ? 0 : 128
                            expected[i + 2] = blue ? 128 : 0
                            expected[i + 3] = 128
                        }
                    }
                }
            }
            XCTAssertEqual(pixels.count, expected.count)
            XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 }, mode)
        }
    }

    func testFixedStrokeGlyphPairPixels() async throws {
        for mode in ["stroke-only", "normal", "stroke"] {
            let attributes = mode == "stroke-only" ? "fill='none' stroke-opacity='.5'" :
                "fill='blue' opacity='.5' paint-order='\(mode)'"
            let drawing = try scene("""
            <svg width="96" height="96">
            <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
              <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
            <text x="13" y="25.5" font-family="Boxes" font-size="15" transform="scale(2)"
                  vector-effect="non-scaling-stroke" stroke="lime" stroke-width="4" \(attributes)>AA</text>
            </svg>
            """)
            let pixels = try await compare(drawing, label: "fixed glyph pair \(mode)")
            // Each 18px square has a 4px device-space pen despite scale(2).
            var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
            for left in [26, 35] {
                for y in 31..<53 {
                    for x in (left - 2)..<(left + 20) {
                        let i = (y * 96 + x) * 4
                        let rim = !(35..<49).contains(y) || !((left + 2)..<(left + 16)).contains(x)
                        if mode == "stroke-only" {
                            guard rim else { continue }
                            // Solid paint stores .5 as 128/255 before source-over.
                            let dst = Int(expected[i + 3])
                            let alpha = UInt8(128 + (dst * 127 + 127) / 255)
                            expected[i + 1] = alpha
                            expected[i + 3] = alpha
                        } else {
                            let inside = (33..<51).contains(y) && (left..<(left + 18)).contains(x)
                            let blue = mode == "stroke" ? inside : !rim
                            expected[i + 1] = blue ? 0 : 128
                            expected[i + 2] = blue ? 128 : 0
                            expected[i + 3] = 128
                        }
                    }
                }
            }
            XCTAssertEqual(pixels.count, expected.count)
            XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 }, mode)
            if mode == "stroke-only" {
                let rectangles = try scene("""
                <svg width="96" height="96" fill="none" stroke="lime" stroke-width="4" stroke-opacity=".5">
                  <rect x="26" y="33" width="18" height="18"/>
                  <rect x="35" y="33" width="18" height="18"/>
                </svg>
                """)
                let control = try await compare(rectangles, label: "independent stroke pair")
                XCTAssertTrue(control == pixels)
            }
        }
    }

    func testStrokeFirstGlyphPairPixels() async throws {
        let drawing = try scene("""
        <svg width="96" height="96">
        <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
        <text x="26" y="51" font-family="Boxes" font-size="30" opacity=".5"
              fill="blue" stroke="lime" stroke-width="4" paint-order="markers stroke fill">AA</text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "stroke first glyph pair")
        // Each opaque fill hides its own inner stroke. The second glyph's
        // outer stroke covers the first fill. Apply opacity once to the pair.
        var expected = [UInt8](repeating: 0, count: 96 * 96 * 4)
        for left in [26, 35] {
            for y in 31..<53 {
                for x in (left - 2)..<(left + 20) {
                    let i = (y * 96 + x) * 4
                    let fill = (left..<(left + 18)).contains(x) && (33..<51).contains(y)
                    expected[i + 1] = fill ? 0 : 128
                    expected[i + 2] = fill ? 128 : 0
                    expected[i + 3] = 128
                }
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testOverlappingTextPaintOrder() async throws {
        let drawing = try scene("""
        <svg version="1.1" width="64" height="48">
          <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
            <glyph unicode="A" d="M0 0H6V6H0Z"/>
          </font></defs>
          <text x="8" y="32" font-family="Boxes" font-size="30"
                fill="blue" stroke="fuchsia" stroke-width="4">AA</text>
        </svg>
        """)
        let bytes = try await compare(drawing, label: "overlap order")
        // The second glyph covers the right stroke of the first with blue.
        for x in 24..<28 {
            let i = 4 * (22 * 64 + x)
            XCTAssertEqual(Array(bytes[i..<(i + 4)]), [0, 0, 255, 255])
        }
    }

    func testScriptKeywordOutlinePixels() async throws {
        let drawing = try scene("""
        <svg width="80" height="48" fill="red" font-family="Boxes" font-size="30">
          <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
            <glyph unicode="A" d="M0 0H3V5H0Z"/>
          </font></defs>
          <text x="8" y="30">A<tspan baseline-shift="sub">A</tspan><tspan baseline-shift="super">A</tspan>A</text>
        </svg>
        """)
        let pixels = try await compare(drawing, label: "script outline")
        var expected = [UInt8](repeating: 0, count: 80 * 48 * 4)
        for (x, baseline) in [(8, 30), (23, 36), (38, 20), (53, 30)] {
            for y in (baseline - 15)..<baseline {
                for column in x..<(x + 9) {
                    let i = (y * 80 + column) * 4
                    expected[i] = 255
                    expected[i + 3] = 255
                }
            }
        }
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }

    func testOutlineSubstitutionAndSpacingPixels() throws {
        let defs = """
        <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H3V5H0Z"/>
          <glyph unicode=" " horiz-adv-x="2"/>
          <glyph id="tall" horiz-adv-x="6" d="M0 0H4V8H0Z"/>
          <glyph unicode="AA" horiz-adv-x="8" d="M0 0H7V3H0Z"/>
        </font><altGlyphDef id="replacement"><glyphRef href="#tall"/></altGlyphDef></defs>
        """
        func check(_ content: String, _ boxes: [(Int, Int, Int, Int)]) throws {
            let drawing = try scene("""
            <svg width="100" height="40" font-family="Boxes" font-size="20" fill="red">
            \(defs)\(content)</svg>
            """)
            let pixels = try bitmapPixels(drawing, 100, 40)
            var expected = [UInt8](repeating: 0, count: 100 * 40 * 4)
            for (x, baseline, width, height) in boxes {
                for row in (baseline - height)..<baseline {
                    for column in x..<(x + width) {
                        let offset = (row * 100 + column) * 4
                        expected[offset] = 255
                        expected[offset + 3] = 255
                    }
                }
            }
            let mismatch = zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 }
            XCTAssertNil(mismatch, content)
        }
        try check("""
        <text x="60" y="24" text-anchor="end"><altGlyph href="#replacement">A</altGlyph>
        <altGlyph href="#tall">A</altGlyph>AA</text>
        """, [(20, 24, 8, 16), (32, 24, 8, 16), (44, 24, 14, 6)])
        try check("""
        <text x="40" y="24" text-anchor="middle">A<tspan baseline-shift="4">A</tspan></text>
        """, [(30, 24, 6, 10), (40, 20, 6, 10)])
        try check("""
        <text x="10" y="24" word-spacing="6" letter-spacing="2">A A</text>
        """, [(10, 24, 6, 10), (34, 24, 6, 10)])
        try check("""
        <text x="10" y="24" textLength="40" lengthAdjust="spacing">A A</text>
        """, [(10, 24, 6, 10), (40, 24, 6, 10)])
    }
}

extension ComparisonTests {
    func testReferencedContentAndViewportPixels() throws {
        let xml = ##"""
        <svg version="1.1" width="80" height="20">
          <style>.source > rect:first-child { fill: red }
            .source > rect + rect { fill: lime }
            #host rect { fill: black }</style>
          <defs>
            <g class="source" display="none">
              <rect id="a" width="8" height="8"/>
              <rect id="b" width="8" height="8"/>
            </g>
            <marker id="mark" display="none" markerUnits="userSpaceOnUse" markerWidth="8" markerHeight="8">
              <rect width="8" height="8" fill="blue"/>
              <rect width="8" height="8" fill="red" display="none"/>
            </marker>
          </defs>
          <use id="host" href="#a" x="2" y="2"/>
          <use href="#b" x="14" y="2"/>
          <path d="M20 2H26" fill="none" marker-end="url(#mark)"/>
          <switch>
            <rect requiredFeatures="http://www.w3.org/TR/SVG11/feature#BasicText" x="38" y="2"
                  width="8" height="8" fill="red"/>
            <rect width="80" height="20"/>
          </switch>
          <image href="outer.svg" x="50" y="2" width="12" height="16"/>
          <image href="fixed.svg" x="66" y="2" width="12" height="16"/>
        </svg>
        """##
        func resource(_ xml: String) -> SVGResource { SVGResource(bytes: Data(xml.utf8), revision: "1") }
        let doc = try SVGDocument(data: Data(xml.utf8), source: "fixture.svg", limits: SVGLimits())
        let drawing = try doc.scene(resources: [
            "outer.svg": resource("<svg><image href='inner.svg' width='100%' height='100%'/></svg>"),
            "inner.svg": resource("<svg><rect width='100%' height='100%' fill='lime'/></svg>"),
            "fixed.svg": resource("<svg viewBox='0 0 2 1'><rect width='2' height='1' fill='blue'/></svg>")
        ], text: SVGHarfBuzzProvider())
        let actual = try bitmapPixels(drawing, 80, 20)
        var expected = [UInt8](repeating: 0, count: 80 * 20 * 4)
        // The dimensionless image fills its viewport. The 2:1 viewBox meets
        // the same viewport with five transparent rows above and below.
        for (x, y, w, h, channel) in [(2, 2, 8, 8, 0), (14, 2, 8, 8, 1), (26, 2, 8, 8, 2),
                                      (38, 2, 8, 8, 0), (50, 2, 12, 16, 1), (66, 7, 12, 6, 2)] {
            for row in y..<(y + h) {
                for col in x..<(x + w) {
                    let offset = (row * 80 + col) * 4
                    expected[offset + channel] = 255
                    expected[offset + 3] = 255
                }
            }
        }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertNil(zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }
}

extension ComparisonTests {
    func testExternalPaintAndNullFilterPixels() throws {
        let xml = ##"""
        <svg version="1.1" width="64" height="32">
          <linearGradient id="ink">
            <stop stop-color="blue"/><stop offset=".5" stop-color="blue"/>
            <stop offset=".5" stop-color="red"/><stop offset="1" stop-color="red"/>
          </linearGradient>
          <use href="external.svg#items" fill="url(#ink)" color="lime"/>
          <use href="external.svg#fallback" fill="url(#absent) blue"/>
          <filter id="empty"/>
          <filter id="small" x="40%" y="40%" width="20%" height="20%"/>
          <rect y="16" width="48" height="8" fill="lime"/>
          <rect y="16" width="16" height="16" fill="red" filter="url(#empty)"/>
          <rect x="16" y="16" width="16" height="16" fill="red" filter="url(#small)"/>
          <rect x="32" y="16" width="16" height="16" fill="red" filter="url(#missing)"/>
          <rect x="48" y="16" width="16" height="16" fill="red" filter="url(#missing) blur(1px)"/>
        </svg>
        """##
        let external = ##"""
        <svg color="black">
          <linearGradient id="ink"><stop stop-color="red"/><stop offset="1" stop-color="red"/></linearGradient>
          <linearGradient id="absent"><stop stop-color="lime"/></linearGradient>
          <g id="items">
            <rect width="16" height="16"/>
            <rect x="16" width="16" height="16" fill="currentColor"/>
            <rect x="32" width="16" height="16" fill="url(#ink)"/>
          </g>
          <rect id="fallback" x="48" width="16" height="16"/>
        </svg>
        """##
        let document = try SVGDocument(data: Data(xml.utf8), source: "host.svg", limits: SVGLimits())
        let drawing = try document.scene(resources: [
            "external.svg": SVGResource(bytes: Data(external.utf8), revision: "1")
        ])
        let pixels = try bitmapPixels(drawing, 64, 32)
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for row in 0..<32 {
            for column in 0..<64 {
                let channel: Int
                if row < 16 {
                    channel = [2, 0, 1, 1, 0, 0, 2, 2][column / 8]
                } else if column >= 48 {
                    channel = 0
                } else if row < 24 {
                    channel = 1
                } else { continue }
                let i = 4 * (row * 64 + column)
                expected[i + channel] = 255
                expected[i + 3] = 255
            }
        }
        XCTAssertEqual(pixels.count, expected.count)
        XCTAssertNil(zip(pixels, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }
}

extension ComparisonTests {
    func testExternalPatternPixels() throws {
        let host = ##"""
        <svg width="48" height="16">
          <pattern id="cell" width="8" height="8" patternUnits="userSpaceOnUse">
            <image href="red.png" width="4" height="4" image-rendering="pixelated"/>
            <rect y="4" width="4" height="4" fill="blue"/>
          </pattern>
          <pattern id="ink" width="8" height="8" patternUnits="userSpaceOnUse">
            <rect width="8" height="8" fill="url(#cell)"/>
          </pattern>
          <pattern id="empty" width="1" height="1"/>
          <use href="sub/items.svg#pair" fill="url(#ink) yellow"/>
          <use href="sub/items.svg#last" fill="url(#empty) blue"/>
        </svg>
        """##
        let items = ##"""
        <svg>
          <pattern id="ink" width="8" height="8" patternUnits="userSpaceOnUse">
            <rect width="8" height="8" fill="lime"/>
          </pattern>
          <g id="pair">
            <rect width="16" height="16"/>
            <rect x="16" width="16" height="16" fill="url(#ink)"/>
          </g>
          <rect id="last" x="32" width="16" height="16"/>
        </svg>
        """##
        let red = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
        let resources = [
            "red.png": SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: red)), revision: "1"),
            "sub/items.svg": SVGResource(bytes: Data(items.utf8), revision: "1")
        ]
        func build(_ pixels: Int) throws -> SVGScene {
            let doc = try SVGDocument(data: Data(host.utf8), source: "host.svg", limits: SVGLimits(decodedPixels: pixels))
            return try doc.scene(resources: resources, text: SVGHarfBuzzProvider())
        }
        let actual = try bitmapPixels(build(1), 48, 16)
        var expected = [UInt8](repeating: 0, count: 48 * 16 * 4)
        for y in 0..<16 {
            for x in 0..<48 {
                if x < 16 && x % 8 >= 4 { continue }
                let channel = x < 16 ? (y % 8 < 4 ? 0 : 2) : (x < 32 ? 1 : 2)
                let index = 4 * (48 * y + x)
                expected[index + channel] = 255
                expected[index + 3] = 255
            }
        }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertNil(zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 })
        XCTAssertThrowsError(try build(0)) { error in
            guard case SVGError.limitExceeded = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
}

extension ComparisonTests {
    func testSVG11CurrentColorPixels() throws {
        let xml = ##"""
        <svg version="1.1" width="64" height="16">
          <defs><rect id="instance" width="12" height="12" color="red"/></defs>
          <g fill="currentColor" color="lime">
            <rect width="12" height="12" color="red"/>
            <rect x="16" width="12" height="12" color="red" fill="currentColor"/>
            <use href="#instance" x="32"/>
            <g style="color:blue;fill:url(#absent) currentColor">
              <path color="red" d="M48 0h12v12H48Z"/>
            </g>
          </g>
        </svg>
        """##
        let actual = try bitmapPixels(scene(xml), 64, 16)
        var expected = [UInt8](repeating: 0, count: 64 * 16 * 4)
        for (slot, channel) in [1, 0, 1, 2].enumerated() {
            for y in 0..<12 {
                for x in 0..<12 {
                    let index = (y * 64 + 16 * slot + x) * 4
                    expected[index + channel] = 255
                    expected[index + 3] = 255
                }
            }
        }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertNil(zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }
}

extension ComparisonTests {
    func testSVGSystemColorPixels() throws {
        // Simulate UI foregrounds with solid bars to exclude font and hinting differences.
        let xml = ##"""
        <svg version="1.1" width="48" height="16">
          <style>.menu { fill:var(--panel); color:MenuText; --panel: Menu }</style>
          <rect width="12" height="12" fill="Window"/>
          <rect x="2" y="4" width="8" height="4" fill="WindowText"/>
          <g class="menu">
            <rect x="12" width="12" height="12"/>
            <rect x="14" y="4" width="8" height="4" fill="currentColor"/>
          </g>
          <rect x="24" width="12" height="12" fill="ActiveCaption"/>
          <rect x="26" y="4" width="8" height="4" fill="CaptionText"/>
          <rect x="36" width="12" height="12" fill="url(#missing) BUTTONFACE"/>
          <path d="M38 6h8" stroke="ButtonText" stroke-width="4"/>
        </svg>
        """##
        let actual = try bitmapPixels(scene(xml), 48, 16)
        let backgrounds: [[UInt8]] = [[255,255,255], [240,240,240], [0,80,160], [224,224,224]]
        var expected = [UInt8](repeating: 0, count: 48 * 16 * 4)
        for y in 0..<12 {
            for x in 0..<48 {
                let index = (48 * y + x) * 4
                let bar = (2..<10).contains(x % 12) && (4..<8).contains(y)
                for c in 0..<3 {
                    expected[index + c] = bar ? (x / 12 == 2 ? 255 : 0) : backgrounds[x / 12][c]
                }
                expected[index + 3] = 255
            }
        }
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertNil(zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 })
    }
}

extension ComparisonTests {
    func testSVGGrayGammaPixels() throws {
        // Identical 4 × 1 gray + alpha samples, with different PNG encoding exponents.
        let rows: [(Double, String)] = [
            (0.3, "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAHUw/7TdUgAAABFJREFUeJxjaPjv0MD4/z8DABQBBD/QOpPTAAAAAElFTkSuQmCC"),
            (1, "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAYagMeiWXwAAABFJREFUeJxjaPjv0MD4/z8DABQBBD/QOpPTAAAAAElFTkSuQmCC"),
            (2, "iVBORw0KGgoAAAANSUhEUgAAAAQAAAABCAQAAABTNcdGAAAABGdBTUEAAw1AShHhyQAAABFJREFUeJxjaPjv0MD4/z8DABQBBD/QOpPTAAAAAElFTkSuQmCC")
        ]
        var xml = "<svg width='4' height='3'>"
        var expected = [UInt8]()
        for (y, row) in rows.enumerated() {
            xml += "<image y='\(y)' width='4' height='1' href='data:image/png;base64,\(row.1)'/>"
            for (gray, alpha) in [(128, 255), (64, 128), (1, 255), (255, 0)] {
                let light = pow(Double(gray) / 255, 1 / row.0)
                let srgb = light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
                let value = UInt8((Int((srgb * 255).rounded()) * alpha + 127) / 255)
                expected += [value, value, value, UInt8(alpha)]
            }
        }
        XCTAssertEqual(try bitmapPixels(scene(xml + "</svg>"), 4, 3), expected)
    }
}

extension ComparisonTests {
    func testSVGColorGammaPixels() throws {
        let rows: [(Double, String)] = [
            (1, "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAIAAACUgoPjAAAABGdBTUEAAYagMeiWXwAAABJJREFUeJxjaHBgVDjwn6FBAAAQHQMxQMxmcQAAAABJRU5ErkJggg=="),
            (1, "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAMAAAAsPuSGAAAABGdBTUEAAYagMeiWXwAAAAlQTFRFgEABIMD/AIAQfFRD5QAAAAN0Uk5T/4AAf21oeAAAAAxJREFUeJxjYGBkAgAACAAENuCwpgAAAABJRU5ErkJggg=="),
            (0.45, "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAABGdBTUEAAK/INwWK6QAAABVJREFUeJxjaHBg/K9w4H8DQ4MAAwAiKASwS+RsfgAAAABJRU5ErkJggg=="),
            (0.5, "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAABGdBTUEAAMNQAJm1NAAAABVJREFUeJxjaHBg/K9w4H8DQ4MAAwAiKASwS+RsfgAAAABJRU5ErkJggg=="),
            (2, "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAMAAAAsPuSGAAAABGdBTUEAAw1AShHhyQAAAAlQTFRFgEABIMD/AIAQfFRD5QAAAAN0Uk5T/4AAf21oeAAAAAxJREFUeJxjYGBkAgAACAAENuCwpgAAAABJRU5ErkJggg==")
        ]
        var xml = "<svg width='3' height='5'>"
        var expected = [UInt8]()
        for (y, row) in rows.enumerated() {
            xml += "<image y='\(y)' width='3' height='1' href='data:image/png;base64,\(row.1)'/>"
            for (i, rgb) in [[128, 64, 1], [32, 192, 255], [0, 128, 16]].enumerated() {
                let alpha = y == 0 ? 255 : [255, 128, 0][i]
                for channel in rgb {
                    let light = pow(Double(channel) / 255, 1 / row.0)
                    let srgb = light <= 0.0031308 ? 12.92 * light : 1.055 * pow(light, 1 / 2.4) - 0.055
                    expected.append(UInt8((Int((srgb * 255).rounded()) * alpha + 127) / 255))
                }
                expected.append(UInt8(alpha))
            }
        }
        XCTAssertEqual(try bitmapPixels(scene(xml + "</svg>"), 3, 5), expected)
    }
}

extension ComparisonTests {
    func testPNGColorSignedConvolution() throws {
        // gAMA 0.45. Eight equal neighbors almost cancel the center in linear RGB.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAADCAYAAABWKLW/AAAABGdBTUEAAK/INwWK6QAAABhJREFUeJxjOPz22H8YZgAROx/sQXBgGABZ7B79iru+7AAAAABJRU5ErkJggg=="
        let xml = """
        <svg width="3" height="3">
          <filter id="sharp" filterUnits="userSpaceOnUse" x="0" y="0" width="3" height="3">
            <feConvolveMatrix order="3" kernelMatrix="-1 -1 -1 -1 9 -1 -1 -1 -1"
                              edgeMode="duplicate" color-interpolation-filters="linearRGB"/>
          </filter>
          <image width="3" height="3" href="data:image/png;base64,\(png)" filter="url(#sharp)"/>
        </svg>
        """
        func encode(_ v: Double) -> UInt8 {
            let x = min(1, max(0, v))
            let encoded = x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
            return UInt8((encoded * 255).rounded())
        }
        func sample(_ value: Double) -> Double {
            let c = Double(encode(pow(value / 255, 1 / 0.45))) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let center = [185.0, 224, 188].map(sample)
        let outer = [195.0, 237, 198].map(sample)
        var expected = [UInt8]()
        for i in 0..<9 {
            // With duplicated edges every outer footprint sees the center once.
            for (c, o) in zip(center, outer) {
                expected.append(encode(i == 4 ? 9 * c - 8 * o : 2 * o - c))
            }
            expected.append(255)
        }
        XCTAssertEqual(try bitmapPixels(scene(xml), 3, 3), expected)
    }

    func testPNGColorChromaticityAndOpacity() throws {
        // sign.png primaries and gAMA, synthetic straight RGBA. Independent
        // D65-adapted RGB matrix gives (164,165,205), (0,202,253) before alpha.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAABCAYAAAAb4BS0AAAABGdBTUEAANkDQtZPoQAAACBjSFJNAAB6JQAAgIMAAPQkAACEzwAAbV8AAOhqAAA8iwAAG1ep7YEWAAAAFUlEQVR4nGOYPPnwf4UD/xsYGgQYAC4xBdhHctVwAAAAAElFTkSuQmCC"
        let image = "<image width='3' height='1' href='data:image/png;base64,\(png)'/>"
        let xml = "<svg width='3' height='1'>\(image)</svg>"
        XCTAssertEqual(try bitmapPixels(scene(xml), 3, 1), [164,165,205,255, 0,101,127,128, 0,0,0,0])
    }
}

extension ComparisonTests {
    func testLinearBlendShapeChannels() throws {
        // Exact byte inputs after premultiplication, including the dark
        // segment of the sRGB transfer function and unequal layer alphas.
        let xml = """
        <svg width="4" height="1">
          <rect width="4" height="1" fill="#0960c0" fill-opacity=".666666667"/>
          <g color-interpolation="linearRGB" fill="#f00330" fill-opacity=".333333333">
            <rect width="1" height="1"/>
            <rect x="1" width="1" height="1" color-interpolation="sRGB"/>
            <rect x="2" width="1" height="1" color-interpolation="inherit"/>
          </g>
        </svg>
        """
        func decode(_ byte: Double) -> Double {
            let v = byte / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let source = [240.0, 3, 48], backdrop = [9.0, 96, 192]
        let a = 1.0 / 3, b = (1 - a) * 2 / 3
        let alpha = a + b
        var linear = [UInt8](), srgb = [UInt8]()
        for (fg, bg) in zip(source, backdrop) {
            let v = (decode(fg) * a + decode(bg) * b) / alpha
            let encoded = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
            linear.append(UInt8((encoded * alpha * 255).rounded()))
            srgb.append(UInt8((fg * a + bg * b).rounded()))
        }
        linear.append(UInt8((alpha * 255).rounded()))
        srgb.append(UInt8((alpha * 255).rounded()))
        let expected = linear + srgb + linear + [6, 64, 128, 170]
        XCTAssertEqual(try bitmapPixels(scene(xml), 4, 1), expected)
    }

    func testShapeLinearSourceOver() throws {
        let xml = """
        <svg width="6" height="1">
          <rect width="4" height="1" fill="black"/>
          <rect x="4" width="1" height="1" fill="blue" fill-opacity=".5"/>
          <g color-interpolation="linearRGB" fill="white" fill-opacity=".5">
            <rect width="1" height="1" color-interpolation="linearRGB"/>
            <rect x="1" width="1" height="1" color-interpolation="inherit"/>
            <rect x="2" width="1" height="1" color-interpolation="sRGB"/>
            <rect x="3" width="1" height="1" color-interpolation="auto"/>
            <rect x="4" width="2" height="1" fill="red"/>
          </g>
        </svg>
        """
        // The ordinary solid brush packs half opacity as 128/255. Compute
        // source-over from those inputs, including the unrounded output alpha.
        func encoded(_ light: Double, alpha: Double = 1) -> UInt8 {
            UInt8(((1.055 * pow(light, 1 / 2.4) - 0.055) * alpha * 255).rounded())
        }
        let a = 128.0 / 255
        let alpha = a + a * (1 - a)
        let gray = encoded(a)
        let red = encoded(a / alpha, alpha: alpha)
        let blue = encoded(a * (1 - a) / alpha, alpha: alpha)
        let expected: [UInt8] = [gray, gray, gray, 255, gray, gray, gray, 255,
                                 128, 128, 128, 255, 128, 128, 128, 255,
                                 red, 0, blue, UInt8((alpha * 255).rounded()), 128, 0, 0, 128]
        XCTAssertEqual(try bitmapPixels(scene(xml), 6, 1), expected)
    }
}

extension ComparisonTests {
    func testSVG11RadialFocusNearTangentPixel() async throws {
        // The focus is on the rim, but no pixel center coincides with it.
        // Binary fractions keep all authored coordinates exactly representable.
        let inset = 1.0 / 65536, cross = 1.0 / 64
        for (ux, uy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
            let cx = 16.5 - ux * inset - uy * cross
            let cy = 16.5 - uy * inset + ux * cross
            let fx = cx - 15 * ux, fy = cy - 15 * uy
            let xml = """
            <svg version="1.1" width="33" height="33">
              <radialGradient id="g" gradientUnits="userSpaceOnUse" cx="\(cx)" cy="\(cy)" r="15" fx="\(fx)" fy="\(fy)">
                <stop stop-color="red"/><stop offset="1" stop-color="red" stop-opacity="0"/>
              </radialGradient>
              <rect width="33" height="33" fill="url(#g)"/>
            </svg>
            """
            let pixels = try await compare(scene(xml), label: "near tangent \(ux) \(uy)",
                replayRegions: [PixelRegion(x: 1, y: 1, width: 31, height: 31)])
            var peak = [0, 0, 0, 0]
            for y in 0..<33 {
                for x in 0..<33 {
                    let dx = Double(x) + 0.5 - fx, dy = Double(y) + 0.5 - fy
                    let diameter = 30 * (dx * ux + dy * uy)
                    let t = diameter > 0 ? min(1, (dx * dx + dy * dy) / diameter) : 1
                    let alpha = Int((255 * (1 - t)).rounded())
                    for (c, expected) in [alpha, 0, 0, alpha].enumerated() {
                        peak[c] = max(peak[c], abs(Int(pixels[(33 * y + x) * 4 + c]) - expected))
                    }
                }
            }
            XCTAssertEqual(peak, [0, 0, 0, 0], "focus (\(fx), \(fy))")
        }
    }

    func testSVG11RadialFocus() async throws {
        // At a point focus on the rim, every intermediate circle touches F.
        // Its diameter along FC is 2tR, so projecting FP onto FC gives t.
        let norm = sqrt(10.0)
        let cases: [(Double, Double, Double, Double)] = [
            (28, 32, 0.6, 0.8), (36, 16, 1, 0), (4, 0, -0.6, -0.8), (20, 28, 1 / norm, 3 / norm)
        ]
        for (fx, fy, ux, uy) in cases {
            let xml = """
            <svg version="1.1" width="32" height="32">
              <radialGradient id="base" gradientUnits="userSpaceOnUse" cx="16" cy="16" r="10" fx="\(fx)" fy="\(fy)">
                <stop stop-color="red"/><stop offset="1" stop-color="red" stop-opacity="0"/>
              </radialGradient>
              <radialGradient id="g" href="#base"/>
              <rect width="32" height="32" fill="url(#g)"/>
            </svg>
            """
            let metal = try await compare(scene(xml), label: "svg11-radial-\(fx)")
            var maxError = 0
            for y in 0..<32 {
                for x in 0..<32 {
                    let dx = Double(x) - 15.5 - 10 * ux, dy = Double(y) - 15.5 - 10 * uy
                    let diameter = -20 * (dx * ux + dy * uy)
                    let t = diameter > 0 ? min(1, (dx * dx + dy * dy) / diameter) : 1
                    let alpha = Int((255 * (1 - t)).rounded())
                    let i = (32 * y + x) * 4
                    for (channel, expected) in [alpha, 0, 0, alpha].enumerated() {
                        maxError = max(maxError, abs(Int(metal[i + channel]) - expected))
                    }
                }
            }
            XCTAssertLessThanOrEqual(maxError, 1, "focus (\(fx), \(fy))")
        }
    }
}

// Independent areas of the source-only, overlap and backdrop-only regions.
func porterDuffWeights(_ op: String, _ a: Double, _ b: Double) -> (Double, Double) {
    let both = a*b, frontOnly = a - both, backOnly = b - both
    switch op {
    case "over": return (a, backOnly)
    case "in": return (both, 0)
    case "out": return (frontOnly, 0)
    case "atop": return (both, backOnly)
    case "xor": return (frontOnly, backOnly)
    default: preconditionFailure("unexpected test operator")
    }
}

extension ComparisonTests {
    func testMarkerHalfPixelCoverage() async throws {
        let drawing = try scene("""
        <svg width="272" height="176">
          <marker id="triangle" markerWidth="100" markerHeight="100">
            <path d="M0 0L200 200V250H0Z" fill="green"/>
          </marker>
          <marker id="square" markerWidth="10" markerHeight="10">
            <rect width="50" height="55" fill="blue"/>
          </marker>
          <path d="M100 0L125 25" fill="none" marker-end="url(#triangle)"/>
          <path d="M150 140H250" stroke="black" marker-end="url(#square)"/>
          <polygon points="10,160 50,160 100,160" stroke="black" marker-start="url(#square)"/>
        </svg>
        """)
        let regions = try [PixelRegion(x: 149, y: 49, width: 104, height: 98),
                           PixelRegion(x: 3, y: 151, width: 108, height: 21)]
        let actual = try await compare(drawing, label: "marker-half-pixel", replayRegions: regions)
        var expected = [UInt8](repeating: 0, count: 272 * 176 * 4)
        for row in 0..<100 {
            for col in 0...row {
                let i = ((25 + row) * 272 + 125 + col) * 4
                expected[i + 1] = col == row ? 64 : 128
                expected[i + 3] = col == row ? 128 : 255
            }
        }
        // A horizontal stroke centered on an integer covers two half rows.
        // Traversing it back to the start does not double that coverage.
        for (left, right, y, marker) in [(150, 250, 140, 250), (10, 100, 160, 10)] {
            for row in (y - 1)...y {
                for x in left..<right { expected[(row * 272 + x) * 4 + 3] = 128 }
            }
            for row in y..<(y + 10) {
                for x in marker..<(marker + 10) {
                    let i = (row * 272 + x) * 4
                    expected[i + 2] = 255
                    expected[i + 3] = 255
                }
            }
        }
        XCTAssertTrue(actual.elementsEqual(expected))
    }
}
