#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
SDK_PATH="${USAGEMENU_SDK:-$(xcrun --sdk macosx --show-sdk-path)}"
SDK_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :Version' "$SDK_PATH/SDKSettings.plist")
mkdir -p Artifacts/slices 'Artifacts/UsageMenu Personal.app/Contents/MacOS'
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -sdk "$SDK_PATH" -target "$arch-apple-macosx13.0" \
    -file-prefix-map "$PWD"=. -Xlinker -platform_version -Xlinker macos -Xlinker 13.0 -Xlinker "$SDK_VERSION" \
    Sources/AFPCore/*.swift Sources/AFPMenu/AFPMenuApp.swift -o "Artifacts/slices/AFPMenu-$arch"
done
lipo -create Artifacts/slices/AFPMenu-arm64 Artifacts/slices/AFPMenu-x86_64 -output 'Artifacts/UsageMenu Personal.app/Contents/MacOS/AFPMenu'
cp Info.plist 'Artifacts/UsageMenu Personal.app/Contents/Info.plist'
codesign --force --sign - 'Artifacts/UsageMenu Personal.app'
codesign --verify --deep --strict 'Artifacts/UsageMenu Personal.app'
