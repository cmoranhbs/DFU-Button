#!/bin/zsh
# Builds a Developer ID-signed, notarized and stapled "DFU Button.app" and a
# drag-to-install DMG:  build/DFU-Button-<version>.dmg
#
# One-time setup:
#   1. Xcode → Settings → Accounts → (team) → Manage Certificates… → + → Developer ID Application
#   2. Save notarization credentials in the keychain (prompts for an app-specific password):
#        xcrun notarytool store-credentials DFUButton --apple-id <apple-id> --team-id <TEAMID>
#
# Usage:  ./release.sh                 (or VERSION=1.2 ./release.sh)
# Env:    SIGN_IDENTITY  default: the first "Developer ID Application" identity in the keychain
#         NOTARY_PROFILE default: DFUButton
#         BUNDLE_ID      default: io.github.cmoranhbs.DFUButton
set -euo pipefail
cd "${0:A:h}"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export VERSION="${VERSION:-1.5.2}"
export BUNDLE_ID="${BUNDLE_ID:-io.github.cmoranhbs.DFUButton}"
NOTARY_PROFILE="${NOTARY_PROFILE:-DFUButton}"

die() { print -u2 "error: $*"; exit 1; }

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning |
    sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
fi
[[ -n "$SIGN_IDENTITY" ]] || die "No 'Developer ID Application' certificate in the keychain.
  Create one in Xcode → Settings → Accounts → Manage Certificates… → + → Developer ID Application."
export SIGN_IDENTITY

xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 ||
  die "No usable notarytool keychain profile '$NOTARY_PROFILE'. Create it with:
  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple-id> --team-id <TEAMID>"

notarize() {   # notarize <file>
  local out result id
  print "• notarizing ${1:t} (this usually takes a few minutes)"
  out=$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
  result=$(print -r -- "$out" | plutil -extract status raw -)
  id=$(print -r -- "$out" | plutil -extract id raw -)
  if [[ "$result" != "Accepted" ]]; then
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    die "notarization of ${1:t} ended with status: $result"
  fi
}

APP="build/DFU Button.app"
DMG="build/DFU-Button-$VERSION.dmg"

./build.sh
codesign --verify --strict --deep --verbose=2 "$APP"

# 1. Notarize and staple the app itself, so it also passes Gatekeeper offline after it's copied out of the DMG.
ZIP="build/DFU-Button-$VERSION-app.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
notarize "$ZIP"
xcrun stapler staple "$APP"
rm -f "$ZIP"

# 2. Drag-to-Applications disk image with a Licenses folder, signed, notarized and stapled.
print "• disk image"
STAGE="build/dmg"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/DFU Button.app"
ln -s /Applications "$STAGE/Applications"
mkdir -p "$STAGE/Licenses"
cp LICENSE "$STAGE/Licenses/LICENSE (MIT).txt"
cp helper/LICENSE-APACHE-2.0 "$STAGE/Licenses/LICENSE-APACHE-2.0 (dfu-helper).txt"
# hdiutil occasionally fails with "Resource busy" (e.g. while a volume of the
# same name is mounted), so retry a few times and show its errors.
for attempt in 1 2 3; do
  hdiutil create -volname "DFU Button" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" 2>&1 |
    grep -v "is deprecated" && [[ -f "$DMG" ]] && break
  [[ -f "$DMG" ]] && break
  (( attempt == 3 )) && die "hdiutil could not create $DMG"
  print "  hdiutil failed, retrying ($attempt/3)…"
  sleep 3
done
rm -rf "$STAGE"
codesign --force --timestamp -s "$SIGN_IDENTITY" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

print "• verifying"
spctl --assess --type execute -vv "$APP"
spctl --assess --type open --context context:primary-signature -vv "$DMG"
xcrun stapler validate "$DMG"

print "\nRelease ready: $PWD/$DMG"
shasum -a 256 "$DMG"
