#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
source Tests/build-swiftebook-modules.sh
build_swiftebook_modules .build/BookTeXModules
swiftc "${swiftebook_flags[@]}" -swift-version 6 Applications/Synomancer/Services/{BookTeX,BookTeXClient,BookPublication,BookCloudArchive,MacTaskTransfer}.swift Applications/Synomancer/Reader/EPUBArchive.swift \
    Tools/BookTeXService/TeXRunner.swift Tests/BookVersionFixture.swift Tests/BookTeXTests.swift -o .build/BookTeXTests
.build/BookTeXTests
