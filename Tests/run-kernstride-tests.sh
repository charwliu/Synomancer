#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
services=Applications/Synomancer/Services
compile=(swiftc -module-cache-path .build/KSModules -swift-version 6)
chat=("$services"/{KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess}.swift)
"${compile[@]}" "$services/LocalChatModelCache.swift" Tests/LocalChatCacheTests.swift -o .build/KSCache
.build/KSCache
"${compile[@]}" "${chat[@]}" Applications/Synomancer/Models/LanguageModel.swift \
    "$services"/{AssistantMessageContent,OpenAIConfiguration,OpenAIServices,OpenAIChatService,RemoteAPIHTTPError,ChatGenerationService,LocalChatAPIServer,LocalAPIAccessToken}.swift \
    Tests/{ChatAPITests,OpenAIEndpointTests,OpenAIServiceTests,LocalAPIAccessTokenTests,RemoteAPIHTTPErrorTests}.swift -o .build/KSRouting
if [[ $# -lt 2 ]]; then
    .build/KSRouting --remote-only
else
    bundle=.build/KSTest.app/Contents
    mkdir -p "$bundle"/{MacOS,Frameworks}
    cp .build/KSRouting "$bundle/MacOS/KSRouting"
    cp "${KS_BUILD:-../kernstride/cmake-build-release}/libks_chat.dylib" "$bundle/Frameworks/"
    "$bundle/MacOS/KSRouting" "$1" "$2"
    "${compile[@]}" -O "${chat[@]}" "$services/AssistantMessageContent.swift" "$services"/ImageGeneration/{LocalImageModelCache,LocalImageService}.swift \
        Tests/KernStrideSmoke.swift -o "$bundle/MacOS/KSTest"
    "$bundle/MacOS/KSTest" "$@"
fi
