#!/bin/bash
# Usage: EBOOK_REAL_PROFILE_DIR=... bash Tools/FixedPageQA/review.sh <iPad UDID> [--matched|--profile|--prose]
# Usage: EBOOK_PBRT4_FIXTURE=... bash Tools/FixedPageQA/review.sh <iPad UDID> --pbrt4
set -euo pipefail
device=${1:?Specify the iPad UDID}
mode=${2:-}
qa=.build/FixedPageQA
if [[ "$mode" == --pbrt4 ]]; then
    qa=.build/PBRTDeviceQA
    fixture=${EBOOK_PBRT4_FIXTURE:?Supply the fourth edition EPUB}
    [[ "$fixture" = /* ]] || fixture="$PWD/$fixture"
else
    books=$(cd "${EBOOK_REAL_PROFILE_DIR:?Supply the directory containing English.epub and Chinese.epub}" && pwd)
fi
cd "$(dirname "$0")/../.."
src=Tools/FixedPageQA
project="$qa/FixedPageQA.xcodeproj"
tests=Libraries/EBook/Tests/EBookTests
mkdir -p "$project/xcshareddata/xcschemes" "$qa/Fixtures"
cp "$src/project.pbxproj.in" "$project/project.pbxproj"
cp "$src/FixedPageQA.xcscheme" "$project/xcshareddata/xcschemes/"
cp "$tests"/Fixtures/*.epub "$qa/Fixtures/"
copy_fixture() {
    if [[ ! "$books/$1" -ef "$qa/Fixtures/$1" ]]; then
        cp "$books/$1" "$qa/Fixtures/"
    fi
}
if [[ "$mode" != --pbrt4 ]]; then
    copy_fixture English.epub
    copy_fixture Chinese.epub
fi
cat "$tests/ProseFixture.swift" "$tests/LayoutTests.swift" Libraries/GraphicsCore/Tests/GraphicsCoreTests/RasterDecoderTests.swift "$src/Review.swift" "$src/Capture.swift" \
    Applications/Synomancer/Reader/EBookAnimationSurface.swift "$src/AnimationScreen.swift" > "$qa/LayoutTests.swift"
case "$mode" in
    --pbrt4)
        cp "$fixture" "$qa/Fixtures/PBRT4.epub"
        cat "$tests/ProseFixture.swift" "$src/PBRTReview.swift" > "$qa/Host.swift"
        xcodebuild -project "$project" -scheme FixedPageQA -configuration Release \
            -destination generic/platform=iOS -xcconfig "$PWD/Configurations/Signing.local.xcconfig" \
            ENABLE_TESTABILITY=YES -derivedDataPath "$qa/device-hb-bridge" build
        xcrun devicectl device install app --device "$device" "$qa/device-hb-bridge/Build/Products/Release-iphoneos/FixedPageQA.app"
        xcrun devicectl device process launch --terminate-existing --device "$device" com.synomancer.ebook.fixedpage.qa
        exit 0
        ;;
    "") testsToRun=(testCaptureBookReview) ;;
    --matched) copy_fixture Bench.otf; testsToRun=(testCaptureMatchedProse) ;;
    --prose) copy_fixture Bench.otf; testsToRun=(testMatchedProseProfile testQuartzPositionedGlyphsWithTransparentCrop) ;;
    --profile)
        copy_fixture Bench.otf
        testsToRun=(testRealBookSinglePageProfile testRealBookWindowProfile testMatchedProseProfile
                    testAnimatedInlinePlayback testAnimatedFinitePlaybackAndCancellation testAnimationDecodeProfile testAnimatedLargeSequence
                    testDrawablePartition testContinuousTextViewportSnapshots testAnimatedLargePlayback testFreshAnimationTiles testAnimatedSimultaneousPlayback testAnimatedPageHandoff)
        ;;
    *) echo "Unknown mode: $mode" >&2; exit 2 ;;
esac
cat "$tests/ProseFixture.swift" "$src/Review.swift" "$src/Live.swift" "$src/Host.swift" > "$qa/Host.swift"
xcodebuild -project "$project" -scheme FixedPageQA -configuration Release \
    -destination generic/platform=iOS -xcconfig "$PWD/Configurations/Signing.local.xcconfig" \
    ENABLE_TESTABILITY=YES -derivedDataPath "$qa/device-hb-bridge" build-for-testing
run=("$qa"/device-hb-bridge/Build/Products/FixedPageQA_*.xctestrun)
[[ ${#run[@]} == 1 && -f "${run[0]}" ]] || { echo 'Expected one FixedPageQA test plan' >&2; exit 1; }
filters=()
if [[ "$mode" == --profile ]]; then filters+=("-only-testing:FixedPageQATests/RasterDecoderTests"); fi
for testName in "${testsToRun[@]}"; do
    filters+=("-only-testing:FixedPageQATests/LayoutTests/$testName")
done
xcodebuild test-without-building -xctestrun "${run[0]}" -destination "platform=iOS,id=$device" \
    -parallel-testing-enabled NO "${filters[@]}"
# Start each display probe in a fresh foreground host. A long combined
# profile can lose its visible window before the final poster is sampled.
if [[ "$mode" == --profile ]]; then
    for format in APNG GIF WebP; do
        xcodebuild test-without-building -xctestrun "${run[0]}" -destination "platform=iOS,id=$device" \
            -parallel-testing-enabled NO "-only-testing:FixedPageQATests/LayoutTests/testAnimatedScreen$format"
    done
fi
if [[ "$mode" != --profile && "$mode" != --prose ]]; then
    xcrun devicectl device process launch --terminate-existing --device "$device" com.synomancer.ebook.fixedpage.qa
fi
