#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_PATH="${SCRIPT_DIR}/Pawsture.app"
OUT_ZIP="${1:-${SCRIPT_DIR}/Pawsture-Mac.zip}"
PROFILE="pawsture-notary"

# Unlock dedicated signing keychain if present (e.g. devid-signing.keychain-db)
SIGN_KC=""
if [[ -f "${HOME}/Library/Keychains/devid-signing.keychain-db" && -f "${HOME}/.secrets/devid/signing-keychain.pw" ]]; then
  SIGN_KC="${HOME}/Library/Keychains/devid-signing.keychain-db"
  security unlock-keychain -p "$(cat "${HOME}/.secrets/devid/signing-keychain.pw")" "${SIGN_KC}"
  IDENTITY=$(security find-identity -v -p codesigning "${SIGN_KC}" | grep "Developer ID Application" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
else
  IDENTITY=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/')
fi
if [[ -z "${IDENTITY}" ]]; then
  echo "ERROR: No 'Developer ID Application' certificate found in Keychain."
  exit 1
fi
echo "Using signing identity: ${IDENTITY}"

# 1. Build Universal (arm64 + x86_64) macOS 12.0+ binary
mkdir -p "${APP_PATH}/Contents/MacOS" "${APP_PATH}/Contents/Resources"
swiftc -target arm64-apple-macos12.0 "${SCRIPT_DIR}/main.swift" -o /tmp/Pawsture-arm64 -framework Cocoa -framework WebKit -framework Network
swiftc -target x86_64-apple-macos12.0 "${SCRIPT_DIR}/main.swift" -o /tmp/Pawsture-x86_64 -framework Cocoa -framework WebKit -framework Network
lipo -create /tmp/Pawsture-arm64 /tmp/Pawsture-x86_64 -output "${APP_PATH}/Contents/MacOS/Pawsture"
rm -f /tmp/Pawsture-arm64 /tmp/Pawsture-x86_64
cp "${SCRIPT_DIR}/ui.html" "${APP_PATH}/Contents/Resources/ui.html"

# 2. Sign with Hardened Runtime + secure timestamp
if [[ -n "${SIGN_KC}" ]]; then
  codesign --force --deep --options runtime --timestamp --keychain "${SIGN_KC}" --sign "${IDENTITY}" "${APP_PATH}"
else
  codesign --force --deep --options runtime --timestamp --sign "${IDENTITY}" "${APP_PATH}"
fi
codesign --verify --deep --strict --verbose=2 "${APP_PATH}"

# 3. Zip for notarization submission
rm -f /tmp/Pawsture-notarize.zip
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" /tmp/Pawsture-notarize.zip

# 4. Submit to Apple Notary Service & wait
xcrun notarytool submit /tmp/Pawsture-notarize.zip --keychain-profile "${PROFILE}" --wait
rm -f /tmp/Pawsture-notarize.zip

# 5. Staple the notarization ticket onto Pawsture.app
xcrun stapler staple "${APP_PATH}"
xcrun stapler validate "${APP_PATH}"

# 6. Repackage final stapled zip
rm -f "${OUT_ZIP}"
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "${OUT_ZIP}"

# 7. Verify Gatekeeper acceptance
/usr/sbin/spctl -a -vv "${APP_PATH}"

# 8. Build DMG (app + Applications shortcut), sign, notarize, staple
OUT_DMG="${OUT_ZIP%.zip}.dmg"
STAGE="$(mktemp -d)"
ditto "${APP_PATH}" "${STAGE}/Pawsture.app"
ln -s /Applications "${STAGE}/Applications"
rm -f "${OUT_DMG}"
hdiutil create -volname "Pawsture" -srcfolder "${STAGE}" -fs HFS+ -format UDZO -ov "${OUT_DMG}"
rm -rf "${STAGE}"
if [[ -n "${SIGN_KC}" ]]; then
  codesign --force --timestamp --keychain "${SIGN_KC}" --sign "${IDENTITY}" "${OUT_DMG}"
else
  codesign --force --timestamp --sign "${IDENTITY}" "${OUT_DMG}"
fi
xcrun notarytool submit "${OUT_DMG}" --keychain-profile "${PROFILE}" --wait
xcrun stapler staple "${OUT_DMG}"
xcrun stapler validate "${OUT_DMG}"
/usr/sbin/spctl -a -t open --context context:primary-signature -vv "${OUT_DMG}"

echo "DONE! Notarized & stapled zip: ${OUT_ZIP}"
echo "DONE! Notarized & stapled dmg: ${OUT_DMG}"
