#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/translation-chat.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace,TranslationIntent}.swift \
    Tests/TranslationChatTests.swift -o "$dir/test"
"$dir/test" "$dir" start
"$dir/test" "$dir" recover
