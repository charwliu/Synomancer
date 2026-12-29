#!/bin/bash
# Run from repository root on macOS with screen capture access.
set -euo pipefail
fixture=${EBOOK_PBRT4_FIXTURE:?Specify a local copy of the fourth edition EPUB}
mkdir -p .build
if [[ -z ${SYNOMANCER_QA_DIR:-} ]]; then
    exec python3 Scripts/build.py screen-marks "$@"
fi
base="$SYNOMANCER_QA_DIR"
echo "Recording timings in $base"
work="$base/App"
mkdir "$work"
git archive HEAD | tar -x -C "$work"
ln -s "$PWD/../kernstride" "$base/kernstride"
qa="$work/Tools/FixedPageQA"
target="$work/Applications/Synomancer"
cp "$fixture" "$target/PBRT4.epub"
cp "$qa/MouseReader.swift" "$target/SynomancerApp.swift"
cat "$qa/PBRTNavigation.swift" "$PWD/Tools/FixedPageQA/ScreenProbe.swift" >> "$target/Reader/EBookSession.swift"
sed -i '' '/NSApp.activate/a\
        Task { await ScreenProbe.prepare(reader) }
' "$target/SynomancerApp.swift"
# These timestamps are injected only into the isolated macOS test bundle.
sed -i '' '1i\
import Dispatch
/return try await frame.draw(renderer, update: update)/i\
            print("PHASE job", Double(DispatchTime.now().uptimeNanoseconds) / 1e9)\
            defer { print("PHASE resume", Double(DispatchTime.now().uptimeNanoseconds) / 1e9) }
/let width = viewport.pixelWidth, height = viewport.pixelHeight/i\
            print("PHASE worker", Double(DispatchTime.now().uptimeNanoseconds) / 1e9)\
            defer { print("PHASE done", Double(DispatchTime.now().uptimeNanoseconds) / 1e9) }
' "$work/Libraries/EBook/Sources/EBookMVGRenderer/FixedPageMetalRenderer.swift"
sed -i '' '/func updateTextMark(.*style: ReaderTextMark.Style?) {/a\
        print("PHASE action", CACurrentMediaTime())\
        defer { print("PHASE model", CACurrentMediaTime()) }
' "$target/Reader/EBookSession.swift"
sed -i '' '/private func renderVisiblePages(.*async {/a\
        print("PHASE render", CACurrentMediaTime())
/let frame = try player.capture { try request.capture(region: region) }/i\
        print("PHASE capture", CACurrentMediaTime())
/let patch = try await metalWindow.displayFrame(frame)/i\
        print("PHASE submit", CACurrentMediaTime())
/let patch = try await metalWindow.displayFrame(frame)/a\
        print("PHASE raster", CACurrentMediaTime())
/private func hideSelectionActions() {/a\
        defer { print("PHASE dismiss", CACurrentMediaTime()) }
' "$target/Reader/EBookReadingSurface.swift"
sed -i '' '/^ *published = output$/a\
            ScreenProbe.published(request.sheets.flatMap { $0.highlights })
' "$target/Reader/EBookReadingSurface.swift"
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.latency.qa/' "$work/Configurations/App.xcconfig"
derived="$SYNOMANCER_QA_DD"
swiftc -O -parse-as-library "$PWD/Tools/FixedPageQA/ScreenFrames.swift" -o "$base/frames"
xcodebuild -project "$work/Synomancer.xcodeproj" -scheme Synomancer-Release \
    -configuration Release -destination platform=macOS -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$PWD/.build/SourcePackages/Mac" -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGNING_ALLOWED=NO \
    SWIFT_COMPILATION_MODE=incremental build > "$base/build.log" 2>&1
app="$derived/Build/Products/Release/Synomancer.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.synomancer.ebook.latency.qa
test -s "$app/Contents/Resources/PBRT4.epub"
NSUnbufferedIO=YES "$app/Contents/MacOS/Synomancer" > "$base/events.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
for ((i=0;i<300;i++)); do
    grep -q '^SEED ' "$base/events.log" && break
    kill -0 "$pid" || exit 1
    sleep 0.1
done
grep '^SEED ' "$base/events.log"
NSUnbufferedIO=YES "$base/frames" "$pid" | tee "$base/frames.log"
wait "$pid"
trap - EXIT
python3 "$PWD/Tools/FixedPageQA/screen-marks.py" "$base"
