#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# A separate build tree prevents the test suite from supplying modules.
scratch=.build/hb-only
configuration=${1:-debug}
swift build -c "$configuration" --scratch-path "$scratch" --product EBookLayoutDynamic
swift build -c "$configuration" --scratch-path "$scratch" --product HBLayoutProbe
bin=$(swift build -c "$configuration" --scratch-path "$scratch" --show-bin-path)
for binary in "$bin/libEBookLayoutDynamic.dylib" "$bin/HBLayoutProbe"; do
    dependencies=$(otool -L "$binary")
    symbols=$(nm -u "$binary")
    if grep -E 'CoreGraphics|CoreText|GraphicsCore(CG|HBCG|CT)|So[0-9]+CG[A-Z]|_k?C[GT][A-Z]' <<< "$dependencies$symbols"; then
        echo "Unexpected Core Graphics or Core Text dependency in $binary" >&2
        exit 1
    fi
    echo "No Core Graphics or Core Text linkage or undefined symbols in $binary"
done
"$bin/HBLayoutProbe"
