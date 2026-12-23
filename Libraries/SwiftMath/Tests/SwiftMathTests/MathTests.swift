import SwiftMath
import XCTest

final class MathTests: XCTestCase {
    func testExpressionAndLimits() throws {
        let expression = try XCTUnwrap(LaTeXMath.expression(#"\frac{a}{2}"#, display: true))
        XCTAssertEqual(expression.linearText, "(a)/(2)")
        XCTAssertNil(LaTeXMath.expression(#"\frac{x}"#, display: false))
        XCTAssertNil(LaTeXMath.expression(String(repeating: "z", count: 8193), display: true))
    }

    func testUnavailableFonts() {
        let fonts = NoteMathFonts(resources: nil)
        XCTAssertNil(fonts.font(for: "x", style: .identifier, size: 17, bold: false))
    }
}
