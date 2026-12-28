"""Instrument a disposable iPad FormulaReader copy after prepare_formula.sh."""
from pathlib import Path

app = Path("Applications/Synomancer")
reader = app / "Reader"
assert "FormulaReader.main()" in (app / "SynomancerApp.swift").read_text()
assert "com.synomancer.ebook.formula.qa" in Path("Configurations/App.xcconfig").read_text()


def inject(path, before, after):
    source = path.read_text()
    if source.count(before) != 1:
        raise ValueError((path, before))
    path.write_text(source.replace(before, after))


entry = app / "FormulaReader.swift"
source = entry.read_text()
entry.write_text(source[:source.index("        let origin = try point(start)")] + """
        let clock = PadTouchClock(target: nil, action: nil)
        clock.cancelsTouchesInView = false
        clock.delaysTouchesEnded = false
        window.addGestureRecognizer(clock)
        defer { window.removeGestureRecognizer(clock) }
        let anchor = CGRect(origin: try point(start), size: CGSize(width: 2, height: 2))
        try await PadMarks.run(reader, page, start..<end, anchor)
    }
}

""" + source[source.index("@MainActor final class FormulaProbe"):] +
                 Path("Tools/FixedPageQA/PadMarks.swift").read_text())
surface = reader / "EBookReadingSurface.swift"
inject(surface, "showPadMenu(.highlight(PadHighlight(hit: hit, layout: layout, address: address)))",
       """showPadMenu(.highlight(PadHighlight(hit: hit, layout: layout, address: address)))
                padMenuPage = .palette""")
inject(surface, '.accessibilityIdentifier("ReaderEPUBAnnotationPalette")',
       '''.accessibilityIdentifier("ReaderEPUBAnnotationPalette")
        .onAppear { PadMarks.press = { applyPadMarkup(to: mark, color: $0) } }''')
action = "private func applyPadMarkup(to mark: ReaderTextMark?, color: ReaderTextMark.Color?) {"
inject(surface, action, action + """
        PadMarks.tap(color)
        defer { PadMarks.log("actionEnd") }""")
if "preparePadColor(" not in surface.read_text():
    inject(surface, "private func repaintMarks(_ request: DisplayRequest)", "private func repaintMarks(_ request: DisplayRequest, preparing: Bool = false)")
inject(surface, "private func repaintMarks(_ request: DisplayRequest, preparing: Bool = false) async throws -> Bool {",
       """private func repaintMarks(_ request: DisplayRequest, preparing: Bool = false) async throws -> Bool {
        if !preparing { PadMarks.log("repaint") }""")
if "preparePadColor(" in surface.read_text():
    inject(surface, ".onAppear { PadMarks.press =", """.onAppear {
            PadMarks.prepare = { preparePadColor($0, for: mark) }
            PadMarks.press =""")
    inject(surface, "            published = ready.output", """            PadMarks.log("hit")
            published = ready.output
            PadMarks.log("publish")""")
    inject(surface, "        let patch = try await preparing ?", """        PadMarks.region = pixels
        if preparing { print("PREP", CACurrentMediaTime()) } else { PadMarks.log("render") }
        let patch = try await preparing ?""")
    inject(surface, "            palettePatch.ready = (", """            print("READY", CACurrentMediaTime())
            palettePatch.ready = (""")
else:
    inject(surface, "let patch = try await metalWindow.displayFrame(frame)",
       """PadMarks.region = pixels
        PadMarks.log("render")
        let patch = try await metalWindow.displayFrame(frame)
        PadMarks.log("rendered")""")
inject(surface, "published = output\n        return true", """published = output
        PadMarks.log("publish")
        return true""")
inject(reader / "EBookSession.swift", "if let color { lastHighlightColor = color }",
       """if let color {
            PadMarks.log("defaults")
            lastHighlightColor = color
            PadMarks.log("saved")
        }""")
inject(reader / "EBookAnimationSurface.swift", "        blit.endEncoding()",
       """        PadScreen.shared.view = view
        if !PadMarks.region.isNull {
            PadScreen.shared.crop = PadMarks.region.offsetBy(dx: -visible.minX, dy: -visible.minY)
                .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        }
        PadMarks.capture(drawable, blit, visible)
        blit.endEncoding()""")
