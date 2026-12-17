#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
dir=$(mktemp -d "$PWD/.build/structure.XXXXXXXX")
if [[ $# == 0 ]]; then
    TRANSLATION_FIXTURE_OUT="$dir/blocks.json" Tests/run-reader-library-tests.sh --translation-source
    fixture="$dir/blocks.json"
else
    fixture=$1
fi
swiftc -swift-version 6 Applications/Synomancer/Services/{AgentReceiptRecovery,BookTranslation,TranslationWorkspace,BookTranslationCoverage,BookPublication,BookTranslationExport,BookTeX,BookTeXClient}.swift \
    Tools/BookTeXService/TeXRunner.swift Tests/TranslationStructureTests.swift -o "$dir/test"
"$dir/test" "$fixture" "$dir"
