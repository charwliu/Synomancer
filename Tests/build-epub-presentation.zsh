#!/bin/zsh
# Build the standalone probe. Supply local books and sign the iPad host separately.
set -eu
root=${0:A:h:h}
case ${1:-} in
    mac) sdk=macosx; target=arm64-apple-macos14.0; extra=''; destination=platform=macOS,arch=arm64 ;;
    pad) sdk=iphoneos; target=arm64-apple-ios17.0; extra=-iphoneos; destination=generic/platform=iOS ;;
    *) echo "Usage: $0 mac|pad output-directory" >&2; exit 2 ;;
esac
out=${2:A}
derived="$root/.build/DerivedData/PresentationEPUB-$1"
mkdir -p "$out"
python3 "$root/Tests/prepare-epub-presentation.py" "$out/Probe.swift"
(
    cd "$root/Libraries/EBook"
    xcodebuild -scheme EBookMVGRenderer -configuration Release -derivedDataPath "$derived" \
        -destination "$destination" CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES build
)
presentation="$root/.build/DerivedData/PresentationHost-$1"
(
    cd "$root/Libraries/MVG"
    xcodebuild -scheme MVGPresentation -configuration Release -derivedDataPath "$presentation" \
        -destination "$destination" CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES build
)
host="$presentation/Build/Products/Release$extra"
products="$derived/Build/Products/Release$extra"
maps="$derived/Build/Intermediates.noindex/GeneratedModuleMaps$extra"
flags=()
for module in CImageCodec CHarfBuzz CTextBoundary; do
    flags+=(-Xcc "-fmodule-map-file=$maps/$module.modulemap")
done
xcrun --sdk "$sdk" swiftc -swift-version 6 -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
    -O -whole-module-optimization -target "$target" -package-name ebook -parse-as-library \
    -I "$products" -I "$host" -F "$products" "${flags[@]}" "$out/Probe.swift" "$products"/*.o "$host/MVGPresentation.o" \
    -lc++ -licucore -lz -framework CoreText -o "$out/EPUB"
for bundle in "$products"/*.bundle "$host/MVG_MVGPresentation.bundle"; do
    ditto "$bundle" "$out/${bundle:t}"
done
