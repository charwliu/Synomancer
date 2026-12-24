@_spi(Values) import CSS
import GraphicsCore
import XCTest

final class ValuesTests: XCTestCase {
    private let viewport = Size2D(width: 800, height: 600)

    private func style(_ text: String) -> CSSComputedStyle {
        CSSComputedStyle(values: ["sample": (text, "styles/book.css")])
    }

    private func length(_ text: String, basis: Double? = nil) throws -> Double {
        let context = try CSSLengthContext(basis: basis, em: 20, rem: 16, ex: 9, ch: 11, viewport: viewport)
        return try XCTUnwrap(style(text).length("sample")).resolve(in: context)
    }

    private func color(_ text: String) throws -> ColorValue {
        guard case let .value(value) = style(text).color("sample") else {
            XCTFail("Not an absolute color: \(text)")
            throw CSSError.unsupported(text)
        }
        return value
    }

    func testDeferredPercentage() throws {
        let value = try XCTUnwrap(style("50%").length("SAMPLE"))
        for (basis, expected) in [(400.0, 200.0), (120, 60), (0, 0)] {
            let context = try CSSLengthContext(basis: basis, em: 16, rem: 16, ex: 7, ch: 8, viewport: viewport)
            XCTAssertEqual(try value.resolve(in: context), expected)
        }
        XCTAssertThrowsError(try length("calc(50% - 2em)")) {
            guard case CSSError.invalidEnvironment = $0 else { return XCTFail("Wrong error: \($0)") }
        }
        XCTAssertEqual(try length("calc(50% - 2em)", basis: 400), 160)
    }

    func testAbsoluteAndFontUnits() throws {
        for unit in ["1in", "2.54cm", "25.4mm", "101.6Q", "6pc", "72pt", "96px"] {
            XCTAssertEqual(try length(unit), 96, accuracy: 1e-10)
        }
        XCTAssertEqual(try length("calc(1em + 2rem + 2ex + 3ch)"), 103)
        XCTAssertEqual(try length("-1.5e1px"), -15)
        XCTAssertEqual(try length("0"), 0)
    }

    func testFontMetricsAndLineHeightUnits() throws {
        let expression = try XCTUnwrap(CSSNumeric("calc(2cap + 1ic + 1lh + 1rlh)"))
        XCTAssertEqual(expression.fontUnits, ["cap", "ic", "lh", "rlh"])
        let context = try CSSLengthContext(basis: nil, em: 20, rem: 16, ex: 9, ch: 11, viewport: viewport,
                                           cap: 14, ic: 18, lh: 30, rlh: 24)
        XCTAssertEqual(try expression.resolve(in: context), 100)
        XCTAssertEqual(try length("calc(1cap + 1ic + 1lh + 1rlh)"), 83.2, accuracy: 1e-10)
        XCTAssertNil(CSSNumeric("1lh", allowsFontMetrics: false))
    }

    func testViewportAndMath() throws {
        XCTAssertEqual(try length("calc(10vw + 10vh + 1vmin + 1vmax)"), 154)
        XCTAssertEqual(try length("clamp(4px, min(5vw, 10em), 3rem)"), 40)
        XCTAssertEqual(try length("round(up, 21px, 10px)"), 30)
        XCTAssertEqual(try length("calc(4px * (2em / 1ch))"), 160.0 / 11, accuracy: 1e-8)
        XCTAssertEqual(try length("calc(sin(90deg) * 10px)"), 10, accuracy: 1e-8)
        XCTAssertThrowsError(try length("calc(8px * (4px / (1rem - 16px)))"))
    }

    func testInvalidValues() throws {
        for text in ["auto", "10", "1fr", "calc(1px+2px)", "calc(1px + 1deg)", "calc(1px * 1px)",
                     "calc(1px / 0)", "var(--width)", String(repeating: "calc(", count: 30) + "1px" + String(repeating: ")", count: 30)] {
            XCTAssertNil(style(text).length("sample"), text)
        }
        for bad in [Double.nan, .infinity, -1] {
            XCTAssertThrowsError(try CSSLengthContext(basis: 10, em: 16, rem: 16, ex: bad, ch: 8, viewport: viewport))
        }
        XCTAssertThrowsError(try CSSLengthContext(basis: .nan, em: 16, rem: 16, ex: 5, ch: 8, viewport: viewport))
    }

    func testSourceAndCurrentColor() throws {
        let values = CSSComputedStyle(values: ["color": ("currentColor", "base.css"), "--X": ("2em", "custom.css")])
        guard case .currentColor = values.color("COLOR") else { return XCTFail("Premature color resolution") }
        XCTAssertEqual(values["--X"]?.source, "custom.css")
        XCTAssertNil(values["--x"])
        XCTAssertNil(values.color("fill"))
        XCTAssertNil(style(String(repeating: " ", count: 4096) + "currentColor").color("sample"))
        XCTAssertEqual(style("unknown(123)")["sample"]?.tokens, "unknown(123)")
    }

    func testColorChannels() throws {
        XCTAssertEqual(try color("RebeccaPurple").channels, SIMD4(0.4, 0.2, 0.6, 1))
        XCTAssertEqual(try color("#f003").channels, SIMD4(1, 0, 0, 0.2))
        XCTAssertEqual(try color("#ff000033"), try color("#f003"))
        XCTAssertEqual(try color("transparent").channels, .zero)
        XCTAssertEqual(try color("rgb(255,0,0)"), try color("red"))
        XCTAssertEqual(try color("rgb(calc(510 / 2) 0 0 / 50%)").channels, SIMD4(1, 0, 0, 0.5))
        XCTAssertEqual(try color("hsl(.5turn 100% 50%)"), try color("cyan"))
        XCTAssertEqual(try color("hwb(240 0% 0%)"), try color("blue"))
        for bad in ["rgb(10%,0,1)", "#xyz", "hsl(90deg 20%)", "color(no-profile 1 0 0)", "rgb(1 2 3 / / 1)"] {
            XCTAssertNil(style(bad).color("sample"), bad)
        }
    }

    func testWideGamutAndPerceptual() throws {
        let p3 = try color("color(display-p3 1.2 -0.2 .75 / 25%)")
        XCTAssertEqual(p3.space, ColorSpace.displayP3)
        XCTAssertEqual(p3.channels, SIMD4(1.2, -0.2, 0.75, 0.25))
        let linear = try color("color(display-p3-linear 0.5 0 1)")
        XCTAssertEqual(linear.space, .displayP3)
        XCTAssertEqual(linear.channels.x, 0.735356983, accuracy: 1e-8)
        XCTAssertEqual(try color("color(srgb-linear 0 1 0)").space, .linearSRGB)
        let gray = try color("oklab(50% 0 0)")
        XCTAssertEqual(gray.space, .linearSRGB)
        XCTAssertEqual(gray.channels.x, 0.125, accuracy: 1e-6)
        XCTAssertEqual(try color("oklch(50% 0 180deg)"), gray)
    }
}
