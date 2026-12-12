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

# A zip with classes.dex at the root is what ART sees on a device, and it takes
# a different code path from a bare .dex, so try both.
python3 - "$TMP/Hello.dex" "$TMP/Hello.jar" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as z:
    z.write(sys.argv[1], "classes.dex")
PY

# The front door has to be ours: --help and -h must not fall through to
# dalvikvm, which only understands -help and prints "Unknown argument".
echo "==> argument handling"
if ! "$APPIMAGE" --help 2>&1 | grep -q -- "--dalvikvm-help"; then
	echo "==> FAILED: --help did not print this project's usage" >&2
	"$APPIMAGE" --help 2>&1 | sed 's/^/    | /' | head -5
	exit 1
fi
echo "    --help OK"
if ! "$APPIMAGE" --dalvikvm-help 2>&1 | grep -q "dalvikvm: \[options\]"; then
	echo "==> FAILED: --dalvikvm-help did not reach dalvikvm" >&2
	exit 1
fi
echo "    --dalvikvm-help OK"

# The closure check earns its place: ART_LIST ran before LD_LIBRARY_PATH was
# exported for a while, and every library looked missing.
echo "==> dependency closure"
LIST=$(ART_LIST=1 "$APPIMAGE" 2>&1 || true)
case $LIST in
	*"not found"*)
		echo "$LIST" | sed 's/^/    | /'
		echo "==> FAILED: the payload does not resolve its own libraries" >&2
		exit 1
		;;
esac
echo "$LIST" | grep '=>' | sed 's/^/    /' | head -20

# Try every combination and report all of them: which one works is not obvious
# from the outside, and one round trip beats a dozen.
ok=
# "image" mode is deliberately absent: it dlopens the boot image OAT through a
# linker namespace, which only exists on a device. Use ART_MODES to try it.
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
		echo "$OUT" | grep -v '^WARNING: linker' | sed 's/^/    | /'
	done
done

[ -n "$ok" ] || { echo "==> FAILED: no way of starting ART worked" >&2; exit 1; }
echo "==> PASS:$ok"
