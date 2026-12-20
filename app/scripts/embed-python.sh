#!/bin/sh
# Put a Python of its own, with the brain and its pinned packages, into an app
# bundle, so a copy from the .dmg needs nothing else on the Mac.
#
#   scripts/embed-python.sh build/OpenSkyDiver.app
#
# Called by bundle.sh when SKYDRIFT_STANDALONE=1, before the app is signed.
set -eu
APP="$(cd "$1" && pwd)"
cd "$(dirname "$0")/../.."
VERSION=3.13
DEST="$APP/Contents/Resources/python"

command -v uv >/dev/null 2>&1 || { echo "error: the installer needs uv to fetch a Python that can be moved: https://docs.astral.sh/uv/" >&2; exit 1; }
# uv's own builds run from any folder; Homebrew's and python.org's do not.
uv python install --quiet "$VERSION"
SOURCE="$(uv python find --managed-python --no-project "$VERSION")"
SOURCE="$("$SOURCE" -c 'import sys; print(sys.base_prefix)')"

rm -rf "$DEST"
mkdir -p "$DEST/bin"
cp "$SOURCE/bin/python$VERSION" "$DEST/bin/"
ln -s "python$VERSION" "$DEST/bin/python3"
cp -R "$SOURCE/lib" "$DEST/lib"
chmod -R u+w "$DEST"
LIB="$DEST/lib/python$VERSION"
install_name_tool -id "@rpath/libpython$VERSION.dylib" "$DEST/lib/libpython$VERSION.dylib" 2>/dev/null
rm -f "$LIB/EXTERNALLY-MANAGED"

uv pip install --quiet --python "$DEST/bin/python3" --link-mode copy .

# Parts the brain never loads: windows toolkits, tests, the C build files. pip stays for the decision model's venv.
rm -rf "$DEST"/lib/*tcl* "$DEST"/lib/*tk* "$DEST"/lib/thread* "$DEST/lib/pkgconfig" "$LIB"/config-* "$LIB/idlelib" "$LIB/tkinter" \
  "$LIB/turtledemo" "$LIB/test" "$LIB"/lib-dynload/_tkinter*
find "$LIB/site-packages" -type d \( -name tests -o -name test \) -prune -exec rm -rf {} +
# pip's scripts hold the path of this build, so the one that agents call is written by hand.
find "$DEST/bin" -type f ! -name "python$VERSION" -delete
cat > "$DEST/bin/skydrift" <<'SH'
#!/bin/sh
export PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
unset PYTHONPATH PYTHONHOME
exec "$(dirname "$0")/python3" -m skydrift.cli "$@"
SH
chmod 755 "$DEST/bin/skydrift"

# No trace of the folders it was built in.
rm -f "$LIB"/site-packages/skydrift-*.dist-info/direct_url.json
sed -i '' "s#$SOURCE#/install#g" "$LIB"/_sysconfigdata__darwin_darwin.py

# Compiled now and never checked again: a file written later would break the app's signature.
find "$LIB" -name __pycache__ -type d -prune -exec rm -rf {} +
"$DEST/bin/python3" -m compileall -q -j 0 --invalidation-mode unchecked-hash -s "$DEST" "$LIB" >/dev/null || true
"$DEST/bin/skydrift" --version >/dev/null
echo "    embedded Python $VERSION and the brain ($(du -sh "$DEST" | awk '{print $1}'))"
