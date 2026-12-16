#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/research.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
bundle="$dir/Research.app/Contents"
mkdir -p "$bundle"/{MacOS,Frameworks}
testbin="$bundle/MacOS/Research"
swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Reader/ReaderKnowledge.swift Applications/Synomancer/Services/{AgentReceiptRecovery,ResearchRun,ResearchArchive,ResearchModel,KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess,AssistantMessageContent}.swift \
    Tests/ResearchTests.swift -o "$testbin"
"$testbin" "$dir/restart.sqlite" prepare
"$testbin" "$dir/restart.sqlite" recover
"$testbin" "$dir/fixtures.sqlite" fixtures
if [[ $# == 2 ]]; then
    cp "${KS_BUILD:-../kernstride/cmake-build-release}/libks_chat.dylib" "$bundle/Frameworks/"
    "$testbin" "$dir/model.sqlite" "$@"
fi
