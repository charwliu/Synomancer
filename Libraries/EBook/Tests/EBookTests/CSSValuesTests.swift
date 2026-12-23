import CoreGraphics
@testable import EBookLayout
import EBookStyles
import XCTest

final class CSSValuesTests: XCTestCase {
    func testReaderColorsPreserveNativeSpaces() throws {
        XCTAssertTrue(EBookCSSColor.isCurrent(" CurrentColor "))
        XCTAssertNil(EBookCSSColor.resolve("currentColor"))
        XCTAssertEqual(EBookCSSColor.resolve("rgb(255 0 0 / .5)"), CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
        let wide = try XCTUnwrap(EBookCSSColor.resolve("color(display-p3-linear .5 .2 .1 / 25%)"))
        XCTAssertEqual(wide.colorSpace?.name, CGColorSpace.extendedLinearDisplayP3)
        XCTAssertEqual(wide.components, [0.5, 0.2, 0.1, 0.25])
        let gray = try XCTUnwrap(EBookCSSColor.resolve("oklch(50% 0 none)"))
        XCTAssertEqual(gray.colorSpace?.name, CGColorSpace.extendedLinearSRGB)
        XCTAssertEqual(try XCTUnwrap(gray.components?.first), 0.125, accuracy: 1e-6)
    }

    func testReaderMeasurementsPreserveContextAndLimits() throws {
        let width = try XCTUnwrap(EBookCSSMeasurement("calc(50% - 1em + 1rem + 10vw)", allowsViewportUnits: true))
        XCTAssertEqual(width.resolve(relative: 300, em: 20, rem: 18, viewport: CGSize(width: 500, height: 600)), 198)
        XCTAssertNil(EBookCSSMeasurement("1vw"))
        XCTAssertNil(EBookCSSMeasurement("1ex"))
        XCTAssertNil(EBookCSSMeasurement("-1px", nonnegative: true))
        XCTAssertEqual(EBookCSSMeasurement("calc(1px - 2px)", nonnegative: true)?.resolve(relative: 0, em: 20), 0)
        XCTAssertEqual(EBookCSSMeasurement("calc(2 * 800000px)")?.resolve(relative: 0, em: 20), 1_000_000)
        XCTAssertEqual(EBookCSSMeasurement.numberOrPercentage("round(85%, 10%)"), 0.9)
    }
}
