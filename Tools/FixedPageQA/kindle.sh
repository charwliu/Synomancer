#!/bin/bash
# Local macOS Release reader with a separate library. Run from the repository root.
set -euo pipefail
: "${KINDLE_FILE:?Set KINDLE_FILE to an EPUB, AZW3 or MOBI original}"
test -f "$KINDLE_FILE"
mkdir -p .build
if [[ -z ${SYNOMANCER_QA_DIR:-} ]]; then
    exec python3 Scripts/build.py kindle "$@"
fi
base="$SYNOMANCER_QA_DIR"
echo "QA workspace: $base"
work="$base/App"
mkdir "$work"
git archive HEAD | tar -x -C "$work"
ln -s "$PWD/../kernstride" "$base/kernstride"
target="$work/Applications/Synomancer"
cp Tools/FixedPageQA/KindleReader.swift "$target/SynomancerApp.swift"
cat Tools/FixedPageQA/KindleProbe.swift >> "$target/Reader/EBookSession.swift"
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.kindle.qa/' "$work/Configurations/App.xcconfig"
derived="$SYNOMANCER_QA_DD"
xcodebuild -project "$work/Synomancer.xcodeproj" -scheme Synomancer-Release \
    -configuration Release -destination platform=macOS -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$PWD/.build/SourcePackages/Mac" -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGNING_ALLOWED=NO \
    SWIFT_COMPILATION_MODE=incremental build > "$base/build.log" 2>&1
app="$derived/Build/Products/Release/Synomancer.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.synomancer.ebook.kindle.qa
export KINDLE_OUTPUT="$base/results"
mkdir "$KINDLE_OUTPUT"
NSUnbufferedIO=YES "$app/Contents/MacOS/Synomancer" | tee "$KINDLE_OUTPUT/reader.log"
grep -q '^FINISHED$' "$KINDLE_OUTPUT/reader.log"
awk '$1 == "PAGE" && $2 == 1 && $7 > 0 { found = 1 } END { exit !found }' "$KINDLE_OUTPUT/reader.log"
for i in 0 1 2 3; do test -s "$KINDLE_OUTPUT/page-$i.png"; done
grep -q '^NO_METAL rejected$' "$KINDLE_OUTPUT/reader.log"
grep -q '^METAL true$' "$KINDLE_OUTPUT/reader.log"
if [[ -n "${TURN_HZ:-}" ]]; then
    python3 Tools/FixedPageQA/turn_metrics.py "$KINDLE_OUTPUT"
else
    for name in drag clear green removed; do test -s "$KINDLE_OUTPUT/$name.png"; done
fi
