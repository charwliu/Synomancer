#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
swiftc -swift-version 6 -module-cache-path .build/KSModules -I Libraries/ResearchHTTP \
    Applications/Synomancer/Reader/ReaderKnowledge.swift \
    Applications/Synomancer/Services/{AgentReceiptRecovery,ResearchRun,ResearchArchive,ResearchRemote,ResearchWeb,OpenAIChatService,OpenAIServices,OpenAIConfiguration,RemoteAPIHTTPError,KernStride,LocalChatModelCache,SpeechCacheAccess,LocalChatService,AssistantMessageContent}.swift \
    Tests/ResearchNetworkTests.swift -o .build/ResearchNetworkTests
.build/ResearchNetworkTests "$@"
dir=$(mktemp -d "$PWD/.build/dispatch.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
.build/ResearchNetworkTests dispatch-prepare "$dir/state.sqlite"
.build/ResearchNetworkTests dispatch-recover "$dir/state.sqlite"
