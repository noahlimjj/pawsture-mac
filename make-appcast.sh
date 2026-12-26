#!/usr/bin/env bash
# Writes the Sparkle update feed for a release zip.
#   ./make-appcast.sh <zip> <download-url> <output.xml> [sign_update options]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ZIP="$1"; URL="$2"; OUT="$3"; shift 3
PLIST="${PLIST:-${SCRIPT_DIR}/Pawsture.app/Contents/Info.plist}"
get() { /usr/libexec/PlistBuddy -c "Print :$1" "${PLIST}"; }

SIG="$("${SCRIPT_DIR}"/vendor/Sparkle-*/bin/sign_update "$@" "${ZIP}")"
[[ "${SIG}" == *sparkle:edSignature=* ]] || { echo "ERROR: could not sign ${ZIP}"; exit 1; }
cat > "${OUT}" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Pawsture</title>
    <item>
      <title>$(get CFBundleShortVersionString)</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$(get CFBundleVersion)</sparkle:version>
      <sparkle:shortVersionString>$(get CFBundleShortVersionString)</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(get LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <enclosure url="${URL}" ${SIG} type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "${OUT}"
echo "Wrote ${OUT}"
