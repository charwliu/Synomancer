"""Regenerate the original variable outline fixture with fontTools."""

from pathlib import Path

from fontTools.fontBuilder import FontBuilder
from fontTools.misc.psCharStrings import T2CharString
from fontTools.pens.boundsPen import BoundsPen
from fontTools.ttLib import TTFont


def main():
    destination = Path(__file__).parent / "Fixtures/PDFVariableCFF2.otf"
    builder = FontBuilder(1000, isTTF=False)
    builder.font["head"].created = builder.font["head"].modified = 3700000000
    order = [".notdef", "A", "B"]
    builder.setupGlyphOrder(order)
    builder.setupCharacterMap({65: "A", 66: "B"})
    builder.setupHorizontalMetrics({name: (600, 50) for name in order})
    builder.setupHorizontalHeader(ascent=800, descent=-200)
    builder.setupNameTable({
        "familyName": "PDFTest",
        "styleName": "Regular",
        "psName": "PDFTest-Regular",
        "fullName": "PDFTest Regular",
    })
    builder.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    builder.setupPost(keepGlyphNames=False)
    builder.setupFvar([("wght", 400, 400, 900, "Weight")], [])
    builder.setupCFF2({
        ".notdef": T2CharString(program=[]),
        "A": T2CharString(program=[
            50, 0, "rmoveto", 250, 700, 0, 100, 2, "blend", 250, -700, -500, 0, "rlineto",
        ]),
        "B": T2CharString(program=[
            50, 0, "rmoveto", 0, 700, 400, 0, 0, -700, -400, 0, "rlineto",
        ]),
    }, regions=[{"wght": (0, 1, 1)}])
    builder.save(destination)
    font = TTFont(destination)
    for weight, height in [(400, 700), (900, 800)]:
        glyphs = font.getGlyphSet(location={"wght": weight})
        pen = BoundsPen(glyphs)
        glyphs["A"].draw(pen)
        assert pen.bounds == (50, 0, 550, height)


if __name__ == "__main__":
    main()
