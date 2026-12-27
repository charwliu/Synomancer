#!/bin/bash
# Usage: EBOOK_REAL_PROFILE_DIR=... bash Tools/FixedPageQA/review.sh <iPad UDID>
set -euo pipefail
device=${1:?Specify the iPad UDID}
books=$(cd "${EBOOK_REAL_PROFILE_DIR:?Supply the directory containing English.epub and Chinese.epub}" && pwd)
cd "$(dirname "$0")/../.."
src=Tools/FixedPageQA
qa=.build/FixedPageQA
project="$qa/FixedPageQA.xcodeproj"
tests=Libraries/EBook/Tests/EBookTests
mkdir -p "$project/xcshareddata/xcschemes" "$qa/Fixtures"
cp "$src/project.pbxproj.in" "$project/project.pbxproj"
cp "$src/FixedPageQA.xcscheme" "$project/xcshareddata/xcschemes/"
cp "$tests"/Fixtures/*.epub "$books/English.epub" "$books/Chinese.epub" "$qa/Fixtures/"
testName=testCaptureBookReview
if [[ ${2:-} == --matched ]]; then
    cp "$books/Bench.otf" "$qa/Fixtures/"
    testName=testCaptureMatchedProse
fi
cat "$tests/ProseFixture.swift" "$src/Review.swift" "$src/Live.swift" "$src/Host.swift" > "$qa/Host.swift"
cat "$tests/ProseFixture.swift" "$tests/LayoutTests.swift" "$src/Review.swift" "$src/Capture.swift" > "$qa/LayoutTests.swift"
xcodebuild -project "$project" -scheme FixedPageQA -configuration Release \
    -destination generic/platform=iOS -xcconfig "$PWD/Configurations/Signing.local.xcconfig" \
    ENABLE_TESTABILITY=YES -derivedDataPath "$qa/device" build-for-testing
run=("$qa"/device/Build/Products/FixedPageQA_*.xctestrun)
[[ ${#run[@]} == 1 && -f "${run[0]}" ]] || { echo 'Expected one FixedPageQA test plan' >&2; exit 1; }
xcodebuild test-without-building -xctestrun "${run[0]}" -destination "platform=iOS,id=$device" \
    -parallel-testing-enabled NO -only-testing:FixedPageQATests/LayoutTests/"$testName"
xcrun devicectl device process launch --terminate-existing --device "$device" com.synomancer.ebook.fixedpage.qa
