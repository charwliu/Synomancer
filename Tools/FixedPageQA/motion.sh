#!/bin/bash
# Run from the repository root with local signing and the iPad package cache.
set -euo pipefail
device=${1:?Specify the iPad UDID}
base=$(mktemp -d "$PWD/.build/motion.XXXXXXXX")
work="$base/Synomancer"
mkdir -p "$work/.build/SourcePackages"
git archive HEAD | tar -x -C "$work"
ln -s "$PWD/../kernstride" "$base/kernstride"
ln -s "$PWD/Configurations/Signing.local.xcconfig" "$work/Configurations/Signing.local.xcconfig"
cp -cR .build/SourcePackages/iPad "$work/.build/SourcePackages/"
KS_IOS_BUILD="$work/.build/speech" bash ../kernstride/packaging/ios/build.sh
cd "$work"
# Keep the real reader and its dependencies, with a QA-only entry point,
# library, bundle identifier and no cloud or File Provider capabilities.
cp Tools/FixedPageQA/MotionReader.swift Applications/Synomancer/
python3 Tools/FixedPageQA/motion_book.py Applications/Synomancer/signals.epub
sed -i '' 's/        SynomancerApp.main()/        MotionReader.main()/' Applications/Synomancer/SynomancerApp.swift
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.motion.qa/' Configurations/App.xcconfig
sed -i '' '/A70000000000000000000007 .*,$/d; /A7000000000000000000000A .*,$/d' Synomancer.xcodeproj/project.pbxproj
# The unrelated PDF replay code sets a macOS-only MTKView property.
sed -i '' '/view.colorspace = CGColorSpace/d' Applications/Synomancer/Reader/ReaderPDFReplay.swift
python3 - <<'PY'
from pathlib import Path
import re
p=Path("Synomancer.xcodeproj/project.pbxproj")
s=re.sub(r'(?ms)^\t{6}SystemCapabilities = .*?^\t{6}\};\n','',p.read_text())
s=re.sub(r'(?m)^.*CODE_SIGN_ENTITLEMENTS = .*;\n','',s)
p.write_text(s)
Path("Applications/Synomancer/Synomancer-iOS.entitlements").write_text('<plist version="1.0"><dict/></plist>')
PY
# Inspect the six cursors in the isolated build only. Colors repeat every
# two frames, so sampling the screen alone cannot detect a rewind by two.
cat >> Libraries/EBook/Sources/EBookLayout/ImagePlayback.swift <<'SWIFT'

extension EBookImagePlayback {
    @_spi(Reader) public var motionFrames: [Int] {
        state.withLock { state in
            state.tracks.values.map { track in
                let red = track.index.isMultiple(of: 2)
                guard track.pixels.bytes.first == (red ? 255 : 0),
                      track.pixels.bytes[2] == (red ? 0 : 255) else { return -1 }
                return track.completed * track.asset.count + track.index
            }
        }
    }
}
SWIFT
# Only the QA app samples the drawable. Read one column after all blits.
sed -i '' '/^        blit.endEncoding()/i\
        MotionColumn.record(view.rect.isNull, view.base, frame, visible, leaf, changes, scale)\
        MotionColumn.capture(changes.isEmpty ? nil : MotionCounters.publication, layer, drawable, blit)
/^        let deadline: ContinuousClock.Instant$/a\
        let decodeMS: Double\
        let drawMS: Double
/guard let deadline = try await player.prepareNext()/i\
            let beforeDecode = CACurrentMediaTime()
/let updates = try await animation.draw()/i\
            let beforeDraw = CACurrentMediaTime()
s/deadline: deadline, player: player/deadline: deadline, decodeMS: (beforeDraw - beforeDecode) * 1000, drawMS: (CACurrentMediaTime() - beforeDraw) * 1000, player: player/
' Applications/Synomancer/Reader/EBookAnimationSurface.swift
# Count actual publications and viewport restarts, including native fallback.
sed -i '' '/private func renderVisiblePages(_ request: DisplayRequest?) async {/a\
        MotionCounters.starts += 1\
        MotionCounters.started = CACurrentMediaTime()\
        MotionCounters.taskStart = MotionCounters.started
/animationRevision &+= 1/a\
                MotionCounters.native += 1\
                MotionCounters.published(player.motionFrames)
/if raster.texture == nil/a\
            MotionCounters.poster()\
            MotionCounters.pages += 1\
            if raster.isShared { MotionCounters.sharedPages += 1 }
/updates.patches = patches/a\
                    MotionCounters.patch(prepared, bridge: bridging)\
                    MotionCounters.patches += patches.count\
                    MotionCounters.sharedPatches += patches.filter { $0.shared }.count\
                    MotionCounters.metal += 1\
                    MotionCounters.published(player.motionFrames)
' Applications/Synomancer/Reader/EBookReadingSurface.swift
sed -i '' '/private func revealLivePage(right: Bool) {/a\
            MotionCounters.liveTurns += 1
' Applications/Synomancer/Reader/EBookPageView.swift
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-iPad-Release \
    -configuration Release -destination generic/platform=iOS -derivedDataPath .build/DerivedData/iPad \
    -clonedSourcePackagesDirPath .build/SourcePackages/iPad -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGN_ENTITLEMENTS= \
    CODE_SIGN_IDENTITY="Apple Development" SWIFT_COMPILATION_MODE=incremental \
    SWIFT_OPTIMIZATION_LEVEL=-O KS_IOS_BUILD="$PWD/.build/speech" build
app=.build/DerivedData/iPad/Build/Products/Release-iphoneos/Synomancer.app
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = com.synomancer.ebook.motion.qa
test -f "$app/signals.epub"
xcrun devicectl device install app --device "$device" "$app"
for mode in scroll page; do
    for backend in metal system; do
        log="$base/$mode-$backend.log"
        xcrun devicectl device process launch --device "$device" --console \
            com.synomancer.ebook.motion.qa "$mode" "$backend" 2>&1 | tee "$log"
        python3 Tools/FixedPageQA/check_motion.py "$log" "$mode" "$backend"
    done
done
