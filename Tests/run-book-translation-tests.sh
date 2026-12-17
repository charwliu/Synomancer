#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/book-translation.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
bundle="$dir/Translate.app/Contents"
mkdir -p "$bundle"/{MacOS,Frameworks}
bin="$bundle/MacOS/Translate"
swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookPublication,BookTranslationExport,BookTranslationModel,KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess,AssistantMessageContent}.swift \
    Tests/BookTranslationTests.swift -o "$bin"
if [[ $# == 2 ]]; then
    cp "${KS_BUILD:-../kernstride/cmake-build-release}/libks_chat.dylib" "$bundle/Frameworks/"
fi
mkdir -p "$dir/restart"
"$bin" "$dir/restart" --interrupt
"$bin" "$dir/restart" --recover
"$bin" "$dir" "$@"

swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace}.swift \
    Tests/TranslationWorkspaceTests.swift -o "$dir/workspace"
"$dir/workspace"
