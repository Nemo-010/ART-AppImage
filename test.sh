#!/bin/sh
# Boot check: the AppImage has to run a .dex that was built outside it and
# print what the .dex prints. Everything else is decoration.
#
#   ./test.sh ART-dev-x86_64.AppImage
set -eu

# defaults to the AppImage in the current directory
APPIMAGE=${1:-$(ls ART-*.AppImage 2>/dev/null | head -1)}
[ -n "$APPIMAGE" ] || { echo "usage: $0 [path/to/AppImage]" >&2; exit 2; }
case $APPIMAGE in */*) ;; *) APPIMAGE=./$APPIMAGE ;; esac
[ -x "$APPIMAGE" ] || chmod +x "$APPIMAGE"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

MSG="Hello from bionic ART $$"
python3 tools/mkdex.py "$TMP/Hello.dex" "$MSG" >/dev/null

echo "==> dependency closure"
ART_LIST=1 "$APPIMAGE" 2>&1 || true

echo "==> running $APPIMAGE with $TMP/Hello.dex"
OUT=$("$APPIMAGE" "$TMP/Hello.dex" Hello 2>&1) || {
	echo "--- output"
	echo "$OUT"
	echo "--- FAILED: non-zero exit"
	exit 1
}

echo "$OUT"

case $OUT in
	*"$MSG"*) echo "==> PASS" ;;
	*)
		echo "--- FAILED: expected to see: $MSG"
		exit 1
		;;
esac
