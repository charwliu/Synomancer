#!/usr/bin/env bash
# Prove a client can resolve, build and use PDFCore with no viewer package present.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/PDFReplayQA
work=$(mktemp -d "$PWD/.build/PDFReplayQA/core.XXXXXX")
mkdir -p "$work/Sources/Client" "$work/Libraries"
cp Tests/PDFAPIClient.swift "$work/Sources/Client/"
for package in PDF GraphicsCore; do
    mkdir "$work/Libraries/$package"
    cp -R "Libraries/$package"/{Package.swift,Sources,Tests} "$work/Libraries/$package/"
done
mkdir "$work/Libraries/OpenSSLSupport"
cp Libraries/OpenSSLSupport/Package.swift "$work/Libraries/OpenSSLSupport/"
cd "$work"
cat >Package.swift <<'SWIFT'
// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "StandalonePDFClient",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "Libraries/PDF"), .package(path: "Libraries/GraphicsCore", traits: [])],
    targets: [.executableTarget(name: "Client", dependencies: [
        .product(name: "PDFCore", package: "PDF"),
        .product(name: "PDFCatalogCore", package: "PDF"),
        .product(name: "GraphicsCore", package: "GraphicsCore")
    ])]
)
SWIFT
swift build -c release --jobs 3 --product Client
bin=$(swift build -c release --show-bin-path)/Client
links=$(otool -L "$bin")
symbols=$(nm -u "$bin")
if grep -Eq 'PDFKit|OBJC_CLASS_\$_PDF(Document|Page|View|Selection|Annotation)' <<<"$links $symbols"; then
    echo "Unexpected system PDFKit dependency in $bin" >&2
    exit 1
fi
"$bin" "$work/edited.pdf" --navigation
"$bin" "$work/edited.pdf" --navigation --verify
qpdf --check "$work/edited.pdf"
"$bin" "$work/order.pdf" --order
"$bin" "$work/order.pdf" --order --verify
qpdf --check "$work/order.pdf"
"$bin" "$work/insert.pdf" --insert
"$bin" "$work/insert.pdf" --insert --verify
qpdf --check "$work/insert.pdf"
"$bin" "$work/hybrid.pdf" --hybrid
"$bin" "$work/hybrid.pdf" --hybrid --verify
qpdf --check "$work/hybrid.source.pdf"
qpdf --check "$work/hybrid.pdf"
"$bin" "$work/burn.pdf" --write-options
qpdf --check "$work/burn.pdf"
"$bin" "$work/document-copy.pdf" --document-copy
qpdf --check "$work/document-copy.pdf"
qpdf --encrypt reader owner 256 --print=none --extract=n --modify=none -- "$work/burn.pdf" "$work/permissions.pdf"
"$bin" "$work/permissions.pdf" --permissions
"$bin" "$work/attributes.pdf" --attributes
"$bin" "$work/attributes.pdf" --attributes --verify
qpdf --check "$work/attributes.pdf"
"$bin" "$work/xmp.pdf" --xmp
qpdf --check "$work/xmp.pdf"
"$bin" "$work/new.pdf" --new
"$bin" "$work/new.pdf" --new --verify
qpdf --check "$work/new.pdf"
"$bin" "$work/boxes.pdf" --boxes
"$bin" "$work/boxes.pdf" --boxes --verify
qpdf --check "$work/boxes.pdf"
# The first directory of a linearized PDF points forward to the main one.
qpdf --linearize "$work/xmp.pdf" "$work/linear.pdf"
# Exercise each PNG scanline filter in a seven-byte cross-reference row.
python3 - "$work" <<'PY'
from pathlib import Path
import struct, sys, zlib
root = Path(sys.argv[1])
body = bytearray(b"%PDF-1.7\n")
rows = [struct.pack(">BIH", 0, 0, 65535)]
for number, obj in enumerate([
    b"<< /Type /Catalog /Pages 2 0 R >>",
    b"<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
    b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources <<>> >>",
], 1):
    rows.append(struct.pack(">BIH", 1, len(body), 0))
    body.extend(b"%d 0 obj\n%s\nendobj\n" % (number, obj))
rows.append(struct.pack(">BIH", 1, len(body), 0))
raw = bytearray()
for mode, row in enumerate(rows):
    raw.append(mode)
    prior = rows[mode - 1] if mode else bytes(7)
    for i, value in enumerate(row):
        a, b, c = row[i - 1] if i else 0, prior[i], prior[i - 1] if i else 0
        paeth = min((a, b, c), key=lambda v: abs(a + b - c - v))
        raw.append((value - (0, a, b, (a + b) // 2, paeth)[mode]) % 256)
compressed = zlib.compress(raw)
stream = (b"4 0 obj\n<< /Type /XRef /Size 5 /Root 1 0 R /W [1 4 2] /Filter /FlateDecode "
          b"/DecodeParms << /Columns 7 /Predictor 15 >> /Length %d >>\nstream\n%s\nendstream\nendobj\n"
          b"startxref\n%d\n%%%%EOF\n" % (len(compressed), compressed, len(body)))
(root / "predicted.pdf").write_bytes(body + stream)
# A classic table can retain stale stream keys after third-party conversion.
plain = b"xref\n0 4\n0000000000 65535 f \n"
for row in rows[1:4]:
    plain += b"%010d 00000 n \n" % struct.unpack(">BIH", row)[1]
plain += (b"trailer\n<< /Root 1 0 R /Size 4 /Type /XRef >>\nstartxref\n%d\n%%%%EOF\n" % len(body))
(root / "classic.pdf").write_bytes(body + plain)
PY
for pdf in "$work"/{linear,predicted,classic}.pdf; do
    "$bin" "$pdf" --xref
    qpdf --check "$pdf"
done
echo "Verified standalone PDFCore in $work"
