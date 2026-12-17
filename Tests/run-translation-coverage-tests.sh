#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
dir=$(mktemp -d "$PWD/.build/translation-coverage.XXXXXXXX")
trap 'rm -rf "$dir"' EXIT
swiftc -swift-version 6 -module-cache-path .build/KSModules \
    Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookPublication,BookTranslationExport}.swift \
    Tests/BookVersionFixture.swift Tests/TranslationCoverageTests.swift -o "$dir/test"
"$dir/test"
