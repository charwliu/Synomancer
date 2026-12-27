#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# A separate build tree prevents the dual-backend test suite from supplying modules.
scratch=.build/hb-only
configuration=${1:-debug}
swift build -c "$configuration" --scratch-path "$scratch" --product EBookLayoutHB
swift build -c "$configuration" --scratch-path "$scratch" --product HBLayoutProbe
bin=$(swift build -c "$configuration" --scratch-path "$scratch" --show-bin-path)
for binary in "$bin/libEBookLayoutHB.dylib" "$bin/HBLayoutProbe"; do
    dependencies=$(otool -L "$binary")
    symbols=$(nm -u "$binary")
    if grep -E 'CoreText|GraphicsCoreCT|_k?CT[A-Z]' <<< "$dependencies$symbols"; then
        echo "Unexpected Core Text dependency in $binary" >&2
        exit 1
    fi
    echo "No Core Text linkage or undefined symbols in $binary"
done
"$bin/HBLayoutProbe"
