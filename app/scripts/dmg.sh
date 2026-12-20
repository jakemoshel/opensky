#!/bin/sh
# Build app/build/OpenSkyDiver.dmg: the app with its own Python inside, and a link to /Applications.
#
#   SKYDRIFT_SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/dmg.sh
#
# Other Macs warn about an app that Apple has not notarized; that needs a Developer ID.
set -eu
cd "$(dirname "$0")/.."

OUT="build"
APP="$OUT/OpenSkyDiver.app"
DMG="$OUT/OpenSkyDiver.dmg"

SKYDRIFT_STANDALONE=1 scripts/bundle.sh

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/skydrift-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM

echo "==> Staging OpenSkyDiver.app + /Applications symlink"
cp -R "$APP" "$STAGE/OpenSkyDiver.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
echo "==> Creating $DMG"
hdiutil create -volname "OpenSkyDiver" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
echo "==> done: app/$DMG ($(du -h "$DMG" | awk '{print $1}'))"
