"""Generate local MVG test inputs from the bundled OFL Source Han Sans SC face."""
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont

root = Path(__file__).resolve().parents[1]
fonts = root / "Libraries/GraphicsCore/Sources/GraphicsCoreCJK/Fonts"
out = root / ".build/pdf-cid-window"
out.mkdir(parents=True, exist_ok=True)
font = TTFont(fonts / "SourceHanSans.ttc", fontNumber=17, recalcTimestamp=False)
assert font["name"].getDebugName(6) == "SourceHanSansSC-Regular"
chars = range(0x4E00, 0x5600)
names = [font.getBestCmap()[code] for code in chars]
assert len(set(names)) == 2048
options = subset.Options()
options.layout_features = []
builder = subset.Subsetter(options=options)
builder.populate(unicodes=chars)
builder.subset(font)
# Keep the original sparse CID charset, not the renumbered subset GIDs.
assert all(font.getBestCmap()[code] == name for code, name in zip(chars, names))
(out / "codes.txt").write_text("".join(f"{int(name[3:]):04X}" for name in names))
font.save(out / "subset.otf")
(out / "OFL.txt").write_bytes((fonts / "OFL.txt").read_bytes())
