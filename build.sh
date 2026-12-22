#!/bin/zsh
set -e
cd "$(dirname "$0")"
rm -rf Crossfade.app; mkdir -p Crossfade.app/Contents/MacOS Crossfade.app/Contents/Resources
swiftc -target arm64-apple-macos14.2 -parse-as-library -swift-version 5 -O Crossfade.swift BeatAnalyzer.swift -o Crossfade.app/Contents/MacOS/Crossfade
cp Info.plist Crossfade.app/Contents/Info.plist
cp Icon/Crossfade.icns Crossfade.app/Contents/Resources/Crossfade.icns
codesign --force --sign - Crossfade.app
echo "Built Crossfade.app"
