@_spi(Parsing) import CSS
import GraphicsCore
import XCTest

private struct Tree: CSSElementTree {
    var inline: String?
    var cyclic = false
    var linkState: CSSInteraction?
    func interaction(_ id: Int) -> CSSInteraction { id == 3 ? linkState ?? [] : [] }
    func name(_ id: Int) -> (namespace: String?, local: String) {
        if id == 3, linkState != nil { return (nil, "a") }
        return (id == 4 ? "urn:svg" : nil, ["body", "section", "p", "p", "linearGradient"][id])
    }
    func attribute(_ local: String, namespace: String?, of id: Int) -> String? {
        switch (id, local, namespace) {
        case (0, "lang", nil): "zh-Hant"
        case (2, "hidden", nil): ""
        case (3, "class", nil): "selected foo:bar"
        case (3, "href", nil) where linkState != nil: "#top"
        case (3, "id", nil): "x"
        case (3, "title", nil): "a,b"
        case (3, "style", nil): inline
        case (4, "href", "urn:links"): "Asset"
        default: nil
        }
    }
    func parent(_ id: Int) -> Int? {
        if cyclic { return id }
        return id == 0 ? nil : id == 1 ? 0 : 1
    }
    func children(_ id: Int) -> [Int] { id == 0 ? [1] : id == 1 ? [2, 3, 4] : [] }
    func presentation(_ id: Int) -> [String: String] { ["fill": "orange", "stroke": "green"] }
}

@MainActor
final class CascadeTests: XCTestCase {
    private func cascade(_ text: String, profile: CSSProfile = .xhtml) throws -> CSSCascade {
        try CSSCascade(sheets: [CSSSheet(text, source: "book.css")], profile: profile, viewport: .init(width: 640, height: 480))
    }

    func testDeclarationRecoveryAndEscapes() throws {
        let prefix = "/* 中 */ p { "
        let sheet = try CSSSheet(prefix + #"bad; c\6flor: red ! IMPORTANT; color:blue; content:"/*;:*/"; --X:fn(a;b); } @unknown {p{color:green}}"#, source: "a")
        XCTAssertTrue(sheet.diagnostics.first?.hasPrefix("a:\(prefix.utf8.count):") == true)
        XCTAssertEqual(sheet.diagnostics.count, 2)
        let style = try CSSCascade(sheets: [sheet], profile: .xhtml, viewport: .init(width: 1, height: 2))
            .style(for: 3, in: Tree())
        XCTAssertEqual(style["COLOR"]?.tokens, "red")
        XCTAssertEqual(style["content"]?.tokens, "\"/*;:*/\"")
        XCTAssertEqual(style["--X"]?.tokens, "fn(a;b)")
        XCTAssertNil(style["--x"])
    }

    func testMalformedSelectorDoesNotConsumeFollowingRule() throws {
        let c = try cascade("p[title='x' { color: red !important } p { color: blue }")
        XCTAssertEqual(try c.style(for: 3, in: Tree())["color"]?.tokens, "blue")
    }

    func testDefaultInteractionAndXLink() throws {
        struct StaticTree: CSSElementTree {
            func name(_ id: Int) -> (namespace: String?, local: String) { (nil, "a") }
            func attribute(_ local: String, namespace: String?, of id: Int) -> String? {
                id == 1 && local == "href" && namespace == "http://www.w3.org/1999/xlink" ? "#x" : nil
            }
            func parent(_ id: Int) -> Int? { nil }
            func children(_ id: Int) -> [Int] { [] }
            func presentation(_ id: Int) -> [String: String] { [:] }
        }
        let tree = StaticTree()
        XCTAssertTrue(tree.interaction(1).isEmpty)
        let sheet = try cascade("""
            :any-link:link { fill: red }
            :visited, :hover, :active { stroke: blue }
            """, profile: .svg)
        let link = try sheet.style(for: 1, in: tree)
        XCTAssertEqual(link["fill"]?.tokens, "red")
        XCTAssertNil(link["stroke"])
        XCTAssertNil(try sheet.style(for: 2, in: tree)["fill"])
    }

    func testCombinedInteractionAndReset() throws {
        let state: CSSInteraction = [.visited, .hover, .active]
        XCTAssertEqual([CSSInteraction.visited.rawValue, CSSInteraction.hover.rawValue,
                        CSSInteraction.active.rawValue], [1, 2, 4])
        let sheet = try cascade("a:visited:hover:active { color: red } a:link { color: blue }")
        var tree = Tree(linkState: state)
        XCTAssertEqual(try sheet.style(for: 3, in: tree)["color"]?.tokens, "red")
        tree.linkState = []
        XCTAssertEqual(try sheet.style(for: 3, in: tree)["color"]?.tokens, "blue")
    }

    func testInteractiveLinks() throws {
        let sheet = try cascade("""
            :any-link { color:orange }
            a:link { color:black }
            a:visited { color:purple }
            a:hover { color:red }
            a:active { color:green }
            a { color:blue }
            """)
        let cases: [(CSSInteraction, String)] = [
            ([], "black"), (.visited, "purple"), ([.visited, .hover], "red"), ([.hover, .active], "green")
        ]
        for (state, ink) in cases {
            XCTAssertEqual(try sheet.style(for: 3, in: Tree(linkState: state))["color"]?.tokens, ink)
        }
    }

    func testRelationsAndSpecificity() throws {
        let c = try cascade(#"""
        :root > section [hidden] + p:last-of-type:nth-child(2 of p):lang(zh) { a: yes }
        p ~ .foo\:bar[title="a,b"]:not(:first-child) { b: yes }
        .\73 elected { c: yes }
        :is(#x, .other) { color: red }
        p.selected[title] { color: blue }
        :where(#x) { color: green }
        p:unknown, * { bad: 1 }
        p:only-of-type { bad: 2 }
        """#)
        let s = try c.style(for: 3, in: Tree())
        for key in ["a", "b", "c"] { XCTAssertEqual(s[key]?.tokens, "yes", key) }
        XCTAssertEqual(s["color"]?.tokens, "red")
        XCTAssertNil(s["bad"])
        XCTAssertNil(s["fill"])
    }

    func testNamespacesAndPresentation() throws {
        let c = try cascade("""
        @namespace s "urn:svg"; @namespace l url(urn:links);
        s|linearGradient[l|href='asset' i] { width: 50% }
        s|lineargradient { opacity: .1 }
        missing|* { stroke: red }
        * { fill: blue }
        """, profile: .svg)
        let s = try c.style(for: 4, in: Tree())
        XCTAssertEqual(s["width"]?.tokens, "50%")
        XCTAssertEqual(s["stroke"]?.tokens, "green")
        XCTAssertEqual(s["fill"]?.tokens, "blue")
        XCTAssertNil(s["opacity"])
    }

    func testOriginAndInline() throws {
        let sheets = try [
            CSSSheet("p{color:red!important; width: 1px}", source: "ua", origin: .userAgent),
            CSSSheet("p{color:green!important; height:2px!important}", source: "user", origin: .user),
            CSSSheet("#x{color:blue!important; height:5px!important; width:3px; padding: 1px!important}", source: "author")
        ]
        let c = try CSSCascade(sheets: sheets, profile: .xhtml, viewport: .init(width: 320, height: 240))
        let s = try c.style(for: 3, in: Tree(inline: "color: pink!important; height:1px!important; width:4px; padding-left:2px"))
        XCTAssertEqual(s["color"]?.source, "ua")
        XCTAssertEqual(s["height"]?.source, "user")
        XCTAssertEqual(s["width"]?.tokens, "4px")
        XCTAssertEqual(s["padding-left"]?.tokens, "1px")
    }

    func testInvalidShorthandBeforeAndAfterVariableSubstitution() throws {
        let sheet = try CSSSheet("""
        p { margin: 8px; margin: 1px 2px 3px 4px 5px !important; margin: inherit 4px;
            gap: 3px; gap: 1px 2px 3px; --bad: initial 5px; padding: 7px; padding: var(--bad) }
        """, source: "shorthand.css")
        XCTAssertEqual(sheet.diagnostics.count, 3)
        let c = try CSSCascade(sheets: [sheet], profile: .xhtml, viewport: .init(width: 300, height: 400))
        let style = try c.style(for: 3, in: Tree(inline: "margin: 2px 3px 4px 5px 6px"))
        XCTAssertEqual(style["margin-top"]?.tokens, "8px")
        XCTAssertEqual(style["column-gap"]?.tokens, "3px")
        XCTAssertEqual(style["padding-right"]?.tokens, "0px")
    }

    func testInheritanceVariablesAndShorthands() throws {
        let c = try cascade("""
        section { color: red; --X: 2px 3px 4px; width: 9px; font-size: 20px }
        p { --a:var(--b); --b:var(--a); color:currentColor; font-size:unset; width:inherit;
            margin:var(--X); margin-right:5px; height:var(--a, 7px); opacity:initial }
        """)
        let parent = try c.style(for: 1, in: Tree())
        let child = try c.style(for: 3, in: Tree(), inheriting: parent)
        XCTAssertEqual(child["color"]?.tokens, "red")
        XCTAssertEqual(child["width"]?.tokens, "9px")
        XCTAssertEqual(child["font-size"]?.tokens, "20px")
        XCTAssertEqual(child["height"]?.tokens, "7px")
        XCTAssertEqual(child["opacity"]?.tokens, "1")
        XCTAssertNil(child["--a"])
        XCTAssertEqual(["top", "right", "bottom", "left"].map { child["margin-" + $0]?.tokens },
                       ["2px", "5px", "4px", "3px"])
    }

    func testImportsAndActiveFonts() throws {
        let prefix = "/* 书 */ "
        let sheet = try CSSSheet(prefix + #"""
        @import url(a\20 b.css) screen and (min-width: 500px);
        @import "other.css";
        @import "a b.css";
        @import "missing";
        @media (orientation: portrait) { p { width: 1px } }
        """#, source: "root")
        XCTAssertEqual(sheet.imports.map(\.reference), ["a b.css", "other.css", "a b.css", "missing"])
        XCTAssertEqual(sheet.imports.first?.byteOffset, prefix.utf8.count)
        let child = try CSSSheet(#"""
        @import "root";
        @font-face { font-family:"Book"; font-weight: 300 700; src: local("B"), url("f\20 x.woff2") format("woff2") }
        p { width: 7px; background-image:url(a.png) }
        """#, source: "A/common.css")
        let other = try CSSSheet("p{width:5px}", source: "B/common.css")
        let expanded = try sheet.expandingImports { base, url in
            if base == "A/common.css" { return sheet }
            return url == "other.css" ? other : url == "missing" ? nil : child
        }
        XCTAssertEqual(expanded.diagnostics.count, 3)
        XCTAssertTrue(expanded.imports.isEmpty)
        let wide = try CSSCascade(sheets: [expanded], profile: .xhtml, viewport: .init(width: 640, height: 300))
        let small = try CSSCascade(sheets: [expanded], profile: .xhtml, viewport: .init(width: 320, height: 600))
        XCTAssertEqual(wide.activeFontFaces.count, 2)
        XCTAssertEqual(small.activeFontFaces.count, 1)
        let face = try XCTUnwrap(wide.activeFontFaces.first)
        XCTAssertEqual(face.family, "Book")
        XCTAssertEqual(face.descriptors["font-weight"], "300 700")
        guard case .local("B") = face.sources.first,
              case .url("f x.woff2", "A/common.css", "woff2") = face.sources.last else { return XCTFail("font sources") }
        XCTAssertEqual(try wide.style(for: 3, in: Tree())["width"]?.source, "A/common.css")
        XCTAssertEqual(try small.style(for: 3, in: Tree())["width"]?.tokens, "1px")
    }

    func testSourceOrderAndEscapedAttributeNames() throws {
        let c = try cascade(#"""
        .selected { opacity: .25 }
        [\74 itle="a,b"] { opacity: .5; padding: 3px 4px }
        .selected { opacity: .75; padding-bottom: 5px }
        """#)
        let style = try c.style(for: 3, in: Tree())
        XCTAssertEqual(style["opacity"]?.tokens, ".75")
        XCTAssertEqual(style["padding-top"]?.tokens, "3px")
        XCTAssertEqual(style["padding-bottom"]?.tokens, "5px")
    }

    func testImportCanEndAtEndOfStylesheet() throws {
        let sheet = try CSSSheet(#"@import "../narrow.css" screen and (max-width: 500px)"#, source: "images/cover.css")
        XCTAssertEqual(sheet.imports.map(\.reference), ["../narrow.css"])
        let expanded = try sheet.expandingImports { base, reference in
            XCTAssertEqual(base, "images/cover.css")
            XCTAssertEqual(reference, "../narrow.css")
            return try CSSSheet("p { width: 7px }", source: "narrow.css")
        }
        XCTAssertEqual(try CSSCascade(sheets: [expanded], profile: .xhtml, viewport: .init(width: 320, height: 300))
            .style(for: 3, in: Tree())["width"]?.tokens, "7px")
        XCTAssertNil(try CSSCascade(sheets: [expanded], profile: .xhtml, viewport: .init(width: 640, height: 300))
            .style(for: 3, in: Tree())["width"])

        for invalid in [#"p { color: blue } @import "late.css""#, #"@import url("unclosed.css""#,
                        #"@media screen { @import "nested.css" }"#, #"@import "block.css" {}"#] {
            XCTAssertTrue(try CSSSheet(invalid, source: "invalid.css").imports.isEmpty, invalid)
        }
    }

    func testExpansionBudgetAndImportDepth() throws {
        let root = try CSSSheet("@import 'more';", source: "0")
        XCTAssertThrowsError(try root.expandingImports { source, _ in
            try CSSSheet("@import 'more';", source: source + "x")
        }) { guard case CSSError.limitExceeded = $0 else { return XCTFail("wrong import limit") } }
        let variables = (0..<40).map { "--v\($0):var(--big)" }.joined(separator: ";")
        let c = try cascade("p { --big:" + String(repeating: "x", count: 60_000) + ";" + variables + "}")
        XCTAssertThrowsError(try c.style(for: 3, in: Tree())) {
            guard case CSSError.limitExceeded = $0 else { return XCTFail("wrong expansion limit") }
        }
    }

    func testLimits() throws {
        XCTAssertThrowsError(try CSSSheet(String(repeating: "p{x:y}", count: 4097), source: "limits"))
        XCTAssertThrowsError(try CSSCascade(sheets: [], profile: .svg, viewport: .init(width: -1, height: 1)))
        XCTAssertThrowsError(try cascade(":lang(en) {color:red}").style(for: 3, in: Tree(cyclic: true)))
    }

    func testCancellation() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CSSSheet("p { color:red }", source: "cancel")
        }
        do { _ = try await task.value; XCTFail("cancellation lost") }
        catch is CancellationError {}
    }
}

extension CascadeTests {
    func testSVGInvalidFeaturesKeepEarlierDeclarations() throws {
        let sheet = try cascade("""
            p {
                font-variant-ligatures: no-common-ligatures;
                font-variant-ligatures: common-ligatures no-common-ligatures;
                font-feature-settings: 'liga' 1;
                font-feature-settings: 'bad' 1;
            }
            """, profile: .svg)
        let style = try sheet.style(for: 3, in: Tree())
        XCTAssertEqual(style["font-variant-ligatures"]?.tokens, "no-common-ligatures")
        XCTAssertEqual(style["font-feature-settings"]?.tokens, "'liga' 1")
    }

    func testSVGStrokeWidthFontMetrics() throws {
        for token in ["1ex", "1ch", "2cap", "calc(1ex + 1em)"] {
            let sheet = try cascade("p { stroke-width: 3; stroke-width: \(token); stroke-width: -2ex }", profile: .svg)
            XCTAssertEqual(try sheet.style(for: 3, in: Tree())["stroke-width"]?.tokens, token)
        }
    }

    func testSVGSystemPaintCascade() throws {
        let sheet = try cascade("""
            p { --surface: WiNdOw; fill: var(--surface); color: MenuText;
                stroke: url('#ink') ButtonShadow; stop-color: Highlight;
                flood-color: InfoBackground; lighting-color: CaptionText; font-family: Menu }
            p { fill: WindowTypo }
            """, profile: .svg)
        let style = try sheet.style(for: 3, in: Tree())
        XCTAssertEqual(style["fill"]?.tokens, "#ffffff")
        XCTAssertEqual(style["--surface"]?.tokens, "WiNdOw")
        XCTAssertEqual(style["color"]?.tokens, "#000000")
        XCTAssertEqual(style["stroke"]?.tokens.split(separator: " "), ["url('#ink')", "#808080"])
        XCTAssertEqual(style["stop-color"]?.tokens, "#badcff")
        XCTAssertEqual(style["flood-color"]?.tokens, "#ffffe0")
        XCTAssertEqual(style["lighting-color"]?.tokens, "#ffffff")
        XCTAssertEqual(style["font-family"]?.tokens, "Menu")
        let html = try cascade("p { color: WindowText }").style(for: 3, in: Tree())
        XCTAssertEqual(html["color"]?.tokens, "WindowText")
    }

    func testSVGSystemColorPairsRemainLegible() throws {
        func luminance(_ name: String) throws -> Double {
            let style = try cascade("p { fill: \(name) }", profile: .svg).style(for: 3, in: Tree())
            let hex = try XCTUnwrap(style["fill"]?.tokens)
            let rgb = try XCTUnwrap(Int(hex.dropFirst(), radix: 16))
            func channel(_ shift: Int) -> Double {
                let v = Double((rgb >> shift) & 255) / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        for (ink, surface) in [("WindowText", "Window"), ("MenuText", "Menu"), ("CaptionText", "ActiveCaption"),
                               ("ButtonText", "ButtonFace"), ("HighlightText", "Highlight"),
                               ("HighlightText", "ThreeDFace"), ("MenuText", "ThreeDFace"),
                               ("InactiveCaptionText", "InactiveCaption"), ("InfoText", "InfoBackground")] {
            let a = try luminance(ink), b = try luminance(surface)
            XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), 4.5, "\(ink) on \(surface)")
        }
    }
}

extension CascadeTests {
    func testSVGStackLevelCascade() throws {
        let sheet = try cascade("section { z-index: 8 } p { z-index: -2; z-index: 4px }", profile: .svg)
        let parent = try sheet.style(for: 1, in: Tree())
        for (inline, level) in [("", "-2"), ("z-index: +5", "+5"), ("z-index: 1.5", "-2"),
                                ("z-index: auto", "auto"), ("z-index: inherit", "8")] {
            let style = try sheet.style(for: 3, in: Tree(inline: inline), inheriting: parent)
            XCTAssertEqual(style["z-index"]?.tokens, level, inline)
        }
    }
}

extension CascadeTests {
    func testSVGPathLengthCascade() throws {
        let sheet = try cascade("p { path-length: 10px; path-length: -1px; path-length: 20% }", profile: .svg)
        for (inline, value) in [("", "10px"), ("path-length: none", "none"), ("path-length: 0", "0"),
                                ("--n: 2em; path-length: var(--n)", "2em")] {
            let style = try sheet.style(for: 3, in: Tree(inline: inline))
            XCTAssertEqual(style["path-length"]?.tokens, value)
        }
    }
}

extension CascadeTests {
    func testShadowBoundaryIsNotDocumentRoot() throws {
        let sheet = try cascade("body { fill: lime } :root { fill: red }", profile: .svg)
        XCTAssertEqual(try sheet.style(for: 0, in: Tree())["fill"]?.tokens, "red")
        let shadow = try sheet.style(for: 0, in: Tree(), inheriting: nil, inShadowTree: true)
        XCTAssertEqual(shadow["fill"]?.tokens, "lime")
    }
}

extension CascadeTests {
    func testSVGFirstLetterPaintIsSeparateFromElementRules() throws {
        let rules = try cascade("""
        p { fill: blue }
        p::first-letter { fill: red }
        #x::first-letter, .unused::first-letter { fill: var(--ink); stroke-opacity: .5 }
        p::first-letter { fill: orange }
        """, profile: .svg)
        let tree = Tree(inline: "--ink: lime; fill: cyan")
        let base = try rules.style(for: 3, in: tree)
        XCTAssertEqual(base["fill"]?.tokens, "cyan")
        let paint = try XCTUnwrap(rules.firstLetterPaint(for: 3, in: tree, base: base, inShadowTree: false))
        XCTAssertEqual(paint["fill"]?.tokens, "lime")
        XCTAssertEqual(paint["stroke-opacity"]?.tokens, ".5")
        XCTAssertEqual(paint["stroke"]?.tokens, "green")
        let other = try rules.style(for: 1, in: tree)
        XCTAssertNil(try rules.firstLetterPaint(for: 1, in: tree, base: other, inShadowTree: false))
    }
}
