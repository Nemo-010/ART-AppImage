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

# Try every way of starting ART and report all of them: which ones work is not
# obvious from the outside, and one round trip beats three.
ok=
for mode in ${ART_MODES:-imageless int image}; do
	echo "==> ART_MODE=$mode"
	if OUT=$(ART_MODE=$mode "$APPIMAGE" "$TMP/Hello.dex" Hello 2>&1); then
		case $OUT in
			*"$MSG"*) echo "    PASS"; ok=$mode; continue ;;
		esac
	fi
	echo "    FAILED"
	echo "$OUT" | sed 's/^/    | /'
done

[ -n "$ok" ] || { echo "==> FAILED: no way of starting ART worked" >&2; exit 1; }
echo "==> PASS with ART_MODE=$ok"
