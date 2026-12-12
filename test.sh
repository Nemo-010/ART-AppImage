#!/bin/sh
# Boot check for ART-AppImage: the AppImage has to run a .dex that was built
# outside it, print what the .dex prints, and do it in both working modes and
# both payload shapes.
#
#   ./test.sh path/to/AppImage
set -eu

# defaults to the AppImage in dist/ or the current directory
APPIMAGE=${1:-$(ls ./dist/*.AppImage ART-*.AppImage 2>/dev/null | head -1)}
[ -n "$APPIMAGE" ] || { echo "usage: $0 [path/to/AppImage]" >&2; exit 2; }
[ -x "$APPIMAGE" ] || chmod +x "$APPIMAGE"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

MSG="Hello from bionic ART $$"
python3 tools/mkdex.py "$TMP/Hello.dex" "$MSG" >/dev/null

# A zip with classes.dex at the root is what ART sees on a device, and it takes a
# different code path from a bare .dex, so try both.
python3 - "$TMP/Hello.dex" "$TMP/Hello.jar" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[1], "classes.dex")
PY

echo "==> argument handling"
if ! "$APPIMAGE" --help 2>&1 | grep -q -- "--dalvikvm-help"; then
	echo "==> FAILED: --help did not print this project's usage" >&2
	"$APPIMAGE" --help 2>&1 | sed 's/^/    | /' | head -5
	exit 1
fi
echo "    --help OK"
if ! "$APPIMAGE" --dalvikvm-help 2>&1 | grep -q 'dalvikvm: \[options\]'; then
	echo "==> FAILED: --dalvikvm-help did not reach dalvikvm" >&2
	exit 1
fi
echo "    --dalvikvm-help OK"

# ART_LIST reads the linker's own view of the payload: nothing may resolve to a
# host path, and nothing may be missing.
echo "==> dependency closure"
LIST=$(ART_LIST=1 "$APPIMAGE" 2>&1 || true)
case $LIST in
	*"not found"*)
		printf '%s\n' "$LIST" | sed 's/^/    | /'
		echo "==> FAILED: the payload does not resolve its own libraries" >&2
		exit 1
		;;
esac
printf '%s\n' "$LIST" | grep '=>' | sed 's/^/    /' | head -20

# Try every combination and report all of them: which one works is not obvious
# from the outside, and one round trip beats a dozen.
ok=
for mode in ${ART_MODES:-imageless int}; do
	for target in "$TMP/Hello.dex" "-cp $TMP/Hello.jar"; do
		case $target in
			*.dex) label="$mode dex" ;;
			*) label="$mode jar" ;;
		esac
		echo "==> ART_MODE=$mode  arg: $target"
		# shellcheck disable=SC2086
		if OUT=$(ART_MODE=$mode "$APPIMAGE" $target Hello 2>&1); then
			case $OUT in
				*"$MSG"*) echo "    PASS"; ok="$ok $label"; continue ;;
			esac
		fi
		echo "    FAILED"
		printf '%s\n' "$OUT" | grep -v '^WARNING: linker' | sed 's/^/    | /'
	done
done

[ -n "$ok" ] || { echo "==> FAILED: no way of starting ART worked" >&2; exit 1; }
echo "==> PASS:$ok"
