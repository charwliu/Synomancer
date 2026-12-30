import Foundation
@_spi(Rendering) import GraphicsCore
@_spi(FontTables) import GraphicsCoreHB
import ImageIO
import Metal
import MVG
@_spi(Testing) import SVG
import SVGHBText
import SVGRenderer
import XCTest

/// External fixtures only. Tests/run-resvg.py pins, validates and selects the inputs.
@MainActor
final class ResvgSuiteTests: XCTestCase {
    private static let hugeGaussianBlur = ResvgPixelReference.hugeGaussianBlur.rawValue
    private static let rotatedVerticalCases: Set<String> = [
        "text/writing-mode/tb-with-rotate.svg", "text/writing-mode/tb-with-rotate-and-underline.svg",
    ]
    private static let circularText = "text/textPath/complex.svg"
    private static let shiftedRotatedText = "text/textPath/with-baseline-shift-and-rotate.svg"
    private static let coordinateAnchor = "text/text-anchor/coordinates-list.svg"
    private static let negativeLetterSpacing = "text/letter-spacing/large-negative.svg"
    private static let negativeWordSpacing = "text/word-spacing/large-negative.svg"
    private static let fontShorthand = "text/font/simple-case.svg"
    private static let japaneseFallback = "text/text/xml-lang=ja.svg"
    private static let emojis = "text/text/emojis.svg"
    private static let percentageKerning = "text/kerning/10percent.svg"
    private static let kerningOrigins = [21.76, 68.448, 115.52, 160.912]
    private static let verticalLength = "text/lengthAdjust/vertical.svg"
    private static let colorDodge = "painting/mix-blend-mode/color-dodge.svg"
    private static let arcLineJoin = "painting/stroke-linejoin/arcs.svg"
    private static let clippedMiterJoin = "painting/stroke-linejoin/miter-clip.svg"
    private static let squarePointCaps = "painting/stroke-linecap/zero-length-path-with-square.svg"
    private static let lineGradientFallback = "painting/stroke/gradient-with-objectBoundingBox-and-fallback-on-lines.svg"
    private static let negativeStrokeWidth = "painting/stroke-width/negative.svg"
    private static let gradientUnitsFallback = "paint-servers/radialGradient/invalid-gradientUnits.svg"
    private static let singularPatternTransform = "paint-servers/pattern/invalid-patternTransform.svg"
    private static let patternOverflow = "paint-servers/pattern/overflow=visible.svg"
    private static let usePatternBounds = "painting/context/with-pattern-objectBoundingBox-in-use.svg"
    private static let nestedPattern = "paint-servers/pattern/out-of-order-referencing.svg"
    private static let repeatFilterURL = "filters/filter-functions/two-exact-urls.svg"
    private static let grayscaleAfterURL = "filters/filter-functions/url-and-grayscale.svg"
    private static let rootFilter = "filters/filter/on-the-root-svg.svg"
    private static let fractionalBlurCrop = "filters/filter/with-subregion-1.svg"
    private static let viewBoxCircleClip = "masking/clipPath/circle-shorthand-with-view-box.svg"
    private static let rootViewBoxClip = "masking/clipPath/on-the-root-svg-without-size.svg"
    private static let autoSizeVectorImages: Set<String> = [
        "structure/image/no-height-on-svg.svg", "structure/image/no-width-on-svg.svg",
        "structure/image/no-width-and-height-on-svg.svg",
    ]
    private static let markerOutlines: Set<String> = [
        "target-with-subpaths-1.svg", "target-with-subpaths-2.svg", "with-viewBox-1.svg", "with-viewBox-2.svg",
        "marker-on-rect.svg", "marker-on-rounded-rect.svg", "marker-on-circle.svg",
    ]

    private struct Selection: Decodable {
        let root: String
        let cases: [String]
        let survey: Bool
        let textBackend: String?
        let fontProfile: String?
        let fontFiles: [String]?
        let referenceImages: [String: String]?
        let controlImages: [String: String]?
        let equivalentCases: Set<String>?
        let whiteMatteCases: Set<String>?
        let filterAlphaProbes: [String: [FilterAlphaProbe]]?
        let expectedStatuses: [String: [String: String]]?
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
        var equivalentPixels: Bool?
        var equivalentMean: Double?
        var equivalentOutliers: Double?
        var alphaSamples: [AlphaSample]?
        var filterAlphaSamples: [Int]?
        var referenceAlphaSamples: [Int]?
    }

    private struct AlphaSample: Encodable {
        let x, y: Int
        let reference, rendered, gaussian: Int
    }

    private struct FilterAlphaProbe: Decodable {
        let x, y, minimum, maximum: Int

        func accepts(_ alpha: Int) -> Bool { minimum <= alpha && alpha <= maximum }
    }

    private func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
    }

    // Synthetic 1x1 indexed PNG. PLTE = (0,128,0), tRNS = 128.
    private static let paletteProbe = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAMAAAAoyzS7AAAAA1BMVEUAgACc+aWRAAAAAXRSTlOArV5bRgAAAApJREFUeJxjYAAAAAIAAUivpHEAAAAASUVORK5CYII=")!

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    // Some ImageIO versions report straight RGBA for premultiplied indexed
    // PNGs. Use the file's PLTE/tRNS bytes as evidence, never renderer output.
    private func mislabeledPalette(_ data: Data, _ image: CGImage, _ provider: CGDataProvider) -> Bool {
        guard data.count > 25, data[25] == 3, let raw = provider.data else { return false }
        var palette: [UInt8] = [], alpha: [UInt8] = []
        var i = 8
        while i + 12 <= data.count {
            let size = data[i..<i+4].reduce(0) { $0 * 256 + Int($1) }
            guard size <= data.count - i - 12 else { return false }
            let type = String(decoding: data[i+4..<i+8], as: UTF8.self)
            if type == "IDAT" { break }
            if type == "PLTE" { palette = Array(data[i+8..<i+8+size]) }
            if type == "tRNS" { alpha = Array(data[i+8..<i+8+size]) }
            i += size + 12
        }
        guard alpha.contains(where: { $0 > 0 && $0 < 255 }), palette.count >= 3 * alpha.count,
              CFDataGetLength(raw) >= image.bytesPerRow * image.height,
              let bytes = CFDataGetBytePtr(raw) else { return false }
        defer { withExtendedLifetime(raw) {} }
        var straight = Set<SIMD4<UInt8>>(), multiplied = Set<SIMD4<UInt8>>()
        for (index, a) in alpha.enumerated() where a > 0 && a < 255 {
            let j = index * 3
            func scale(_ v: UInt8) -> UInt8 { UInt8((Int(v) * Int(a) + 127) / 255) }
            straight.insert(.init(palette[j], palette[j+1], palette[j+2], a))
            multiplied.insert(.init(scale(palette[j]), scale(palette[j+1]), scale(palette[j+2]), a))
        }
        for y in 0..<image.height {
            let row = bytes + y * image.bytesPerRow
            for x in stride(from: 0, to: image.width * 4, by: 4) where row[x+3] > 0 && row[x+3] < 255 {
                let pixel = SIMD4(row[x], row[x+1], row[x+2], row[x+3])
                if straight.contains(pixel) != multiplied.contains(pixel) { return multiplied.contains(pixel) }
            }
        }
        return false
    }

    private func referenceImage(_ data: Data) throws -> CGImage {
        let image = try XCTUnwrap(Self.decode(data))
        guard image.bitmapInfo.rawValue == CGImageAlphaInfo.last.rawValue,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              let provider = image.dataProvider, let space = image.colorSpace,
              mislabeledPalette(data, image, provider) else { return image }
        return try XCTUnwrap(CGImage(width: image.width, height: image.height, bitsPerComponent: 8,
            bitsPerPixel: 32, bytesPerRow: image.bytesPerRow, space: space,
            bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: image.renderingIntent))
    }

    func testIndexedReferenceAlpha() throws {
        let ctx = try bitmap(1, 1)
        ctx.draw(try referenceImage(Self.paletteProbe), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.flush()
        XCTAssertEqual(Array(UnsafeRawBufferPointer(start: ctx.data, count: 4)), [0, 64, 0, 128])
    }

    private func hugeGaussianBlurSamples(_ bytes: [UInt8], reference: CGContext) -> [AlphaSample] {
        let width = reference.width, height = reference.height
        guard width == 500, height == 500 else {
            XCTFail("Unexpected huge blur reference dimensions: \(width) × \(height)")
            return []
        }
        let expected = reference.data!.assumingMemoryBound(to: UInt8.self)
        // The pinned fixture projects its 200-unit viewBox onto 500 pixels.
        // Its solid rectangle covers 50..<450, and the default filter region
        // clips to 10..<490. The frame lies outside every probe below.
        return [(8, 8), (10, 10), (50, 50), (125, 125), (10, 250),
                (125, 250), (250, 250), (489, 489), (491, 491)].map { x, y in
            let offset = (y * width + x) * 4 + 3
            let alpha = 255 * ResvgPixelReference.hugeGaussianAlpha(x: x, y: y)
            return AlphaSample(x: x, y: y, reference: Int(expected[offset]),
                               rendered: Int(bytes[offset]), gaussian: Int(alpha.rounded()))
        }
    }

    private func compare(_ bytes: [UInt8], reference: CGContext, name: String, backend: String,
                         filterAlphaProbes: [FilterAlphaProbe]) throws -> Result {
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
        if name == Self.hugeGaussianBlur {
            result.alphaSamples = hugeGaussianBlurSamples(bytes, reference: reference)
        }
        if !filterAlphaProbes.isEmpty {
            let offsets = try filterAlphaProbes.map { probe in
                guard (0..<reference.width).contains(probe.x), (0..<reference.height).contains(probe.y) else {
                    throw SVGError.unsupported("Alpha sample outside \(name)")
                }
                return (probe.y * reference.width + probe.x) * 4 + 3
            }
            result.filterAlphaSamples = offsets.map { Int(bytes[$0]) }
            result.referenceAlphaSamples = offsets.map { Int(expected[$0]) }
        }
        return result
    }

    private func framedSVG(size: Int, content: String = "") -> Data {
        Data("""
        <svg viewBox="0 0 \(size) \(size)" xmlns="http://www.w3.org/2000/svg">
          \(content)
          <rect x="1" y="1" width="\(size - 2)" height="\(size - 2)" fill="none" stroke="black"/>
        </svg>
        """.utf8)
    }

    private func explicitGaussianReference(x: Double, y: Double, width: Int, height: Int,
                                           sigma: Int = 4, clip: String = "") -> Data {
        let shape = ##"<rect x="20" y="20" width="160" height="160" fill="seagreen" filter="url(#blur)"/>"##
        let content = clip.isEmpty ? shape : """
        <clipPath id="crop"><rect \(clip)/></clipPath>
        <g clip-path="url(#crop)">\(shape)</g>
        """
        return framedSVG(size: 200, content: """
        <filter id="blur" filterUnits="userSpaceOnUse" x="\(x)" y="\(y)" width="\(width)" height="\(height)">
          <feGaussianBlur stdDeviation="\(sigma)"/>
        </filter>
        \(content)
        """)
    }

    private func equivalentSVG(_ data: Data, name: String, resources: [String: SVGResource],
                               explicitBoldItalic: Bool) throws -> Data {
        if name.hasPrefix("painting/marker/"), Self.markerOutlines.contains(URL(fileURLWithPath: name).lastPathComponent) {
            return try explicitMarkerSVG(data, caseName: URL(fileURLWithPath: name).lastPathComponent)
        }
        let replacements: [(from: String, to: String)]
        let userUnits = (#"primitiveUnits="objectBoundingBox""#, #"primitiveUnits="userSpaceOnUse""#)
        switch name {
        case Self.gradientUnitsFallback:
            // The target is [20,180] squared. Map the default center and
            // radius from the unit box into explicit user-space lengths.
            replacements = [(#"gradientUnits="qwe""#, #"gradientUnits="userSpaceOnUse" cx="100" cy="100" r="80""#)]
        case Self.singularPatternTransform:
            // The zero matrix maps the entire tile to a point. The target keeps
            // its own stroke and has no fallback fill.
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <rect x="20" y="20" width="160" height="160" rx="20" ry="20" fill="none" stroke="darkblue"/>
              <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
            </svg>
            """.utf8)
        case Self.patternOverflow:
            // The two motifs stay inside each 20 × 20 cell. Only the
            // rounded target boundary can clip the explicitly placed tiles.
            let tiles = stride(from: 20, to: 180, by: 20).flatMap { y in
                stride(from: 20, to: 180, by: 20).map { x in
                    """
                    <rect x="\(x)" y="\(y)" width="10" height="10" fill="grey"/>
                    <rect x="\(x + 10)" y="\(y + 10)" width="10" height="10" fill="green"/>
                    """
                }
            }.joined()
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <clipPath id="rounded"><rect x="20" y="20" width="160" height="160" rx="20"/></clipPath>
              <g clip-path="url(#rounded)">\(tiles)</g>
              <rect x="20" y="20" width="160" height="160" rx="20" fill="none" stroke="darkblue"/>
              <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
            </svg>
            """.utf8)
        case Self.usePatternBounds:
            return Self.explicitUsePatternBounds()
        case Self.nestedPattern:
            return Self.explicitNestedPattern()
        case Self.rootFilter:
            // The root's source includes both rectangles. Its object box
            // is [1, 199]², giving a filter extent of [-18.8, 218.8]².
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <filter id="b" filterUnits="userSpaceOnUse" x="-18.8" y="-18.8" width="237.6" height="237.6">
                <feGaussianBlur stdDeviation="4"/>
              </filter>
              <g filter="url(#b)">
                <rect x="20" y="20" width="160" height="160" fill="seagreen"/>
                <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
              </g>
            </svg>
            """.utf8)
        case Self.repeatFilterURL, Self.grayscaleAfterURL:
            // The default 10% margin around [20, 180]² gives [4, 196]².
            // With a solid source, the blur changes coverage only, so CSS
            // grayscale can be applied to the source color in the control.
            let repeated = name == Self.repeatFilterURL
            let secondBlur = repeated ? #"<feGaussianBlur stdDeviation="4"/>"# : ""
            let gray = (46 * 0.2126 + 139 * 0.7152 + 87 * 0.0722) / 255 * 100
            let fill = repeated ? "seagreen" : "rgb(\(gray)%,\(gray)%,\(gray)%)"
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <filter id="b" filterUnits="userSpaceOnUse" x="4" y="4" width="192" height="192">
                <feGaussianBlur stdDeviation="4"/>\(secondBlur)
              </filter>
              <rect x="20" y="20" width="160" height="160" fill="\(fill)" filter="url(#b)"/>
              <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
            </svg>
            """.utf8)
        case Self.squarePointCaps, Self.lineGradientFallback, Self.negativeStrokeWidth:
            // Compare explicit fill geometry, including the fixture's frame.
            let shape: String
            switch name {
            case Self.squarePointCaps:
                shape = """
                <path fill="green" d="M90 60H110V80H90Z M60 90H80V110H60Z
                  M120 90H140V110H120Z M90 120H110V140H90Z"/>
                """
            case Self.lineGradientFallback:
                shape = #"<path fill="green" d="M98.5 20H101.5V180H98.5Z M20 98.5H180V101.5H20Z"/>"#
            default:
                shape = """
                <path fill="red" fill-rule="evenodd"
                  d="M39.5 39.5H160.5V160.5H39.5Z M40.5 40.5H159.5V159.5H40.5Z"/>
                """
            }
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              \(shape)
              <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
            </svg>
            """.utf8)
        case Self.clippedMiterJoin:
            // Intersect the two outer tangent lines with the plane at
            // distance 8 from (125, 55) on the outer bisector.
            let join = """
            <path fill="green" d="M125 55 L125 51 L132.215034447540 51
              L133.248959932695 54.893313037488 L126.984555753427 58.472972568498 Z"/>
            """
            replacements = [(#"stroke-linejoin="miter-clip""#, #"stroke-linejoin="bevel""#),
                            (#"<path id="path2""#, join + "\n" + #"<path id="path2""#)]
        case Self.arcLineJoin:
            // The two endpoint circles have radii 111.142857 and 127.011688.
            // Their near intersection is (139.959456, 52.011348), inside the limit.
            let join = """
            <path fill="green" d="M125 55 L125 51
              A111.142857142857 111.142857142857 0 0 1 139.959455921761 52.011347698909
              A127.011688409851 127.011688409851 0 0 0 126.984555753427 58.472972568498 Z"/>
            """
            replacements = [(#"stroke-linejoin="arcs""#, #"stroke-linejoin="bevel""#),
                            ("<!-- image frame -->", join)]
        case "structure/style/external-CSS.svg":
            replacements = [(#"@import "../../../resources/green.css""#, "#rect1 { fill: green; }")]
        case "structure/image/float-size.svg":
            // The square JPEG fits the 64.5 × 63.5 box at 63.5 × 63.5,
            // leaving half a unit of padding on each horizontal side.
            return framedSVG(size: 80, content: """
            <image href="../../../resources/image.jpg" x="8.5" y="8" width="63.5" height="63.5"
                   preserveAspectRatio="none"/>
            """)
        case let value where Self.autoSizeVectorImages.contains(value):
            // Inline the child paths with an explicit map from its 100 × 100 viewBox.
            // The single-axis cases resolve to a 64 × 64 square. With neither
            // axis set, this renderer uses the viewBox dimensions.
            let size = name.hasSuffix("no-width-and-height-on-svg.svg") ? 100 : 64
            let resource = try XCTUnwrap(resources["resources/image.svg"], name)
            let image = String(decoding: resource.bytes, as: UTF8.self)
            let start = try XCTUnwrap(image.firstIndex(of: ">"), name)
            let end = try XCTUnwrap(image.range(of: "</svg>", options: .backwards), name).lowerBound
            return framedSVG(size: 80, content: """
            <svg x="8" y="8" width="\(size)" height="\(size)" viewBox="0 0 100 100" overflow="hidden">
              \(image[image.index(after: start)..<end])
            </svg>
            """)
        case "structure/image/url-to-png.svg", "structure/image/url-to-svg.svg":
            // Remote URLs are outside the fixture's supplied resource set.
            return framedSVG(size: 80)
        case "structure/svg/funcIRI-parsing.svg", "structure/svg/funcIRI-with-invalid-characters.svg":
            // Replace the test URI with a simple fragment and the default unit-box
            // gradient with its absolute coordinates on the 160-unit rectangle.
            return framedSVG(size: 200, content: """
            <linearGradient id="ramp" gradientUnits="userSpaceOnUse" x1="20" x2="180" y1="20" y2="20">
              <stop stop-color="white"/><stop offset="1" stop-color="black"/>
            </linearGradient>
            <rect x="20" y="20" width="160" height="160" fill="url(#ramp)"/>
            """)
        case "structure/svg/invalid-id-attribute-1.svg", "structure/svg/invalid-id-attribute-2.svg":
            return framedSVG(size: 200, content: #"<rect x="20" y="20" width="160" height="160" fill="green"/>"#)
        case "filters/filter/in=FillPaint.svg", "filters/filter/in=StrokePaint.svg":
            // Blurring an everywhere-constant input leaves the color intact.
            return framedSVG(size: 200, content: #"<rect x="28" y="28" width="144" height="144" fill="seagreen"/>"#)
        case "filters/filter/in=FillPaint-on-g-without-children.svg", "filters/filter/in=FillPaint-with-gradient.svg",
             "filters/filter/in=FillPaint-with-pattern.svg", "filters/filter/in=FillPaint-with-target-on-g.svg":
            let hasUserSpaceRegion = name.hasSuffix("on-g-without-children.svg")
            let gradient = name.hasSuffix("with-gradient.svg")
            let origin = hasUserSpaceRegion ? 20 : 28
            let extent = hasUserSpaceRegion ? 160 : 144
            let sigma = gradient ? 4 : 1
            let paint: String
            if gradient {
                // The source brush stays anchored to the original 120-unit circle.
                paint = """
                <linearGradient id="paint" gradientUnits="userSpaceOnUse" x1="40" y1="40" x2="160" y2="40">
                    <stop stop-color="white"/><stop offset="1" stop-color="seagreen"/>
                </linearGradient>
                """
            } else {
                let color = hasUserSpaceRegion ? "green" : "seagreen"
                paint = """
                <pattern id="paint" patternUnits="userSpaceOnUse" width="20" height="20">
                    <rect width="10" height="10" fill="grey"/>
                    <rect x="10" y="10" width="10" height="10" fill="\(color)"/>
                </pattern>
                """
            }
            // The explicit source has more than 3 sigma of paint on every edge.
            // Apply the original filter's clip only after blurring that source.
            let padded = "x=\"\(origin - 16)\" y=\"\(origin - 16)\" width=\"\(extent + 32)\" height=\"\(extent + 32)\""
            return framedSVG(size: 200, content: """
            \(paint)
            <clipPath id="crop"><rect x="\(origin)" y="\(origin)" width="\(extent)" height="\(extent)"/></clipPath>
            <filter id="blur" filterUnits="userSpaceOnUse" \(padded)><feGaussianBlur stdDeviation="\(sigma)"/></filter>
            <g clip-path="url(#crop)"><rect \(padded) fill="url(#paint)" filter="url(#blur)"/></g>
            """)
        case "filters/enable-background/inherit.svg":
            // The inner group inherits "new". Only its green rectangle is copied.
            replacements = [(#"<g id="g3" filter="url(#filter1)"/>"#,
                             #"<rect x="120" y="20" width="60" height="60" fill="green"/>"#)]
        case "painting/fill/icc-color.svg":
            // No acmecmyk profile is declared. The specified sRGB fallback is red.
            replacements = [(#"red icc-color(acmecmyk, 0.11, 0.48, 0.83, 0.00)"#, "red")]
        case Self.colorDodge:
            let gradient = """
            <linearGradient id="covered" gradientUnits="userSpaceOnUse" x1="40" x2="180" y1="40" y2="40">
              <stop stop-color="#008000"/><stop offset="1" stop-color="lime"/>
            </linearGradient>
            <linearGradient id="uncovered" href="#lg1" gradientUnits="userSpaceOnUse" x1="40" x2="180" y1="40" y2="40"/>
            """
            // Over opaque green, yellow contributes no red or blue in the overlap.
            // Green is the source-over interpolation from 128 to 255 by source alpha.
            let shapes = """
            <rect x="40" y="40" width="120" height="120" fill="url(#covered)"/>
            <rect x="160" y="40" width="20" height="140" fill="url(#uncovered)"/>
            <rect x="40" y="160" width="120" height="20" fill="url(#uncovered)"/>
            """
            replacements = [(#"<rect id="rect2" x="40" y="40" width="140" height="140" fill="url(#lg1)""#
                             + "\n" + #"          style="mix-blend-mode:color-dodge"/>"#, gradient + shapes)]
        case "structure/use/xlink-to-an-external-file.svg":
            let inline = #"<text x="40" y="120" fill="green" font-family="Noto Sans" font-size="64">Text</text>"#
            replacements = [(##"<use id="use1" xlink:href="../../../resources/simple-text.svg#text1" fill="green""##
                             + "\n" + #"         font-family="Noto Sans" font-size="64"/>"#, inline)]
        case "masking/clip/simple-case.svg":
            // A raster image does not establish a viewport for the legacy clip property.
            replacements = [(#" clip="rect(10,10,10,10)""#, "")]
        case Self.viewBoxCircleClip:
            // Intersect the [20,180] square with the viewport's circle (100,100,r=100).
            // At an offset of 80 on either axis the other coordinate is 60 from the center.
            return Data("""
            <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <path fill="green" d="M40 20H160A100 100 0 0 1 180 40V160A100 100 0 0 1 160 180H40A100 100 0 0 1 20 160V40A100 100 0 0 1 40 20Z"/>
              <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
            </svg>
            """.utf8)
        case Self.rootViewBoxClip:
            // The star sits within the full green rectangle and misses the frame.
            // Fill its nonzero outline directly in an explicitly sized viewport.
            return Data("""
            <svg width="200" height="200" viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
              <path fill="green" d="M100 15L150 175L20 75L180 75L50 175Z"/>
            </svg>
            """.utf8)
        case "masking/clipPath/circle-shorthand-with-stroke-box.svg":
            // The 120-unit rectangle has a 20-unit stroke and a 140-unit stroke box.
            let clip = #"<clipPath id="equivalent"><circle cx="100" cy="100" r="70"/></clipPath>"#
            replacements = [(#"<rect id="rect1""#, clip + #"<rect id="rect1""#),
                            (#"clip-path="circle() stroke-box""#, #"clip-path="url(#equivalent)""#)]
        case "masking/clipPath/transform-on-clipPath.svg":
            replacements = [(#"transform="translate(100 -40) rotate(45)""#, ""),
                            (#"id="rect1""#, #"id="rect1" transform="translate(100 -40) rotate(45)""#)]
        case "filters/feTile/complex-transform.svg":
            // Local filter region: (31, 22.5, 108, 90). After offset and clipping,
            // [36,38] × [33,38] repeats in the original 10 × 10 input subregion.
            let tile = #"<pattern id="equivalent" patternUnits="userSpaceOnUse" x="28" y="28" width="10" height="10"><rect x="8" y="5" width="2" height="5" fill="seagreen"/></pattern>"#
            replacements = [(#"<filter id="filter1">"#, tile + #"<filter id="filter1">"#),
                            (#"x="40" y="30" width="90" height="75""#, #"x="31" y="22.5" width="108" height="90""#),
                            (#"filter="url(#filter1)""#, #"fill="url(#equivalent)""#)]
        case "filters/filter/complex-order-and-xlink-href.svg":
            // The selected template inherits the height and blur from filter0.
            // The unused filter2 cannot supply its y and width to filter1.
            return explicitGaussianReference(x: 36, y: 4, width: 192, height: 160, sigma: 2)
        case "filters/filter/everything-via-xlink-href.svg", "filters/filter/some-attributes-via-xlink-href.svg":
            return explicitGaussianReference(x: 36, y: 52, width: 128, height: 160)
        case "filters/filter/negative-subregion.svg":
            // Intersect x = -50, width = 192 with the filter region starting at x = 4.
            return explicitGaussianReference(x: 4, y: 4, width: 192, height: 192,
                                             clip: #"x="4" y="4" width="138" height="192""#)
        case "filters/filter/with-region-and-subregion.svg":
            return explicitGaussianReference(x: 49.6, y: 4, width: 192, height: 192,
                                             clip: #"x="49.6" y="4" width="100" height="192""#)
        case Self.fractionalBlurCrop:
            return explicitGaussianReference(x: 4, y: 4, width: 192, height: 192,
                                             clip: #"x="5" y="40" width="100" height="50""#)
        case "filters/filter/with-subregion-2.svg":
            // 50% uses the 200-unit viewport in userSpaceOnUse.
            return explicitGaussianReference(x: 4, y: 4, width: 192, height: 192,
                                             clip: #"x="4" y="4" width="100" height="192""#)
        case "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-1.svg",
             "filters/filter/subregion-and-primitiveUnits=objectBoundingBox-2.svg":
            // The target spans [20,180] on both axes. The default filter
            // region begins at (4,4). The omitted primitive origin inherits
            // that point, while 0.5 and 50% both give an 80-unit extent.
            let relativeSize = name.hasSuffix("-1.svg") ? "0.5" : "50%"
            let relativeBlur = "stdDeviation=\"0.01\" width=\"\(relativeSize)\" height=\"\(relativeSize)\""
            replacements = [(#"primitiveUnits="objectBoundingBox""#,
                             #"filterUnits="userSpaceOnUse" x="4" y="4" width="192" height="192""#),
                            (relativeBlur, #"stdDeviation="1.6" x="4" y="4" width="80" height="80""#)]
        case "filters/feTurbulence/primitiveUnits=objectBoundingBox.svg":
            // A 100 × 100 box scales .05 cycles per box unit to .0005 per user unit.
            // Translate the local origin with the object to preserve the noise phase.
            replacements = [(userUnits.0, #"filterUnits="userSpaceOnUse" x="-10" y="-10" width="120" height="120""#),
                            (#"baseFrequency="0.05""#, #"baseFrequency="0.0005""#),
                            (#"x="50" y="50" width="100" height="100""#,
                             #"x="0" y="0" width="100" height="100" transform="translate(50 50)""#)]
        case "painting/marker/percent-values.svg":
            // The referencing viewport is 200 × 100. Resolve both the marker
            // dimensions and the reference point before placing the marker.
            replacements = [(#"refX="5%" refY="10%" markerWidth="10%" markerHeight="20%""#,
                             #"refX="10" refY="10" markerWidth="20" markerHeight="20""#)]
        case "structure/symbol/with-transform.svg":
            // Place the rectangle in an explicit viewport whose clip shares the shear.
            replacements = [(#"<symbol id="symbol1" transform="skewX(30)">"#,
                             #"<svg width="200" height="200" transform="matrix(1 0 0.5773502691896257 1 0 0)">"#),
                            ("</symbol>", "</svg>"), (##"<use id="use1" xlink:href="#symbol1"/>"##, "")]
        case "shapes/rect/ex-values.svg":
            // Noto Sans Regular has an x-height of 536 per 1,000 font units.
            replacements = [(#"x="1ex" y="1ex" width="8ex" height="8ex" rx="2ex""#,
                             #"x="21.44" y="21.44" width="171.52" height="171.52" rx="42.88""#)]
        case "shapes/rect/ic-values.svg":
            // The Mplus 1p ideograph for water advances by one em.
            replacements = [(#"x="1ic" y="1ic" width="90ic" height="90ic""#,
                             #"x="32" y="32" width="2880" height="2880""#)]
        case "shapes/rect/vi-and-vb-values.svg":
            replacements = [(#"x="5vi" y="5vb" width="30vb" height="30vi""#,
                             #"x="10" y="10" width="60" height="60""#)]
        case "shapes/rect/vmin-and-vmax-values.svg":
            replacements = [(#"x="5vmin" y="5vmax" width="30vmin" height="30vmax""#,
                             #"x="10" y="10" width="60" height="60""#)]
        case "shapes/rect/vw-and-vh-values.svg":
            replacements = [(#"x="5vw" y="5vh" width="30vw" height="30vh""#,
                             #"x="10" y="10" width="60" height="60""#)]
        case "structure/style-attribute/non-presentational-attribute.svg":
            replacements = [(#"style="height:160px""#, #"height="160""#)]
        case "structure/style/non-presentational-attribute.svg":
            replacements = [("#rect1 { height:160px }", ""), (#"id="rect1""#, #"id="rect1" height="160""#)]
        case "structure/svg/no-size.svg":
            replacements = [(#"<svg id="svg1""#, #"<svg id="svg1" width="300" height="150""#)]
        case "filters/filter-functions/one-invalid-url-in-list.svg":
            replacements = [(#"filter="grayscale(0.5) url(#missing) opacity(0.5)""#, "")]
        case "filters/filter/invalid-FuncIRI.svg":
            replacements = [(#"filter="url(#filter1)""#, "")]
        case "filters/filter/no-children.svg":
            replacements = [(#"filter="url(#filter1)""#, #"display="none""#)]
        case "masking/mask/invalid-FuncIRI.svg":
            replacements = [(#"mask="url(#mask1)""#, #"display="none""#)]
        case "masking/mask/recursive-on-child.svg":
            // Each target expands its own chain. Replace the second expansion
            // with a leaf containing the same gradient and geometry.
            let leaf = #"<mask id="leaf"><rect x="20" y="20" width="160" height="160" fill="url(#lg1)"/></mask>"#
            replacements = [(#"<mask id="mask1">"#, leaf + #"<mask id="mask1">"#),
                            (#"fill="url(#lg1)" mask="url(#mask2)""#, #"fill="url(#lg1)" mask="url(#leaf)""#),
                            (#"fill="url(#lg1)" mask="url(#mask1)""#, #"fill="url(#lg1)" mask="url(#leaf)""#)]
        case "masking/mask/recursive-on-self.svg":
            // The visible object enters through mask2 and uses mask1 as its leaf.
            replacements = [(#"id="mask1" mask="url(#mask2)""#, #"id="mask1""#)]
        case "paint-servers/linearGradient/invalid-gradientTransform.svg":
            replacements = [(#"fill="url(#lg1)""#, #"fill="none""#)]
        case "paint-servers/radialGradient/fr=-1.svg":
            replacements = [(#"fr="-1""#, #"fr="0""#)]
        case "paint-servers/radialGradient/invalid-gradientTransform.svg",
             "paint-servers/radialGradient/negative-r.svg":
            replacements = [(#"fill="url(#rg1)""#, #"fill="none""#)]
        case "painting/fill/invalid-FuncIRI-with-a-currentColor-fallback.svg":
            replacements = [(#"fill="url(#lg1) currentColor""#, #"fill="none""#)]
        case "painting/fill/invalid-FuncIRI-with-a-fallback-color.svg":
            replacements = [(#"fill="url(#lg1) green""#, #"fill="none""#)]
        case "paint-servers/radialGradient/fr=0.5.svg":
            // The two circles enclose no swept area. The reference draws only the frame.
            replacements = [(#"<rect id="rect1" x="20" y="20" width="160" height="160" fill="url(#rg1)"/>"#, "")]
        case "text/alignment-baseline/after-edge.svg",
             "text/alignment-baseline/ideographic.svg",
             "text/alignment-baseline/text-after-edge.svg":
            // Noto Sans Regular descends 293 units per 1,000 em. The
            // alphabetic origin is 100 - 36 × 293 / 1,000 = 89.452.
            let keyword = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
            let y = 89.452
            replacements = [("alignment-baseline=\"\(keyword)\"", ""),
                            (#"id="text1" x="100" y="100""#, "id=\"text1\" x=\"100\" y=\"\(y)\"")]
        case "text/alignment-baseline/baseline.svg":
            replacements = [(#"alignment-baseline="baseline""#, "")]
        case "text/direction/rtl-with-vertical-writing-mode.svg":
            // The 1,920-unit Latin run advances downwards to y=150.
            // Place a horizontal run directly, without the SVG anchor path.
            let x = 100 - notoSansColumnOffset(size: 64)
            let y = 150 - 64 * 1.920
            replacements = [(#"x="100" y="150" writing-mode="tb" direction="rtl""#,
                             "transform=\"translate(\(x) \(y)) rotate(90)\"")]
        case "text/dominant-baseline/reset-size.svg":
            replacements = [(#"dominant-baseline="reset-size""#, "")]
        case "text/dominant-baseline/use-script.svg":
            // The Devanagari face ascends 896 units per 1,000 em. The
            // synthesized hanging baseline displaces the origin by 25.8048.
            let y = 125.8048
            replacements = [(#"dominant-baseline="use-script""#, ""),
                            (#"id="text1" x="100" y="100""#, "id=\"text1\" x=\"100\" y=\"\(y)\"")]
        case "text/font-size/negative-size.svg":
            replacements = [(#"font-size="-50""#, #"font-size="16""#)]
        case Self.fontShorthand:
            let face = explicitBoldItalic
                ? #"font-size="64" font-family="NotoSans-BoldItalic""#
                : #"font-size="64" font-weight="bold" font-style="italic" font-family="Noto Sans""#
            replacements = [(#"font="bold italic 64 Noto Sans""#, face)]
        case "text/font-size-adjust/simple-case.svg":
            // Noto Sans Regular has 536 design units of x-height per 1,000 em.
            let usedSize = 64 * 0.3 / 0.536
            replacements = [(#"font-size="64""#, "font-size=\"\(usedSize)\""), (#"font-size-adjust="0.3""#, "")]
        case Self.percentageKerning:
            // Noto Sans has unkerned advances of 556, 564, 529 and 361 units.
            // Center those four advances plus three 20-unit gaps from the viewBox diagonal.
            let x = Self.kerningOrigins.map { String($0) }.joined(separator: " ")
            replacements = [(#"x="100" y="100" text-anchor="middle" kerning="10%""#,
                             "x=\"\(x)\" y=\"100\" style=\"font-feature-settings: 'kern' 0\"")]
        case Self.verticalLength:
            // The natural kerned advance is 1,920 font units. Map the
            // unadjusted horizontal run into the column with an explicit transform.
            let x = 120 - notoSansColumnOffset(size: 48)
            let scale = 150 / (1.920 * 48)
            replacements = [(#"x="120" y="30""#, "x=\"0\" y=\"0\" transform=\"translate(\(x) 30) rotate(90) scale(\(scale) 1)\""),
                            (#"textLength="150" lengthAdjust="spacingAndGlyphs""#, ""),
                            (#"writing-mode="tb""#, "")]
        case "text/writing-mode/inheritance.svg", "text/writing-mode/tb.svg", "text/writing-mode/tb-rl.svg",
             "text/writing-mode/tb-with-alignment.svg", "text/writing-mode/tb-with-dx-on-second-tspan.svg":
            let twoColumns = name.hasSuffix("tb-with-dx-on-second-tspan.svg")
            let fontSize = twoColumns ? 48.0 : 64.0
            let columnOffset = notoSansColumnOffset(size: fontSize)
            if twoColumns {
                // The second span has an absolute inline origin of 30 and
                // moves the cross-axis origin from 125 to 75 via dx=-50.
                let columns = """
                <text transform="translate(\(125 - columnOffset) 30) rotate(90)">Text 1</text>
                <text transform="translate(\(75 - columnOffset) 30) rotate(90)">Text 2</text>
                """
                replacements = [("""
                <text id="text1" x="125" writing-mode="tb">
                        <tspan id="tspan1" y="30">Text 1</tspan>
                        <tspan id="tspan2" dx="-50" y="30">Text 2</tspan>
                    </text>
                """, columns)]
            } else {
                let centered = name.hasSuffix("tb-with-alignment.svg")
                let placement = centered ? #"x="120" y="100""# : #"x="120" y="30""#
                // "Text" has a 1,920-unit kerned advance in Noto Sans.
                let y = centered ? 100 - 1.920 * fontSize / 2 : 30
                let mode = name.hasSuffix("tb-rl.svg") ? "tb-rl" : "tb"
                var changes = [("writing-mode=\"\(mode)\"", ""),
                               (placement, "transform=\"translate(\(120 - columnOffset) \(y)) rotate(90)\"")]
                if centered {
                    // The horizontal control starts at an explicit origin.
                    changes.append((#"text-anchor="middle""#, ""))
                }
                replacements = changes
            }
        case "text/tspan/with-filter.svg":
            replacements = [(#"<text id="text1" x="33" y="100">"#,
                             ##"<g filter="url(#filter1)"><text id="text1" x="33" y="100">"##),
                            (##"<tspan id="tspan1" filter="url(#filter1)">"##, #"<tspan id="tspan1">"#),
                            ("</text>", "</text></g>")]
        case "text/textPath/with-filter.svg":
            // Move the blur to a separate graphics group around the second
            // text object and retain its original guide and path coordinates.
            replacements = [(##"<textPath id="textPath2" xlink:href="#pathForText2" filter="url(#filter1)">"##,
                             ##"</text><g filter="url(#filter1)"><text font-family="Noto Sans" font-size="24"><textPath id="textPath2" xlink:href="#pathForText2">"##),
                            ("</text>\n\n    <!-- image frame -->", "</text></g>\n\n    <!-- image frame -->")]
        case "text/text/complex-grapheme-split-by-tspan.svg":
            replacements = [(#"и<tspan id="tspan1" fill="green">̆ </tspan>"#, "й")]
        case Self.emojis:
            // Noto Color Emoji has 2,550 design units of advance per 2,048 em units.
            // Four 32-unit glyphs centered at x=100 start at x=20.3125.
            replacements = [(#"x="100" y="100" text-anchor="middle""#,
                             #"x="20.3125 60.15625 100 139.84375" y="100""#)]
        case "text/text/compound-emojis-and-coordinates-list.svg":
            replacements = [(#"y="90 111 130 150">😁🦀🏳️‍🌈"#,
                             #"y="90">😁<tspan y="111">🦀</tspan><tspan y="130">🏳️‍🌈</tspan>"#)]
        case "text/text/em-and-ex-coordinates.svg":
            // The pinned Noto Sans Regular face has sxHeight 536 and 1,000 units/em.
            replacements = [(#"x="0.5em" y="3.1ex""#, #"x="32" y="106.3424""#)]
        case "text/textPath/mixed-children-1.svg":
            replacements = [(#"<tspan id="tspan1" fill="green">"#,
                             #"<tspan id="tspan1" x="180" y="100" fill="green">"#)]
        case "text/textPath/mixed-children-2.svg":
            replacements = [(#"<tspan id="tspan1" fill="green">"#,
                             #"<tspan id="tspan1" x="80" y="100" fill="green">"#),
                            ("\n        .\n", "\n        <tspan x=\"180\" y=\"100\">.</tspan>\n")]
        case "text/textPath/link-to-rect.svg":
            replacements = [(#"<text id="text1""#,
                             #"<defs><path id="rect-guide" d="M40 40H160V160H40Z"/></defs><text id="text1""#),
                            (##"xlink:href="#rectForText1""##, ##"href="#rect-guide""##)]
        case "text/textPath/with-path.svg",
             "text/textPath/with-path-and-xlink-href.svg",
             "text/textPath/with-invalid-path-and-xlink-href.svg":
            let source = try XCTUnwrap(String(data: data, encoding: .utf8), name)
            let start = try XCTUnwrap(source.range(of: #"<textPath id="textPath1""#)?.lowerBound, name)
            let end = try XCTUnwrap(source.range(of: ">", range: start..<source.endIndex)?.upperBound, name)
            replacements = [(String(source[start..<end]), ##"<textPath id="textPath1" href="#path1">"##)]
        case "filters/fePointLight/primitiveUnits=objectBoundingBox.svg":
            // Both fixtures use the geometric box (20, 20, 160, 160).
            replacements = [userUnits, (#"x="0.5" y="0.8" z="0.2""#, #"x="100" y="148" z="32""#)]
        case "filters/feSpotLight/primitiveUnits=objectBoundingBox.svg":
            replacements = [userUnits, (#"x="0.5" y="0.8" z="0.3" pointsAtX="0.6" pointsAtY="0.3" pointsAtZ="0.1""#,
                                        #"x="100" y="148" z="48" pointsAtX="116" pointsAtY="68" pointsAtZ="16""#)]
        case "filters/feSpotLight/specularExponent=-10.svg":
            replacements = [(#"specularExponent="-10""#, #"specularExponent="1""#)]
        case "filters/feSpecularLighting/specularExponent=0.svg":
            replacements = [(#"specularExponent="0""#, #"specularExponent="1" width="0""#)]
        case "filters/feSpecularLighting/specularExponent=256.svg":
            replacements = [(#"specularExponent="256""#, #"specularExponent="1" width="0""#)]
        case "filters/feSpecularLighting/with-fePointLight.svg",
             "filters/feSpecularLighting/with-feSpotLight.svg",
             "filters/feSpecularLighting/with-feSpotLight-and-specular-and-exponent.svg",
             "filters/feSpecularLighting/with-feSpotLight-and-specularConstant=5.svg":
            // One offscreen pixel at 500 × 500 over the 200 × 200 viewBox.
            replacements = [("<feSpecularLighting ", #"<feSpecularLighting kernelUnitLength="0.4" "#)]
        case "filters/feSpecularLighting/lighting-color=hsla.svg":
            replacements = [(#"lighting-color="hsla(120, 100%, 25%, 0.5)""#,
                             #"kernelUnitLength="0.4" lighting-color="hsl(120, 100%, 25%)""#)]
        default:
            throw SVGError.unsupported("No pixel equivalence fixture for \(name)")
        }
        var source = try XCTUnwrap(String(data: data, encoding: .utf8))
        for (from, to) in replacements {
            let range = try XCTUnwrap(source.range(of: from), name)
            XCTAssertNil(source.range(of: from, range: range.upperBound..<source.endIndex), name)
            source.replaceSubrange(range, with: to)
        }
        return Data(source.utf8)
    }

    private static func explicitNestedPattern() -> Data {
        // Expand both grids in document coordinates. In the lower panel,
        // the inner pattern's bounding box is the 10 × 10 corner rectangle.
        let upper = CGRect(x: 20, y: 20, width: 160, height: 70)
        let lower = CGRect(x: 20, y: 110, width: 160, height: 70)
        var gray = "", green = ""
        func rectangle(_ rect: CGRect, clippedTo clip: CGRect) -> String {
            let bounds = rect.intersection(clip)
            guard !bounds.isEmpty else { return "" }
            return "M\(bounds.minX) \(bounds.minY)H\(bounds.maxX)V\(bounds.maxY)H\(bounds.minX)Z "
        }
        for row in 0..<4 {
            for column in 0..<7 {
                let x = CGFloat(20 + column * 24), y = CGFloat(20 + row * 21)
                gray += rectangle(CGRect(x: x, y: y, width: 16, height: 7), clippedTo: upper)
                green += rectangle(CGRect(x: x + 16, y: y + 7, width: 8, height: 7), clippedTo: upper)
            }
        }
        for row in 5..<9 {
            for column in 1..<9 {
                let x = CGFloat(column * 20), y = CGFloat(row * 20)
                gray += rectangle(CGRect(x: x, y: y, width: 10, height: 10), clippedTo: lower)
                let corner = CGRect(x: x + 10, y: y + 10, width: 10, height: 10).intersection(lower)
                for innerRow in 0..<4 {
                    for innerColumn in 0..<7 {
                        let innerX = x + 10 + CGFloat(innerColumn) * 1.5
                        let innerY = y + 10 + CGFloat(innerRow) * 3
                        gray += rectangle(CGRect(x: innerX, y: innerY, width: 1, height: 1), clippedTo: corner)
                        green += rectangle(CGRect(x: innerX + 1, y: innerY + 1, width: 0.5, height: 1), clippedTo: corner)
                    }
                }
            }
        }
        return Data("""
        <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
          <path fill="grey" d="\(gray)"/>
          <path fill="green" d="\(green)"/>
          <rect x="20" y="20" width="160" height="70" fill="none" stroke="darkblue"/>
          <rect x="20" y="110" width="160" height="70" fill="none" stroke="darkblue"/>
          <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
        </svg>
        """.utf8)
    }

    private static func explicitUsePatternBounds() -> Data {
        // Project the rectangle and both sets of star vertices into the use
        // host. Their union is [75,305] × [-105,125], divided by sqrt(2).
        let scale = sqrt(2.0)
        let period = 23 / scale, half = period / 2
        let star = [(100, 15), (150, 175), (20, 75), (180, 75), (50, 175)]
        func vertices(_ points: [(Double, Double)]) -> String {
            "M" + points.map { x, y in "\((x + y) / scale) \((y - x) / scale)" }.joined(separator: "L") + "Z"
        }
        let rect = vertices([(50, 50), (150, 50), (150, 150), (50, 150)])
        let rotated = vertices(star.map { (Double(200 - $0.1), Double($0.0)) })
        let scaled = vertices(star.map { (20 + 0.8 * Double($0.0), 20 + 0.8 * Double($0.1)) })
        return Data("""
        <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
          <pattern id="p" patternUnits="userSpaceOnUse" x="\(75 / scale)" y="\(-105 / scale)"
                   width="\(period)" height="\(period)">
            <rect width="\(half)" height="\(half)" fill="grey"/>
            <rect x="\(half)" y="\(half)" width="\(half)" height="\(half)" fill="green"/>
          </pattern>
          <g transform="rotate(45)" fill="url(#p)" stroke="url(#p)">
            <path d="\(rect)"/><path d="\(rotated)"/><path d="\(scaled)" stroke-width=".8"/>
          </g>
          <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
        </svg>
        """.utf8)
    }

    private func explicitMarkerSVG(_ data: Data, caseName: String) throws -> Data {
        let placement: String
        let triangle = "M0 -10L6 10H-6Z"
        func triangles(_ positions: [(Int, Int)], coloredEndpoints: Bool = false) -> String {
            positions.enumerated().map { index, position in
                let color = !coloredEndpoints || index == 0 ? "blue" :
                    index == positions.count - 1 ? "coral" : "lightskyblue"
                return """
                <path d="\(triangle)" fill="\(color)" opacity=".75"
                  transform="translate(\(position.0) \(position.1))"/>
                """
            }.joined()
        }
        switch caseName {
        case "target-with-subpaths-1.svg", "target-with-subpaths-2.svg":
            let first = [(140, 55), (165, 135), (100, 85), (180, 85), (115, 135)]
            let closure = caseName == "target-with-subpaths-2.svg" ? [(140, 55)] : []
            let second = [(60, 55), (85, 135), (20, 85), (100, 85), (35, 135)]
            placement = triangles(first + closure + second, coloredEndpoints: true)
        case "with-viewBox-1.svg":
            // The 20x10 content is vertically centered in the 20x20 marker.
            // Its viewport clips the triangle at y=20 after placing the reference point.
            placement = #"<path d="M100 5L104.5 20H95.5Z" fill="blue" opacity=".75"/>"#
        case "with-viewBox-2.svg":
            // Nonuniform scaling is 20/14 by 1 and the clipped y-range is 11...25.
            placement = """
            <path d="M97.428571428571 11H102.571428571429L108.571428571429 25H91.428571428571Z"
              fill="blue" opacity=".75"/>
            """
        case "marker-on-rect.svg":
            placement = triangles([(20, 20), (180, 20), (180, 180), (20, 180), (20, 20)])
        case "marker-on-rounded-rect.svg":
            placement = triangles([(35, 20), (165, 20), (180, 35), (180, 165), (165, 180),
                                   (35, 180), (20, 165), (20, 35), (35, 20)])
        default:
            placement = triangles([(180, 100), (100, 180), (20, 100), (100, 20), (180, 100)])
        }
        let original = String(decoding: data, as: UTF8.self)
        let markers = #"\smarker-(?:start|mid|end)="url\(#[^)]*\)""#
        let stripped = original.replacingOccurrences(of: markers, with: "", options: .regularExpression)
        guard stripped != original, stripped.contains("<!-- image frame -->") else {
            throw SVGError.unsupported("Marker fixture changed: \(caseName)")
        }
        return Data(stripped.replacingOccurrences(of: "<!-- image frame -->", with: placement).utf8)
    }

    private func coordinates(_ p: Point2D) -> String { "\(p.x) \(p.y)" }

    private func map(_ t: Affine2D, _ p: Point2D) -> Point2D {
        Point2D(x: t.a * p.x + t.c * p.y + t.tx, y: t.b * p.x + t.d * p.y + t.ty)
    }

    private func outlineSVG(_ run: GlyphRun, fonts: any FontResources, name: String,
                            placement: (Point2D) -> Point2D) throws -> String {
        var ink = ""
        for glyph in run.glyphs {
            func point(_ p: Point2D) -> String {
                let scaled = map(glyph.transform ?? .identity, Point2D(x: p.x * run.fontSize, y: p.y * run.fontSize))
                let local = Point2D(x: scaled.x + glyph.position.x, y: scaled.y + glyph.position.y)
                return coordinates(placement(map(run.runToUser, local)))
            }
            let outline = try XCTUnwrap(fonts.outline(glyph.id, in: run.font), name)
            for element in outline {
                switch element {
                case .move(let p): ink += "M\(point(p))"
                case .line(let p): ink += "L\(point(p))"
                case .quad(let a, let b): ink += "Q\(point(a)) \(point(b))"
                case .cubic(let a, let b, let c): ink += "C\(point(a)) \(point(b)) \(point(c))"
                case .close: ink += "Z"
                }
            }
        }
        return ink
    }

    private func japaneseFallbackReference(_ actual: SVGScene, suiteFont: URL, appleFonts: [URL]?) throws -> Data {
        let fonts = try HBFonts(files: appleFonts ?? [suiteFont])
        let faces = appleFonts == nil ? Array(repeating: "Mplus1p-Regular", count: 3)
            : ["PingFangSC-Regular", "HiraginoSans-W3", "PingFangTC-Regular"]
        let text = "刃直海角骨入"
        let input = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
        let glyphCount = text.count
        let baselines = [48.0, 98.0, 148.0]
        let languages: [String?] = [nil, "ja", "zh-HANT"]
        let glyphs = actual.commands.flatMap { command -> [(GlyphRun, PositionedGlyph, any FontResources)] in
            guard case .glyphs(let layout, _) = command else { return [] }
            return layout.text.runs.flatMap { run in run.glyphs.map { (run, $0, layout.text.fonts) } }
        }
        XCTAssertEqual(glyphs.count, baselines.count * glyphCount, Self.japaneseFallback)
        var paths = ""
        for (row, baseline) in baselines.enumerated() {
            // With a single explicit PostScript name, the control cannot
            // enter the SVG or HarfBuzz language-based fallback path.
            let request = try FontRequest(descriptor: FontDescriptor(families: [faces[row]]),
                                          size: 26, style: .normal, language: languages[row], script: nil,
                                          features: FontFeatures([:]), orientation: .horizontal)
            let explicit = try XCTUnwrap(fonts.shapeFromPrimaryFamily(input, request: request), faces[row])
            let source = try XCTUnwrap(explicit.runs.first, faces[row])
            XCTAssertEqual(explicit.runs.count, 1, faces[row])
            XCTAssertEqual(source.glyphs.count, glyphCount, faces[row])
            let positioned = source.glyphs.enumerated().map { index, glyph in
                // These six glyphs are full-width at 26 units. Their 156-unit
                // row begins at x = 100 - 78, with the original baselines.
                XCTAssertEqual(glyph.advance.x, 26, accuracy: 1e-7, faces[row])
                return PositionedGlyph(id: glyph.id, position: Point2D(x: 22 + 26 * Double(index), y: baseline),
                                       advance: glyph.advance)
            }
            let actualRow = glyphs.dropFirst(row * glyphCount).prefix(glyphCount)
            for ((run, glyph, resources), expected) in zip(actualRow, positioned) {
                XCTAssertEqual(glyph.id, expected.id, faces[row])
                let outline = try XCTUnwrap(fonts.outline(expected.id, in: source.font), faces[row])
                XCTAssertFalse(outline.isEmpty, faces[row])
                XCTAssertEqual(try resources.outline(glyph.id, in: run.font), outline, faces[row])
                let origin = map(run.runToUser, glyph.position)
                XCTAssertEqual(origin.x, expected.position.x, accuracy: 1e-7, faces[row])
                XCTAssertEqual(origin.y, expected.position.y, accuracy: 1e-7, faces[row])
            }
            let run = try GlyphRun(font: source.font, fontSize: 26, glyphs: positioned,
                                   orientation: .horizontal, runToUser: .identity)
            let ink = try outlineSVG(run, fonts: fonts, name: faces[row]) { $0 }
            paths += "<path d=\"\(ink)\"/>"
        }
        return Data("""
        <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
          <path d="M20 100L180 100 M100 20L100 180" stroke="gray" stroke-width="0.5"/>
          \(paths)
          <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
        </svg>
        """.utf8)
    }

    private func notoSansColumnOffset(size: Double) -> Double {
        // The pinned font has ascender 1069 and descender -293 at 1000 units/em.
        return size * (1069.0 - 293.0) / 2000
    }

    private func leadingEdge(_ cell: TextSelectionGeometry, name: String) throws -> Point2D {
        let box = try XCTUnwrap(cell.contours.first, name)
        XCTAssertEqual(box.count, 4, name)
        let top = try XCTUnwrap(box.first, name), bottom = try XCTUnwrap(box.last, name)
        return Point2D(x: (top.x + bottom.x) / 2, y: (top.y + bottom.y) / 2)
    }

    private func rotatedVerticalReference(_ data: Data, name: String, resources: [String: SVGResource],
                                          text: any SVGTextProvider) throws -> Data {
        var source = try XCTUnwrap(String(data: data, encoding: .utf8))
        let textStart = try XCTUnwrap(source.range(of: #"<text id="text1""#)?.lowerBound)
        let textEnd = try XCTUnwrap(source.range(of: "</text>", range: textStart..<source.endIndex)?.upperBound)
        let original = String(source[textStart..<textEnd])
        let rotation = #"rotate="-45""#
        let decoration = #"text-decoration="underline""#
        XCTAssertTrue(original.contains(rotation), name)
        let underlined = original.contains(decoration)
        var unrotated = source
        unrotated.replaceSubrange(textStart..<textEnd, with: original.replacingOccurrences(of: rotation, with: "")
            .replacingOccurrences(of: decoration, with: ""))
        let document = try SVGDocument(data: Data(unrotated.utf8), source: "tests/" + name, limits: SVGLimits())
        let layout = try document.scene(resources: resources, text: text, preferredLanguages: ["en"])
        let diagonal = sqrt(0.5)
        var replacement = ""
        var orientations: Set<Bool> = []

        for command in layout.commands {
            guard case .glyphs(let part, _) = command else { continue }
            let runs = part.text.runs
            let cells = try part.geometry.selection(part.geometry.mapping.coverage)
            XCTAssertEqual(runs.count, cells.count, name)
            var lines = "", ink = ""
            for (run, cell) in zip(runs, cells) {
                let upright = run.orientation != .horizontal
                orientations.insert(upright)
                let first = try XCTUnwrap(run.glyphs.first, name)
                let pivot = upright ? try leadingEdge(cell, name: name) : map(run.runToUser, first.position)
                func turn(_ p: Point2D) -> Point2D {
                    let dx = p.x - pivot.x, dy = p.y - pivot.y
                    return Point2D(x: pivot.x + (dx + dy) * diagonal, y: pivot.y + (dy - dx) * diagonal)
                }
                ink += try outlineSVG(run, fonts: part.text.fonts, name: name, placement: turn)
                if underlined {
                    let length = run.glyphs.reduce(0.0) { sum, glyph in
                        sum + (upright && glyph.advance.x == 0 ? glyph.advance.y : glyph.advance.x)
                    }
                    guard length > 0 else { continue }
                    let offset = (upright ? 0.5 : 0) + 0.125
                    let start = Point2D(x: pivot.x - run.fontSize * offset, y: pivot.y)
                    let end = Point2D(x: start.x, y: start.y + length)
                    lines += "<path d=\"M\(coordinates(turn(start)))L\(coordinates(turn(end)))\" fill=\"none\" stroke=\"black\" stroke-width=\"\(run.fontSize / 16)\"/>"
                }
            }
            replacement += lines + "<path d=\"\(ink)\"/>"
        }
        XCTAssertEqual(orientations, [true, false], name)
        source.replaceSubrange(textStart..<textEnd, with: replacement)
        return Data(source.utf8)
    }

    private func circularTextReference(_ data: Data, resources: [String: SVGResource],
                                       text: any SVGTextProvider, actual: SVGScene) throws -> Data {
        let name = Self.circularText
        var source = try XCTUnwrap(String(data: data, encoding: .utf8))
        let start = try XCTUnwrap(source.range(of: #"<text id="text1""#)?.lowerBound, name)
        let path = try XCTUnwrap(source.range(of: ##"<textPath id="textPath1" xlink:href="#pathForText1" startOffset="-10">"##), name)
        let close = try XCTUnwrap(source.range(of: "</textPath>", range: path.upperBound..<source.endIndex), name)
        let body = String(source[path.upperBound..<close.lowerBound])
        XCTAssertTrue(source.contains(#"letter-spacing="5""#), name)
        let linear = """
        <svg viewBox="0 0 200 200"><text font-family="Mplus 1p" font-size="22" writing-mode="tb">\(body)</text></svg>
        """
        let straight = try SVGDocument(data: Data(linear.utf8), source: "tests/" + name, limits: SVGLimits())
            .scene(resources: resources, text: text, preferredLanguages: ["en"])
        let part = try XCTUnwrap(straight.commands.compactMap { command -> SVGTextLayout? in
            if case .glyphs(let layout, _) = command { return layout }
            return nil
        }.first, name)
        let actualLayouts = actual.commands.compactMap { command -> SVGTextLayout? in
            if case .glyphs(let layout, _) = command { return layout }
            return nil
        }
        let glyphsOnCircle = try XCTUnwrap(actualLayouts.first, name)
        let cells = try part.geometry.selection(part.geometry.mapping.coverage)
        let circleCells = try glyphsOnCircle.geometry.selection(glyphsOnCircle.geometry.mapping.coverage)
        XCTAssertEqual(part.text.runs.count, 7, name)
        XCTAssertEqual(part.text.runs.count, cells.count, name)
        XCTAssertEqual(cells.count, circleCells.count, name)
        var distance = -10.0
        var ink = "", lines = ""
        for ((run, cell), circleCell) in zip(zip(part.text.runs, cells), circleCells) {
            XCTAssertNotEqual(run.orientation, .horizontal, name)
            let advance = run.glyphs.reduce(0.0) { $0 + ($1.advance.x == 0 ? $1.advance.y : $1.advance.x) }
            let pivot = try leadingEdge(cell, name: name)
            // The four original arcs bound a radius-60 circle. Start at its
            // leftmost point and use the analytical tangent at the cell center.
            let angle = .pi + (distance + advance / 2) / 60
            let tx = -sin(angle), ty = cos(angle)
            let origin = Point2D(x: 100 + 60 * cos(angle) - tx * advance / 2,
                                 y: 100 + 60 * sin(angle) - ty * advance / 2)
            let actualOrigin = try leadingEdge(circleCell, name: name)
            XCTAssertEqual(actualOrigin.x, origin.x, accuracy: 0.45, name)
            XCTAssertEqual(actualOrigin.y, origin.y, accuracy: 0.45, name)
            func onCircle(_ p: Point2D) -> Point2D {
                let inline = p.y - pivot.y, normal = pivot.x - p.x
                return Point2D(x: origin.x + tx * inline - ty * normal, y: origin.y + ty * inline + tx * normal)
            }
            ink += try outlineSVG(run, fonts: part.text.fonts, name: name, placement: onCircle)
            // A collapsed space still follows the final visible glyph inside
            // textPath, so each of these overlines includes the next gap.
            let offset = 0.3 * run.fontSize
            let a = onCircle(Point2D(x: pivot.x + offset, y: pivot.y))
            let b = onCircle(Point2D(x: pivot.x + offset, y: pivot.y + advance + 5))
            lines += "<path d=\"M\(coordinates(a))L\(coordinates(b))\" fill=\"none\" stroke=\"black\" stroke-width=\"\(run.fontSize / 16)\"/>"
            distance += advance + 5
        }
        // The path closes at its start, displaced by the negative startOffset.
        // Place the straight continuation at the analytic point on the circle.
        let angle = Double.pi - 10.0 / 60
        let end = Point2D(x: 100 + 60 * cos(angle), y: 100 + 60 * sin(angle))
        let continuation = try XCTUnwrap(actualLayouts.dropFirst().first, name)
        let firstCaret = try XCTUnwrap(continuation.geometry.mapping.carets.first, name)
        XCTAssertEqual(firstCaret.position.x, end.x, accuracy: 0.05, name)
        XCTAssertEqual(firstCaret.position.y, end.y, accuracy: 0.05, name)
        let tail = String(source[start..<path.lowerBound]).replacingOccurrences(
            of: #"<text id="text1""#, with: "<text id=\"text1\" x=\"\(end.x)\" y=\"\(end.y)\"")
        source.replaceSubrange(start..<close.upperBound, with: lines + "<path d=\"\(ink)\" fill=\"black\"/>" + tail)
        return Data(source.utf8)
    }

    private func shiftedRotatedTextReference(_ data: Data, resources: [String: SVGResource],
                                             text: any SVGTextProvider, actual: SVGScene) throws -> Data {
        let name = Self.shiftedRotatedText
        var source = try XCTUnwrap(String(data: data, encoding: .utf8), name)
        let start = try XCTUnwrap(source.range(of: #"<text id="text1" font-family="Noto Sans" font-size="24" rotate="30">"#)?.lowerBound, name)
        let end = try XCTUnwrap(source.range(of: "</text>", range: start..<source.endIndex)?.upperBound, name)
        XCTAssertTrue(source.contains(#"d="M 40 130 L 100 40 L 160 130 Z""#), name)
        XCTAssertTrue(source[start..<end].contains(#"baseline-shift="10""#), name)
        let phrase = "abcdefghijklmnopqrstuvwxyz"
        XCTAssertTrue(source[start..<end].contains(phrase), name)
        let linear = """
        <svg viewBox="0 0 200 200"><text font-family="Noto Sans" font-size="24">\(phrase)</text></svg>
        """
        let straight = try SVGDocument(data: Data(linear.utf8), source: "tests/" + name, limits: SVGLimits())
            .scene(resources: resources, text: text, preferredLanguages: ["en"])
        func layout(_ scene: SVGScene) throws -> SVGTextLayout {
            try XCTUnwrap(scene.commands.compactMap { command -> SVGTextLayout? in
                if case .glyphs(let part, _) = command { return part }
                return nil
            }.first, name)
        }
        let part = try layout(straight)
        let actualRuns = try layout(actual).text.runs
        let side = hypot(60.0, 90.0)
        let lap = 2 * side + 120

        func triangle(_ distance: Double) -> Point2D {
            let s = distance < lap ? distance : distance - lap
            if s < side {
                return Point2D(x: 40 + 60 * s / side, y: 130 - 90 * s / side)
            }
            if s < 2 * side {
                let t = (s - side) / side
                return Point2D(x: 100 + 60 * t, y: 40 + 90 * t)
            }
            return Point2D(x: 160 - (s - 2 * side), y: 130)
        }

        var distance = 0.0, visible = 0, corners = 0
        var paths = ""
        for run in part.text.runs {
            let first = try XCTUnwrap(run.glyphs.first, name)
            let width = run.glyphs.reduce(0.0) { $0 + $1.advance.x }
            let next = distance + width
            let middle = distance + width / 2
            guard middle <= lap else { break }
            if [side, 2 * side, lap].contains(where: { distance < $0 && $0 < next }) { corners += 1 }
            let leading = triangle(distance), trailing = triangle(next), center = triangle(middle)
            let dx = trailing.x - leading.x, dy = trailing.y - leading.y
            let length = hypot(dx, dy)
            XCTAssertGreaterThan(length, 0, name)
            let tx = dx / length, ty = dy / length
            // Offset ten units above the baseline before rotating around the
            // shifted origin. A supplemental 30° rotation has sin=1/2.
            let x = center.x - tx * width / 2 + 10 * ty
            let y = center.y - ty * width / 2 - 10 * tx
            let cosine = sqrt(3.0) / 2
            let a = cosine * tx - ty / 2, b = cosine * ty + tx / 2
            XCTAssertLessThan(visible, actualRuns.count, name)
            let actualRun = try XCTUnwrap(actualRuns.dropFirst(visible).first, name)
            let actualOrigin = map(actualRun.runToUser, try XCTUnwrap(actualRun.glyphs.first, name).position)
            XCTAssertEqual(actualOrigin.x, x, accuracy: 1e-7, name)
            XCTAssertEqual(actualOrigin.y, y, accuracy: 1e-7, name)
            XCTAssertEqual(actualRun.runToUser.a, a, accuracy: 1e-7, name)
            XCTAssertEqual(actualRun.runToUser.b, b, accuracy: 1e-7, name)
            let pivot = map(run.runToUser, first.position)
            let ink = try outlineSVG(run, fonts: part.text.fonts, name: name) { p in
                let dx = p.x - pivot.x, dy = p.y - pivot.y
                return Point2D(x: x + a * dx - b * dy, y: y + b * dx + a * dy)
            }
            paths += "<path d=\"\(ink)\"/>"
            visible += 1
            distance = next
        }
        XCTAssertGreaterThanOrEqual(corners, 2, name)
        XCTAssertEqual(visible, actualRuns.count, name)
        source.replaceSubrange(start..<end, with: paths)
        return Data(source.utf8)
    }

    private func positionedTextReference(_ data: Data, name: String, resources: [String: SVGResource],
                                         text: any SVGTextProvider, actual: SVGScene) throws -> Data {
        var source = try XCTUnwrap(String(data: data, encoding: .utf8), name)
        func runs(in scene: SVGScene) -> [GlyphRun] {
            scene.commands.flatMap { command -> [GlyphRun] in
                if case .glyphs(let layout, _) = command { return layout.text.runs }
                return []
            }
        }
        func naturalWidths(_ value: String, size: Int) throws -> [Double] {
            let xml = """
            <svg viewBox="0 0 200 200"><text font-family="Noto Sans" font-size="\(size)">\(value)</text></svg>
            """
            let linear = try SVGDocument(data: Data(xml.utf8), source: "tests/" + name, limits: SVGLimits())
                .scene(resources: resources, text: text, preferredLanguages: ["en"])
            let widths = runs(in: linear).map { run in run.glyphs.reduce(0.0) { $0 + $1.advance.x } }
            XCTAssertEqual(widths.count, value.count, name)
            return widths
        }
        func replaceText(_ id: String, with replacement: String) throws {
            let start = try XCTUnwrap(source.range(of: "<text id=\"\(id)\"")?.lowerBound, name)
            let end = try XCTUnwrap(source.range(of: "</text>", range: start..<source.endIndex)?.upperBound, name)
            source.replaceSubrange(start..<end, with: replacement)
        }

        var expected: [Point2D] = []
        if name == Self.coordinateAnchor {
            XCTAssertTrue(source.contains(#"y="100 120""#), name)
            let width = try XCTUnwrap(naturalWidths("T", size: 22).first, name)
            let suffix = try naturalWidths("ext", size: 22)
            let firstX = 100 - width / 2
            // The new y starts another chunk at the unanchored end of T.
            let secondX = 100 + width - suffix.reduce(0, +) / 2
            var x = secondX
            let positions = [Point2D(x: firstX, y: 100)] + suffix.map { advance in
                defer { x += advance }
                return Point2D(x: x, y: 120)
            }
            expected = positions + positions
            for (id, fill) in [("text1", "red"), ("text2", "black")] {
                try replaceText(id, with: """
                <text x="\(firstX)" y="100" fill="\(fill)">T</text>
                <text x="\(secondX)" y="120" fill="\(fill)">ext</text>
                """)
            }
        } else {
            let letter = name == Self.negativeLetterSpacing
            let value = letter ? "Text" : "Te xt"
            XCTAssertTrue(source.contains(letter ? #"letter-spacing="-10000""# : #"word-spacing="-10000""#), name)
            let widths = try naturalWidths(value, size: 24)
            // Express spacing with signed dx values while preserving a single
            // shaping run. Derive the center from all glyph edges.
            let offsets = letter ? [0.0, -10_000, -10_000, -10_000] : [0.0, 0, -5_000, -5_000, 0]
            var pen = 0.0
            let initials = zip(widths, offsets).map { width, offset in
                pen += offset
                defer { pen += width }
                return pen
            }
            let left = try XCTUnwrap(initials.min(), name)
            let right = try XCTUnwrap(zip(initials, widths).map { start, width in start + width }.max(), name)
            let x = 100 - (left + right) / 2
            expected = initials.map { Point2D(x: $0 + x, y: 100) }
            // The visible glyphs leave the viewport. The space can remain
            // inside it, so check every origin, including the space.
            for (index, pair) in zip(value, expected).enumerated() where pair.0 != " " {
                XCTAssertTrue(expected[index].x + widths[index] < 0 || expected[index].x > 200, name)
            }
            let dx = offsets.map { String($0) }.joined(separator: " ")
            try replaceText("text1", with: "<text x=\"\(x)\" y=\"100\" dx=\"\(dx)\">\(value)</text>")
        }

        let measured = try runs(in: actual).map { run in
            map(run.runToUser, try XCTUnwrap(run.glyphs.first, name).position)
        }
        XCTAssertEqual(measured.count, expected.count, name)
        for (point, target) in zip(measured, expected) {
            XCTAssertEqual(point.x, target.x, accuracy: 1e-7, name)
            XCTAssertEqual(point.y, target.y, accuracy: 1e-7, name)
        }
        return Data(source.utf8)
    }

    private func metalPixels(_ scene: SVGScene, width: Int, height: Int, renderer: MVGRenderer,
                             stage: inout String, naturalSize: Bool = false) async throws -> [UInt8] {
        let sx = naturalSize ? 1 : Double(width) / scene.bounds.size.width
        let sy = naturalSize ? 1 : Double(height) / scene.bounds.size.height
        stage = "record"
        let list = try SVGRecorder.record(scene)
        stage = "compile"
        let compiled = try await renderer.compile(list)
        stage = "render"
        let request = try RenderRequest(pageToPixels: .init(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0),
                                        region: .init(x: 0, y: 0, width: width, height: height))
        let tile = try await renderer.render(compiled, request: request)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes {
            tile.texture.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                                  from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        for i in stride(from: 0, to: bytes.count, by: 4) { bytes.swapAt(i, i + 2) }
        return bytes
    }

    private func checkEquivalent(_ actual: [UInt8], _ control: [UInt8], result: inout Result) {
        let convolution = ConvolutionReference.includes(result.name)
        let pixelReference = ResvgPixelReference(rawValue: result.name)
        let expected: [UInt8]
        if convolution {
            guard let pixels = ConvolutionReference.pixels(result.name, over: control) else {
                result.equivalentPixels = false
                return
            }
            expected = pixels
        } else if let pixelReference {
            guard let pixels = pixelReference.pixels(over: control) else {
                result.equivalentPixels = false
                return
            }
            expected = pixels
        } else {
            expected = control
        }
        result.equivalentPixels = actual == expected
        let transformedTile = result.name == "filters/feTile/complex-transform.svg"
        let colorDodge = result.name == Self.colorDodge
        let expandedLineJoin = result.name == Self.arcLineJoin || result.name == Self.clippedMiterJoin
        let explicitStroke = [Self.squarePointCaps, Self.lineGradientFallback, Self.negativeStrokeWidth].contains(result.name)
        let explicitMarker = result.name.hasPrefix("painting/marker/")
            && Self.markerOutlines.contains(URL(fileURLWithPath: result.name).lastPathComponent)
        let explicitPaintServer = [Self.gradientUnitsFallback, Self.usePatternBounds].contains(result.name)
        let singularPattern = result.name == Self.singularPatternTransform
        let patternOverflow = result.name == Self.patternOverflow
        let nestedPattern = result.name == Self.nestedPattern
        let filterList = result.name == Self.repeatFilterURL || result.name == Self.grayscaleAfterURL
        let rootFilter = result.name == Self.rootFilter
        let explicitClipOutline = result.name == Self.viewBoxCircleClip || result.name == Self.rootViewBoxClip
        let explicitImageGeometry = Self.autoSizeVectorImages.contains(result.name)
        let blurCrop = result.name == Self.fractionalBlurCrop
        let gradientPaintBlur = result.name == "filters/filter/in=FillPaint-with-gradient.svg"
        guard Self.rotatedVerticalCases.contains(result.name) || result.name == Self.circularText
                || result.name == Self.shiftedRotatedText || result.name == Self.japaneseFallback
                || result.name == Self.percentageKerning || transformedTile || colorDodge || expandedLineJoin
                || explicitStroke || explicitMarker || explicitPaintServer || nestedPattern || singularPattern || patternOverflow
                || convolution || filterList || pixelReference != nil || rootFilter || explicitClipOutline || explicitImageGeometry
                || blurCrop || gradientPaintBlur,
              actual.count == expected.count else { return }
        var sum = 0, outliers = 0
        var saturationOutliersInRange = true
        var blurCropMatches = true
        var paintColorsMatch = true
        for index in stride(from: 0, to: actual.count, by: 4) {
            var maxDelta = 0
            for channel in index..<(index + 4) {
                let delta = abs(Int(actual[channel]) - Int(expected[channel]))
                sum += delta
                maxDelta = max(maxDelta, delta)
            }
            if blurCrop && maxDelta > 0 {
                // At 500 × 500 the right edge is at x = 262.5. A separate clip
                // can round that half-covered column differently. Every other sample is exact.
                let pixel = index / 4
                blurCropMatches = blurCropMatches && maxDelta <= 3 && pixel % 500 == 262
                    && (100..<225).contains(pixel / 500)
            }
            if gradientPaintBlur {
                // Quartz can round an expanded-gradient channel differently
                // on the separate surface. The geometric coverage stays exact.
                paintColorsMatch = paintColorsMatch && maxDelta <= 1 && actual[index+3] == expected[index+3]
            }
            if maxDelta > 32 {
                outliers += 1
                if pixelReference == .largeSaturation && !ResvgPixelReference.allowsSaturationRounding(actual, at: index) {
                    saturationOutliersInRange = false
                }
            }
        }
        let mean = Double(sum) / Double(actual.count)
        let fraction = Double(outliers * 4) / Double(actual.count)
        result.equivalentMean = mean
        result.equivalentOutliers = fraction
        if blurCrop {
            result.equivalentPixels = blurCropMatches
            return
        }
        if gradientPaintBlur {
            result.equivalentPixels = paintColorsMatch
            return
        }
        if convolution {
            if !ConvolutionReference.requiresExactPixels(result.name) {
                result.equivalentPixels = mean <= 0.2 && outliers == 0
            }
            return
        }
        if let pixelReference {
            switch pixelReference {
            case .maskedBackdrop:
                result.equivalentPixels = mean <= 0.025 && outliers == 0
            case .negativeSaturation:
                result.equivalentPixels = mean <= 0.25 && outliers == 0
            case .stitchedNoise:
                result.equivalentPixels = mean <= 0.0001 && outliers == 0
            case .largeSaturation:
                result.equivalentPixels = mean <= 0.15 && saturationOutliersInRange
            case .hugeGaussianBlur, .integerRGBFill:
                break // Keep byte equality with the analytic pixels.
            }
            return
        }
        if rootFilter { return } // Keep byte equality with the explicitly filtered group.
        if explicitImageGeometry { return } // Report differences between the vector image and inline geometry.
        if explicitClipOutline {
            if result.name == Self.viewBoxCircleClip {
                // The circle shorthand and the explicit intersection arcs differ at a few edge samples.
                result.equivalentPixels = mean <= 0.012 && fraction <= 0.00012
            } else {
                // Quartz can round the coverage of the clipped star differently from a direct fill.
                result.equivalentPixels = mean <= 0.001 && outliers == 0
            }
            return
        }
        if filterList {
            if result.name == Self.grayscaleAfterURL {
                result.equivalentPixels = mean <= 0.15 && outliers == 0
            }
            return
        }
        if singularPattern { return } // Require byte equality with the stroke-only control.
        if patternOverflow {
            // Quartz rounds a few coverage samples at the rounded target edge.
            result.equivalentPixels = mean <= 0.005 && fraction <= 0.00002
            return
        }
        if nestedPattern {
            // Separate rectangle draws can round shared subpixel edges
            // differently from the control's compound paths.
            result.equivalentPixels = mean <= 0.055 && outliers == 0
            return
        }
        if transformedTile {
            // The offscreen tile pass samples the transformed edges on a
            // different raster grid from the explicit vector pattern.
            result.equivalentPixels = mean <= 0.8 && fraction <= 0.015
            return
        }
        if colorDodge {
            // The source ramp is quantized before blending. The explicit ramp
            // also splits the geometry along two edges of the overlap.
            result.equivalentPixels = mean <= 0.2 && fraction <= 0.00002
            return
        }
        if expandedLineJoin {
            // Quartz expands the actual stroke before transforming it. The
            // control strokes the body at render scale, changing its edge coverage.
            result.equivalentPixels = mean <= 0.05 && fraction <= 0.0006
            return
        }
        if explicitStroke {
            result.equivalentPixels = mean <= 0.03 && fraction <= 0.0004
            return
        }
        if explicitMarker {
            // Clipped marker surfaces round their triangle edges differently
            // from vector fills, especially where two markers overlap.
            if result.name.hasPrefix("painting/marker/target-with-subpaths-") {
                // Interior samples at the first, internal and last endpoints
                // still have to agree in color and alpha, including the close.
                let positions = [(350, 130), (150, 130), (287, 329), (87, 329)]
                let interiorsMatch = positions.allSatisfy { x, y in
                    let offset = (y * 500 + x) * 4
                    guard offset + 4 <= actual.count else { return false }
                    return (offset..<(offset + 4)).allSatisfy { abs(Int(actual[$0]) - Int(control[$0])) <= 2 }
                }
                result.equivalentPixels = interiorsMatch && mean <= 0.14 && fraction <= 0.0016
            } else {
                result.equivalentPixels = mean <= 0.07 && fraction <= 0.0012
            }
            return
        }
        if explicitPaintServer {
            // The absolute control can use a different pattern raster grid.
            result.equivalentPixels = mean <= 0.6 && fraction <= 0.012
            return
        }
        if result.name == Self.percentageKerning {
            // Absolute positioning and accumulated advances can round on
            // opposite sides of a Core Graphics antialiasing boundary.
            result.equivalentPixels = mean <= 0.0001 && outliers == 0
            return
        }
        // Metal's glyph and filled-outline edges can round differently.
        // Bound both the total difference and the number of affected pixels.
        if result.name == Self.circularText {
            // Compare analytical tangents to the measured Bézier path, whose
            // chord sampling shifts glyph edges by part of a user-space unit.
            result.equivalentPixels = mean <= 0.18 && fraction <= 0.007
        } else if result.name == Self.shiftedRotatedText {
            // Explicit outlines and positioned glyphs can place an
            // antialiased boundary sample on opposite sides of a rounding tie.
            result.equivalentPixels = mean <= 0.001 && fraction <= 0.00001
        } else if result.backend == "metal" {
            result.equivalentPixels = mean <= 0.002 && fraction <= 0.00005
        }
    }

    // The pinned on-feImage PNG has an opaque white matte. Check the actual
    // premultiplied colors against the embedded bitmap before any matte.
    private func checkNearestFilterImage(_ data: Data, filtered: [UInt8], renderer: MVGRenderer,
                                         text: any SVGTextProvider) async throws {
        let xml = String(decoding: data, as: UTF8.self)
        let start = try XCTUnwrap(xml.range(of: "data:image/png;base64,")).upperBound
        let end = try XCTUnwrap(xml[start...].firstIndex(of: "\""))
        let encoded = xml[start..<end].filter { !$0.isWhitespace }
        let png = try XCTUnwrap(Data(base64Encoded: encoded))
        let image = try XCTUnwrap(Self.decode(png))
        guard image.width == 64, image.height == 64, filtered.count == 500 * 500 * 4 else {
            return XCTFail("Unexpected on-feImage fixture dimensions")
        }
        let source = try bitmap(64, 64)
        source.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        source.flush()
        // Own the pixels across the asynchronous Metal draw below.
        let bytes = Array(UnsafeRawBufferPointer(start: source.data, count: 64 * 64 * 4))

        // The default filter region extends the 120-unit square by 10% on
        // either side. Render that same 144-unit image without the filter.
        let directXML = """
        <svg viewBox="0 0 200 200" xmlns="http://www.w3.org/2000/svg">
          <image x="28" y="28" width="144" height="144" image-rendering="optimizeSpeed"
                 href="data:image/png;base64,\(encoded)"/>
          <rect x="1" y="1" width="198" height="198" fill="none" stroke="black"/>
        </svg>
        """
        let direct = try SVGDocument(data: Data(directXML.utf8), source: "direct.svg", limits: SVGLimits())
            .scene(text: text)
        var stage = "direct image"
        let actual = try await metalPixels(direct, width: 500, height: 500, renderer: renderer, stage: &stage)
        XCTAssertTrue(actual == filtered, "on-feImage direct and filtered bytes differ")

        // Integer pixel-center mapping with ties assigned to the lower texel.
        let index = (0..<360).map { ((2 * $0 + 1) * 64 - 1) / 720 }
        var rgb = 0, alpha = 0
        for y in 0..<360 {
            for x in 0..<360 {
                let dst = ((y + 70) * 500 + x + 70) * 4
                let src = (index[y] * 64 + index[x]) * 4
                for c in 0..<3 where filtered[dst + c] != bytes[src + c] { rgb += 1 }
                if filtered[dst + 3] != bytes[src + 3] { alpha += 1 }
            }
        }
        XCTAssertEqual(rgb, 0, "on-feImage RGB channels")
        XCTAssertEqual(alpha, 0, "on-feImage alpha")
    }

    private func check(_ name: String, root: URL, referenceImagePath: String?,
                       controlPath: String?, resources: [String: SVGResource],
                       renderer: MVGRenderer, text: any SVGTextProvider,
                       checkEquivalence: Bool, explicitBoldItalic: Bool,
                       appleCJKFonts: [URL]?,
                       filterAlphaProbes: [FilterAlphaProbe]) async throws -> [Result] {
        let url = root.appendingPathComponent("tests/" + name)
        let data = try Data(contentsOf: url)
        let png = referenceImagePath.map { URL(fileURLWithPath: $0) }
            ?? url.deletingPathExtension().appendingPathExtension("png")
        let image = try referenceImage(Data(contentsOf: png))
        let w = image.width, h = image.height
        let reference = try bitmap(w, h)
        reference.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        reference.flush()

        var stage = "parse"
        let scene: SVGScene
        do {
            let doc = try SVGDocument(data: data, source: "tests/" + name, limits: SVGLimits())
            stage = "scene"
            // The pinned language references use resvg's generic English preference.
            scene = try doc.scene(resources: resources, text: text, preferredLanguages: ["en"])
        } catch {
            try Task.checkCancellation()
            return [Result(name: name, backend: "metal", status: stage, detail: String(describing: error))]
        }

        // Keep the original comparison independent of the explicit resvg control.
        let controlBitmap = try controlPath.map { path in
            let control = try referenceImage(Data(contentsOf: URL(fileURLWithPath: path)))
            guard control.width == w, control.height == h else { throw SVGError.invalidGeometry }
            let context = try bitmap(w, h)
            context.draw(control, in: CGRect(x: 0, y: 0, width: w, height: h))
            context.flush()
            return context
        }
        func checkControl(_ bytes: [UInt8], result: inout Result) throws {
            guard let controlBitmap else { return }
            let comparison = try compare(bytes, reference: controlBitmap, name: name, backend: result.backend,
                                         filterAlphaProbes: [])
            result.equivalentMean = comparison.mean
            result.equivalentOutliers = comparison.outliers
            result.equivalentPixels = comparison.status == "match"
        }
        let equivalent: SVGScene?
        if checkEquivalence && controlBitmap == nil {
            if name == Self.percentageKerning {
                let runs = scene.commands.flatMap { command -> [GlyphRun] in
                    if case .glyphs(let layout, _) = command { return layout.text.runs }
                    return []
                }
                let origins = runs.flatMap { run in run.glyphs.map { map(run.runToUser, $0.position) } }
                XCTAssertEqual(origins.count, Self.kerningOrigins.count, name)
                for (point, x) in zip(origins, Self.kerningOrigins) {
                    XCTAssertEqual(point.x, x, accuracy: 1e-7, name)
                    XCTAssertEqual(point.y, 100, accuracy: 1e-7, name)
                }
            }
            let control: Data
            if ConvolutionReference.includes(name) || ResvgPixelReference(rawValue: name) != nil {
                control = ResvgPixelReference.frame
            } else if name == Self.japaneseFallback {
                let suiteFont = root.appendingPathComponent("fonts/MPLUS1p-Regular.ttf")
                control = try japaneseFallbackReference(scene, suiteFont: suiteFont, appleFonts: appleCJKFonts)
            } else if Self.rotatedVerticalCases.contains(name) {
                control = try rotatedVerticalReference(data, name: name, resources: resources, text: text)
            } else if name == Self.circularText {
                control = try circularTextReference(data, resources: resources, text: text, actual: scene)
            } else if name == Self.shiftedRotatedText {
                control = try shiftedRotatedTextReference(data, resources: resources, text: text, actual: scene)
            } else if [Self.coordinateAnchor, Self.negativeLetterSpacing, Self.negativeWordSpacing].contains(name) {
                control = try positionedTextReference(data, name: name, resources: resources, text: text, actual: scene)
            } else {
                control = try equivalentSVG(data, name: name, resources: resources,
                                            explicitBoldItalic: explicitBoldItalic)
            }
            let document = try SVGDocument(data: control,
                                           source: "tests/" + name, limits: SVGLimits())
            let candidate = try document.scene(resources: resources, text: text, preferredLanguages: ["en"])
            XCTAssertEqual(candidate.bounds, scene.bounds, name)
            equivalent = candidate
        } else {
            equivalent = nil
        }

        var results = [Result]()
        do {
            let bytes = try await metalPixels(scene, width: w, height: h, renderer: renderer, stage: &stage)
            if name == "painting/image-rendering/on-feImage.svg" {
                try await checkNearestFilterImage(data, filtered: bytes, renderer: renderer, text: text)
            }
            if w == 500 && h == 500 {
                func checkPixel(_ x: Int, _ y: Int, _ rgba: [Double]) {
                    for (channel, value) in rgba.enumerated() {
                        XCTAssertEqual(Double(bytes[(y * w + x) * 4 + channel]), value, accuracy: 1,
                                       "\(name) (\(x),\(y)) channel \(channel)")
                    }
                }
                switch name {
                case "paint-servers/pattern/recursive-on-child.svg":
                    for rows in [55..<220, 280..<445] {
                        checkGridInterior(bytes, name: name, rows: rows)
                    }
                case "paint-servers/pattern/self-recursive.svg", "paint-servers/pattern/self-recursive-on-child.svg":
                    // The recursive fill disappears. The green stroke remains.
                    // Avoid the rounded target boundary and its dark blue stroke.
                    checkGridInterior(bytes, name: name)
                case "structure/image/external-png.svg", "masking/clip/simple-case.svg":
                    let strip = 1.5 * 500 / 80 - 9.0
                    for x in [9, 490] {
                        for y in [9, 490] {
                            checkPixel(x, y, [0, 0, 0, 255 * (1 - (1 - strip) * (1 - strip))])
                        }
                    }
                case "structure/image/recursive-2.svg":
                    for x in [57, 442] {
                        for y in [57, 442] { checkPixel(x, y, [0, 0, 0, 255 * 0.75]) }
                    }
                case "text/text-decoration/all-types-inline.svg",
                     "text/text-decoration/all-types-inline-no-spaces.svg",
                     "text/text-decoration/all-types-inline-comma-separated.svg":
                    // Noto Sans T and e at 120 px/em, 1.25 px half-stroke.
                    let tx = 125 + 10 * 0.12 + 1.25 - 127
                    let ty = 250 - 635 * 0.12 - 1.25 - 172
                    let ex = 125 + 999 * 0.12 - 1.25 - 243
                    let ey = 250 - 251 * 0.12 - 1.25 - 218
                    checkPixel(127, 172, [0, 128 * (1 - (1 - tx) * ty), 0, 255])
                    checkPixel(243, 218, [0, 128 * (1 - ex * ey), 0, 255])
                case "painting/fill-opacity/on-text.svg", "painting/paint-order/on-text.svg",
                     "painting/paint-order/on-tspan.svg":
                    // Noto Sans T at 160 px/em. The diagonal opposite the
                    // inner corner is empty, even for fill after stroke.
                    let centered = name == "painting/fill-opacity/on-text.svg"
                    let x = centered ? 149 : 137
                    let y = centered ? 199 : 154
                    let radius = centered ? 1.25 : 6.25
                    let origin = centered ? 250 - 1920 * 0.08 : 80
                    let vertical = origin + 323 * 0.16 + radius - Double(x)
                    let horizontal = (centered ? 300.0 : 250.0) - 635 * 0.16 + radius - Double(y)
                    let area = 1 - (1 - vertical) * (1 - horizontal)
                    checkPixel(x, y, centered ? [0, 128 * area, 0, 255 * area] : [0, 0, 255 * area, 255 * area])
                case "text/text-decoration/tspan-decoration.svg":
                    // Yellow n under a red stroke. The exposed green channel
                    // measures the part outside both the stem and bottom edge.
                    let origin = 250 - 10111 * 0.02
                    let left = origin + 4226 * 0.04 + 0.625
                    let right = origin + 4313 * 0.04 - 0.625
                    checkPixel(217, 249, [255, 255 * (218 - left) * 0.375, 0, 255])
                    checkPixel(219, 249, [255, 255 * (right - 219) * 0.375, 0, 255])
                case Self.colorDodge:
                    for x in 100..<400 {
                        let t = (Double(x) + 0.5 - 100) / 350
                        checkPixel(x, 100, [0, 128 + 127 * t, 0, 255])
                    }
                case "structure/image/image-with-float-size-scaling.svg":
                    for y in [7, 492] {
                        for x in [7, 492] { checkPixel(x, y, [0, 0, 0, 255 * 0.75]) }
                    }
                case "painting/stroke/linear-gradient-on-text.svg", "painting/stroke/radial-gradient-on-text.svg":
                    // Pinned Noto Sans x: the right diagonal starts at font x=1157
                    // relative to the centered word, at 150 px/em and 1000 units/em.
                    let slope = 138.0 / 202.0
                    let left = 250 - 1920 * 0.15 / 2
                    let corner = left + 1157 * 0.15 + 5 * slope - 5 * hypot(1, slope)
                    let gap = 277 - corner
                    let coverage = 0.6 + gap * gap / (2 * slope)
                    XCTAssertEqual(Double(bytes[(199 * w + 276) * 4 + 3]), coverage * 255, accuracy: 1, name)
                case "text/tspan/mixed-xml-space-2.svg":
                    // The red e's bar covers 0.26 of this row (321/1000 em
                    // at 60 px/em). The gray guide covers 5/8 of the column.
                    let red = 321 * 0.06 - 19
                    let gray = (1 - red) * 0.625
                    let expected = [255 * red + 128 * gray, 128 * gray, 128 * gray, 255 * (red + gray)]
                    for (channel, value) in expected.enumerated() {
                        XCTAssertEqual(Double(bytes[(230 * w + 249) * 4 + channel]), value, accuracy: 1, name)
                    }
                default: break
                }
            }
            var result = try compare(bytes, reference: reference, name: name, backend: "metal",
                                     filterAlphaProbes: filterAlphaProbes)
            try checkControl(bytes, result: &result)
            if let equivalent {
                let expected = try await metalPixels(equivalent, width: w, height: h, renderer: renderer, stage: &stage)
                checkEquivalent(bytes, expected, result: &result)
            }
            results.append(result)
        } catch {
            try Task.checkCancellation()
            results.append(Result(name: name, backend: "metal", status: stage, detail: String(describing: error)))
        }
        return results
    }

    private func shaped(_ string: String, fonts: HBFonts, families: [String] = ["Noto Sans"],
                        face: String? = nil, weight: Double = 400, style: FontStyle = .normal,
                        language: String? = nil) throws -> TextBlob {
        let range = try TextIndexMap(string).range(0..<string.utf8.count, in: .utf8)
        return try fonts.shape(range, request: FontRequest(
            descriptor: FontDescriptor(families: families, face: face, weight: weight),
            size: 64, style: style, language: language, script: nil,
            features: FontFeatures([:]), orientation: .horizontal))
    }

    private func checkHarfBuzzBoldItalic(_ files: [URL], hasRealFace: Bool) throws {
        let fonts = try HBFonts(files: files)
        let boldItalic = try shaped("Text", fonts: fonts, weight: 700, style: .italic)
        let boldRun = try XCTUnwrap(boldItalic.runs.first)
        if hasRealFace {
            let named = try shaped("Text", fonts: fonts, face: "NotoSans-BoldItalic")
            let namedRun = try XCTUnwrap(named.runs.first)
            XCTAssertEqual(boldRun.font, namedRun.font)
            XCTAssertTrue(fonts.fonts.contains(boldRun.font))
            XCTAssertEqual(boldRun.glyphs.map(\.advance), namedRun.glyphs.map(\.advance))
            return
        }
        let italic = try shaped("Text", fonts: fonts, style: .italic)
        let namedItalic = try shaped("Text", fonts: fonts, face: "NotoSans-Italic", weight: 700, style: .italic)
        let bold = try shaped("Text", fonts: fonts, weight: 700)
        let namedBold = try shaped("Text", fonts: fonts, face: "NotoSans-Bold")
        let plainRun = try XCTUnwrap(italic.runs.first)
        XCTAssertEqual(namedItalic.runs.first?.font, plainRun.font)
        XCTAssertEqual(bold.runs.first?.font, namedBold.runs.first?.font)
        XCTAssertNotEqual(boldRun.font, plainRun.font)
        XCTAssertEqual(boldRun.glyphs.map(\.id), plainRun.glyphs.map(\.id))
        XCTAssertEqual(boldRun.glyphs.map(\.advance), plainRun.glyphs.map(\.advance))
        let glyph = try XCTUnwrap(plainRun.glyphs.first?.id)
        let plainPath = try XCTUnwrap(italic.fonts.outline(glyph, in: plainRun.font))
        let boldPath = try XCTUnwrap(boldItalic.fonts.outline(glyph, in: boldRun.font))
        XCTAssertGreaterThan(try PathMeasure(boldPath, tolerance: 0.001).bounds.size.width,
                             try PathMeasure(plainPath, tolerance: 0.001).bounds.size.width)
        XCTAssertEqual(try italic.fonts.outline(glyph, in: plainRun.font), plainPath)
    }

    private func checkHarfBuzzJapaneseFallback(_ files: [URL]) throws {
        let fonts = try HBFonts(files: files)
        let japanese = try shaped("漢カー", fonts: fonts, families: ["Hiragino Sans"], language: "ja")
        let inferred = try shaped("漢カー", fonts: fonts)
        let explicit = try shaped("漢カー", fonts: fonts, language: "ja-JP")
        let face = try XCTUnwrap(japanese.runs.first?.font)
        XCTAssertEqual(japanese.runs.map(\.font), [face])
        XCTAssertEqual(explicit.runs.map(\.font), [face])
        XCTAssertEqual(inferred.runs.map(\.font), [face])
        XCTAssertEqual(explicit.runs.flatMap(\.glyphs).map(\.id), japanese.runs.flatMap(\.glyphs).map(\.id))
        let traditional = try shaped("漢カー", fonts: fonts, language: "zh-Hant")
        let pingFang = try shaped("漢", fonts: fonts, families: ["PingFang TC"])
        XCTAssertEqual(traditional.runs.first?.font, pingFang.runs.first?.font)
        XCTAssertNotEqual(traditional.runs.first?.font, face)
        let requested = try shaped("漢カー", fonts: fonts, families: ["Mplus 1p"], language: "ja")
        let mplus = try shaped("漢", fonts: fonts, families: ["Mplus 1p"])
        XCTAssertEqual(requested.runs.map(\.font), [try XCTUnwrap(mplus.runs.first?.font)])
        XCTAssertNotEqual(requested.runs.first?.font, face)
    }

    private func checkSupplementaryColorFont(_ text: SVGHarfBuzzProvider, renderer: MVGRenderer) async throws {
        let width = 220, height = 80
        let xml = """
        <svg width="\(width)" height="\(height)" font-size="20">
            <text x="4" y="30" font-family="Noto Color Emoji">🏳️‍🌈</text>
            <text x="44" y="30" font-family="Noto Sans">Z</text>
            <text x="84" y="30" font-family="Noto Sans, Noto Color Emoji">Z</text>
            <text x="124" y="30" font-family="Noto Color Emoji, Noto Sans">Z</text>
        </svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "mixed-fonts.svg", limits: SVGLimits())
        let scene = try document.scene(text: text)
        let blobs = scene.commands.compactMap { command -> TextBlob? in
            guard case .glyphs(let layout, _) = command else { return nil }
            return layout.text
        }
        XCTAssertEqual(blobs.count, 4)
        let emoji = try XCTUnwrap(blobs.first)
        XCTAssertEqual(emoji.mapping?.clusters.count, 1)
        let run = try XCTUnwrap(emoji.runs.first)
        XCTAssertEqual(run.glyphs.count, 1)
        let glyph = try XCTUnwrap(run.glyphs.first?.id)
        XCTAssertNil(try emoji.fonts.outline(glyph, in: run.font))
        XCTAssertEqual(try emoji.fonts.bitmap(glyph, in: run.font, pixelsPerEm: 20).format, .premultipliedSRGBA8)
        let nativeFont = try XCTUnwrap(blobs.dropFirst().first?.runs.first?.font)
        XCTAssertEqual(nativeFont.scope, run.font.scope)
        XCTAssertNotEqual(nativeFont, run.font)
        for latin in blobs.dropFirst() {
            let latinRun = try XCTUnwrap(latin.runs.first)
            XCTAssertEqual(latinRun.font, nativeFont)
            let glyph = try XCTUnwrap(latinRun.glyphs.first?.id)
            XCTAssertFalse(try XCTUnwrap(latin.fonts.outline(glyph, in: latinRun.font)).isEmpty)
        }
        var stage = "record"
        let pixels = try await metalPixels(scene, width: width, height: height, renderer: renderer, stage: &stage)
        func hasInk(startingAt start: Int) -> Bool {
            (0..<height).contains { y in
                (start..<(start + 36)).contains { x in pixels[(y * width + x) * 4 + 3] > 128 }
            }
        }
        XCTAssertTrue([4, 44, 84, 124].allSatisfy(hasInk(startingAt:)))
    }

    private func checkFontRelativeTextLengths(_ text: any SVGTextProvider, renderer: MVGRenderer) async throws {
        let width = 240, height = 200
        let source = """
        <svg width="\(width)" height="\(height)" font-family="Noto Sans" font-size="20">
          <text x="4" y="48" kerning="1em">A<tspan font-size="40">B</tspan>C</text>
          <text x="6em" y="2ex" font-size-adjust=".3" writing-mode="tb"
                textLength="calc(25% + 5ex)" lengthAdjust="spacingAndGlyphs">ABC</text>
        </svg>
        """
        // The inherited gap is 20. The y coordinate is 2 × 6 and the
        // vertical target is one quarter of 200 plus 5 × 6.
        let control = source.replacingOccurrences(of: #"kerning="1em""#, with: #"kerning="20""#)
            .replacingOccurrences(of: #"x="6em" y="2ex""#, with: #"x="120" y="12""#)
            .replacingOccurrences(of: #"textLength="calc(25% + 5ex)""#, with: #"textLength="80""#)
        let actual = try SVGDocument(data: Data(source.utf8), source: "font-lengths.svg", limits: SVGLimits()).scene(text: text)
        let expected = try SVGDocument(data: Data(control.utf8), source: "font-lengths-control.svg", limits: SVGLimits()).scene(text: text)
        var stage = "record"
        let actualMetal = try await metalPixels(actual, width: width, height: height, renderer: renderer, stage: &stage)
        let expectedMetal = try await metalPixels(expected, width: width, height: height, renderer: renderer, stage: &stage)
        XCTAssertTrue(actualMetal == expectedMetal, "Font-relative text lengths differ from explicit coordinates")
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
        let formats: Set<String> = ["ttf", "otf", "ttc", "otc"]
        let suiteFonts = try fm.contentsOfDirectory(at: root.appendingPathComponent("fonts"), includingPropertiesForKeys: nil)
            .filter { formats.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let supplementalFonts = (selection.fontFiles ?? []).map { URL(fileURLWithPath: $0) }
        let files = suiteFonts + supplementalFonts
        let appleCJKFonts = selection.fontProfile == "apple-cjk" ? supplementalFonts : nil
        let explicitBoldItalic = selection.textBackend == "harfbuzz" && selection.fontProfile == "noto-bold-italic"
        let renderer = try MVGRenderer()
        guard selection.textBackend == "harfbuzz" else { return XCTFail("Expected HarfBuzz manifest") }
        if selection.cases.contains(Self.fontShorthand),
           explicitBoldItalic || selection.fontFiles?.isEmpty != false {
            try checkHarfBuzzBoldItalic(files, hasRealFace: explicitBoldItalic)
        }
        if appleCJKFonts != nil, selection.equivalentCases?.contains(Self.japaneseFallback) == true {
            try checkHarfBuzzJapaneseFallback(files)
        }
        let text = try SVGHarfBuzzProvider(fontFiles: files, genericFamilies: [
            "serif": "Noto Serif", "sans-serif": "Noto Sans", "monospace": "Noto Mono",
            "system-ui": "Noto Sans"
        ])
        if selection.equivalentCases?.contains(Self.emojis) == true {
            try await checkSupplementaryColorFont(text, renderer: renderer)
        }
        if selection.fontProfile == "suite-default", selection.equivalentCases?.contains(Self.verticalLength) == true {
            try await checkFontRelativeTextLengths(text, renderer: renderer)
        }
        for name in selection.cases {
            try Task.checkCancellation()
            let checkEquivalence = selection.equivalentCases?.contains(name) == true
            let alphaProbes = selection.filterAlphaProbes?[name] ?? []
            let rows = try await check(name, root: root, referenceImagePath: selection.referenceImages?[name],
                                       controlPath: selection.controlImages?[name],
                                       resources: resources, renderer: renderer, text: text,
                                       checkEquivalence: checkEquivalence,
                                       explicitBoldItalic: explicitBoldItalic,
                                       appleCJKFonts: appleCJKFonts,
                                       filterAlphaProbes: alphaProbes)
            for row in rows {
                let json = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
                FileHandle.standardOutput.write(Data(("RESVG_RESULT " + json + "\n").utf8))
                if name == Self.hugeGaussianBlur {
                    // Keep the pinned PNG comparison independent of this
                    // numerical check against the declared standard deviation.
                    let samples = try XCTUnwrap(row.alphaSamples, json)
                    for sample in samples {
                        XCTAssertEqual(sample.rendered, sample.gaussian, "\(row.backend) alpha at (\(sample.x), \(sample.y))")
                    }
                }
                if !selection.survey {
                    let expected = selection.expectedStatuses?[name]?[row.backend] ?? "match"
                    XCTAssertEqual(row.status, expected, json)
                    if selection.whiteMatteCases?.contains(name) == true {
                        XCTAssertLessThan(try XCTUnwrap(row.meanOnWhite, json), 3, json)
                        XCTAssertLessThan(try XCTUnwrap(row.outliersOnWhite, json), 0.055, json)
                    }
                    if !alphaProbes.isEmpty {
                        let samples = try XCTUnwrap(row.filterAlphaSamples, json)
                        XCTAssertEqual(samples.count, alphaProbes.count, json)
                        for (probe, alpha) in zip(alphaProbes, samples) {
                            XCTAssertTrue(probe.accepts(alpha), "\(row.backend) alpha at (\(probe.x), \(probe.y)): \(alpha)")
                        }
                    }
                    if checkEquivalence { XCTAssertEqual(row.equivalentPixels, true, json) }
                }
            }
            await renderer.trim()
        }
    }
}

// W3C SVG 1.1 uses the same renderers, PNG decoder and raw RGBA comparison
// as resvg. No resvg-specific equivalence checks or expected failures apply.
extension ResvgSuiteTests {
    private final class FontTrace: @unchecked Sendable {
        struct Cluster: Encodable {
            let fragment, start, end: Int
            let scalars: [UInt32]
            let requested, names: [String]
            let outline: Bool
            let glyphs: [UInt32]
        }
        private let lock = NSLock()
        private var clusters = [Cluster]()
        private var fragment = 0

        func append(_ families: [String], _ blob: TextBlob, _ outline: String?) throws {
            lock.lock()
            defer { lock.unlock() }
            defer { fragment += 1 }
            let mapping = try XCTUnwrap(blob.mapping)
            let scalars = mapping.coverage.source.text.unicodeScalars
            let hb = blob.fonts as? HBFonts
            for cluster in mapping.clusters {
                let run = blob.runs[cluster.runIndex]
                let bounds = cluster.source.bounds
                let lower = scalars.index(scalars.startIndex, offsetBy: bounds.lowerBound)
                let upper = scalars.index(lower, offsetBy: bounds.count)
                let names = try hb?.names(for: run.font) ?? [outline ?? ""]
                clusters.append(Cluster(fragment: fragment, start: bounds.lowerBound, end: bounds.upperBound,
                    scalars: scalars[lower..<upper].map(\.value), requested: families, names: names,
                    outline: hb == nil, glyphs: run.glyphs[cluster.glyphRange].map { $0.id.value }))
            }
        }

        func write(to url: URL) throws {
            lock.lock()
            defer { lock.unlock() }
            try JSONEncoder().encode(clusters).write(to: url, options: .atomic)
        }
    }

    private struct W3CSelection: Decodable {
        let root: URL
        let cases, resources: [String]
        let fonts: [URL]
        let localFaces: [String]?
        let browserReferences: [String: URL]?
        let reviewCases: Set<String>?
    }

    private func w3cResult(_ result: Result, diagnostics: [String: Double] = [:]) throws {
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
        for (key, value) in diagnostics { record[key] = value }
        var line = Data("W3C_RESULT ".utf8)
        line.append(try JSONSerialization.data(withJSONObject: record))
        line.append(10)
        FileHandle.standardOutput.write(line)
    }

    // These assertions read authored scene data before recording or rasterization.
    private func checkW3CLineScene(_ scene: SVGScene) {
        let strokes = scene.commands.compactMap { command -> [PathElement2D]? in
            guard case let .path(path, paint, _) = command, paint.style?.width == 3 else { return nil }
            return path
        }
        XCTAssertEqual(strokes.count, 32)
        for i in stride(from: 1, to: strokes.count, by: 2) {
            XCTAssertEqual(strokes[i - 1], strokes[i], "repeated path command pair \(i / 2)")
        }
        for (x, y, vertical) in [(20, 20, false), (20, 40, false), (120, 20, true),
                                  (140, 20, true), (220, 20, false), (220, 40, false)] {
            func point(_ t: Int) -> Point2D {
                Point2D(x: Double(x + (vertical ? 0 : t)), y: Double(y + (vertical ? t : 0)))
            }
            let path: [PathElement2D] = [.move(point(0)), .line(point(20)), .line(point(40))]
            XCTAssertEqual(strokes.filter { $0 == path }.count, 2, "SVG line scene \(x),\(y)")
        }
    }

    // The selector test specifies the same six colors in each of three rows.
    private var selectorColors: [[UInt8]] {
        [[0, 0, 255, 255], [0, 128, 0, 255], [255, 165, 0, 255],
         [255, 215, 0, 255], [128, 0, 128, 255], [192, 192, 192, 255]]
    }

    private func checkW3CSelectorScene(_ scene: SVGScene) {
        var stack: [String] = []
        var fills: [String: SIMD4<Double>] = [:]
        for command in scene.commands {
            switch command {
            case .push(let instance, _): stack.append(instance.node)
            case .pop: stack.removeLast()
            case .path(_, let paint, _):
                if let id = stack.last, case .color(let color) = paint.fill { fills[id] = color.channels }
            default: break
            }
        }
        for row in 1...3 {
            for (col, letter) in "ABCDEF".enumerated() {
                let id = "\(letter)\(row)"
                XCTAssertEqual(fills[id], SIMD4<Double>(selectorColors[col].map { Double($0) / 255 }), "SVG selector \(id)")
            }
        }
    }

    private func checkW3CSelectorPixels(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected selector size") }
        for row in 0..<3 {
            for (col, color) in selectorColors.enumerated() {
                let i = 4 * ((103 + 70 * row) * 480 + 63 + 70 * col)
                XCTAssertEqual(Array(pixels[i..<(i + 4)]), color, "Metal selector \(col),\(row)")
            }
        }
    }

    // Additional checks only. The unmodified full PNG comparison still includes
    // the overlay and labels, and uses the same acceptance thresholds.
    private func checkW3CClipUnion(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected clip canvas") }
        func pixel(_ x: Int, _ y: Int) -> SIMD4<UInt8> {
            let i = 4 * (480*y + x)
            return SIMD4(pixels[i], pixels[i+1], pixels[i+2], pixels[i+3])
        }
        var red = 0, outside = 0, incorrect = 0
        for y in 0..<360 {
            for x in 0..<480 {
                let p = pixel(x, y)
                // Black, gray and blue all have equal red and green channels.
                if p.x != p.y { red += 1 }
                let left = x < 240
                let u = Double(x - (left ? 20 : 250)) + 0.5, v = Double(y - 70) + 0.5
                guard u > 2, u < 208, v > 2, v < 208 else {
                    if p.z != p.x { outside += 1 }
                    continue
                }
                let a = hypot(u - 100, v - 100), b = hypot(u - 150, v - 150)
                // Interior colors are exact away from outlines. Check the
                // antialiased boundaries separately, including all red residues.
                if abs(a - 50) <= 2 || abs(b - 50) <= 2 ||
                    [10.0, 50, 90, 110].contains(where: { abs(u - $0) <= 2 || abs(v - $0) <= 2 }) { continue }
                let ring = u > 10 && u < 110 && v > 10 && v < 110 &&
                    !(u > 50 && u < 90 && v > 50 && v < 90)
                let blue = left ? ring || (a < 50 && b < 50) : (ring || b < 50) && a < 50
                let gray = (x/10 + y/10).isMultiple(of: 2)
                let expected: SIMD4<UInt8> = blue ? SIMD4(0, 0, 255, 255) :
                    (gray ? SIMD4(128, 128, 128, 255) : .zero)
                if p != expected { incorrect += 1 }
            }
        }
        XCTAssertEqual(red, 0)
        XCTAssertEqual(outside, 0)
        XCTAssertEqual(incorrect, 0)
        // The outer rectangle, hole and both arcs have a black outline.
        for (x, y) in [(70,80), (70,120), (120,219), (169,170),
                       (349,120), (399,170), (350,219), (300,170)] {
            let p = pixel(x, y)
            XCTAssertGreaterThan(p.w, p.z, "missing black outline at \(x),\(y)")
        }
    }

    private func checkW3CStrokeWidths(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C stroke size") }
        // Black covers the same half-pixel as red. The uncovered half stays
        // transparent. W3C also requires no red anywhere on the page.
        XCTAssertFalse(stride(from: 0, to: pixels.count, by: 4).contains { pixels[$0] != 0 })
        // A blank page would also have no red. Sample the other ten pairs
        // directly on their analytic centerlines, independent of path expansion.
        func ink(_ x: Double, _ y: Double) {
            let i = 4 * (Int(y) * 480 + Int(x))
            XCTAssertEqual(pixels[i + 3], 255, "missing stroke at \(x),\(y)")
        }
        for i in 1..<32 {
            let t = Double(i) / 32, u = 1 - t
            for x in [50.0, 200.0] {
                for y in [150.0, 200.0] {
                    ink(x + 150*t*t*(3 - 2*t), y - 300*t*u)
                }
                for y in [250.0, 275.0] {
                    let reflected = x == 200 ? 3*u*u*t : 0
                    ink(x + 75*reflected + 225*u*t*t + 150*t*t*t, y + 50*reflected - 150*u*t*t)
                }
                for y in [300.0, 325.0] {
                    ink(x + 150*t, y + (x == 50 ? -50 : 50)*t*u)
                }
            }
        }
        for y in 25..<125 {
            ink(425, Double(y))
            ink(450, Double(y))
        }
        // The endpoints are farther apart than the specified diameter.
        let radius = hypot(12.5, 25.0)
        for i in 0..<64 {
            let angle = Double(i) * Double.pi / 32
            for y in [175.0, 275.0] {
                ink(412.5 + radius*cos(angle), y + radius*sin(angle))
            }
        }
        var peak = [0, 0, 0, 0]
        for (x, y, vertical) in [(20, 20, false), (20, 40, false), (120, 20, true),
                                  (140, 20, true), (220, 20, false), (220, 40, false)] {
            for t in 0..<40 {
                for d in -3...2 {
                    let px = x + (vertical ? d : t), py = y + (vertical ? t : d)
                    let expected: [Int]
                    switch d {
                    case -2, 1: expected = [0, 0, 0, 128]
                    case -1, 0: expected = [0, 0, 0, 255]
                    default: expected = [0, 0, 0, 0]
                    }
                    for c in 0..<4 {
                        peak[c] = max(peak[c], abs(Int(pixels[(py * 480 + px) * 4 + c]) - expected[c]))
                    }
                }
            }
        }
        print("W3C stroke coverage RGBA peak=\(peak)")
        XCTAssertLessThanOrEqual(peak.max()!, 1)
    }

    private func checkW3CDashCoverage(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C dash size") }
        // Scale 1.8 gives an exact grid of tenths. Count covered intervals
        // without reusing the stroke expander or its phase normalization.
        var peak = [0, 0, 0, 0]
        for x in 36..<360 {
            var odd = 0, even = 0
            for t in 0..<10 {
                let pos = 10 * (x - 36) + t
                let u = pos % 432
                if u < 90 || (126..<216).contains(u) || (306..<342).contains(u) { odd += 1 }
                if pos % 72 < 36 { even += 1 }
            }
            let a = Double(odd) / 10, b = Double(even) / 10
            for y in 27..<171 {
                let blue: Double, alpha: Double
                switch y {
                case 27..<45, 63..<81: (blue, alpha) = (0, 1)
                case 99..<117: (blue, alpha) = (a, a + a * (1 - a))
                case 90..<126: (blue, alpha) = (0, a)
                case 135..<153: (blue, alpha) = (0, b)
                case 153..<171: (blue, alpha) = (1 - b, 1 - b)
                default: (blue, alpha) = (0, 0)
                }
                for (c, expected) in [0, 0, blue, alpha].enumerated() {
                    let value = pixels[4 * (480 * y + x) + c]
                    peak[c] = max(peak[c], abs(Int(value) - Int((255 * expected).rounded())))
                }
            }
        }
        print("W3C dash coverage RGBA peak=\(peak)")
        XCTAssertLessThanOrEqual(peak.max()!, 1)
    }

    private func checkW3CDistantLights(_ pixels: [UInt8], renderer: MVGRenderer) async throws {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C lighting size") }
        // Work in a frame whose positive x axis faces the light. Integrate
        // the radius-40 disk across each pixel, away from the overlaid arrows.
        func height(_ x: Double, _ y: Double) -> Double {
            var sum = 0.0
            for sample in 0..<256 {
                let t = y - 0.5 + (Double(sample) + 0.5) / 256
                sum += min(1, max(0, sqrt(1600 - t * t) - abs(x) + 0.5))
            }
            return 5 * sum / 256
        }
        let axes = [(1, 0), (0, 1), (-1, 0), (0, -1)]
        var peak = [0, 0, 0, 0]
        for x in [-49.5, -43.5, -40.5, -39.5, -34.5, 34.5, 39.5, 40.5, 43.5, 49.5] {
            for y in [-6.5, -5.5, -4.5, -3.5, 3.5, 4.5, 5.5, 6.5] {
                var nx = 0.0, ny = 0.0
                for d in [-1.0, 0.0, 1.0] {
                    let weight = d == 0 ? 0.5 : 0.25
                    nx += weight * (height(x - 1, y + d) - height(x + 1, y + d))
                    ny += weight * (height(x + d, y - 1) - height(x + d, y + 1))
                }
                // Halfway direction (1/2, 0, sqrt(3)/2), filter extent ±48.
                let cosine = max(0, (nx + sqrt(3.0)) / (2 * sqrt(1 + nx * nx + ny * ny)))
                let intensity = abs(x) < 48 ? min(1, 100 * pow(cosine, 10)) : 0
                let expected = Int((255 * intensity).rounded())
                for (index, axis) in axes.enumerated() {
                    let u = Double(axis.0), v = Double(axis.1)
                    let px = Int(80 + 120 * Double(index) + u * x - v * y)
                    let py = Int(200 + v * x + u * y)
                    for c in 0..<4 {
                        let value = pixels[4 * (480 * py + px) + c]
                        peak[c] = max(peak[c], abs(Int(value) - expected))
                    }
                }
            }
        }
        // The axial probes above miss the steep slopes along the diagonal.
        // Integrate a circular segment exactly over a unit pixel in quadrant I.
        func disk(_ x: Double, _ y: Double) -> Double {
            let left = abs(x) - 0.5, bottom = abs(y) - 0.5
            guard left < 40, bottom < 40 else { return 0 }
            func edge(_ t: Double) -> Double { sqrt(max(0, 1600 - t * t)) }
            func integral(_ t: Double) -> Double { 0.5 * (t * edge(t) + 1600 * asin(t / 40)) }
            let a = min(left + 1, max(left, edge(bottom + 1)))
            let b = min(left + 1, max(left, edge(bottom)))
            return 5 * (a - left + integral(b) - integral(a) - bottom * (b - a))
        }
        func intensity(_ x: Double, _ y: Double) -> Double {
            var nx = 0.0, ny = 0.0
            for d in [-1.0, 0.0, 1.0] {
                let weight = d == 0 ? 0.5 : 0.25
                nx += weight * (disk(x - 1, y + d) - disk(x + 1, y + d))
                ny += weight * (disk(x + d, y - 1) - disk(x + d, y + 1))
            }
            let cosine = max(0, (nx + sqrt(3.0)) / (2 * sqrt(1 + nx * nx + ny * ny)))
            return min(1, 100 * pow(cosine, 10))
        }
        var diagonalPeak = [0, 0, 0, 0], samples = 0
        for i in -38..<38 {
            for j in -38..<38 {
                let x = Double(i) + 0.5, y = Double(j) + 0.5
                guard (1369..<1764).contains(x * x + y * y) else { continue }
                // The 3px black arrow shaft starts outside the disk and
                // crosses its back edge. The arrowhead lies inside r=37.
                let light = intensity(x, y)
                let shaft = x < 0 ? min(1, max(0, 2 - abs(y))) : 0
                let expected = Int((255 * (1 - shaft) * light).rounded())
                let alpha = Int((255 * (shaft + (1 - shaft) * light)).rounded())
                for (index, axis) in axes.enumerated() {
                    let px = 80 + 120 * index + Int(floor(Double(axis.0) * x - Double(axis.1) * y))
                    let py = 200 + Int(floor(Double(axis.1) * x + Double(axis.0) * y))
                    let k = 4 * (480 * py + px)
                    for c in 0..<4 {
                        diagonalPeak[c] = max(diagonalPeak[c], abs(Int(pixels[k + c]) - (c == 3 ? alpha : expected)))
                    }
                    samples += 1
                }
            }
        }
        print("W3C diagonal lighting RGBA peak=\(diagonalPeak) samples=\(samples)")
        XCTAssertEqual(samples, 3424)
        XCTAssertLessThanOrEqual(diagonalPeak.max()!, 1)
        print("W3C distant lighting RGBA peak=\(peak)")
        XCTAssertEqual(peak, [0, 0, 0, 0])

        // Without arrows, compare the complete annulus against the disk
        // integral. A white specular map has premultiplied R=G=B=A, so
        // ordinary source-over must erase all contrast on white.
        var mattePeak = [0, 0, 0, 0]
        for (background, color) in [("none", "white"), ("black", "white"),
                                    ("white", "white"), ("white", "red")] {
            var xml = """
            <svg width="520" height="120">
              <rect width="520" height="120" fill="\(background)"/>
            """
            for k in axes.indices {
                xml += """
                <filter id="f\(k)">
                  <feSpecularLighting surfaceScale="5" specularConstant="100"
                      specularExponent="10" lighting-color="\(color)">
                    <feDistantLight azimuth="\(90 * k)" elevation="30"/>
                  </feSpecularLighting>
                </filter>
                <circle transform="scale(4)" cx="\(20 + 30 * k)" cy="15" r="10" filter="url(#f\(k))"/>
                """
            }
            let scene = try SVGDocument(data: Data((xml + "</svg>").utf8), source: "matte.svg", limits: SVGLimits()).scene()
            var stage = ""
            let result = try await metalPixels(scene, width: 520, height: 120, renderer: renderer, stage: &stage)
            for i in -42..<42 {
                for j in -42..<42 {
                    let x = Double(i) + 0.5, y = Double(j) + 0.5
                    guard (1369..<1764).contains(x * x + y * y) else { continue }
                    let value = Int((255 * intensity(x, y)).rounded())
                    let red = background == "white" ? 255 : value
                    let green = color == "red" ? 255 - value : red
                    let expected = [red, green, green, background == "none" ? value : 255]
                    for (k, axis) in axes.enumerated() {
                        let px = 80 + 120 * k + Int(floor(Double(axis.0) * x - Double(axis.1) * y))
                        let py = 60 + Int(floor(Double(axis.1) * x + Double(axis.0) * y))
                        let offset = 4 * (520 * py + px)
                        for c in 0..<4 {
                            let error = abs(Int(result[offset + c]) - expected[c])
                            mattePeak[c] = max(mattePeak[c], error)
                        }
                        if background == "white" && color == "white" {
                            XCTAssertTrue(result[offset..<(offset + 4)].allSatisfy { $0 == 255 })
                        }
                    }
                }
            }
        }
        print("W3C lighting matte RGBA peak=\(mattePeak)")
        XCTAssertLessThanOrEqual(mattePeak.max()!, 1)
    }

    private func checkW3CTurbulenceOctaves(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C turbulence size") }
        let reference = TurbulenceReference(seed: 1)
        let settings = [(0.05, 2), (0.1, 2), (0.05, 8), (0.1, 4), (0.4, 4), (0.1, 1)]
        var differences = [0, 0, 0, 0]
        for (block, setting) in settings.enumerated() {
            let (frequency, octaves) = setting
            let left = 25 + 150 * (block % 3), top = block < 3 ? 25 : 180
            var peak = [0, 0, 0, 0]
            for y in top..<(top + 75) {
                for x in left..<(left + 100) {
                    let rgba = reference.rgba(x: (Double(x) + 0.5) * frequency, y: (Double(y) + 0.5) * frequency,
                                              linear: true, octaves: octaves, fractal: block >= 3)
                    for c in 0..<4 {
                        let value = pixels[4 * (480 * y + x) + c]
                        let error = abs(Int(value) - Int((255 * rgba[c]).rounded()))
                        if error != 0 { differences[c] += 1 }
                        peak[c] = max(peak[c], error)
                    }
                }
            }
            print("W3C turbulence block=\(block) octaves=\(octaves) RGBA peak=\(peak)")
            XCTAssertLessThanOrEqual(peak.max()!, 1, "turbulence block \(block)")
        }
        print("W3C turbulence RGBA differing samples \(differences)")
        XCTAssertEqual(differences[3], 0)
        XCTAssertLessThanOrEqual(differences.reduce(0, +), 1)
    }

    private func checkW3CTurbulenceSeeds(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C turbulence size") }
        // Fractional seeds truncate toward zero. The three rows/groups
        // normalize to 1, 2 and 3 respectively, including the negative seeds.
        for (seed, left, top, count) in [(1, 65, 80, 7), (2, 65, 200, 2), (3, 315, 200, 2)] {
            let reference = TurbulenceReference(seed: seed)
            var peak = [0, 0, 0, 0]
            for y in 0..<50 {
                for x in 0..<50 {
                    let rgba = reference.rgba(x: (Double(x) + 0.5) / 100, y: (Double(y) + 0.5) / 100, linear: true)
                    let first = 4 * ((top + y) * 480 + left + x)
                    for block in 0..<count {
                        for c in 0..<4 {
                            let value = pixels[first + block * 200 + c]
                            if value != pixels[first + c] {
                                return XCTFail("seed \(seed) block \(block) differs at \(x),\(y) channel \(c)")
                            }
                            peak[c] = max(peak[c], abs(Int(value) - Int((255 * rgba[c]).rounded())))
                        }
                    }
                }
            }
            print("W3C turbulence seed=\(seed) blocks=\(count) RGBA peak=\(peak)")
            XCTAssertLessThanOrEqual(peak.max()!, 1, "seed \(seed)")
        }
    }

    private func checkMorphologySpiral(_ pixels: [UInt8]) {
        // The leftmost column in both dilation windows is x=47 in the
        // source group. Only their bottom row (y=9) touches the blue stroke.
        // Invert x on the outer parallel of the yellow cubic, integrating
        // the uncovered fraction rather than flattening the stroke.
        typealias Point = SIMD2<Double>
        let a = Point(39.942, 36.68), b = Point(39.942, 18.402)
        let c = Point(54.526, 3.585), d = Point(72.518, 3.585)
        let radius = 7.1711 / 2
        func outer(_ t: Double) -> Point {
            let u = 1 - t
            let left = a * (u * u * u) + b * (3 * u * u * t)
            let right = c * (3 * u * t * t) + d * (t * t * t)
            let v = (b - a) * (u * u) + (c - b) * (2 * u * t) + (d - c) * (t * t)
            return left + right + Point(v.y, -v.x) * (radius / hypot(v.x, v.y))
        }
        func uncovered(_ x: Int) -> Double {
            var sum = 0.0
            for i in 0..<512 {
                let px = Double(x) + (Double(i) + 0.5) / 512
                var lo = 0.0, hi = 1.0
                for _ in 0..<36 {
                    let t = (lo + hi) / 2
                    if outer(t).x < px { lo = t } else { hi = t }
                }
                sum += min(1, max(0, outer(hi).y - 9))
            }
            return sum / 512
        }
        let blueCoverage = 10 - (13.539 - radius)
        let inputs = (47...53).map { x -> Double in
            let gap = uncovered(x)
            let alpha = (1 - gap) + gap * blueCoverage
            let blue = gap * blueCoverage / alpha
            let linear = blue <= 0.04045 ? blue / 12.92 : pow((blue + 0.055) / 1.055, 2.4)
            return linear * alpha
        }
        // A fully covered yellow sample supplies R, G and A. Only blue
        // comes from the partially covered intersection.
        for (x, y, r) in [(83, 167, 1), (340, 165, 3)] {
            let blue = inputs.prefix(2 * r + 1).max()!
            let encoded = blue <= 0.0031308 ? 12.92 * blue : 1.055 * pow(blue, 1 / 2.4) - 0.055
            let expected = UInt8((255 * encoded).rounded())
            XCTAssertEqual(expected, 38)
            let k = (y * 480 + x) * 4
            XCTAssertEqual(Array(pixels[k..<k+4]), [255, 255, expected, 255], "spiral \(x),\(y)")
        }
    }

    private func checkMorphologyStar(_ pixels: [UInt8]) {
        // Absolute vertices from morphologySource, before the use translation.
        // Construct both miter outlines by intersecting adjacent offset lines.
        typealias Point = SIMD2<Double>
        let star: [Point] = [
            .init(98.31, 28.445), .init(111.598, 55.799), .init(141.312, 60.184),
            .init(119.811, 81.476), .init(124.887, 111.54), .init(98.31, 97.347),
            .init(71.733, 111.541), .init(76.809, 81.477), .init(55.307, 60.184),
            .init(85.021, 55.799)
        ]
        func normal(_ edge: Point) -> Point {
            Point(-edge.y, edge.x) / hypot(edge.x, edge.y)
        }
        func outline(_ distance: Double) -> [Point] {
            star.indices.map { i in
                let a = normal(star[i] - star[(i + 9) % 10])
                let b = normal(star[(i + 1) % 10] - star[i])
                let factor = distance / (1 + a.x * b.x + a.y * b.y)
                return star[i] + Point(35, 19) + (a + b) * factor
            }
        }
        func area(_ vertices: [Point], _ x: Int, _ y: Int) -> Double {
            var polygon = vertices.map { $0 - Point(Double(x), Double(y)) }
            for axis in 0...1 {
                for limit in [0.0, 1.0] {
                    guard var a = polygon.last else { return 0 }
                    var clipped = [Point]()
                    for b in polygon {
                        let keepA = limit == 0 ? a[axis] >= 0 : a[axis] <= 1
                        let keepB = limit == 0 ? b[axis] >= 0 : b[axis] <= 1
                        if keepA != keepB {
                            let t = (limit - a[axis]) / (b[axis] - a[axis])
                            clipped.append(a + (b - a) * t)
                        }
                        if keepB { clipped.append(b) }
                        a = b
                    }
                    polygon = clipped
                }
            }
            guard var a = polygon.last else { return 0 }
            var sum = 0.0
            for b in polygon {
                sum += a.x * b.y - b.x * a.y
                a = b
            }
            return abs(sum) / 2
        }
        let outer = outline(-7.1711 / 2), inner = outline(7.1711 / 2)
        var coverage = [Double](repeating: 0, count: 180 * 138)
        for y in 70...137 {
            for x in 135...178 {
                coverage[y * 180 + x] = area(outer, x, y) - area(inner, x, y)
            }
        }
        // Two windows clear of the spiral, green ellipse and clipped tip.
        for (dx, dy, radius) in [(0, 0, -1), (255, 0, -2), (0, 140, 1), (255, 140, 3)] {
            var peak = [0, 0, 0, 0]
            let r = abs(radius)
            for (xs, ys) in [(168...172, 73...99), (138...175, 108...134)] {
                for y in ys {
                    for x in xs {
                        var alpha = radius < 0 ? 1.0 : 0.0
                        for j in (y - r)...(y + r) {
                            for i in (x - r)...(x + r) {
                                let value = coverage[j * 180 + i]
                                alpha = radius < 0 ? min(alpha, value) : max(alpha, value)
                            }
                        }
                        let k = 4 * ((y + dy) * 480 + x + dx)
                        for (c, color) in [255.0, 128, 0, 255].enumerated() {
                            peak[c] = max(peak[c], abs(Int(pixels[k + c]) - Int((alpha * color).rounded())))
                        }
                    }
                }
            }
            XCTAssertEqual(peak, [0, 0, 0, 0], "star morphology radius=\(radius)")
        }
    }

    private func checkW3CMorphology(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C morphology size") }
        checkMorphologyStar(pixels)
        checkMorphologySpiral(pixels)
        // Across this horizontal strip only the top stroke of the white
        // rectangle contributes. Its premultiplied channels are monotone
        // from transparent to blue to white, so each extremum is an endpoint.
        let center = 25.0 - 6 + 13.539
        let halfWidth = 7.1711 / 2
        for (left, top, offset) in [(0, 0, -1), (255, 0, -2), (0, 140, 1), (255, 140, 3)] {
            var peak = [0, 0, 0, 0]
            for y in 24..<42 {
                let end = Double(y + offset + 1)
                let alpha = min(1, max(0, end - (center - halfWidth)))
                let white = min(1, max(0, end - (center + halfWidth)))
                let red = 102 * (alpha - white) + 255 * white
                for x in 52..<64 {
                    let i = 4 * ((y + top) * 480 + x + left)
                    for (c, value) in [red, red, 255 * alpha, 255 * alpha].enumerated() {
                        peak[c] = max(peak[c], abs(Int(pixels[i+c]) - Int(value.rounded())))
                    }
                }
            }
            print("W3C morphology offset=\(offset) RGBA peak=\(peak)")
            XCTAssertLessThanOrEqual(peak.max()!, 1, "morphology \(offset)")
        }
    }

    // Keep the official sample unchanged. Compare CSS kerning on both
    // the yellow label and the clip against the SVG 1.1 numeric override.
    private func checkClipKerning(_ data: Data, original: [UInt8], reference: CGContext,
                                  resources: [String: SVGResource], text: SVGHarfBuzzProvider,
                                  renderer: MVGRenderer) async throws {
        let source = String(decoding: data, as: UTF8.self)
        let face = #"font-family="Impact""#
        XCTAssertEqual(source.components(separatedBy: face).count, 3)
        func render(_ attribute: String) async throws -> [UInt8] {
            let xml = source.replacingOccurrences(of: face, with: face + " " + attribute)
            let scene = try SVGDocument(data: Data(xml.utf8), source: "svg/masking-path-04-b.svg",
                                        limits: SVGLimits(), defaultSVG11: true)
                .scene(viewport: .init(width: 480, height: 360), resources: resources, text: text, preferredLanguages: ["en"])
            var stage = ""
            return try await metalPixels(scene, width: 480, height: 360, renderer: renderer, stage: &stage)
        }
        let control = try await render(#"kerning="0""#)
        let disabled = try await render(#"style="font-kerning:none""#)
        let png = reference.data!.assumingMemoryBound(to: UInt8.self)
        for rows in [20..<160, 170..<300] {
            var normalError = 0, disabledError = 0, changed = 0, peak = 0
            for i in (rows.lowerBound * 480 * 4)..<(rows.upperBound * 480 * 4) {
                normalError += abs(Int(original[i]) - Int(png[i]))
                disabledError += abs(Int(disabled[i]) - Int(png[i]))
                if original[i] != control[i] { changed += 1 }
                peak = max(peak, abs(Int(control[i]) - Int(disabled[i])))
            }
            print("W3C Impact rows=\(rows) original=\(normalError) disabled=\(disabledError) changed=\(changed) peak=\(peak)")
            XCTAssertEqual(peak, 0, "Impact rows \(rows)")
        }
    }

    private func checkW3CClipImage(_ pixels: [UInt8], resources: [String: SVGResource]) throws {
        let data = try XCTUnwrap(resources["images/bluesquidj.png"]?.bytes)
        let source = try XCTUnwrap(ImageDecoder.decode(data, maxSize: 410)?.pixels)
        let bytes = Array(source.bytes)
        guard bytes.count == 410 * 160 * 4, pixels.count == 480 * 360 * 4 else {
            return XCTFail("Unexpected clip image dimensions")
        }
        // The lower clip is the same glyph coverage translated by (-10,140).
        // Use its alpha to reconstruct the yellow overlay on the resampled
        // upper image and the premultiplied 1:1 image inside the clip.
        var topPeak = 0, bottomPeak = 0
        for y in 10..<140 {
            let (row, r) = (16 * y + 1).quotientAndRemainder(dividingBy: 14)
            for x in 0..<410 {
                let top = ((20 + y) * 480 + 30 + x) * 4
                let bottom = ((160 + y) * 480 + 20 + x) * 4
                let a = Int(pixels[bottom + 3])
                for c in 0..<4 {
                    let index = (row * 410 + x) * 4 + c
                    let sample = (14 - r) * Int(bytes[index]) + r * Int(bytes[index + 410 * 4])
                    let yellow = c == 2 ? 0 : 255
                    let overlay = (sample * (255 - a) + 14 * yellow * a + 1785) / 3570
                    let clipped = (Int(bytes[((y - 10) * 410 + x) * 4 + c]) * a + 127) / 255
                    topPeak = max(topPeak, abs(Int(pixels[top + c]) - overlay))
                    bottomPeak = max(bottomPeak, abs(Int(pixels[bottom + c]) - clipped))
                }
            }
        }
        print("W3C translated clip overlay=\(topPeak) clip=\(bottomPeak)")
        XCTAssertLessThanOrEqual(topPeak, 1)
        XCTAssertLessThanOrEqual(bottomPeak, 1)
        // Exclude the yellow lettering. At 160:140 the source coordinate
        // relative to texel centers is (y + 1/2) * 8/7 - 1/2.
        for y in 0..<140 where y < 28 || y >= 122 {
            let (row, r) = (16 * y + 1).quotientAndRemainder(dividingBy: 14)
            for k in 0..<(410 * 4) {
                let index = row * 410 * 4 + k
                let sum = (14 - r) * Int(bytes[index]) + r * Int(bytes[index + 410 * 4])
                let actual = pixels[((20 + y) * 480 + 30) * 4 + k]
                if Int(actual) != (sum + 7) / 14 {
                    return XCTFail("Clip image sample at \(k / 4),\(y) channel \(k % 4): \(actual) vs \((sum + 7) / 14)")
                }
            }
        }
    }

    private func checkW3CDisplacement(_ pixels: [UInt8], resources: [String: SVGResource]) throws {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected W3C displacement size") }
        func checker(_ x: Int, _ y: Int) -> SIMD4<Double> {
            guard (0..<128).contains(x), (0..<128).contains(y) else { return .zero }
            // The 256px source has aligned 16px squares. Every 2x2 footprint
            // is constant, so the reduced checker is exactly 8px per square.
            let value = (x / 8 + y / 8).isMultiple(of: 2) ? 255.0 : 0
            return SIMD4(value, value, value, 255)
        }
        let angle = 20 * Double.pi / 180
        // Clip the independently rotated 64px square to the pixel and use
        // its signed polygon area, without passing through either renderer.
        let square = [SIMD2<Double>(-32, -32), SIMD2(32, -32), SIMD2(32, 32), SIMD2(-32, 32)].map { p in
            SIMD2(p.x * cos(angle) - p.y * sin(angle), p.y * cos(angle) + p.x * sin(angle))
        }
        func blueCoverage(_ x: Int, _ y: Int) -> Double {
            let origin = SIMD2(Double(x - 64), Double(y - 64))
            var polygon = square.map { $0 - origin }
            for axis in 0...1 {
                for edge in [0.0, 1.0] {
                    guard var previous = polygon.last else { return 0 }
                    var clipped = [SIMD2<Double>]()
                    for point in polygon {
                        let a = previous[axis] - edge, b = point[axis] - edge
                        if a * b < 0 { clipped.append(previous + (point - previous) * (a / (a - b))) }
                        if edge == 0 ? b >= 0 : b <= 0 { clipped.append(point) }
                        previous = point
                    }
                    polygon = clipped
                }
            }
            guard var previous = polygon.last else { return 0 }
            var twiceArea = 0.0
            for point in polygon {
                twiceArea += previous.x * point.y - previous.y * point.x
                previous = point
            }
            return abs(twiceArea) / 2
        }
        for (name, top) in [("rotate20", 15), ("sphere", 200)] {
            let data = try XCTUnwrap(resources["images/\(name).png"]?.bytes)
            let id = try ImageID(scope: .zero, key: name, revision: 1)
            let map = try XCTUnwrap(ImageDecoder.linearPNG(data, id: id, maxPixels: 128 * 128))
            guard map.width == 128, map.height == 128 else { return XCTFail("unexpected map size") }
            var peak = 0, checked = 0
            for y in 0..<128 {
                for x in 0..<128 {
                    let i = 4 * (y * 128 + x)
                    // Validate the visible source panels above the captions.
                    // The left and middle panels in row two start at 158, not 200.
                    if y < 97 {
                        let row = (top == 15 ? 15 : 158) + y
                        let left = 4 * (row * 480 + 15 + x)
                        let middle = 4 * (row * 480 + 158 + x)
                        let texel = checker(x, y)
                        for c in 0..<4 {
                            XCTAssertEqual(pixels[left + c], UInt8(texel[c]))
                            let value = Double(map.bytes[i + c]) / 255
                            let encoded = value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055
                            XCTAssertEqual(pixels[middle + c], UInt8((255 * encoded).rounded()))
                        }
                    }
                    if top == 15 {
                        // Derive the inverse rotation on the PNG's integer lattice.
                        // Its two channels truncate the normalized offsets to bytes.
                        let dx = Double(x - 64), dy = Double(y - 64)
                        let du = (cos(angle) - 1) * dx + sin(angle) * dy
                        let dv = (cos(angle) - 1) * dy - sin(angle) * dx
                        XCTAssertEqual(map.bytes[i], UInt8(floor(255 * (0.5 + du / 64))))
                        XCTAssertEqual(map.bytes[i + 1], UInt8(floor(255 * (0.5 + dv / 64))))
                    }
                    let u = Double(x) + 64 * (Double(map.bytes[i]) / 255 - 0.5)
                    let v = Double(y) + 64 * (Double(map.bytes[i+1]) / 255 - 0.5)
                    let a = Int(floor(u)), b = Int(floor(v))
                    let fx = u - floor(u), fy = v - floor(v)
                    let upper = checker(a, b) * (1 - fx) + checker(a+1, b) * fx
                    let lower = checker(a, b+1) * (1 - fx) + checker(a+1, b+1) * fx
                    var expected = upper * (1 - fy) + lower * fy
                    if top == 15 {
                        let opacity = blueCoverage(x, y) * 0.5
                        expected = expected * (1 - opacity) + SIMD4<Double>(0, 0, 255, 255) * opacity
                    } else if (63...64).contains(x), (63...64).contains(y) {
                        // The four central samples must straddle both checker boundaries.
                        XCTAssertEqual(u < 63.5, x == 63)
                        XCTAssertEqual(v < 63.5, y == 63)
                    }
                    let j = 4 * ((top + y) * 480 + 301 + x)
                    for c in 0..<4 {
                        peak = max(peak, abs(Int(pixels[j+c]) - Int(expected[c].rounded())))
                    }
                    checked += 1
                }
            }
            if name == "sphere" {
                // Decode the four central RG pairs independently of the sampler.
                // In pixel-center coordinates the 8px checks meet at 63.5.
                let codes = [(129, 129), (127, 129), (129, 127), (128, 128)]
                for (index, pair) in codes.enumerated() {
                    let x = 63 + index % 2, y = 63 + index / 2
                    let i = 4 * (y * 128 + x)
                    XCTAssertEqual(Int(map.bytes[i]), pair.0)
                    XCTAssertEqual(Int(map.bytes[i + 1]), pair.1)
                    // Each component is the signed distance from the crossing
                    // in units of 1/510 px. Clip the two linear ramps at ±0.5.
                    func ramp(_ p: Int, _ code: Int) -> Int {
                        min(255, max(-255, (2 * p - 127) * 255 + 64 * (2 * code - 255)))
                    }
                    let product = ramp(x, pair.0) * ramp(y, pair.1)
                    let gray = UInt8((255 * 255 + product + 255) / 510)
                    let j = 4 * ((200 + y) * 480 + 301 + x)
                    XCTAssertTrue(pixels[j..<(j + 4)].elementsEqual([gray, gray, gray, 255]))
                }
            }
            print("W3C displacement \(name) checked=\(checked) peak=\(peak)")
            XCTAssertLessThanOrEqual(peak, 1, name)
        }
    }

    private func checkW3CPorterDuff(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected composite image size") }
        // The magenta and cyan triangles map to 60px squares. Integrate
        // the two unit-slope edges independently before compositing.
        for (column, op) in ["over", "in", "out", "atop", "xor"].enumerated() {
            for row in 0...1 {
                let opacity = row == 0 ? 1.0 : 0.5
                var peak = [0, 0, 0, 0], edgePeak = 0
                for y in 0..<60 {
                    for x in 0..<60 {
                        let a = opacity * min(1, max(0, 59.5 - Double(x+y)))
                        let b = opacity * min(1, max(0, Double(x-y) + 0.5))
                        let (front, back) = porterDuffWeights(op, a, b)
                        let alpha = front + back
                        func encode(_ v: Double) -> Int {
                            if v == 0 { return 0 }
                            let c = v / alpha
                            let s = c <= 0.0031308 ? 12.92*c : 1.055*pow(c, 1/2.4) - 0.055
                            return Int((255 * alpha * s).rounded())
                        }
                        let coverage = Int((255 * alpha).rounded())
                        let expected = [encode(front), encode(back), coverage, coverage]
                        let i = 4 * ((102 + row*80 + y)*480 + 26 + column*72 + x)
                        for c in 0..<4 {
                            let error = abs(Int(pixels[i+c]) - expected[c])
                            if x == y || x+y == 59 { edgePeak = max(edgePeak, error) }
                            else { peak[c] = max(peak[c], error) }
                        }
                    }
                }
                XCTAssertLessThanOrEqual(peak.max() ?? 255, 1, "\(op) row=\(row) interior")
                XCTAssertLessThanOrEqual(edgePeak, 1, "\(op) row=\(row) diagonals")
                print("W3C composite \(op) row=\(row) peak=\(peak) edge=\(edgePeak)")
            }
        }
    }

    private func checkBlendBackground(_ data: Data, pixels: [UInt8]) throws {
        let xml = String(decoding: data, as: UTF8.self)
        let start = try XCTUnwrap(xml.range(of: "data:image/png;base64,")).upperBound
        let end = try XCTUnwrap(xml[start...].firstIndex(of: "\""))
        let png = try XCTUnwrap(Data(base64Encoded: xml[start..<end].filter { !$0.isWhitespace }))
        let source = try XCTUnwrap(ImageDecoder.decode(png, maxSize: 100)?.pixels)
        let bytes = Array(source.bytes)
        guard bytes.count == 400, pixels.count == 480 * 360 * 4 else { return XCTFail("Blend image size") }
        // 100x1 magnified to 300x294. At t=1/3 the weighted smoothstep
        // is t/9 + 8/9 * (3t²-2t³) = 65/243. Mirror it for t=2/3.
        let weights = [0, 65, 178]
        var samples = 0
        for y in 15..<309 {
            if (30..<294).contains(y) {
                let (band, row) = (y - 30).quotientAndRemainder(dividingBy: 39)
                if row < 30 || band == 2 { continue }
            }
            for x in 0..<300 {
                let (i, phase) = max(0, x - 1).quotientAndRemainder(dividingBy: 3)
                let w = weights[phase]
                for c in 0..<4 {
                    let lo = Int(bytes[4 * i + c]), hi = Int(bytes[4 * min(99, i + 1) + c])
                    let expected = (lo * (243 - w) + hi * w + 121) / 243
                    if Int(pixels[4 * (480 * y + 120 + x) + c]) != expected {
                        return XCTFail("Blend background at \(120 + x),\(y) channel \(c)")
                    }
                }
                samples += 1
            }
        }
        XCTAssertEqual(samples, 22500)
    }

    private func checkW3CBlend(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected blend image size") }
        // Opaque blue over half-green, then element opacity 0.5. In the
        // middle group the blue and yellow are already half-transparent.
        let bands: [SIMD4<Double>] = [
            .init(0, 0, 1, 0.5), .init(0, 0, 0.5, 0.5),
            .init(0, 1.0/3, 1.0/3, 0.75), .init(1.0/3, 1, 0, 0.75),
            .init(0, 0.5, 1, 0.5), .init(0, 0, 0.5, 0.5), .init(0, 0.5, 1, 0.5)
        ]
        for (band, color) in bands.enumerated() {
            let expected = (0..<4).map { c -> Int in
                let v = color[c]
                let encoded = v == 0 ? 0 : 1.055 * pow(v, 1 / 2.4) - 0.055
                return Int(((c == 3 ? 1 : encoded) * color.w * 255).rounded())
            }
            var peak = [0, 0, 0, 0]
            // The 300px bitmap occupies [120,420). Both uncovered strips
            // expose the same blend, including its uncomposited alpha.
            for y in (30 + 39*band)..<(60 + 39*band) {
                for x in 90..<450 where x < 120 || x >= 420 {
                    for c in 0..<4 {
                        let i = 4 * (y * 480 + x) + c
                        peak[c] = max(peak[c], abs(Int(pixels[i]) - expected[c]))
                    }
                }
            }
            if band == 2 || band == 3 {
                // Two half-opaque inputs cover exactly 3/4 before rounding.
                XCTAssertEqual(peak[3], 0)
            }
            print("W3C blend band=\(band) peak=\(peak)")
            XCTAssertLessThanOrEqual(peak.max() ?? 255, 1)
        }
        // The background PNG is one row stretched vertically. Use the
        // unobscured row as a control to isolate compositing from decoding.
        // The two grouped multiply stripes share a flood across the gap.
        var overlayPeak = [0, 0, 0, 0]
        for y in 30..<294 {
            let (band, row) = (y - 30).quotientAndRemainder(dividingBy: 39)
            let color = row < 30 ? bands[band] : (band == 2 ? SIMD4(0, 1, 0, 0.5) : .zero)
            for x in 90..<450 {
                let base = 4 * (18 * 480 + x)
                let target = 4 * (y * 480 + x)
                for c in 0..<4 {
                    let v = color[c]
                    let encoded = v == 0 ? 0 : 1.055 * pow(v, 1 / 2.4) - 0.055
                    let front = (c == 3 ? 1 : encoded) * color.w * 255
                    let back = Double(pixels[base + c]) * (1 - color.w)
                    let error = abs(Int(pixels[target + c]) - Int((front + back).rounded()))
                    overlayPeak[c] = max(overlayPeak[c], error)
                }
            }
        }
        print("W3C blend source-over peak=\(overlayPeak)")
        XCTAssertLessThanOrEqual(overlayPeak.max()!, 1)
    }

    private func checkPNGIcons(_ name: String, _ rgba: [UInt8]) {
        // Raw PngSuite samples in the 2×2 footprint ending at (column, row).
        // The matching Adam7 files contain the same samples. Probe the gap
        // between the green stripes so the page also exposes actual alpha.
        let width = name == "struct-image-13-f.svg" ? 480 : name == "struct-image-14-f.svg" ? 481 : 482
        let height = width == 482 ? 360 : 361
        guard rgba.count == width * height * 4 else { return XCTFail(name) }
        let scale = min(Double(width) / 480, Double(height) / 360)
        let tx = (Double(width) - 480 * scale) / 2
        let ty = (Double(height) - 360 * scale) / 2
        func check(_ x: Int, _ y: Int, _ samples: [SIMD4<Double>], row: Int = 14, column: Int = 3) {
            let px = x + column + Int(tx), py = y + row
            let fx = (Double(px) + 0.5 - tx) / scale - Double(x + column) + 0.5
            let fy = (Double(py) + 0.5 - ty) / scale - Double(y + row) + 0.5
            let offset = 4 * (py * width + px)
            for c in 0..<4 {
                let values = samples.map { sample -> Double in
                    let v = sample[c] / 65535
                    let color = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
                    return ((c == 3 ? 1 : color) * sample.w / 257).rounded()
                }
                let top = values[0] * (1 - fx) + values[1] * fx
                let bottom = values[2] * (1 - fx) + values[3] * fx
                let expected = (top * (1 - fy) + bottom * fy).rounded()
                XCTAssertEqual(Int(rgba[offset + c]), Int(expected), "\(name) (\(px),\(py)) channel \(c)")
            }
        }
        func gray(_ v: Double, _ a: Double = 65535) -> SIMD4<Double> { SIMD4(v, v, v, a) }
        // Expand straight bytes exactly. Rounding sRGB before premultiplication
        // changes gray 180 at alpha 74 and blue 6 at alpha 106.
        let gray8 = [gray(189,65), gray(189,74), gray(180,65), gray(180,74)].map { $0 * 257 }
        let color8: [SIMD4<Double>] = [SIMD4<Double>(255,255,6,98), SIMD4(255,255,6,106),
                                         SIMD4(224,255,6,98), SIMD4(224,255,6,106)].map { $0 * 257 }
        for x in width == 482 ? [16, 208] : [256] {
            check(x, 32, gray8, row: 9, column: 9)
        }
        for x in width == 482 ? [112, 304] : [304] {
            check(x, width == 482 ? 32 : 132, color8, row: 9, column: 13)
        }
        let grayAlpha = [gray(53398, 8457), gray(52427, 12685), gray(58253, 8457), gray(57670, 12685)]
        let colorAlpha: [SIMD4<Double>] = [SIMD4(65535,38835,0,8457), SIMD4(65535,39320,0,12685),
                                          SIMD4(65535,36408,0,8457), SIMD4(65535,36699,0,12685)]
        if width == 482 {
            for x in [64, 256] { check(x, 32, grayAlpha) }
            for x in [160, 352] { check(x, 32, colorAlpha) }
        } else {
            check(208, 32, [gray(11264), gray(13568), gray(11776), gray(14080)])
            check(304, 32, grayAlpha)
            // At a half-pixel translation use even sums to avoid rounding ties.
            if width == 480 {
                check(64, 132, [SIMD4(61307,46509,0,65535), SIMD4(59193,46509,0,65535),
                                SIMD4(61307,44395,0,65535), SIMD4(59193,44395,0,65535)], row: 10)
                check(352, 132, [SIMD4(65535,41262,0,8457), SIMD4(65535,41942,0,12685),
                                 SIMD4(65535,38835,0,8457), SIMD4(65535,39320,0,12685)], row: 13)
            } else {
                check(64, 132, [SIMD4(61307,38053,0,65535), SIMD4(59193,38053,0,65535),
                                SIMD4(61307,35939,0,65535), SIMD4(59193,35939,0,65535)])
                check(352, 132, colorAlpha)
            }
        }
    }

    private func checkW3CFocalGradients(_ rgba: [UInt8]) {
        guard rgba.count == 480 * 360 * 4 else { return XCTFail("gradient canvas") }
        let stripes = [(255, 215, 0), (255, 165, 0), (160, 82, 45), (255, 215, 0), (160, 82, 45), (255, 165, 0), (255, 215, 0)]
        let origins = [17.5, 130, 242.5, 355]
        let focus = [0.0, 0.1666, 0.5, 0.8333]
        var checked = 0, additional = 0, peak = 0
        for row in 0..<4 {
            for col in 0..<4 {
                // Normalize the 100 x 60 box and project exterior foci onto the SVG 1.1 rim.
                let fx = focus[col] - 0.1, fy = Double(row) / 4 - 0.1
                let distance = hypot(fx, fy)
                let scale = min(1, 0.75 / distance)
                let dx = fx * scale, dy = fy * scale
                let a = 0.75 * 0.75 - dx * dx - dy * dy
                // Scan the rightmost column (near-tangent and tangent) and every projected focus.
                let scanAll = col == 3 || distance >= 0.75
                for column in 2..<98 {
                    let x = Int(origins[col]) + column
                    let u = Double(x) + 0.5 - origins[col]
                    let local = u.truncatingRemainder(dividingBy: 15)
                    // A pixel can touch at most one stripe. Integrate the fill
                    // interval first, then the half-unit black outline over it.
                    let stripe = stripes[Int((u + 1) / 15)]
                    let center = (u + 1).truncatingRemainder(dividingBy: 15) - 1
                    func coverage(_ outset: Double) -> Double {
                        max(0, min(center + 0.5, 10 + outset) - max(center - 0.5, -outset))
                    }
                    let fill = coverage(0), stroke = coverage(0.25) - coverage(-0.25)
                    let red = (255 + Double(stripe.0 - 255) * fill) * (1 - stroke)
                    let green = (255 + Double(stripe.1 - 255) * fill) * (1 - stroke)
                    let bgBlue = Double(stripe.2) * fill * (1 - stroke)
                    for line in 1..<59 {
                        let y = 45 + 65 * row + line
                        let px = u / 100 - 0.1 - dx
                        let py = (Double(line) + 0.5) / 60 - 0.1 - dy
                        let b = dx * px + dy * py
                        let c = px * px + py * py
                        let t = distance >= 0.75 ? (b < 0 ? -c / (2 * b) : 1)
                            : (b + sqrt(b * b + a * c)) / a
                        // Transparent black -> darkblue -> transparent black over opaque stripes.
                        let alpha = max(0, 1 - abs(2 * t - 1))
                        let r = UInt8((red * (1 - alpha)).rounded())
                        let g = UInt8((green * (1 - alpha)).rounded())
                        let blue = UInt8((bgBlue * (1 - alpha) + 139 * alpha * alpha).rounded())
                        let i = (480 * y + x) * 4
                        if min(local, abs(local - 10), 15 - local) >= 1 &&
                            (scanAll || line == 14 || line == 29 || line == 44) {
                            XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual([r, g, blue, 255]), "focus (\(x),\(y))")
                            checked += 1
                        } else {
                            XCTAssertEqual(rgba[i + 3], 255)
                            peak = max(peak, abs(Int(rgba[i]) - Int(r)), abs(Int(rgba[i+1]) - Int(g)),
                                       abs(Int(rgba[i+2]) - Int(blue)))
                            additional += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 24204)
        XCTAssertEqual(additional, 64884)
        XCTAssertLessThanOrEqual(peak, 1)
    }

    private func checkRadialText(_ bytes: [UInt8], mask: [UInt8]) {
        guard bytes.count == 480 * 360 * 4, mask.count == bytes.count else {
            return XCTFail("Unexpected gradient page size")
        }
        for fill in [true, false] {
            let rows = fill ? 170..<212 : 231..<273
            var ink = 0, interior = 0
            for y in rows {
                for x in 3..<477 {
                    let i = (480 * y + x) * 4
                    let alpha = mask[i + 3]
                    XCTAssertEqual(bytes[i + 3], alpha, "coverage at \(x),\(y)")
                    if alpha == 0 {
                        XCTAssertTrue(bytes[i..<(i + 4)].allSatisfy { $0 == 0 })
                        continue
                    }
                    ink += 1
                    let dx = Double(x) + 0.5 - 225
                    let dy = Double(y) + 0.5 - (fill ? 180 : 245)
                    let t = min(1, hypot(dx, dy) / 90)
                    let rgb = fill ? [255 * t, 102 + 153 * t, 0] : [221 * t, 102 * t, 221 * t]
                    // Alpha and premultiplied RGB are independently rounded.
                    // Recover the interval of coverage consistent with the mask.
                    for (k, color) in rgb.enumerated() {
                        let lo = max(0, Double(alpha) - 0.5) * color / 255
                        let hi = min(255, Double(alpha) + 0.5) * color / 255
                        let actual = Double(bytes[i + k])
                        XCTAssertTrue(actual >= lo - 0.5 && actual <= hi + 0.5, "radial text \(x),\(y) channel \(k)")
                    }
                    if (y - 1 ... y + 1).allSatisfy({ row in
                        (x - 1 ... x + 1).allSatisfy { mask[4 * (row * 480 + $0) + 3] == 255 }
                    }) {
                        XCTAssertTrue(bytes[i..<(i + 3)].elementsEqual(rgb.map { UInt8($0.rounded()) }))
                        interior += 1
                    }
                }
            }
            XCTAssertGreaterThan(ink, 0)
            if fill { XCTAssertGreaterThan(interior, 0) }
        }
    }

    // Integrate one pixel in the positive quadrant of a disk. The four
    // marker centers lie on pixel boundaries, so reflection is exact.
    private func checkInterpolationMarkers(_ pixels: [UInt8]) {
        func area(_ r: Double, _ x: Double, _ y: Double) -> Double {
            guard x < r, y < r else { return 0 }
            func edge(_ v: Double) -> Double { sqrt(max(0, r * r - v * v)) }
            func integral(_ u: Double) -> Double {
                (u * edge(u) + r * r * asin(u / r)) / 2
            }
            let a = min(x + 1, max(x, edge(y + 1)))
            let b = min(x + 1, max(x, edge(y)))
            return a - x + integral(b) - integral(a) - y * (b - a)
        }
        let stops: [SIMD4<Double>] = [[1,1,1,1], [0,0,1,1], [1,0,0,1], [1,1,0,1]]
        let markers: [SIMD4<Double>] = [[128,128,255,255], [128,0,128,255], [255,128,0,255]]
        for top in [80, 160, 240] {
            for y in -15...41 {
                for x in -5...304 {
                    var color = SIMD4<Double>.zero
                    func over(_ source: SIMD4<Double>, _ coverage: Double) {
                        color = source * coverage + color * (1 - coverage)
                    }
                    func outline(_ u: Int, _ v: Int, _ w: Int, _ h: Int) -> Double {
                        func box(_ r: Double) -> Double {
                            func span(_ i: Int, _ n: Int) -> Double {
                                max(0, min(Double(i + 1), Double(n) + r) - max(Double(i), -r))
                            }
                            return span(u, w) * span(v, h)
                        }
                        return box(0.5) - box(-0.5)
                    }
                    let black = SIMD4<Double>(0, 0, 0, 255)
                    if (0..<300).contains(x), (0..<40).contains(y) {
                        let k = min(2, x / 99)
                        let t = (Double(x - 99 * k) + 0.5) / (k == 2 ? 102 : 99)
                        color = stops[k] * (1 - t) + stops[k + 1] * t
                        if top == 240 {
                            for c in 0..<3 {
                                let v = color[c]
                                color[c] = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
                            }
                        }
                        color *= 255
                    }
                    over(black, outline(x, y, 300, 40))
                    let k = (x + 50) / 100
                    let dx = abs(Double(x - 100 * k) + 0.5) - 0.5
                    let dy = abs(Double(y + 10) + 0.5) - 0.5
                    if dx < 4 && dy < 4 {
                        over(stops[k] * 255, area(3, dx, dy))
                        over(black, area(3.5, dx, dy) - area(2.5, dx, dy))
                    }
                    if dx == 0 && (-7..<40).contains(y) { over(black, 0.5) }
                    if (47...52).contains(x % 100), (15..<25).contains(y) {
                        let marker = markers[x / 100]
                        let u = x % 100 - 48, v = y - 18
                        if (0..<4).contains(u), (0..<4).contains(v) { color = marker }
                        over(black, outline(u, v, 4, 4))
                        if u == 1 || u == 2 { over(marker, 0.5) }
                    }
                    let i = ((top + y) * 480 + 40 + x) * 4
                    for c in 0..<4 {
                        let error = abs(Double(pixels[i + c]) - color[c])
                        XCTAssertLessThanOrEqual(error, dx < 4 && dy < 4 ? 1 : 0.500000001,
                                                 "bar \(top) (\(x),\(y)) channel \(c)")
                    }
                }
            }
        }
    }

    private func checkW3CGeometry(_ name: String, _ rgba: [UInt8]) {
        func offset(_ x: Int, _ y: Int) -> Int { (480 * y + x) * 4 }
        func same(_ x: Int, _ y: Int, _ width: Int, _ height: Int, dx: Int, dy: Int) -> Bool {
            for row in y..<(y + height) {
                let a = offset(x, row), b = offset(x + dx, row + dy)
                if !rgba[a..<(a + 4 * width)].elementsEqual(rgba[b..<(b + 4 * width)]) { return false }
            }
            return true
        }
        switch name {
        case "masking-path-11-b.svg", "struct-frag-03-t.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Check the threshold-crossing pixels against the actual disk,
            // including the checker behind the blue luminance mask.
            let mask = name == "masking-path-11-b.svg"
            let points = mask ? [(211, 138), (268, 138), (198, 151), (198, 208)] : [(416, 64), (236, 244)]
            let radius = mask ? 50.0 : 90.0
            for (x, y) in points {
                let cx = mask ? 240 : (x < 240 ? 150 : 330)
                let cy = mask ? 180 : (x < 240 ? 270 : 90)
                let left = abs(Double(x - cx) + 0.5) - 0.5
                var area = 0.0
                for sample in 0..<1024 {
                    let t = Double(y - cy) + (Double(sample) + 0.5) / 1024
                    area += min(1, max(0, sqrt(radius * radius - t * t) - left)) / 1024
                }
                let alpha = UInt8((255 * area).rounded())
                let expected: [UInt8]
                if mask {
                    let white = (2 * (x - 140) + 1) / 25 % 2 == (2 * (y - 80) + 1) / 25 % 2
                    expected = white ? [255 - alpha, 255 - alpha, 255, 255] : [0, 0, alpha, 255]
                } else {
                    expected = [alpha, UInt8((215 * area).rounded()), 0, alpha]
                }
                let k = offset(x, y)
                XCTAssertEqual(Array(rgba[k..<(k + 4)]), expected, "\(name) (\(x),\(y))")
            }
        case "coords-viewattr-03-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Each 200-unit viewBox maps to 100 px. Include a clear margin
            // around the complete 80 px figure, but no caption glyphs.
            for dx in [0, 155, 310] {
                for dy in [0, 130] {
                    XCTAssertTrue(same(40, 55, 90, 90, dx: dx, dy: dy), "viewport \(dx),\(dy)")
                }
            }
            // In local coordinates the two sides of the first lens satisfy
            // sqrt(x) + sqrt(80-y) >= sqrt(80) and its central reflection.
            // Reflect x for the second lens and XOR both with the diamond.
            func lens(_ x: Double, _ y: Double) -> Bool {
                sqrt(x) + sqrt(80 - y) >= sqrt(80.0) && sqrt(80 - x) + sqrt(y) >= sqrt(80.0)
            }
            func contours(_ x: Double, _ y: Double) -> Int {
                let diamond = abs(x - 40) + abs(y - 40) < 30
                return (lens(x, y) ? 1 : 0) | (lens(80 - x, y) ? 2 : 0) | (diamond ? 4 : 0)
            }
            for y in 2..<78 {
                for x in 2..<78 {
                    let u = Double(x) + 0.5, v = Double(y) + 0.5
                    let mask = contours(u, v)
                    let filled = mask.nonzeroBitCount % 2 == 1
                    let i = offset(45 + x, 60 + y)
                    let expected: [UInt8] = filled ? [173, 216, 230, 255] : [0, 0, 0, 0]
                    // Exclude the antialiased boundary only from this analytic
                    // interior check. All edge bytes are compared above.
                    // Include half steps so a miter on an integer coordinate
                    // between adjacent pixel centers cannot be missed.
                    let offsets: [Double] = [-1, -0.5, 0, 0.5, 1]
                    let clear = offsets.allSatisfy { a in
                        offsets.allSatisfy { b in contours(u + a, v + b) == mask }
                    }
                    if clear && !rgba[i..<(i+4)].elementsEqual(expected) {
                        return XCTFail("viewBox geometry at \(x),\(y)")
                    }
                }
            }
            // The half-pixel black stroke cuts a triangular 1/16 from
            // this light-blue pixel on the 45-degree edge. Alpha stays 255.
            let i = offset(112, 98)
            for (c, value) in [173, 216, 230].enumerated() {
                XCTAssertEqual(Double(rgba[i+c]), Double(value) * 15 / 16, accuracy: 0.5)
            }
            XCTAssertEqual(rgba[i+3], 255)
        case "pservers-grad-21-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            for cy in [105, 155, 205] {
                // r = 20% of 120 x 90. Leave one pixel for the ellipse stroke.
                XCTAssertTrue(same(130, cy - 20, 60, 40, dx: 100, dy: 0))
                for cx in [160, 260] {
                    XCTAssertGreaterThan(rgba[offset(cx, cy) + 3], 0)
                    for y in (cy - 22)..<(cy + 22) {
                        // The independent green frame covers columns 220 and 299.
                        for x in (cx - 39)..<(cx + 39) {
                            let u = Double(max(0, abs(2 * (x - cx) + 1) - 3)) / 48
                            let v = Double(max(0, abs(2 * (y - cy) + 1) - 3)) / 36
                            if u*u + v*v > 1 && rgba[offset(x, y) + 3] != 0 {
                                return XCTFail("Gradient escaped at \(x),\(y)")
                            }
                        }
                    }
                }
            }
        case "painting-marker-03-f.svg", "painting-marker-04-f.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            if name == "painting-marker-03-f.svg" {
                // Shorthand and individual marker properties differ only by
                // a 130 px translation. Include all strokes and marker edges.
                XCTAssertTrue(same(55, 75, 370, 90, dx: 0, dy: 130), name)
                // Two descending polyline edges lie on 4x+y = 1200 and
                // 1360. In these cells the centerline cuts off a triangle
                // of area 1/8. The offset line adds sqrt(17)/8 horizontally.
                let ink = (1 + sqrt(17.0)) / 8
                for dy in [0, 130] {
                    for k in 0..<3 {
                        for (x, y, gold) in [(274, 103, 0.875), (306, 135, 0.125)] {
                            let i = offset(x - k, y + 4*k + dy)
                            let visible = gold * (1 - ink)
                            let expected = [255 * visible, 215 * visible, 0, 255 * (ink + visible)]
                            for c in 0..<4 {
                                XCTAssertEqual(Int(rgba[i+c]), Int(expected[c].rounded()), "\(name) at \(x-k),\(y+4*k+dy) channel \(c)")
                            }
                        }
                    }
                }
            }
            // Distinct vertices of the three subpaths, polygon, polyline and two lines.
            let points = [(10,60),(90,140),(10,140),(90,60),(50,70),(80,100),(50,130),(20,100),
                          (100,60),(120,140),(140,60),(160,140),(180,60),(180,100),(100,100),
                          (190,60),(210,140),(230,60),(250,140),(270,60),(270,100),(190,100),
                          (280,60),(370,140),(370,60),(280,140)]
            for dy in [20, 150] {
                let visible = dy == 150 || name == "painting-marker-03-f.svg"
                for (x, y) in points {
                    let i = offset(50 + x, dy + y)
                    XCTAssertEqual(rgba[i+2] > rgba[i] && rgba[i+2] > rgba[i+1], visible)
                    if visible {
                        XCTAssertEqual(Array(rgba[i..<(i + 4)]), [65, 105, 225, 255], "royalblue marker")
                    }
                }
            }
        case "struct-group-03-t.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            XCTAssertTrue(same(56, 156, 374, 48, dx: 0, dy: 50))
        case "struct-image-13-f.svg", "struct-image-14-f.svg", "struct-image-15-f.svg":
            checkPNGIcons(name, rgba)
        case "pservers-grad-13-b.svg": checkW3CFocalGradients(rgba)
        case "pservers-grad-08-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Blocky's G has a vertical stem between x=40 and 190 in 1000/em.
            // Project its edges to the device Float grid before area integration.
            for stroke in [false, true] {
                let em = stroke ? 55.0 : 68.0
                let left = 20 + 40 * em / 1000, right = 20 + 190 * em / 1000
                let spans = stroke ? [(left - 1.5, left + 1.5), (right - 1.5, right + 1.5)] : [(left, right)]
                for x in 19..<34 {
                    var coverage = 0.0
                    for (a, b) in spans {
                        coverage += max(0, min(Double(x + 1), Double(Float(b))) - max(Double(x), Double(Float(a))))
                    }
                    let t = (Double(x) + 0.5 - 10) / 430
                    let alpha = 255 * coverage
                    let expected: [UInt8] = [0, UInt8((t * alpha).rounded()), UInt8(((1 - t) * alpha).rounded()),
                                             UInt8(alpha.rounded())]
                    for y in (stroke ? 200..<222 : 50..<89) {
                        let i = offset(x, y)
                        XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual(expected), "gradient G (\(x),\(y))")
                    }
                }
            }
            // The top and underside of G map to y=180..184.5 and 192.375..196.875.
            // A half-pixel translation of either edge would change these alphas.
            for y in 179..<199 {
                let a = Double(y)
                let area = max(0, min(a + 1, 184.5) - max(a, 180))
                    + max(0, min(a + 1, 196.875) - max(a, 192.375))
                for x in 33..<45 {
                    XCTAssertEqual(rgba[offset(x, y) + 3], UInt8((255 * area).rounded()))
                }
            }
            // Verify the gradient independently on fully covered interiors.
            // The explicit path comparison below also includes all edge pixels.
            for band in [30..<110, 170..<245] {
                var samples = 0
                for y in band {
                    for x in 10..<474 {
                        guard (y - 1 ... y + 1).allSatisfy({ row in
                            (x - 1 ... x + 1).allSatisfy { rgba[offset($0, row) + 3] == 255 }
                        }) else { continue }
                        let t = min(1, (Double(x) - 9.5) / 430)
                        let green = UInt8((255 * t).rounded())
                        let i = offset(x, y)
                        XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual([0, green, 255 - green, 255]), "\(x),\(y)")
                        samples += 1
                    }
                }
                XCTAssertGreaterThan(samples, 1000)
            }
        case "pservers-grad-17-b.svg", "pservers-grad-20-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Both diagonals run from local x=70 to 410 at scale 0.3.
            for dx in [0, 230] {
                for x in 73..<171 {
                    let gray = UInt8(((Double(x) + 0.5 - 71) * 255 / 102).rounded())
                    for y in (273 - x)..<(278 - x) {
                        let i = offset(x + dx, y)
                        XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual([gray, gray, gray, 255]), name)
                    }
                }
                let fallback: [UInt8] = dx == 0 ? [0, 255, 0, 255] : [0, 0, 0, 0]
                for (x, y) in [(90, 154), (122, 116), (92, 124)] {
                    let i = offset(x + dx, y)
                    XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual(fallback), name)
                }
            }
        case "pservers-grad-06-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Undo translate(240,155) skewX(45) at the device pixel center.
            for y in 110..<160 {
                for x in 20..<460 {
                    let t = min(1, hypot(Double(x - y - 85), Double(y) - 154.5) / 60)
                    let expected: [UInt8] = [UInt8((255 * t).rounded()), UInt8((165 * t).rounded()), 0, 255]
                    let i = offset(x, y)
                    XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual(expected), "skewed radial (\(x),\(y))")
                }
            }
        case "styling-inherit-01-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // Both objectBoundingBox gradients have radii 90 and 60 in device
            // space. The midpoint inherits green or resolves currentColor (#700).
            for (cy, middle) in [(80, [0.0, 128, 0]), (220, [119.0, 0, 0])] {
                for y in (cy - 60)..<(cy + 60) {
                    for x in 40..<220 {
                        let u = (Double(x) + 0.5 - 130) / 90
                        let v = (Double(y - cy) + 0.5) / 60
                        let t = min(2, 2 * hypot(u, v))
                        let a = t <= 1 ? [255.0, 255, 0] : middle
                        let b = t <= 1 ? middle : [255.0, 255, 255]
                        let fraction = t <= 1 ? t : t - 1
                        let i = offset(x, y)
                        for channel in 0..<3 {
                            let value = a[channel] + (b[channel] - a[channel]) * fraction
                            XCTAssertEqual(rgba[i + channel], UInt8(value.rounded()), "radial (\(x),\(y))")
                        }
                        XCTAssertEqual(rgba[i + 3], 255)
                    }
                }
            }
        case "pservers-grad-11-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // The 40-unit miter stroke expands the second rectangle by 20
            // on both axes. Its interior is transparent, including at the center.
            for y in 10..<150 {
                for x in 10..<440 where x < 220 || x >= 230 {
                    let i = (y * 480 + x) * 4
                    if (270..<400).contains(x) && (50..<110).contains(y) {
                        XCTAssertTrue(rgba[i..<(i + 4)].allSatisfy { $0 == 0 })
                        continue
                    }
                    let fill = x < 220
                    let dx = Double(x) + 0.5 - (fill ? 75 : 295)
                    let dy = Double(y) + 0.5 - 100
                    let t = min(1, hypot(dx, dy) / (fill ? 130 : 150))
                    let color = fill ? [34 * t, 238 * t, 153 - 119 * t] :
                                       [238 + 17 * t, 34 + 221 * t, 34 + 68 * t]
                    let expected = color.map { UInt8($0.rounded()) } + [255]
                    XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual(expected), "radial (\(x),\(y))")
                }
            }
        case "painting-render-02-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            // The two reference swatches are literal #7f and #bb. The five
            // composites use white at half opacity over opaque black.
            let dark = UInt8((0.5 * 255).rounded())
            let light = UInt8(((1.055 * pow(0.5, 1.0 / 2.4) - 0.055) * 255).rounded())
            let panels: [(Int, Int, Int, UInt8)] = [
                (90, 10, 150, 127), (240, 10, 150, 187),
                (90, 110, 100, dark), (190, 110, 100, light), (290, 110, 100, dark),
                (90, 210, 150, dark), (240, 210, 150, light)
            ]
            for (left, top, width, gray) in panels {
                let expected: [UInt8] = [gray, gray, gray, 255]
                // Exclude the black stroke and the centered label.
                for y in (top + 2)..<(top + 98) where abs(y - top - 50) >= 20 {
                    for x in (left + 2)..<(left + width - 2) {
                        let i = (y * 480 + x) * 4
                        guard rgba[i..<(i + 4)].elementsEqual(expected) else {
                            return XCTFail("panel (\(x),\(y)) expected \(expected), got \(rgba[i..<(i + 4)])")
                        }
                    }
                }
            }
        case "painting-render-01-b.svg":
            guard rgba.count == 480 * 360 * 4 else { return XCTFail(name) }
            checkInterpolationMarkers(rgba)
            XCTAssertTrue(same(35, 65, 310, 57, dx: 0, dy: 80))
            XCTAssertFalse(same(41, 81, 298, 38, dx: 0, dy: 160))
            // Stops at 0, .33, .66 and 1 span 99, 99 and 102 pixels.
            func encoded(_ value: Double) -> UInt8 {
                let v = value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055
                return UInt8((255 * v).rounded())
            }
            for x in 1..<299 where x % 100 != 0 && x % 100 != 99 {
                let u = Double(x) + 0.5
                let rgb: [Double]
                if u < 99 { rgb = [1 - u / 99, 1 - u / 99, 1] }
                else if u < 198 { rgb = [(u - 99) / 99, 0, (198 - u) / 99] }
                else { rgb = [1, (u - 198) / 102, 0] }
                let expected = rgb.map(encoded) + [255]
                for y in 241..<279 {
                    if (255..<265).contains(y) && (47...52).contains(x % 100) { continue }
                    let i = (y * 480 + 40 + x) * 4
                    XCTAssertTrue(rgba[i..<(i + 4)].elementsEqual(expected), "linearRGB x=\(x) y=\(y)")
                }
            }
        default: break
        }
    }

    // Integrate the two rectangular paint inputs independently of the renderer.
    // Each axis has an input coverage before convolution and an output clip.
    private func checkW3CPaintBlur(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected paint image size") }
        let weights = (-15...15).map { exp(-Double($0 * $0) / 50) }
        let total = weights.reduce(0, +)
        func axis(_ i: Int, _ low: Double, _ high: Double) -> Double {
            func coverage(_ j: Int) -> Double {
                max(0, min(Double(j + 1), high) - max(Double(j), low))
            }
            var sum = 0.0
            for j in weights.indices { sum += weights[j] * coverage(i + j - 15) }
            return coverage(i) * sum / total
        }
        // Circle bounds [335,421] × [60,135] extended by 20% on each side.
        let horizontal = (316...439).map { axis($0, 317.8, 438.2) }
        for top in [45, 180] {
            var peak = 0
            for y in (top - 1)..<(top + 105) {
                let vertical = axis(y, Double(top), Double(top + 105))
                for x in 316...439 where x < 365 || x >= 391 {
                    // Keep clear of the dashed backing rectangle and the label.
                    if y == top + 104 && (340...415).contains(x) { continue }
                    let alpha = Int((153 * horizontal[x - 316] * vertical).rounded())
                    let i = (480 * y + x) * 4
                    peak = max(peak, Int(pixels[i]), Int(pixels[i + 1]),
                               abs(Int(pixels[i + 2]) - alpha), abs(Int(pixels[i + 3]) - alpha))
                }
            }
            XCTAssertLessThanOrEqual(peak, 1, "paint blur RGBA at y=\(top)")
        }
    }

    func testSVG11PaintBlurSubregion() async throws {
        let renderer = try MVGRenderer()
        for version in ["1.1", "2.0"] {
            for input in ["FillPaint", "StrokePaint"] {
                let tail = input == "FillPaint" ? "" : #"<feOffset in="soft" dx="0" dy="0"/>"#
                let xml = """
                <svg xmlns="http://www.w3.org/2000/svg" version="\(version)" width="48" height="40">
                  <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="40">
                    <feGaussianBlur in="\(input)" x="8" y="8" width="24" height="20" stdDeviation="2" result="soft"/>
                    \(tail)
                  </filter>
                  <rect x="12" y="12" width="8" height="8" fill="red" stroke="blue" filter="url(#f)"/>
                </svg>
                """
                let scene = try SVGDocument(data: Data(xml.utf8), source: "paint.svg", limits: SVGLimits()).scene()
                var stage = "record"
                let pixels = try await metalPixels(scene, width: 48, height: 40, renderer: renderer, stage: &stage)
                // Discrete sigma=2 half-plane at the first pixel, including the center tap.
                let taps: [Double] = (-6...6).map { exp(-Double($0 * $0) / 8.0) }
                let half = 0.5 + 0.5 / taps.reduce(0.0, +)
                for (x, y, fraction) in [(8, 8, half * half), (8, 18, half), (20, 18, 1.0), (32, 18, 0.0)] {
                    let alpha = version == "1.1" ? fraction : (x < 32 ? 1.0 : 0.0)
                    let expected = input == "FillPaint" ? [alpha, 0, 0, alpha] : [0, 0, alpha, alpha]
                    for c in 0..<4 {
                        XCTAssertEqual(Double(pixels[(y * 48 + x) * 4 + c]), expected[c] * 255, accuracy: 1,
                                       "\(version) \(input) at \(x),\(y) channel \(c)")
                    }
                }
            }
        }
    }

    private func checkW3CArithmetic(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected arithmetic image size") }
        // Identical reds cancel over lime. The second square retains half
        // of lime. The mixed dark channels clamp to zero at alpha 0.6.
        // The final positive gains saturate green and blue.
        let colors = [[0, 255, 0, 255], [0, 127.5, 0, 127.5], [0, 0, 0, 153], [0, 255, 255, 255]]
        let white = [[0, 255, 0], [127, 255, 127], [102, 102, 102], [0, 255, 255]]
        for (index, color) in colors.enumerated() {
            let left = 111 + 150 * (index % 2), top = 41 + 150 * (index / 2)
            var peak = 0.0, whitePeak = 0
            // Exclude the reference strokes only in this supplementary check.
            for y in top..<(top + 98) {
                for x in left..<(left + 98) {
                    let i = 4 * (y * 480 + x)
                    for c in 0..<4 {
                        peak = max(peak, abs(Double(pixels[i+c]) - color[c]))
                        if c < 3 {
                            let flat = Int(pixels[i+c]) + 255 - Int(pixels[i+3])
                            whitePeak = max(whitePeak, abs(flat - white[index][c]))
                        }
                    }
                }
            }
            print("W3C arithmetic square=\(index) peak=\(peak) whitePeak=\(whitePeak)")
            XCTAssertLessThanOrEqual(peak, 0.5)
            XCTAssertEqual(whitePeak, 0)
        }
    }

    private func checkW3CColorMatrix(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected color matrix image size") }
        // xMidYMid meet maps the 800 x 500 viewBox to (8, 5) at 0.58.
        let stops: [SIMD3<Double>] = [.init(221, 0, 221), .init(34, 204, 34),
                                      .init(64, 0, 0), .init(160, 160, 255)]
        let positions = [0.0, 0.33, 0.67, 1.0]
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func encode(_ v: Double) -> Double {
            let t = max(0, min(1, v))
            return t <= 0.0031308 ? 12.92 * t : 1.055 * pow(t, 1 / 2.4) - 0.055
        }
        for band in 0..<5 {
            var peak = [0, 0, 0, 0], errors = 0
            for x in 19...460 {
                let width = min(Double(x + 1), 460.4) - max(Double(x), 19.6)
                let t = max(0, min(1, ((Double(x) + 0.5 - 8) / 0.58 - 20) / 740))
                let k = t < 0.33 ? 0 : (t < 0.67 ? 1 : 2)
                let f = (t - positions[k]) / (positions[k+1] - positions[k])
                let rgb = (stops[k] * (1 - f) + stops[k+1] * f) / 255
                let r = linear(rgb.x), g = linear(rgb.y), b = linear(rgb.z)
                var color = SIMD3(r, g, b), alpha = 1.0
                switch band {
                case 1:
                    alpha = 0.33 * (r + g + b)
                    color = SIMD3(repeating: alpha)
                case 2:
                    let luma = 0.213*r + 0.715*g + 0.072*b
                    color = color * 0.25 + SIMD3(repeating: 0.75 * luma)
                case 3:
                    // SVG hueRotate at 90 degrees, with sin=1 and cos=0.
                    color = SIMD3(b, 0.356*r + 0.855*g - 0.211*b, -0.574*r + 1.43*g + 0.144*b)
                case 4: alpha = 0.2125*r + 0.7154*g + 0.0721*b
                default: break
                }
                let channels = [encode(color.x), encode(color.y), encode(color.z), 1]
                // Integrate the rectangle boundary once, including corner pixels.
                for row in 16...39 {
                    let height = min(Double(row + 1), 39.8) - max(Double(row), 16.6)
                    let expected = channels.map { Int(($0 * alpha * width * height * 255).rounded()) }
                    let y = row + 58 * band
                    let i = 4 * (y * 480 + x)
                    for c in 0..<4 {
                        let error = abs(Int(pixels[i+c]) - expected[c])
                        peak[c] = max(peak[c], error)
                        if error > 1 { errors += 1 }
                    }
                }
            }
            XCTAssertLessThanOrEqual(peak.max() ?? 255, 1, "matrix band \(band)")
            print("W3C matrix band=\(band) peak=\(peak) overOne=\(errors)")
        }
    }

    private func checkW3CTransfer(_ pixels: [UInt8]) {
        guard pixels.count == 480 * 360 * 4 else { return XCTFail("unexpected transfer image size") }
        // The nested 630 x 420 viewport is displayed at (15,5) with scale 5/7.
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func encoded(_ v: Double) -> Double {
            v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
        // All four alpha functions are identity. Integrate each pixel once, including corners.
        for band in 0..<4 {
            let top = 5 + Double(10 + 100 * band) * 5 / 7
            let bottom = 5 + Double(50 + 100 * band) * 5 / 7
            let rows = Int(floor(top))..<Int(ceil(bottom))
            var peak = 0, count = 0
            for x in 22...436 {
                let width = min(Double(x + 1), 15 + 2950.0 / 7) - max(Double(x), 15 + 50.0 / 7)
                let t = ((Double(x) + 0.5 - 15) * 1.4 - 10) / 580
                let red = max(0, 1 - t / 0.33)
                let green = max(0, min(t / 0.33, (0.67 - t) / 0.34))
                let blue = max(0, min((t - 0.33) / 0.34, (1 - t) / 0.33))
                var expected = [Double]()
                for (c, value) in [red, green, blue].enumerated() {
                    let v = linear(value)
                    let result: Double
                    switch band {
                    case 1:
                        let ramp = min(1, max(0, 3 * v - 1))
                        result = [ramp, 1 - ramp, min(1, 3 * min(v, 1 - v))][c]
                    case 2: result = 0.5 * v + [0.25, 0, 0.5][c]
                    case 3: result = min(1, 2 * pow(v, Double(5 - 2 * c)))
                    default: result = v
                    }
                    expected.append(encoded(result) * 255)
                }
                expected.append(255)
                for y in rows {
                    let height = min(Double(y + 1), bottom) - max(Double(y), top)
                    let area = width * height
                    let i = 4 * (y * 480 + x)
                    for c in 0..<4 {
                        let error = abs(Int(pixels[i+c]) - Int((expected[c] * area).rounded()))
                        peak = max(peak, error)
                        if error > 1 { count += 1 }
                    }
                }
            }
            XCTAssertLessThanOrEqual(peak, 1, "transfer band \(band)")
            print("W3C transfer band=\(band) peak=\(peak) overOne=\(count)")
        }
    }

    // Stable, text-local coordinates. FontID and instance scopes are random across runs.
    private struct TextSample: Encodable {
        let face: String
        let size: Double
        let glyph: UInt32
        let x, y, dx, dy: Double
    }

    // Shape each line independently of SVG positioning in the pinned font
    // environment. Record intact HarfBuzz runs without per-cluster transforms.
    private func markReference(_ scene: SVGScene, name: String) throws -> DisplayList {
        let recorder = try MVGRecorder(bounds: scene.bounds, resources: scene.resources)
        let arabic = name == "text-intro-05-t.svg"
        let multilingual = name == "text-intro-01-t.svg"
        let hebrew = ["Arial Hebrew", "Arial Unicode MS", "LucidaSansUnicode", "MS-Gothic"]
        let lines: [(String, Double, [String])]
        if multilingual {
            // W3C passCriteria, in logical order. Use the same available fonts
            // as the document, independently of its SVG text placement.
            let latin = ["MissingInAction", "Georgia"] + hebrew
            lines = [
                ("Polish: Mogę jeść szkło, i mi ...", 75, latin),
                ("Russian: Я могу есть стекло, ...", 110, latin),
                ("Greek: Μπορώ να φάω ...", 145, latin),
                ("Hebrew: אני יכול לאכול זכוכית ...", 180, latin),
                ("Yiddish: איך קען עסן גלאָז און ...", 215, latin),
                ("Chinese:我能吞下玻璃而不伤身体。", 250,
                 ["MissingInAction", "MS Song", "SimHei", "LucidaSansUnicode", "Arial Unicode MS"]),
                ("Japanese: 私はガラスを食べます。", 285,
                 ["MissingInAction", "MS-Gothic", "LucidaSansUnicode", "Arial Unicode MS"])
            ]
        } else if arabic {
            lines = [80.0, 160, 240].map { ("لماذا لا يتكلمون اللّغة العربية فحسب؟", $0, ["Amiri"]) }
        } else {
            lines = [
                ("Polish: Mogę jeść szkło, i mi nie szkodzi.", 60, hebrew),
                ("Russian: Я могу есть стекло, это мне не вредит.", 90, hebrew),
                ("Greek: Μπορώ να φάω σπασμένα γυαλιά χωρίς να πάθω τίποτα.", 120, hebrew),
                ("Text \"אני יכול לאכול זכוכית וזה לא מזיק לי\" is in Hebrew", 150, hebrew),
                ("Yiddish: איך קען עסן גלאָז און עס טוט מיר נישט װײ.", 180, hebrew),
                ("Chinese:我能吞下玻璃而不伤身体。", 210, hebrew),
                ("Japanese: 私はガラスを食べられます。それは私を傷つけません。", 240, hebrew)
            ]
        }
        let rows = scene.commands.compactMap { command -> SVGTextLayout? in
            guard case let .glyphs(layout, _) = command,
                  lines.contains(where: { $0.0 == layout.geometry.mapping.coverage.source.text }) else { return nil }
            return layout
        }
        XCTAssertEqual(rows.count, lines.count)
        for (row, line) in zip(rows, lines) {
            let (phrase, y, families) = line
            XCTAssertEqual(row.geometry.mapping.coverage.source.text, phrase)
            let range = try TextIndexMap(phrase).range(0..<phrase.unicodeScalars.count, in: .unicodeScalar)
            let fonts = try XCTUnwrap(row.text.fonts as? HBFonts)
            let request = try FontRequest(descriptor: FontDescriptor(families: families),
                size: arabic ? (y == 160 ? 36 : 30) : (y == 120 || y == 240 ? 15 : 17), style: .normal, language: arabic ? "ar" : nil, script: nil,
                features: FontFeatures([:]), orientation: .horizontal)
            let raw = try fonts.shape(range, request: request)
            let glyphs = raw.runs.flatMap(\.glyphs)
            if arabic || y == 215 || (!multilingual && y == 180) { XCTAssertTrue(glyphs.contains { $0.advance.x == 0 }) }
            let left = arabic ? 460 - glyphs.reduce(0.0) { $0 + $1.advance.x } : 10
            XCTAssertEqual(row.text.runs.flatMap(\.glyphs).map(\.id), glyphs.map(\.id))
            let origins = row.text.runs.flatMap { run in run.glyphs.map { map(run.runToUser, $0.position) } }
            XCTAssertEqual(origins.count, glyphs.count)
            for (actual, glyph) in zip(origins, glyphs) {
                XCTAssertEqual(actual.x, left + glyph.position.x, accuracy: 1e-8)
                XCTAssertEqual(actual.y, y + glyph.position.y, accuracy: 1e-8)
            }
            try recorder.save()
            try recorder.concat(.init(a: 1, b: 0, c: 0, d: 1, tx: left, ty: y))
            try recorder.draw(text: raw, paint: GraphicsCore.Paint(fill: .solid(SRGBA(0, 0, 0))))
            try recorder.restore()
        }
        return try recorder.finish()
    }

    private var markCases: [String] { ["text-intro-01-t.svg", "text-intro-04-t.svg", "text-intro-05-t.svg"] }

    private func checkMarkPixels(_ bytes: [UInt8], scene: SVGScene, name: String, renderer: MVGRenderer) async throws {
        let compiled = try await renderer.compile(markReference(scene, name: name))
        // Exclude the test harness frame and revision line from the independent
        // control. The full official comparison still includes every pixel.
        let multilingual = name == "text-intro-01-t.svg"
        let regions: [PixelRegion]
        if multilingual {
            regions = try [75, 110, 145, 180, 215, 250, 285].map {
                try PixelRegion(x: 3, y: $0 - 18, width: 474, height: 26)
            } + [PixelRegion(x: 80, y: 200, width: 48, height: 22)]
        } else if name == "text-intro-05-t.svg" {
            regions = try [PixelRegion(x: 3, y: 3, width: 474, height: 280), PixelRegion(x: 228, y: 48, width: 94, height: 209)]
        } else {
            regions = try [60, 90, 120, 150, 180, 210, 240].map {
                try PixelRegion(x: 3, y: $0 - 18, width: 474, height: 26)
            } + [PixelRegion(x: 235, y: 165, width: 48, height: 22)]
        }
        for region in regions {
            let tile = try await renderer.render(compiled, request: RenderRequest(pageToPixels: .identity, region: region))
            var bgra = [UInt8](repeating: 0, count: region.width * region.height * 4)
            bgra.withUnsafeMutableBytes {
                tile.texture.getBytes($0.baseAddress!, bytesPerRow: region.width * 4,
                    from: MTLRegionMake2D(0, 0, region.width, region.height), mipmapLevel: 0)
            }
            var rgba = 0, alpha = 0
            for i in stride(from: 0, to: bgra.count, by: 4) {
                let x = i / 4 % region.width, y = i / 4 / region.width
                let j = ((region.y + y) * 480 + region.x + x) * 4
                if bytes[j+3] != bgra[i+3] { alpha += 1 }
                if bytes[j] != bgra[i+2] || bytes[j+1] != bgra[i+1] ||
                    bytes[j+2] != bgra[i] || bytes[j+3] != bgra[i+3] { rgba += 1 }
            }
            if region.width == 474 && region.height == 26 {
                XCTAssertTrue(stride(from: 3, to: bgra.count, by: 4).contains { bgra[$0] > 0 },
                              "Empty text line at baseline \(region.y + 18)")
            }
            XCTAssertEqual(alpha, 0)
            XCTAssertEqual(rgba, 0)
        }
    }

    private func checkW3CText(_ scene: SVGScene, name: String, suite: W3CSelection) throws {
        let checkColumns = name == "text-intro-03-b.svg" && suite.localFaces?.contains("Arial Unicode.ttf") == true
        var axes: [Double: [Point2D]] = [:]
        var samples: [TextSample] = []
        var faces: [FontID: String] = [:]
        for command in scene.commands {
            guard case .glyphs(let layout, _) = command else { continue }
            if name == "text-intro-02-b.svg" || name == "text-intro-09-b.svg" {
                let order = layout.geometry.mapping.clusters.map { $0.source.bounds.lowerBound }
                switch layout.text.runs.first?.runToUser.ty {
                case 80: XCTAssertEqual(order, Array(0..<56))
                case 180: XCTAssertEqual(order, Array((0..<56).reversed()))
                case 280:
                    // The Latin suffix and prefix stay LTR around the RTL middle.
                    let expected = Array(44..<56) + Array((4..<44).reversed()) + Array(0..<4)
                    XCTAssertEqual(order, expected)
                default: break
                }
            }
            for run in layout.text.runs {
                if faces[run.font] == nil {
                    let resources = layout.text.fonts
                    let face = try resources.face(run.font)
                    if let hb = resources as? HBFonts {
                        faces[run.font] = try hb.names(for: run.font).joined(separator: "|")
                    } else {
                        faces[run.font] = "SVG-outline-\(face.metrics.unitsPerEm)"
                    }
                }
                for glyph in run.glyphs {
                    if checkColumns {
                        // Follow the glyph's local x axis, independent of advance metrics.
                        let t = glyph.transform ?? .identity
                        let r = run.runToUser
                        axes[run.fontSize, default: []].append(Point2D(
                            x: r.a * t.a + r.c * t.b, y: r.b * t.a + r.d * t.b))
                    }
                    let origin = map(run.runToUser, glyph.position)
                    samples.append(TextSample(face: try XCTUnwrap(faces[run.font]), size: run.fontSize,
                        glyph: glyph.id.value, x: origin.x, y: origin.y, dx: glyph.advance.x, dy: glyph.advance.y))
                }
            }
        }
        if name == "text-altglyph-01-b.svg" {
            // HappySad uses an 8-unit em at 60 px. SS is one six-unit glyph.
            let happy = samples.filter { $0.y == 190 }
            let lower = samples.filter { $0.y == 270 }
            XCTAssertEqual(happy.map(\.x), [140, 177.5, 215, 252.5, 290])
            XCTAssertEqual(lower.map(\.x), [50, 87.5, 125, 280, 317.5, 355, 400])
            XCTAssertEqual(lower.first { $0.x == 355 }?.dx, 45)
            XCTAssertNotEqual(lower.first?.glyph, lower.first { $0.x == 280 }?.glyph)
        }
        if name == "text-text-03-b.svg" {
            // First glyph of each independently positioned string in the test body.
            let starts = [0, 5, 11, 15, 24, 36, 63, 97, 129]
            guard samples.count > 129 else { return XCTFail("Missing positioned text") }
            XCTAssertEqual(starts.map { samples[$0].x }, [19, 142, 257, 224, 39, 1, 55, 55, 55])
            XCTAssertEqual(starts.map { samples[$0].y }, [61, 61, 60, 110, 147, 200, 245, 265, 285])
        }
        if name == "text-text-01-b.svg" {
            let body = samples.filter { $0.size == 8 && $0.y == 30 }
            let count = lengthRows.reduce(0) { $0 + $1.widths.count }
            XCTAssertEqual(body.count, 4 * count)
            guard body.count == 4 * count else { return }
            var index = 0
            for mode in 0..<4 {
                for row in lengthRows {
                    let width = Double(row.widths.reduce(0, +)) * 0.008
                    let scale = mode == 3 ? 65 / width : 1
                    let gap = mode == 1 || mode == 2 ? (65 - width) / Double(row.widths.count - 1) : 0
                    var x = Double(row.x)
                    for advance in row.widths {
                        XCTAssertEqual(body[index].x, x, accuracy: 1e-8, "glyph \(index)")
                        x += Double(advance) * 0.008 * scale + gap
                        index += 1
                    }
                }
            }
        }
        if checkColumns {
            // SVG y increases downwards. Sideways Latin points down, upright glyphs point right.
            func checkColumn(_ size: Double, _ content: String, upright: Range<Int>) throws {
                let column = samples.filter { $0.size == size }
                let directions = try XCTUnwrap(axes[size])
                XCTAssertEqual(directions.count, content.count)
                XCTAssertTrue(column.allSatisfy { $0.glyph != 0 && $0.face.contains("arial unicode ms") })
                XCTAssertTrue(zip(column, column.dropFirst()).allSatisfy { $0.y < $1.y })
                for (index, axis) in directions.enumerated() {
                    XCTAssertEqual(axis.x, upright.contains(index) ? 1 : 0, accuracy: 1e-8)
                    XCTAssertEqual(axis.y, upright.contains(index) ? 0 : 1, accuracy: 1e-8)
                }
            }
            let chinese = "我能吞下玻璃而不伤身体。"
            try checkColumn(14, #"Text "我能吞下玻璃而不伤身体。" in Chinese"#, upright: 6..<(6 + chinese.count))
            // Arial Unicode MS lacks vmtx. Each upright glyph consumes one em.
            let mixed = samples.filter { $0.size == 13 }
            let upright = samples.filter { $0.size == 10 }
            let caption = "Japanese: "
            let body = "私はガラスを食べられます。それは私を傷つけません。"
            let japanese = caption + body
            try checkColumn(13, japanese, upright: caption.count..<japanese.count)
            try checkColumn(10, japanese, upright: 0..<japanese.count)
            XCTAssertEqual(mixed.map(\.glyph), upright.map(\.glyph))
            XCTAssertTrue(mixed.allSatisfy { $0.glyph != 0 && $0.face.contains("arial unicode ms") })
            XCTAssertTrue(upright.allSatisfy { $0.dx == 0 && $0.dy == 10 })
            var pen = 10.0
            for sample in mixed.prefix(caption.count) {
                XCTAssertEqual(sample.y, pen, accuracy: 1e-8)
                XCTAssertGreaterThan(sample.dx, 0)
                pen += sample.dx
            }
            for (a, b) in zip(mixed.suffix(body.count), upright.suffix(body.count)) {
                XCTAssertEqual(a.dy, 13)
                // Same bearings at two sizes, measured from the start of the Japanese run.
                XCTAssertEqual((a.y - pen) / 13, (b.y - 13) / 10 - Double(caption.count), accuracy: 1e-8)
            }
            XCTAssertGreaterThan(try XCTUnwrap(mixed.last).y, 360)
        }
        if name == "text-path-01-b.svg" {
            // M113 233 L413 233, 33% along a 300-unit guide.
            let line = samples.filter { $0.size == 24 && $0.y == 233 }
            XCTAssertEqual(try XCTUnwrap(line.first).x, 212, accuracy: 1e-8)
        }
        if name == "text-path-02-b.svg" {
            // The two guides use SVGFreeSans ASCII glyphs. A negative
            // displacement clips the first phrase, a positive one the last.
            let codes = samples.filter { $0.size == 36 }.map { Int($0.glyph) }
            let visible = "Negative offsetNegative offsetPositive offset Positive offset "
            XCTAssertEqual(codes, visible.utf8.map(Int.init))
        }
        if name == "text-align-04-b.svg" {
            // SVGFreeSans regular and bold advances after hkern. Each styled
            // span preserves its leading space after the preceding space.
            let lines: [(Double, Int, Double, Int)] = [
                (140, 22, 220, 4096 + 4836),
                // SVGFreeSansBold groups ts, sp and an in g1/g2 lists, k=10 each.
                (180, 23, 136.992, 5072 + 5334 - 3 * 10),
                (220, 13, 136.336, 5229), (260, 29, 13.984, 12876)
            ]
            for (y, count, start, units) in lines {
                let row = samples.filter { abs($0.y - y) < 1e-8 }
                XCTAssertEqual(row.count, count)
                XCTAssertEqual(try XCTUnwrap(row.first).x, start, accuracy: 1e-8)
                XCTAssertEqual(row.reduce(0.0) { $0 + $1.dx }, Double(units) * 0.016, accuracy: 1e-8)
            }
        }
        if name == "text-align-03-b.svg" {
            // SVGFreeSans advances less hkern, including both preserved spaces
            // on the middle line. Convert the 1000-unit face at size 30.
            for (y, count, units, start) in [(110.0, 17, 7547 - 3, -1.32),
                                             (160.0, 32, 13271 + 1 - 12, 26.1),
                                             (210.0, 20, 8103 - 3 - 1 + 28, 225.0)] {
                let row = samples.filter { $0.y == y }
                XCTAssertEqual(row.count, count)
                XCTAssertEqual(try XCTUnwrap(row.first).x, start, accuracy: 1e-8)
                XCTAssertEqual(row.reduce(0.0) { $0 + $1.dx }, Double(units) * 0.03, accuracy: 1e-8)
            }
        }
        if name == "text-tspan-01-b.svg" {
            // FreeSerif "But you" advances 3195 units, FreeSerifBold "are"
            // advances 1388. Both faces have 1000 units per em at size 16.
            for (y, x, count) in [(153.75, 257.5, 7), (143.0, 340.62, 3), (168.5, 362.828, 9)] {
                let row = samples.filter { $0.y == y }
                XCTAssertEqual(row.count, count)
                XCTAssertEqual(try XCTUnwrap(row.first).x, x, accuracy: 1e-8)
            }
        }
        if name == "text-spacing-01-b.svg" {
            let fonts = try suite.localFaces?.contains("Arial.ttf") == true ? HBFonts(files: suite.fonts) : nil
            for row in spacingRows {
                let glyphs = samples.filter { $0.y == row.y }
                XCTAssertEqual(glyphs.count, row.label.count)
                if let fonts {
                    let range = try TextIndexMap(row.label).range(0..<row.label.count, in: .unicodeScalar)
                    let request = try FontRequest(descriptor: FontDescriptor(families: ["Arial"]),
                        size: 8, style: .normal, language: nil, script: nil,
                        features: FontFeatures([:]), orientation: .horizontal)
                    let direct = try fonts.shape(range, request: request).runs.flatMap(\.glyphs)
                    XCTAssertEqual(glyphs.map(\.glyph), direct.map { $0.id.value })
                    XCTAssertEqual(glyphs.map(\.dx), direct.map { $0.advance.x })
                }
                var x = 3.0
                for (glyph, letter) in zip(glyphs, row.label) {
                    let space = letter == " " ? row.word : 0
                    XCTAssertEqual(glyph.x, x + space / 2, accuracy: 1e-8, "baseline \(row.y)")
                    x += glyph.dx + row.tracking + space
                }
            }
        }
        if name == "text-intro-05-t.svg" {
            for y in [80.0, 160, 240] {
                let row = samples.filter { $0.y == y }
                let last = try XCTUnwrap(row.last)
                XCTAssertEqual(last.x + last.dx, 460, accuracy: 1e-7)
                let first = try XCTUnwrap(row.first)
                XCTAssertEqual(first.x, 460 - row.reduce(0.0) { $0 + $1.dx }, accuracy: 1e-7)
            }
        }
        if name == "text-intro-02-b.svg" || name == "text-intro-09-b.svg" {
            // LTR start and RTL end both denote the left edge.
            for y in [80.0, 180, 280] {
                let first = try XCTUnwrap(samples.first { $0.y == y })
                XCTAssertEqual(first.x, 10, accuracy: 1e-7)
            }
        }
        if name == "text-fonts-01-t.svg" {
            // In the pinned profile the two lists resolve identically. With
            // named faces, check Latin positions against direct HB shaping.
            let named = [80.0: ("Georgia.ttf", "Georgia", "A serifed face "),
                         160.0: ("Arial.ttf", "Arial", "A sans-serif face "),
                         240.0: suite.localFaces?.contains("Lucida Console.ttf") == true
                            ? ("Lucida Console.ttf", "Lucida Console", "A mono (iW) face ")
                            : ("Courier New.ttf", "Courier New", "A mono (iW) face ")]
            for y in [80.0, 160, 240] {
                let listed = samples.filter { $0.y == y }
                let generic = samples.filter { $0.y == y - 30 }
                XCTAssertEqual(listed.first?.x, 20)
                XCTAssertEqual(generic.first?.x, 40)
                XCTAssertEqual(listed.count, generic.count)
                for line in [listed, generic] {
                    let suffix = line.suffix(2).map(\.glyph)
                    XCTAssertEqual(Set(suffix).count, 2, "Distinct 画像 glyphs")
                    XCTAssertFalse(suffix.contains(0))
                }
                let (file, family, latin) = try XCTUnwrap(named[y])
                if suite.localFaces?.contains(file) == true {
                    let fonts = try HBFonts(files: suite.fonts)
                    let range = try TextIndexMap(latin).range(0..<latin.count, in: .unicodeScalar)
                    let request = try FontRequest(descriptor: FontDescriptor(families: [family]),
                        size: 24, style: .normal, language: nil, script: nil,
                        features: FontFeatures([:]), orientation: .horizontal)
                    let glyphs = try fonts.shape(range, request: request).runs.flatMap(\.glyphs)
                    XCTAssertEqual(glyphs.count, listed.count - 2)
                    for (sample, glyph) in zip(listed, glyphs) {
                        XCTAssertTrue(sample.face.split(separator: "|").contains(Substring(family.lowercased())))
                        XCTAssertEqual(sample.size, 24)
                        XCTAssertEqual(sample.glyph, glyph.id.value)
                        XCTAssertEqual(sample.dx, glyph.advance.x, accuracy: 1e-7)
                        XCTAssertEqual(sample.x, 20 + glyph.position.x, accuracy: 1e-7)
                    }
                    let cjk = y == 80 ? ("msmincho.ttc", "ms pmincho") :
                        y == 160 ? ("msgothic.ttc", "ms pgothic") : ("msgothic.ttc", "ms gothic")
                    if suite.localFaces?.contains(cjk.0) == true {
                        for glyph in listed.suffix(2) {
                            XCTAssertTrue(glyph.face.components(separatedBy: "|").contains(cjk.1), glyph.face)
                            XCTAssertNotEqual(glyph.glyph, 0)
                        }
                    } else {
                        XCTAssertEqual(listed.suffix(2).map(\.glyph), generic.suffix(2).map(\.glyph))
                    }
                    continue
                }
                for (a, b) in zip(listed, generic) {
                    XCTAssertEqual(a.size, 24)
                    XCTAssertEqual(b.size, 24)
                    XCTAssertEqual(a.glyph, b.glyph)
                    XCTAssertEqual(a.face, b.face)
                    XCTAssertEqual(a.dx, b.dx, accuracy: 1e-7)
                    XCTAssertEqual(b.x - a.x, 20, accuracy: 1e-7)
                }
            }
        }
        if ["text-fonts-02-t.svg", "text-fonts-203-t.svg"].contains(name) {
            if name == "text-fonts-203-t.svg" {
                // ZCR.svg gives B 436 units per 1000 em. ZCL.svg gives it 434.
                let first = try XCTUnwrap(samples.first { $0.size == 30 && $0.y == 230 })
                XCTAssertEqual(first.glyph, 66)
                XCTAssertEqual(first.dx, 30 * 436.0 / 1000, accuracy: 1e-7)
            }
            // The fifth through eighth glyphs spell " is " in each label.
            for (plain, relative) in [(80.0, 180.0), (130.0, 230.0)] {
                let a = samples.filter { $0.size == 30 && $0.y == plain }
                let b = samples.filter { $0.size == 30 && $0.y == relative }
                guard a.count >= 8, b.count >= 8 else { return XCTFail("Missing font weight labels") }
                for i in 4..<8 {
                    XCTAssertEqual(a[i].face, b[i].face)
                    XCTAssertEqual(a[i].glyph, b[i].glyph)
                    XCTAssertEqual(a[i].dx, b[i].dx, accuracy: 1e-7)
                }
            }
        }
        if name == "text-align-06-b.svg" {
            let body = samples.filter { $0.size == 24 }
            guard body.count == 29 else { return XCTFail("Unexpected vertical text body") }
            // Compare repeated glyphs to cancel their face-specific vertical bearings.
            for (a, b, delta) in [(2, 8, 80 - 0.70 * 24 - 7), (15, 22, 80 + 24.0 / 3 + 24.0 / 5),
                                  (3, 11, 80.0), (11, 18, 100.0), (18, 27, 80.0)] {
                XCTAssertEqual(body[a].glyph, body[b].glyph)
                XCTAssertEqual(body[a].face, body[b].face)
                XCTAssertEqual(body[b].x - body[a].x, delta, accuracy: 1e-7)
            }
        }
        // Only the SVGFreeSansASCII body uses size 30. Its 1000-unit face
        // gives N 722 units and a -2 kerning adjustment before o.
        if name == "text-align-02-b.svg" {
            let line = Array(samples.filter { $0.size == 30 }.suffix(18))
            XCTAssertEqual(line.map(\.glyph), "Normalsubsupertext".unicodeScalars.map(\.value))
            let widths = [724, 556, 333, 833, 556, 222, 500, 556, 556, 500, 556, 556, 556, 333, 264, 556, 500, 278]
            var units = 0
            for (i, g) in line.enumerated() {
                XCTAssertEqual(g.face, "SVG-outline-1000")
                XCTAssertEqual(g.x, Double(units) * 0.03, accuracy: 1e-7, "glyph \(i)")
                XCTAssertEqual(g.dx, Double(widths[i]) * 0.03, accuracy: 1e-7, "glyph \(i)")
                XCTAssertEqual(g.y, (6..<9).contains(i) ? 146 : (9..<14).contains(i) ? 130 : 140, accuracy: 1e-7)
                units += widths[i]
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data("W3C_TEXT ".utf8)
        data.append(try encoder.encode([name: samples]))
        data.append(10)
        FileHandle.standardOutput.write(data)
    }

    // Move the inline cursor explicitly and undo the displacement on the
    // following span. This control never invokes either script keyword.
    private func scriptControl(_ data: Data, name: String) throws -> Data {
        let horizontal = name == "text-align-02-b.svg"
        let source = String(decoding: data, as: UTF8.self)
        let offsets = horizontal ? [("sub", "6"), ("super", "-16"), ("baseline", "10")] :
            [("sub", "-4.8"), ("baseline", "4.8"), ("super", "8"), ("baseline", "-8")]
        var xml = source
        if !horizontal {
            // The root is 16px and the vertical body is 24px.
            for (raw, equivalent) in [("7", "calc(1rem - 9px)"), ("-70%", "calc(1rem - 32.8px)")] {
                let range = try XCTUnwrap(xml.range(of: #"baseline-shift="\#(raw)""#))
                xml.replaceSubrange(range, with: #"baseline-shift="\#(equivalent)""#)
            }
        }
        for (keyword, value) in offsets {
            let range = try XCTUnwrap(xml.range(of: "baseline-shift=\"\(keyword)\""), name)
            xml.replaceSubrange(range, with: "\(horizontal ? "dy" : "dx")=\"\(value)\"")
        }
        return Data(xml.utf8)
    }

    // Independent SVGFreeSans glyph advances minus hkern in 1000-unit ems.
    private var lengthRows: [(x: Int, widths: [Int])] {
        [(3, [556, 222, 556, 556, 278, 266, 556, 278, 664, 278, 322, 546, 278, 501, 556]),
         (75, [275, 556, 222, 500, 278, 222, 500, 278, 556, 278, 222, 222, 556,
               556, 278, 266, 556, 278, 500, 560, 556, 556, 556, 500, 556])]
    }

    private func lengthControl(_ data: Data) throws -> Data {
        var xml = String(decoding: data, as: UTF8.self)
        for row in lengthRows {
            let natural = Double(row.widths.reduce(0, +)) * 0.008
            let gap = (65 - natural) / Double(row.widths.count - 1)
            let offsets = String(repeating: " " + String(gap), count: row.widths.count - 1)
            let origin = "x=\"\(row.x)\" y=\"30\""
            for mode in ["", "spacing", "spacingAndGlyphs"] {
                let suffix = mode.isEmpty ? "" : " lengthAdjust=\"\(mode)\""
                let range = try XCTUnwrap(xml.range(of: origin + " textLength=\"65\"" + suffix + ">"))
                let control = mode == "spacingAndGlyphs"
                    ? "x=\"0\" y=\"30\" transform=\"translate(\(row.x) 0) scale(\(65 / natural) 1)\">"
                    : origin + " dx=\"0\(offsets)\">"
                xml.replaceSubrange(range, with: control)
            }
        }
        return Data(xml.utf8)
    }

    private func positioningControl(_ data: Data, name: String, suite: W3CSelection) throws -> Data? {
        switch name {
        case "pservers-grad-08-b.svg":
            // Expand the pinned Blocky font directly into user-space polygons.
            // Neither text layout nor a glyph transform scales the 3-unit pen.
            let font = try String(contentsOf: suite.root.appendingPathComponent("resources/Blocky.svg"),
                                  encoding: .utf8)
            var xml = String(decoding: data, as: UTF8.self)
            for (line, em, baseline, paint) in [
                ("Gradient on fill", 68, 70, ##"fill="url(#Gradient)""##),
                ("Gradient on stroke", 55, 160, ##"fill="none" stroke="url(#Gradient)" stroke-width="3""##)
            ] {
                var pen = 20000, paths = ""
                for character in line {
                    let glyph = try XCTUnwrap(font.split(separator: "\n").first {
                        $0.contains("<glyph unicode=\"\(character)\"")
                    })
                    func attribute(_ key: String) -> String? {
                        guard let start = glyph.range(of: " \(key)=\"") else { return nil }
                        return String(glyph[start.upperBound...].prefix { $0 != "\"" })
                    }
                    if character != " " {
                        var d = "", horizontal = true
                        var input = try XCTUnwrap(attribute("d"))[...]
                        while let token = input.first {
                            if token.isNumber {
                                let digits = input.prefix { $0.isNumber }
                                let units = try XCTUnwrap(Int(digits)) * em
                                let value = horizontal ? pen + units : baseline * 1000 - units
                                d += " \(Double(value) / 1000)"
                                horizontal.toggle()
                                input = input.dropFirst(digits.count)
                            } else {
                                input.removeFirst()
                                if token == " " { continue }
                                XCTAssertTrue("MLHVZ".contains(token))
                                horizontal = token != "V"
                                d.append(token)
                            }
                        }
                        paths += "<path \(paint) d=\"\(d)\"/>"
                    }
                    pen += try XCTUnwrap(attribute("horiz-adv-x").flatMap(Int.init)) * em
                }
                let end = try XCTUnwrap(xml.range(of: ">\(line)</text>"))
                let begin = try XCTUnwrap(xml[..<end.lowerBound].range(of: "<text ", options: .backwards))
                xml.replaceSubrange(begin.lowerBound..<end.upperBound, with: paths)
            }
            return Data(xml.utf8)
        case "text-text-11-t.svg":
            var xml = String(decoding: data, as: UTF8.self)
            // Multiply the four authored transforms analytically. The fan
            // remains in the full-page comparison as an unchanged control.
            for (source, matrix) in [
                ("rotate(90) translate(120 -100)", "0 1 -1 0 100 120"),
                ("rotate(-90) translate(-120 140)", "0 -1 1 0 140 120"),
                ("rotate(180) translate(-120 -250)", "-1 0 0 -1 120 250"),
                ("rotate(360) translate(120 230)", "1 0 0 1 120 230")
            ] {
                XCTAssertTrue(xml.contains(source))
                xml = xml.replacingOccurrences(of: source, with: "matrix(\(matrix))")
            }
            return Data(xml.utf8)
        case "text-intro-02-b.svg", "text-intro-05-t.svg", "text-intro-09-b.svg":
            // Anchor at the midpoint using the fixed test fonts' advance sums.
            // Keep the same direction and shaping for both renderings.
            var xml = String(decoding: data, as: UTF8.self)
            let arabic = name == "text-intro-05-t.svg"
            // Forced RTL changes the Latin pair advances on the second row.
            // Heb.svg: 56 scalar advances sum to 53188 font units in either order.
            let hebrew = 53188.0 * 18 / 2048
            var widths = name == "text-intro-02-b.svg" ? (424.765125, 423.517078125) : (hebrew, hebrew)
            if name == "text-intro-02-b.svg", suite.localFaces?.contains("Arial Unicode.ttf") == true {
                let phrase = "Text \"אני יכול לאכול זכוכית וזה לא מזיק לי\" is in Hebrew"
                let input = try TextIndexMap(phrase).range(0..<phrase.unicodeScalars.count, in: .unicodeScalar)
                let fonts = try HBFonts(files: suite.fonts)
                let request = try FontRequest(descriptor: FontDescriptor(families: ["Arial Unicode MS"]),
                    size: 18, style: .normal, language: nil, script: nil,
                    features: FontFeatures([:]), orientation: .horizontal)
                func width(_ override: Bool) throws -> Double {
                    try fonts.shape(input, request: request, direction: .rightToLeft, overrideDirection: override)
                        .runs.flatMap(\.glyphs).reduce(0.0) { $0 + $1.advance.x }
                }
                widths = (try width(true), try width(false))
            }
            let rows = arabic ? [80, 160, 240] : [180, 280]
            for y in rows {
                let advance = y == 160 ? 417.287109375 : 347.7392578125
                let width = y == 180 ? widths.0 : widths.1
                let middle = arabic ? 460 - advance / 2 : 10 + width / 2
                let prefix = #"<text x="\#(arabic ? 460 : 10)" y="\#(y)""#
                let start = try XCTUnwrap(xml.range(of: prefix))
                let end = try XCTUnwrap(xml[start.upperBound...].firstIndex(of: ">"))
                let anchor = arabic ? "start" : "end"
                let tag = xml[start.lowerBound..<end]
                    .replacingOccurrences(of: prefix, with: #"<text x="\#(middle)" y="\#(y)""#)
                    .replacingOccurrences(of: #"text-anchor="\#(anchor)""#, with: #"text-anchor="middle""#)
                XCTAssertTrue(tag.contains(#"text-anchor="middle""#))
                xml.replaceSubrange(start.lowerBound..<end, with: tag)
            }
            return Data(xml.utf8)
        case "text-fonts-01-t.svg":
            // Derive the same 24-unit size from the outer group instead.
            var xml = String(decoding: data, as: UTF8.self)
            for (original, replacement) in [("18", "12"), ("24", "2em")] {
                let range = try XCTUnwrap(xml.range(of: #"font-size="\#(original)""#))
                xml.replaceSubrange(range, with: #"font-size="\#(replacement)""#)
            }
            return Data(xml.utf8)
        case "text-fonts-02-t.svg", "text-fonts-203-t.svg":
            var xml = String(decoding: data, as: UTF8.self)
            for (relative, absolute) in [("bolder", "700"), ("lighter", "400")] {
                let range = try XCTUnwrap(xml.range(of: #"font-weight="\#(relative)""#))
                xml.replaceSubrange(range, with: #"font-weight="\#(absolute)""#)
            }
            return Data(xml.utf8)
        case "text-align-02-b.svg", "text-align-06-b.svg": return try scriptControl(data, name: name)
        case "text-spacing-01-b.svg": return try spacingControl(data)
        case "text-text-03-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            for (x, y) in [(19, 61), (142, 61), (257, 60), (224, 110), (39, 147), (1, 200),
                           (55, 245), (55, 265), (55, 285)] {
                let range = try XCTUnwrap(xml.range(of: #"x="\#(x)" y="\#(y)""#))
                xml.replaceSubrange(range, with: #"x="calc(\#(x + 16)px - 1rem)" y="calc(1rem + \#(y - 16)px)""#)
            }
            return Data(xml.utf8)
        case "text-text-01-b.svg": return try lengthControl(data)
        case "text-path-01-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            let range = try XCTUnwrap(xml.range(of: #"startOffset="33%""#))
            xml.replaceSubrange(range, with: #"startOffset="4.125em""#)
            // Replace the cumulative -12/+12 dy pair with a local normal offset.
            xml = xml.replacingOccurrences(of: #"dy="-12" fill="fuchsia""#, with: #"baseline-shift="12" fill="fuchsia""#)
                .replacingOccurrences(of: #"<tspan dy="12">x</tspan>"#, with: "<tspan>x</tspan>")
            return Data(xml.utf8)
        case "text-path-02-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            for (offset, expression) in [("-240", "calc(-6em - 24px)"), ("60", "calc(2em - 12px)")] {
                let range = try XCTUnwrap(xml.range(of: "startOffset=\"\(offset)\""))
                xml.replaceSubrange(range, with: "startOffset=\"\(expression)\"")
                let span = try XCTUnwrap(xml.range(of: "dx=\"\(offset)\""))
                xml.replaceSubrange(span, with: "dx=\"\(expression)\"")
            }
            return Data(xml.utf8)
        case "text-align-04-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            // The horizontal path starts at -5, so the start offset is
            // 225 - 206.016 rather than the absolute first glyph position.
            for (original, control) in [
                (#"x="220" y="180" text-anchor="middle""#, #"x="136.992" y="180" text-anchor="start""#),
                (#"x="220" y="220" text-anchor="end""#, #"x="136.336" y="220" text-anchor="start""#),
                (##"<tref xlink:href="#tref-internal-reference"/>"##, "end text tref"),
                (#"text-anchor="end" startOffset="100%""#, #"text-anchor="start" startOffset="18.984""#)
            ] {
                let range = try XCTUnwrap(xml.range(of: original))
                xml.replaceSubrange(range, with: control)
            }
            return Data(xml.utf8)
        case "text-align-03-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            for (anchored, absolute) in [
                (#"x="225" y="110" text-anchor="end""#, #"x="-1.32" y="110" text-anchor="start""#),
                (#"x="225" y="160" xml:space="preserve" text-anchor="middle""#,
                 #"x="26.1" y="160" xml:space="preserve" text-anchor="start""#)
            ] {
                let range = try XCTUnwrap(xml.range(of: anchored))
                xml.replaceSubrange(range, with: absolute)
            }
            return Data(xml.utf8)
        case "text-tspan-01-b.svg":
            var xml = String(decoding: data, as: UTF8.self)
            for (relative, absolute) in [
                (#"dx="2em" dy="-10.75""#, #"x="340.62" y="143""#),
                (#"dy="25.5""#, #"x="362.828" y="168.5""#)
            ] {
                let range = try XCTUnwrap(xml.range(of: relative))
                xml.replaceSubrange(range, with: absolute)
            }
            return Data(xml.utf8)
        default: return nil
        }
    }

    private var spacingRows: [(y: Double, label: String, tracking: Double, word: Double)] {
        [(8, "letter-spacing:0", 0, 0), (16, "letter-spacing:-1", -1, 0),
         (24, "letter-spacing:.3", 0.3, 0), (33, "ws:0 - Two Words", 0, 0),
         (41, "ws:-3 - Two Words", 0, -3), (49, "ws:3 - Two Words", 0, 3)]
    }

    // Rebuild the four adjusted rows using relative positions only. Keep
    // the same font and viewport so fallback differences cancel out.
    private func spacingControl(_ data: Data) throws -> Data {
        var xml = String(decoding: data, as: UTF8.self)
        for row in spacingRows where row.tracking != 0 || row.word != 0 {
            let attr = row.tracking == 0 ? "word-spacing" : "letter-spacing"
            let token = String(row.label.split(separator: ":")[1].prefix { $0 != " " })
            let range = try XCTUnwrap(xml.range(of: "\(attr)=\"\(token)\""))
            let shifts = row.label.dropLast().map { String($0 == " " ? row.word : row.tracking) }
            xml.replaceSubrange(range, with: "dx=\"0 \(shifts.joined(separator: " "))\"")
        }
        return Data(xml.utf8)
    }

    private func checkDecorationScene(_ scene: SVGScene) {
        var hits = [Int]()
        for command in scene.commands {
            guard case .path(let path, let paint, _) = command, paint.style?.width == 0.5, path.count >= 2,
                  case .move(let start) = path.first, case .line(let end) = path[1],
                  case .color(let fill) = paint.fill, case .color(let stroke) = paint.stroke else { continue }
            XCTAssertEqual(path.count, 5)
            guard case .close = path.last else { return XCTFail("open decoration") }
            for x in [93, 151, 207, 333] where abs(start.y - 275) < 0.001
                && start.x < Double(x) && end.x > Double(x) {
                hits.append(x)
                XCTAssertEqual(fill.channels, x == 207 ? .init(1, 1, 0, 1) : .init(0, 0, 1, 1))
                XCTAssertEqual(stroke.channels, .init(0, x == 207 ? 136.0 / 255 : 128.0 / 255, 0, 1))
            }
        }
        XCTAssertEqual(hits, [93, 151, 207, 333])
    }

    private func checkDecorationPixels(_ pixels: [UInt8]) {
        // Sample away from glyphs. A 1.2-unit band with a centred 0.5-unit
        // pen covers 0.2 and 0.45 of the second pixel row respectively.
        for (x, y) in [(143, 206), (93, 276), (151, 276), (207, 276), (333, 276)] {
            let green = x == 207 ? 136.0 : 128.0
            let f = 255.0 * 0.2 * (1 - 0.45)
            let expected = [x == 207 ? f : 0, green * 0.45 + (x == 207 ? f : 0),
                            x == 207 ? 0 : f, 255 * 0.45 + f]
            for c in 0..<4 {
                let value = Int(pixels[(480 * y + x) * 4 + c])
                XCTAssertLessThanOrEqual(abs(value - Int(expected[c].rounded())), 1, "band \(x),\(y) c\(c) = \(value)")
            }
        }
    }

    private func checkTextOpacityScene(_ scene: SVGScene) throws {
        var groups = [Double](), rows = Set<Int>()
        for command in scene.commands {
            switch command {
            case .beginGroup(let group): groups.append(group.opacity)
            case .endGroup: _ = try XCTUnwrap(groups.popLast())
            case .glyphs(let layout, let paint):
                for run in layout.text.runs where run.fontSize == 64 {
                    let origin = map(run.runToUser, try XCTUnwrap(run.glyphs.first).position)
                    let row = Int(origin.y / 60)
                    XCTAssertEqual(origin.y, Double(row * 60))
                    rows.insert(row)
                    guard case .color(let fill) = paint.fill, case .color(let stroke) = paint.stroke else {
                        return XCTFail("missing solid text paints")
                    }
                    XCTAssertEqual(fill.channels, SIMD4<Double>(0, 0, 1, row == 2 ? 0.5 : 1))
                    XCTAssertEqual(stroke.channels, SIMD4<Double>(1, 0, 1, row == 3 ? 0.5 : 1))
                    XCTAssertEqual(paint.style?.width, 2)
                    XCTAssertEqual(groups.reduce(1.0, *), row == 4 ? 0.5 : 1)
                }
            default: break
            }
        }
        XCTAssertEqual(rows, [1, 2, 3, 4])
        XCTAssertTrue(groups.isEmpty)
    }

    // Isolate glyph coverage from paint opacity. Recompose in premultiplied
    // space, including any overlap between descenders and the following row.
    private func checkTextOpacityPixels(_ pixels: [UInt8], scene: SVGScene, text: SVGHarfBuzzProvider,
                                        renderer: MVGRenderer) async throws {
        let labels = ["Normal Text", "Fill opacity", "Stroke opacity", "Opacity"]
        var red = [Double](repeating: 0, count: 480 * 360)
        var alpha = red
        var origins = [[Double]](repeating: [], count: labels.count)
        for command in scene.commands {
            guard case .glyphs(let layout, _) = command else { continue }
            for run in layout.text.runs where run.fontSize == 64 {
                for glyph in run.glyphs {
                    let point = map(run.runToUser, glyph.position)
                    let row = Int(point.y / 60) - 1
                    guard origins.indices.contains(row) else { return XCTFail("unexpected baseline") }
                    origins[row].append(point.x)
                }
            }
        }
        for (row, label) in labels.enumerated() {
            XCTAssertEqual(origins[row].count, label.count)
            var rowAlpha = [Double](repeating: 0, count: alpha.count)
            var rowRed = rowAlpha
            // Amiri's t and y strokes intersect. Combining their opaque masks
            // before applying stroke-opacity would lose that second coverage.
            for (x, letter) in zip(origins[row], label) where letter != " " {
                for stroke in [false, true] {
                    let attr = stroke ? #"fill="none" stroke="white" stroke-width="2""# : #"fill="white""#
                    let xml = """
                    <svg version="1.1" width="480" height="360">
                      <text x="\(x)" y="\((row + 1) * 60)" font-family="Verdana" font-size="64" \(attr)>\(letter)</text>
                    </svg>
                    """
                    let control = try SVGDocument(data: Data(xml.utf8), source: "opacity.svg", limits: SVGLimits())
                        .scene(viewport: .init(width: 480, height: 360), resources: [:], text: text, preferredLanguages: ["en"])
                    var stage = "control"
                    let mask = try await metalPixels(control, width: 480, height: 360, renderer: renderer, stage: &stage)
                    let opacity = row == (stroke ? 2 : 1) ? 0.5 : 1.0
                    for i in alpha.indices where mask[4 * i + 3] != 0 {
                        let a = Double(mask[4 * i + 3]) / 255 * opacity
                        rowRed[i] = (stroke ? a : 0) + rowRed[i] * (1 - a)
                        rowAlpha[i] = a + rowAlpha[i] * (1 - a)
                    }
                }
            }
            let group = row == 3 ? 0.5 : 1.0
            for i in alpha.indices {
                let a = rowAlpha[i] * group
                red[i] = rowRed[i] * group + red[i] * (1 - a)
                alpha[i] = a + alpha[i] * (1 - a)
            }
        }
        var peaks = [0, 0, 0, 0]
        for y in 3..<290 {
            for x in 3..<477 {
                let i = y * 480 + x
                let expected = [red[i], 0, alpha[i], alpha[i]]
                for c in 0..<4 {
                    let delta = abs(Int(pixels[4 * i + c]) - Int((expected[c] * 255).rounded()))
                    if delta > peaks[c] && delta > 1 {
                        print("W3C opacity mismatch", x, y, c, pixels[4 * i + c], expected[c] * 255)
                    }
                    peaks[c] = max(peaks[c], delta)
                }
            }
        }
        print("W3C opacity RGBA peak \(peaks)")
        XCTAssertLessThanOrEqual(peaks.max() ?? 255, 1)
    }

    private func w3cInputs() throws -> (W3CSelection, [String: SVGResource], SVGHarfBuzzProvider) {
        guard let path = ProcessInfo.processInfo.environment["MVG_W3C_MANIFEST"] else {
            throw XCTSkip("External W3C suite requires Tests/run-w3c-svg.py")
        }
        let suite = try JSONDecoder().decode(W3CSelection.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let resources = try Dictionary(uniqueKeysWithValues: suite.resources.map { name in
            (name, SVGResource(bytes: try Data(contentsOf: suite.root.appendingPathComponent(name)), revision: "20110816"))
        })
        let text = try SVGHarfBuzzProvider(fontFiles: suite.fonts, genericFamilies: [
            "serif": "Noto Serif", "sans-serif": "Noto Sans", "monospace": "Noto Mono", "system-ui": "Noto Sans"
        ])
        return (suite, resources, text)
    }

    // Independent CPU gate. No PNG read, SVGRecorder or Metal device.
    func testW3CScenes() throws {
        let (suite, resources, text) = try w3cInputs()
        for name in suite.cases {
            let source = "svg/" + name
            let scene: SVGScene
            do {
                let data = try Data(contentsOf: suite.root.appendingPathComponent(source))
                let document = try SVGDocument(data: data, source: source, limits: SVGLimits(), defaultSVG11: true)
                let trace = FontTrace()
                scene = try SVGFontTrace.$observer.withValue({ try trace.append($0, $1, $2) }) {
                    try document.scene(viewport: .init(width: 480, height: 360),
                        resources: resources, text: text, preferredLanguages: ["en"])
                }
                try trace.write(to: suite.root.deletingLastPathComponent()
                    .appendingPathComponent("font-trace").appendingPathComponent(name + ".json"))
            } catch {
                XCTFail("SVG scene \(name) failed: \(error)")
                continue
            }
            XCTAssertFalse(scene.commands.isEmpty, name)
            if markCases.contains(name) { _ = try markReference(scene, name: name) }
            if name == "text-deco-01-b.svg" { checkDecorationScene(scene) }
            if name == "text-text-08-b.svg" { try checkTextOpacityScene(scene) }
            if name.hasPrefix("text-") { try checkW3CText(scene, name: name, suite: suite) }
            if name == "shapes-polyline-02-t.svg" || name == "shapes-polygon-02-t.svg" {
                // Each fixture supplies its own six equivalent M/L paths.
                func outlines(width: Double) -> [[PathElement2D]] {
                    scene.commands.compactMap { command in
                        guard case let .path(path, paint, _) = command, paint.style?.width == width else { return nil }
                        return path
                    }
                }
                let shapes = outlines(width: 8)
                XCTAssertEqual(shapes.count, 6, name)
                XCTAssertEqual(shapes, outlines(width: 3), name)
            }
            if name == "struct-cond-03-t.svg" {
                // This static renderer supports BasicText but does not implement the SVG DOM.
                let fills = scene.commands.compactMap { command -> SIMD4<Double>? in
                    guard case let .path(_, paint, _) = command, case .color(let c) = paint.fill else { return nil }
                    return c.channels
                }
                XCTAssertEqual(Array(fills.prefix(2)), [SIMD4(0, 1, 0, 1), SIMD4(0, 1, 0, 1)], "SVG switch branches")
            }
            if name == "paths-data-19-f.svg" { checkW3CLineScene(scene) }
            if name == "styling-css-04-f.svg" { checkW3CSelectorScene(scene) }
            print("W3C_SCENE " + name)
        }
    }

    func testW3CStaticImages() async throws {
        let (suite, resources, text) = try w3cInputs()
        let renderer = try MVGRenderer()
        for name in suite.cases {
            try Task.checkCancellation()
            let source = "svg/" + name
            let data = try Data(contentsOf: suite.root.appendingPathComponent(source))
            let png = suite.root.appendingPathComponent("png/" + name).deletingPathExtension().appendingPathExtension("png")
            let image = try referenceImage(Data(contentsOf: png))
            let w = image.width, h = image.height
            let reference = try bitmap(w, h)
            reference.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            reference.flush()
            var stage = "parse"
            let scene: SVGScene
            let document: SVGDocument
            do {
                document = try SVGDocument(data: data, source: source, limits: SVGLimits(), defaultSVG11: true)
                stage = "scene"
                scene = try document.scene(viewport: .init(width: Double(w), height: Double(h)),
                    resources: resources, text: text, preferredLanguages: ["en"])
            } catch {
                try Task.checkCancellation()
                try w3cResult(Result(name: name, backend: "metal", status: stage, detail: String(describing: error)))
                continue
            }
            // Localize differences near text without masking any acceptance pixels.
            var nearText = [Bool](repeating: false, count: w * h)
            stage = "render"
            let bytes: [UInt8]
            do {
                bytes = try await metalPixels(scene, width: w, height: h, renderer: renderer, stage: &stage)
            } catch {
                try Task.checkCancellation()
                try w3cResult(Result(name: name, backend: "metal", status: stage, detail: String(describing: error)))
                continue
            }
            if markCases.contains(name) {
                guard w == 480, h == 360 else { return XCTFail("Unexpected mark fixture dimensions") }
                try await checkMarkPixels(bytes, scene: scene, name: name, renderer: renderer)
            }
            if name == "text-deco-01-b.svg" { checkDecorationPixels(bytes) }
            if name == "text-text-08-b.svg" {
                try await checkTextOpacityPixels(bytes, scene: scene, text: text, renderer: renderer)
            }
            if name == "text-intro-01-t.svg" { print("W3C_LANGUAGE_LINES 7") }
            if name == "pservers-grad-11-b.svg" {
                let control = """
                <svg xmlns="http://www.w3.org/2000/svg" version="1.1" viewBox="0 0 480 360">
                  <text font-family="Arial" font-size="50" fill="white" x="10" y="210">Gradient on text fill</text>
                  <text font-family="Arial" font-size="45" fill="none" stroke="white" stroke-width="2"
                        x="10" y="270">Gradient on text stroke</text>
                </svg>
                """
                let page = try SVGDocument(data: Data(control.utf8), source: source, limits: SVGLimits(), defaultSVG11: true)
                    .scene(viewport: .init(width: 480, height: 360), resources: resources,
                           text: text, preferredLanguages: ["en"])
                let mask = try await metalPixels(page, width: w, height: h, renderer: renderer, stage: &stage)
                checkRadialText(bytes, mask: mask)
            }
            if let xml = try positioningControl(data, name: name, suite: suite) {
                let control = try SVGDocument(data: xml, source: source, limits: SVGLimits(), defaultSVG11: true)
                    .scene(viewport: .init(width: Double(w), height: Double(h)), resources: resources,
                           text: text, preferredLanguages: ["en"])
                let expected = try await metalPixels(control, width: w, height: h, renderer: renderer, stage: &stage)
                let count = zip(bytes, expected).filter { $0 != $1 }.count
                XCTAssertEqual(count, 0, name)
            }
            if name == "text-intro-03-b.svg", suite.localFaces?.contains("Arial Unicode.ttf") == true {
                // Extend both viewport and viewBox so the scale stays exactly one.
                let xml = String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: "0 0 480 360", with: "0 0 480 420")
                let tall = try SVGDocument(data: Data(xml.utf8), source: source, limits: SVGLimits(), defaultSVG11: true)
                    .scene(viewport: .init(width: 480, height: 420), resources: resources, text: text, preferredLanguages: ["en"])
                let expanded = try await metalPixels(tall, width: 480, height: 420, renderer: renderer, stage: &stage)
                XCTAssertTrue(expanded.prefix(bytes.count).elementsEqual(bytes))
                XCTAssertTrue((360..<400).contains { y in
                    (220..<240).contains { x in expanded[(480 * y + x) * 4 + 3] != 0 }
                })
            }
            let replay: (Int, Int, Int)?
            switch name {
            case "text-intro-03-b.svg": replay = (207, 270, 189)
            case "text-path-01-b.svg": replay = (7, 67, 146)
            case "text-spacing-01-b.svg": replay = (19, 216, 427)
            case "filters-blend-01-b.svg": replay = (113, 17, 311)
            case "coords-viewattr-03-b.svg": replay = (350, 185, 90)
            case "painting-marker-03-f.svg": replay = (55, 205, 370)
            case "painting-render-01-b.svg": replay = (35, 214, 312)
            case "pservers-grad-13-b.svg": replay = (13, 153, 447)
            case "styling-inherit-01-b.svg": replay = (33, 103, 192)
            case "pservers-grad-11-b.svg": replay = (13, 43, 429)
            case "pservers-grad-06-b.svg": replay = (127, 93, 189)
            default: replay = nil
            }
            var regions = name == "pservers-grad-08-b.svg" ? [(13, 23, 441), (13, 165, 441)] : [replay].compactMap { $0 }
            if name == "filters-displace-01-f.svg" {
                for top in [15, 200] { regions += [(301, top, 128), (301, top + 38, 128)] }
            }
            if ["struct-image-13-f.svg", "struct-image-14-f.svg", "struct-image-15-f.svg"].contains(name) {
                regions += [(11, 23, w - 11), (11, 119, w - 11)]
            }
            if name == "filters-morph-01-f.svg" {
                regions += [(73, 153, 31), (327, 151, 31)]
                for x in [135, 390] { regions += [(x, 59, 44), (x, 199, 44)] }
            }
            if name == "filters-light-02-f.svg" {
                regions += [(31, 147, 439), (37, 162, 438)]
            }
            if name == "filters-turb-01-f.svg" {
                regions += [(17, 16, 419), (19, 173, 413)]
            }
            if name == "masking-path-04-b.svg" {
                regions += [(23, 13, 422), (23, 77, 422), (15, 181, 423), (15, 223, 423)]
            }
            if name == "painting-render-02-b.svg" { regions += [(85, 113, 310), (89, 217, 307)] }
            if name == "painting-render-01-b.svg" { regions += [(35, 61, 312), (35, 141, 312)] }
            if name == "pservers-grad-11-b.svg" { regions += [(5, 167, 469), (5, 211, 469)] }
            for (left, top, width) in regions {
                let pitch = width * 4
                let compiled = try await renderer.compile(SVGRecorder.record(scene))
                let request = try RenderRequest(pageToPixels: .identity,
                    region: .init(x: left, y: top, width: width, height: 90))
                let tile = try await renderer.render(compiled, request: request)
                var crop = [UInt8](repeating: 0, count: 90 * pitch)
                crop.withUnsafeMutableBytes {
                    tile.texture.getBytes($0.baseAddress!, bytesPerRow: pitch,
                                          from: MTLRegionMake2D(0, 0, width, 90), mipmapLevel: 0)
                }
                for i in stride(from: 0, to: crop.count, by: 4) { crop.swapAt(i, i + 2) }
                for y in 0..<90 {
                    let start = ((top + y) * w + left) * 4
                    XCTAssertTrue(crop[(y * pitch)..<((y + 1) * pitch)].elementsEqual(bytes[start..<(start + pitch)]), "crop row \(y)")
                }
            }
            checkW3CGeometry(name, bytes)
            if name == "filters-composite-02-b.svg" { checkW3CPorterDuff(bytes) }
            if name == "filters-blend-01-b.svg" {
                try checkBlendBackground(data, pixels: bytes)
                checkW3CBlend(bytes)
            }
            if name == "filters-overview-01-b.svg" { checkW3CPaintBlur(bytes) }
            if name == "filters-composite-03-f.svg" { checkW3CArithmetic(bytes) }
            if name == "filters-color-01-b.svg" { checkW3CColorMatrix(bytes) }
            if name == "filters-comptran-01-b.svg" { checkW3CTransfer(bytes) }
            if name == "paths-data-19-f.svg" { checkW3CStrokeWidths(bytes) }
            if name == "masking-path-07-b.svg" { checkW3CClipUnion(bytes) }
            if name == "styling-css-04-f.svg" { checkW3CSelectorPixels(bytes) }
            if name == "struct-cond-03-t.svg" {
                guard bytes.count == 480 * 360 * 4 else { return XCTFail("unexpected switch size") }
                for y in [50, 190] {
                    let i = (y * 480 + 60) * 4
                    XCTAssertEqual(Array(bytes[i..<(i + 4)]), [0, 255, 0, 255], "Metal switch branch")
                }
            }
            if name == "painting-stroke-06-t.svg" { checkW3CDashCoverage(bytes) }
            if name == "filters-light-02-f.svg" { try await checkW3CDistantLights(bytes, renderer: renderer) }
            if name == "filters-turb-01-f.svg" { checkW3CTurbulenceOctaves(bytes) }
            if name == "filters-turb-02-f.svg" { checkW3CTurbulenceSeeds(bytes) }
            if name == "filters-morph-01-f.svg" { checkW3CMorphology(bytes) }
            if name == "masking-path-04-b.svg" {
                try checkW3CClipImage(bytes, resources: resources)
                try await checkClipKerning(data, original: bytes, reference: reference, resources: resources,
                                           text: text, renderer: renderer)
            }
            if name == "filters-displace-01-f.svg" {
                try checkW3CDisplacement(bytes, resources: resources)
            }
            do {
                let hidden = try document.scene(
                    viewport: .init(width: Double(w), height: Double(h)),
                    sheets: [.init("text { display: none !important }", source: "diagnostic.css")],
                    resources: resources, text: text, preferredLanguages: ["en"])
                let control = try await metalPixels(hidden, width: w, height: h, renderer: renderer, stage: &stage)
                for p in nearText.indices {
                    let i = p * 4
                    guard bytes[i..<(i + 4)] != control[i..<(i + 4)] else { continue }
                    let x = p % w, y = p / w
                    for row in max(0, y - 4)...min(h - 1, y + 4) {
                        for col in max(0, x - 4)...min(w - 1, x + 4) {
                            nearText[row * w + col] = true
                        }
                    }
                }
            }
            let result = try compare(bytes, reference: reference, name: name, backend: "metal", filterAlphaProbes: [])
            let pixels = reference.data!.assumingMemoryBound(to: UInt8.self)
            if name.hasPrefix("text-") || suite.reviewCases?.contains(name) == true {
                let output = suite.root.deletingLastPathComponent().appendingPathComponent("font-trace")
                try Data(bytes).write(to: output.appendingPathComponent(name + ".rgba"))
            }
            if let directory = ProcessInfo.processInfo.environment["MVG_W3C_PIXELS"] {
                let root = URL(fileURLWithPath: directory, isDirectory: true)
                let stem = URL(fileURLWithPath: name).lastPathComponent
                try Data(bytes).write(to: root.appendingPathComponent(stem + ".metal.rgba"))
                try Data(bytes: pixels, count: bytes.count).write(to: root.appendingPathComponent(stem + ".reference.rgba"))
                try Data(nearText.map { $0 ? 1 : 0 }).write(to: root.appendingPathComponent(stem + ".near"))
            }
            var alpha = 0, body = 0, near = 0, total = 0
            for p in nearText.indices {
                let i = p * 4
                if (i..<(i + 4)).contains(where: { abs(Int(bytes[$0]) - Int(pixels[$0])) > 32 }) {
                    total += 1
                    if nearText[p] { near += 1 }
                }
            }
            let end = w * (h * 300 / 360) * 4
            for i in bytes.indices {
                let delta = abs(Int(bytes[i]) - Int(pixels[i]))
                if i % 4 == 3 { alpha += delta }
                if i < end { body += delta }
            }
            var diagnostics = ["alphaMean": Double(alpha) / Double(w * h), "upperMean": Double(body) / Double(end)]
            if let url = suite.browserReferences?[name] {
                let browser = try referenceImage(Data(contentsOf: url))
                guard browser.width == w, browser.height == h else { return XCTFail("Unexpected WebKit viewport") }
                let canvas = try bitmap(w, h)
                canvas.draw(browser, in: CGRect(x: 0, y: 0, width: w, height: h))
                canvas.flush()
                let check = try compare(bytes, reference: canvas, name: name, backend: "metal", filterAlphaProbes: [])
                diagnostics["webkitMean"] = check.mean
                diagnostics["webkitOutliers"] = check.outliers
                diagnostics["webkitMatch"] = check.status == "match" ? 1 : 0
            }
            if total > 0 { diagnostics["outlierShareNearText"] = Double(near) / Double(total) }
            try w3cResult(result, diagnostics: diagnostics)
            await renderer.trim()
        }
    }
}

// WPT reftests use live SVG references, not the SVG 1.1 PNG fixtures.
// Both documents go through the same recorder and unmodified Metal readback.
extension ResvgSuiteTests {
    private struct WPTJob: Decodable {
        let source: URL
        let resources: [String]?
        let ahem: URL?
        let greenPNG: URL?
        let bitmap: Bool?
        let textFont: URL?
        let fallbackFonts: [URL]?
        let naturalSize: Bool?
        let width: Int
        let height: Int
    }

    func testWPTStaticSVG() async throws {
        guard let path = ProcessInfo.processInfo.environment["MVG_WPT_MANIFEST"] else {
            throw XCTSkip("Run Tests/run-wpt-svg.py with the pinned WPT checkout")
        }
        let manifest = URL(fileURLWithPath: path)
        let jobs = try JSONDecoder().decode([WPTJob].self, from: Data(contentsOf: manifest))
        XCTAssertFalse(jobs.isEmpty)
        let renderer = try MVGRenderer()
        let decoder = SVGHarfBuzzProvider()
        var textFonts: [[URL]: SVGHarfBuzzProvider] = [:]
        func faces(_ job: WPTJob) -> [URL] {
            job.textFont.map { [$0] + (job.fallbackFonts ?? []) } ?? []
        }
        let allowed = ["Arial.ttf", "Courier New.ttf", "FreeSans.ttf", "PingFang.ttc", "ヒラギノ角ゴシック W3.ttc"]
        for files in Set(jobs.map(faces)) where !files.isEmpty {
            guard files.count <= 3, files.allSatisfy({ $0.isFileURL && allowed.contains($0.lastPathComponent) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            textFonts[files] = try SVGHarfBuzzProvider(fontFiles: files)
        }
        let files = Set(jobs.compactMap(\.ahem))
        guard files.count <= 1, files.allSatisfy(\.isFileURL) else { throw CocoaError(.fileReadCorruptFile) }
        let ahem = try files.first.map { try SVGHarfBuzzProvider(fontFiles: [$0]) }
        if let ahem {
            // Ahem X fills one em, with 80% above and 20% below the baseline.
            let probe = """
            <svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
              <text x="5" y="24" font-family="Ahem" font-size="20" fill="cyan" fill-opacity=".8">X X</text>
            </svg>
            """
            let scene = try SVGDocument(data: Data(probe.utf8), source: "ahem.svg", limits: SVGLimits()).scene(text: ahem)
            var stage = "record"
            let pixels = try await metalPixels(scene, width: 80, height: 40, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 80 * 40 * 4)
            for y in 8..<28 {
                for x in 5..<65 where !(25..<45).contains(x) {
                    let i = (80 * y + x) * 4
                    expected[i + 1] = 204
                    expected[i + 2] = 204
                    expected[i + 3] = 204
                }
            }
            XCTAssertTrue(pixels.elementsEqual(expected), "Ahem advance, baseline and premultiplied RGBA")
        }
        for (index, job) in jobs.enumerated() {
            try Task.checkCancellation()
            guard job.source.isFileURL, (1...2048).contains(job.width), (1...2048).contains(job.height) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let output = manifest.deletingLastPathComponent().appendingPathComponent(String(index))
            let data = try Data(contentsOf: job.source)
            var stage = "parse"
            let bytes: [UInt8]
            do {
                let document = try SVGDocument(data: data, source: job.source.lastPathComponent, limits: SVGLimits())
                let directory = job.source.deletingLastPathComponent()
                var resources = [String: SVGResource]()
                if let file = job.greenPNG {
                    guard file.isFileURL, file.lastPathComponent == "green-256x256.png" else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    resources["/images/green-256x256.png"] = SVGResource(bytes: try Data(contentsOf: file), revision: "wpt")
                }
                for name in job.resources ?? [] {
                    let file = directory.appendingPathComponent(name).resolvingSymlinksInPath()
                    guard name.hasSuffix(".svg"), file.path == directory.resolvingSymlinksInPath().path + "/" + name,
                          !name.split(separator: "/").contains("..") else { throw CocoaError(.fileReadCorruptFile) }
                    resources[name] = SVGResource(bytes: try Data(contentsOf: file), revision: "wpt")
                }
                stage = "scene"
                let provider = textFonts[faces(job)] ?? (job.bitmap == true ? decoder : (job.ahem == nil ? nil : ahem))
                let natural = job.naturalSize == true
                let scene = try document.scene(viewport: natural ? nil : .init(width: Double(job.width), height: Double(job.height)),
                                               resources: resources, text: provider, preferredLanguages: ["en"])
                bytes = try await metalPixels(scene, width: job.width, height: job.height,
                                              renderer: renderer, stage: &stage, naturalSize: natural)
            } catch {
                try Task.checkCancellation()
                try "\(stage)\n\(error)".write(to: output.appendingPathExtension("error"),
                                               atomically: true, encoding: .utf8)
                await renderer.trim()
                continue
            }
            try Data(bytes).write(to: output.appendingPathExtension("rgba"))
            await renderer.trim()
        }
    }
}

extension ResvgSuiteTests {
    func testCSSColor4FillPixels() async throws {
        // Each row independently encodes the same unquantized sRGB color.
        // The expected bytes come from the primary chromaticities, not a rendered reference.
        let colors = [
            "lab(54.9182952 -34.7227492 6.3628745)",
            "lch(54.9182952 35.3009275 169.6158723)",
            "color(a98-rgb 0.3616266 0.5722774 0.4687185)",
            "color(prophoto-rgb 0.3353498 0.4775274 0.4028578)",
            "color(rec2020 0.4203502 0.5829114 0.5022449)",
            "color(xyz 0.1515153 0.2298175 0.2108785)",
            "color(xyz-d50 0.1534665 0.2285077 0.1606136)",
            "color(xyz-d65 0.1515153 0.2298175 0.2108785)"
        ]
        let samples: [(String, [UInt8])] = [
            ("", [51, 147, 119, 255]), (" / 40%", [20, 59, 48, 102]),
            (" / .8", [40, 118, 95, 204]), (" / 0", [0, 0, 0, 0])
        ]
        let width = samples.count * 2, height = colors.count
        var rules = "", body = "", expected = [UInt8]()
        for (y, color) in colors.enumerated() {
            for (i, sample) in samples.enumerated() {
                let paint = color.dropLast() + sample.0 + ")"
                let id = "c\(y)-\(i)"
                rules += "#\(id) { fill: \(paint); }"
                body += "<rect x='\(2*i)' y='\(y)' width='1' height='1' fill='\(paint)'/>"
                body += "<rect x='\(2*i+1)' y='\(y)' width='1' height='1' id='\(id)'/>"
                expected += sample.1 + sample.1
            }
        }
        let xml = "<svg xmlns='http://www.w3.org/2000/svg' width='\(width)' height='\(height)'>" +
            "<style>\(rules)</style>\(body)</svg>"
        let scene = try SVGDocument(data: Data(xml.utf8), source: "colors.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: width, height: height,
                                           renderer: MVGRenderer(), stage: &stage)
        for (y, color) in colors.enumerated() {
            let row = (y * width * 4)..<((y + 1) * width * 4)
            XCTAssertEqual(Array(pixels[row]), Array(expected[row]), color)
        }
    }
}

extension ResvgSuiteTests {
    func testMarkerViewportCoverageOnce() async throws {
        let renderer = try MVGRenderer()
        func draw(_ body: String) async throws -> [UInt8] {
            let xml = "<svg width='48' height='32'>\(body)</svg>"
            let doc = try SVGDocument(data: Data(xml.utf8), source: "marker.svg", limits: SVGLimits())
            var stage = "record"
            return try await metalPixels(doc.scene(), width: 48, height: 32, renderer: renderer, stage: &stage)
        }
        // 8x8 viewport at (4.25, 3.5), with a larger rectangle sharing
        // two of its edges. Fractional coverage applies once on all sides.
        let pixels = try await draw("""
        <marker id="m" markerWidth="8" markerHeight="8" markerUnits="userSpaceOnUse">
          <rect width="12" height="12" fill="blue"/>
        </marker>
        <path d="M4.25 3.5H30" marker-start="url(#m)"/>
        """)
        var expected = [UInt8](repeating: 0, count: 48 * 32 * 4)
        for y in 3...11 {
            for x in 4...12 {
                let dx = x == 4 ? 0.75 : x == 12 ? 0.25 : 1
                let dy = y == 3 || y == 11 ? 0.5 : 1
                let i = (y * 48 + x) * 4
                expected[i + 2] = UInt8((255 * dx * dy).rounded())
                expected[i + 3] = expected[i + 2]
            }
        }
        XCTAssertEqual(pixels, expected)
        let rotated = try await draw("""
        <marker id="m" markerWidth="16" markerHeight="16" viewBox="-5 -5 10 10" orient="auto">
          <path d="M0 -5L5 5H-5Z" fill="blue"/>
        </marker>
        <path d="M8 16H24V28" fill="none" marker-mid="url(#m)"/>
        """)
        let triangle = try await draw("""
        <path transform="translate(24 16) rotate(45)" d="M0 -8L8 8H-8Z" fill="blue"/>
        """)
        XCTAssertEqual(rotated, triangle)
        XCTAssertEqual(rotated[(16 * 48 + 24) * 4 + 3], 255)
    }

    func testInlineMarkerAndInertUsePixels() async throws {
        let library = """
        <svg xmlns="http://www.w3.org/2000/svg">
          <marker id="m" markerWidth="4" markerHeight="3" refX="1" refY="1">
            <rect width="4" height="3" fill="blue" fill-opacity=".8"/>
          </marker>
          <rect id="blocked" width="48" height="20" fill="red"/>
        </svg>
        """
        let url = "data:image/svg+xml;base64," + Data(library.utf8).base64EncodedString()
        let xml = """
        <svg width="48" height="20">
          <rect y="12" width="48" height="8" fill="lime"/>
          <path d="M4 6H20H36" stroke-width="2" marker-start="url(\(url)#m)"
                marker-mid="url(\(url)#m)" style="marker-end:url(\(url)#m)"/>
          <use href="\(url)#blocked"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "inline.svg", limits: SVGLimits())
        XCTAssertTrue(doc.references.isEmpty)
        let scene = try doc.scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 48, height: 20, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 48 * 20 * 4)
        for y in 0..<20 {
            for x in 0..<48 {
                let i = (48 * y + x) * 4
                if (4..<10).contains(y) && (2..<10).contains(x % 16) {
                    expected[i + 2] = 204
                    expected[i + 3] = 204
                } else if y >= 12 {
                    expected[i + 1] = 255
                    expected[i + 3] = 255
                }
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected), "Inline marker placement, premultiplication and inert use")
    }

    func testExternalSVGPaintPixels() async throws {
        let library = """
        <svg xmlns="http://www.w3.org/2000/svg">
          <linearGradient id="g"><stop stop-color="red"/></linearGradient>
          <pattern id="p" width="1" height="1" viewBox="0 0 1 1">
            <rect width="1" height="1" fill="lime"/>
          </pattern>
          <marker id="m" markerWidth="4" markerHeight="3" refX="1" refY="1">
            <rect width="4" height="3" fill="blue"/>
          </marker>
        </svg>
        """
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="20">
          <linearGradient id="g"><stop stop-color="black"/></linearGradient>
          <rect x="2" y="2" width="10" height="8" fill="url(lib.svg#g) black" fill-opacity=".8"/>
          <rect x="16" y="2" width="10" height="8" fill="url(lib.svg#p) black"/>
          <path d="M34 6h8" stroke-width="2" marker-start="url(lib.svg#m)"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let scene = try doc.scene(resources: ["lib.svg": SVGResource(bytes: Data(library.utf8), revision: "1")])
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 48, height: 20, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 48 * 20 * 4)
        for y in 0..<20 {
            for x in 0..<48 {
                let i = (48 * y + x) * 4
                if (2..<10).contains(y) && (2..<12).contains(x) { expected[i] = 204 }
                // xMidYMid meet fits the square viewBox into 10 by 8 with one clear column on each side.
                if (2..<10).contains(y) && (17..<25).contains(x) { expected[i + 1] = 255 }
                if (4..<10).contains(y) && (32..<40).contains(x) { expected[i + 2] = 255 }
                expected[i + 3] = max(expected[i], expected[i + 1], expected[i + 2])
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected), "External definitions, marker placement and premultiplied RGBA")
    }

    func testNestedSVGViewportPixels() async throws {
        let renderer = try MVGRenderer()
        let rect = "<rect id='ink' width='100' height='100' fill='lime' fill-opacity='.8'/>"
        let target = "<defs><svg id='target' width='20' height='16' style='width:5px;height:5px'>\(rect)</svg></defs>"
        // Expected device-space extents, independent of the SVG viewport mapping.
        let cases: [(String, Range<Int>, Range<Int>)] = [
            ("<style>#s { width:50% !important; height:8px }</style><svg id='s'>\(rect)</svg>", 0..<64, 0..<48),
            ("<svg x='4' y='3' width='50%' height='2em' font-size='8' style='width:min-content;height:stretch'>\(rect)</svg>", 4..<36, 3..<19),
            ("<svg width='0' height='16' style='width:32px'>\(rect)</svg>", 0..<0, 0..<0),
            (target + "<use href='#target'/>", 0..<20, 0..<16),
            (target + "<use href='#target' style='width:50%;height:auto'/>", 0..<32, 0..<16),
            (target + "<use href='#target' height='50%'/>", 0..<20, 0..<24)
        ]
        for (body, xs, ys) in cases {
            let xml = "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='48'>\(body)</svg>"
            let scene = try SVGDocument(data: Data(xml.utf8), source: "nested.svg", limits: SVGLimits()).scene()
            if !xs.isEmpty {
                XCTAssertEqual(scene.hitTest(.init(x: Double(xs.upperBound) - 0.5,
                                                   y: Double(ys.upperBound) - 0.5))?.instance.node, "ink", body)
            }
            XCTAssertNil(scene.hitTest(.init(x: Double(xs.upperBound) + 0.5, y: 5)), body)
            var stage = "record"
            let pixels = try await metalPixels(scene, width: 64, height: 48, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 64 * 48 * 4)
            for y in ys {
                for x in xs {
                    let offset = (64 * y + x) * 4
                    expected[offset + 1] = 204
                    expected[offset + 3] = 204
                }
            }
            XCTAssertTrue(pixels.elementsEqual(expected), body)
        }
    }
}

extension ResvgSuiteTests {
    func testZeroViewBoxPixels() async throws {
        let renderer = try MVGRenderer()
        let ink = "<rect width='32' height='24' fill='red'/>"
        let header = "<svg xmlns='http://www.w3.org/2000/svg' width='32' height='24'"
        let sibling = "<rect id='green' x='3' y='14' width='12' height='6' fill='lime' fill-opacity='.8'/>"
        let line = "<path d='M4 6H28' fill='none' stroke='blue' stroke-opacity='.6' stroke-width='2' marker-start='url(#m)'/>"
        // A disabled marker must leave the butt-capped host stroke intact.
        var expected = [UInt8](repeating: 0, count: 32 * 24 * 4)
        for y in 5..<7 {
            for x in 4..<28 {
                let offset = (32 * y + x) * 4
                expected[offset + 2] = 153
                expected[offset + 3] = 153
            }
        }
        for y in 14..<20 {
            for x in 3..<15 {
                let offset = (32 * y + x) * 4
                expected[offset + 1] = 204
                expected[offset + 3] = 204
            }
        }
        for box in ["0 0 0 24", "0 0 32 0", "0 0 0 0"] {
            let attr = "viewBox='\(box)'"
            let body = """
            <defs>
              <marker id="m" \(attr) markerWidth="12" markerHeight="12">\(ink)</marker>
              <symbol id="s" \(attr)>\(ink)</symbol>
              <pattern id="p" \(attr) width="1" height="1">\(ink)</pattern>
            </defs>
            \(line)\(sibling)
            <svg \(attr) overflow="visible">\(ink)</svg>
            <use href="#s" width="32" height="24"/>
            <rect width="32" height="24" fill="url(#p)"/>
            """
            for root in [true, false] {
                let xml = root ? "\(header) \(attr)>\(ink)</svg>" : "\(header)>\(body)</svg>"
                let scene = try SVGDocument(data: Data(xml.utf8), source: "empty.svg", limits: SVGLimits()).scene()
                XCTAssertEqual(scene.bounds.size, .init(width: 32, height: 24))
                XCTAssertEqual(scene.hitTest(.init(x: 7, y: 16))?.instance.node, root ? nil : "green")
                var stage = "record"
                let pixels = try await metalPixels(scene, width: 32, height: 24, renderer: renderer, stage: &stage)
                let control = root ? [UInt8](repeating: 0, count: expected.count) : expected
                XCTAssertTrue(pixels.elementsEqual(control), xml)
            }
        }
    }
}

extension ResvgSuiteTests {
    func testCSSPathPropertyPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="32">
          <style>
            #top { d: path('M4 8h16h20'); }
            #bottom { d: path('M0 0H48V32H0Z'); }
          </style>
          <defs>
            <marker id="m" markerUnits="userSpaceOnUse" markerWidth="4" markerHeight="4" refX="2" refY="7">
              <rect width="4" height="4" fill="lime" fill-opacity=".8"/>
            </marker>
          </defs>
          <path id="top" d="M0 24H48" stroke="blue" stroke-width="2" stroke-opacity=".6"
                marker-start="url(#m)" marker-mid="url(#m)" marker-end="url(#m)"/>
          <path id="bottom" style='d: path("M8 16H36V22H8Z")' fill="red" fill-opacity=".4"/>
          <path d="M0 0H48V32H0Z" style="d:none"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "css-path.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 48, height: 32, renderer: MVGRenderer(), stage: &stage)
        // Marker vertices are at x = 4, 20 and 40, seven pixels below each marker's top.
        for y in 0..<32 {
            var row = [UInt8]()
            for x in 0..<48 {
                if (1..<5).contains(y), [4, 20, 40].contains(where: { ($0 - 2)..<($0 + 2) ~= x }) {
                    row += [0, 204, 0, 204]
                } else if (7..<9).contains(y), (4..<40).contains(x) {
                    row += [0, 0, 153, 153]
                } else if (16..<22).contains(y), (8..<36).contains(x) {
                    row += [102, 0, 0, 102]
                } else {
                    row += [0, 0, 0, 0]
                }
            }
            XCTAssertEqual(Array(pixels[(y * 192)..<((y + 1) * 192)]), row, "row \(y)")
        }
    }
}

extension ResvgSuiteTests {
    func testBearingPathPixels() async throws {
        let renderer = try MVGRenderer()
        let paths = [
            "M8 32 B-90 h24 B0 h32 B90 h24z",
            "M8 32 b-90 h24 b90 h32 b90 h24z",
            "M4 32 B0 m4 0 v-24 h32 b0 v24z"
        ]
        for d in paths {
            for stroke in [false, true] {
                let paint = stroke ? "fill='none' stroke='blue' stroke-width='2' stroke-opacity='.6'"
                                   : "fill='lime' fill-opacity='.8'"
                let xml = """
                <svg xmlns="http://www.w3.org/2000/svg" width="48" height="40">
                  <path id="box" d="\(d)" \(paint)/>
                </svg>
                """
                let scene = try SVGDocument(data: Data(xml.utf8), source: "bearing.svg", limits: SVGLimits()).scene()
                XCTAssertEqual(scene.hitTest(.init(x: 20, y: 20))?.instance.node, stroke ? nil : "box", d)
                XCTAssertNil(scene.hitTest(.init(x: 42, y: 20)), d)
                var stage = "record"
                let pixels = try await metalPixels(scene, width: 48, height: 40, renderer: renderer, stage: &stage)
                // A two-pixel miter stroke covers the outer box minus the inset box.
                for y in 0..<40 {
                    var row = [UInt8]()
                    for x in 0..<48 {
                        let outer = (7..<41).contains(x) && (7..<33).contains(y)
                        let inner = (9..<39).contains(x) && (9..<31).contains(y)
                        let fill = (8..<40).contains(x) && (8..<32).contains(y)
                        if stroke && outer && !inner { row += [0, 0, 153, 153] }
                        else if !stroke && fill { row += [0, 204, 0, 204] }
                        else { row += [0, 0, 0, 0] }
                    }
                    XCTAssertEqual(Array(pixels[(y * 192)..<((y + 1) * 192)]), row, "\(d), row \(y)")
                }
            }
        }
    }
}

extension ResvgSuiteTests {
    func testNonScalingMarkerPixels() async throws {
        let renderer = try MVGRenderer()
        let fixed = "vector-effect='non-scaling-stroke'"
        let cases: [(String, String, String, Range<Int>, Range<Int>)] = [
            ("strokeWidth", fixed, "translate(16 32) scale(2 3)", 16..<32, 24..<40),
            ("strokeWidth", fixed, "translate(16 32) scale(.25)", 16..<32, 24..<40),
            ("strokeWidth", fixed, "translate(-8 32) scale(.1)", 0..<8, 24..<40),
            ("strokeWidth", fixed, "translate(16 32) rotate(90) scale(3)", 8..<24, 32..<48),
            ("userSpaceOnUse", fixed, "translate(16 32) scale(2 3)", 16..<24, 26..<38),
            ("strokeWidth", "", "translate(16 32) scale(2 3)", 16..<48, 8..<56)
        ]
        for (units, effect, transform, xs, ys) in cases {
            let xml = """
            <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">
              <marker id="m" markerUnits="\(units)" markerWidth="4" markerHeight="4" refY="2">
                <rect width="4" height="4" fill="lime" fill-opacity=".8"/>
              </marker>
              <g transform="\(transform)">
                <line x2="5" \(effect) stroke-width="4" marker-start="url(#m)"/>
              </g>
            </svg>
            """
            let scene = try SVGDocument(data: Data(xml.utf8), source: "marker.svg", limits: SVGLimits()).scene()
            var stage = "record"
            let pixels = try await metalPixels(scene, width: 64, height: 64, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 64 * 64 * 4)
            for y in ys {
                for x in xs {
                    let offset = (64 * y + x) * 4
                    expected[offset + 1] = 204
                    expected[offset + 3] = 204
                }
            }
            XCTAssertTrue(pixels.elementsEqual(expected), "\(units) \(effect) \(transform)")
        }
    }
}

extension ResvgSuiteTests {
    func testUseCurrentColorPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="32">
          <defs>
            <g id="pair" color="lime" fill="context-fill" stroke="context-stroke"
               fill-opacity=".8" stroke-opacity=".6">
              <rect x="4" y="4" width="16" height="8"/>
              <rect x="4" y="20" width="16" height="8" color="blue"/>
            </g>
          </defs>
          <g color="red" stroke-width="2">
            <use href="#pair" fill="currentcolor" stroke="none"/>
            <use href="#pair" x="32" fill="none" stroke="currentColor"/>
          </g>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "context.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 64, height: 32, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for y in 0..<32 {
            let row = y % 16
            for x in 0..<64 {
                let fill = (4..<20).contains(x) && (4..<12).contains(row)
                let outer = (35..<53).contains(x) && (3..<13).contains(row)
                let inner = (37..<51).contains(x) && (5..<11).contains(row)
                let alpha: UInt8 = fill ? 204 : (outer && !inner ? 153 : 0)
                let offset = (64 * y + x) * 4
                expected[offset + (y < 16 ? 1 : 2)] = alpha
                expected[offset + 3] = alpha
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testNegativeFocalRadiusPixels() async throws {
        let renderer = try MVGRenderer()
        for (units, geometry) in [
            ("userSpaceOnUse", "cx='20' cy='20' r='17' fr='-50'"),
            ("objectBoundingBox", "cx='50%' cy='50%' r='50%' fr='-25%'")
        ] {
            let xml = """
            <svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
              <radialGradient id="g" gradientUnits="\(units)" \(geometry)>
                <stop stop-color="blue"/><stop offset="50%" stop-color="cyan"/>
              </radialGradient>
              <rect x="3" y="3" width="34" height="34" fill="url(#g) red" fill-opacity=".8"/>
            </svg>
            """
            let scene = try SVGDocument(data: Data(xml.utf8), source: "radial.svg", limits: SVGLimits()).scene()
            var stage = "record"
            let pixels = try await metalPixels(scene, width: 40, height: 40, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 40 * 40 * 4)
            // Blue to cyan over 8.5 pixels, with premultiplied alpha 204.
            for y in 3..<37 {
                for x in 3..<37 {
                    let distance = hypot(Double(x) - 19.5, Double(y) - 19.5)
                    let i = 4 * (40 * y + x)
                    expected[i + 1] = UInt8(min(204, (24 * distance).rounded()))
                    expected[i + 2] = 204
                    expected[i + 3] = 204
                }
            }
            XCTAssertTrue(pixels.elementsEqual(expected), units)
        }
    }
}

extension ResvgSuiteTests {
    func testSiblingStackLevelPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="32">
          <g style="z-index:1" opacity=".6">
            <rect x="4" y="4" width="24" height="16" fill="red"/>
            <rect x="12" y="4" width="16" height="16" fill="red"/>
          </g>
          <rect x="16" y="12" width="24" height="16" fill="blue"/>
          <rect x="8" y="8" width="24" height="16" fill="lime" style="z-index:-1"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "levels.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 48, height: 32, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8]()
        for y in 0..<32 {
            for x in 0..<48 {
                let top = (4..<28).contains(x) && (4..<20).contains(y)
                let middle = (16..<40).contains(x) && (12..<28).contains(y)
                let bottom = (8..<32).contains(x) && (8..<24).contains(y)
                let red: UInt8 = top ? 153 : 0
                let rest = 255 - red
                expected.append(contentsOf: [red, bottom && !middle ? rest : 0,
                                             middle ? rest : 0, middle || bottom ? 255 : red])
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testCalibratedDashPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="32"
             stroke="lime" stroke-width="4" stroke-opacity=".8" fill="none">
          <style>.scaled { path-length: 6px }</style>
          <line x1="8" x2="56" y1="6" y2="6" pathLength="12" stroke-dasharray="3 1"/>
          <path d="M8 16H56" class="scaled" pathLength="48" stroke-dasharray="1" stroke-dashoffset="1"/>
          <path d="M8 26H56" pathLength="0" stroke-dasharray="1 1" stroke-dashoffset="1"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "dash.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 64, height: 32, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for y in 0..<32 {
            for x in 8..<56 {
                let position = (x - 8) % 16
                if ((4..<8).contains(y) && position < 12) ||
                   ((14..<18).contains(y) && position >= 8) || (24..<28).contains(y) {
                    let i = (64 * y + x) * 4
                    expected[i + 1] = 204
                    expected[i + 3] = 204
                }
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testPaintServerTransformPixels() async throws {
        let renderer = try MVGRenderer()
        for (tag, transform, first, last, fallback) in [
            ("linearGradient", "scale(0)", "red", "red", "lime"),
            ("radialGradient", "matrix(0 0 0 0 0 0)", "red", "red", "lime"),
            ("linearGradient", "translate(1 0)", "lime", "red", "red"),
            ("radialGradient", "translate(0 -2)", "red", "lime", "red"),
            ("pattern", "scale(2)", "lime", "red", "red")
        ] {
            let defs = tag == "pattern" ? """
            <pattern id="base" patternUnits="userSpaceOnUse" width="8" height="8" patternTransform="scale(2)">
              <rect width="4" height="8" fill="lime"/>
            </pattern>
            <pattern id="g" href="#base" patternTransform=" "/>
            """ : """
            <\(tag) id="base" gradientTransform="\(transform)">
              <stop stop-color="\(first)"/><stop offset="1" stop-color="\(last)"/>
            </\(tag)>
            <\(tag) id="g" href="#base" gradientTransform=""/>
            """
            let xml = """
            <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32">
              <defs>\(defs)</defs>
              <rect x="4" y="4" width="24" height="24" fill="url(#g) \(fallback)" fill-opacity=".8"/>
            </svg>
            """
            let scene = try SVGDocument(data: Data(xml.utf8), source: "paint.svg", limits: SVGLimits()).scene()
            var stage = "record"
            let pixels = try await metalPixels(scene, width: 32, height: 32, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 32 * 32 * 4)
            for y in 4..<28 {
                for x in 4..<28 where tag != "pattern" || x % 16 < 8 {
                    let i = (32 * y + x) * 4
                    expected[i + 1] = 204
                    expected[i + 3] = 204
                }
            }
            XCTAssertTrue(pixels.elementsEqual(expected), "\(tag) \(transform)")
        }
    }
}

extension ResvgSuiteTests {
    func testClosedMarkerPixels() async throws {
        // At the top of a diamond the bisector points left. The start
        // reverses it. At the top of a down-and-back path it points left too.
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="32">
          <marker id="m" orient="auto-start-reverse" overflow="visible">
            <rect width="8" height="4" fill="lime" fill-opacity=".8"/>
          </marker>
          <path d="M12 8l-8 8 8 8 8 -8z" fill="none" marker-start="url(#m)"/>
          <path d="M36 8l-8 8 8 8 8 -8z" fill="none" marker-end="url(#m)"/>
          <path d="M56 8v12z" fill="none" marker-end="url(#m)"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "closed.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 64, height: 32, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for (left, top) in [(12, 8), (28, 4), (48, 4)] {
            for y in top..<(top + 4) {
                for x in left..<(left + 8) {
                    let i = (64 * y + x) * 4
                    expected[i + 1] = 204
                    expected[i + 3] = 204
                }
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testUseShadowAndFragmentPixels() async throws {
        let xml = ##"""
        <svg xmlns="http://www.w3.org/2000/svg" width="80" height="24">
          <style>
            rect { stroke: lime; stroke-width: 4 }
            rect:root, use rect, .outer rect { opacity: 0 }
            :nth-child(n of .outer rect), :nth-last-child(n of use rect) { fill: red }
            .inner > rect { fill: blue; stroke: blue }
          </style>
          <defs><g class="outer">
            <rect id="a b" x="4" y="4" width="12" height="12" fill-opacity=".8"/>
            <g id="pair" class="inner"><rect x="4" y="4" width="12" height="12"/></g>
          </g></defs>
          <use href="#a%20b" fill="lime" fill-opacity="0"/>
          <use href="#a%20b" x="20" fill="red"/>
          <use href="#pair" x="40" fill="red"/>
          <use href="#a%2520b" x="60"/>
        </svg>
        """##
        let scene = try SVGDocument(data: Data(xml.utf8), source: "use.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 80, height: 24, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 80 * 24 * 4)
        for box in 0..<3 {
            for y in 2..<18 {
                for x in 2..<18 {
                    let i = (80 * y + 20 * box + x) * 4
                    let interior = (6..<14).contains(x) && (6..<14).contains(y)
                    let channel = box == 2 ? 2 : (box == 1 && interior ? 0 : 1)
                    let alpha: UInt8 = box != 2 && interior ? 204 : 255
                    expected[i + channel] = alpha
                    expected[i + 3] = alpha
                }
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testCSSPixelTranslationPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="80" height="48">
          <style>.shift { transform: translate(29px,11px); fill: cyan; fill-opacity: .8 }</style>
          <svg width="12" height="10" overflow="hidden" style="transform: translate(8px,6px) scale(2)">
            <rect width="18" height="14" fill="green"/>
          </svg>
          <rect class="shift" x="12" y="18" width="28" height="10"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "translate.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 80, height: 48, renderer: MVGRenderer(), stage: &stage)
        var expected = [UInt8](repeating: 0, count: 80 * 48 * 4)
        // The nested viewport clips the oversized rectangle before scaling.
        for y in 6..<26 {
            for x in 8..<32 {
                let i = 4 * (80 * y + x)
                expected[i + 1] = 128
                expected[i + 3] = 255
            }
        }
        for y in 29..<39 {
            for x in 41..<69 {
                let i = 4 * (80 * y + x)
                expected[i + 1] = 204
                expected[i + 2] = 204
                expected[i + 3] = 204
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testCoincidentRadialPaintPixels() async throws {
        let xml = """
        <svg xmlns="http://www.w3.org/2000/svg" width="64" height="32">
          <radialGradient id="solid" r="100" fr="100">
            <stop stop-color="green"/><stop offset="1" stop-color="green"/>
          </radialGradient>
          <radialGradient id="cyan" gradientUnits="userSpaceOnUse" cx="40" cy="10" r="3" fr="3">
            <stop stop-color="cyan" stop-opacity=".8"/>
            <stop offset=".3" stop-color="cyan" stop-opacity=".8"/>
            <stop offset="1" stop-color="cyan" stop-opacity=".8"/>
          </radialGradient>
          <radialGradient id="vary" r="4" fr="4">
            <stop stop-color="cyan"/><stop offset="1" stop-color="cyan" stop-opacity=".8"/>
          </radialGradient>
          <radialGradient id="middle" href="#solid">
            <stop stop-color="green"/><stop offset=".5"/><stop offset="1" stop-color="green"/>
          </radialGradient>
          <rect width="24" height="24" fill="red"/>
          <rect width="24" height="24" fill="url(#solid) orange"/>
          <rect x="28" y="4" width="24" height="12" fill="url(#cyan) orange"/>
          <rect x="28" y="16" width="24" height="16" fill="url(#vary) orange"/>
          <rect x="52" width="12" height="32" fill="url(#middle) orange"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "coincident.svg", limits: SVGLimits()).scene()
        var stage = "record"
        let pixels = try await metalPixels(scene, width: 64, height: 32, renderer: MVGRenderer(), stage: &stage)
        // A constant brush covers its entire rectangle, even outside the small circle.
        var expected = [UInt8](repeating: 0, count: 64 * 32 * 4)
        for y in 0..<24 {
            for x in 0..<24 {
                let i = 4 * (64 * y + x)
                expected[i + 1] = 128
                expected[i + 3] = 255
            }
        }
        for y in 4..<16 {
            for x in 28..<52 {
                let i = 4 * (64 * y + x)
                expected[i + 1] = 204
                expected[i + 2] = 204
                expected[i + 3] = 204
            }
        }
        XCTAssertTrue(pixels.elementsEqual(expected))
    }
}

extension ResvgSuiteTests {
    func testWrappedOutlineGlyphPixels() async throws {
        let renderer = try MVGRenderer()
        for (style, value) in [("inline-size:24px", "AA AA"), ("white-space:pre-line", "AA\nAA")] {
            let xml = """
            <svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">
              <defs><font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
                <glyph unicode="A" d="M0 0H400V700H0Z"/><glyph unicode=" " horiz-adv-x="250"/>
              </font></defs>
              <text x="32" y="20" font-family="Boxes" font-size="20" text-anchor="middle"
                    style="line-height:1.5;\(style)" fill="blue" fill-opacity=".8">\(value)</text>
            </svg>
            """
            let doc = try SVGDocument(data: Data(xml.utf8), source: "lines.svg", limits: SVGLimits())
            let scene = try doc.scene(text: SVGHarfBuzzProvider())
            var stage = "record"
            let actual = try await metalPixels(scene, width: 64, height: 64, renderer: renderer, stage: &stage)
            var expected = [UInt8](repeating: 0, count: 64 * 64 * 4)
            for y in 0..<64 where (6..<20).contains(y) || (36..<50).contains(y) {
                for x in 0..<64 where (22..<30).contains(x) || (32..<40).contains(x) {
                    let i = (y * 64 + x) * 4
                    expected[i + 2] = 204
                    expected[i + 3] = 204
                }
            }
            XCTAssertTrue(actual == expected, "\(style) changed \(zip(actual, expected).filter { $0 != $1 }.count) channels")
        }
    }
}
