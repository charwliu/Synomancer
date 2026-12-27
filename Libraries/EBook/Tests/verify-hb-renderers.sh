#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# A separate build tree prevents the dual-backend test suite from supplying modules.
scratch=.build/hb-render
configuration=${1:-debug}
swift build -c "$configuration" --scratch-path "$scratch" --product EBookRenderingHB
swift build -c "$configuration" --scratch-path "$scratch" --product HBRenderProbe
bin=$(swift build -c "$configuration" --scratch-path "$scratch" --show-bin-path)
for binary in "$bin/libEBookRenderingHB.dylib" "$bin/HBRenderProbe"; do
    dependencies=$(otool -L "$binary")
    symbols=$(nm -u "$binary")
    if grep -E 'CoreText|GraphicsCoreCT|_k?CT[A-Z]' <<< "$dependencies$symbols"; then
        echo "Unexpected Core Text dependency in $binary" >&2
        exit 1
    fi
    echo "No Core Text linkage or undefined symbols in $binary"
done
python3 - "$bin/HBRenderProbe" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

with tempfile.TemporaryDirectory() as folder:
    subprocess.run([sys.argv[1]], env=dict(os.environ, HB_PROBE_OUTPUT=folder), check=True)
    expected = {"sample.xhtml.pdf": ["Latin", "中文", "العربية"], "fixed.svg.pdf": ["Book", "River"]}
    files = set(Path(folder).glob("*.pdf"))
    if not expected.keys() <= {pdf.name for pdf in files}:
        sys.exit("Missing built-in PDF output")
    for pdf in sorted(files):
        text = subprocess.check_output(["pdftotext", "-raw", pdf, "-"], text=True)
        if not text.strip() or any(word not in text for word in expected.get(pdf.name, [])):
            sys.exit(f"PDF text extraction failed for {pdf.name}")
        if pdf.name == "sample.xhtml.pdf":
            # Poppler's raw mode emits visual-order fragments around combining marks.
            logical = subprocess.check_output(["pdftotext", pdf, "-"], text=True)
            if "لا سلام لَا السَّلَامُ عَلَيْكُمْ" not in logical:
                sys.exit("Arabic ligatures or combining marks lost in PDF text")
        print(f"Verified PDF text in {pdf.name}")
PY
