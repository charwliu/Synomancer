#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
products=.build/DerivedData/Build/Products/Release
dir=$(mktemp -d "$PWD/.build/translation-conversation.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
app=Applications/Synomancer
swiftc -swift-version 6 -module-name TranslationConversationRegression -I "$products" \
    "$app"/Services/{DataService/*.swift,AgentReceiptRecovery.swift,BookTranslation.swift,TranslationWorkspace.swift} \
    "$app"/SwiftData/Models/*.swift "$app"/Stores/{ConversationStore,LanguageModelStore,AppStore}.swift "$app"/Models/NotificationMessage.swift \
    "$app"/{Extensions/ModelContext+Extension,Utilities/Logging,Models/LanguageModel,Models/ConversationState}.swift \
    "$app"/Services/{ChatGenerationService,OpenAIChatService,OpenAIServices,OpenAIConfiguration,RemoteAPIHTTPError,KernStride,LocalChatModelCache,SpeechCacheAccess,LocalChatService,AssistantMessageContent}.swift \
    Tests/TranslationConversationTests.swift "$products"/{Synogging,Logging}.o -o "$dir/test"
"$dir/test" "$dir" start
"$dir/test" "$dir" recover
