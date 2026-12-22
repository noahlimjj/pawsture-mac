# Pawsture for macOS

A tiny, zero-bloat native macOS floating desk-cat posture & study companion built with Swift (`Cocoa` + `WKWebView`).

## Build from source

```bash
swiftc -O main.swift -o Pawsture.app/Contents/MacOS/Pawsture -framework Cocoa -framework WebKit
cp ui.html Pawsture.app/Contents/Resources/ui.html
codesign --force --deep --sign - Pawsture.app
open Pawsture.app
```
