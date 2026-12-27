#!/bin/bash
# Inspect a Release build produced by swift test --scratch-path .build/unified -c release.
# Inspect direct framework links and unresolved symbols of the assembled products.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=${EBOOK_BIN_DIR:-.build/unified/release}
pattern='ImageIO|ColorSync|CoreGraphics|GraphicsCore(CG|HBCG)|So[0-9]+CG[A-Z]|_k?CG[A-Z]'
failure=0
for module in CRasterCodec BookCompression PublicationCore EPUBCore KindleCore KindleMOBI KindleKF8 EBookStyles \
              EBookRenderer EBookMVGRenderer GraphicsCore GraphicsCoreHB SwiftMathCore CSS SVG SVGHBText EBook EBookLayout MVG SVGMVGRenderer; do
    symbols=$(nm -u "$bin/$module.o")
    count=$(awk -v re="$pattern" '$0 ~ re {seen[$0]=1} END {print length(seen)}' <<< "$symbols")
    printf '%-22s %s\n' "$module" "$count"
    if (( count > 0 )); then
        failure=1
    fi
    if grep -Eq 'CoreText|GraphicsCoreCT|_k?CT[A-Z]' <<< "$symbols"; then
        echo "$module still references Core Text" >&2
        failure=1
    fi
done
for binary in "$bin/libEBookLayoutDynamic.dylib" "$bin/HBLayoutProbe"; do
    links=$(otool -L "$binary")
    if grep -E 'lib(jpeg|tiff|lcms|webp)|ImageIO|ColorSync|CoreGraphics|CoreText' <<< "$links"; then
        echo "$binary links a platform graphics framework or external image codec." >&2
        failure=1
    fi
    symbols=$(nm -u "$binary")
    if grep -E "$pattern|CoreText|GraphicsCoreCT|_k?CT[A-Z]" <<< "$symbols"; then
        echo "$binary still contains platform graphics references." >&2
        failure=1
    fi
done
# Drawing allows Quartz, but even the system and SVG paths must decode independently.
for binary in "$bin/SVGHBRenderer.o" "$bin/EBookSystemRenderer.o" "$bin/libEBookRendering.dylib" "$bin/HBRenderProbe"; do
    links=$(otool -L "$binary")
    symbols=$(nm -u "$binary")
    if grep -E 'lib(jpeg|tiff|lcms|webp)|ImageIO|ColorSync|_k?CGImageSource|CoreText|GraphicsCoreCT|_k?CT[A-Z]' <<< "$links$symbols"; then
        echo "$binary still references a platform decoder, color manager or Core Text." >&2
        failure=1
    fi
done
exit "$failure"
