#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
bundle=.build/KSMedia.app/Contents
products=.build/DerivedData/Build/Products/Release/Synomancer.app/Contents
mkdir -p "$bundle"/{MacOS,Frameworks,Helpers}
cp "$products"/Helpers/{kernstride,ks_speech_worker} "$bundle/Helpers/"
cp "$products"/Frameworks/lib{ks_chat,c++.1,c++abi.1,unwind.1}.dylib "$bundle/Frameworks/"
swiftc -module-cache-path .build/KSModules -swift-version 6 \
    Applications/Synomancer/Services/{KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess,LocalTTSService}.swift \
    Applications/Synomancer/Services/ImageGeneration/{LocalImageModelCache,LocalImageService}.swift \
    Tests/KernStrideMediaSmoke.swift -o "$bundle/MacOS/KSMedia"
"$bundle/MacOS/KSMedia" "$@"
