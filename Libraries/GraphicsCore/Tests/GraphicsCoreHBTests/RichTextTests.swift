import GraphicsCore
@_spi(FontTables) @_spi(SVGLayout) import GraphicsCoreHB
import XCTest

final class RichTextTests: XCTestCase {
    private func fonts() throws -> HBFonts {
        let urls = ["Helvetica.ttc", "SFArabic.ttf"].map { URL(fileURLWithPath: "/System/Library/Fonts/" + $0) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("Requires macOS Helvetica and SF Arabic font files")
        }
        return try HBFonts(files: urls)
    }

    private func style(_ size: Double = 20, vertical: Bool = false) throws -> HBTextStyle {
        try HBTextStyle(font: FontRequest(descriptor: FontDescriptor(families: ["Helvetica", "SF Arabic"]),
            size: size, style: .normal, language: nil, script: nil, features: FontFeatures([:]),
            orientation: vertical ? .verticalRightToLeft : .horizontal))
    }

    private func whole(_ text: String) throws -> GraphicsCore.TextRange {
        try TextIndexMap(text).range(0..<text.utf16.count, in: .utf16)
    }

    func testPublicationBoldAdvancesAreScopedToAlias() throws {
        let source = try fonts()
        let normal = source.assigning(family: "Sample", unicodeRange: nil)
        let synthetic = source.assigning(family: "Sample", unicodeRange: nil, synthesizeBold: true)
        let text = try whole("A V")
        for weight in [400.0, 700.0] {
            let request = try FontRequest(descriptor: FontDescriptor(families: ["Sample"], weight: weight),
                size: 36, style: .normal, language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
            let base = HBTextStyle(font: request)
            let plain = try normal.shapeLine(text, defaultStyle: base, spans: [])
            let bold = try synthetic.shapeLine(text, defaultStyle: base, spans: [])
            XCTAssertEqual(bold.advance - plain.advance, weight == 700 ? 3 : 0, accuracy: 0.08)
            XCTAssertEqual(try normal.shapeLine(text, defaultStyle: base, spans: []).advance, plain.advance)
        }
    }

    func testInlineHalfLeadingAndShiftedRuns() throws {
        let fonts = try fonts()
        let text = try whole("aB\naB")
        var base = try style()
        let native = try fonts.layout(text, defaultStyle: base, spans: [], extent: 200)
        let bare = native[0].ascent + native[0].descent
        for height in [bare + 16, bare - 4] {
            base.lineHeight = .points(height)
            let rows = try fonts.layout(text, defaultStyle: base, spans: [], extent: 200)
            XCTAssertEqual(rows[0].origin.y, native[0].ascent + (height - bare) / 2, accuracy: 0.01)
            XCTAssertEqual(rows[1].origin.y - rows[0].origin.y, height, accuracy: 0.01)
            var up = base
            up.baselineOffset = 3
            let span = try HBSpan(range: text.source.range(1..<2, in: .utf16), style: up)
            let mixed = try fonts.layout(text, defaultStyle: base, spans: [span], extent: 200)
            XCTAssertEqual(mixed[0].ascent, rows[0].ascent + 3, accuracy: 0.01)
            XCTAssertEqual(mixed[0].descent, rows[0].descent, accuracy: 0.01)
        }
        base.lineHeight = .points(.nan)
        XCTAssertThrowsError(try fonts.layout(text, defaultStyle: base, spans: [], extent: 200))
    }

    func testBreakProbeMatchesShapedAdvance() throws {
        let fonts = try fonts()
        for vertical in [false, true] {
            for tracking in [-0.25, 1.75] {
                var base = try style(vertical: vertical)
                base.tracking = tracking
                var paragraph = HBParagraphStyle()
                paragraph.wrapByCharacter = true
                base.paragraph = paragraph
                let input = try whole("office\tABCDEF")
                let prefix = try input.source.range(0..<9, in: .utf16)
                let range = try input.source.range(7..<9, in: .utf16)
                let spans = [HBSpan(range: range, style: try style(27, vertical: vertical))]
                let reference = try fonts.shapeLine(prefix, defaultStyle: base, spans: spans)
                let rows = try fonts.layout(input, defaultStyle: base, spans: spans, extent: reference.advance)
                XCTAssertEqual(rows.first?.advance, reference.advance)
                XCTAssertEqual(rows.first?.blob.mapping?.coverage.bounds, prefix.bounds)
                let narrower = try fonts.layout(input, defaultStyle: base, spans: spans,
                                                extent: reference.advance.nextDown)
                XCTAssertLessThan(try XCTUnwrap(narrower.first?.advance), reference.advance)
            }
        }
    }

    func testRepeatedBreakProbesPreserveContextAndFallback() throws {
        let fonts = try fonts()
        var base = try style()
        var paragraph = HBParagraphStyle()
        paragraph.wrapByCharacter = true
        base.paragraph = paragraph
        for sample in ["office AVATAR", "é e\u{301} é e\u{301}", "abc مرحبا abc", "12345\t123"] {
            let input = try whole(sample + "WWW")
            let prefix = try input.source.range(0..<sample.utf16.count, in: .utf16)
            let reference = try fonts.shapeLine(prefix, defaultStyle: base, spans: [])
            let rows = try fonts.layout(input, defaultStyle: base, spans: [], extent: reference.advance)
            XCTAssertEqual(rows.first?.blob.mapping?.coverage.bounds, prefix.bounds, sample)
            XCTAssertEqual(rows.first?.advance, reference.advance, sample)
        }
    }

    func testStyledGeometryAndSourceUnits() throws {
        let fonts = try fonts()
        let source = TextIndexMap("🙂aBCd")
        let input = try source.range(4..<8, in: .utf8)
        let range = try source.range(3..<5, in: .utf16)
        var raised = try style(32)
        raised.baselineOffset = 12
        raised.tracking = 3
        raised.link = "#target"
        raised.underline = true
        raised.foreground = try ColorValue(SIMD4(1, 0, 0, 1), in: .sRGB)
        let line = try fonts.layout(input, defaultStyle: style(), spans: [.init(range: range, style: raised)],
                                    extent: 500)[0]
        XCTAssertEqual(line.blob.runs.map(\.fontSize), [20, 32, 20])
        XCTAssertEqual(line.fragments.map(\.range.bounds), [4..<5, 5..<7, 7..<8])
        let middle = line.fragments[1]
        XCTAssertEqual(middle.style.link, "#target")
        XCTAssertTrue(middle.style.underline)
        XCTAssertEqual(middle.style.foreground, raised.foreground)
        XCTAssertEqual(line.ascent, -middle.bounds.origin.y, accuracy: 0.001)
        let plain = try fonts.layout(range, request: raised.font, extent: 500)[0]
        XCTAssertEqual(middle.bounds.size.width, plain.advance + 6, accuracy: 0.001)
        XCTAssertEqual(line.blob.runs[1].glyphs[0].position.y, -12, accuracy: 0.001)
        let stops = try line.carets(at: source.range(3..<3, in: .utf16))
        XCTAssertEqual(Set(stops.map(\.position.y)), [0, -12])
        XCTAssertEqual(try line.selection(range)[0].contours[0][0], middle.bounds.origin)
        XCTAssertNil(try line.hitTest(Point2D(x: 1, y: -line.ascent + 1), nearest: false))
        let point = Point2D(x: middle.bounds.origin.x + 1, y: -line.ascent + 1)
        XCTAssertEqual(try line.hitTest(point, nearest: false)?.sources.first?.bounds, 5..<6)
    }

    func testExplicitDirectionKeepsSourceOffsetsAcrossFallbackRuns() throws {
        let fonts = try fonts()
        let source = TextIndexMap("😀ABبجCD!")
        let range = try source.range(1..<7, in: .unicodeScalar)
        let font = try style().font
        for (direction, forced, expected) in [
            (HBDirection.leftToRight, false, [1, 2, 4, 3, 5, 6]),
            (.rightToLeft, false, [5, 6, 4, 3, 1, 2]),
            (.leftToRight, true, [1, 2, 3, 4, 5, 6]),
            (.rightToLeft, true, [6, 5, 4, 3, 2, 1])
        ] {
            let blob = try fonts.shape(range, request: font, direction: direction, overrideDirection: forced)
            let mapping = try XCTUnwrap(blob.mapping)
            XCTAssertEqual(mapping.coverage, range)
            XCTAssertEqual(mapping.clusters.map(\.source.bounds.lowerBound), expected)
        }
    }

    func testBidiAcrossStyleBoundaries() throws {
        let fonts = try fonts()
        let text = try whole("aبج12z")
        let span = try text.source.range(2..<4, in: .unicodeScalar)
        var ink = try style()
        ink.strikethrough = true
        let line = try fonts.layout(text, defaultStyle: style(), spans: [.init(range: span, style: ink)],
                                    extent: 500)[0]
        let plain = try fonts.shape(text, request: ink.font)
        XCTAssertEqual(line.mapping.clusters.map(\.source.bounds.lowerBound), [0, 3, 4, 2, 1, 5])
        XCTAssertEqual(line.blob.runs.flatMap(\.glyphs).map(\.id), plain.runs.flatMap(\.glyphs).map(\.id))
        XCTAssertEqual(line.fragments.filter(\.style.strikethrough).map(\.range.bounds), [3..<4, 2..<3])
        XCTAssertEqual(try line.selection(span).count, 2)
    }

    func testPreservedTabsAndHardBreaks() throws {
        let fonts = try fonts()
        var base = try style()
        var paragraph = HBParagraphStyle()
        paragraph.allowsWrapping = false
        base.paragraph = paragraph
        base.tabInterval = 40
        let input = try whole("a\tb\tc\nd e f")
        let rows = try fonts.layout(input, defaultStyle: base, spans: [], extent: 24)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.fragments.filter { $0.runIndex == nil }.map { $0.bounds.origin.x + $0.bounds.size.width }, [40, 80])
        base.tabInterval = 0
        let zero = try fonts.layout(whole("\tX"), defaultStyle: base, spans: [], extent: 24)
        XCTAssertEqual(zero.first?.fragments.first?.bounds.size.width, 0)
        base.tabInterval = -1
        XCTAssertThrowsError(try fonts.layout(input, defaultStyle: base, spans: [], extent: 24))
    }

    func testTabAndAttachment() throws {
        let fonts = try fonts()
        let text = try whole("a\t\u{fffc}b")
        let range = try text.source.range(2..<3, in: .utf16)
        for vertical in [false, true] {
            var base = try style(vertical: vertical)
            var paragraph = HBParagraphStyle()
            paragraph.tabStops = [48, 96]
            base.paragraph = paragraph
            var object = base
            object.attachment = try HBAttachment(id: "figure", advance: 30, ascent: 32, descent: 7)
            let spans = [HBSpan(range: range, style: object)]
            let line = try fonts.layout(text, defaultStyle: base, spans: spans, extent: 140)[0]
            XCTAssertEqual(line.fragments.map(\.runIndex), [0, nil, nil, 1])
            XCTAssertEqual(line.blob.runs.flatMap(\.glyphs).count, 2)
            let box = line.fragments[2].bounds
            XCTAssertEqual(box.origin, vertical ? Point2D(x: -32, y: 48) : Point2D(x: 48, y: -32))
            XCTAssertEqual(box.size, vertical ? Size2D(width: 39, height: 30) : Size2D(width: 30, height: 39))
            XCTAssertEqual(line.ascent, 32)
            let hit = try line.hitTest(vertical ? Point2D(x: 0, y: 70) : Point2D(x: 70, y: 0), nearest: false)
            XCTAssertEqual(hit?.sources, [range])
            XCTAssertEqual(hit?.caret.point.bounds, 3..<3)
            XCTAssertEqual(try line.selection(range)[0].contours[0][0], box.origin)
            let rows = try fonts.layout(text, defaultStyle: base, spans: spans, extent: 60)
            XCTAssertEqual(rows.map(\.consumed.bounds), [0..<2, 2..<4])
        }
    }

    func testLastLineAlignmentAndBoundedCompression() throws {
        let fonts = try fonts()
        let input = try whole("ab cd")
        let base = try style()
        var paragraph = HBParagraphStyle()
        paragraph.alignment = .justified
        func lines(_ width: Double) throws -> [HBLine] {
            try fonts.layout(input, defaultStyle: base, spans: [], extent: width, paragraph: paragraph)
        }
        let width = try XCTUnwrap(lines(200).first).advance
        XCTAssertEqual(try lines(200)[0].origin.x, 0)
        XCTAssertEqual(try lines(width - 0.5).count, 1)
        XCTAssertGreaterThan(try lines(width - 8).count, 1)
        paragraph.lastLineAlignment = .center
        XCTAssertEqual(try lines(200)[0].origin.x, (200 - width) / 2, accuracy: 0.001)
        paragraph.lastLineAlignment = .justified
        XCTAssertEqual(try lines(200)[0].advance, 200, accuracy: 0.001)
    }

    func testJustifiedFrameDoesNotDiscardLinesAtFractionalWidths() throws {
        let fonts = try fonts()
        let input = try whole(String(repeating: "In 2021, Bezos kicked himself upstairs to become Amazon’s chairman. ", count: 4))
        var paragraph = HBParagraphStyle()
        paragraph.alignment = .justified
        for width in [337.1, 409.25, 516.3, 586.0, 592.5] {
            let style = try style(17.3)
            let lines = try fonts.layout(input, defaultStyle: style, spans: [], extent: width, paragraph: paragraph)
            let frame = try fonts.frame(input, defaultStyle: style,
                path: HBTextPath(rect: Rect2D(origin: .init(x: 0, y: 0), size: .init(width: width, height: 600)), excluding: []), paragraph: paragraph)
            XCTAssertEqual(frame.lines.map(\.consumed.bounds), lines.map(\.consumed.bounds), "width \(width)")
        }
    }

    func testParagraphSpacingIndentsAndJustification() throws {
        let fonts = try fonts()
        let input = try whole("ab cd ef gh\nab")
        var paragraph = HBParagraphStyle()
        paragraph.firstLineHeadIndent = 10
        paragraph.headIndent = 4
        paragraph.tailIndent = 5
        paragraph.spacingBefore = 3
        paragraph.spacingAfter = 7
        paragraph.minimumLineHeight = 40
        paragraph.lineSpacing = 2
        paragraph.alignment = .justified
        let lines = try fonts.layout(input, defaultStyle: style(), spans: [], extent: 80, paragraph: paragraph)
        XCTAssertEqual(lines.map(\.origin.x), [10, 4, 10])
        XCTAssertEqual(lines[0].advance, 65, accuracy: 0.001)
        XCTAssertEqual(lines[0].mapping.carets.last?.position.x, 65)
        XCTAssertLessThan(lines[1].advance, 71)
        XCTAssertEqual(lines[1].origin.y - lines[0].origin.y, 42, accuracy: 0.001)
        XCTAssertEqual(lines[2].origin.y - lines[1].origin.y, 50, accuracy: 0.001)
        paragraph.alignment = .natural
        let rtl = try fonts.layout(whole("بج"), defaultStyle: style(), spans: [], extent: 200, paragraph: paragraph)[0]
        XCTAssertEqual(rtl.origin.x + rtl.advance, 190, accuracy: 0.001)
    }

    func testInvalidOverrides() throws {
        let fonts = try fonts()
        let input = try whole("e\u{301}b")
        let base = try style()
        func check(_ range: GraphicsCore.TextRange, _ style: HBTextStyle) throws {
            _ = try fonts.layout(input, defaultStyle: base, spans: [.init(range: range, style: style)], extent: 100)
        }
        XCTAssertThrowsError(try check(whole("x"), base))
        XCTAssertThrowsError(try check(input.source.range(1..<3, in: .utf16), base))
        XCTAssertThrowsError(try check(input, style(vertical: true)))
        var invalid = base
        invalid.tracking = .infinity
        XCTAssertThrowsError(try check(input, invalid))
        let span = HBSpan(range: input, style: base)
        XCTAssertThrowsError(try fonts.layout(input, defaultStyle: base, spans: [span, span], extent: 100))
        invalid = base
        invalid.attachment = try HBAttachment(id: "a", advance: 1, ascent: 2, descent: 3)
        XCTAssertThrowsError(try check(input, invalid))
        var paragraph = HBParagraphStyle()
        paragraph.tabStops = [40, 10]
        XCTAssertThrowsError(try fonts.layout(input, defaultStyle: base, spans: [], extent: 100, paragraph: paragraph))
    }
}

extension RichTextTests {
    func testAttributedSnapshotAndDecorationMetrics() throws {
        let text = NSMutableAttributedString(string: "one two")
        let base = try style()
        let red = try ColorValue(SIMD4(1, 0, 0, 1), in: .sRGB)
        text.addAttributes([.hbFont: try style(27).font, .hbForeground: red, .hbUnderline: true,
                            .hbBaselineOffset: 4.0], range: NSRange(location: 0, length: 3))
        text.addAttributes([.hbLink: "#one", .hbStrikethrough: true], range: NSRange(location: 1, length: 2))
        let snapshot = try HBAttributedText(text, defaultStyle: base)
        text.mutableString.setString("changed")
        let line = try snapshot.framesetter(fonts: fonts(), extent: 200).lines[0]
        XCTAssertEqual(line.mapping.coverage.source.text, "one two")
        XCTAssertEqual(line.fragments.map(\.style.font.size), [27, 27, 20])
        let fragment = line.fragments[1]
        XCTAssertEqual(fragment.style.link, "#one")
        XCTAssertEqual(fragment.style.foreground, red)
        let underline = try XCTUnwrap(fragment.underlineBounds)
        let strike = try XCTUnwrap(fragment.strikethroughBounds)
        XCTAssertGreaterThan(underline.size.height, 0)
        XCTAssertGreaterThan(underline.origin.y, strike.origin.y)
        XCTAssertEqual(underline.size.width, fragment.bounds.size.width)
        XCTAssertNil(line.fragments[2].underlineBounds)
        text.addAttribute(.hbFont, value: "invalid", range: NSRange(location: 0, length: 1))
        XCTAssertThrowsError(try HBAttributedText(text, defaultStyle: base))
    }

    func testFramePaginationAndGlobalGeometry() throws {
        let fonts = try fonts()
        let input = try whole("ab\ncd\nef")
        let origin = Point2D(x: 30, y: 50)
        for vertical in [false, true] {
            var settings = HBParagraphStyle()
            settings.minimumLineHeight = 40
            let setter = try HBFramesetter(fonts: fonts, input: input, defaultStyle: style(vertical: vertical),
                                                spans: [], extent: 180, paragraph: settings)
            let tiny = try setter.frame(capacity: 10)
            XCTAssertTrue(tiny.lines.isEmpty)
            XCTAssertEqual(tiny.visibleRange.bounds, 0..<0)
            let page = try setter.frame(capacity: 80, origin: origin)
            XCTAssertEqual(page.visibleRange.bounds, 0..<6)
            XCTAssertEqual(page.nextLineIndex, 2)
            let last = try setter.frame(startingAt: page.nextLineIndex, capacity: 80, origin: origin)
            XCTAssertEqual(last.visibleRange.bounds, 6..<8)
            XCTAssertEqual(last.lines[0].origin, page.lines[0].origin)
            let first = page.lines[0].origin
            let second = page.lines[1].origin
            XCTAssertEqual(vertical ? first.x - second.x : second.y - first.y, 40, accuracy: 0.001)
            let point = try input.source.range(3..<3, in: .utf16)
            let caret = try XCTUnwrap(page.carets(at: point).first)
            XCTAssertEqual(caret.position, second)
            XCTAssertEqual(try page.hitTest(second, nearest: false)?.caret.point, point)
            let selection = try page.selection(input)
            XCTAssertEqual(selection.count, 4)
            XCTAssertGreaterThanOrEqual(selection[0].contours[0][0].x, origin.x)
            XCTAssertGreaterThanOrEqual(selection[0].contours[0][0].y, origin.y)
            XCTAssertThrowsError(try setter.frame(startingAt: 4, capacity: 80))
        }
    }
}

extension RichTextTests {
    func testParagraphOverridesAndLegacyLineSpacing() throws {
        let fonts = try fonts()
        let input = try whole("a\na")
        let plain = try fonts.layout(input, request: style().font, extent: 150)
        let spaced = try fonts.layout(input, request: style().font, extent: 150, lineSpacing: 9)
        XCTAssertEqual(spaced[1].origin.y - plain[1].origin.y, 9, accuracy: 0.001)
        var last = try style()
        var paragraph = HBParagraphStyle()
        paragraph.alignment = .end
        paragraph.tailIndent = 7
        last.paragraph = paragraph
        let span = HBSpan(range: try input.source.range(2..<3, in: .utf16), style: last)
        let lines = try fonts.layout(input, defaultStyle: style(), spans: [span], extent: 150)
        XCTAssertEqual(lines[0].origin.x, 0)
        XCTAssertEqual(lines[1].origin.x + lines[1].advance, 143, accuracy: 0.001)
    }
}

extension RichTextTests {
    private func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [PathElement2D] {
        [.move(.init(x: x, y: y)), .line(.init(x: x + width, y: y)),
         .line(.init(x: x + width, y: y + height)), .line(.init(x: x, y: y + height)), .close]
    }

    func testOverlappingFloatExclusions() throws {
        func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Rect2D {
            .init(origin: .init(x: x, y: y), size: .init(width: w, height: h))
        }
        let path = try HBTextPath(rect: rect(10, 15, 220, 64), excluding: [
            rect(110, 18, 30, 5), rect(90, 19, 30, 4), rect(-10, 45, 500, 34)])
        let frame = try fonts().frame(whole(String(repeating: "abc ", count: 40)), defaultStyle: style(),
                                      path: path)
        XCTAssertEqual(frame.lines.prefix(2).map(\.origin.x), [10, 140])
        XCTAssertTrue(frame.lines.allSatisfy { $0.origin.y < 45 })
    }

    func testPathHoleBetweenScanlinesAndResume() throws {
        let fonts = try fonts()
        let input = try whole(String(repeating: "abc ", count: 40))
        let path = try HBTextPath(box(10, 15, 220, 64) + box(90, 19, 50, 4))
        var settings = HBParagraphStyle()
        settings.minimumLineHeight = 30
        settings.firstLineHeadIndent = 8
        let frame = try fonts.frame(input, defaultStyle: style(), path: path, paragraph: settings)
        XCTAssertEqual(frame.lines.count, 3)
        XCTAssertEqual(frame.lines.map(\.origin.x), [18, 140, 10])
        XCTAssertEqual(frame.lines[0].origin.y, frame.lines[1].origin.y)
        XCTAssertLessThanOrEqual(frame.lines[0].advance, 72)
        XCTAssertNil(try frame.hitTest(Point2D(x: 100, y: 20), nearest: false))
        XCTAssertLessThan(frame.visibleRange.bounds.upperBound, input.bounds.upperBound)
        let next = try fonts.frame(input, defaultStyle: style(), path: path,
                                   startingAt: frame.visibleRange.bounds.upperBound, paragraph: settings)
        XCTAssertEqual(next.visibleRange.bounds.lowerBound, frame.visibleRange.bounds.upperBound)
        XCTAssertEqual(next.lines.first?.origin.x, 10)
        let small = try fonts.frame(input, defaultStyle: style(), path: HBTextPath(box(0, 0, 1, 50)))
        XCTAssertTrue(small.visibleRange.bounds.isEmpty)
        XCTAssertThrowsError(try HBTextPath([]))
    }

    func testCurvedVerticalPathAndWinding() throws {
        let fonts = try fonts()
        let input = try whole(String(repeating: "abcd", count: 40))
        let outline: [PathElement2D] = [
            .move(.init(x: 10, y: 0)), .quad(.init(x: 70, y: 60), .init(x: 130, y: 0)),
            .line(.init(x: 130, y: 160)), .line(.init(x: 10, y: 160)), .close
        ]
        let path = try HBTextPath(outline)
        let shape = try PathMeasure(outline, tolerance: 0.1)
        let frame = try fonts.frame(input, defaultStyle: style(vertical: true), path: path)
        XCTAssertGreaterThan(frame.lines.count, 2)
        XCTAssertGreaterThan(frame.lines[0].origin.x, frame.lines[1].origin.x)
        XCTAssertGreaterThan(frame.lines[1].origin.y, frame.lines[0].origin.y)
        for line in frame.lines {
            for x in [line.origin.x - line.ascent, line.origin.x + line.descent] {
                for y in [line.origin.y + 0.001, line.origin.y + line.advance - 0.001] {
                    XCTAssertTrue(shape.contains(Point2D(x: x, y: y), rule: .evenOdd))
                }
            }
        }
        let nested = box(0, 0, 220, 60) + box(70, 0, 60, 60)
        let filled = try fonts.frame(input, defaultStyle: style(), path: HBTextPath(nested, rule: .nonZero))
        XCTAssertGreaterThan(try XCTUnwrap(filled.lines.first).advance, 150)
    }

    func testRubyReservesWidthAndHeightAndKeepsSource() throws {
        let file = URL(fileURLWithPath: "/System/Library/Fonts/Hiragino Sans GB.ttc")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Requires Hiragino Sans GB") }
        let fonts = try HBFonts(files: [file])
        let source = TextIndexMap("漢字文")
        let range = try source.range(0..<2, in: .utf16)
        let input = try source.range(0..<9, in: .utf8)
        for vertical in [false, true] {
            var base = try style(20, vertical: vertical)
            let normal = base
            base.ruby = try HBRuby("かんじかな", font: style(12, vertical: vertical).font, gap: 2)
            let spans = [HBSpan(range: range, style: base)]
            let rows = try fonts.layout(input, defaultStyle: normal, spans: spans, extent: 65)
            let line = try XCTUnwrap(rows.first)
            let note = try XCTUnwrap(line.supplements.first)
            XCTAssertEqual(note.kind, .ruby)
            XCTAssertEqual(note.source.bounds, 0..<6)
            XCTAssertEqual(note.blob.mapping?.coverage.source.text, "かんじかな")
            XCTAssertEqual(line.consumed.bounds, 0..<6)
            XCTAssertEqual(line.advance, 60, accuracy: 0.01)
            XCTAssertEqual(line.mapping.clusters.count, 2)
            let rect = note.bounds
            if vertical {
                XCTAssertEqual(rect.origin.x, 12, accuracy: 0.01)
                XCTAssertEqual(line.descent, 24, accuracy: 0.01)
            } else {
                XCTAssertEqual(line.ascent, -rect.origin.y, accuracy: 0.01)
            }
            let point = Point2D(x: rect.origin.x + 1, y: rect.origin.y + 1)
            XCTAssertEqual(try line.hitTest(point, nearest: false)?.sources, [note.source])
            XCTAssertEqual(try line.selection(range).last?.contours[0][0], rect.origin)
            let page = try fonts.frame(input, defaultStyle: normal, spans: spans, path: HBTextPath(box(0, 0, 28, 28)))
            XCTAssertTrue(page.lines.isEmpty)
        }
    }

    func testDictionaryAndDiscretionaryHyphens() throws {
        let fonts = try fonts()
        let base = try style()
        let soft = try whole("ty\u{ad}pography")
        let width = try fonts.layout(whole("ty-"), request: base.font, extent: 500)[0].advance
        let wrapped = try fonts.layout(soft, defaultStyle: base, spans: [], extent: width + 0.2)
        let first = try XCTUnwrap(wrapped.first)
        XCTAssertEqual(first.consumed.bounds, 0..<3)
        XCTAssertEqual(first.supplements.first?.kind, .hyphen)
        XCTAssertEqual(first.advance, width, accuracy: 0.01)
        XCTAssertTrue(try fonts.layout(soft, request: base.font, extent: 500)[0].supplements.isEmpty)
        var disabled = HBParagraphStyle()
        disabled.hyphenation = .disabled
        let unhyphenated = try fonts.layout(soft, defaultStyle: base, spans: [], extent: width + 0.2, paragraph: disabled)
        XCTAssertTrue(unhyphenated.allSatisfy { $0.supplements.isEmpty })
        guard HBHyphenation.available(for: "en-US") else { throw XCTSkip("English dictionary unavailable") }
        let input = try whole("typography")
        var paragraph = HBParagraphStyle()
        paragraph.hyphenation = .automatic(language: "en-US")
        let lines = try fonts.layout(input, defaultStyle: base, spans: [], extent: 65, paragraph: paragraph)
        let dash = try XCTUnwrap(lines.first?.supplements.first)
        XCTAssertEqual(dash.kind, .hyphen)
        XCTAssertEqual(dash.blob.mapping?.coverage.source.text, "-")
        XCTAssertLessThanOrEqual(lines[0].advance, 65)
        XCTAssertEqual(lines[0].consumed.bounds.upperBound, lines[1].consumed.bounds.lowerBound)
        XCTAssertEqual(lines.reduce(0) { $0 + $1.consumed.bounds.count }, input.bounds.count)
        XCTAssertEqual(try lines[0].hitTest(dash.origin, nearest: false)?.caret.point.bounds.lowerBound,
                       lines[0].consumed.bounds.upperBound)
        XCTAssertTrue(try fonts.layout(input, request: base.font, extent: 65)[0].supplements.isEmpty)
    }
}
