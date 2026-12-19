#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swiftc -swift-version 6 Applications/Synomancer/Services/{BookTeX,BookTeXClient,BookPublication,BookCloudArchive,MacTaskTransfer}.swift Applications/Synomancer/Reader/ReaderEPUBArchive.swift \
    Tools/BookTeXService/TeXRunner.swift Tests/BookVersionFixture.swift Tests/BookTeXTests.swift -o .build/BookTeXTests
.build/BookTeXTests
