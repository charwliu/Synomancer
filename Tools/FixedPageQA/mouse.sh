#!/bin/bash
# Run from the repository root. Never replace the installed reader with this QA bundle.
set -euo pipefail
fixture=${EBOOK_PBRT4_FIXTURE:?Specify a local copy of the fourth edition EPUB}
if [[ -z ${SYNOMANCER_QA_DIR:-} ]]; then
    exec python3 Scripts/build.py mouse "$@"
fi
base="$SYNOMANCER_QA_DIR"
work="$base/App"
mkdir -p "$work"
git archive HEAD | tar -x -C "$work"
ln -s "$PWD/../kernstride" "$base/kernstride"
target="$work/Applications/Synomancer"
cp "$fixture" "$target/PBRT4.epub"
cp "$work/Tools/FixedPageQA/MouseReader.swift" "$target/SynomancerApp.swift"
if [[ ${EBOOK_MARK_LATENCY:-0} == 1 && -n ${EBOOK_MARK_BASE:-} ]]; then
    revision=$(git rev-parse --verify --end-of-options "$EBOOK_MARK_BASE^{commit}")
    for source in EBookSession EBookReadingSurface; do
        git show "${revision}:Applications/Synomancer/Reader/$source.swift" > "$target/Reader/$source.swift"
    done
fi
cat "$work/Tools/FixedPageQA/PBRTNavigation.swift" >> "$target/Reader/EBookSession.swift"
if [[ ${EBOOK_MARK_LATENCY:-0} == 1 ]]; then
    cat "$PWD/Tools/FixedPageQA/MarkLatency.swift" >> "$target/Reader/EBookSession.swift"
    sed -i '' '/NSApp.activate/a\
        Task { await MarkLatency.run(reader) }
' "$target/SynomancerApp.swift"
    sed -i '' '/^ *published = output$/a\
            MarkLatency.publish(request.sheets.map { $0.highlights }, patch: output.edits.last)
' "$target/Reader/EBookReadingSurface.swift"
    if [[ -n ${EBOOK_MARK_BASE:-} ]]; then
        sed -i '' 's/patch: output.edits.last/patch: nil/' "$target/Reader/EBookReadingSurface.swift"
    fi
fi
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.mouse.qa/' "$work/Configurations/App.xcconfig"
derived="$SYNOMANCER_QA_DD"
xcodebuild -project "$work/Synomancer.xcodeproj" -scheme Synomancer-Release \
    -configuration Release -destination platform=macOS -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$PWD/.build/SourcePackages/Mac" -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGNING_ALLOWED=NO \
    SWIFT_COMPILATION_MODE=incremental build
app="$derived/Build/Products/Release/Synomancer.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.synomancer.ebook.mouse.qa
test -s "$app/Contents/Resources/PBRT4.epub"
if [[ ${EBOOK_MARK_LATENCY:-0} == 1 ]]; then
    # AppKit exits cleanly even for an invalid sample. Only a complete run passes.
    NSUnbufferedIO=YES "$app/Contents/MacOS/Synomancer" | awk '
        { print; fflush() }
        /^FINISHED$/ { done = 1 }
        END { if (!done) exit 1 }'
else
    NSUnbufferedIO=YES "$app/Contents/MacOS/Synomancer"
fi
