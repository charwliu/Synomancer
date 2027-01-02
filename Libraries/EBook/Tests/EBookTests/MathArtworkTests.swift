import XCTest
import GraphicsCore
import EBookStyles
import PublicationCore
@testable import EBookLayout

final class MathArtworkTests: XCTestCase {
    func testMathMLAlignsEquationsAcrossSpanningRows() throws {
        let source = """
            <mtable columnalign="center left">
              <mtr><mtd columnalign="right"><mi>x</mi></mtd><mtd><mo>=</mo><mn>1</mn></mtd></mtr>
              <mtr><mtd columnalign="left" columnspan="2"><mtext>Subtract the second equation from the first equation.</mtext></mtd></mtr>
              <mtr columnalign="right left">
                <mtd><mn>21</mn><mi>x</mi><mo>+</mo><mi>y</mi></mtd><mtd><mo>=</mo><mo>−</mo><mn>24</mn></mtd>
              </mtr>
            </mtable>
            """
        let expression = try XCTUnwrap(EBookMathExpression.parse(EBookMarkup.read(Data(source.utf8))))
        let ink = try SRGBA(0, 0, 0, 1)
        let math = EBookMathLayout(expression, family: "Times", size: 22, ink: ink, display: true)
        let origins = math.drawing.compactMap { item -> Point2D? in
            if case let .group(_, origin) = item { return origin }
            return nil
        }
        XCTAssertEqual(origins.count, 5)
        let firstEqual = try XCTUnwrap(origins.dropFirst().first?.x)
        let lastEqual = try XCTUnwrap(origins.last?.x)
        let shortOperand = EBookMathLayout(.token("x", .identifier), family: "Times", size: 22, ink: ink, display: false)
        XCTAssertEqual(firstEqual, lastEqual, accuracy: 0.01)
        XCTAssertEqual(firstEqual - origins[0].x - shortOperand.width, 22 * 0.6, accuracy: 0.01)
        XCTAssertGreaterThan(origins[0].x, origins[3].x)
        XCTAssertEqual(origins[2].x, 0, accuracy: 0.01)
        XCTAssertLessThan(firstEqual, math.width / 2)
    }

    func testNestedMathMLFencesStretchAroundFractions() throws {
        let source = """
            <math xmlns="http://www.w3.org/1998/Math/MathML">
              <mtable><mtr><mtd><mi>S</mi></mtd><mtd><mo>=</mo>
                <mfenced open="{" close="}" separators="">
                  <mrow>
                    <mfenced separators="">
                      <mrow><mfrac><msqrt><mn>3</mn></msqrt><mn>2</mn></mfrac>
                        <mo>,</mo><mfrac><mn>1</mn><mn>2</mn></mfrac></mrow>
                    </mfenced>
                    <mo>,</mo>
                    <mfenced>
                      <mrow><mo>−</mo><mfrac><msqrt><mn>3</mn></msqrt><mn>2</mn></mfrac></mrow>
                      <mrow><mo>−</mo><mfrac><mn>1</mn><mn>2</mn></mfrac></mrow>
                    </mfenced>
                  </mrow>
                </mfenced>
              </mtd></mtr></mtable>
            </math>
            """
        let expression = try XCTUnwrap(EBookMathExpression.parse(EBookMarkup.read(Data(source.utf8))))
        XCTAssertTrue(expression.linearText.contains("{((sqrt(3))/(2),(1)/(2)),(−(sqrt(3))/(2),−(1)/(2))}"))

        let math = EBookMathLayout(expression, family: "Times", size: 22, ink: try SRGBA(0, 0, 0, 1), display: true)
        var builder = EBookPageArtwork.Builder()
        try math.appendArtwork(to: &builder, baseline: .init(x: 0, y: 80), scale: 1)
        let stretched = builder.commands.filter {
            if case let .transform(transform) = $0 { return transform.a == 1 && transform.d > 1 }
            return false
        }
        XCTAssertEqual(stretched.count, 6)
    }

    func testRightScriptsStayNearTheBaseWithoutCrowdingPairedScripts() throws {
        let size = 32.0
        let ink = try SRGBA(0, 0, 0, 1)
        let variable = EBookMathExpression.token("x", .identifier)
        let digit = EBookMathExpression.token("2", .text)
        func layout(_ expression: EBookMathExpression, size: Double) -> EBookMathLayout {
            EBookMathLayout(expression, family: "Helvetica", size: size, ink: ink, display: false)
        }
        func positions(_ expression: EBookMathExpression) -> [Point2D] {
            layout(expression, size: size).drawing.compactMap {
                if case let .group(_, origin) = $0 { return origin }
                return nil
            }
        }

        let upper = try XCTUnwrap(positions(.script(variable, sub: nil, sup: digit)).last)
        let lower = try XCTUnwrap(positions(.script(variable, sub: digit, sup: nil)).last)
        XCTAssertTrue((-0.51 * size ... -0.32 * size).contains(upper.y))
        XCTAssertTrue((0.14 * size ... 0.26 * size).contains(lower.y))
        XCTAssertLessThan(upper.x - layout(variable, size: size).width, 0.06 * size)
        XCTAssertEqual(upper.x, lower.x, accuracy: 0.01)

        let paired = positions(.script(variable, sub: digit, sup: digit))
        let compactDigit = layout(digit, size: size * 0.72)
        XCTAssertEqual(paired.count, 3)
        let pairedUpper = try XCTUnwrap(paired.dropFirst().first)
        let pairedLower = try XCTUnwrap(paired.last)
        XCTAssertGreaterThan(pairedLower.y - compactDigit.ascent, pairedUpper.y + compactDigit.descent)
    }

    func testRadicalFractionAndOverlineRetainVectorInk() throws {
        let ink = try SRGBA(0.1, 0.3, 0.7, 0.8)
        let math = EBookMathLayout(.radical(.fraction(.overline(.token("x", .identifier)),
            .token("2", .text), rule: 1), index: nil), family: "Times", size: 22, ink: ink, display: true)
        var builder = EBookPageArtwork.Builder()
        try math.appendArtwork(to: &builder, baseline: .init(x: 8, y: 42), scale: 1.5)
        var rules = 0, paths = 0
        for command in builder.commands {
            switch command {
            case let .fill(color, rect):
                XCTAssertEqual(color, ink)
                XCTAssertGreaterThan(rect.size.width, 0)
                rules += 1
            case let .fillPath(color, path):
                XCTAssertEqual(color, ink)
                XCTAssertFalse(path.isEmpty)
                paths += 1
            default: break
            }
        }
        XCTAssertEqual(rules, 2)
        XCTAssertGreaterThanOrEqual(paths, 3)
    }
}
