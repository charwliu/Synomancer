import SwiftMath
import XCTest

final class ReaderMathTests: XCTestCase {
    func testExpressionAndLimits() throws {
        let expression = try XCTUnwrap(ReaderLaTeXMath.expression(#"\frac{a}{2}"#, display: true))
        XCTAssertEqual(expression.linearText, "(a)/(2)")
        XCTAssertNil(ReaderLaTeXMath.expression(#"\frac{x}"#, display: false))
        XCTAssertNil(ReaderLaTeXMath.expression(String(repeating: "z", count: 8193), display: true))
    }

    func testUnavailableFonts() {
        let fonts = ReaderNoteMathFonts(resources: nil)
        XCTAssertNil(fonts.font(for: "x", style: .identifier, size: 17, bold: false))
    }
}
