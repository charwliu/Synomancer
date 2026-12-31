#!/usr/bin/env bash
# Check the PDFKit-free reader and editor using disposable, local copies.
set -euo pipefail
cd "$(dirname "$0")/.."
shopt -s nullglob
files=(output/pdf/*.pdf)
if (( ${#files[@]} == 0 )); then
    echo "Missing output/pdf/*.pdf" >&2
    exit 1
fi
pkg=Libraries/MVG
python3 - Libraries/PDF/{Sources,Tests} "$pkg"/Sources/{MVG,MVGPresentation,PDFRenderer,PDFViewer} <<'PYTHON'
import pathlib, re, sys
for root in sys.argv[1:]:
    for path in pathlib.Path(root).rglob("*.swift"):
        if re.search(r"\bimport\s+(?:\w+\s+)?PDFKit\b", path.read_text()):
            sys.exit(f"Unexpected PDFKit import in {path}. Keep comparison adapters in Tests/PDFKitAdapters.")
for root in ["Libraries/PDF/Sources", "Libraries/MVG/Sources/PDFRenderer", "Libraries/MVG/Sources/PDFViewer",
             "Applications/Synomancer/Reader"]:
    for path in pathlib.Path(root).rglob("ReaderPDF*.swift" if root.endswith("/Reader") else "*.swift"):
        if re.search(r"\b(?:GraphicsCoreCG|GraphicsCG|CoreText|k?CT(?:Font|Frame|Line|Run|Typesetter|Paragraph)\w*)\b",
                     re.sub(r"//.*", "", path.read_text())):
            sys.exit(f"Unexpected platform graphics or text dependency in {path}")
# Preserve PDFKit write-option mask compatibility.
for base in ["Libraries/PDF/Sources", "Libraries/MVG/Sources/PDFRenderer", "Libraries/MVG/Sources/PDFViewer", "Applications/Synomancer", "Libraries/EBook/Sources/EBookSystemRenderer/EBookPDFTextContours.swift"]:
    root = pathlib.Path(base)
    for path in ([root] if root.is_file() else root.rglob("*.swift")):
        code = re.sub(r"//.*", "", path.read_text())
        for token in re.findall(r"\b(?:k?CGPDF\w+|GraphicsPDFCanvas|CGDataConsumer|drawPDFPage|beginPDFPage|endPDFPage|closePDF)\b", code):
            if token != "CGPDFAccessPermissions" or path.name != "WriteOptions.swift":
                sys.exit(f"System PDF dependency in {path}: {token}")
PYTHON
if grep -En 'drawPDFPage|PDFDrawingBackend|[.]quartz' "$pkg"/Sources/{PDFRenderer,PDFViewer}/*.swift \
    Applications/Synomancer/Reader/{ReaderLibrary,ReaderPDFRecognition,ReaderPDFContentWriter}.swift \
    Libraries/PDF/Sources/PDFCore/Redaction.swift; then
    echo "Unexpected Quartz page rendering in the Metal reader" >&2
    exit 1
fi
if [[ -z ${SYNOMANCER_QA_DIR:-} ]]; then
    exec python3 Scripts/build.py pdf "$@"
fi
out="$SYNOMANCER_QA_DIR"
xcrun swiftc -parse-as-library -swift-version 6 -O Applications/Synomancer/Reader/ReaderMacWindowSlot.swift \
    Tests/ReaderPDFWindowTests.swift -o "$out/ReaderPDFWindowTests"
"$out/ReaderPDFWindowTests" | tee "$out/window-close.log"
# A premature successful Quit also exits with status 0.
grep -q '^PASS clean PDF closes$' "$out/window-close.log"
PDF_PRINT_SAMPLES="$(cd output/pdf && pwd -P)" PDF_PRINT_OUTPUT="$out" \
    swift test --package-path "$pkg" -c release --jobs 5 --filter PDFCoreTests
swift build --package-path "$pkg" -c release --jobs 5
build=$PWD/$pkg/.build
bin=$build/release
xcrun nm -u "$bin"/{PDFObjectStore,PDFCore,PDFCatalogCore,PDFLabelCore,PDFRenderer,PDFViewer,GraphicsCoreHB,CHarfBuzz}.o > "$out/pdfcore-imports.txt"
if grep -E '_(k)?CGPDF|_CGDataConsumer|_CGContextDrawPDF|GraphicsPDFCanvas|GraphicsCoreCG|_(k)?CT(Font|Line|Run|Frame|Typesetter|Paragraph)|_hb_coretext' "$out/pdfcore-imports.txt"; then
    echo "Unexpected system PDF, GraphicsCoreCG or Core Text dependency in PDF libraries" >&2
    exit 1
fi
# Compile the client independently of the Quartz/PDFKit comparison executable.
# Link only current targets, even when SwiftPM leaves objects from a renamed module.
core=("$bin"/{CHarfBuzz,CImageCodec,CTextBoundary,GraphicsCore,GraphicsCoreHB,PDFCatalogCore,PDFLabelCore,PDFObjectStore,PDFCore}.o)
viewer=("${core[@]}" "$bin"/{MVG,MVGPresentation,PDFRenderer,PDFViewer}.o)
flags=(-F "$bin" -Xlinker -rpath -Xlinker "$bin")
for path in "$build"/out/Intermediates.noindex/GeneratedModuleMaps/*.modulemap; do
    case "$(basename "$path")" in
        CImageCodec.modulemap|CHarfBuzz.modulemap|CTextBoundary.modulemap)
            flags+=(-Xcc "-fmodule-map-file=$path") ;;
    esac
done
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" Applications/Synomancer/Reader/ReaderCitedPDFView.swift \
    Tests/PDFViewerSmoke.swift "${viewer[@]}" -lc++ -licucore -lz -o "$bin/PDFViewerSmoke"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" -I "$bin" "${flags[@]}" \
    Tests/PDFCatalogCheck.swift "${core[@]}" -lc++ -licucore -lz -o "$bin/PDFCatalogCheck"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" Applications/Synomancer/Reader/ReaderPDFRecognition.swift \
    Tests/PDFRecognitionCheck.swift "${viewer[@]}" -lc++ -licucore -lz -o "$bin/PDFRecognitionCheck"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" Applications/Synomancer/Reader/ReaderPDFScript.swift \
    Applications/Synomancer/Utilities/AppInterfaceLanguage.swift \
    Tests/PDFScriptCheck.swift "${viewer[@]}" -lc++ -licucore -lz -o "$bin/PDFScriptCheck"
for module in SwiftText SwiftTextPDF; do
    xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
        -I "$bin" -I "$out" "${flags[@]}" -package-name SwiftText -module-name "$module" \
        -emit-module -emit-module-path "$out/$module.swiftmodule" -emit-library -static \
        Libraries/SwiftText/Sources/"$module"/*.swift -o "$out/lib$module.a"
done
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" -I "$out" "${flags[@]}" -D READER_LIBRARY_TESTS \
    Applications/Synomancer/Services/SpeechReadingStream.swift Applications/Synomancer/Reader/{ReaderTranslationText,ReaderPDFNarration}.swift \
    Tests/PDFTextCheck.swift "$out"/libSwiftText{PDF,}.a \
    "${core[@]}" -lc++ -licucore -lz -o "$bin/PDFTextCheck"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" Libraries/PDF/Sources/PDF/PDF{Rendering,RenderWorker}.swift \
    Applications/Synomancer/Reader/ReaderPDFPrinting.swift Applications/Synomancer/Utilities/AppInterfaceLanguage.swift \
    Tests/PDFPrintCheck.swift "${core[@]}" "$bin/MVG.o" "$bin/PDFRenderer.o" -lc++ -licucore -lz -o "$bin/PDFPrintCheck"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -module-name BookCompression -emit-module -emit-module-path "$out/BookCompression.swiftmodule" \
    -emit-library -static Libraries/EBook/Sources/BookCompression/*.swift -o "$out/libBookCompression.a"
xcrun swiftc -parse-as-library -swift-version 6 -O -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" -I "$out" "${flags[@]}" \
    Applications/Synomancer/Reader/{ReaderBookIdentity,ReaderPDFMarks,ReaderPDFAnnotations,ReaderPDFKitAnnotations,ReaderPDFAnnotationChanges,ReaderFailure,ReaderPDFCommands,ReaderPDFPageObjects}.swift \
    Applications/Synomancer/Reader/{ReaderPDFBodyText,ReaderPDFContentWriter,ReaderPDFRecognition,ReaderPDFTranslation,ReaderTranslationText}.swift \
    Applications/Synomancer/Utilities/AppInterfaceLanguage.swift \
    Tests/{PDFLibraryMarksCheck,PDFContentWriterCheck}.swift "$out"/lib{SwiftText,BookCompression}.a \
    "${core[@]}" "$bin"/{MVG,PDFRenderer}.o -lc++ -licucore -lz -o "$bin/PDFLibraryMarksCheck"
# One Swift caller compiled against the SDK and the independent module.
xcrun swiftc -parse-as-library -swift-version 6 -D REFERENCE_PDFKIT \
    Tests/PDFAPIClient.swift -o "$bin/PDFKitReference"
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" -D METAL_PDF_CLIENT Tests/PDFAPIClient.swift "${core[@]}" "$bin/MVG.o" "$bin/PDFRenderer.o" -lc++ -licucore -lz -o "$bin/PDFAPIClient"
xcrun swiftc -parse-as-library -swift-version 6 -D REFERENCE_PDFKIT \
    Tests/PDFNativeViewClient.swift -o "$bin/NativeViewReference"
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos14.0" \
    -I "$bin" "${flags[@]}" Tests/PDFNativeViewClient.swift "${viewer[@]}" -lc++ -licucore -lz -o "$bin/NativeViewClient"
"$bin/NativeViewReference" --rows "${files[@]}" > "$out/sdk-rows.txt"
"$bin/NativeViewClient" --rows "${files[@]}" > "$out/core-rows.txt"
diff -u "$out/sdk-rows.txt" "$out/core-rows.txt"
test "$(grep -vc '^sample ' "$out/core-rows.txt")" -eq 48
grep -q '^sample ' "$out/core-rows.txt"
echo "Verified row sizes, fit scales and delegate requests for mixed page sizes"
"$bin/NativeViewReference"
"$bin/NativeViewClient" "${files[@]}"
echo "Verified subclassed native PDF view, page transforms, overlays, Metal and navigation"
for client in "$bin"/{PDFReadingCheck,NativeViewClient,PDFViewerSmoke,PDFCatalogCheck,PDFRecognitionCheck,PDFScriptCheck,PDFTextCheck,PDFPrintCheck,PDFLibraryMarksCheck,PDFAPIClient}; do
    links=$(otool -L "$client")
    symbols=$(nm -u "$client")
    if grep -Eq 'PDFKit|OBJC_CLASS_\$_PDF(Document|Page|View|Selection|Annotation)' <<<"$links $symbols"; then
        echo "Unexpected PDFKit dependency in $client" >&2
        exit 1
    fi
done
# A clean main executable must not hide a system dependency in a nested service.
audit="$out/Host Audit.app"
mkdir -p "$audit/Contents/MacOS" "$audit/Contents/XPCServices/Reader.xpc/Contents/MacOS"
printf '%s\n' '<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Reader</string></dict></plist>' >"$audit/Contents/Info.plist"
cp "$bin/PDFAPIClient" "$audit/Contents/MacOS/Reader"
bash Tests/check-pdf-host.sh "$audit"
# Excluding a migrated file could otherwise hide an incompatible Reader API.
printf '%s\n' Applications/Synomancer/Reader/ReaderPDF*.swift \
    | grep -v '/ReaderPDFWordSelection.swift$' >"$out/incomplete.SwiftFileList"
if bash Tests/check-pdf-host.sh "$audit" "$out/incomplete.SwiftFileList" >"$out/incomplete.log" 2>&1; then
    echo "Missed excluded Reader source" >&2
    exit 1
fi
grep -F 'Missing Reader sources' "$out/incomplete.log" | grep -F ': ReaderPDFWordSelection.swift'
cp "$bin/PDFKitReference" "$audit/Contents/XPCServices/Reader.xpc/Contents/MacOS/Worker"
if bash Tests/check-pdf-host.sh "$audit" >"$out/nested-audit.log" 2>&1; then
    echo "Missed nested PDFKit dependency" >&2
    exit 1
fi
grep -F 'Unexpected PDFKit reference' "$out/nested-audit.log" | grep -F 'Reader.xpc/Contents/MacOS/Worker'
echo "Verified rejection of a nested PDFKit dependency"
for writer in PDFKitReference PDFAPIClient; do
    legacy="$out/legacy-$writer.pdf"
    "$bin/$writer" "$legacy" --legacy-annotation
    "$bin/PDFKitReference" "$legacy" --legacy-annotation --verify
    "$bin/PDFAPIClient" "$legacy" --legacy-annotation --verify
    qpdf --check "$legacy" >/dev/null
done
echo "Verified legacy PDFAnnotation initialization and URL actions"
"$bin/PDFKitReference" "$out/clear-streams.pdf" --clear-streams
"$bin/PDFAPIClient" "$out/clear-streams.pdf" --clear-streams
"$bin/PDFKitReference" "$out" --annotation-coding
"$bin/PDFAPIClient" "$out" --annotation-coding
echo "Verified system annotation archive import and standalone comment transfer"
"$bin/PDFKitReference" "$out" --borders
"$bin/PDFAPIClient" "$out" --borders
echo "Verified system border archives and 90 direct drawing samples"
"$bin/PDFKitReference" "$out" --destinations
"$bin/PDFAPIClient" "$out" --destinations --verify
"$bin/PDFAPIClient" "$out" --destinations
"$bin/PDFKitReference" "$out" --destinations --verify
python3 - "$out/xyz.pdf" <<'PYTHON'
import json, subprocess, sys
tree = json.loads(subprocess.check_output(["qpdf", "--json", sys.argv[1]]))
def targets(node):
    if isinstance(node, dict):
        for value in node.values():
            yield from targets(value)
    elif isinstance(node, list):
        if len(node) >= 2 and node[1] == "/XYZ":
            yield node[2:]
        else:
            for value in node:
                yield from targets(value)
actual = list(targets(tree["qpdf"]))
assert len(actual) == 6, actual
for operands in [[None, 150, None], [35, None, 1.75], [None, None, None]]:
    assert actual.count(operands) == 2, actual
PYTHON
echo "Verified partial XYZ link and outline destinations across both writers"
for client in PDFKitReference PDFAPIClient; do
    "$bin/$client" "$out" --selection-units
    "$bin/$client" "$out" --selection-drawing
    "$bin/$client" "$out" --write-progress
    "$bin/$client" "$out" --subclass
    "$bin/$client" "$out" --find
    "$bin/$client" "$out" --widget-appearance
done
"$bin/PDFAPIClient" "$out/image-pages.pdf" --image-pages
"$bin/PDFKitReference" "$out/image-pages.pdf" --image-pages --verify
"$bin/PDFKitReference" "$out/system-image-pages.pdf" --image-pages
"$bin/PDFAPIClient" "$out/system-image-pages.pdf" --image-pages --verify
qpdf --check "$out/image-pages.pdf"
python3 - "$out/image-pages.pdf" <<'PYTHON'
import json, subprocess, sys
pdf = json.loads(subprocess.check_output(["qpdf", "--json", sys.argv[1]]))
assert len(pdf["pages"]) == 7
for i, page in enumerate(pdf["pages"]):
    image, = page["images"]
    assert (image["width"], image["height"]) == (80, 40)
    assert image["filter"] == (["/DCTDecode"] if i == 6 else ["/FlateDecode"])
    info = pdf["qpdf"][1]["obj:" + image["object"]]["stream"]["dict"]
    mask = pdf["qpdf"][1]["obj:" + info["/SMask"]]["stream"]["dict"]
    assert mask["/ColorSpace"] == "/DeviceGray" and mask["/Filter"] == "/FlateDecode"
PYTHON
echo "Verified image page sizes, rotations, scaling, masks and reciprocal reopening"
"$bin/PDFKitReference" "$out" --widget-appearance --verify
python3 - "$out" <<'PYTHON'
import json, pathlib, subprocess, sys
for edited in (False, True):
    path = pathlib.Path(sys.argv[1]) / ("widget-look-edit.pdf" if edited else "widget-look.pdf")
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    objects = json.loads(subprocess.check_output(["qpdf", "--json", path]))["qpdf"][1]
    fields = {v["/T"]: v for obj in objects.values() if isinstance(v := obj.get("value"), dict)
              and v.get("/Subtype") == "/Widget"}
    push = fields["u:Push"]
    assert push["/H"] == ("/O" if edited else "/P")
    mk = push["/MK"]
    assert mk["/R"] == (270 if edited else 90)
    assert mk["/CA"] == ("u:Next" if edited else "u:Go")
    assert mk["/RC"] == "u:Hover" and mk["/AC"] == "u:Hold"
    assert mk["/BG"] == ([0, 1, 0] if edited else [1, 0, 0]) and mk["/BC"] == [0, 0, 1]
    assert set(push["/AP"]) == {"/N", "/R", "/D"}
    streams = [subprocess.check_output(["qpdf", "--show-object=" + ref.split()[0],
               "--filtered-stream-data", path]) for ref in push["/AP"].values()]
    assert len(set(streams)) == 3
    assert all((b"0 -1 1 0 " if edited else b"0 1 -1 0 ") in stream for stream in streams)
    box = fields["u:Box"]
    assert box["/AS"] == box["/V"] == "/Enabled" and set(box["/AP"]["/N"]) == {"/Enabled", "/Off"}
    assert ("/MK" in fields["u:Label"]) != edited
PYTHON
echo "Verified selection drawing in crop and media coordinates for all four rotations"
echo "Verified document and page write notifications for assembly, incremental save and burn-in"
echo "Verified subclass drawing with overlapping native annotations and rotated page boxes"
echo "Verified mutable widget appearance, rotation, captions and retained export states"
echo "Verified asynchronous find notifications, cancellation and delegate delivery"
for client in PDFKitReference PDFAPIClient; do
    "$bin/$client" "$out" --file-actions
done
for client in PDFAPIClient PDFKitReference; do
    "$bin/$client" "$out" --file-actions --verify
done
python3 - "$out" <<'PYTHON'
import json, pathlib, subprocess, sys
for edited in (False, True):
    path = pathlib.Path(sys.argv[1]) / ("file-actions-edit.pdf" if edited else "file-actions.pdf")
    objects = json.loads(subprocess.check_output(["qpdf", "--json", path]))["qpdf"][1]
    doc = [o["value"] for o in objects.values() if isinstance(o.get("value"), dict)]
    page = next(o for o in doc if o.get("/Type") == "/Page" and "/Annots" in o)
    marks = [objects["obj:" + ref]["value"] for ref in page["/Annots"]]
    actions = {m["/A"]["/S"]: m["/A"] for m in marks if m["/Subtype"] == "/Link"}
    reset = actions["/ResetForm"]
    assert reset["/Flags"] == (0 if edited else 1)
    assert reset["/Fields"] == ([] if edited else ["u:Parent.Child", "u:金额"])
    jump = actions["/GoToR"]
    assert jump["/D"] == [7 if edited else 1, "/XYZ", 42.25, 77.5, 0]
    assert jump["/F"]["/UF"].endswith("离线.pdf" if edited else "target file.pdf")
    button = next(m for m in marks if m["/Subtype"] == "/Widget")
    assert ("/A" in button) != edited
PYTHON
echo "Verified inert reset buttons, field exclusions and remote file destinations"
"$bin/PDFAPIClient" "$out" --reset-form
python3 - "$out/reset-form.pdf" "$out/reset-multi.pdf" <<'PYTHON'
import json, subprocess, sys
objects = json.loads(subprocess.check_output(["qpdf", "--json", sys.argv[1]]))["qpdf"][1]
fields = {v["/T"]: v for o in objects.values() if isinstance(v := o.get("value"), dict) and "/T" in v}
for title, value in [("Name", "u:原值"), ("City", "u:W"), ("Pending", "u:initial"),
                     ("Accept", "/Agreed"), ("Route", "/North")]:
    field = fields["u:" + title]
    assert field["/DV"] == field["/V"] == value
assert fields["u:Locked"]["/V"] == "u:protected"
assert fields["u:City"]["/I"] == [1]
assert fields["u:Accept"]["/AS"] == "/Agreed"
states = [objects["obj:" + ref]["value"]["/AS"] for ref in fields["u:Route"]["/Kids"]]
assert states == ["/North", "/Off"]
multi = json.loads(subprocess.check_output(["qpdf", "--json", sys.argv[2]]))["qpdf"][1]
page = next(o["value"] for o in multi.values() if isinstance(o.get("value"), dict) and "/Annots" in o["value"])
choice = page["/Annots"][0]
assert choice["/I"] == [0, 2] and choice["/V"] == choice["/DV"] == ["u:A", "u:C"]
PYTHON
echo "Verified atomic form reset, cross-page radio states and default exports"
for writer in PDFKitReference PDFAPIClient; do
    "$bin/$writer" "$out/named-$writer.pdf" --named
    "$bin/PDFAPIClient" "$out/named-$writer.pdf" --named --verify
    "$bin/PDFKitReference" "$out/named-$writer.pdf" --named --verify
    qpdf --check "$out/named-$writer.pdf" >/dev/null
    python3 - "$out/named-$writer.retargeted.pdf" <<'PYTHON'
import json, subprocess, sys
subprocess.run(["qpdf", "--check", sys.argv[1]], check=True, stdout=subprocess.DEVNULL)
pdf = json.loads(subprocess.check_output(["qpdf", "--json", sys.argv[1]]))
def resolve(value):
    return pdf["qpdf"][1]["obj:" + value]["value"] if isinstance(value, str) else value
page = resolve(pdf["pages"][0]["object"])
link = resolve(resolve(page["/Annots"])[0])
assert resolve(link["/A"]) == {"/S": "/Named", "/N": "/ZoomViewOut"}
PYTHON
done
# The SDK writer can omit newly constructed outlines. Check PDFCore's tree in both readers.
"$bin/PDFAPIClient" "$out/named-PDFAPIClient.pdf" --named --verify --outline
"$bin/PDFKitReference" "$out/named-PDFAPIClient.pdf" --named --verify --outline
echo "Verified named link actions, outline actions and replacement of chained actions"
for writer in PDFKitReference PDFAPIClient; do
    "$bin/$writer" "$out/popup-$writer.pdf" --popup
    "$bin/PDFAPIClient" "$out/popup-$writer.pdf" --popup --edit
    "$bin/PDFAPIClient" "$out/popup-$writer.edited.pdf" --popup --verify
    "$bin/PDFKitReference" "$out/popup-$writer.edited.pdf" --popup --verify
done
echo "Verified popup parent, bounds and open state with both readers"
for writer in PDFKitReference PDFAPIClient; do
    "$bin/$writer" "$out/stamp-$writer.pdf" --stamp
    "$bin/PDFAPIClient" "$out/stamp-$writer.pdf" --stamp --edit
    "$bin/PDFAPIClient" "$out/stamp-$writer.edited.pdf" --stamp --verify
    "$bin/PDFKitReference" "$out/stamp-$writer.edited.pdf" --stamp --verify
done
echo "Verified named stamps, comments and escaped names with both readers"
"$bin/PDFKitReference" "$out/order-system.pdf" --order
"$bin/PDFAPIClient" "$out/order-system.pdf" --order --verify
"$bin/PDFAPIClient" "$out/order-client.pdf" --order
"$bin/PDFKitReference" "$out/order-client.pdf" --order --verify
"$bin/PDFKitReference" "$out/insert-system.pdf" --insert
"$bin/PDFAPIClient" "$out/insert-system.pdf" --insert --verify
"$bin/PDFAPIClient" "$out/insert-client.pdf" --insert
"$bin/PDFKitReference" "$out/insert-client.pdf" --insert --verify
"$bin/PDFAPIClient" "$out/hybrid.pdf" --hybrid
"$bin/PDFKitReference" "$out/hybrid.pdf" --hybrid --verify
qpdf --check "$out/hybrid.source.pdf"
qpdf --check "$out/hybrid.pdf"
"$bin/PDFAPIClient" "$out/document-copy.pdf" --document-copy
"$bin/PDFKitReference" "$out/document-copy.pdf" --document-copy --verify
"$bin/PDFKitReference" "$out/system-copy.pdf" --document-copy
"$bin/PDFAPIClient" "$out/system-copy.pdf" --document-copy --verify
for mode in none low full; do
    protected="$out/access-$mode.pdf"
    qpdf --encrypt reader owner 256 --print="$mode" --extract=n --modify=none -- "$out/hybrid.pdf" "$protected"
    "$bin/PDFKitReference" "$protected" --permissions > "$protected.reference"
    "$bin/PDFAPIClient" "$protected" --permissions > "$protected.actual"
    diff -u "$protected.reference" "$protected.actual"
done
"$bin/NativeViewClient" --denied "$out/access-none.pdf"
echo "Verified PDF view copy and print permission notifications"
"$bin/PDFKitReference" "$out/system-protected.pdf" --encrypted
"$bin/PDFAPIClient" "$out/system-protected.pdf" --encrypted --verify
# Begin encryption matrix. Legacy algorithms are confined to test inputs.
security="$out/security"
mkdir -p "$security"
"$bin/PDFAPIClient" "$security/source.pdf" --security-source
# An empty user password opens automatically. Unrestricted user access
# still requires owner authentication before editing the packed page tree.
qpdf --object-streams=generate --encrypt "" owner 256 --extract=n -- "$security/source.pdf" "$security/automatic.pdf"
qpdf --object-streams=generate --encrypt reader owner 256 -- "$security/source.pdf" "$security/unrestricted.pdf"
"$bin/PDFAPIClient" "$security/automatic.pdf" --packed-access --empty-user
"$bin/PDFAPIClient" "$security/unrestricted.pdf" --packed-access
for mode in r2 r3 r4-rc4 r4-aes r5 r6; do
    case "$mode" in
        r2) settings=(40 --modify=n --annotate=n) ;;
        r3) settings=(128 --use-aes=n --modify=none) ;;
        r4-rc4) settings=(128 --use-aes=n --force-V4 --modify=none) ;;
        r4-aes) settings=(128 --use-aes=y --cleartext-metadata --modify=none) ;;
        r5) settings=(256 --force-R5 --modify=none) ;;
        r6) settings=(256 --cleartext-metadata --modify=none) ;;
    esac
    src="$security/$mode.pdf"
    dest="$security/$mode-edited.pdf"
    qpdf --object-streams=generate --allow-weak-crypto --encrypt fixture-reader fixture-owner "${settings[@]}" \
        --extract=n -- "$security/source.pdf" "$src"
    qpdf --password=fixture-reader --show-encryption "$src" > "$src.info"
    grep -qx "R = ${mode:1:1}" "$src.info"
    qpdf --password=fixture-reader --show-xref "$src" > "$src.xref"
    grep -q ': compressed;' "$src.xref"
    "$bin/PDFAPIClient" "$src" --edit-protected "$dest"
    "$bin/PDFKitReference" "$dest" --edit-protected "$dest" --verify
    qpdf --password=fixture-reader --check "$dest" > "$dest.info"
    if [[ "$mode" == r5 ]]; then grep -qx 'R = 5' "$dest.info"; else grep -qx 'R = 6' "$dest.info"; fi
    qpdf --password=fixture-reader --json --json-stream-data=inline "$dest" > "$dest.json"
    grep -q 'Packed text' "$dest.json"
    python3 - "$dest.json" <<'PYTHON'
import base64, json, sys
with open(sys.argv[1]) as source:
    objects = json.load(source)["qpdf"][1]
metadata, = [item["stream"] for item in objects.values()
             if item.get("stream", {}).get("dict", {}).get("/Type") == "/Metadata"]
assert b"metadata-marker" in base64.b64decode(metadata["data"])
PYTHON
done
for file in "${files[@]}"; do
    src="$security/packed-$(basename "$file")"
    dest="$security/edited-$(basename "$file")"
    qpdf --object-streams=generate --encrypt fixture-reader fixture-owner 128 --use-aes=y \
        --modify=none --extract=n -- "$file" "$src"
    "$bin/PDFAPIClient" "$src" --encrypted --source "$file" --verify
    "$bin/PDFAPIClient" "$src" --edit-protected "$dest"
    "$bin/PDFKitReference" "$dest" --edit-protected "$dest" --verify
    qpdf --password=fixture-reader --check "$dest" > "$dest.info"
    grep -qx 'R = 6' "$dest.info"
done
python3 Tests/pdf-crypt-fixtures.py "$security" "$bin/PDFAPIClient" "$bin/PDFKitReference"
if [[ -n ${PDF_RECIPIENT_PYTHON:-} ]]; then
    xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos14.0" \
        -I "$bin" "${flags[@]}" Tests/PDFRecipientCheck.swift "${core[@]}" -lc++ -licucore -lz -o "$bin/PDFRecipientCheck"
    "$PDF_RECIPIENT_PYTHON" Tests/pdf-recipient-fixtures.py "$bin/PDFRecipientCheck" "$security/source.pdf" "${files[@]}"
fi
# End encryption matrix
for file in "${files[@]}"; do
    protected="$out/protected-$(basename "$file")"
    "$bin/PDFAPIClient" "$protected" --encrypted --source "$file"
    "$bin/PDFKitReference" "$protected" --encrypted --source "$file" --verify
    qpdf --password=fixture-owner --show-encryption "$protected" > "$protected.security"
    grep -qx 'R = 6' "$protected.security"
    grep -qx 'stream encryption method: AESv3' "$protected.security"
    grep -qx 'string encryption method: AESv3' "$protected.security"
done
for writer in PDFKitReference PDFAPIClient; do
    "$bin/$writer" "$out/burn-$writer.pdf" --write-options
    "$bin/PDFAPIClient" "$out/burn-$writer.pdf" --write-options --verify
    "$bin/PDFKitReference" "$out/burn-$writer.pdf" --write-options --verify
    qpdf --check "$out/burn-$writer.pdf"
done
"$bin/PDFKitReference" "$out/attributes-system.pdf" --attributes
"$bin/PDFAPIClient" "$out/attributes-system.pdf" --attributes --verify
"$bin/PDFAPIClient" "$out/attributes-client.pdf" --attributes
"$bin/PDFKitReference" "$out/attributes-client.pdf" --attributes --verify
"$bin/PDFAPIClient" "$out/xmp.pdf" --xmp
qpdf --check "$out/xmp.pdf"
"$bin/PDFKitReference" "$out/new-system.pdf" --new
"$bin/PDFAPIClient" "$out/new-system.pdf" --new --verify
"$bin/PDFAPIClient" "$out/new-client.pdf" --new
CG_PDF_VERBOSE=1 "$bin/PDFKitReference" "$out/new-client.pdf" --new --verify 2>"$out/new-rewrite.log" || {
    cat "$out/new-rewrite.log" >&2
    exit 1
}
if grep -E 'CGPDFContentStreamCreate caught exception|Failed to copy object' "$out/new-rewrite.log"; then
    echo "PDFKit failed to copy a blank page content stream" >&2
    exit 1
fi
"$bin/PDFKitReference" "$out/boxes-system.pdf" --boxes
"$bin/PDFAPIClient" "$out/boxes-system.pdf" --boxes --verify
"$bin/PDFAPIClient" "$out/boxes-client.pdf" --boxes
"$bin/PDFKitReference" "$out/boxes-client.pdf" --boxes --verify
echo "Verified reciprocal page boxes, rotation and annotation coordinates"
"$bin/PDFKitReference" "$out/rotation-system.pdf" --rotation
"$bin/PDFAPIClient" "$out/rotation-system.pdf" --rotation --verify
"$bin/PDFAPIClient" "$out/rotation-client.pdf" --rotation
"$bin/PDFKitReference" "$out/rotation-client.pdf" --rotation --verify
echo "Verified live PDF page rotations and reciprocal annotated document reopening"
"$bin/PDFKitReference" "$out" --forms
"$bin/PDFAPIClient" "$out" --forms --fill
"$bin/PDFAPIClient" "$out" --forms --verify
"$bin/PDFKitReference" "$out" --forms --verify
echo "Verified shared widget API, live calculations and PDFKit reopening"
mkdir "$out/reference"
# The system FreeText writer may emit FontFile2 with Length1 but no Length.
# Keep that input unchanged for the independent reader, like system.pdf below.
"$bin/PDFKitReference" "$out/reference/legacy-classes.pdf" --legacy-classes
"$bin/PDFAPIClient" "$out/legacy-classes.pdf" --legacy-classes
for legacy in "$out/reference/legacy-classes.pdf" "$out/legacy-classes.pdf"; do
    "$bin/PDFKitReference" "$legacy" --legacy-classes --verify
    "$bin/PDFAPIClient" "$legacy" --legacy-classes --verify
done
qpdf --check "$out/legacy-classes.pdf" >/dev/null
"$bin/PDFKitReference" "$out/reference/legacy-widgets.pdf" --legacy-widgets
"$bin/PDFAPIClient" "$out/legacy-widgets.pdf" --legacy-widgets
for legacy in "$out/reference/legacy-widgets.pdf" "$out/legacy-widgets.pdf"; do
    "$bin/PDFKitReference" "$legacy" --legacy-widgets --verify
    "$bin/PDFAPIClient" "$legacy" --legacy-widgets --verify
done
qpdf --check "$out/legacy-widgets.pdf" >/dev/null
"$bin/PDFAPIClient" "$out/widget-text.pdf" --widget-text
"$bin/PDFAPIClient" "$out/widget-text.pdf" --widget-text --verify
"$bin/PDFKitReference" "$out/widget-text.pdf" --widget-text --verify
qpdf --check "$out/widget-text.pdf" >/dev/null
echo "Verified macOS legacy annotation subclasses, factories and reciprocal reading"
"$bin/PDFKitReference" "$out/reference/system.pdf" >"$out/reference/system.txt"
"$bin/PDFAPIClient" "$out/client.pdf" >"$out/reference/client.txt"
python3 - "$out" <<'PYTHON'
import base64, json, pathlib, subprocess, sys

def callout(file):
    path = pathlib.Path(sys.argv[1]) / file
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]

    def resolve(value):
        return objects["obj:" + value]["value"] if isinstance(value, str) else value

    # An incremental save can retain unreachable old dictionaries.
    page = resolve(pdf["pages"][0]["object"])
    mark = resolve(resolve(page["/Annots"])[0])
    ref = mark["/AP"]["/N"]
    return mark, ref, objects["obj:" + ref]["stream"]

original, reference, stream = callout("callout.pdf")
author, unchanged, retained = callout("callout-author.pdf")
color, _, updated = callout("callout-color.pdf")
assert author["/T"] == "u:Review only" and unchanged == reference and retained == stream
assert original["/Rect"] == stream["dict"]["/BBox"] and stream != updated
assert original["/CL"] == [36, 42, 70, 75, 90, 75] and original["/LE"] == "/ClosedArrow"
assert all(original[key] == color[key] for key in ("/NM", "/CL", "/LE", "/RD", "/Rect", "/SynomancerFont", "/BS"))
print("Verified callout coordinates, metadata-only AP reuse and text recoloring")

def pending_snapshot(stage):
    path = pathlib.Path(sys.argv[1]) / f"pending-{stage}.pdf"
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]
    def resolve(value):
        return objects["obj:" + value]["value"] if isinstance(value, str) else value
    refs = resolve(resolve(pdf["pages"][0]["object"])["/Annots"])
    assert resolve(refs[0])["/Contents"] == "u:Keep"
    if stage == "removed":
        assert len(refs) == 1
        return
    assert len(refs) == 3
    mark, reply = map(resolve, refs[1:])
    assert mark["/Subtype"] == "/Redact" and mark["/NM"] == "u:review-待处理"
    assert reply["/IRT"] == refs[1] and reply["/State"] == "u:Accepted" and reply["/T"] == "u:Reviewer"
    return mark, objects["obj:" + mark["/AP"]["/N"]]["stream"]
added, initial_art = pending_snapshot("added")
moved, same_art = pending_snapshot("moved")
redrawn, new_art = pending_snapshot("redrawn")
pending_snapshot("removed")
assert initial_art == same_art != new_art and redrawn["/C"] == [0, 0, 1]
for key in ("/Rect", "/QuadPoints"):
    assert moved[key] == redrawn[key] == [n + (5 if i % 2 == 0 else -3) for i, n in enumerate(added[key])]
print("Verified pending redaction snapshot geometry, artwork and review links")

pending, _, outline = callout("pending-review.pdf")
revised, _, revised_outline = callout("pending-revised.pdf")
rectangle, _, box_outline = callout("pending-rectangle.pdf")
for key in ("/Rect", "/QuadPoints", "/NM", "/Contents"):
    assert pending[key] == revised[key]
assert rectangle["/OverlayText"] == "u:Review"
for mark, stream, count in [(pending, outline, 2), (revised, revised_outline, 2), (rectangle, box_outline, 1)]:
    assert mark["/Subtype"] == "/Redact" and len(mark["/QuadPoints"]) == count * 8
    ops = base64.b64decode(stream["data"]).split()
    assert ops.count(b"h") == count and b"S" in ops and not {b"f", b"B"}.intersection(ops)
applied = pathlib.Path(sys.argv[1]) / "pending-applied.pdf"
subprocess.run(["qpdf", "--check", applied], check=True, stdout=subprocess.DEVNULL)
clean = subprocess.check_output(["qpdf", "--qdf", "--object-streams=disable", applied, "-"])
assert not any(token in clean for token in [b"/Prev ", b"/Redact", b"Pending review", b"Alpha beta"])
import shutil
if shutil.which("pdftoppm"):
    def preview(path):
        ppm = subprocess.check_output(["pdftoppm", "-cropbox", "-r", "72", "-singlefile", path])
        header, size, maximum, pixels = ppm.split(b"\n", 3)
        assert (header, size, maximum) == (b"P6", b"180 115", b"255") and len(pixels) == 180 * 115 * 3
        return pixels
    # CropBox [10 15 190 130], one pixel inside [27 60 102 105].
    final = preview(applied)
    assert all(final[(180*y+18)*3:(180*y+91)*3] == bytes(73*3) for y in range(26, 69))
    for file in ("pending-review.pdf", "pending-revised.pdf"):
        pixels = preview(applied.parent / file)
        assert any(r > 200 and g < 90 and b < 90 for r, g, b in zip(pixels[::3], pixels[1::3], pixels[2::3]))
        assert pixels[(180*33+85)*3:(180*33+86)*3] == bytes([255]*3)
print("Verified pending redaction outlines and separate permanent removal")

waves, _, first_wave = callout("waves.pdf")
changed, _, second_wave = callout("waves-revised.pdf")
plain, _, default_wave = callout("waves-reset.pdf")
assert waves["/SynomancerUnderlineStyle"] == [1, 5, 0.8]
assert changed["/SynomancerUnderlineStyle"] == [1.5, 8, 1.2]
assert "/SynomancerUnderlineStyle" not in plain
for key in ("/Rect", "/QuadPoints", "/NM", "/Contents"):
    assert waves[key] == changed[key] == plain[key]
for wave, width, segments in [(first_wave, b"0.800000", 66), (second_wave, b"1.200000", 40), (default_wave, b"0.8", 0)]:
    operators = base64.b64decode(wave["data"])
    assert operators.count(width + b" w ") == 3 and operators.count(b" m ") == 3
    assert operators.count(b" c ") == segments
print("Verified wave periods, widths, quad preservation and style reset")

def stamps(file, page_index=0):
    path = pathlib.Path(sys.argv[1]) / file
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]

    def resolve(value):
        return objects["obj:" + value]["value"] if isinstance(value, str) else value

    page_id = pdf["pages"][page_index]["object"]
    page = resolve(page_id)
    marks = list(map(resolve, resolve(page["/Annots"])))
    if page_index:
        assert all(mark["/P"] == page_id for mark in marks)
    return [(mark, objects["obj:" + mark["/AP"]["/N"]]["stream"]) for mark in marks]

keys = stamps("keys.pdf")
updated = stamps("keys-updated.pdf")
assert len(keys) == len(updated) == 3
assert keys[0][0]["/NM"] == "u:field-01" and updated[0][0]["/NM"] == "u:field-02"
assert updated[0][0]["/DA"] == "u:/Cour 16 Tf 1 0 0 rg"
assert "/NM" not in updated[1][0] and updated[1][0]["/Name"] == "/Approved"
assert updated[1][0]["/ReaddleSignType"] == updated[1][0]["/SynoSignType"] == 1
assert updated[1][0]["/ReaddleStampText"] == "u:Signed"
assert "/Contents" in keys[2][0] and "/Contents" not in updated[2][0]
for (old, a), (new, b) in zip(keys, updated):
    assert old["/AP"] == new["/AP"] and a == b

cleared = stamps("appearances-cleared.pdf")
assert len(cleared) == 3
assert all("/SynomancerAppearance" not in mark and "/SynomancerBaseAppearance" not in mark
           for mark, _ in cleared)
path = pathlib.Path(sys.argv[1]) / "clear-streams.pdf"
subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
objects = pdf["qpdf"][1]
def resolved(value):
    return objects["obj:" + value]["value"] if isinstance(value, str) else value
square, link, signature = map(resolved, resolved(resolved(pdf["pages"][0]["object"])["/Annots"]))
assert set(square["/AP"]) == {"/N"} and square["/AP"]["/N"] != "8 0 R"
assert "/AP" not in link and link["/C"] == [0, 0, 1]
assert signature["/AP"]["/N"] == "8 0 R"
assert base64.b64decode(objects["obj:8 0 R"]["stream"]["data"]) == b"0 0 1 rg 0 0 40 40 re f"
rollover = path.with_name("clear-rollover.pdf")
subprocess.run(["qpdf", "--check", rollover], check=True, stdout=subprocess.DEVNULL)
pdf = json.loads(subprocess.check_output(["qpdf", "--json", rollover]))
objects = pdf["qpdf"][1]
link, locked, circle = map(resolved, resolved(resolved(pdf["pages"][0]["object"])["/Annots"]))
assert "/AP" not in link and "/AP" not in circle and locked["/AP"]["/N"] == "8 0 R"
print("Verified removal of shared appearance overrides without changing signature artwork")

initial = stamps("appearances.pdf")
metadata = stamps("appearances-metadata.pdf")
reset = stamps("appearances-reset.pdf")
transferred, foreign_form = stamps("appearances-imported.pdf")[0]
assert len(initial) == len(metadata) == len(reset) == 3
for (first, a), (changed, b) in zip(initial, metadata):
    assert first["/AP"] == changed["/AP"] and first["/NM"] == changed["/NM"] and a == b
assert metadata[0][0]["/T"] == "u:Reviewer" and metadata[1][0]["/Contents"] == "u:Image"
assert reset[1][0]["/AP"] == initial[0][0]["/AP"] and reset[1][1] == initial[0][1]
assert "/SynomancerAppearance" not in reset[0][0] and "/SynomancerBaseAppearance" not in reset[2][0]
assert "/SynomancerBaseAppearance" in initial[2][0]
assert initial[0][1]["dict"]["/BBox"] == [0, 0, 100, 50]
assert b" c " in base64.b64decode(initial[0][1]["data"])
assert transferred["/Subtype"] == "/Square" and transferred["/Contents"] == "u:Destination"
assert transferred["/NM"] != initial[1][0]["/NM"] and foreign_form["data"] == initial[1][1]["data"]

def image_samples(file, form):
    path = pathlib.Path(sys.argv[1]) / file
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]
    image = objects["obj:" + form["dict"]["/Resources"]["/XObject"]["/StampImage"]]["stream"]
    mask = objects["obj:" + image["dict"]["/SMask"]]["stream"]
    return image["data"], mask["data"]

original_samples = image_samples("appearances.pdf", initial[1][1])
assert original_samples == image_samples("appearances-imported.pdf", foreign_form)
assert original_samples == image_samples("appearances-reset.pdf", reset[2][1])
print("Verified custom vector and image forms, metadata reuse, reset and cross-document soft masks")

pens = stamps("pens.pdf")
edited_pens = stamps("pens-edited.pdf")
assert len(pens) == len(edited_pens) == 4
for (mark, appearance), (changed, _), cap in zip(pens, edited_pens, (1, 2, 0, 1)):
    assert f"{cap} J".encode() in base64.b64decode(appearance["data"])
    assert all(mark[k] == changed[k] for k in ("/InkList", "/SynomancerPen", "/NM", "/CA", "/Contents"))
assert edited_pens[1][0]["/BS"]["/D"] == [5, 2]
assert edited_pens[3][0]["/SynomancerPen"] == [2, 0.8, [0, 0.25, 1, 0.5], [1, 0.75]]
assert b"1.200000 w" in base64.b64decode(pens[3][1]["data"])
assert b"1.800000 w" in base64.b64decode(edited_pens[3][1]["data"])
legacy, tapered = stamps("pens-legacy.pdf")[0]
assert legacy["/SynomancerPen"] == [2, 1] and b"3.000000 w" in base64.b64decode(tapered["data"])
foreign, retained = stamps("pens-opaque.pdf")[0]
assert foreign["/T"] == "u:Reviewer" and base64.b64decode(retained["data"]) == b"0 0 4 4 re f"
print("Verified pressure samples, cap operators, dash, legacy taper and imported ink artwork")

shared = stamps("stamp-shared.pdf")
turned = stamps("stamp-turned.pdf")
tinted = stamps("stamp-tinted.pdf")
assert shared[0][0]["/AP"] == shared[1][0]["/AP"]
assert turned[0][0]["/AP"] != turned[1][0]["/AP"]
assert shared[1] == turned[1] == tinted[1]
assert "/Matrix" in turned[0][1]["dict"]
assert "/SMask" in tinted[0][1]["dict"]["/Resources"]["/ExtGState"]["/SynoTint"]
assert tinted[0][0]["/SynoSignType"] == 1 and tinted[0][0]["/T"] == "u:Reviewer"
resized = stamps("stamp-resized.pdf")
assert resized[0][0]["/AP"] == shared[0][0]["/AP"] and resized[1] == shared[1]
assert "/SynomancerDesignRotation" not in resized[0][0]
combined = stamps("stamp-combined.pdf")
retinted = stamps("stamp-retinted.pdf")
half = stamps("stamp-half.pdf")
assert shared[1] == combined[1] == retinted[1] == half[1]
assert combined[0][0]["/Contents"] == "u:Signed 中文" and combined[0][0]["/T"] == "u:Reviewer"
assert "/Contents" not in retinted[0][0] and "/T" not in retinted[0][0]
assert half[0][0]["/Contents"] == "u:Half turn"
assert combined[0][1]["dict"]["/Matrix"] == retinted[0][1]["dict"]["/Matrix"] == [0, 1, -1, 0, 0, 0]
assert half[0][1]["dict"]["/Matrix"] == [0, -1, 1, 0, 0, 0]
def mask_ref(pair):
    return pair[0][1]["dict"]["/Resources"]["/ExtGState"]["/SynoTint"]["/SMask"]["/G"]
assert mask_ref(combined) == mask_ref(retinted) == mask_ref(half)
for path in ("stamp-detached.pdf", "stamp-detached-mask.pdf"):
    detached = stamps(path)
    assert len(detached) == 2 and detached[0][0]["/NM"] != detached[1][0]["/NM"]
    assert all("/SynomancerAppearance" not in m and "/SynomancerStampSource" not in m for m, _ in detached)
    assert all("/Name" not in m and m["/ReaddleSignType"] == 1 for m, _ in detached)
    assert detached[0][1]["dict"]["/Matrix"] == [0, 1, -1, 0, 0, 0]
    assert detached[1][1]["data"] == shared[1][1]["data"]
    assert mask_ref(detached)
seal, stream = stamps("stamp-seal.pdf", page_index=1)[0]
assert seal["/NM"] != "u:old-seal" and seal["/Name"] == "/Office Seal"
assert "/A" not in seal and "/SynoSignType" not in seal and "/SynomancerNamedStamp" not in seal
assert seal["/Rect"] == [75, 40, 145, 85] and base64.b64decode(stream["data"]) == b"0 0 1 rg 0 0 16 36 re f"
assert b"original-only" not in (pathlib.Path(sys.argv[1]) / "stamp-seal.pdf").read_bytes()
for file in ("stamp-states.pdf", "stamp-states-copy.pdf"):
    path = pathlib.Path(sys.argv[1]) / file
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]
    def value(obj):
        return objects["obj:" + obj]["value"] if isinstance(obj, str) else obj
    page = value(pdf["pages"][0]["object"])
    first, second = map(value, value(page["/Annots"]))
    assert first["/AS"] == second["/AS"] == "/Review OK"
    active, sibling = [value(value(mark["/AP"])["/N"]) for mark in (first, second)]
    assert set(active) == set(sibling) == {"/Review OK", "/Off"}
    assert active["/Review OK"] != sibling["/Review OK"]
    assert objects["obj:" + active["/Review OK"]]["stream"]["dict"]["/Matrix"] == [0, 1, -1, 0, 0, 0]
    assert base64.b64decode(objects["obj:" + sibling["/Review OK"]]["stream"]["data"]) == b"0 0 40 20 re f"
    for normal in (active, sibling):
        assert base64.b64decode(objects["obj:" + normal["/Off"]]["stream"]["data"]) == b"0 0 1 rg 0 0 10 40 re f"
for filename in ("stamp-switch.pdf", "stamp-switch-edit.pdf", "stamp-switch-back.pdf"):
    path = pathlib.Path(sys.argv[1]) / filename
    subprocess.run(["qpdf", "--check", path], check=True, stdout=subprocess.DEVNULL)
    pdf = json.loads(subprocess.check_output(["qpdf", "--json", "--json-stream-data=inline", path]))
    objects = pdf["qpdf"][1]
    def resolve_state(obj):
        return objects["obj:" + obj]["value"] if isinstance(obj, str) else obj
    page = resolve_state(pdf["pages"][0]["object"])
    first, second = map(resolve_state, resolve_state(page["/Annots"]))
    assert second["/AS"] == "/Review OK"
    assert first["/AS"] == ("/Review OK" if filename == "stamp-switch-back.pdf" else "/Off")
    if filename == "stamp-switch.pdf":
        assert first["/AP"] == second["/AP"] == {"/N": "10 0 R"}
    else:
        left, right = [resolve_state(resolve_state(m["/AP"])["/N"]) for m in (first, second)]
        assert left["/Review OK"] == right["/Review OK"] and left["/Off"] != right["/Off"]
        assert objects["obj:" + left["/Off"]]["stream"]["dict"]["/Matrix"] == [0, 1, -1, 0, 0, 0]
print("Verified PDF stamp state selection and shared inactive artwork")
before = stamps("stamp-content.pdf")
after = stamps("stamp-content-edited.pdf")
assert all(before[i][0]["/NM"] == after[i][0]["/NM"] for i in range(5))
assert all(before[i][0]["/SynoSignType"] == 1 for i in [1, 2, 4])
assert "/SynoSignType" not in after[4][0]
print("Verified independent stamp transforms, signature mask, identity and shared resources")
PYTHON
diff -u "$out/reference/system.txt" "$out/reference/client.txt"
"$bin/PDFKitReference" "$out/client.pdf" --verify
# The system serializer can omit new outlines. Test both readers against our writer.
"$bin/PDFAPIClient" "$out/navigation.pdf" --navigation
"$bin/PDFKitReference" "$out/navigation.pdf" --navigation --verify
"$bin/PDFAPIClient" "$out/reference/system.pdf" --verify
"$bin/PDFKitReference" "$out" --line
"$bin/PDFAPIClient" "$out" --line --edit
"$bin/PDFAPIClient" "$out" --line --verify
"$bin/PDFKitReference" "$out" --line --verify
echo "Verified shared Swift API and reciprocal annotation edits"
"$bin/PDFPrintCheck" "$out" "${files[0]}"
"$bin/PDFTextCheck" "$out/tagged-order.pdf" "${files[@]}"
"$bin/PDFScriptCheck" "$out" "${files[@]}"
PDF_READING_OUTPUT="$out" "$bin/PDFRecognitionCheck" "${files[@]}"
PDF_READING_OUTPUT="$out" "$bin/PDFReadingCheck" "${files[@]}"
PDF_READING_OUTPUT="$out" "$bin/PDFCatalogCheck" "${files[@]}"
"$bin/PDFLibraryMarksCheck" "$out" "${files[@]}"
for file in "${files[@]}"; do
    test -s "$out/print-${file##*/}"
    "$bin/PDFViewerSmoke" --shapes "$out/${file##*/}"
done
for edited in "$out"/*.pdf; do
    case "${edited##*/}" in
        access-none.pdf|access-low.pdf|access-full.pdf) qpdf --password=reader --check "$edited" ;;
        system-protected.pdf|protected-*.pdf) qpdf --password=fixture-reader --check "$edited" ;;
        *) qpdf --check "$edited" ;;
    esac
done
python3 - "$out" "${files[@]}" <<'CHECK'
import json
import shutil
import subprocess
import sys
from pathlib import Path

for part in (1, 2):
    path = Path(sys.argv[1]) / f"split-form-{part}.pdf"
    objects = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["qpdf"][1]
    catalog = objects["obj:" + objects["trailer"]["value"]["/Root"]]["value"]
    form = objects["obj:" + catalog["/AcroForm"]]["value"]
    if part == 1:
        assert form["/DA"] == "u:/SynomancerHelv 0 Tf 0 g"
        font = form["/DR"]["/Font"]["/SynomancerHelv"]
        assert objects["obj:" + font]["value"]["/BaseFont"] == "/Helvetica"
    else:
        assert "/DA" not in form and "/DR" not in form
    if shutil.which("pdftotext"):
        result = subprocess.run(["pdftotext", str(path), "-"], capture_output=True, check=True)
        assert not result.stderr, result.stderr
        assert (b"only-on-first" in result.stdout) == (part == 1), result.stdout
print("Verified text widget appearance and value after splitting")

for filename in ("hairline-redacted.pdf", "hairline-cut-black.pdf", "hairline-cut-erase.pdf"):
    hairline = Path(sys.argv[1]) / filename
    trailer = subprocess.check_output(["qpdf", "--show-object=trailer", str(hairline)])
    if b"/Prev" in trailer or hairline.read_bytes().count(b"%%EOF") != 1:
        raise SystemExit(f"Unexpected intermediate revision in {filename}")
print("Verified single-revision hairline redaction")

for kind in ("Alpha", "Luminosity"):
    for shape in ("axial", "radial"):
        path = Path(sys.argv[1]) / f"mask-shading-{kind}-{shape}.pdf"
        raw = subprocess.check_output(["qpdf", "--json", str(path)])
        assert all(key not in raw for key in (b'"/SMask"', b'"/Image"', b'"/Shading"', b'"/FunctionType"', b'"/Prev"')), path
print("Verified removal of gradient mask resources and original functions")
for label in ("axial", "radial", "hidden", "nested-Alpha", "nested-Luminosity"):
    path = Path(sys.argv[1]) / f"ramp-{label}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert b'"/SMask"' in raw and b'"/ShadingType"' in raw
    assert all(key not in raw for key in (b'"/Image"', b'"/Prev"')), path
    objects = json.loads(raw)["qpdf"][1]
    forms = [obj["stream"]["dict"] for obj in objects.values()
             if obj.get("stream", {}).get("dict", {}).get("/Subtype") == "/Form"]
    form, = forms
    assert form["/Group"]["/CS"] == "/DeviceGray", path
    ramp = form["/Resources"]["/Shading"]["/Ramp"]
    assert ramp["/ColorSpace"] == "/DeviceGray" and ramp["/ShadingType"] == (3 if label == "radial" else 2)
    fn = ramp["/Function"]
    if label.startswith("nested-"):
        limit = 0.5 if label == "nested-Alpha" else 0.15
        # Outside the retained clip the endpoint colors are clamped.
        assert fn["/Bounds"] == [1 / 16, 15 / 16], path
        lo, hi = limit / 16, limit * 15 / 16
        assert [(part["/C0"][0], part["/C1"][0]) for part in fn["/Functions"]] == [
            (lo, lo), (lo, hi), (hi, hi)], path
        continue
    segments = fn.get("/Functions", [fn])
    for segment in segments:
        for endpoint in ("/C0", "/C1"):
            light, = segment[endpoint]
            # Visible red and blue endpoints have premultiplied light
            # 0.18 and 0.066. The hidden green segment would contribute 0.354.
            assert 0.066 <= light <= 0.18, (path, light)
    assert segments[0]["/C0"] == [0.18] and segments[-1]["/C1"] == [0.066]
for label in ("inverse", "square"):
    path = Path(sys.argv[1]) / f"ramp-transfer-{label}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert b'"/ShadingType"' in raw and b'"/DeviceGray"' in raw, path
    assert all(key not in raw for key in (b'"/TR"', b'"/Image"', b'"/Prev"', b'"/OCProperties"', b'"/FunctionType": 4')), path
for label in ("child", "group", "both"):
    path = Path(sys.argv[1]) / f"ramp-layer-{label}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in raw for key in (b'"/Image"', b'"/Prev"', b'"/OCProperties"')), path
    objects = json.loads(raw)["qpdf"][1]
    def dereference(value):
        return objects["obj:" + value]["value"] if isinstance(value, str) else value
    forms = {key[4:]: obj["stream"]["dict"] for key, obj in objects.items()
             if obj.get("stream", {}).get("dict", {}).get("/Subtype") == "/Form"}
    assert len(forms) >= 3, path
    masks = set()
    for form in forms.values():
        resources = dereference(form["/Resources"])
        states = dereference(resources.get("/ExtGState", {}))
        for state in states.values():
            soft = dereference(state).get("/SMask")
            if soft and soft != "/None":
                masks.add(dereference(soft)["/G"])
    assert len(masks) == (2 if label == "both" else 1), path
    for ref in masks:
        mask = forms[ref]
        assert mask["/Group"]["/CS"] == "/DeviceGray", path
        assert mask["/Resources"]["/Shading"]["/Ramp"]["/ShadingType"] == 2, path
print("Verified nested transparency forms with rebuilt vector masks and no placeholder images")
print("Verified compact vector luminosity masks without temporary images or hidden stops")

for mode in ("Normal", "Multiply", "Screen", "Overlay", "Darken", "Lighten", "ColorDodge", "ColorBurn",
             "HardLight", "SoftLight", "Difference", "Exclusion", "Hue", "Saturation", "Color", "Luminosity"):
    path = Path(sys.argv[1]) / f"mask-blend-{mode}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in raw for key in (b'"/SMask"', b'"/Image"', b'"/Prev"')), mode
    objects = json.loads(raw)["qpdf"][1]
    for obj in objects.values():
        value = obj.get("value")
        if isinstance(value, dict):
            assert value.get("/BM", "/Normal") == "/Normal", mode
print("Verified native soft mask removal for all sixteen PDF blend modes")

for mode in ("ColorDodge", "ColorBurn", "HardLight", "SoftLight", "Difference", "Exclusion",
             "Hue", "Saturation", "Color", "Luminosity"):
    path = Path(sys.argv[1]) / f"blend-{mode}.pdf"
    objects = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["qpdf"][1]
    assert any(isinstance(o.get("value"), dict) and o["value"].get("/BM") == "/" + mode
               for o in objects.values()), mode
print("Verified ten additional native PDF blend modes after redaction")

state_font = Path(sys.argv[1]) / "graphics-state-font.pdf"
objects = json.loads(subprocess.check_output(["qpdf", "--json", str(state_font)]))["qpdf"][1]
resources = objects["obj:3 0 R"]["value"]["/Resources"]
states = resources["/ExtGState"]
assert resources["/Font"]["/T"] == "10 0 R" and states["/Shared"] == "12 0 R"
assert states["/T"]["/Font"][0] != "10 0 R" and states["/T"]["/Font"][1] == 10
assert states["/T"]["/ca"] == 0.75 and states["/T"]["/LW"] == 2
print("Verified independent ExtGState font replacement and preservation of shared resources")

expert = Path(sys.argv[1]) / "expert-type1c.pdf"
program = subprocess.check_output(["qpdf", "--show-object=7", "--filtered-stream-data", str(expert)])
assert len(program) == 76 and program[22:24] == bytes([140, 16])
print("Verified embedded CFF ExpertEncoding after editing")

for kind in ("key", "mask", "stencil"):
    for opacity in ("1", ".5"):
        path = Path(sys.argv[1]) / f"hard-edge-{kind}-{opacity}.pdf"
        objects = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["qpdf"][1]
        images = [item["stream"]["dict"] for item in objects.values()
                  if "/SMask" in item.get("stream", {}).get("dict", {})
                  and item["stream"]["dict"].get("/Subtype") == "/Image"]
        assert len(images) == 1 and images[0].get("/Interpolate") is True, path
        mask = objects["obj:" + images[0]["/SMask"]]["stream"]["dict"]
        assert mask.get("/Interpolate") is True, path
print("Verified matching interpolation for six redacted images and their alpha masks")

for fmt in (2, 8, 10):
    symbolic = Path(sys.argv[1]) / f"symbol-format{fmt}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(symbolic)])
    assert all(key in raw for key in (b'"/FontFile2"', b'"/ToUnicode"', b'"/WinAnsiEncoding"')), symbolic
    if shutil.which("pdftotext"):
        text = subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(symbolic), "-"])
        assert text.strip() == b"YX", (symbolic, text)
print("Verified symbolic TrueType editing with conflicting WinAnsi and cmap formats 2, 8 and 10")

mac_map = Path(sys.argv[1]) / "mac-byte-map.pdf"
raw = subprocess.check_output(["qpdf", "--json", str(mac_map)])
assert b'"/FontFile2"' in raw and b'"/ToUnicode"' in raw, mac_map
if shutil.which("pdftotext"):
    text = subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(mac_map), "-"])
    assert text.strip() == b"YX", text
print("Verified edited TrueType byte encoding with a separate ToUnicode stream")

agl = Path(sys.argv[1]) / "agl-edited.pdf"
raw = subprocess.check_output(["qpdf", "--json", str(agl)])
assert all(key in raw for key in (b'"/alpha"', b'"/beta"', b'"/gamma"', b'"/FontFile2"')), agl
if shutil.which("pdftotext"):
    text = subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(agl), "-"])
    assert text.strip() == "γβα".encode(), text
print("Verified Adobe glyph names after editing a TrueType font without ToUnicode")

edited = Path(sys.argv[1]) / "defaults-edited.pdf"
clean = Path(sys.argv[1]) / "defaults-clean.pdf"
original = subprocess.check_output(["qpdf", "--json", str(edited)])
keys = (b'"/TR2"', b'"/BG2"', b'"/UCR2"', b'"/HT"', b'"/SM"')
assert all(key in original for key in keys), edited
raw = subprocess.check_output(["qpdf", "--json", str(clean)])
assert all(key not in raw for key in keys + (b'"/Prev"', b'"/FontFile2"', b'"/FunctionType"')), clean
if shutil.which("pdftotext"):
    assert subprocess.check_output(["pdftotext", str(edited), "-"]).strip() == b"BA"
if shutil.which("pdftoppm"):
    for path in (edited, clean):
        ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
        magic, size, depth, samples = ppm.split(b"\n", 3)
        assert (magic, size, depth) == (b"P6", b"320 240", b"255")
        for x in (26, 44):
            offset = ((70 - 50) * 4 * 320 + (x - 8) * 4) * 3
            expected = (255, 255, 255) if path == clean and x == 26 else (255, 128, 128)
            assert all(abs(a - b) <= 2 for a, b in zip(samples[offset:offset+3], expected)), path
print("Verified graphics state defaults after editing and redaction")

edited = Path(sys.argv[1]) / "none-edited.pdf"
clean = Path(sys.argv[1]) / "none-clean.pdf"
original = subprocess.check_output(["qpdf", "--json", str(edited)])
assert all(key in original for key in (b'"/Separation"', b'"/None"', b'"/Ghost"')), edited
raw = subprocess.check_output(["qpdf", "--json", str(clean)])
assert all(key not in raw for key in (b'"/Separation"', b'"/Ghost"', b'"/Prev"', b'"/FontFile2"')), clean
images = {key: item["stream"]["dict"] for key, item in json.loads(raw)["qpdf"][1].items()
          if item.get("stream", {}).get("dict", {}).get("/Subtype") == "/Image"}
assert len(images) == 2, clean
color, = [image for image in images.values() if "/SMask" in image]
assert images["obj:" + color["/SMask"]]["/ColorSpace"] == "/DeviceGray", clean
print("Verified nonmarking ink is retained on edit and omitted from the redacted copy")

spot = Path(sys.argv[1]) / "spot-edited.pdf"
clean = Path(sys.argv[1]) / "spot-clean.pdf"
original = subprocess.check_output(["qpdf", "--json", str(spot)])
assert all(key in original for key in (b'"/Separation"', b'"/InkBlue"', b'"/InkRed"')), spot
raw = subprocess.check_output(["qpdf", "--json", str(clean)])
assert all(key not in raw for key in (b'"/Separation"', b'"/InkBlue"', b'"/InkRed"', b'"/Prev"', b'"/FontFile2"')), clean
if shutil.which("pdftotext"):
    assert subprocess.check_output(["pdftotext", str(spot), "-"]).strip() == b"BA"
if shutil.which("pdftoppm"):
    ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(clean)])
    magic, size, depth, samples = ppm.split(b"\n", 3)
    assert (magic, size, depth) == (b"P6", b"320 240", b"255")
    for x, y, rgb in ((24, 59, (255,255,255)), (16, 59, (255,0,0)), (42, 59, (191,191,255)),
                      (58, 59, (64,64,64)), (74, 59, (0,0,0)), (24, 44, (255,0,0)),
                      (40, 44, (255,255,255)), (56, 44, (255,170,170)),
                      (56, 31, (191,191,255)), (72, 31, (0,0,255))):
        offset = 3 * ((70 - y) * 4 * 320 + (x - 8) * 4)
        pixel = samples[offset:offset + 3]
        assert all(abs(a - b) <= 2 for a, b in zip(pixel, rgb)), (clean, x, y, pixel)
print("Verified Separation paint, image tints and redaction")

paint = Path(sys.argv[1]) / "indexed-paint.pdf"
clean = Path(sys.argv[1]) / "indexed-paint-clean.pdf"
assert b'"/Indexed"' in subprocess.check_output(["qpdf", "--json", str(paint)])
raw = subprocess.check_output(["qpdf", "--json", str(clean)])
assert all(key not in raw for key in (b'"/Indexed"', b'"/Prev"', b'"/FontFile2"')), clean
if shutil.which("pdftotext"):
    assert subprocess.check_output(["pdftotext", str(paint), "-"]).strip() == b"BA"
if shutil.which("pdftoppm"):
    ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(clean)])
    magic, size, depth, samples = ppm.split(b"\n", 3)
    assert (magic, size, depth) == (b"P6", b"320 240", b"255")
    for x, y, rgb in ((24, 59, (255,255,255)), (16, 59, (0,0,255)), (42, 59, (188,188,188)),
                      (58, 59, (0,255,0)), (74, 59, (127,127,255)), (24, 43, (64,64,64)),
                      (42, 43, (191,191,191)), (58, 43, (0,0,255)), (74, 43, (255,0,0))):
        offset = 3 * ((70 - y) * 4 * 320 + (x - 8) * 4)
        pixel = samples[offset:offset + 3]
        assert all(abs(a - b) <= 2 for a, b in zip(pixel, rgb)), (clean, x, y, pixel)
print("Verified indexed paint editing and redaction")

palette = Path(sys.argv[1]) / "profile-palette.pdf"
raw = subprocess.check_output(["qpdf", "--json", str(palette)])
assert all(key not in raw for key in (b'"/Indexed"', b'"/CalGray"', b'"/Prev"')), palette
if shutil.which("pdftoppm"):
    ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(palette)])
    magic, size, depth, samples = ppm.split(b"\n", 3)
    assert (magic, size, depth) == (b"P6", b"320 240", b"255")
    for y, left, right in ((60, 255, 188), (46, 137, 188), (32, 64, 191), (18, 255, 188)):
        for x, expected in ((32, left), (64, right)):
            offset = 3 * ((70 - y) * 4 * 320 + (x - 8) * 4)
            pixel = samples[offset:offset + 3]
            assert all(abs(v - expected) <= 2 for v in pixel), (palette, x, y, pixel)
print("Verified profiled palette and inline image redaction")

for filename in ("cal-gray.pdf", "cal-rgb.pdf"):
    path = Path(sys.argv[1]) / filename
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in raw for key in (b'"/CalGray"', b'"/CalRGB"', b'"/Prev"')), path
    if shutil.which("pdftoppm"):
        ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
        magic, size, depth, samples = ppm.split(b"\n", 3)
        assert (magic, size, depth) == (b"P6", b"320 240", b"255")
        for x, y, expected in ((25, 60, 255), (38, 60, 188), (48, 46, 188), (48, 32, 188), (48, 18, 67)):
            offset = 3 * ((70 - y) * 4 * 320 + (x - 8) * 4)
            pixel = samples[offset:offset + 3]
            assert all(abs(v - expected) <= 2 for v in pixel), (filename, x, y, pixel)
print("Verified calibrated color space resources after redaction")

unknown = Path(sys.argv[1]) / "type3-unknown.pdf"
removed = Path(sys.argv[1]) / "type3-unknown-erased.pdf"
parsed = json.loads(subprocess.check_output(["qpdf", "--json", str(unknown)]))
def type3_dict(value):
    return parsed["qpdf"][1]["obj:" + value]["value"] if isinstance(value, str) else value
resources = type3_dict(type3_dict(parsed["pages"][0]["object"])["/Resources"])
face = type3_dict(type3_dict(resources["/Font"])["/T"])
assert face["/FontBBox"] == [0, 0, 0, 0] and face["/FontMatrix"][4:] == [0, 0], face
assert "/SynomancerType3Cell" not in face, face
raw = subprocess.check_output(["qpdf", "--json", str(removed)])
assert all(key not in raw for key in (b'"/Type3"', b'"/CharProcs"', b'"/Prev"', b'"/Image"')), removed
if shutil.which("pdftotext"):
    assert subprocess.check_output(["pdftotext", str(unknown), "-"]).strip() == b"BA", unknown
if shutil.which("pdftoppm"):
    for path in (unknown, removed):
        ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
        magic, size, depth, samples = ppm.split(b"\n", 3)
        assert (magic, size, depth) == (b"P6", b"320 240", b"255")
        for x in (19, 30, 38, 43, 68):
            offset = 3 * ((70 - 39) * 4 * 320 + (x - 8) * 4)
            red = x in (43, 68) or (x == 30 and path == unknown)
            assert tuple(samples[offset:offset + 3]) == ((255, 0, 0) if red else (255, 255, 255)), (path, x)
print("Verified translated Type 3 edits with unknown font bounds and whole-glyph redaction")

mirrored = Path(sys.argv[1]) / "type3-mirror.pdf"
erased = Path(sys.argv[1]) / "type3-mirror-erased.pdf"
raw = subprocess.check_output(["qpdf", "--json", str(mirrored)])
assert b'"/Type3"' in raw and b'"/CharProcs"' in raw, mirrored
raw = subprocess.check_output(["qpdf", "--json", str(erased)])
assert all(key not in raw for key in (b'"/Type3"', b'"/CharProcs"', b'"/Prev"', b'"/Image"')), erased
if shutil.which("pdftoppm"):
    # Check the edited translated font directly, plus its Td control.
    control = Path(sys.argv[1]) / "type3-mirror-td.pdf"
    for path in (mirrored, control, erased):
        ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
        magic, size, depth, samples = ppm.split(b"\n", 3)
        assert (magic, size, depth) == (b"P6", b"320 240", b"255")
        if path == mirrored:
            mirror_pixels = samples
        elif path == control:
            assert samples == mirror_pixels, "translated Type 3 glyphs differ from Td control"
        for x, expected in ((47, (255, 0, 0)), (55, (255, 0, 0)), (27, (0, 0, 255))):
            if path == erased and x != 27:
                expected = (255, 255, 255)
            offset = 3 * ((70 - 36) * 4 * 320 + (x - 8) * 4)
            pixel = samples[offset:offset + 3]
            assert tuple(pixel) == expected, (path, x, pixel)
print("Verified reflected Type 3 positioning and whole-glyph redaction")

for stem, expected in (("bloc", {b"bloc", b"bdat"}), ("raw-cbdt", {b"CBDT", b"CBLC"})):
    edited = Path(sys.argv[1]) / f"{stem}-edited.pdf"
    embedded = subprocess.check_output(["qpdf", "--show-object=7", "--filtered-stream-data", str(edited)])
    count = int.from_bytes(embedded[4:6], "big")
    tags = {embedded[i:i+4] for i in range(12, 12 + count * 16, 16)}
    assert expected <= tags and not tags.intersection({b"EBLC", b"EBDT"}), tags
    erased = Path(sys.argv[1]) / f"{stem}-erased.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(erased)])
    assert all(key not in raw for key in (b'"/Image"', b'"/FontFile2"', b'"/Prev"')), erased
    if shutil.which("pdftotext"):
        assert subprocess.check_output(["pdftotext", str(edited), "-"]).strip() == b"BA"
print("Verified legacy and raw CBDT bitmap font editing and removal of redacted bitmap resources")

indexed_files = [Path(sys.argv[1]) / f"indexed-cff-{kind}.pdf"
                 for kind in ("simple", "direct", "mapped", "type0-direct", "type0-mapped")]
original = Path("Applications/Synomancer/Reader/ReaderMathFonts.bundle/cmunrm.otf").read_bytes()
for path in indexed_files:
    embedded = subprocess.check_output(["qpdf", "--show-object=7", "--filtered-stream-data", str(path)])
    assert embedded == original, path
    objects = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["qpdf"][1]
    binding = objects["obj:3 0 R"]["value"]["/Resources"]["/Font"]["/T"]
    font = objects["obj:" + binding]["value"]
    if path == indexed_files[0]:
        assert font["/Subtype"] == "/Type1" and font["/FontDescriptor"]["/FontFile3"] == "7 0 R", font
    else:
        descendant = font["/DescendantFonts"][0]
        assert descendant["/Subtype"] == "/CIDFontType0", font
        assert "/CIDToGIDMap" not in descendant and descendant["/FontDescriptor"]["/FontFile3"] == "7 0 R", font
        assert font["/ToUnicode"] == "11 0 R"
        if path in (indexed_files[2], indexed_files[4]):
            assert objects["obj:" + font["/Encoding"]]["stream"]["dict"]["/Type"] == "/CMap"
        else:
            assert font["/Encoding"] == "/Identity-H"
    if shutil.which("pdftoppm"):
        rendered = subprocess.run(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)],
                                  check=True, capture_output=True)
        assert not rendered.stderr, (path, rendered.stderr)
        if path == indexed_files[0]:
            reference_cff = rendered.stdout
            pixels = reference_cff.split(b"\n", 3)[3]
            for left in (16, 76):
                assert sum(pixels[(320*y+left)*3:(320*y+left+60)*3].count(0) for y in range(45, 112)) > 150
        else:
            assert rendered.stdout == reference_cff, path
print("Verified unchanged indexed OpenType CFF programs after body edits")

cff2_files = [Path(sys.argv[1]) / f"cff2-{kind}.pdf" for kind in ("Type1", "CIDFontType0", "CIDFontType2")]
original = Path("Tests/Fixtures/PDFVariableCFF2.otf").read_bytes()
for path in cff2_files:
    embedded = subprocess.check_output(["qpdf", "--show-object=7", "--filtered-stream-data", str(path)])
    if embedded != original:
        raise SystemExit(f"Edited CFF2 font changed in {path.name}")
print("Verified unchanged embedded CFF2 programs after body edits")
simple = cff2_files[0]
objects = json.loads(subprocess.check_output(["qpdf", "--json", str(simple)]))["qpdf"][1]
binding = objects["obj:3 0 R"]["value"]["/Resources"]["/Font"]["/T"]
ref = objects["obj:" + binding]["value"]["/FontDescriptor"]["/FontFile3"]
static_simple = subprocess.check_output(["qpdf", "--show-object=" + ref.split()[0], "--filtered-stream-data", str(simple)])
named = (Path(sys.argv[1]) / "cff2-named.otf").read_bytes()
def sfnt_tables(blob):
    def integer(i, n=4):
        return int.from_bytes(blob[i:i+n], "big")
    return {blob[i:i+4]: blob[integer(i+8):integer(i+8)+integer(i+12)]
            for i in range(12, 12 + 16 * integer(4, 2), 16)}
old, new = sfnt_tables(original), sfnt_tables(named)
assert old.keys() == new.keys() and new[b"post"][:4] == bytes([0, 2, 0, 0])
assert old[b"head"][:8] == new[b"head"][:8] and old[b"head"][12:] == new[b"head"][12:]
for tag in old.keys() - {b"head", b"post"}:
    assert old[tag] == new[tag], tag
assert sum(int.from_bytes(named[i:i+4], "big") for i in range(0, len(named), 4)) % (1 << 32) == 0xb1b0afba
def verify_instance(blob):
    tables = sfnt_tables(blob)
    assert b"CFF " in tables and b"CFF2" not in tables and b"fvar" not in tables
    assert tables[b"CFF "][0] == 1
    for tag in (b"OS/2", b"hhea", b"hmtx", b"maxp", b"cmap", b"name"):
        assert tables[tag] == old[tag], tag
    assert sum(int.from_bytes(blob[i:i+4], "big") for i in range(0, len(blob), 4)) % (1 << 32) == 0xb1b0afba
verify_instance(static_simple)
for path in cff2_files[1:]:
    tree = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["qpdf"][1]
    binding = tree["obj:3 0 R"]["value"]["/Resources"]["/Font"]["/T"]
    child = tree["obj:" + binding]["value"]["/DescendantFonts"][0]
    assert child["/Subtype"] == "/CIDFontType0" and "/CIDToGIDMap" not in child
    number = child["/FontDescriptor"]["/FontFile3"].split()[0]
    verify_instance(subprocess.check_output(["qpdf", "--show-object=" + number, "--filtered-stream-data", str(path)]))
def cff2_output(tool, path):
    output = ["-"] if tool[0] == "pdftotext" else []
    result = subprocess.run([*tool, str(path), *output], check=True, capture_output=True)
    assert not result.stderr, (path, result.stderr)
    return result.stdout
if shutil.which("pdftoppm"):
    raster = ["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320"]
    ppm = cff2_output(raster, simple)
    magic, size, depth, samples = ppm.split(b"\n", 3)
    assert (magic, size, depth) == (b"P6", b"320 240", b"255")
    assert samples[3 * (66 * 320 + 25)] == 255 and samples[3 * (66 * 320 + 73)] == 0
    assert cff2_output(raster, cff2_files[1]) == ppm
    swapped = cff2_output(raster, cff2_files[2]).split(b"\n", 3)[3]
    assert swapped[3 * (66 * 320 + 25)] == 0 and swapped[3 * (66 * 320 + 73)] == 255
    print("Verified named CFF2 triangle and rectangle with Poppler")

alias = Path(sys.argv[1]) / "cff2-alias.pdf"
objects = json.loads(subprocess.check_output(["qpdf", "--json", str(alias)]))["qpdf"][1]
binding = objects["obj:3 0 R"]["value"]["/Resources"]["/Font"]["/T"]
face = objects["obj:" + binding]["value"]
assert face["/Encoding"]["/Differences"] == [65, "/B", "/A", 67, "/A", 90, "/Un#used"], face
assert face["/Encoding"]["/Custom"] == "/Keep" and face["/ToUnicode"] == "11 0 R", face
assert objects["obj:12 0 R"]["value"][2] == "/uni0041"
ref = face["/FontDescriptor"]["/FontFile3"]
assert subprocess.check_output(["qpdf", "--show-object=" + ref.split()[0], "--filtered-stream-data", str(alias)]) == static_simple
if shutil.which("pdftotext"):
    assert cff2_output(["pdftotext"], alias).strip() == b"ABX"
if shutil.which("pdftoppm"):
    alias_ppm = cff2_output(raster, alias)
    alias_pixels = alias_ppm.split(b"\n", 3)[3]
    for y in range(240):
        row = 3 * 320 * y
        assert alias_pixels[row:row+336] == samples[row:row+336], y
        assert alias_pixels[row+336:row+480] == samples[row+48:row+192], y
print("Verified CFF2 aliases, independent ToUnicode text and retained original Differences")

if shutil.which("pdftotext"):
    for kind in (1, 2, 6, 7):
        strike = Path(sys.argv[1]) / f"blank-strike-{kind}.pdf"
        result = subprocess.run(["pdftotext", str(strike), "-"], check=True, capture_output=True)
        if result.stdout.strip() != b"BA" or result.stderr.strip():
            raise SystemExit(f"Blank strike extraction failed for {strike.name}: {result.stdout!r} {result.stderr!r}")
    print("Verified edited metrics-only bitmap glyphs with Poppler")
    sample = Path(sys.argv[1]) / "inherited-map.pdf"
    result = subprocess.run(["pdftotext", str(sample), "-"], check=True, capture_output=True)
    if result.stdout.strip() != b"CBA" or result.stderr.strip():
        raise SystemExit(f"Poppler inherited CMap extraction failed: {result.stdout!r} {result.stderr!r}")
    assert subprocess.check_output(["pdftotext", str(state_font), "-"]).strip() == b"CAB"
    body_named = Path(sys.argv[1]) / "body-named-map.pdf"
    result = subprocess.run(["pdftotext", str(body_named), "-"], check=True, capture_output=True)
    assert result.stdout.strip() == b"BCA" and not result.stderr.strip(), (result.stdout, result.stderr)
    bmp = Path(sys.argv[1]) / "full-bmp.pdf"
    assert subprocess.check_output(["pdftotext", str(bmp), "-"]).strip() == b"CAB"
    named = Path(sys.argv[1]) / "named-unicode-base.pdf"
    assert subprocess.check_output(["pdftotext", str(named), "-"]).strip() == b"CAB"
    direct = Path(sys.argv[1]) / "direct-unicode.pdf"
    assert subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(direct), "-"]).strip() == "文中".encode()
    print("Verified inherited and named ToUnicode CMap extraction with Poppler")
    for filename, expected in (("utf-inherited.pdf", "文𠂇"), ("wide-cmap.pdf", "😀ECBA"),
                               ("partial-child.pdf", "X𠂇")):
        # Some versions diagnose source codes longer than two bytes in ToUnicode.
        result = subprocess.run(["pdftotext", "-enc", "UTF-8", str(Path(sys.argv[1]) / filename), "-"],
                                check=True, capture_output=True)
        assert result.stdout.strip() == expected.encode("utf-8"), (filename, result.stdout)
        if result.stderr:
            print(filename, "Poppler diagnostics:", len(result.stderr.splitlines()), result.stderr.splitlines()[0])
    for key in ("Identity-H", "GBK-EUC-H", "UniGB-UCS2-V"):
        path = Path(sys.argv[1]) / f"partial-{key}.pdf"
        result = subprocess.run(["pdftotext", "-enc", "UTF-8", str(path), "-"], check=True, capture_output=True)
        assert result.stdout.strip() == "X中".encode() and not result.stderr, (key, result.stdout, result.stderr)
    print("Verified edited partial ToUnicode extraction with Poppler")
    print("Verified edited wide CMap extraction with Poppler")
    for encoding in ("UniGB-UCS2-H", "UniGB-UCS2-V", "GBK-EUC-H", "GBK2K-H", "Identity-H"):
        path = Path(sys.argv[1]) / f"named-{encoding}.pdf"
        text = subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(path), "-"]).strip()
        if text != "文中".encode("utf-8"):
            raise SystemExit(f"Poppler extraction failed for {encoding}: {text!r}")
    print("Verified edited Chinese text without ToUnicode with Poppler")
    for filename in ("opentype-cff.pdf", "type1c.pdf"):
        path = Path(sys.argv[1]) / filename
        text = subprocess.check_output(["pdftotext", str(path), "-"]).strip()
        if text != b"ABC":
            raise SystemExit(f"Poppler extraction failed for {filename}: {text!r}")
    subfonts = Path(sys.argv[1]) / "cid-subfonts.pdf"
    assert subprocess.check_output(["pdftotext", str(subfonts), "-"]).strip() == b"BAB"
    print("Verified sparse CID subfont text after editing with Poppler")
    matrix = Path(sys.argv[1]) / "matrix-type1c.pdf"
    assert subprocess.check_output(["pdftotext", str(matrix), "-"]).strip() == b"CAB"
    print("Verified edited Type1C, custom FontMatrix and OpenType CFF text with Poppler")
    for path in indexed_files:
        result = subprocess.run(["pdftotext", str(path), "-"], check=True, capture_output=True)
        assert result.stdout.strip() == b"AB", (path, result.stdout, result.stderr)
        assert not result.stderr, (path, result.stderr)
    print("Verified indexed OpenType CFF extraction with Poppler")
    for path in cff2_files:
        text = cff2_output(["pdftotext"], path).strip()
        if text != b"AB":
            raise SystemExit(f"CFF2 extraction failed for {path.name}: {text!r}")
    print("Verified edited CFF2 text with Poppler")
    for filename, expected in (("type3-edited.pdf", b"DCBA"), ("type3-nested.pdf", b"AB")):
        type3 = Path(sys.argv[1]) / filename
        text = subprocess.check_output(["pdftotext", str(type3), "-"]).strip()
        if text != expected:
            raise SystemExit(f"Type 3 extraction failed for {filename}: {text!r}")
    print("Verified edited and nested Type 3 text with Poppler")
    for mode in (1, 2, 4, 5, 6, 7):
        source = Path(sys.argv[1]) / f"text-mode-{mode}.pdf"
        text = subprocess.check_output(["pdftotext", str(source), "-"]).strip()
        if text != b"BA":
            raise SystemExit(f"Text render mode {mode} extraction failed: {text!r}")
    print("Verified edited stroked and clipping text with Poppler")
    for filename, expected in (("group-edited.pdf", b"BA"), ("group-redacted.pdf", b"")):
        source = Path(sys.argv[1]) / filename
        text = subprocess.check_output(["pdftotext", str(source), "-"]).strip()
        if text != expected:
            raise SystemExit(f"Transparency group extraction failed for {filename}: {text!r}")
    print("Verified edited and redacted transparency groups with Poppler")
else:
    print("Skipped Poppler text extraction (pdftotext unavailable)")

def page_order(path):
    data = subprocess.check_output(["qpdf", "--json", "--json-key=pages", str(path)])
    return [(p["object"], p.get("label")) for p in json.loads(data)["pages"]]

def decoded(path, ref):
    return subprocess.check_output(["qpdf", "--show-object=" + ref.split()[0], "--filtered-stream-data", str(path)])

for name, codes, text in (("Symbol", b"E5A5626141", "∑∞βαΑ"), ("ZapfDingbats", b"AC48253433", "①★☎✔✓")):
    path = Path(sys.argv[1]) / f"standard-{name}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    font = doc["qpdf"][1]["obj:" + page["object"]]["value"]["/Resources"]["/Font"]["/T"]
    assert font["/BaseFont"] == "/" + name and "/Encoding" not in font
    content = b" ".join(decoded(path, ref) for ref in page["contents"])
    assert b"<%s> Tj" % codes in content and b"/ActualText" not in content
    if shutil.which("pdftotext"):
        result = subprocess.run(["pdftotext", "-enc", "UTF-8", str(path), "-"], check=True, capture_output=True)
        assert result.stdout.strip() == text.encode() and not result.stderr, (name, result.stdout, result.stderr)
print("Verified edited Symbol and ZapfDingbats byte encodings")

# Editing visible text must retain the original layer bindings and hidden bytes.
path = Path(sys.argv[1]) / "optional-layers.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
catalog = objects["obj:" + objects["trailer"]["value"]["/Root"]]["value"]
layers = catalog["/OCProperties"]
props = objects["obj:" + page["object"]]["value"]["/Resources"]["/Properties"]
assert layers["/OCGs"] == [props["/Show"], props["/Hide"]]
assert layers["/D"]["/OFF"] == [props["/Hide"]]
content = b" ".join(decoded(path, ref) for ref in page["contents"])
assert b"(HIDE)" in content and b"<434142> Tj" in content
if shutil.which("pdftotext"):
    result = subprocess.run(["pdftotext", str(path), "-"], check=True, capture_output=True)
    assert result.stdout.strip() == b"CAB" and not result.stderr, (result.stdout, result.stderr)
print("Verified visible edit, hidden layer and default visibility after reopening")

path = Path(sys.argv[1]) / "annotation-layers.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
def layer_object(value):
    return objects["obj:" + value]["value"] if isinstance(value, str) else value
layers = layer_object(objects["trailer"]["value"]["/Root"])["/OCProperties"]
shown, hidden = layers["/OCGs"]
assert layers["/D"]["/OFF"] == [hidden]
entries = layer_object(layer_object(page["object"])["/Annots"])
square, link, widget, active = map(layer_object, entries)
assert square["/OC"] == shown and square["/Contents"] == "u:Checked"
assert layer_object(link["/OC"])["/OCGs"] == [shown, hidden]
assert widget["/OC"] == hidden and widget["/V"] == "u:Hidden"
assert layer_object(active["/OC"])["/VE"] == ["/And", shown, ["/Not", hidden]]
print("Verified saved annotation layer bindings and hidden widget value")

path = Path(sys.argv[1]) / "usage-layers.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
layers = layer_object(objects["trailer"]["value"]["/Root"])["/OCProperties"]
assert [rule["/Event"] for rule in layers["/D"]["/AS"]] == ["/View", "/Print", "/Export"]
screen, paper, hidden = map(layer_object, layers["/OCGs"])
assert screen["/Usage"]["/View"]["/ViewState"] == "/ON" and paper["/Usage"]["/Print"]["/PrintState"] == "/ON"
assert hidden["/Usage"]["/Print"]["/PrintState"] == "/OFF"
content = b" ".join(decoded(path, ref) for ref in page["contents"])
assert b"<434142> Tj" in content and b"(XYZ) Tj" in content and b"(HIDE) Tj" in content
print("Verified saved View and Print rules and original non-view layer streams")

for direction, mode in (("h", 0), ("v", 1)):
    path = Path(sys.argv[1]) / f"cid-zero-{direction}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    objects = doc["qpdf"][1]
    resources = layer_object(layer_object(page["object"])["/Resources"])
    face = layer_object(layer_object(resources["/Font"])["/T"])
    encoding = decoded(path, face["/Encoding"])
    assert f"/WMode {mode}".encode() in encoding and b"<41> <44>" in encoding
    assert b"<44> <44> 38" in encoding and b"<42>" not in encoding
    assert b"<43424144> Tj" in b" ".join(decoded(path, ref) for ref in page["contents"])
print("Verified sparse CID zero fallback and explicit notdef overrides after horizontal and vertical edits")

for kind in ("TrueType", "Type1"):
    path = Path(sys.argv[1]) / f"installed-{kind}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    objects = doc["qpdf"][1]
    resources = layer_object(layer_object(page["object"])["/Resources"])
    face = layer_object(layer_object(resources["/Font"])["/T"])
    assert face["/Subtype"] == "/" + kind and face["/BaseFont"] == "/ArialMT"
    assert face["/Widths"] == [525.5, 660, 525.5] and face["/Encoding"]["/Differences"] == [65, "/B", "/A"]
    assert not any(key.startswith("/FontFile") for key in layer_object(face["/FontDescriptor"]))
    assert b"<4342> Tj" in b" ".join(decoded(path, ref) for ref in page["contents"])
print("Verified installed font names, encodings and widths without embedding local fonts")

path = Path(sys.argv[1]) / "zoom-layers.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
layers = layer_object(objects["trailer"]["value"]["/Root"])["/OCProperties"]
small, big, hidden = map(layer_object, layers["/OCGs"])
assert small["/Usage"]["/Zoom"]["/max"] == big["/Usage"]["/Zoom"]["/min"] == 2
assert [layer_object(a)["/OC"] for a in layer_object(layer_object(page["object"])["/Annots"])] == layers["/OCGs"]
content = b" ".join(decoded(path, ref) for ref in page["contents"])
assert b"<4F574C> Tj" in content and b"(HIGH) Tj" in content and b"(NEVER) Tj" in content
print("Verified saved zoom thresholds, annotation layers and hidden text")

# A hidden glyph must constrain subsequent paint without contributing
# text. Redacting one point in that outline removes the entire silhouette.
for suffix, ink in (("print", 0), ("erased", 255)):
    path = Path(sys.argv[1]) / f"hidden-clip-{suffix}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    objects = doc["qpdf"][1]
    assert "/OCProperties" not in layer_object(objects["trailer"]["value"]["/Root"])
    if shutil.which("pdftoppm"):
        ppm = subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
        magic, size, depth, samples = ppm.split(b"\n", 3)
        assert (magic, size, depth) == (b"P6", b"320 240", b"255")
        def value(x, y):
            return samples[3 * (4 * (70 - y) * 320 + 4 * (x - 8))]
        assert value(18, 52) == ink and value(26, 52) == 255 and value(66, 20) == 0, suffix
print("Verified hidden glyph clipping and whole-glyph removal from printed and redacted pages")

# ActualText alone can make extraction appear correct. Check both the
# edited code sequence and the expanded parent and child mappings.
path = Path(sys.argv[1]) / "rectangular-cmap.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
font_ref = objects["obj:" + page["object"]]["value"]["/Resources"]["/Font"]["/T"]
font = objects["obj:" + font_ref]["value"]
encoding = decoded(path, font["/Encoding"])
assert b"6 begincodespacerange" in encoding and b"usecmap" not in encoding
for lead in (b"91", b"92", b"93"):
    assert b"<%s40> <%sFE>" % (lead, lead) in encoding.splitlines()
    assert b"<%s308130> <%s39FE39>" % (lead, lead) in encoding.splitlines()
for entry in (b"<9141> 36", b"<92318131> 37", b"<9342> 38", b"<9241> 39"):
    assert entry in encoding.splitlines()
content = b" ".join(decoded(path, ref) for ref in page["contents"])
assert b"<9241923181319141> Tj" in content
print("Verified rectangular CMap prefixes, inherited CIDs and edited source bytes")

# Check explicit overrides and recovered text in the actual font resource,
# independently of marked-content ActualText and the PDFCore reader.
for name, first, second in (("Identity-H", b"11CF", b"0ED3"), ("GBK-EUC-H", b"D6D0", b"CEC4"),
                            ("UniGB-UCS2-V", b"4E2D", b"6587"), ("child", b"F0A08287", b"E69687")):
    path = Path(sys.argv[1]) / f"partial-{name}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    objects = doc["qpdf"][1]
    ref = objects["obj:" + page["object"]]["value"]["/Resources"]["/Font"]["/T"]
    font = objects["obj:" + ref]["value"]
    entries = decoded(path, font["/ToUnicode"]).splitlines()
    value = b"D840DC87" if name == "child" else b"4E2D"
    assert b"<%s> <%s>" % (first, value) in entries, name
    assert b"<%s> <0058>" % second in entries, name
    if name == "child":
        # Unused 中 and the edited 𠂇 share CID 4559. Flattening must
        # retain both source spellings even when only one occurs on the page.
        assert b"<E4B880> <E4B8BF> <4E00>" in entries, name
        assert b"<F0A08287> 4559" in decoded(path, font["/Encoding"]).splitlines(), name
    content = b" ".join(decoded(path, item) for item in page["contents"])
    assert b"<%s%s>" % (second, first) in content, name
print("Verified partial ToUnicode recovery, explicit overrides and saved source bytes")

# Inspect exact source bytes independently of PDFCore's own decoder. A
# single-byte 41 and three-byte 000041 have distinct glyphs and text.
path = Path(sys.argv[1]) / "wide-cmap.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
page, = doc["pages"]
objects = doc["qpdf"][1]
font_ref = objects["obj:" + page["object"]]["value"]["/Resources"]["/Font"]["/T"]
font = objects["obj:" + font_ref]["value"]
encoding = decoded(path, font["/Encoding"])
unicode_map = decoded(path, font["/ToUnicode"])
for code, cid, value in ((b"41", b"36", b"0041"), (b"8141", b"37", b"0042"),
                         (b"000041", b"38", b"0043"), (b"00020000", b"40", b"0045"),
                         (b"FFFFFFFF", b"41", b"D83DDE00")):
    assert b"<%s> %s" % (code, cid) in encoding.splitlines()
    assert b"<%s> <%s>" % (code, value) in unicode_map.splitlines()
content = b" ".join(decoded(path, ref) for ref in page["contents"])
assert b"<FFFFFFFF00020000000041>" in content and b"<814141>" in content
print("Verified mixed 1-4 byte CMaps and edited TJ source bytes")

quoted = Path(sys.argv[1]) / "quoted-edits.pdf"
control = Path(sys.argv[1]) / "quoted-control.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(quoted)]))
content = b" ".join(decoded(quoted, ref) for ref in doc["pages"][0]["contents"])
assert b"1.23456789 Tw" in content and b".23456789 Tc" in content and content.count(b"T*") == 2, content
if shutil.which("pdftotext"):
    def quote_text(path):
        return b"".join(subprocess.check_output(["pdftotext", str(path), "-"]).split())
    assert quote_text(quoted) == quote_text(control) == b"TopBATailDCEFLast"
if shutil.which("pdftoppm"):
    def quote_pixels(path):
        return subprocess.check_output(["pdftoppm", "-singlefile", "-cropbox", "-scale-to", "320", str(path)])
    assert quote_pixels(quoted) == quote_pixels(control)
print("Verified edited PDF quote operators against explicit line and spacing commands")

moved = Path(sys.argv[1]) / "wide-moved.pdf"
doc = json.loads(subprocess.check_output(["qpdf", "--json", str(moved)]))
stream = b" ".join(decoded(moved, ref) for ref in doc["pages"][0]["contents"])
assert stream.count(b"/SynomancerText 1") == 1 and b"/ActualText <FEFF00410042004300440045>" in stream, stream
before, marked = stream.split(b"BDC")
body, after = marked.split(b"EMC")
assert body.strip() == b"[<418141000041> 50.000000 <0001FFFF00020000>] TJ", body
assert b" Ts" in before and b" Ts" in after and b" TJ" in before and b" TJ" in after, stream
if shutil.which("pdftotext"):
    result = subprocess.run(["pdftotext", "-enc", "UTF-8", str(moved), "-"], check=True, capture_output=True)
    assert result.stdout.strip() == b"ABCDE", (result.stdout, result.stderr)
    if result.stderr:
        assert set(result.stderr.splitlines()) == {b"Syntax Warning: Invalid entry in bfchar block in ToUnicode CMap"}, result.stderr
        print(moved.name, "Poppler diagnostics:", len(result.stderr.splitlines()), result.stderr.splitlines()[0])
print("Verified mixed-width selection and re-edit after moving marked text")

for stem, expected, mirrors in (("neighbors", "AEC😀", 3), ("neighbors-again", "DBC😀", 2), ("short", "AB", 1)):
    path = Path(sys.argv[1]) / f"wide-{stem}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    content = b" ".join(decoded(path, ref) for ref in page["contents"])
    assert content.count(b"/SynomancerText 1") == mirrors, (path, content)
    if stem.startswith("neighbors"):
        assert content.count(b"% adjacent\n[<000041> 25 <FFFFFFFF>] TJ") == 1, content
    if shutil.which("pdftotext"):
        result = subprocess.run(["pdftotext", "-enc", "UTF-8", str(path), "-"], check=True, capture_output=True)
        assert result.stdout.strip() == expected.encode("utf-8"), (path, result.stdout)
        if result.stderr:
            assert set(result.stderr.splitlines()) == {b"Syntax Warning: Invalid entry in bfchar block in ToUnicode CMap"}, result.stderr
            print(path.name, "Poppler diagnostics:", len(result.stderr.splitlines()), result.stderr.splitlines()[0])
print("Verified adjacent 1-4 byte text, leading-zero collisions and repeated edits")

# Check the encoded page string and inherited maps independently. The
# inherited sample deliberately reassigns U+20087 to the CID for U+4E2D.
for name, codes in (("UniGB-UTF8-H", b"E69687F0A08287"), ("UniGB-UTF16-V", b"6587D840DC87"),
                    ("UniGB-UTF32-H", b"0000658700020087"), ("inherited", b"E69687F0A08287")):
    path = Path(sys.argv[1]) / f"utf-{name}.pdf"
    doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
    page, = doc["pages"]
    objects = doc["qpdf"][1]
    font_ref = objects["obj:" + page["object"]]["value"]["/Resources"]["/Font"]["/T"]
    font = objects["obj:" + font_ref]["value"]
    content = b" ".join(decoded(path, ref) for ref in page["contents"])
    assert b"<%s>" % codes in content, name
    if name == "inherited":
        assert b"<F0A08287> 4559" in decoded(path, font["/Encoding"]).splitlines()
        assert b"<F0A08287> <D840DC87>" in decoded(path, font["/ToUnicode"]).splitlines()
    else:
        assert font["/Encoding"] == "/" + name and "/ToUnicode" not in font
        if shutil.which("pdftotext"):
            text = subprocess.check_output(["pdftotext", "-enc", "UTF-8", str(path), "-"]).strip()
            assert text == "文𠂇".encode("utf-8"), (name, text)
print("Verified edited UTF-8, UTF-16, UTF-32 and inherited CMap source bytes")

# The original right-hand pixel is outside the soft mask. Inspect
# both RGB and the new image alpha stream, independently of the page clip.
for filename in ("mask-overlap.pdf", "mask-redacted.pdf", "nested-mask.pdf"):
    path = Path(sys.argv[1]) / filename
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in raw for key in (b'"/Font"', b'"/ToUnicode"', b'"/Prev"')), path
    doc = json.loads(raw)
    page, = doc["pages"]
    objects = doc["qpdf"][1]
    if filename != "mask-overlap.pdf":
        # A transparency group may own the image inside a Form XObject.
        images = {key[4:]: obj["stream"]["dict"] for key, obj in objects.items()
                  if obj.get("stream", {}).get("dict", {}).get("/Subtype") == "/Image"}
        ref, = [key for key, fields in images.items() if "/SMask" in fields]
        alpha = images[ref]["/SMask"]
        assert set(images) == {ref, alpha}
        assert all((fields["/Width"], fields["/Height"]) == (2, 1) for fields in images.values())
        expected = bytes.fromhex("123456000000") if filename == "nested-mask.pdf" else bytes(6)
        assert decoded(path, ref) == expected
        assert b'"/Luminosity"' not in raw and b'"/Alpha"' not in raw
        assert decoded(path, alpha) == bytes.fromhex("ff00")
    else:
        assert not page["images"] and b'"/SMask"' not in raw
        opacities = {o["value"]["/ca"] for o in objects.values()
                     if isinstance(o.get("value"), dict) and "/ca" in o["value"]}
        assert {0.5, 0.75} <= opacities
    if shutil.which("pdftotext"):
        assert not subprocess.check_output(["pdftotext", str(path), "-"]).strip()
print("Verified native and nested soft mask coverage, sanitized image data and removed fonts")

for label in ("rgb", "square", "inverse", "inverse-gray", "sample8", "sample16", "stitched", "reversed", "packed12", "large",
              "calc-alpha", "calc-gray", "calc-stitch", "spline"):
    path = Path(sys.argv[1]) / f"transfer-{label}.pdf"
    raw = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in raw for key in (b'"/SMask"', b'"/TR"', b'"/FunctionType"', b'"/Image"', b'"/Prev"'))
print("Verified removal of mask transfer functions and backdrop resources after native redaction")

for mode in ("Alpha", "Luminosity"):
    # Native output retains nine decimal places. A covered cell must not
    # survive as an unused graphics state, even inside an empty group.
    expected = [round(128 / 255, 9)] if mode == "Alpha" else [0.11, round(0.59 * 128 / 255, 9), 0.30]
    sanitized = []
    for secret in ("40", "c0"):
        path = Path(sys.argv[1]) / f"cells-{mode}-{secret}.pdf"
        raw = subprocess.check_output(["qpdf", "--json", str(path)])
        assert all(token not in raw for token in (b'"/Image"', b'"/SMask"', b'"/Prev"'))
        objects = json.loads(raw)["qpdf"][1]
        levels = sorted({o["value"]["/ca"] for o in objects.values()
                         if isinstance(o.get("value"), dict) and "/ca" in o["value"]} - {1})
        assert levels == expected, (path, levels)
        sanitized.append(path.read_bytes())
    assert sanitized[0] == sanitized[1], mode
print("Verified image soft mask opacity levels and removal of original images")

# A covered sample must disappear from the color function itself. Removing
# the clip from the output should not recover either original hidden color.
for kind in ("linear", "radial"):
    tables = []
    for hidden in ("00ff00", "ffff00"):
        path = Path(sys.argv[1]) / f"ramp-{kind}-{hidden}.pdf"
        doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
        page, = doc["pages"]
        assert not page["images"]
        # Inspect every endpoint of the native piecewise-linear function.
        # There must be no hidden color in a child or an unused resource.
        objects = doc["qpdf"][1]
        shading, = [obj["value"] for obj in objects.values()
                    if isinstance(obj.get("value"), dict) and "/ShadingType" in obj["value"]]
        assert shading["/ShadingType"] == (2 if kind == "linear" else 3)
        def endpoints(fn):
            if fn["/FunctionType"] == 3:
                for child in fn["/Functions"]:
                    yield from endpoints(child)
            else:
                assert fn["/FunctionType"] == 2 and fn["/N"] == 1
                yield fn["/C0"]
                yield fn["/C1"]
        colors = list(endpoints(shading["/Function"]))
        assert all(g == 0 for r, g, b in colors)
        assert max(c[0] for c in colors) > 100 / 255 and max(c[2] for c in colors) > 100 / 255
        tables.append(path.read_bytes())
    assert tables[0] == tables[1], kind
print("Verified hidden linear and radial samples cannot affect exported color tables")

for filename in [f"shading-redacted-{index}.pdf" for index in range(4)] + ["shading-domains.pdf"]:
    path = Path(sys.argv[1]) / filename
    doc = subprocess.check_output(["qpdf", "--json", str(path)])
    page, = json.loads(doc)["pages"]
    tokens = b" ".join(decoded(path, ref) for ref in page["contents"]).split()
    assert b"sh" in tokens and b"BT" not in tokens and not page["images"]
    assert all(key not in doc for key in (b'"/Font"', b'"/Prev"', b'"/ToUnicode"'))
    if shutil.which("pdftotext"):
        assert not subprocess.check_output(["pdftotext", str(path), "-"]).strip()
if shutil.which("pdftotext"):
    path = Path(sys.argv[1]) / "shading-edited.pdf"
    assert subprocess.check_output(["pdftotext", str(path), "-"]).strip() == b"BA"
print("Verified vector shadings and removed source text resources")

mask_glyphs = ["mask-type3.pdf"] + [f"mask-strike-{mode}-{state}.pdf"
                                    for mode in ("Alpha", "Luminosity") for state in ("kept", "edge", "hit")]
mask_glyphs.extend(f"mask-clip-{mode}.pdf" for mode in range(4, 8))
for filename in mask_glyphs:
    path = Path(sys.argv[1]) / filename
    doc = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(key not in doc for key in (b'"/Font"', b'"/CharProcs"', b'"/FontFile2"', b'"/Image"',
                                          b'"/SMask"', b'"/Prev"')), path
print("Verified removal of clipped text, Type 3 and bitmap glyph resources from redacted soft masks")

strikes = [base + suffix for base in ("simple", "cid")
           for suffix in ("", "-indexed", "-jpeg", "-tiff", *(f"-cbdt{i}" for i in range(1, 6)))]
for kind in strikes:
    for state in ("kept", "removed"):
        path = Path(sys.argv[1]) / f"strike-{kind}-{state}.pdf"
        doc = subprocess.check_output(["qpdf", "--json", str(path)])
        assert all(key not in doc for key in (b'"/Font"', b'"/FontFile2"', b'"/Prev"')), path
        page, = json.loads(doc)["pages"]
        tokens = b" ".join(decoded(path, ref) for ref in page["contents"]).split()
        assert b"BT" not in tokens and b"c" in tokens, path
        if state == "kept":
            image, = page["images"]
            assert (image["width"], image["height"]) == (16, 16)
            expected = "fe0000" if kind.endswith("-jpeg") else "ff0000"
            assert decoded(path, image["object"]) == bytes.fromhex(expected) * 256
        else:
            assert not page["images"] and b'"/Image"' not in doc, path
print("Verified whole bitmap glyph deletion and retained native RGB strikes")

for suffix in ("4", "5", "6", "7", "image", *(f"knockout-{i}" for i in range(4, 8))):
    path = Path(sys.argv[1]) / f"text-clip-{suffix}.pdf"
    doc = subprocess.check_output(["qpdf", "--json", str(path)])
    assert all(token not in doc for token in (b'"/Prev"', b'"/Font"', b'"/ToUnicode"', b'PDFTest-Regular')), path
    assert path.read_bytes().count(b"%%EOF") == 1
    page, = json.loads(doc)["pages"]
    tokens = b" ".join(decoded(path, ref) for ref in page["contents"]).split()
    # Knockout layers retain their isolated vector Form XObjects.
    forms = [key[4:] for key, obj in json.loads(doc)["qpdf"][1].items()
             if obj.get("stream", {}).get("dict", {}).get("/Subtype") == "/Form"]
    if forms:
        assert b"Do" in tokens
        for ref in forms:
            tokens.extend(decoded(path, ref).split())
    assert b"BT" not in tokens and b"l" in tokens
    if suffix == "image":
        image, = page["images"]
        assert (image["width"], image["height"]) == (2, 1)
        assert decoded(path, image["object"]) == bytes.fromhex("000000abcdef")
    else:
        assert not page["images"]
    if shutil.which("pdftotext"):
        assert not subprocess.check_output(["pdftotext", str(path), "-"]).strip(), path
print("Verified sanitized text clips, resources and raw RGB")

# The protected fixture is 2 x 1 inches. Check the ink below the midline
# and the corresponding blank area above it in the raw, top-down RGB rows.
for dpi in (150, 300):
    path = Path(sys.argv[1]) / f"host-printed-{dpi}.pdf"
    page, = json.loads(subprocess.check_output(["qpdf", "--json", "--json-key=pages", str(path)]))["pages"]
    image, = page["images"]
    assert (image["width"], image["height"]) == (2 * dpi, dpi)
    assert b"BT" not in b" ".join(decoded(path, obj) for obj in page["contents"]).split()
    rgb = decoded(path, image["object"])
    assert len(rgb) == 6 * dpi * dpi
    for x, y, value in ((36, 24, 0), (36, 48, 255), (108, 24, 255)):
        offset = 3 * (((72 - y) * dpi // 72) * 2 * dpi + x * dpi // 72)
        assert rgb[offset:offset + 3] == bytes([value]) * 3, (path, x, y)

# Inspect the sanitized native samples even if an alpha mask hides them.
for angle in (0, 90, 180, 270):
    path = Path(sys.argv[1]) / f"native-{angle}.pdf"
    page, = json.loads(subprocess.check_output(["qpdf", "--json", "--json-key=pages", str(path)]))["pages"]
    image, = page["images"]
    assert (image["width"], image["height"]) == (2, 1)
    assert decoded(path, image["object"]) == bytes.fromhex("000000abcdef")
    tokens = b" ".join(decoded(path, ref) for ref in page["contents"]).split()
    assert b"BT" not in tokens and b"c" in tokens
print("Verified native redaction outlines and raw RGB at all four rotations")

# Inspect the embedded image before any PDF drawing operations. An overlay on
# top of an unmodified bitmap must not pass this check.
for angle, (x, y, width, height) in {
    0: (18, 24, 80, 60), 90: (24, 62, 60, 80),
    180: (62, 36, 80, 60), 270: (36, 18, 60, 80)
}.items():
    for style, value in (("blackout", 0), ("erase", 255)):
        path = Path(sys.argv[1]) / f"redacted-{angle}-{style}.pdf"
        doc = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))
        if len(doc["pages"]) != 2 or doc["outlines"] or doc["acroform"]["hasacroform"]:
            raise SystemExit(f"Unexpected navigation or form in {path}")
        for page in doc["pages"]:
            image, = page["images"]
            stream = b" ".join(decoded(path, obj) for obj in page["contents"]).split()
            if stream.count(b"Do") != 1 or b"BT" in stream or image["name"].encode() not in stream:
                raise SystemExit(f"Unexpected page content in {path}")
            if page["pageposfrom1"] == 1:
                rgb = decoded(path, image["object"])
                w, h = image["width"], image["height"]
                offset = 3 * (int((height - y) * h / height) * w + int(x * w / width))
                if len(rgb) != 3 * w * h or rgb[offset:offset+3] != bytes([value] * 3):
                    raise SystemExit(f"Mask was not burned into the source pixels in {path}")
print("Verified redacted image streams at all four rotations")

for dpi in (300, 600, 857, 1200):
    path = Path(sys.argv[1]) / f"redacted-wide-{dpi}.pdf"
    page, = json.loads(subprocess.check_output(["qpdf", "--json", str(path)]))["pages"]
    images = {image["name"].encode(): image for image in page["images"]}
    ops = b" ".join(decoded(path, obj) for obj in page["contents"]).split()
    x = 0
    for i, op in enumerate(ops):
        if op != b"Do":
            continue
        image = images[ops[i - 1]]
        w, h = image["width"], image["height"]
        rgb = decoded(path, image["object"])
        if h != dpi or len(rgb) != 3 * w * h:
            raise SystemExit(f"Wrong tile size in {path}")
        row = rgb[3 * w * (h // 2):3 * w * (h // 2 + 1)]
        for j in range(w):
            point = (x + j + 0.5) * 72 / dpi
            if 480 <= point <= 510 and row[3*j:3*j+3] != bytes(3):
                raise SystemExit(f"Unmasked source pixel at {point} in {path}")
            if (point < 478 or point > 512) and row[3*j+1] < 245:
                raise SystemExit(f"Unexpected mask outside selection in {path}")
        x += w
    if x != (1200 * dpi + 71) // 72:
        raise SystemExit(f"Unexpected raster width {x} in {path}")
print("Verified full-width 300, 600, 857 and 1200 DPI redactions across image boundaries")

widget = Path(sys.argv[1]) / "generated-widget.pdf"
form = json.loads(subprocess.check_output(["qpdf", "--json", "--json-key=acroform", str(widget)]))["acroform"]
fields = {field["fullname"]: field for field in form["fields"]}
if (len(form["fields"]) != 2 or fields["label"]["value"] != "u:表单"
        or fields["label"]["quadding"] != 2 or not fields["flag"]["ischeckbox"]
        or fields["flag"]["value"] != "/Accept" or fields["flag"]["annotation"]["appearancestate"] != "/Accept"):
    raise SystemExit("Saved form value, alignment or checkbox state changed")
print("Verified inherited text and checkbox state")

invoice = Path(sys.argv[1]) / "scripted-invoice.pdf"
calculated = json.loads(subprocess.check_output(["qpdf", "--json", "--json-key=acroform", str(invoice)]))["acroform"]
amounts = {field["fullname"]: field["value"] for field in calculated["fields"]}
if len(calculated["fields"]) != 3 or amounts != {"Amount": "u:17.50", "Total": "u:35", "Tax": "u:1.75"}:
    raise SystemExit("Scripted invoice values changed on reopen")
print("Verified scripted form values")

for source in map(Path, sys.argv[2:]):
    original = page_order(source)
    if original != page_order(Path(sys.argv[1]) / source.name):
        raise SystemExit("Page identity or authored numbering changed")
    if len(original) >= 4:
        retained = page_order(Path(sys.argv[1]) / ("batch-" + source.name))
        expected = [ref for i, (ref, _) in enumerate(original) if i not in (1, len(original) - 2)]
        if [ref for ref, _ in retained] != expected:
            raise SystemExit("Batch move and deletion changed surviving page identities or order")
    print("Verified page identity and labels", len(original))
CHECK
"$bin/PDFViewerSmoke" --signatures "$out" "${files[@]}"
for file in "${files[@]}"; do
    "$bin/PDFViewerSmoke" "$file"
done
echo "Verified copies in $out"
