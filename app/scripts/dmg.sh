#!/bin/sh
# Build app/build/OpenSkyDrive.dmg: the app with its own Python inside, and a link to /Applications.
#
#   SKYDRIFT_SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/dmg.sh
#
# Other Macs warn about an app that Apple has not notarized; that needs a Developer ID.
set -eu
cd "$(dirname "$0")/.."

OUT="build"
APP="$OUT/OpenSkyDrive.app"
DMG="$OUT/OpenSkyDrive.dmg"

SKYDRIFT_STANDALONE=1 scripts/bundle.sh

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/skydrift-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT INT TERM

echo "==> Staging OpenSkyDrive.app + /Applications symlink"
cp -R "$APP" "$STAGE/OpenSkyDrive.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
echo "==> Creating $DMG"
hdiutil create -volname "OpenSkyDrive" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
echo "==> done: app/$DMG ($(du -h "$DMG" | awk '{print $1}'))"
