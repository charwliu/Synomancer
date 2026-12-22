#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/book-cloud.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
platform=()
compiler=(swiftc -swift-version 6 -module-cache-path .build/KSModules)
if [[ $# == 2 && "$1" == --simulator ]]; then
    SDKROOT=$(xcrun --sdk iphonesimulator --show-sdk-path)
    export SDKROOT
    platform=(-target arm64-apple-ios27.0-simulator -sdk "$SDKROOT")
    compiler+=("${platform[@]}")
elif [[ $# != 0 ]]; then
    echo "Usage: $0 [--simulator BOOTED_UDID]" >&2
    exit 2
fi
source Tests/build-swiftebook-modules.sh
build_swiftebook_modules "$dir/SwiftEBook" -module-cache-path .build/KSModules ${platform[@]+"${platform[@]}"}
"${compiler[@]}" "${swiftebook_flags[@]}" Applications/Synomancer/Services/{BookPublication,BookCloudArchive,BookICloud}.swift \
    Applications/Synomancer/Reader/EPUBArchive.swift Tests/BookVersionFixture.swift Tests/BookCloudTests.swift -o "$dir/test"
if [[ $# == 0 ]]; then
    "$dir/test"
else
    xcrun simctl spawn "$2" "$dir/test"
fi
