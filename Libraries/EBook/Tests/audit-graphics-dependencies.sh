#!/bin/bash
# Inspect a Release build produced by swift test --scratch-path .build/unified -c release.
# Fail on every direct or transitive Core Graphics or Core Text reference.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=${EBOOK_BIN_DIR:-.build/unified/release}
pattern='CoreGraphics|GraphicsCore(CG|HBCG)|So[0-9]+CG[A-Z]|_k?CG[A-Z]'
failure=0
for module in BookCompression PublicationCore EPUBCore KindleCore KindleMOBI KindleKF8 EBookStyles \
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
binary="$bin/libEBookLayoutDynamic.dylib"
links=$(otool -L "$binary")
if grep -E 'CoreGraphics' <<< "$links"; then
    echo 'Layout still links Core Graphics.' >&2
    failure=1
fi
if grep -E 'CoreText' <<< "$links"; then failure=1; fi
exit "$failure"
