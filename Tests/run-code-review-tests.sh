#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/KSModules
swiftc -swift-version 6 -D CODE_CHECK_TEST -module-cache-path .build/KSModules \
    Applications/Synomancer/Services/{BookTeX,CodeReview,CodeCheckClient}.swift \
    Tools/CodeCheckService/Service.swift Tests/CodeReviewTests.swift -o .build/CodeReviewTests
.build/CodeReviewTests
