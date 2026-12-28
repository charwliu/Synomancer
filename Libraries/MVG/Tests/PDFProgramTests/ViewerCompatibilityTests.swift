import CoreGraphics
import XCTest
@testable import PDFRenderer
@testable import PDFViewer
@_spi(PDFRendering) import PDFCore

final class ViewerCompatibilityTests: XCTestCase {
    private func document(knockout: Bool = false) async throws -> ViewerRevision {
        let flags = knockout ? "/K true" : ""
        let bytes = fixture("0 g 20 20 20 20 re f", annotation: "/Group << /S /Transparency /CS /DeviceRGB \(flags) >>",
                            second: "1 0 0 rg 20 20 20 20 re f")
        return try await ViewerRevision.open(URL(fileURLWithPath: "/unused"),
            snapshot: .init(data: bytes, prefix: bytes.count, diskLength: bytes.count, readOnly: true, write: nil),
            password: nil)
    }

    func testRGBTransparencyStaysOnMetal() async throws {
        let viewer = try await document()
        let strict = try await viewer.image(1, width: 240, backend: .mvg)
        let display = try await viewer.displayImage(1, width: 240)
        XCTAssertEqual(display.backend, .mvg)
        let pixels = try XCTUnwrap(display.image.dataProvider?.data) as Data
        XCTAssertEqual(pixels, try XCTUnwrap(strict.dataProvider?.data) as Data)
        XCTAssertTrue(pixels.contains(0))
        XCTAssertTrue(pixels.contains(255))
    }

    func testCompatibilityIsLimitedToOnePage() async throws {
        let viewer = try await document(knockout: true)
        let expected = try await viewer.displayImage(1, width: 240, backend: .quartz)
        let started = await viewer.renderer.startedMetal
        XCTAssertFalse(started)
        do {
            _ = try await viewer.image(1, width: 240, backend: .mvg)
            XCTFail("The strict renderer must report an unsupported knockout group")
        } catch is PDFUnsupported {}
        let first = try await viewer.displayImage(1, width: 240)
        XCTAssertEqual(first.backend, .quartz)
        let pixels = try XCTUnwrap(first.image.dataProvider?.data) as Data
        XCTAssertEqual(pixels, try XCTUnwrap(expected.image.dataProvider?.data) as Data)
        XCTAssertTrue(pixels.contains(0))
        XCTAssertTrue(pixels.contains(255))
        let second = try await viewer.displayImage(2, width: 240)
        XCTAssertEqual(second.backend, .mvg)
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
                XCTAssertEqual(display.backend, .quartz)
                let image = display.image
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
}
