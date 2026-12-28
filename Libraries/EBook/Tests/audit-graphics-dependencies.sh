#!/bin/bash
# Inspect a Release build produced by swift test --scratch-path .build/unified -c release.
# Inspect direct framework links and unresolved symbols of the assembled products.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=${EBOOK_BIN_DIR:-.build/unified/release}
pattern='ImageIO|ColorSync|CoreGraphics|GraphicsCore(CG|HBCG)|So[0-9]+CG[A-Z]|_k?CG[A-Z]'
failure=0
# Installed fonts use Core Text for discovery and font tables. The vendored
# HarfBuzz object also contains an unused platform shaper. Require OT explicitly.
hb=../GraphicsCore/Sources
grep -Fq 'const char *shapers[] = {"ot", NULL};' "$hb/CHarfBuzz/include/CHarfBuzz.h"
grep -Fq 'return hb_shape_full(font, buffer, features, count, shapers);' "$hb/CHarfBuzz/include/CHarfBuzz.h"
grep -Fq 'graphicscore_shape_ot(' "$hb/GraphicsCoreHB/HBFonts.swift"
if grep -En 'hb_shape(_full)?[[:space:]]*[(]' "$hb"/GraphicsCoreHB/*.swift; then exit 1; fi
fontAPI='^(_CTFont(Copy(FamilyName|FullName|PostScriptName|Traits)|CreateWithName|GetSymbolicTraits|ManagerCopyAvailablePostScriptNames)|_kCTFont(Weight|Width)Trait)$'
vendor=$(nm -u "$bin/CHarfBuzz.o" | grep -E '^_k?(CT|CG)[A-Z]')
withoutFontBridge() {
    VENDOR="$vendor" awk -v api="$fontAPI" '
        BEGIN { n=split(ENVIRON["VENDOR"],a,"\n"); for(i=1;i<=n;i++) allowed[a[i]]=1 }
        !($0 in allowed) && $0 !~ api'
}
for module in CRasterCodec BookCompression PublicationCore EPUBCore KindleCore KindleMOBI KindleKF8 EBookStyles \
              EBookRenderer EBookMVGRenderer GraphicsCore GraphicsCoreHB SwiftMathCore CSS SVG SVGHBText EBook EBookLayout MVG SVGRenderer; do
    symbols=$(nm -u "$bin/$module.o")
    if [[ $module == GraphicsCoreHB ]]; then
        symbols=$(grep -Ev "$fontAPI" <<< "$symbols" || true)
    fi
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
    if grep -E 'lib(jpeg|tiff|lcms|webp)|ImageIO|ColorSync' <<< "$links"; then
        echo "$binary links a platform graphics framework or external image codec." >&2
        failure=1
    fi
    symbols=$(nm -u "$binary")
    symbols=$(withoutFontBridge <<< "$symbols")
    if grep -E "$pattern|CoreText|GraphicsCoreCT|_k?CT[A-Z]" <<< "$symbols"; then
        echo "$binary still contains platform graphics references." >&2
        failure=1
    fi
done
# Drawing allows Quartz, but even the system and SVG paths must decode independently.
for binary in "$bin/SVGCGRenderer.o" "$bin/EBookSystemRenderer.o" "$bin/libEBookRendering.dylib" "$bin/HBRenderProbe"; do
    links=$(otool -L "$binary")
    symbols=$(nm -u "$binary")
    if [[ $binary != *.o ]]; then
        symbols=$(withoutFontBridge <<< "$symbols")
        links=$(awk '!/\/CoreText.framework\//' <<< "$links")
    fi
    if grep -E 'lib(jpeg|tiff|lcms|webp)|ImageIO|ColorSync|_k?CGImageSource|CoreText|GraphicsCoreCT|_k?CT[A-Z]' <<< "$links$symbols"; then
        echo "$binary still references a platform decoder, color manager or Core Text." >&2
        failure=1
    fi
done
exit "$failure"
