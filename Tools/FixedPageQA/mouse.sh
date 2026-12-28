#!/bin/bash
# Run from the repository root. Never replace the installed reader with this QA bundle.
set -euo pipefail
fixture=${EBOOK_PBRT4_FIXTURE:?Specify a local copy of the fourth edition EPUB}
base=$(mktemp -d "$PWD/.build/MouseQA.XXXXXXXX")
work="$base/App"
mkdir -p "$work"
git archive HEAD | tar -x -C "$work"
ln -s "$PWD/../kernstride" "$base/kernstride"
target="$work/Applications/Synomancer"
cp "$fixture" "$target/PBRT4.epub"
cp "$work/Tools/FixedPageQA/MouseReader.swift" "$target/SynomancerApp.swift"
cat "$work/Tools/FixedPageQA/PBRTNavigation.swift" >> "$target/Reader/EBookSession.swift"
sed -i '' 's/com.synomancer.notebook$/com.synomancer.ebook.mouse.qa/' "$work/Configurations/App.xcconfig"
derived="$PWD/.build/DerivedData/${base##*/}"
xcodebuild -project "$work/Synomancer.xcodeproj" -scheme Synomancer-Release \
    -configuration Release -destination platform=macOS -derivedDataPath "$derived" \
    -clonedSourcePackagesDirPath "$PWD/.build/SourcePackages/Mac" -disableAutomaticPackageResolution \
    -xcconfig "$PWD/Configurations/Signing.local.xcconfig" CODE_SIGNING_ALLOWED=NO \
    SWIFT_COMPILATION_MODE=incremental build
app="$derived/Build/Products/Release/Synomancer.app"
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.synomancer.ebook.mouse.qa
test -s "$app/Contents/Resources/PBRT4.epub"
NSUnbufferedIO=YES "$app/Contents/MacOS/Synomancer"
