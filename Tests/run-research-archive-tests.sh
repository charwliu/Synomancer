#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/archive.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Reader/ReaderKnowledge.swift \
    Applications/Synomancer/Services/{AgentReceiptRecovery,ResearchRun,ResearchArchive}.swift \
    Tests/ResearchArchiveTests.swift -o "$dir/test"
"$dir/test" "$dir" "$@"
