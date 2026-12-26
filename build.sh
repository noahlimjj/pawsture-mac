#!/usr/bin/env bash
# Builds and signs Pawsture.app (universal, macOS 12+) with Sparkle embedded.
#   ./build.sh                                  ad-hoc signed, for running locally
#   SIGN_IDENTITY="Developer ID ..." ./build.sh release signing (notarize.sh does this)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${SCRIPT_DIR}/Pawsture.app"
SPARKLE_VERSION="2.11.1"
SPARKLE_SHA256="d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98"
SPARKLE_DIR="${SCRIPT_DIR}/vendor/Sparkle-${SPARKLE_VERSION}"
IDENTITY="${SIGN_IDENTITY:--}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Fetch the pinned Sparkle release once
if [[ ! -d "${SPARKLE_DIR}/Sparkle.framework" ]]; then
  curl -fL --retry 3 -o "${WORK}/sparkle.tar.xz" \
    "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
  echo "${SPARKLE_SHA256}  ${WORK}/sparkle.tar.xz" | shasum -a 256 -c -
  mkdir -p "${SPARKLE_DIR}"
  tar -xJf "${WORK}/sparkle.tar.xz" -C "${SPARKLE_DIR}"
fi

# Compile both architectures at the same time
compile() {
  swiftc -O -target "$1-apple-macos12.0" "${SCRIPT_DIR}/main.swift" -o "${WORK}/$1" \
    -framework Cocoa -framework WebKit -framework Network \
    -F "${SPARKLE_DIR}" -framework Sparkle \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks
}
compile arm64 & ARM_PID=$!
compile x86_64 & X86_PID=$!
wait "${ARM_PID}"
wait "${X86_PID}"

mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources" "${APP}/Contents/Frameworks"
lipo -create "${WORK}/arm64" "${WORK}/x86_64" -output "${APP}/Contents/MacOS/Pawsture"
cp "${SCRIPT_DIR}/ui.html" "${APP}/Contents/Resources/ui.html"
cp "${SCRIPT_DIR}/assets/AppIcon.icns" "${SCRIPT_DIR}/assets/cat-face.png" "${APP}/Contents/Resources/"
FW="${APP}/Contents/Frameworks/Sparkle.framework"
rm -rf "${FW}"
ditto "${SPARKLE_DIR}/Sparkle.framework" "${FW}"

# Sign from the inside out (Sparkle's helpers must be signed individually, not with --deep)
SIGN=(codesign --force --sign "${IDENTITY}")
if [[ "${IDENTITY}" != "-" ]]; then SIGN+=(--options runtime --timestamp); fi
if [[ -n "${SIGN_KEYCHAIN:-}" ]]; then SIGN+=(--keychain "${SIGN_KEYCHAIN}"); fi
"${SIGN[@]}" "${FW}/Versions/B/XPCServices/Installer.xpc"
"${SIGN[@]}" --preserve-metadata=entitlements "${FW}/Versions/B/XPCServices/Downloader.xpc"
"${SIGN[@]}" "${FW}/Versions/B/Autoupdate"
"${SIGN[@]}" "${FW}/Versions/B/Updater.app"
"${SIGN[@]}" "${FW}"
"${SIGN[@]}" "${APP}"
codesign --verify --deep --strict "${APP}"
echo "Built ${APP}"
