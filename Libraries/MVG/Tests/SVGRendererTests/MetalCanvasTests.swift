import Foundation
import CoreGraphics
import ImageIO
import GraphicsCore
import SVG
import SVGHBText
import MVGCG
import XCTest

@MainActor
final class MetalCanvasTests: XCTestCase {
    private let provider = SVGHarfBuzzProvider()

    private func document(_ body: String, pixels: Int = 4096, surface: Int = 1 << 20) throws -> SVGDocument {
        let xml = "<svg width='64' height='32'>\(body)</svg>"
        return try SVGDocument(data: Data(xml.utf8), source: "art/scene.svg",
                               limits: SVGLimits(decodedPixels: pixels, surfaceBytes: surface))
    }

    private func canvas(_ w: Int = 64, _ h: Int = 32) throws -> CGContext {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        return ctx
    }

    private func pixel(_ ctx: CGContext, _ x: Int, _ y: Int) -> [UInt8] {
        ctx.flush()
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self)
            + y * ctx.bytesPerRow + 4 * x, count: 4))
    }

    private func image(_ uti: String = "public.png", orientation: Int = 1) throws -> Data {
        let c = try canvas(16, 8)
        c.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 16, height: 4))
        c.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 4, width: 16, height: 4))
        let data = NSMutableData()
        let d = try XCTUnwrap(CGImageDestinationCreateWithData(data, uti as CFString, 1, nil))
        CGImageDestinationAddImage(d, try XCTUnwrap(c.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(d))
        return data as Data
    }

    private func ids(_ scene: SVGScene) -> [ImageID] {
        scene.commands.compactMap { if case .image(let id, _) = $0 { id } else { nil } }
    }

    func testEmptySubpathsBeforePaint() throws {
        let scene = try document("<path d='M0 0 M10 10 L30 10 L30 20 L10 20 Z Z' fill='red'/>").scene()
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 15, 15), [255, 0, 0, 255])
        XCTAssertEqual(pixel(ctx, 5, 5), [0, 0, 0, 0])
    }

    func testColorDodgeRespectsHostTransformClipAndSurfaceBudget() throws {
        let xml = """
            <rect x="4" y="4" width="28" height="20" fill="#008000"/>
            <rect x="16" y="8" width="20" height="12" fill="yellow" opacity=".5" style="mix-blend-mode:color-dodge"/>
            """
        let ctx = try canvas(160, 90)
        ctx.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        ctx.translateBy(x: 7, y: 5)
        ctx.scaleBy(x: 2, y: 2)
        ctx.clip(to: CGRect(x: 0, y: 0, width: 34, height: 32))
        ctx.move(to: CGPoint(x: 2, y: 3))
        ctx.addLine(to: CGPoint(x: 6, y: 9))
        let path = ctx.path
        let transform = ctx.ctm
        let limited = try document(xml, surface: 68 * 64 * 4 - 1).scene()
        XCTAssertThrowsError(try SVGMetalCanvas.draw(limited, in: ctx)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(pixel(ctx, 47, 27), [255, 0, 255, 255])
        XCTAssertEqual(ctx.path, path)
        try SVGMetalCanvas.draw(document(xml).scene(), in: ctx)
        XCTAssertEqual(pixel(ctx, 19, 18), [0, 128, 0, 255])
        // Metal composites 128/255 and 1 at 50% in half precision.
        XCTAssertEqual(pixel(ctx, 47, 27), [0, 191, 0, 255])
        let outsideBackdrop = pixel(ctx, 74, 27)
        XCTAssertEqual(outsideBackdrop[0], 255)
        XCTAssertEqual(Int(outsideBackdrop[1]), 128, accuracy: 1)
        XCTAssertEqual(Int(outsideBackdrop[2]), 127, accuracy: 1)
        XCTAssertEqual(outsideBackdrop[3], 255)
        XCTAssertEqual(pixel(ctx, 76, 27), [255, 0, 255, 255])
        XCTAssertEqual(ctx.path, path)
        XCTAssertEqual(ctx.ctm, transform)
    }

    func testIndependentEmbeddedRasterFormats() throws {
        let webp = "UklGRiAAAABXRUJQVlA4TBMAAAAvAQAAEA9QwAIW8H+AESoQ0f8AAA=="
        let tiff = "SUkqAAgAAAALAAABBAABAAAAAgAAAAEBBAABAAAAAQAAAAIBAwADAAAAngAAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAABAAAApAAAABIBAwABAAAABgAAABUBAwABAAAAAwAAABYBBAABAAAAAQAAABcBBAABAAAABgAAABwBAwABAAAAAQAAAAAAAAA4AgAAqgAAAAAAAAAIAAgACACAgIAAAAA="
        let gif = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs="
        let animated = "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBACwAAAAAAQABAAACAkQBADs="
        func decode(_ mime: String, _ data: String) throws -> GraphicsCore.ImageResource {
            let scene = try document("<image href='data:image/\(mime);base64,\(data)' width='2' height='2'/>")
                .scene(text: provider)
            return try scene.resources.image(XCTUnwrap(ids(scene).first))
        }
        XCTAssertEqual(try decode("webp", webp).bytes, [64, 64, 64, 128, 0, 0, 0, 255])
        let oriented = try decode("tiff", tiff)
        XCTAssertEqual([oriented.width, oriented.height], [1, 2])
        XCTAssertEqual(try decode("gif", gif).bytes, [0, 0, 0, 255])
        XCTAssertThrowsError(try decode("gif", animated))
        XCTAssertThrowsError(try decode("tiff", webp))
    }

    func testEmbeddedPNGMeetSliceHitAndMixedFontScope() throws {
        let encoded = try image().base64EncodedString()
        let url = "data:image/png;base64," + encoded
        let wrapped = "DATA:IMAGE/PNG;BASE64," + encoded.prefix(12) + " " + encoded.dropFirst(12)
        let doc = try document("""
            <image href="\(url)" width="24" height="24"/>
            <image href="\(wrapped)" x="32" width="16" height="16" preserveAspectRatio="xMidYMid slice"/>
            <text x="48" y="28">A</text>
            """, pixels: 128)
        XCTAssertTrue(doc.references.isEmpty)
        let scene = try doc.scene(text: provider)
        let images = ids(scene)
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(Set(images).count, 1)
        XCTAssertNil(scene.hitTest(.init(x: 3, y: 2)))
        XCTAssertNotNil(scene.hitTest(.init(x: 3, y: 10)))
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 8, 2)[3], 0)
        XCTAssertEqual(pixel(ctx, 8, 8), [255,0,0,255])
        XCTAssertEqual(pixel(ctx, 8, 15), [0,0,255,255])
        XCTAssertEqual(pixel(ctx, 30, 4)[3], 0)
        XCTAssertEqual(pixel(ctx, 34, 4), [255,0,0,255])
        XCTAssertEqual(pixel(ctx, 34, 13), [0,0,255,255])
    }

    func testHarfBuzzSharesFontAndImageScope() throws {
        let text = SVGHarfBuzzProvider()
        let encoded = try image().base64EncodedString()
        let doc = try document("""
            <image href="data:image/png;base64,\(encoded)" width="16" height="8"/>
            <text x="30" y="24">A</text>
            """)
        let scene = try doc.scene(text: text)
        let id = try XCTUnwrap(ids(scene).first)
        let faces = try XCTUnwrap(scene.resources.fonts?.fonts)
        XCTAssertFalse(faces.isEmpty)
        XCTAssertEqual(id.scope, scene.resources.scope)
        XCTAssertTrue(faces.allSatisfy { $0.scope == id.scope })
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 8, 2), [255, 0, 0, 255])
    }

    func testBookResourceRevisionAndJPEGOrientation() throws {
        let doc = try document("<image href='../a.jpg'/><image href='.././a.jpg' x='10'/>", pixels: 128)
        let bytes = try image("public.jpeg", orientation: 6)
        func load(_ revision: String) throws -> SVGScene {
            try doc.scene(resources: ["a.jpg": SVGResource(bytes: bytes, revision: revision)], text: provider)
        }
        let scene = try load("a")
        let id = try XCTUnwrap(ids(scene).first)
        XCTAssertEqual(ids(scene), [id,id])
        XCTAssertNotEqual(try ids(load("b")).first, id)
        let resource = try scene.resources.image(id)
        XCTAssertEqual([resource.width, resource.height], [8,16])
        let c = try canvas()
        try SVGMetalCanvas.draw(scene, in: c)
        XCTAssertGreaterThan(pixel(c, 1, 8)[2], 180)
        XCTAssertGreaterThan(pixel(c, 6, 8)[0], 180)
    }

    func testFailuresAndAggregateBudget() throws {
        let bytes = try image()
        let data = bytes.base64EncodedString()
        let table = ["art/a.png": SVGResource(bytes: bytes, revision: "1")]
        let doc = try document("<image href='a.png'/>")
        XCTAssertThrowsError(try doc.scene(text: provider))
        XCTAssertThrowsError(try doc.scene(resources: table))
        for ref in ["../../a.png", "data:image/jpeg;base64,\(data)", "data:image/png;base64,???",
                    "data:image/svg+xml;base64,\(data)", "file:///a.png"] {
            XCTAssertThrowsError(try document("<image href='\(ref)'/>").scene(resources: table, text: provider))
        }
        XCTAssertThrowsError(try document("<image href='a.png' width='-1'/>").scene(resources: table, text: provider))
        let two = try document("<image href='a.png'/><image href='data:image/png;base64,\(data)'/>", pixels: 255)
        XCTAssertThrowsError(try two.scene(resources: table, text: provider)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testPreflightAndState() throws {
        let body = "<rect width='5' height='5'/><g opacity='.5'><rect width='10' height='10'/></g>"
        let scene = try document(body, surface: 8192).scene()
        let c = try canvas(128, 64)
        c.move(to: .init(x: 3, y: 4))
        c.addLine(to: .init(x: 5, y: 6))
        let before = c.boundingBoxOfPath
        c.saveGState()
        c.scaleBy(x: 2, y: 2)
        XCTAssertThrowsError(try SVGMetalCanvas.draw(scene, in: c))
        XCTAssertEqual(pixel(c, 1, 1)[3], 0)
        c.restoreGState()
        let t = c.ctm
        try SVGMetalCanvas.draw(scene, in: c)
        XCTAssertEqual(c.ctm, t)
        XCTAssertEqual(c.boundingBoxOfPath, before)
        XCTAssertEqual(pixel(c, 1, 1)[3], 255)
        XCTAssertEqual(Double(pixel(c, 8, 8)[3]), 128, accuracy: 1)
    }

    func testGradientPatternClipMaskAndFilter() throws {
        let scene = try document("""
            <defs>
            <linearGradient id="g"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
            <pattern id="p" width="8" height="8" patternUnits="userSpaceOnUse"><rect width="4" height="8" fill="red"/></pattern>
            <clipPath id="c"><rect width="12" height="32"/></clipPath>
            <mask id="m"><rect width="64" height="8" fill="white"/></mask>
            <filter id="f" x="-50%" width="200%"><feOffset dx="4" result="a"/><feColorMatrix/><feBlend in2="a"/></filter>
            </defs>
            <rect width="16" height="16" fill="url(#g)" clip-path="url(#c)" mask="url(#m)"/>
            <rect x="16" width="16" height="16" fill="url(#p)"/>
            <rect x="36" width="12" height="16" fill="blue" filter="url(#f)"/>
            """).scene()
        let c = try canvas()
        try SVGMetalCanvas.draw(scene, in: c)
        XCTAssertGreaterThan(pixel(c, 1, 3)[0], 200)
        XCTAssertGreaterThan(pixel(c, 10, 3)[2], 140)
        XCTAssertEqual(pixel(c, 14, 3)[3], 0)
        XCTAssertEqual(pixel(c, 1, 12)[3], 0)
        XCTAssertEqual(pixel(c, 18, 4)[0], 255)
        XCTAssertEqual(pixel(c, 22, 4)[3], 0)
        XCTAssertEqual(pixel(c, 26, 4)[0], 255)
        XCTAssertEqual(pixel(c, 37, 4)[3], 0)
        XCTAssertEqual(pixel(c, 50, 4)[2], 255)
    }

    func testFractionalPatternKeepsItsPhaseAcrossTheClip() throws {
        let scene = try document("""
            <pattern id="p" x="34.2" y="17.2" width="6.4" height="4.4" patternUnits="userSpaceOnUse">
              <rect x="1" y="1" width="3" height="2.75" fill="red"/>
            </pattern>
            <rect x="1" y="1" width="62" height="30" fill="url(#p)"/>
            """).scene()
        for scale in [1.0, 1.5] {
            let c = try canvas(Int(64 * scale), Int(32 * scale))
            c.scaleBy(x: scale, y: scale)
            try SVGMetalCanvas.draw(scene, in: c)
            for row in -3...2 {
                let y = Int((17.2 + 4.4 * Double(row) + 2.4) * scale)
                for column in -5...3 {
                    let cellX = 34.2 + 6.4 * Double(column)
                    let paint = pixel(c, Int((cellX + 2.5) * scale), y)
                    let gap = pixel(c, Int((cellX + 5.3) * scale), y)
                    XCTAssertGreaterThan(paint[0], 190, "Cell \(column), \(row), scale \(scale)")
                    XCTAssertLessThan(gap[3], 40, "Gap \(column), \(row), scale \(scale)")
                }
            }
            XCTAssertEqual(pixel(c, 0, 0)[3], 0)
        }
    }

    func testBlurAndTransformedGlyphs() throws {
        let scene = try document("""
            <filter id="b" x="-50%" width="200%"><feGaussianBlur stdDeviation="2 0"/></filter>
            <rect x="8" y="8" width="12" height="12" filter="url(#b)"/>
            <g transform="translate(30 0)"><text x="2" y="22" fill="red" font-size="20">Hi</text></g>
            """).scene(text: provider)
        let c = try canvas()
        try SVGMetalCanvas.draw(scene, in: c)
        XCTAssertGreaterThan(pixel(c, 6, 10)[3], 5)
        XCTAssertEqual(pixel(c, 12, 7)[3], 0)
        var ink = 0
        for x in 30..<64 {
            for y in 0..<32 where pixel(c, x, y)[0] > 100 {
                XCTAssertTrue((5...22).contains(y))
                ink += 1
            }
        }
        XCTAssertGreaterThan(ink, 30)
    }

    func testNestedFixedStrokeAndReflectedGradient() throws {
        let scene = try document("""
            <defs>
              <linearGradient id="g" x2="25%" spreadMethod="reflect">
                <stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue"/>
              </linearGradient>
            </defs>
            <rect width="64" height="8" fill="url(#g)"/>
            <g transform="scale(3)" opacity="0.5">
              <path d="M1 7 H20" stroke="red" stroke-width="2" vector-effect="non-scaling-stroke"/>
            </g>
            """).scene()
        let c = try canvas()
        try SVGMetalCanvas.draw(scene, in: c)
        // Mirrored samples may round to adjacent 8-bit channel values.
        for (a, b) in zip(pixel(c, 2, 3), pixel(c, 29, 3)) {
            XCTAssertEqual(Double(a), Double(b), accuracy: 1)
        }
        XCTAssertGreaterThan(pixel(c, 17, 3)[2], 200)
        XCTAssertEqual(pixel(c, 12, 19)[3], 0)
        XCTAssertEqual(Double(pixel(c, 12, 20)[3]), 128, accuracy: 1)
        XCTAssertEqual(pixel(c, 12, 22)[3], 0)
    }

    func testContainerAndTextOrigins() throws {
        let scene = try document("""
            <defs><rect id="r" width="8" height="6" aria-label="r"/></defs>
            <a href="#r" transform-box="fill-box" transform-origin="center" transform="scale(2)">
              <use href="#r" x="20" y="10"/>
              <rect x="32" y="10" width="4" height="6" visibility="hidden"/>
              <rect width="64" height="32" display="none"/>
            </a>
            <use href="#r" x="48" y="10" transform-box="content-box" transform="scale(2)"/>
            """).scene(text: provider)
        XCTAssertEqual(scene.accessibility.map(\.bounds), [
            Rect2D(origin: .init(x: 12, y: 7), size: .init(width: 16, height: 12)),
            Rect2D(origin: .init(x: 48, y: 10), size: .init(width: 16, height: 12)),
        ])
        XCTAssertEqual(scene.hitTest(.init(x: 13, y: 8))?.link, "#r")
        XCTAssertNil(scene.hitTest(.init(x: 30, y: 8)))
    }

    func testNestedContainerOriginInstances() throws {
        let scene = try document("""
            <defs>
              <g id="inner" transform-box="border-box" transform="scale(2 1)">
                <rect x="4" y="8" width="4" height="6" aria-label="box"/>
              </g>
            </defs>
            <g transform-box="fill-box" transform-origin="center" transform="scale(1 2)">
              <use href="#inner" stroke="red" stroke-width="4"/>
              <use href="#inner" stroke="none" x="32"/>
            </g>
            """).scene(text: provider)
        // Two instance pivots x=2 and x=4, outer pivot y=11.
        XCTAssertEqual(scene.accessibility.map(\.bounds), [
            Rect2D(origin: .init(x: 6, y: 5), size: .init(width: 8, height: 12)),
            Rect2D(origin: .init(x: 36, y: 5), size: .init(width: 8, height: 12)),
        ])
    }

    func testTextOriginUsesInlineStroke() throws {
        func render(_ attributes: String) throws -> SVGScene {
            try document("""
                <text x="20" y="18" font-size="12" \(attributes)><tspan stroke="red" stroke-width="4">A</tspan>B</text>
                """).scene(text: provider)
        }
        // The first character cell begins at x=20, its stroke extends left to x=18.
        let scene = try render("transform-box='stroke-box' transform='scale(2 1)'")
        let explicit = try render("transform='matrix(2 0 0 1 -18 0)'")
        XCTAssertEqual(scene.accessibility.count, 1)
        XCTAssertEqual(scene.accessibility.map(\.bounds), explicit.accessibility.map(\.bounds))
    }

    func testStrokeBoxOriginUsesInstancePen() throws {
        let scene = try document("""
            <defs><rect id="box" x="20" y="10" width="16" height="8" aria-label="Box"
                transform-box="stroke-box" transform-origin="25% 100%" transform="scale(2)"/></defs>
            <a href="#box"><use href="#box" stroke="red" stroke-width="4" x="4"/></a>
            <use href="#box" stroke="none" stroke-width="8" x="48"/>
            """).scene(text: provider)
        // Stroke bounds [18,38] × [8,20] give pivot (23,20), unpainted stroke gives (24,18).
        XCTAssertEqual(scene.accessibility.map(\.bounds), [
            Rect2D(origin: .init(x: 21, y: 0), size: .init(width: 32, height: 16)),
            Rect2D(origin: .init(x: 64, y: 2), size: .init(width: 32, height: 16)),
        ])
        XCTAssertEqual(scene.hitTest(.init(x: 22, y: 1))?.link, "#box")
        XCTAssertNil(scene.hitTest(.init(x: 22, y: 17)))
    }

    func testImageFillBoxOriginSkipsUnusedResources() throws {
        let scene = try document("""
            <image href="missing.png" transform-box="fill-box" transform-origin="center" transform="scale(0)"/>
            <image href="missing.png" width="0" height="8" transform-box="fill-box" transform="scale(2)"/>
            <image href="missing.png" width="16" height="8" visibility="hidden"
                   transform-box="content-box" transform-origin="center" transform="scale(2)"/>
            """).scene(text: provider)
        XCTAssertTrue(ids(scene).isEmpty)
        XCTAssertEqual(scene.resources.imageBytes, 0)
        XCTAssertNil(scene.hitTest(.init(x: 4, y: 4)))
    }

    func testImageFillBoxOriginSeparatesTargetFromInk() throws {
        let doc = try document("""
            <defs><image id="art" href="a.png" x="8" y="8" width="16" height="12"
                         preserveAspectRatio="xMinYMax meet" transform-box="fill-box"
                         transform-origin="center" transform="scale(2)" aria-label="Meet"/></defs>
            <a href="#art"><use href="#art" x="4"/></a>
            <image href="a.png" x="40" y="8" width="8" aria-label="Auto"
                   style="transform-box: content-box" transform="scale(2)"/>
            """, pixels: 128)
        let table = ["art/a.png": SVGResource(bytes: try image(), revision: "1")]
        let scene = try doc.scene(resources: table, text: provider)
        XCTAssertEqual(scene.resources.imageBytes, 512)
        XCTAssertEqual(scene.accessibility.map(\.bounds), [
            Rect2D(origin: .init(x: 4, y: 2), size: .init(width: 32, height: 24)),
            Rect2D(origin: .init(x: 40, y: 8), size: .init(width: 16, height: 8)),
        ])
        // The 2:1 image occupies only the bottom 16 rows of the first target.
        XCTAssertNil(scene.hitTest(.init(x: 12, y: 6)))
        XCTAssertEqual(scene.hitTest(.init(x: 12, y: 11))?.link, "#art")
        XCTAssertNotNil(scene.hitTest(.init(x: 52, y: 14)))
        XCTAssertNil(scene.hitTest(.init(x: 52, y: 17)))
    }

    func testReusedImageLinkAccessibilityAndReplay() throws {
        let doc = try document("""
            <defs><image id="art" href="a.png" width="25%" height="50%"
                         preserveAspectRatio="none" aria-label="Swatch"/></defs>
            <a href="#art"><use href="#art" x="4"/><use href="#art" x="32"/></a>
            """, pixels: 128)
        let table = ["art/a.png": SVGResource(bytes: try image(), revision: "1")]
        let scene = try doc.scene(resources: table, text: provider)
        XCTAssertEqual(scene.resources.imageBytes, 512)
        XCTAssertEqual(scene.accessibility.map(\.label), ["Swatch", "Swatch"])
        XCTAssertEqual(scene.hitTest(.init(x: 34, y: 12))?.link, "#art")
        for scale in [1,2] {
            let c = try canvas(64 * scale, 32 * scale)
            c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            try SVGMetalCanvas.draw(scene, in: c)
            XCTAssertEqual(pixel(c, 6 * scale, 3 * scale), [255,0,0,255])
            XCTAssertEqual(pixel(c, 34 * scale, 12 * scale), [0,0,255,255])
        }
    }

    func testTigerBitmapPixels() throws {
        let url = ProcessInfo.processInfo.environment["MVG_TIGER"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../SVG/Tests/SVGTests/Fixtures/tiger.svg").standardizedFileURL
        let doc = try SVGDocument(data: Data(contentsOf: url), source: "tiger.svg", limits: SVGLimits())
        let scene = try doc.scene()
        let c = try canvas(495, 510)
        try SVGMetalCanvas.draw(scene, in: c)
        // Interior reference pixels from librsvg at the intrinsic viewport.
        XCTAssertEqual(pixel(c, 80, 50), [0,0,0,0])
        XCTAssertEqual(pixel(c, 240, 50), [0,0,0,255])
        XCTAssertEqual(pixel(c, 400, 130), [204,114,38,255])
        XCTAssertEqual(pixel(c, 160, 210), [76,0,0,255])
        XCTAssertEqual(pixel(c, 320, 210), [255,255,255,255])
        XCTAssertEqual(pixel(c, 160, 290), [204,204,204,255])
    }
}

extension MetalCanvasTests {
    func testFloodSubregionOffsetAndHitGeometry() throws {
        let source = try document("""
        <style>feFlood { flood-color: currentColor; flood-opacity: 50% }</style>
        <filter id="f" color="red" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
          <feFlood x="8" width="32" result="base"/>
          <feOffset in="base" dx="8"/><feOffset dx="-4"/>
        </filter>
        <rect id="box" x="42" y="4" width="16" height="20" fill="blue" filter="url(#f)"/>
        """)
        let scene = try source.scene()
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        // [8,40) -> [16,40) -> [12,36). Lost pixels cannot reappear.
        for x in [11, 36, 48] { XCTAssertEqual(pixel(ctx, x, 10)[3], 0) }
        for x in [12, 35] {
            let value = pixel(ctx, x, 10)
            XCTAssertEqual(Int(value[3]), 128, accuracy: 1)
            XCTAssertEqual(value[0], value[3])
            XCTAssertEqual(value[2], 0)
        }
        XCTAssertNil(scene.hitTest(.init(x: 20, y: 10)))
        XCTAssertEqual(scene.hitTest(.init(x: 48, y: 10))?.instance.node, "box")
    }
}

extension MetalCanvasTests {
    func testBlendSubregionAndOperandOrder() throws {
        for inputs in ["in='flood' in2='SourceGraphic'", "in='SourceGraphic' in2='flood'"] {
            let source = try document("""
            <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
              <feFlood flood-color="blue" x="24" y="8" width="16" height="16" result="flood"/>
              <feBlend mode="multiply" \(inputs)/>
            </filter>
            <rect x="8" y="4" width="48" height="24" fill="red" filter="url(#f)"/>
            """)
            let ctx = try canvas()
            try SVGMetalCanvas.draw(source.scene(), in: ctx)
            XCTAssertEqual(pixel(ctx, 2, 16), [0, 0, 0, 0])
            XCTAssertEqual(pixel(ctx, 23, 16), [255, 0, 0, 255])
            XCTAssertEqual(pixel(ctx, 24, 16), [0, 0, 0, 255])
            XCTAssertEqual(pixel(ctx, 40, 16), [255, 0, 0, 255])
        }
    }
}

extension MetalCanvasTests {
    func testMatrixAlphaAndInterpolationOverride() throws {
        let source = try document("""
        <filter id="f" color-interpolation-filters="sRGB">
          <feColorMatrix type="luminanceToAlpha" style="color-interpolation-filters:linearRGB"/>
        </filter>
        <rect width="64" height="32" fill="#808080" fill-opacity=".5" filter="url(#f)"/>
        """)
        let ctx = try canvas()
        try SVGMetalCanvas.draw(source.scene(), in: ctx)
        let value = pixel(ctx, 32, 16)
        XCTAssertEqual(Array(value.prefix(3)), [0, 0, 0])
        // The alpha row reads straight linear RGB, independently of input alpha.
        XCTAssertEqual(Int(value[3]), 55, accuracy: 2)
    }
}

extension MetalCanvasTests {
    func testGaussianPremultipliedEdgeAndScratchBudget() throws {
        func draw(_ deviation: String, budget: Int = 1 << 20) throws -> CGContext {
            let scene = try document("""
            <filter id="b" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
              <feGaussianBlur stdDeviation="\(deviation)"/>
            </filter>
            <rect x="16" y="8" width="32" height="16" fill="red" fill-opacity="0.5" filter="url(#b)"/>
            """, surface: budget).scene()
            let ctx = try canvas()
            try SVGMetalCanvas.draw(scene, in: ctx)
            return ctx
        }
        let ctx = try draw("0 2")
        let edge = pixel(ctx, 32, 7)
        XCTAssertEqual(Int(edge[3]), 51, accuracy: 1)
        XCTAssertEqual(edge[0], edge[3])
        XCTAssertEqual(pixel(ctx, 15, 16)[3], 0)
        // Room for the output and one RGBA8 scratch surface, insufficient for the two-axis blur.
        let budget = 64 * 32 * 8
        XCTAssertThrowsError(try draw("2", budget: budget)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(pixel(try draw("0", budget: budget), 32, 7)[3], 0)
    }
}

extension MetalCanvasTests {
    func testIsolatedVectorImageAndOfflineReferences() throws {
        let inner = "<svg viewBox='0 0 10 10'><rect id='box' width='10' height='10' fill='red'/></svg>"
        let data = Data(inner.utf8).base64EncodedString()
        let doc = try document("""
        <style>rect {fill:blue}</style>
        <image href="https://host/a.png" width="64" height="32"/>
        <image id="icon" href="data:;base64,\(data)" width="32" height="16"/>
        <image id="box" href="icon.svg" x="32" width="32" height="16" preserveAspectRatio="none"/>
        """)
        XCTAssertEqual(doc.references.map(\.reference), ["icon.svg"])
        let scene = try doc.scene(resources: ["art/icon.svg": .init(bytes: Data(inner.utf8), revision: "1")])
        XCTAssertTrue(scene.resources.images.isEmpty)
        XCTAssertNil(scene.hitTest(.init(x: 4, y: 4)))
        XCTAssertEqual(scene.hitTest(.init(x: 14, y: 4))?.instance.node, "icon")
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 4, 4)[3], 0)
        XCTAssertEqual(pixel(ctx, 16, 4), [255, 0, 0, 255])
        XCTAssertEqual(pixel(ctx, 33, 4), [255, 0, 0, 255])
        for body in ["<script/>", "<image href='https://host/x'/>", "<image href='icon.svg'/>", "<use href='other.svg#id'/>"] {
            let encoded = Data("<svg>\(body)</svg>".utf8).base64EncodedString()
            XCTAssertThrowsError(try document("<image href='data:image/svg+xml;base64,\(encoded)'/>").scene())
        }
    }

    func testGzipIntegrityAndExpandedSize() throws {
        let encoded = "H4sIAAAAAAAA/7MpLktXKM9MKcmwVbJQUshIzUzPKAEx7WyKUpNLsEoppGXm5NgqFaWmKOnb2egDTbADACmF7OpHAAAA"
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded))
        let input = Data("<svg><image href='x.svgz'/></svg>".utf8)
        func build(_ data: Data, limit: Int) throws -> SVGScene {
            try SVGDocument(data: input, source: "x.svg", limits: SVGLimits(inputBytes: limit))
                .scene(resources: ["x.svgz": .init(bytes: data, revision: "1")])
        }
        XCTAssertNoThrow(try build(bytes, limit: bytes.count + 71))
        XCTAssertThrowsError(try build(bytes, limit: bytes.count + 70)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected expansion quota") }
        }
        XCTAssertThrowsError(try build(bytes.dropLast(), limit: 4096))
        XCTAssertThrowsError(try build(bytes + bytes, limit: 4096))
    }

    func testNearestImageDoesNotChangeOtherPlacements() throws {
        let uri = "data:image/png;base64," + (try image()).base64EncodedString()
        let doc = try document("""
        <image href="\(uri)" width="32" height="32" preserveAspectRatio="none" image-rendering="optimizeSpeed"/>
        <image href="\(uri)" x="32" width="32" height="32" preserveAspectRatio="none"/>
        """)
        let ctx = try canvas()
        try SVGMetalCanvas.draw(doc.scene(text: provider), in: ctx)
        XCTAssertEqual(pixel(ctx, 16, 15), [255, 0, 0, 255])
        XCTAssertEqual(pixel(ctx, 16, 16), [0, 0, 255, 255])
        let interpolated = pixel(ctx, 48, 15)
        XCTAssertGreaterThan(interpolated[0], 0)
        XCTAssertGreaterThan(interpolated[2], 0)
    }

    func testFilterImageSubregionAndPixelQuota() throws {
        let data = try image().base64EncodedString()
        let body = """
        <filter id="f" x="0" y="0" width="1" height="1" primitiveUnits="objectBoundingBox">
          <feImage in="SourceAlpha" x=".25" width=".5" preserveAspectRatio="none" href="data:image/png;base64,\(data)"/>
        </filter>
        <rect id="source" width="64" height="32" fill="green" filter="url(#f)"/>
        """
        let scene = try document(body, pixels: 128).scene(text: provider)
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 8, 8)[3], 0)
        XCTAssertEqual(pixel(ctx, 32, 8), [255, 0, 0, 255])
        XCTAssertEqual(pixel(ctx, 32, 24), [0, 0, 255, 255])
        XCTAssertEqual(scene.hitTest(.init(x: 8, y: 8))?.instance.node, "source")
        XCTAssertThrowsError(try document(body, pixels: 127).scene(text: provider))
    }

    func testSourceAlphaAndBlurSubregionAreSavedAsSeparateResults() throws {
        let scene = try document("""
        <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="64" height="32">
          <feOffset in="SourceGraphic" dx="30"/>
          <feGaussianBlur in="SourceAlpha" stdDeviation="0" x="4" y="0" width="16" height="32" result="crop"/>
          <feOffset in="SourceGraphic" dx="36" result="original"/>
          <feMerge><feMergeNode in="crop"/><feMergeNode in="original"/></feMerge>
        </filter>
        <rect width="24" height="32" fill="red" fill-opacity=".5" filter="url(#f)"/>
        """).scene()
        let ctx = try canvas()
        try SVGMetalCanvas.draw(scene, in: ctx)
        XCTAssertEqual(pixel(ctx, 2, 6), [0, 0, 0, 0])
        XCTAssertEqual(pixel(ctx, 10, 6), [0, 0, 0, 128])
        XCTAssertEqual(pixel(ctx, 22, 6), [0, 0, 0, 0])
        XCTAssertEqual(pixel(ctx, 46, 6), [128, 0, 0, 128])
    }
}

extension MetalCanvasTests {
    func testStaticSVG11Resources() throws {
        let doc = try document("""
        <g xml:base="../images/">
          <image href="box.svg" width="16" height="16"/>
          <image xml:base="nested/" href="box.svg" x="16" width="16" height="16"/>
          <use href="box.svg#r" x="32"/>
        </g>
        """)
        XCTAssertEqual(doc.references.map(\.base), ["images/", "images/nested/"])
        func box(_ color: String) -> SVGResource {
            let xml = """
            <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.0//EN" "https://example.invalid/unused.dtd">
            <svg width="16" height="16"><rect id="r" width="16" height="16" fill="\(color)"/></svg>
            """
            return .init(bytes: Data(xml.utf8), revision: "1")
        }
        let scene = try doc.scene(resources: ["images/box.svg": box("red"), "images/nested/box.svg": box("blue")])
        let context = try canvas()
        try SVGMetalCanvas.draw(scene, in: context)
        XCTAssertEqual(pixel(context, 8, 8), [255, 0, 0, 255])
        XCTAssertEqual(pixel(context, 24, 8), [0, 0, 255, 255])
        XCTAssertEqual(pixel(context, 40, 8), [255, 0, 0, 255])
        for base in ["../../", "https://example.invalid/", "/tmp/", "../%2e/"] {
            XCTAssertThrowsError(try document("<g xml:base='\(base)'><image href='box.svg'/></g>"))
        }
    }

    func testRootSVGZLimitsAndIntegrity() throws {
        let data = try XCTUnwrap(Data(base64Encoded:
            "H4sIAAAAAAAA/7MpLktXKM9MKcmwVbJQUshIzUzPKAEx7WyKUpNLsEoppGXm5NgqFaWmKOnb2egDTbADACmF7OpHAAAA"))
        func read(_ bytes: Data, _ limit: Int) throws -> SVGScene {
            try SVGDocument(data: bytes, source: "main.svgz", limits: SVGLimits(inputBytes: limit)).scene()
        }
        XCTAssertEqual(try read(data, 71).bounds.size.width, 8)
        XCTAssertThrowsError(try read(data, 70))
        XCTAssertThrowsError(try read(data.dropLast(), 4096))
        XCTAssertThrowsError(try read(data + data, 4096))
    }
}

extension MetalCanvasTests {
    func testLatin1PublicDoctypeAndLocalStylesheet() throws {
        let xml = """
        <?xml version="1.0" encoding="iso-8859-1"?>
        <?xml-stylesheet type="text/css" href="colors.css"?>
        <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.0//EN" "unused.dtd">
        <svg width="64" height="32"><rect id="café" width="64" height="32"/></svg>
        """
        let doc = try SVGDocument(data: XCTUnwrap(xml.data(using: .isoLatin1)), source: "dir/a.svg", limits: SVGLimits())
        XCTAssertEqual(doc.references.map(\.reference), ["colors.css"])
        let css = SVGResource(bytes: Data("rect {fill: lime}".utf8), revision: "1")
        let scene = try doc.scene(resources: ["dir/colors.css": css])
        XCTAssertEqual(scene.hitTest(.init(x: 8, y: 8))?.instance.node, "café")
        let context = try canvas()
        try SVGMetalCanvas.draw(scene, in: context)
        XCTAssertEqual(pixel(context, 8, 8), [0, 255, 0, 255])
    }

    func testLegacyInputRestrictions() throws {
        for xml in [
            "<!DOCTYPE svg PUBLIC 'unknown' 'unused'><svg/>",
            "<!DOCTYPE svg [<!ATTLIST bar id ID 'fake'>]><svg/>",
            "<!DOCTYPE svg [<!ATTLIST bar id ID #IMPLIED><!ENTITY x SYSTEM 'file'>]><svg/>",
            "<?xml-stylesheet type='text/css' href='https://example.invalid/a.css'?><svg/>",
            "<?xml-stylesheet type='text/css' href='../../a.css'?><svg/>",
            "<?xml-stylesheet type='text/javascript' href='a.js'?><svg/>",
            "<svg><foreignObject/></svg>",
            "<svg><defs><foreignObject><script/></foreignObject></defs></svg>",
            "<svg><defs><foreignObject><svg onload='bad'/></foreignObject></defs></svg>"
        ] {
            XCTAssertThrowsError(try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits()), xml)
        }
    }
}
