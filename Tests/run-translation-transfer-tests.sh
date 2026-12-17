#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/translation-transfer.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
compiler=(swiftc -swift-version 6 -module-cache-path .build/KSModules)
runner=()
if [[ $# == 2 && "$1" == --simulator ]]; then
    SDKROOT=$(xcrun --sdk iphonesimulator --show-sdk-path)
    export SDKROOT
    compiler+=(-target arm64-apple-ios27.0-simulator -sdk "$SDKROOT")
    runner=(xcrun simctl spawn "$2")
elif [[ $# != 0 ]]; then
    echo "Usage: $0 [--simulator BOOTED_UDID]" >&2
    exit 2
fi
"${compiler[@]}" Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookPublication,BookTranslationExport}.swift \
    Tests/TranslationTransferTests.swift -o "$dir/test"
for phase in prepare recover; do
    if [[ ${#runner[@]} == 0 ]]; then
        "$dir/test" "$dir" "$phase"
    else
        "${runner[@]}" "$dir/test" "$dir" "$phase"
    fi
done
