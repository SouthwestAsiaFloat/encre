#!/bin/bash
# Run on a Mac with Xcode. Only use a temporary module and synthetic documents.
set -euo pipefail
cd "$(dirname "$0")/.."
w=$(mktemp -d /private/tmp/encre-check-import.XXXXXXXX)
swiftc -swift-version 6 -j 2 -module-cache-path "$w/cache" -parse-as-library -enable-testing \
    -emit-module -module-name EncreCore -emit-module-path "$w/EncreCore.swiftmodule" \
    -emit-library -static -o "$w/libEncreCore.a" Packages/EncreCore/Sources/EncreCore/*/*.swift
swiftc -swift-version 6 -j 2 -module-cache-path "$w/cache" -parse-as-library \
    -I "$w" -L "$w" -lEncreCore -lsqlite3 Encre/Features/Canvas/DocumentReader.swift \
    EncreTests/DocumentImportCheck.swift -o "$w/verify"
"$w/verify"
