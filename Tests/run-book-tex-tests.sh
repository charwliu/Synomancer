#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
source Tests/build-ebook-modules.sh
build_ebook_modules .build/BookTeXModules
swiftc "${ebook_flags[@]}" -swift-version 6 Applications/Synomancer/Services/{BookTeX,BookTeXClient,BookPublication,BookCloudArchive,MacTaskTransfer}.swift Applications/Synomancer/Reader/EPUBArchive.swift \
    Tools/BookTeXService/TeXRunner.swift Tests/BookVersionFixture.swift Tests/BookTeXTests.swift -o .build/BookTeXTests
.build/BookTeXTests
