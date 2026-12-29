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
cd "$work"
cat >Package.swift <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StandalonePDFClient",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "Libraries/PDF")],
    targets: [.executableTarget(name: "Client", dependencies: [.product(name: "PDFCore", package: "PDF")])]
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
"$bin" "$work/attributes.pdf" --attributes
"$bin" "$work/attributes.pdf" --attributes --verify
qpdf --check "$work/attributes.pdf"
"$bin" "$work/new.pdf" --new
"$bin" "$work/new.pdf" --new --verify
qpdf --check "$work/new.pdf"
"$bin" "$work/boxes.pdf" --boxes
"$bin" "$work/boxes.pdf" --boxes --verify
qpdf --check "$work/boxes.pdf"
echo "Verified standalone PDFCore in $work"
