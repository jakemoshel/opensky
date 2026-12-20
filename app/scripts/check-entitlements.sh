#!/bin/sh
# Fail when a signed app lacks a permission its entitlements file grants.
#
#   scripts/check-entitlements.sh build/OpenSkyDiver.app Resources/Skydrift.entitlements
#
# macOS refuses such a permission without asking, and never lists the app in
# System Settings, so this is found here and not by the person installing it.
set -eu
signed="$(mktemp "${TMPDIR:-/tmp}/entitlements.XXXXXX")"
trap 'rm -f "$signed"' EXIT INT TERM
codesign -d --entitlements "$signed" --xml "$1" 2>/dev/null
expected="$(plutil -convert json -o - "$2")"
actual="$(plutil -convert json -o - "$signed" 2>/dev/null || echo '{}')"
if [ "$(printf '%s' "$expected" | plutil -convert xml1 -o - -)" != "$(printf '%s' "$actual" | plutil -convert xml1 -o - -)" ]; then
  echo "error: $1 is signed with the wrong permissions" >&2
  echo "  expected: $expected" >&2
  echo "  signed:   $actual" >&2
  exit 1
fi
