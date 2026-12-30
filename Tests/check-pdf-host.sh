#!/usr/bin/env bash
# Audit every architecture and nested executable in the delivered product.
set -euo pipefail
app=${1:?Pass Synomancer.app and optionally its Xcode SwiftFileList}
shift
python3 - "$app" "$@" <<'PY'
import os
import plistlib
import re
import shlex
import subprocess
import sys
from pathlib import Path

app = Path(sys.argv[1]).resolve(strict=True)
mac = (app / "Contents/Info.plist").is_file()
root = app / "Contents" if mac else app
with (root / "Info.plist").open("rb") as stream:
    name = plistlib.load(stream)["CFBundleExecutable"]
main = (root / "MacOS" if mac else root) / name

# Both byte orders of 32/64-bit Mach-O and universal binaries. Inspect actual
# files instead of guessing from suffixes, locations or execute permissions.
magic = {bytes.fromhex(word) for word in ("feedface", "feedfacf", "cafebabe", "cafebabf")}
magic.update({word[::-1] for word in magic})
forbidden = re.compile(rb"PDFKit[./]|OBJC_(?:META)?CLASS_\$_PDF(?:Document|Page|View|Selection|Annotation|Outline|Destination|Action|ThumbnailView|Border)")
otool, nm = (subprocess.check_output(["xcrun", "--find", tool], text=True).strip() for tool in ("otool", "nm"))

def fail(error):
    raise error

checked = set()
for directory, _, files in os.walk(root, onerror=fail):
    for filename in sorted(files):
        path = Path(directory) / filename
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            if stream.read(4) not in magic:
                continue
        for tool, flag in ((otool, "-L"), (nm, "-u")):
            output = subprocess.check_output([tool, "-arch", "all", flag, str(path)])
            for line in output.splitlines():
                if not line.startswith(os.fsencode(path)) and forbidden.search(line):
                    sys.exit(f"Unexpected PDFKit reference in {path}: {line.decode(errors='replace')}")
        print(f"Checked {path}")
        checked.add(path)
if main not in checked:
    sys.exit(f"Missing Mach-O application executable: {main}")

# Standalone comparison sources intentionally import PDFKit. Inspect only
# files selected by Xcode for this application target.
reader_files = {f"ReaderPDF{suffix}.swift" for suffix in (
    "PageContent", "Editing", "WordSelection", "KitSelection", "Speech",
    "KitAnnotations", "TextLayer", "Replay", "Navigation", "PanZoom",
    "TrackpadSlide", "IPadContentEditor", "View", "PagesView",
)}
for filelist in sys.argv[2:]:
    sources = []
    for line in Path(filelist).read_text().splitlines():
        if line.strip():
            filename, = shlex.split(line)
            sources.append(Path(filename))
    missing = reader_files.difference(
        path.name for path in sources if path.parts[-4:-1] == ("Applications", "Synomancer", "Reader")
    )
    if missing:
        sys.exit(f"Missing Reader sources in {filelist}: {', '.join(sorted(missing))}")
    reader = False
    copy_reader = False
    viewer = False
    metal_pages = False
    errors = []
    for path in sources:
        source = path.read_text()
        if re.search(r"\bimport\s+(?:(?:class|struct|enum|protocol|func|var|let|typealias)\s+)?PDFKit\b", source):
            errors.append(f"Unexpected PDFKit import in {path}")
        if re.search(r"\b(?:drawPDFPage|PDFDrawingBackend|drawQuartzPage)\b|reader\.pdf\.drawingBackend", source):
            errors.append(f"Unexpected Quartz PDF rendering in {path}")
        if path.name == "SynomancerApp.swift":
            install = re.search(r"^\s*PDFMetalDocument\.installPageDrawing\(\)", source, re.M)
            launch = re.search(r"^\s*SynomancerApp\.main\(\)", source, re.M)
            metal_pages = bool(install and launch and install.start() < launch.start())
        if re.search(r"\bPDFViewer\s*(?:\(|\.Workspace\b|\.PDFView\b)", source):
            errors.append(f"Duplicate SwiftUI PDF viewer in {path}")
        if path.name == "ReaderBookView.swift":
            reader = (len(re.findall(r"\bReaderPDFView\s*\(", source)) == 1
                      and "readOnly: translationSource != nil" in source and "independent: independentPDF" in source)
        if path.name == "ReaderPDFView.swift":
            copy_reader = "ReaderBookView(" in source and "independentPDF: true" in source
        if path.name == "ReaderPDFNavigation.swift" and re.search(r"class\s+ReaderPDFNavigationView\s*:\s*PDFView\b", source):
            viewer = bool(re.search(r"\bimport\s+PDFViewer\b", source))
    if not reader:
        errors.append(f"Classic ReaderPDFView entry point missing in {filelist}")
    if not copy_reader:
        errors.append(f"Missing independent PDF copy route in {filelist}")
    if not viewer:
        errors.append(f"Native PDFViewer navigation view missing in {filelist}")
    if not metal_pages:
        errors.append(f"Metal PDF page drawing missing before app launch in {filelist}")
    if errors:
        sys.exit("\n".join(errors))
    print(f"Checked {len(sources)} host sources in {filelist}")
PY
