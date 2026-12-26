# Pawsture for macOS

Download: https://pawstureapp.vercel.app/downloads/Pawsture-Mac.dmg (signed + notarized, also on GitHub Releases).

A tiny, zero-bloat native macOS floating desk-cat posture & study companion built with Swift (`Cocoa` + `WKWebView`).

## Build from source

```bash
./build.sh          # downloads Sparkle once, builds and ad-hoc signs Pawsture.app
open Pawsture.app
```

## Release (Developer ID, notarized)

```bash
./notarize.sh /tmp/out/Pawsture-Mac.zip   # builds universal app, signs, notarizes + staples app and DMG
```
Needs the Developer ID cert (devid-signing keychain) and notary profile `pawsture-notary`.

To ship an update: raise `CFBundleShortVersionString` **and** `CFBundleVersion` in Info.plist and `APP_VERSION` in ui.html, commit and push, then run `./release.sh` on the Mac with the certificate. It builds, notarizes and publishes to the website. Installed copies (1.2.1+) update themselves through [Sparkle](https://sparkle-project.org) from `appcast.xml`.

The first run creates the update-signing key in the login keychain and writes its public half to Info.plist (commit that). Back the private key up: without it, installed copies can't auto-update.
