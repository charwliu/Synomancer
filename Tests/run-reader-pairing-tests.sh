#!/usr/bin/env bash
# Run after a Mac Release build, passing the same derived data and package checkout paths.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
derived="${1:-.build/DerivedData}"
packages="${2:-.build/SourcePackages/Mac}"
ssl="$derived/Build/Products/Release/CCryptoBoringSSL.o"
headers="$packages/checkouts/swift-crypto/Sources/CCryptoBoringSSL/include"
if [[ ! -f "$ssl" || ! -d "$headers" ]]; then
    echo "Build Synomancer for macOS first. Usage: $0 <derived data> <cloned source packages>" >&2
    exit 1
fi
out="$derived/ReaderPairingTests"
mkdir -p "$out"
xcrun swiftc -swift-version 6 -module-cache-path "$out/Modules" -I "$headers" \
    Applications/Synomancer/Reader/Reader{LANWire,PairingExchange}.swift \
    Tests/ReaderPairingTests.swift "$ssl" -lc++ -o "$out/ReaderPairingTests"
"$out/ReaderPairingTests"
