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

    func testStandardProjectionMatchesPreviousParser() throws {
        let samples = [
            "# Head\n\nHi *em* and **bold** ~~x~~ ![alt](pic.png) [link](https://a.b)\nNew  \nend\n\n---",
            "> First\n>\n> 3. three\n> 4. four\n\nParagraph",
            "📚\r\n\r\n**中文** and e\u{301} 👩🏽‍💻",
            "A &amp; B \\* and `x  y` and <br>\n\n<div>Text</div>",
            "Plain *unfinished **partial [link](destination",
            "Quoted $x$ and `$literal$`\n\n```swift\nlet value = \"$literal$\"",
            "| A | B |\n|---|:-:|\n| x | y |",
            "| A | B |\n|---|---|\n| | y |",
            "Initial\n\n```swift note\nlet x = 1\n```"
        ]
        for source in samples {
            let previous = MarkdownParser.foundationProjection(source)
            let next = try XCTUnwrap(MarkdownProjection.parse(source))
            XCTAssertEqual(describe(next), describe(previous), source)
        }
    }

    func testTableEditsAndFormulaProjectionMatchPreviousParser() throws {
        let source = "| 名字 | 内容 |\r\n| --- | :---: |\r\n| 👩🏽‍💻 | `a\\|b` |\r\n"
        let next = MarkdownParser.parseNote(source)
        let previous = MarkdownParser.foundationProjection(source)
        compare(next, previous, label: "CRLF table with escaped pipe and Unicode")
        let tables = MarkdownTable.recognized(in: source, parsed: next)
        XCTAssertEqual(tables, MarkdownTable.recognized(in: source, parsed: previous))
        let table = try XCTUnwrap(tables.first)
        let changed = try XCTUnwrap(table.changed(.cell(row: 1, column: 0, value: "新 👩🏽‍💻"), in: source))
        XCTAssertEqual(changed, source.replacingOccurrences(of: "| 👩🏽‍💻 |", with: "| 新 👩🏽‍💻 |"))

        let mixed = #"""
        中文 👩🏽‍💻 $x$ and `$literal$`.

        ```swift
        let x = "$notMath$"
        ```

        $$y^2$$
        """#
        let oldMath = try XCTUnwrap(MarkdownParser.math(in: mixed, parsed: MarkdownParser.foundationProjection(mixed)))
        let newMath = try XCTUnwrap(MarkdownParser.math(in: mixed, parsed: MarkdownParser.parseNote(mixed)))
        XCTAssertEqual(newMath.formulas.map(\.range), oldMath.formulas.map(\.range))
        XCTAssertEqual(newMath.formulas.map(\.source), ["$x$", "$$y^2$$"])
        XCTAssertEqual(newMath.sourceRange(for: 0..<newMath.projected.utf16.count), 0..<mixed.utf16.count)
    }

    func testExistingDocumentsMatchPreviousParser() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        var upstreamDocuments = 0
        for relative in ["README.md", "docs/ChatAPI.md", "docs/LocalChat.md", "Libraries/SwiftMarkdown/DESIGN.md"] {
            let source = try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
            if MarkdownProjection.parse(source) != nil { upstreamDocuments += 1 }
            compare(MarkdownParser.parseNote(source), MarkdownParser.foundationProjection(source), label: relative)
        }
        XCTAssertGreaterThan(upstreamDocuments, 0, "The corpus must exercise the new parser.")
    }

    func testStreamingPrefixesKeepRenderedTextAndPositions() {
        let message = "中文 👩🏽‍💻 **渐进输出** and [link](https://example.com) with `$literal$`.\n\n```swift\nlet value = 1\n```"
        for end in message.indices {
            let prefix = String(message[...end])
            compare(MarkdownParser.parseNote(prefix), MarkdownParser.foundationProjection(prefix), label: prefix.debugDescription)
        }
    }

    private func compare(_ new: AttributedString, _ old: AttributedString, label: String, line: UInt = #line) {
        let actual = describe(new)
        let expected = describe(old)
        if let first = zip(actual, expected).first(where: { $0 != $1 }) {
            XCTFail("\(label): \(first.0) != \(first.1)", line: line)
        }
        XCTAssertEqual(actual.count, expected.count, label, line: line)
    }

    private func describe(_ text: AttributedString) -> [String] {
        text.runs.map { run in
            let value = String(text[run.range].characters).debugDescription
            let intents = run.presentationIntent?.components.map { String(describing: $0.kind) } ?? []
            let position = run.markdownSourcePosition.map {
                "\($0.startLine):\($0.startColumn)-\($0.endLine):\($0.endColumn)"
            } ?? "-"
            return [value, intents.joined(separator: "/"), String(run.inlinePresentationIntent?.rawValue ?? 0),
                    position, run.link?.absoluteString ?? "", run.imageURL?.absoluteString ?? ""].joined(separator: " ")
        }
    }
}
