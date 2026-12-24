@testable import SwiftMarkdown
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

    func testFoundationPresentationPreservesListStructure() {
        let parsed = MarkdownParser.parseNote("# 标题\n\n> 引用\n>\n> 3. **三**\n> 4. 四\n\n- 普通条目")
        let runs = parsed.runs
        let three = runs.first { String(parsed[$0.range].characters) == "三" }
        let four = runs.first { String(parsed[$0.range].characters) == "四" }
        XCTAssertTrue(three?.presentationIntent?.components.contains { $0.kind == .listItem(ordinal: 3) } == true)
        XCTAssertTrue(four?.presentationIntent?.components.contains { $0.kind == .listItem(ordinal: 4) } == true)
        XCTAssertTrue(three?.presentationIntent?.components.contains { $0.kind == .blockQuote } == true)
        XCTAssertTrue(three?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
        XCTAssertTrue(runs.contains { $0.presentationIntent?.components.contains { $0.kind == .unorderedList } == true })
    }

    func testFoundationTablesAndFormulas() throws {
        let source = "| 名字 | 内容 |\r\n| --- | :---: |\r\n| 👩🏽‍💻 | `a\\|b` |\r\n"
        let next = MarkdownParser.parseNote(source)
        let tables = MarkdownTable.recognized(in: source, parsed: next)
        let table = try XCTUnwrap(tables.first)
        XCTAssertEqual(table.alignments, [.left, .center])
        XCTAssertEqual(table.cellSource(row: 1, column: 0, in: source), "👩🏽‍💻")
        XCTAssertEqual(String(MarkdownTable.displayCell(table.cellSource(row: 1, column: 1, in: source)).characters), "a|b")
        XCTAssertEqual((source as NSString).substring(with: table.sourceRange), String(source.dropLast()))

        let mixed = #"""
        中文 👩🏽‍💻 $x$ and `$literal$`.

        ```swift
        let x = "$notMath$"
        ```

        $$y^2$$
        """#
        let newMath = try XCTUnwrap(MarkdownParser.math(in: mixed, parsed: MarkdownParser.parseNote(mixed)))
        XCTAssertEqual(newMath.formulas.map(\.source), ["$x$", "$$y^2$$"])
        XCTAssertEqual(newMath.sourceRange(for: 0..<newMath.projected.utf16.count), 0..<mixed.utf16.count)
    }

    func testStreamingPrefixesAndCompletedStyles() {
        let message = "中文 👩🏽‍💻 **渐进输出** and [link](https://example.com) with `$literal$`.\n\n```swift\nlet value = 1\n```"
        for end in message.indices {
            let prefix = String(message[...end])
            let parsed = MarkdownParser.parseNote(prefix)
            XCTAssertTrue(String(parsed.characters).hasPrefix("中文".prefix(min(2, prefix.count))), prefix)
            let positions = MarkdownParser.SourceCoordinates(prefix)
            for position in parsed.runs.compactMap(\.markdownSourcePosition) {
                if let range = positions.range(for: position) {
                    XCTAssertLessThanOrEqual(range.upperBound, prefix.utf16.count)
                }
            }
        }
        let parsed = MarkdownParser.parseNote(message)
        XCTAssertTrue(parsed.runs.contains { $0.link?.absoluteString == "https://example.com" })
        XCTAssertTrue(parsed.runs.contains { $0.presentationIntent?.components.contains { $0.kind == .codeBlock(languageHint: "swift") } == true })
        XCTAssertTrue(parsed.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }
}
