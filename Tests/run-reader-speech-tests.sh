#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
products="${1:-.build/DerivedData/Build/Products/Release/Synomancer.app}/Contents"
mkdir -p .build
work=$(mktemp -d "$PWD/.build/reader-speech-tests.XXXXXX")
app="$work/ReaderSpeechTests.app"
mkdir -p "$app/Contents"/{MacOS,Helpers,Frameworks}
cp "$products"/Helpers/{kernstride,ks_speech_worker} "$app/Contents/Helpers/"
cp "$products"/Frameworks/lib{c++.1,c++abi.1,unwind.1}.dylib "$app/Contents/Frameworks/"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.synomancer.reader-speech-tests</string>
  <key>CFBundleExecutable</key><string>ReaderSpeechTests</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
cat > "$work/Sandbox.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
</dict></plist>
PLIST

xcrun swiftc -swift-version 6 -module-cache-path "$work/ModuleCache" -emit-library -static -emit-module -module-name KernStrideSpeechText \
    "../kernstride/swift/speech/Sources/KernStrideSpeechText/QwenSpeechText.swift" -o "$work/libKernStrideSpeechText.a"
xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path .build/KSModules -I "$work" "$work/libKernStrideSpeechText.a" \
    Applications/Synomancer/Services/{KernStride,LocalChatService,LocalChatModelCache}.swift \
    Applications/Synomancer/Services/{SpeechCacheAccess,LocalTTSService,SpeechService,SpeechReadingStream,SpeechReadingVoice,SpeechTextChunks,SpeechPlaybackTail,AutomaticResponseSpeech,AssistantMessageContent}.swift \
    Tests/SpeechPlaybackTests.swift -o "$app/Contents/MacOS/ReaderSpeechTests"
identity=${READER_SPEECH_TEST_SIGN_IDENTITY:-$(security find-identity -v -p codesigning |
    awk '/^[[:space:]]*[0-9]+\)/ {print $2; exit}')}
if [[ -z "$identity" ]]; then
    printf 'A local codesigning identity is required for the App Sandbox test.\n' >&2
    exit 1
fi
codesign --force --sign "$identity" \
    --entitlements "$work/Sandbox.entitlements" "$app"
codesign --verify --deep --strict "$app"

"$app/Contents/MacOS/ReaderSpeechTests" --reader-engines
