#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/book-proof.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -module-cache-path .build/KSModules -I Libraries/ResearchHTTP \
    Applications/Synomancer/Reader/ReaderKnowledge.swift \
    Applications/Synomancer/Services/{AgentReceiptRecovery,ResearchRun,ResearchArchive,ResearchRemote,ResearchWeb,OpenAIChatService,OpenAIServices,OpenAIConfiguration,RemoteAPIHTTPError,KernStride,LocalChatModelCache,SpeechCacheAccess,LocalChatService,AssistantMessageContent,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookPublication,BookTranslationExport,BookProof,BookProofRemote}.swift \
    Tests/BookProofTests.swift -o "$dir/test"
"$dir/test" "$dir/db" prepare
"$dir/test" "$dir/db" recover
