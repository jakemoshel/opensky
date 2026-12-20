#!/bin/sh
# Prefer the installed development build's identity so macOS can reuse its grants.
set -eu
for app in "$HOME/Applications/OpenSkyDiver.app" /Applications/OpenSkyDiver.app "$HOME/Applications/OpenSkyDrive.app" /Applications/OpenSkyDrive.app "$HOME/Applications/OpenSky.app" /Applications/OpenSky.app "$HOME/Applications/Skydrift.app" /Applications/Skydrift.app; do
  [ -d "$app" ] || continue
  identity=$(codesign -dv --verbose=4 "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)
  case "$identity" in
    "Apple Development: "*|"Skydrift Dev")
      if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$identity\""; then
        printf '%s\n' "$identity"
        exit 0
      fi
      ;;
  esac
done
