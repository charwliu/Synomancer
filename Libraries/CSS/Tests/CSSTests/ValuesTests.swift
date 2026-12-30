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

extension ValuesTests {
    func testAbsoluteColorProfiles() throws {
        // Independent linear values from chromaticities and D65/D50 white points.
        let samples: [(String, SIMD3<Double>)] = [
            ("rec2020 0.4203502 0.5829114 0.5022449", SIMD3(0.032592771007, 0.293037923656, 0.184443910701)),
            ("a98-rgb 0.3616266 0.5722774 0.4687185", SIMD3(0.032592700455, 0.293037958229, 0.184443866627)),
            ("prophoto-rgb 0.3353498 0.4775274 0.4028578", SIMD3(0.032593498592, 0.293038856241, 0.184443703807)),
            ("xyz-d50 0.1534665 0.2285077 0.1606136", SIMD3(0.032592680247, 0.293037944680, 0.184443900002)),
            ("xyz 0.1515153 0.2298175 0.2108785", SIMD3(0.032592685413, 0.293037989127, 0.184443900931))
        ]
        for (sample, expected) in samples {
            let value = try color("color(\(sample) / 40%)")
            XCTAssertEqual(value.space, .linearSRGB)
            for i in 0..<3 { XCTAssertEqual(value.channels[i], expected[i], accuracy: 1e-10, sample) }
            XCTAssertEqual(value.channels.w, 0.4)
        }
        XCTAssertEqual(try color("color(xyz 10% 20% 30%)"), try color("color(xyz-d65 .1 .2 .3)"))
        for (profile, encoded, linear) in [("rec2020", -0.5, -pow(0.5, 2.4)),
                                           ("a98-rgb", 1.2, pow(1.2, 563.0 / 256)),
                                           ("prophoto-rgb", -0.02, -0.02 / 16)] {
            let value = try color("color(\(profile) \(encoded) \(encoded) \(encoded) / 0)")
            for i in 0..<3 { XCTAssertEqual(value.channels[i], linear, accuracy: 1e-12) }
            XCTAssertEqual(value.channels.w, 0)
        }
    }

    func testCIELabAndLCH() throws {
        let gray = try color("lab(50% 0 0)")
        for i in 0..<3 {
            XCTAssertEqual(gray.channels[i], pow(66.0 / 116, 3), accuracy: 1e-12)
            XCTAssertEqual(try color("lab(4 none none)").channels[i], 108.0 / 24389, accuracy: 1e-12)
        }
        XCTAssertEqual(try color("lch(50 -10 90deg)"), gray)
        XCTAssertEqual(try color("lab(120 20% -20%)"), try color("lab(100 25 -25)"))
        XCTAssertEqual(try color("lch(50% 20% .5turn)"), try color("lch(50 30 180)"))
        XCTAssertEqual(try color("lab(-1 0 0 / none)").channels, .zero)
        for bad in ["lab(0,0,0)", "lch(50 10 50%)", "lab(10 1deg 0)", "color(xyz 1 2)",
                    "color(rec2020 1,0,0)", "color(wrong 0 0 0)"] {
            XCTAssertNil(CSSColorParser.resolve(bad), bad)
        }
    }
}
