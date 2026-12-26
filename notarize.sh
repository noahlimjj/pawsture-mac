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
  IDENTITY=$(security find-identity -v -p codesigning "${SIGN_KC}" | grep "Developer ID Application" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
else
  IDENTITY=$(security find-identity -v -p codesigning | grep "Developer ID Application" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)
fi
if [[ -z "${IDENTITY}" ]]; then
  echo "ERROR: No 'Developer ID Application' certificate found in Keychain."
  exit 1
fi
echo "Using signing identity: ${IDENTITY}"

PLIST="${APP_PATH}/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST}")"
grep -q "const APP_VERSION = '${VERSION}'" "${SCRIPT_DIR}/ui.html" || {
  echo "ERROR: APP_VERSION in ui.html does not match Info.plist (${VERSION})"; exit 1; }

# 1. Update-signing key. The private key lives only in this Mac's login keychain.
#    LOSING IT means installed copies can no longer auto-update, so keep a backup:
#    vendor/Sparkle-*/bin/generate_keys --account pawsture -x <file>
"${SCRIPT_DIR}/build.sh"   # ad-hoc build first: checks the code compiles and fetches Sparkle's tools
KEYTOOL=("${SCRIPT_DIR}"/vendor/Sparkle-*/bin/generate_keys)
PLIST_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "${PLIST}" 2>/dev/null || true)"
if [[ -z "${PLIST_KEY}" ]]; then
  "${KEYTOOL[0]}" --account pawsture
  PLIST_KEY="$("${KEYTOOL[0]}" --account pawsture -p)"
  plutil -replace SUPublicEDKey -string "${PLIST_KEY}" "${PLIST}"
  echo "Added the public update key to Info.plist - commit that change."
elif [[ "$("${KEYTOOL[0]}" --account pawsture -p 2>/dev/null || true)" != "${PLIST_KEY}" ]]; then
  echo "ERROR: this Mac's keychain does not hold the update key that Info.plist expects."
  echo "Import the backup: ${KEYTOOL[0]} --account pawsture -f <file>"
  exit 1
fi

# 2. Build universal macOS 12+ app, signed with Hardened Runtime + secure timestamp
SIGN_IDENTITY="${IDENTITY}" SIGN_KEYCHAIN="${SIGN_KC}" "${SCRIPT_DIR}/build.sh"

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

# 9. Sparkle update feed for the final zip
OUT_APPCAST="$(dirname "${OUT_ZIP}")/appcast.xml"
"${SCRIPT_DIR}/make-appcast.sh" "${OUT_ZIP}" \
  "https://pawstureapp.vercel.app/downloads/Pawsture-Mac.zip" "${OUT_APPCAST}" --account pawsture

echo "DONE! Notarized & stapled zip: ${OUT_ZIP}"
echo "DONE! Notarized & stapled dmg: ${OUT_DMG}"
echo "DONE! Update feed: ${OUT_APPCAST}"

# 10. Stage everything in the website repo. Nothing is live until that repo is committed and pushed.
WEB="${SCRIPT_DIR}/../pawsture-web"
if [[ -f "${WEB}/version.json" ]]; then
  cp "${OUT_ZIP}" "${WEB}/downloads/Pawsture-Mac.zip"
  cp "${OUT_DMG}" "${WEB}/downloads/Pawsture-Mac.dmg"
  cp "${OUT_APPCAST}" "${WEB}/appcast.xml"
  sed -i '' -E "s/(\"version\": *\")[^\"]*/\\1${VERSION}/" "${WEB}/version.json"
  echo "Staged ${VERSION} in ${WEB} - review, commit and push it to publish."
fi
