#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
services="$PWD/Applications/Synomancer/Services"
../kernstride/packaging/ios/probe.sh "$PWD/Tests/OnDeviceSpeechTests.swift" \
    "$services"/{KernStride,LocalChatService,LocalChatModelCache,SpeechCacheAccess,LocalTTSService,OnDeviceQwenSpeechSession}.swift
