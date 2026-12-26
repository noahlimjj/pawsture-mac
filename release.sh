#!/usr/bin/env bash
# One-command release. Run on the Mac that has the Developer ID certificate:
#   cd ~ && { [ -d pawsture-release/pawsture-mac ] || git clone https://github.com/noahlimjj/pawsture-mac.git pawsture-release/pawsture-mac; } && pawsture-release/pawsture-mac/release.sh
# Safe to run again if it stops partway.
# Builds, signs and notarizes the version in Info.plist, then publishes it. Stops at the first error.
set -euo pipefail
main() {
  cd "$(dirname "$0")"
  local mac web out version live keytool backup
  mac="$PWD"; web="${mac}/../pawsture-web"
  # Files this script itself changes are allowed, so it can be re-run after a failure
  [[ -z "$(git status --porcelain --untracked-files=no -- . ':!Pawsture.app/Contents/Info.plist')" ]] || { echo "ERROR: ${mac} has uncommitted changes"; exit 1; }
  git pull --ff-only
  if [[ -d "${web}/.git" ]]; then
    [[ -z "$(git -C "${web}" status --porcelain --untracked-files=no -- . ':!downloads' ':!appcast.xml' ':!version.json')" ]] || { echo "ERROR: ${web} has uncommitted changes"; exit 1; }
    git -C "${web}" pull --ff-only
  else
    git clone https://github.com/noahlimjj/pawsture-web.git "${web}"
  fi

  out="$(mktemp -d)"
  ./notarize.sh "${out}/Pawsture-Mac.zip"
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Pawsture.app/Contents/Info.plist)"

  # Keep a private backup of the update key, and share only its public half
  backup="${HOME}/.secrets/pawsture-update-key"
  if [[ ! -f "${backup}" ]]; then
    mkdir -p "${HOME}/.secrets"; chmod 700 "${HOME}/.secrets"
    keytool=(vendor/Sparkle-*/bin/generate_keys)
    "${keytool[0]}" --account pawsture -x "${backup}"
    chmod 600 "${backup}"
  fi
  if ! git diff --quiet -- Pawsture.app/Contents/Info.plist; then
    git commit -m "Add Sparkle public update key" -- Pawsture.app/Contents/Info.plist
    git push
  fi

  git -C "${web}" add downloads/Pawsture-Mac.zip downloads/Pawsture-Mac.dmg appcast.xml version.json
  git -C "${web}" commit -m "Release Pawsture ${version}"
  git -C "${web}" push

  echo "Waiting for the website to update..."
  live=""
  for _ in $(seq 1 30); do
    if curl -fsS "https://pawstureapp.vercel.app/appcast.xml?t=$(date +%s)" 2>/dev/null | cmp -s - "${web}/appcast.xml"; then live=1; break; fi
    sleep 5
  done
  [[ -n "${live}" ]] || { echo "Pushed, but the website has not updated yet."; exit 1; }
  echo "RELEASED Pawsture ${version}. Update key backup: ${backup} (copy it into your password manager)"
}
main "$@"; exit
