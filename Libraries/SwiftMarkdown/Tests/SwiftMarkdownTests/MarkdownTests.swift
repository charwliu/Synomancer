import SwiftMarkdown
import XCTest

final class MarkdownTests: XCTestCase {
    func testMathProjectionPreservesSourceAndIgnoresCode() throws {
        let source = #"📚 $\frac{x}{2}$ and "$y$""#
        let text = source as NSString
        let code = text.range(of: "$y$")
        let math = MarkdownMath(source, visible: [0..<text.length], code: [code.location..<NSMaxRange(code)])
        XCTAssertEqual(math.formulas.count, 1)
        let formula = try XCTUnwrap(math.formulas.first)
        XCTAssertEqual(formula.expression?.linearText, "(x)/(2)")
        XCTAssertEqual(formula.range.lowerBound, 3)
        XCTAssertEqual(math.sourceRange(for: 0..<math.projected.utf16.count), 0..<text.length)
    }

    func testSourcePositionsAndCodeFences() throws {
        let source = "📚\r\n\r\n**中文**"
        let parsed = MarkdownParser.parseNote(source)
        let run = try XCTUnwrap(parsed.runs.first { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        let position = try XCTUnwrap(run.markdownSourcePosition)
        let range = try XCTUnwrap(MarkdownParser.SourceCoordinates(source).range(for: position))
        XCTAssertEqual((source as NSString).substring(with: NSRange(range)), "中文")
        XCTAssertEqual(MarkdownParser.sourceLineStarts(in: Array(source.utf8)), [0, 6, 8])
        XCTAssertTrue(MarkdownParser.isClosedFence("~~~swift\nlet x = 2\n~~~"))
        XCTAssertFalse(MarkdownParser.isClosedFence("~~~swift\nlet x = 2"))
    }

    func testEditingKeepsSelectionsAndRejectsLocalLinks() throws {
        let selection = [NSRange(location: 0, length: 2)]
        let bold = try XCTUnwrap(MarkdownFormatting.bold.apply(to: "笔记", selections: selection))
        XCTAssertEqual(bold.source, "**笔记**")
        XCTAssertEqual(MarkdownFormatting.bold.apply(to: bold.source, selections: bold.selections)?.source, "笔记")
        XCTAssertNil(MarkdownFormatting.link(URL(fileURLWithPath: "/tmp/a")).apply(to: "笔记", selections: selection))
    }
}
