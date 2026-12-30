#!/bin/bash
# Run from the repository root with local signing and the iPad package cache.
set -euo pipefail
device=${1:?Specify the iPad UDID}
if [[ -z ${SYNOMANCER_QA_DIR:-} ]]; then
    exec python3 Scripts/build.py motion "$@"
fi
base="$SYNOMANCER_QA_DIR"
work="$base/Synomancer"
mkdir -p "$work/.build/SourcePackages"
fixtures=""
turns=()
if [[ -n ${EBOOK_TURN_FIXTURES:-} ]]; then
    test -z "${EBOOK_PBRT4_FIXTURE:-}"
    mkdir "$base/TurnBooks"
    for item in 4.mobi:8 3.mobi:8 1.azw3:5 14.mobi:4 5.epub:9 24.mobi:2 12.mobi:7 21.azw3:5 27.mobi:3; do
        cp "$EBOOK_TURN_FIXTURES/${item%:*}" "$base/TurnBooks/"
        turns+=("$item")
    done
fi
if [[ -n ${EBOOK_REAL_PROFILE_DIR:-} ]]; then
    fixtures=$(cd "$EBOOK_REAL_PROFILE_DIR" && pwd)
fi
git archive HEAD | tar -x -C "$work"
for family in Sans Serif Mono; do
    font="$work/Libraries/GraphicsCore/Sources/GraphicsCoreCJK/Fonts/SourceHan$family.ttc"
    if [[ $(head -c 4 "$font") != ttcf ]]; then
        echo "Missing Source Han $family collection. Run git lfs pull before device QA." >&2
        exit 1
    fi
done
ln -s "$PWD/../kernstride" "$base/kernstride"
ln -s "$PWD/Configurations/Signing.local.xcconfig" "$work/Configurations/Signing.local.xcconfig"
cp -cR .build/SourcePackages/iPad "$work/.build/SourcePackages/"
KS_IOS_BUILD="$work/.build/speech" bash ../kernstride/packaging/ios/build.sh
if [[ -n ${EBOOK_PBRT4_FIXTURE:-} ]]; then
    cp "$EBOOK_PBRT4_FIXTURE" "$work/Applications/Synomancer/PBRT4.epub"
fi
cd "$work"
# Keep the real reader and its dependencies, with a QA-only entry point,
# library, bundle identifier and no cloud or File Provider capabilities.
sed -i '' '/A70000000000000000000007 .*,$/d; /A7000000000000000000000A .*,$/d' Synomancer.xcodeproj/project.pbxproj
python3 - <<'PY'
from pathlib import Path
import re
p=Path("Synomancer.xcodeproj/project.pbxproj")
s=re.sub(r'(?ms)^\t{6}SystemCapabilities = .*?^\t{6}\};\n','',p.read_text())
s=re.sub(r'(?m)^.*CODE_SIGN_ENTITLEMENTS = .*;\n','',s)
p.write_text(s)
Path("Applications/Synomancer/Synomancer-iOS.entitlements").write_text('<plist version="1.0"><dict/></plist>')
PY
if [[ -n ${EBOOK_PBRT4_FIXTURE:-} ]]; then
    bash Tools/FixedPageQA/prepare_formula.sh
elif [[ -n ${EBOOK_TURN_FIXTURES:-} ]]; then
    cp Tools/FixedPageQA/PadTurns.swift Applications/Synomancer/
    cat Tools/FixedPageQA/KindleProbe.swift >> Applications/Synomancer/Reader/EBookSession.swift
    sed -i '' 's/        SynomancerApp.main()/        PadTurns.main()/' Applications/Synomancer/SynomancerApp.swift
    sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.motion.qa/' Configurations/App.xcconfig
    sed -i '' '/command.present(drawable)/i\
        drawable.addPresentedHandler { frame in print("PRESENT", frame.presentedTime) }
' Applications/Synomancer/Reader/ReaderWebPageCurl.swift
else
cp Tools/FixedPageQA/MotionReader.swift Applications/Synomancer/
python3 Tools/FixedPageQA/motion_book.py Applications/Synomancer/signals.epub
sed -i '' 's/        SynomancerApp.main()/        MotionReader.main()/' Applications/Synomancer/SynomancerApp.swift
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.motion.qa/' Configurations/App.xcconfig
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
# Inspect shaped glyph IDs in the actual line runs. Equal renderer images
# alone cannot detect a missing glyph shared by both backends.
cat >> Libraries/EBook/Sources/EBookLayout/EBookLayout.swift <<'SWIFT'

extension EBookLayout {
    public func sampleGlyphs(on index: Int) -> (count: Int, missing: Int) {
        var count = 0
        var missing = 0
        for column in pages[index].columns {
            for line in column.lines {
                guard let hb = line.hb else { continue }
                for run in hb.blob.runs {
                    count += run.glyphs.count
                    missing += run.glyphs.filter { $0.id.value == 0 }.count
                }
            }
        }
        return (count, missing)
    }
}
SWIFT
# Start at the same prose chapters as the standalone renderer profiles.
cat >> Applications/Synomancer/Reader/EBookSession.swift <<'SWIFT'

extension EBookSession {
    func startSample(section: Int) async throws {
        _ = try await move(to: Address(section: section, offset: 0), token: navigationID, reading: true)
        guard layout?.chapter.spineIndex == section else { throw CocoaError(.fileReadCorruptFile) }
    }
}
SWIFT
if [[ -n ${fixtures:-} ]]; then
    cp "$fixtures/English.epub" "$fixtures/Chinese.epub" Applications/Synomancer/
fi
sed -i '' '/^ *presentation = UUID()/a\
            Burst.commit(presentation, section: layout.chapter.spineIndex, page: pageIndex)
' Applications/Synomancer/Reader/EBookSession.swift
# Only the QA app samples the drawable. Read one column after all blits.
sed -i '' '/^@MainActor private struct EBookDrawable {/a\
    let leaf: CGRect
s/func drawable(_ band: Band)/func drawable(_ band: Band, leaf: CGRect)/
s/drawable(band)/drawable(band, leaf: visible)/g
s/EBookDrawable(frame: frame,/EBookDrawable(leaf: leaf, frame: frame,/
/^        blit.endEncoding()/i\
        MotionColumn.record(view.scheduler.submitted == 0, view.retryCount > 0, view.base, frame, visible, leaf, changes, scale)\
        MotionColumn.capture(frame, changes.isEmpty ? nil : MotionCounters.publication, drawable.layer, drawable, blit)
/^        let deadline: ContinuousClock.Instant$/a\
        let decodeMS: Double\
        let drawMS: Double
/guard let deadline = try await player.prepareNext()/i\
            let beforeDecode = CACurrentMediaTime()
/let updates = try await animation.draw()/i\
            let beforeDraw = CACurrentMediaTime()
s/deadline: deadline, player: player/deadline: deadline, decodeMS: (beforeDraw - beforeDecode) * 1000, drawMS: (CACurrentMediaTime() - beforeDraw) * 1000, player: player/
' Applications/Synomancer/Reader/EBookAnimationSurface.swift
# Count actual publications and viewport restarts.
sed -i '' '/private func renderVisiblePages(_ request: DisplayRequest?) async {/a\
        MotionCounters.starts += 1\
        MotionCounters.started = CACurrentMediaTime()\
        MotionCounters.taskStart = MotionCounters.started
/if raster.texture == nil/a\
            if request.mode == .paged && !player.hasAnimations { print("BOOK cache hits=\\(metalWindow.pageHits) promoted=\\(metalWindow.promotions) prefetched=\\(metalWindow.prefetches) bytes=\\(metalWindow.cachedBytes)") }\
            if player.hasAnimations { print("MOTION poster width=\\(raster.width) height=\\(raster.height) margin=\\(margin)") }\
            Burst.target = request.presentation\
            MotionCounters.targetFrame = ObjectIdentifier(raster)\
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
fi
xcodebuild -project Synomancer.xcodeproj -scheme Synomancer-iPad-Release \
    -configuration Release -destination generic/platform=iOS -derivedDataPath "$SYNOMANCER_QA_DD" \
    -clonedSourcePackagesDirPath .build/SourcePackages/iPad -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGN_ENTITLEMENTS= \
    CODE_SIGN_IDENTITY="Apple Development" SWIFT_COMPILATION_MODE=incremental \
    SWIFT_OPTIMIZATION_LEVEL=-O KS_IOS_BUILD="$PWD/.build/speech" build
app="$SYNOMANCER_QA_DD/Build/Products/Release-iphoneos/Synomancer.app"
if [[ -n ${EBOOK_PBRT4_FIXTURE:-} ]]; then
    id=com.synomancer.ebook.formula.qa
    test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$id"
    test -s "$app/PBRT4.epub"
    xcrun devicectl device install app --device "$device" "$app"
    xcrun devicectl device process launch --terminate-existing --device "$device" --console "$id" metal | tee "$base/formula.log"
    grep -q 'FORMULA done' "$base/formula.log"
    xcrun devicectl device process launch --terminate-existing --device "$device" --console "$id" highlight | tee "$base/highlight.log"
    grep -q 'FORMULA done' "$base/highlight.log"
    xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
        --domain-identifier "$id" --source Library/Caches/Formula --destination "$base/screens"
    echo "Formula screenshots in $base/screens"
    exit 0
fi
if [[ -n ${EBOOK_TURN_FIXTURES:-} ]]; then
    id=com.synomancer.ebook.motion.qa
    test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = "$id"
    xcrun devicectl device install app --device "$device" "$app"
    xcrun devicectl device copy to --device "$device" --domain-type appDataContainer \
        --domain-identifier "$id" --source "$base/TurnBooks" --destination Library/Caches/TurnBooks
    for item in "${turns[@]}"; do
        out="$base/results/${item%:*}"
        mkdir -p "$out"
        xcrun devicectl device process launch --device "$device" --terminate-existing --console \
            "$id" "$item" | tee "$out/reader.log"
        grep -q '^FINISHED' "$out/reader.log"
    done
    python3 Tools/FixedPageQA/turn_metrics.py "$base"/results/*
    exit 0
fi
backend=metal
test "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")" = com.synomancer.ebook.motion.qa
test -f "$app/signals.epub"
xcrun devicectl device install app --device "$device" "$app"
pace=normal
if [[ ${EBOOK_RAPID:-0} == 1 ]]; then
    pace=rapid
fi
mode=page
log="$base/$mode-$backend.log"
xcrun devicectl device process launch --device "$device" --console \
        com.synomancer.ebook.motion.qa "$mode" "$backend" "$pace" 2>&1 | tee "$log"
python3 Tools/FixedPageQA/check_motion.py "$log" "$mode" "$backend"

if [[ -n ${fixtures:-} ]]; then
    for book in English Chinese; do
        log="$base/$book-$backend.log"
        xcrun devicectl device process launch --device "$device" --console \
            com.synomancer.ebook.motion.qa "$book" "$backend" "$pace" 2>&1 | tee "$log"
        grep -q 'BOOK done' "$log"
        if [[ $pace == rapid && $book == English ]]; then
            python3 Tools/FixedPageQA/check_motion.py "$log" "$book" "$backend"
        fi
    done
fi

# Schedule a separate open-loop run against the individually verified route.
if [[ $pace == rapid ]]; then
    cases=(page)
    if [[ -n ${fixtures:-} ]]; then cases+=(English Chinese); fi
    for mode in "${cases[@]}"; do
        log="$base/burst-$mode-$backend.log"
        xcrun devicectl device process launch --device "$device" --console \
            com.synomancer.ebook.motion.qa "$mode" "$backend" burst 2>&1 | tee "$log"
        grep -q 'BURST inputs=24 commits=24 ' "$log"
        python3 Tools/FixedPageQA/check_motion.py "$log" "$mode" "$backend" "$base/$mode-$backend.log"
    done
fi
