#if os(macOS)
import AppKit
#endif
import CoreGraphics
import enum GraphicsCore.ImageDecoder
@_spi(PDFRendering) import struct GraphicsCore.RasterCanvas
import struct GraphicsCore.Rect2D
import XCTest
@_spi(PDFRendering) @testable import PDFRenderer
@testable import PDFViewer
@_spi(PDFRendering) import PDFCore

final class ViewerCompatibilityTests: XCTestCase {
    @MainActor func testScrollRetainsScreenRevisionAfterTakingOverAnnotations() throws {
        let bytes = fixture("0 0 0 rg 16 16 24 24 re f", annotation: "/Annots [10 0 R]",
                            extraObjects: ["<< /Subtype /Square /Rect [16 16 32 32] >>"])
        let document = try XCTUnwrap(PDFDocument(data: bytes))
        let page = try XCTUnwrap(document.page(at: 0))
        page.removeAnnotation(try XCTUnwrap(page.annotations.first))
        let frame = CGRect(x: 0, y: 0, width: 80, height: 100)
        func screenPage(scroll: CGFloat) throws -> ScreenPage {
            try XCTUnwrap(ScreenPage(page: page, number: 1, box: .mediaBox, frame: frame,
                                     viewport: CGRect(x: 0, y: scroll, width: 80, height: 60), density: 1))
        }
        let first = try screenPage(scroll: 0)
        let next = try screenPage(scroll: 10)
        XCTAssertNotNil(first.revision)
        XCTAssertEqual(first.revision, next.revision)
        XCTAssertTrue(ScreenFrame.continuesPan(from: [first], to: [next]))

        let mark = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 15, height: 15),
                                 forType: .square, withProperties: nil)
        page.addAnnotation(mark)
        let edited = try screenPage(scroll: 20)
        XCTAssertNotEqual(next.revision, edited.revision)
        XCTAssertFalse(ScreenFrame.continuesPan(from: [next], to: [edited]))
    }

    #if os(macOS)
    @MainActor func testPageViewportUsesBackingPixelsAt150Percent() async throws {
        final class Probe: NSView {
            override var isFlipped: Bool { true }
            var viewport: (transform: CGAffineTransform, frame: CGRect)?
            override func draw(_ dirtyRect: CGRect) {
                guard let context = NSGraphicsContext.current?.cgContext else { return }
                context.translateBy(x: 12, y: 180)
                context.scaleBy(x: 1.5, y: -1.5)
                viewport = try? PDFMetalDocument.bitmapViewport(
                    CGRect(x: 0, y: 0, width: 100, height: 80), in: context)
            }
        }
        _ = NSApplication.shared
        let view = Probe(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.display()
        // Layer-backed views can defer drawing until the next AppKit update.
        let deadline = ContinuousClock.now + .seconds(2)
        while view.viewport == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let viewport = try XCTUnwrap(view.viewport)
        let scale = window.backingScaleFactor
        XCTAssertEqual(viewport.frame.size, CGSize(width: 150 * scale, height: 120 * scale))
        XCTAssertEqual(viewport.transform.a, 1.5 * scale)
        XCTAssertEqual(viewport.transform.d, 1.5 * scale)
    }
    #endif

    private final class SuppressedCircle: PDFAnnotation {
        override func draw(with box: PDFDisplayBox, in context: CGContext) {}
    }

    private final class OverlayFactory: NSObject, PDFDocumentDelegate {
        func `class`(forAnnotationType kind: String) -> AnyClass {
            kind == "Circle" ? SuppressedCircle.self : PDFAnnotation.self
        }
    }

    @MainActor func testPressedLinksMatchReopenedPageAfterPopupRemoval() throws {
        PDFMetalDocument.installPageDrawing()
        func pixels(_ page: PDFPage) throws -> Data {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 80, bitsPerComponent: 8,
                bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            page.draw(with: .mediaBox, to: context)
            return Data(bytes: try XCTUnwrap(context.data), count: 384 * 80)
        }
        let source = fixture("", form: "1 0 0 rg 0 0 10 10 re f",
                             annotation: "/Annots [10 0 R 11 0 R 12 0 R 13 0 R 14 0 R]", extraObjects: [
            "<< /Subtype /Text /Rect [14 18 25 28] /Contents (Root) /Popup 11 0 R >>",
            "<< /Subtype /Popup /Rect [15 20 25 30] /Parent 10 0 R >>",
            "<< /Subtype /Link /Rect [30 20 50 40] /H /I /AP << /N 5 0 R >> >>",
            "<< /Subtype /Link /Rect [55 20 75 40] /H /I /AP << /N 5 0 R >> >>",
            "<< /Subtype /Circle /Rect [30 45 50 55] /AP << /N 5 0 R >> >>"
        ])
        func check(removeOwner: Bool, factory: OverlayFactory?) throws {
            let doc = try XCTUnwrap(PDFDocument(data: source))
            doc.delegate = factory
            let page = try XCTUnwrap(doc.page(at: 0))
            let owner = try XCTUnwrap(page.annotations.first)
            let panel = try XCTUnwrap(owner.popup)
            page.removeAnnotation(removeOwner ? owner : panel)
            let saved = try XCTUnwrap(PDFDocument(data: XCTUnwrap(doc.dataRepresentation())))
            saved.delegate = factory
            let reopened = try XCTUnwrap(saved.page(at: 0))
            XCTAssertEqual(page.annotations.last is SuppressedCircle, factory != nil)
            XCTAssertEqual(reopened.annotations.last is SuppressedCircle, factory != nil)
            let normal = try pixels(page)
            XCTAssertEqual(normal, try pixels(reopened))
            // The native pass must stop before the suppressed custom overlay.
            XCTAssertEqual(normal[384 * (79 - 50) + 4 * 40 + 3], factory == nil ? 255 : 0)
            let live = page.annotations.filter { $0.type == "Link" }
            let stored = reopened.annotations.filter { $0.type == "Link" }
            XCTAssertEqual(live.count, 2)
            XCTAssertEqual(stored.count, 2)
            for (link, reference) in zip(live, stored) {
                link.isHighlighted = true
                reference.isHighlighted = true
                let pressed = try pixels(reopened)
                XCTAssertNotEqual(pressed, normal)
                XCTAssertEqual(try pixels(page), pressed)
                link.isHighlighted = false
                reference.isHighlighted = false
            }
        }
        for removeOwner in [true, false] {
            try check(removeOwner: removeOwner, factory: nil)
            try check(removeOwner: removeOwner, factory: OverlayFactory())
        }
    }

    @MainActor func testScreenRevisionOmitsNewNoViewInkThatCannotBeSaved() throws {
        let source = fixture("0 0 0 rg 16 16 24 24 re f")
        let doc = try XCTUnwrap(PDFDocument(data: source))
        let page = try XCTUnwrap(doc.page(at: 0))
        let mark = PDFAnnotation(bounds: CGRect(x: 16, y: 16, width: 20, height: 20),
                                 forType: .ink, withProperties: nil)
        let path = PDFAnnotationPath()
        path.move(to: CGPoint(x: 2, y: 2))
        #if os(macOS)
        path.line(to: CGPoint(x: 90, y: 90))
        #else
        path.addLine(to: CGPoint(x: 90, y: 90))
        #endif
        mark.add(path)
        page.addAnnotation(mark)
        XCTAssertThrowsError(try page.screenRevision())
        mark.shouldDisplay = false
        XCTAssertEqual(try page.screenRevision().bytes, source)
        XCTAssertNil(page.dataRepresentation)
        XCTAssertTrue(page.annotations.contains { $0 === mark })
    }

    @MainActor func testExplicitOverlayDrawsNoViewWithoutChangingPageVisibility() throws {
        PDFMetalDocument.installPageDrawing()
        func pixels(_ draw: (CGContext) -> Void) throws -> Data {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8,
                bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            draw(context)
            XCTAssertEqual(context.ctm, .identity)
            return Data(bytes: try XCTUnwrap(context.data), count: 384 * 96)
        }
        for rotation in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("", rotation: rotation)))
            let page = try XCTUnwrap(doc.page(at: 0))
            let mark = PDFAnnotation(bounds: CGRect(x: 40, y: 32, width: 20, height: 20),
                                     forType: .square, withProperties: nil)
            mark.interiorColor = .black
            page.addAnnotation(mark)
            let visible = try pixels { mark.draw(with: .cropBox, in: $0) }
            XCTAssertTrue(visible.contains(255))
            mark.shouldDisplay = false
            let bytes = try XCTUnwrap(doc.dataRepresentation())
            let reopened = try XCTUnwrap(PDFDocument(data: bytes))
            for sheet in [page, try XCTUnwrap(reopened.page(at: 0))] {
                let overlay = try XCTUnwrap(sheet.annotations.first)
                XCTAssertTrue(try pixels { sheet.draw(with: .cropBox, to: $0) }.allSatisfy { $0 == 0 })
                XCTAssertEqual(try pixels { overlay.draw(with: .cropBox, in: $0) }, visible)
                XCTAssertFalse(overlay.shouldDisplay)
                XCTAssertNil(sheet.annotation(at: CGPoint(x: 50, y: 42)))
            }
            XCTAssertEqual(reopened.dataRepresentation(), bytes)
            for flags in [1, 2, 34] {
                XCTAssertTrue(mark.setValue(NSNumber(value: flags), forAnnotationKey: .flags))
                XCTAssertTrue(try pixels { mark.draw(with: .cropBox, in: $0) }.allSatisfy { $0 == 0 })
            }
        }
    }

    func testCachedViewportMatchesFreshPixelsAcrossScrollZoomAndEdits() throws {
        PDFMetalDocument.installPageDrawing()
        let cache = PDFMetalDocument.ViewportCache()
        func pixels(_ page: PDFPage, _ offset: CGFloat, _ scale: CGFloat,
                    _ cache: PDFMetalDocument.ViewportCache?) throws -> Data {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8,
                bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let bounds = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox))
            context.translateBy(x: 48 - bounds.midX * scale, y: 48 - bounds.midY * scale - offset)
            context.scaleBy(x: scale, y: scale)
            PDFMetalDocument.$viewportCache.withValue(cache) { page.draw(with: .cropBox, to: context) }
            return Data(bytes: try XCTUnwrap(context.data), count: 384 * 96)
        }
        for angle in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("1 0 0 rg 26 20 27 33 re f", rotation: angle)))
            let page = try XCTUnwrap(doc.page(at: 0))
            for (offset, scale): (CGFloat, CGFloat) in [(0, 3), (6, 3), (12, 3), (6.5, 3), (6.5, 2.5), (6, 3)] {
                let fresh = try pixels(page, offset, scale, nil)
                XCTAssertTrue(fresh.contains(255))
                XCTAssertEqual(try pixels(page, offset, scale, cache), fresh)
            }
            let before = try pixels(page, 6, 3, cache)
            let mark = PDFAnnotation(bounds: CGRect(x: 28, y: 30, width: 18, height: 14), forType: .square)
            mark.color = .blue
            page.addAnnotation(mark)
            let after = try pixels(page, 6, 3, cache)
            XCTAssertNotEqual(before, after)
            XCTAssertEqual(after, try pixels(page, 6, 3, nil))
        }
    }

    func testSynchronousMetalPageDrawingWithLiveAnnotations() throws {
        PDFMetalDocument.installPageDrawing()
        func pixels(_ page: PDFPage, _ box: PDFDisplayBox) throws -> Data {
            let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8,
                bytesPerRow: 384, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.clip(to: CGRect(x: 0, y: 0, width: 95, height: 95))
            let clip = context.boundingBoxOfClipPath
            page.draw(with: box, to: context)
            XCTAssertEqual(context.ctm, .identity)
            XCTAssertEqual(context.boundingBoxOfClipPath, clip)
            return Data(bytes: try XCTUnwrap(context.data), count: 384 * 96)
        }
        for rotation in [0, 90, 180, 270] {
            let doc = try XCTUnwrap(PDFDocument(data: fixture("1 0 0 rg 1 1 5 5 re f 22 24 8 8 re f", rotation: rotation)))
            let page = try XCTUnwrap(doc.page(at: 0))
            let crop = try pixels(page, .cropBox)
            let media = try pixels(page, .mediaBox)
            func solid(_ data: Data) -> Int { stride(from: 3, to: data.count, by: 4).filter { data[$0] == 255 }.count }
            XCTAssertEqual(solid(crop), 64)
            XCTAssertEqual(solid(media), 89)
            let mark = PDFAnnotation(bounds: CGRect(x: 40, y: 32, width: 20, height: 20),
                                     forType: .square, withProperties: nil)
            page.addAnnotation(mark)
            XCTAssertGreaterThan(solid(try pixels(page, .cropBox)), 64)
            page.displaysAnnotations = false
            XCTAssertEqual(try pixels(page, .cropBox), crop)
        }
        // A failing page must not leak even its valid prefix through a second renderer.
        let invalid = try XCTUnwrap(PDFDocument(data: fixture("1 0 0 rg 22 24 8 8 re f /Missing Do")))
        let page = try XCTUnwrap(invalid.page(at: 0))
        XCTAssertTrue(try pixels(page, .cropBox).allSatisfy { $0 == 0 })
    }

    func testNativeAnnotationPreviewMapsCropAndKeepsHiddenArtwork() throws {
        PDFMetalDocument.installPageDrawing()
        for angle in [0, 90, 180, 270] {
            let file = try XCTUnwrap(PDFDocument(data: fixture("", rotation: angle)))
            let page = try XCTUnwrap(file.page(at: 0))
            let bounds = CGRect(x: 34, y: 33, width: 18, height: 12)
            let annotation = PDFAnnotation(bounds: bounds, forType: .square, withProperties: nil)
            annotation.interiorColor = .red
            page.addAnnotation(annotation)
            annotation.shouldDisplay = false
            let preview = page.rasterPreview(for: .cropBox, foreground: { [annotation] }, overlaysOnly: true)
            let projected = try XCTUnwrap(preview.previewBounds(for: PDFGeometry.rect(bounds)))
            var canvas = try RasterCanvas(width: Int(preview.pageSize.width), height: Int(preview.pageSize.height))
            let frame = Rect2D(origin: .init(x: 0, y: 0), size: preview.pageSize)
            try preview.draw(into: &canvas, frame: frame, opaque: false)
            let raster = try canvas.pixels()
            let x = Int(projected.origin.x + projected.size.width / 2)
            let y = Int(projected.origin.y + projected.size.height / 2)
            let center = y * raster.bytesPerRow + x * 4
            XCTAssertEqual(Array(raster.bytes[center..<center + 4]), [255, 0, 0, 255])
            XCTAssertEqual(raster.bytes[3], 0)
            XCTAssertFalse(annotation.shouldDisplay)
        }
    }

    func testNativePageScreenshotMatchesCompatibleImageAndPNG() async throws {
        for rotation in [0, 90, 180, 270] {
            let data = fixture("1 0 0 rg 12 20 9 14 re f 0 0 1 rg 46 24 20 35 re f", rotation: rotation)
            let renderer = try PDFMetalDocument(data: data)
            let native = try await renderer.pageRaster(page: 1, width: 192)
            let image = try await renderer.pageImage(page: 1, width: 192)
            let compatible = try PDFPlatformImage.pixels(image)
            XCTAssertEqual(native.width, compatible.width)
            XCTAssertEqual(native.height, compatible.height)
            XCTAssertEqual(native.bytes, compatible.bytes)
            let png = try native.pngData()
            let decoded = try XCTUnwrap(ImageDecoder.decode(png, mimeType: "image/png", maxSize: 512)?.pixels)
            XCTAssertEqual(decoded.width, native.width)
            XCTAssertEqual(decoded.height, native.height)
            XCTAssertEqual(decoded.bytes, native.bytes)
        }
    }

    func testConcurrentThumbnailGridCompletesOnMetal() async throws {
        let data = fixture("1 0 0 rg 20 20 30 30 re f", second: "0 0 1 rg 20 20 30 30 re f")
        let document = try PDFMetalDocument(data: data)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<24 {
                group.addTask {
                    let width = 184 + index
                    let image = try await document.pageImage(page: index % 2 + 1, width: CGFloat(width))
                    XCTAssertEqual(image.width, width)
                }
            }
            try await group.waitForAll()
        }
    }

    func testRepeatedPageDrawingInstallationKeepsCoverRenderingWorking() throws {
        let document = try PDFDocumentRef(data: fixture("1 0 0 rg 0 0 96 80 re f"))
        let page = try XCTUnwrap(document.page(at: 1))
        let geometry = try PageGeometry(page)

        DispatchQueue.concurrentPerform(iterations: 16_384) { _ in
            PDFMetalDocument.installPageDrawing()
        }
        let pixels = try PDFPageRaster.snapshot(page, geometry: geometry, annotations: .omitted,
                                                width: 144, height: 108)
        XCTAssertEqual(pixels.width, 144)
        XCTAssertEqual(pixels.height, 108)
        XCTAssertEqual(Array(pixels.bytes.prefix(4)), [255, 0, 0, 255])
    }

    func testMetalCoverAndOCRRespectClipAndRotation() async throws {
        for angle in [0, 90, 180, 270] {
            // At 150% on a 2x display each of these image columns spans one pixel.
            let data = fixture("""
                1 0 0 rg 12 20 9 14 re f 0 0 1 rg 46 24 20 35 re f
                q 8 0 0 8 32 36 cm BI /W 24 /H 1 /CS /G /BPC 8 /F /AHx ID \(String(repeating: "00FF", count: 12))> EI Q
                """, rotation: angle)
            let doc = try PDFDocumentRef(data: data)
            let page = try XCTUnwrap(doc.page(at: 1))
            let size = try PageGeometry(page).size
            let bounds = CGRect(x: 0, y: 0, width: size.width * 3, height: size.height * 3)
            let width = Int(bounds.width), height = Int(bounds.height)
            let reference = try await PDFMetalDocument(data: data).pageImage(page: 1, width: bounds.width)
            let pixels = try XCTUnwrap(reference.dataProvider?.data) as Data
            for rect in [bounds, bounds.insetBy(dx: 21, dy: 33)] {
                let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                context.clip(to: rect)
                context.concatenate(try PDFMetalDocument.bodyTransform(page, fitting: bounds))
                try PDFMetalDocument.drawBody(page, in: context, opaque: false)
                let transparent = Data(bytes: context.data!, count: width * height * 4)
                XCTAssertEqual(transparent[3], 0)
                XCTAssertTrue(stride(from: 3, to: transparent.count, by: 4).contains { transparent[$0] == 255 })
                try PDFMetalDocument.drawBody(page, in: context)
                let actual = Data(bytes: context.data!, count: width * height * 4)
                if angle == 0 {
                    let row = (height / 2) * width * 4
                    let samples = (72..<96).map { actual[row + $0 * 4] }
                    XCTAssertEqual(samples, (0..<24).map { $0.isMultiple(of: 2) ? UInt8(0) : 255 })
                }
                var expected = Data(count: actual.count)
                for y in Int(bounds.height - rect.maxY)..<Int(bounds.height - rect.minY) {
                    let span = (y * width + Int(rect.minX)) * 4..<(y * width + Int(rect.maxX)) * 4
                    expected[span] = pixels[span]
                }
                XCTAssertEqual(actual, expected, "rotation \(angle), crop \(rect)")
            }
        }
    }

    private func document(knockout: Bool = false, translucent: Bool = false, stroke: Bool = false, hairline: Bool = false,
                          multiply: Bool = false) async throws -> ViewerRevision {
        let flags = knockout ? "/K true" : ""
        let overlap = translucent ? " \(hairline ? "0 w" : "") /A gs 1 0 0 rg 30 25 20 20 re \(stroke ? "B" : "f")" : ""
        let resources = multiply ? "/Resources << /ExtGState << /A << /ca .5 /BM /Multiply >> >> >>" : ""
        let bytes = fixture("0 g 20 20 20 20 re f" + overlap,
                            annotation: "/Group << /S /Transparency /CS /DeviceRGB \(flags) >> \(resources)",
                            second: "1 0 0 rg 20 20 20 20 re f")
        return try await ViewerRevision.open(URL(fileURLWithPath: "/unused"),
            snapshot: .init(data: bytes, prefix: bytes.count, diskLength: bytes.count, readOnly: true, write: nil),
            password: nil)
    }

    func testRGBTransparencyStaysOnMetal() async throws {
        let viewer = try await document()
        let strict = try await viewer.image(1, width: 240)
        let display = try await viewer.displayImage(1, width: 240)
        XCTAssertGreaterThan(display.width, 0)
        let pixels = try XCTUnwrap(display.dataProvider?.data) as Data
        XCTAssertEqual(pixels, try XCTUnwrap(strict.dataProvider?.data) as Data)
        XCTAssertTrue(pixels.contains(0))
        XCTAssertTrue(pixels.contains(255))
    }

    func testOpaqueKnockoutStaysOnMetal() async throws {
        let viewer = try await document(knockout: true)
        let display = try await viewer.displayImage(1, width: 240)
        let reference = try viewer.referenceImage(1, width: 240)
        XCTAssertGreaterThan(display.width, 0)
        XCTAssertEqual(try XCTUnwrap(display.dataProvider?.data) as Data,
                       try XCTUnwrap(reference.dataProvider?.data) as Data)
    }

    func testTranslucentKnockoutStaysOnMetal() async throws {
        let thin = try await document(knockout: true, translucent: true, stroke: true, hairline: true)
        let thinImage = try await thin.displayImage(1, width: 240)
        XCTAssertGreaterThan(thinImage.width, 0)
        let stroked = try await document(knockout: true, translucent: true, stroke: true)
        let painted = try await stroked.displayImage(1, width: 240)
        XCTAssertGreaterThan(painted.width, 0)
        let viewer = try await document(knockout: true, translucent: true)
        let display = try await viewer.displayImage(1, width: 240)
        XCTAssertGreaterThan(display.width, 0)
        let pixels = try XCTUnwrap(display.dataProvider?.data) as Data
        let y = 105 * display.bytesPerRow
        // Red over black inside the overlap must match red over bare paper.
        XCTAssertEqual(pixels[(y + 81 * 4)..<(y + 82 * 4)], pixels[(y + 111 * 4)..<(y + 112 * 4)])
    }

    func testIsolatedKnockoutMultiplyStaysOnMetal() async throws {
        let viewer = try await document(knockout: true, translucent: true, multiply: true)
        let normal = try await document(knockout: true, translucent: true)
        let reference = try await normal.image(1, width: 240)
        let result = try await viewer.displayImage(1, width: 240)
        XCTAssertGreaterThan(result.width, 0)
        XCTAssertEqual(try XCTUnwrap(result.dataProvider?.data) as Data,
                       try XCTUnwrap(reference.dataProvider?.data) as Data)
    }

    private func externalKnockout(groupBlend: Bool) async throws -> ViewerRevision {
        let ink = "/Half gs 1 0 0 rg 0 0 30 20 re f"
        let fields = """
            /Resources << /ExtGState << /Half << /ca .5 /BM /Multiply >> >> /XObject << /Layer 12 0 R >> >>
            """
        let layer = """
            << /Type /XObject /Subtype /Form /BBox [0 0 30 20] /Length \(ink.utf8.count)
            /Group << /S /Transparency /K true /I false >> >>
            stream
            \(ink)
            endstream
            """
        let invocation = groupBlend ? "/Half gs /Layer Do" : "/Layer Do"
        let bytes = fixture("0 g 20 20 20 20 re f 1 0 0 1 30 25 cm " + invocation, annotation: fields,
                            second: "1 0 0 rg 20 20 20 20 re f", extraObjects: [layer])
        return try await ViewerRevision.open(URL(fileURLWithPath: "/unused"),
            snapshot: .init(data: bytes, prefix: bytes.count, diskLength: bytes.count, readOnly: true, write: nil),
            password: nil)
    }

    func testExternalKnockoutBackdropStaysOnMetal() async throws {
        let viewer = try await externalKnockout(groupBlend: false)
        let result = try await viewer.displayImage(1, width: 240)
        XCTAssertGreaterThan(result.width, 0)
        let pixels = try XCTUnwrap(result.dataProvider?.data) as Data
        let offset = 105 * result.bytesPerRow + 81 * 4
        XCTAssertEqual(Array(pixels[offset..<(offset + 3)]), [0, 0, 0])
    }

    func testUnsupportedPageDoesNotRetryOrBlockNextPage() async throws {
        let viewer = try await externalKnockout(groupBlend: true)
        do {
            _ = try await viewer.displayImage(1, width: 240)
            XCTFail("Unsupported content must not trigger a system renderer")
        } catch is PDFUnsupported {}
        let second = try await viewer.displayImage(2, width: 240)
        XCTAssertTrue((try XCTUnwrap(second.dataProvider?.data) as Data).contains(0))
        let started = await viewer.renderer.startedMetal
        XCTAssertTrue(started)
    }

    func testInvalidAndCancelledDisplayRequestsAreNotRetried() async throws {
        let viewer = try await document()
        for (page, width) in [(0, CGFloat(240)), (3, 240), (1, .nan), (1, 0)] {
            do {
                _ = try await viewer.displayImage(page, width: width)
                XCTFail("Invalid display request")
            } catch is PDFUnsupported {}
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await viewer.displayImage(1, width: 240)
        }
        do {
            try await cancelled.value
            XCTFail("Cancelled display request")
        } catch is CancellationError {}
        let started = await viewer.renderer.startedMetal
        XCTAssertFalse(started)
    }

    func testFixedNoteAndTransparentLinkOnRotatedPages() async throws {
        for angle in [0, 90] {
            let bytes = fixture("", rotation: angle, form: "0 g 0 0 10 10 re f", annotation: """
                /Annots [<< /Type /Annot /Subtype /Text /F 28 /Rect [24 30 44 40] /AP << /N 5 0 R >> >>
                         << /Type /Annot /Subtype /Link /C [] /AP << >> /Rect [12 12 28 22] >>]
                """)
            let viewer = try await ViewerRevision.open(URL(fileURLWithPath: "/unused"),
                snapshot: .init(data: bytes, prefix: bytes.count, diskLength: bytes.count, readOnly: true, write: nil),
                password: nil)
            for zoom in [CGFloat(1), 2] {
                let display = try await viewer.displayImage(1, width: viewer.sizes[0].width * zoom * 2, displayScale: 2)
                XCTAssertGreaterThan(display.width, 0)
                let image = display
                let reference = try viewer.referenceImage(1, width: viewer.sizes[0].width * zoom * 2,
                                                              displayScale: 2)
                XCTAssertEqual(try XCTUnwrap(image.dataProvider?.data) as Data,
                               try XCTUnwrap(reference.dataProvider?.data) as Data)
                let pixels = try XCTUnwrap(image.dataProvider?.data)
                let data = try XCTUnwrap(CFDataGetBytePtr(pixels))
                var ink = CGRect.null
                for y in 0..<image.height {
                    for x in 0..<image.width where data[y * image.bytesPerRow + x * 4] < 128 {
                        ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                    }
                }
                let origin = angle == 0 ? CGPoint(x: 16, y: 30) : CGPoint(x: 30, y: 16)
                XCTAssertEqual(ink, CGRect(x: origin.x * zoom * 2, y: origin.y * zoom * 2, width: 40, height: 20))
            }
        }
    }

    func testFixedAppearancesRespectDisplayScaleInSceneCache() async throws {
        for flags in [8, 16, 24] {
            for appearance in ["/AP << /N 5 0 R >>", "/IC [0 0 0] /C [0 0 0] /Border [0 0 0]"] {
                let bytes = fixture("", rotation: 90, form: "0 g 0 0 10 10 re f",
                    annotation: "/Annots [<< /Type /Annot /Subtype /Square /F \(flags) /Rect [24 30 44 40] \(appearance) >>]")
                let viewer = try await ViewerRevision.open(URL(fileURLWithPath: "/unused"),
                    snapshot: .init(data: bytes, prefix: bytes.count, diskLength: bytes.count, readOnly: true, write: nil),
                    password: nil)
                // Same 120x160 grid at 2x magnification on a 1x screen,
                // then 1x on a 2x screen. Repeat to catch stale prepared scenes.
                for scale in [CGFloat(1), 2, 1] {
                    let display = try await viewer.displayImage(1, width: 120, displayScale: scale)
                    XCTAssertGreaterThan(display.width, 0)
                    let image = display
                    let data = try XCTUnwrap(image.dataProvider?.data) as Data
                    let factor = flags & 8 == 0 ? 2 : Int(scale)
                    let expected = flags & 16 == 0
                        ? CGRect(x: 60 - 10 * factor, y: 32, width: 10 * factor, height: 20 * factor)
                        : CGRect(x: 60, y: 32, width: 20 * factor, height: 10 * factor)
                    var ink = CGRect.null
                    for y in 0..<image.height {
                        for x in 0..<image.width where data[y * image.bytesPerRow + x * 4] < 128 {
                            ink = ink.union(CGRect(x: x, y: y, width: 1, height: 1))
                        }
                    }
                    XCTAssertEqual(ink, expected, "flags \(flags), scale \(scale), \(appearance)")
                    let quartz = try viewer.referenceImage(1, width: 120, displayScale: scale)
                    XCTAssertEqual(data, try XCTUnwrap(quartz.dataProvider?.data) as Data)
                }
            }
        }
    }
}
