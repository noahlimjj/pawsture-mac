# Pawsture for macOS

Download: https://pawstureapp.vercel.app/downloads/Pawsture-Mac.dmg (signed + notarized, also on GitHub Releases).

A tiny, zero-bloat native macOS floating desk-cat posture & study companion built with Swift (`Cocoa` + `WKWebView`).

## Build from source

```bash
swiftc -O main.swift -o Pawsture.app/Contents/MacOS/Pawsture -framework Cocoa -framework WebKit
cp ui.html Pawsture.app/Contents/Resources/ui.html
codesign --force --deep --sign - Pawsture.app
open Pawsture.app
```

## Release (Developer ID, notarized)

```bash
./notarize.sh /tmp/out/Pawsture-Mac.zip   # builds universal app, signs, notarizes + staples app and DMG
```
Needs the Developer ID cert (devid-signing keychain) and notary profile `pawsture-notary`.
