import CoreGraphics
import Foundation
@_spi(PDFRendering) import struct GraphicsCore.RasterCanvas
import struct GraphicsCore.Rect2D
@_spi(PDFRendering) import PDFRenderer
import XCTest
@_spi(PDFRendering) import PDFCore

final class StampDisplayTests: XCTestCase {
    @MainActor func testTypedSignaturePreviewUsesAndPersistsSelectedFont() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 145, height: 58)
        let design = try PDFVectorStamp(name: "Signature", label: "Ada Example", color: .init(red: 0, green: 0, blue: 0))
        func snapshot(font: String) throws -> PDFSnapshotAnnotation {
            var mark = PDFSnapshotAnnotation(page: 1, name: "SignatureQA", bounds: bounds, contents: "", author: "",
                                              modified: nil, opacity: 1, action: .vectorStamp(in: bounds, stamp: design))
            try mark.setTypedSignatureFont(font)
            return mark
        }

        let script = try snapshot(font: "SnellRoundhand-Bold")
        let plain = try snapshot(font: "Helvetica")
        let preview = try await PDFMetalDocument.annotationRaster(script, width: 290, height: 116)
        let alternative = try await PDFMetalDocument.annotationRaster(plain, width: 290, height: 116)
        XCTAssertNotEqual(preview.bytes, alternative.bytes)
        let saved = try script.standalonePage()
        XCTAssertEqual(saved.dictionary["Annots"]?[0]?["SynomancerSignatureFont"]?.text, "SnellRoundhand-Bold")
        PDFMetalDocument.installPageDrawing()
        XCTAssertEqual(preview.bytes, try script.rasterAppearance(width: 290, height: 116).bytes)
    }

    @MainActor func testAsyncStampPreviewKeepsLabelAndTransparentMargins() async throws {
        let bounds = Rect2D(x: 0, y: 0, width: 180, height: 76)
        func snapshot(label: String) throws -> PDFSnapshotAnnotation {
            let stamp = try PDFVectorStamp.preview(name: "Approved", label: label, detail: nil, rotation: 0,
                                                   color: .init(red: 0.24, green: 0.42, blue: 0.16))
            return PDFSnapshotAnnotation(page: 1, name: "StampPreview", bounds: try PDFGeometry.rect(bounds), contents: "",
                                         author: "", modified: nil, opacity: 1, action: .vectorStamp(in: bounds, stamp: stamp))
        }

        let stamp = try snapshot(label: "APPROVED")
        let preview = try await PDFMetalDocument.annotationRaster(stamp, width: 180, height: 76)
        let border = try await PDFMetalDocument.annotationRaster(snapshot(label: ""), width: 180, height: 76)
        XCTAssertEqual(preview.bytes[3], 0)
        XCTAssertNotEqual(preview.bytes, border.bytes)
        PDFMetalDocument.installPageDrawing()
        XCTAssertEqual(preview.bytes, try stamp.rasterAppearance(width: 180, height: 76).bytes)
    }

    @MainActor func testRestoringStampPatternKeepsTheFormAndItsOtherStates() throws {
        PDFMetalDocument.installPageDrawing()
        let ink = "/Pattern cs /P1 scn 0 0 40 23 re f /BorderInk gs 1 0 0 rg 9 6 12 8 re f"
        func stamp(_ box: String) -> String {
            "<< /Subtype /Stamp /Name /VendorProof /Rect \(box) /AS /On /AP << /N << /On 12 0 R /Off 13 0 R >> >> >>"
        }
        func form(_ resources: String) -> String {
            "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Resources \(resources) /Length \(ink.utf8.count) >>\nstream\n\(ink)\nendstream"
        }
        let color = "/ExtGState << /BorderInk << /ca 0.75 >> >>"
        let original = fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            stamp("[8 12 48 35]"), stamp("[8 38 48 61]"), form("<< \(color) >>"), form("<< \(color) >>")
        ])
        let donor = fixture("", annotation: "/Annots [10 0 R]", extraObjects: [
            stamp("[8 12 48 35]"), "null", form("<< \(color) /Pattern << /P1 14 0 R >> >>"), form("<< \(color) >>"),
            "<< /Type /Pattern /PatternType 2 /Shading 15 0 R >>",
            "<< /ShadingType 2 /ColorSpace /DeviceRGB /Coords [0 0 40 0] /Extend [true true] /Function 16 0 R >>",
            "<< /FunctionType 2 /Domain [0 1] /C0 [0 1 0] /C1 [0 0 1] /N 1 >>"
        ])
        let recovered = try PDFEditingDocument.restoringStampPattern("P1", in: original, page: 1, annotation: 0,
                                                                    from: donor, sourcePage: 1, sourceAnnotation: 0)
        XCTAssertTrue(recovered.starts(with: original))
        XCTAssertEqual(try PDFEditingDocument.restoringStampPattern("P1", in: recovered, page: 1, annotation: 0,
                                                                    from: donor, sourcePage: 1, sourceAnnotation: 0), recovered)

        let document = try XCTUnwrap(PDFDocument(data: recovered))
        let page = try XCTUnwrap(document.page(at: 0))
        let annotations = try XCTUnwrap(page.pageRef?.dictionary["Annots"])
        let fixed = try XCTUnwrap(annotations[0]?["AP"]?["N"]?["On"])
        var format = ImagePayloadFormat.raw
        XCTAssertEqual(try fixed.streamData(format: &format), Data(ink.utf8))
        XCTAssertEqual(fixed["Resources"]?["ExtGState"]?["BorderInk"]?["ca"]?.number, 0.75)
        XCTAssertEqual(fixed["Resources"]?["Pattern"]?["P1"]?["Shading"]?["Function"]?["C1"]?[2]?.number, 1)
        XCTAssertNil(annotations[0]?["AP"]?["N"]?["Off"]?["Resources"]?["Pattern"])
        XCTAssertNil(annotations[1]?["AP"]?["N"]?["On"]?["Resources"]?["Pattern"])

        func pixels(_ annotation: PDFAnnotation, on page: PDFPage) throws -> Data {
            let preview = page.rasterPreview(for: .mediaBox, crop: try PDFGeometry.rect(annotation.bounds),
                                             foreground: { [annotation] }, overlaysOnly: true)
            var canvas = try RasterCanvas(width: 40, height: 23)
            try preview.draw(into: &canvas, frame: Rect2D(x: 0, y: 0, width: 40, height: 23), opaque: false)
            return try canvas.pixels().bytes
        }
        let source = try XCTUnwrap(PDFDocument(data: donor))
        let sourcePage = try XCTUnwrap(source.page(at: 0))
        let expected = try pixels(XCTUnwrap(sourcePage.annotations.first), on: sourcePage)
        let gradient = (10 * 40 + 34) * 4
        XCTAssertGreaterThan(expected[gradient + 1], 0)
        XCTAssertGreaterThan(expected[gradient + 2], 0)
        XCTAssertEqual(expected[gradient + 3], 255)
        let adopted = try XCTUnwrap(page.annotations.first?.copy() as? PDFAnnotation)
        let destination = try XCTUnwrap(PDFDocument(data: fixture("")))
        let destinationPage = try XCTUnwrap(destination.page(at: 0))
        destinationPage.addAnnotation(adopted)
        let reopened = try XCTUnwrap(PDFDocument(data: destination.serialized()))
        let savedPage = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertEqual(try pixels(XCTUnwrap(savedPage.annotations.first), on: savedPage), expected)
    }

    @MainActor func testScreenRasterDrawsStampInkWithMissingBackgroundPattern() throws {
        PDFMetalDocument.installPageDrawing()
        let appearance = "/Pattern cs /P1 scn 0 0 40 23 re f 1 0 0 rg 9 6 12 8 re f"
        let data = fixture("0 0 0 rg 2 3 6 6 re f", annotation: "/Annots [10 0 R]", extraObjects: [
            "<< /Subtype /Stamp /Name /VendorProof /F 4 /Rect [8 12 48 35] /AP << /N 11 0 R >> >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Resources << >> /Length \(appearance.utf8.count) >>\nstream\n\(appearance)\nendstream"
        ])
        let document = try PDFDocumentRef(data: data)
        let page = try XCTUnwrap(document.page(at: 1))
        let geometry = try PageGeometry(page, box: .mediaBox)
        let raster = try PDFPageRaster.window(page, geometry: geometry, annotations: .screen,
                                             pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
                                             width: 96, height: 80, opaque: true)

        func rgba(_ x: Int, _ y: Int) -> [UInt8] {
            let index = y * raster.bytesPerRow + x * 4
            return Array(raster.bytes[index..<index + 4])
        }
        XCTAssertEqual(rgba(4, 74), [0, 0, 0, 255])
        XCTAssertEqual(rgba(20, 59), [255, 0, 0, 255])
        XCTAssertEqual(rgba(10, 58), [255, 255, 255, 255])
        XCTAssertThrowsError(try PDFPageRaster.snapshot(page, geometry: geometry, annotations: .print, width: 96, height: 80))
    }

    @MainActor func testCopiedStampBordersPreserveOriginalArtworkThroughMetalPreviewAndSave() throws {
        PDFMetalDocument.installPageDrawing()
        let artwork = "/Faded gs 0.8 0.1 0.3 rg 2 1 18 8 re f 0.1 0.7 0.4 rg 23 13 12 7 re f"
        let source = try XCTUnwrap(PDFDocument(data: fixture("", annotation: "/Annots [10 0 R 11 0 R]", extraObjects: [
            "<< /Subtype /Stamp /Rect [8 12 48 35] /Name /VendorProof /BS << /W 3 /S /D /D [3 2] >> /AP << /N 12 0 R >> >>",
            "<< /Subtype /Stamp /Rect [8 38 48 61] /Name /Signature /ReaddleSignType 1 /Border [0 0 0 [3 2]] /AP << /N 12 0 R >> >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Resources << /ExtGState << /Faded << /ca 0.65 >> >> >> /Length \(artwork.utf8.count) >>\nstream\n\(artwork)\nendstream"
        ])))
        let originalPage = try XCTUnwrap(source.page(at: 0))
        XCTAssertEqual(originalPage.annotations.count, 2)

        func pixels(_ annotation: PDFAnnotation, on page: PDFPage) throws -> Data {
            let preview = page.rasterPreview(for: .mediaBox, crop: try PDFGeometry.rect(annotation.bounds),
                                             foreground: { [annotation] }, overlaysOnly: true)
            var canvas = try RasterCanvas(width: 40, height: 23)
            try preview.draw(into: &canvas, frame: Rect2D(x: 0, y: 0, width: 40, height: 23), opaque: false)
            return try canvas.pixels().bytes
        }

        for (index, original) in originalPage.annotations.enumerated() {
            let border = try XCTUnwrap(original.border)
            XCTAssertEqual(border.lineWidth, index == 0 ? 3 : 0)
            XCTAssertEqual(border.style, .dashed)
            XCTAssertEqual(original.isHandwrittenSignature, index == 1)
            let expected = try pixels(original, on: originalPage)
            XCTAssertTrue(stride(from: 3, to: expected.count, by: 4).contains { expected[$0] != 0 })

            let target = try XCTUnwrap(PDFDocument(data: fixture("")))
            let page = try XCTUnwrap(target.page(at: 0))
            let copy = try XCTUnwrap(original.copy() as? PDFAnnotation)
            copy.bounds = original.bounds.offsetBy(dx: 9, dy: 5)
            page.addAnnotation(copy)
            XCTAssertEqual(try pixels(copy, on: page), expected)

            let reopened = try XCTUnwrap(PDFDocument(data: target.serialized()))
            let reopenedPage = try XCTUnwrap(reopened.page(at: 0))
            let saved = try XCTUnwrap(reopenedPage.annotations.first)
            XCTAssertEqual(saved.bounds, copy.bounds)
            XCTAssertEqual(saved.isHandwrittenSignature, original.isHandwrittenSignature)
            XCTAssertTrue(saved.hasAppearanceStream)
            XCTAssertEqual(try pixels(saved, on: reopenedPage), expected)
        }
    }

    @MainActor func testAdoptedStampsAndSignaturesWithZeroWidthBorderDrawInOverlay() throws {
        PDFMetalDocument.installPageDrawing()
        let artwork = "1 0 0 rg 1 1 38 21 re f"
        let document = try XCTUnwrap(PDFDocument(data: fixture("", annotation: "/Annots [10 0 R 11 0 R]",
            extraObjects: [
                "<< /Subtype /Stamp /Rect [8 12 48 35] /Name /Approved /BS << /W 0 >> /AP << /N 12 0 R >> >>",
                "<< /Subtype /Stamp /Rect [8 38 48 61] /Name /Signature /ReaddleSignType 1 /BS << /W 0 >> /AP << /N 12 0 R >> >>",
                "<< /Type /XObject /Subtype /Form /BBox [0 0 40 23] /Length \(artwork.utf8.count) >>\nstream\n\(artwork)\nendstream"
            ])))
        let page = try XCTUnwrap(document.page(at: 0))
        let originals = page.annotations
        XCTAssertEqual(originals.count, 2)
        XCTAssertTrue(originals[1].isHandwrittenSignature)

        for original in originals {
            let appearance = try XCTUnwrap(original.importedAppearance)
            let replacement = PDFAnnotation(bounds: original.bounds, forType: .stamp, withProperties: nil)
            replacement.stampName = original.stampName
            replacement.appearance = .imported(appearance)
            if original.isHandwrittenSignature {
                XCTAssertTrue(replacement.setValue(NSNumber(value: 1), forAnnotationKey: .init(rawValue: "/SynoSignType")))
            }
            let border = PDFBorder()
            border.lineWidth = 0
            replacement.border = border
            replacement.shouldDisplay = false
            page.removeAnnotation(original)
            page.addAnnotation(replacement)

            for scale in [1, 48] {
                // At high zoom, a page-sized raster exceeds the Metal bitmap
                // budget. The stamp's own rectangle still fits.
                let width = 96 * scale
                let height = 80 * scale
                let painted = try autoreleasepool {
                    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
                    replacement.draw(with: .mediaBox, in: context)
                    let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                    return stride(from: 0, to: width * height, by: scale * 11).contains { rgba[4 * $0 + 3] != 0 }
                }
                XCTAssertTrue(painted, " stamp at \(scale) pixels per point")
            }
            XCTAssertFalse(replacement.shouldDisplay)
        }
    }
}
