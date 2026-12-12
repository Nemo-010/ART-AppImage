#!/bin/sh
# Boot check: the AppImage has to run a .dex that was built outside it and
# print what the .dex prints. Everything else is decoration.
#
#   ./test.sh ART-dev-x86_64.AppImage
set -eu

APPIMAGE=${1:?usage: $0 path/to/AppImage}
[ -x "$APPIMAGE" ] || chmod +x "$APPIMAGE"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

MSG="Hello from bionic ART $RANDOM"
python3 tools/mkdex.py "$TMP/Hello.dex" "$MSG" >/dev/null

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
