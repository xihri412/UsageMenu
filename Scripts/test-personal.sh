#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${USAGEMENU_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
mkdir -p Artifacts
swiftc -parse-as-library -D UI_TESTS -sdk "$sdk" -target "$(uname -m)-apple-macosx13.0" \
 Sources/AFPCore/*.swift Sources/AFPMenu/*.swift Scripts/PersonalTests.swift -o Artifacts/PersonalTests
./Artifacts/PersonalTests
