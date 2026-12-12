#!/bin/sh
# bionic-sharun - deploy bionic-linked binaries into an AppDir.
#
# The counterpart of quick-sharun for payloads that were built against Android's
# bionic libc rather than glibc. quick-sharun collects a glibc closure for one
# host binary; that is the wrong thing here, because a bionic payload must stay
# exactly as AOSP built it and must be loaded by the bionic linker instead of the
# host's. This script therefore takes the other road:
#
#   * it takes the Android libraries from a prebuilt emulator system image,
#     which already contains the same binaries that ship on devices, so nothing
#     is compiled from AOSP;
#   * it execs the payload through the bundled linker64, which does not need the
#     host libc, a namespace, a chroot, bwrap or pivot_root;
#   * it interposes the one device-only function that would otherwise abort, so
#     no container is required.
#
# Usage:
#   bionic-sharun BIN [BIN...]      deploy these binaries and their closure
#   bionic-sharun                   deploy only the runtime (used with BIONIC_ART=1)
#   bionic-sharun --sources         only populate the cache, deploy nothing
#   bionic-sharun --make-appimage   turn $APPDIR into an AppImage
#   bionic-sharun --test APPIMAGE [ARGS...]
#   bionic-sharun --help
#
# Everything is configured by environment variables, like quick-sharun:
#
#   APPDIR              AppDir to fill                        [./AppDir]
#   ARCH                target arch                           [uname -m]
#   BIONIC_APEXES       apexes to take from the image
#                       the runtime apex is always included
#                       [com.android.runtime]
#   BIONIC_ART=1        also deploy Android Runtime and its boot class path
#   BIONIC_EXTRA_LIBS   extra sonames or paths copied from the image's /system
#   BIONIC_INTERPOSE=0  do not deploy/preload libbionicfix.so
#   BIONIC_CACHE        where downloaded and carved sources are kept, shared by
#                       every project using this script
#                       [$XDG_CACHE_HOME/bionic-sharun]
#   BIONIC_MAIN         payload binary to exec from the generated AppRun
#                       [first BIN argument]
#   BIONIC_RUN_ARGS     extra arguments always passed to the payload
#   BIONIC_DATA         writable data directory baked into the environment
#   UPINFO, OUTPATH, VERSION, ICON, DESKTOP, DEVEL_RELEASE - as in quick-sharun
#
# The deploy step writes $APPDIR/.bionic-env, which holds every export the
# payload needs; an AppRun of your own can simply `. "$APPDIR/.bionic-env"`.
set -eu

VERSION_TEXT=0.1.0

# ---------------------------------------------------------------- defaults ---
ARCH=${ARCH:-$(uname -m)}
APPDIR=${APPDIR:-./AppDir}
OUTPATH=${OUTPATH:-./dist}
BIONIC_CACHE=${BIONIC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/bionic-sharun}
BIONIC_APEXES=${BIONIC_APEXES:-com.android.runtime}
BIONIC_ART=${BIONIC_ART:-0}
BIONIC_INTERPOSE=${BIONIC_INTERPOSE:-1}
BIONIC_EXTRA_LIBS=${BIONIC_EXTRA_LIBS:-}
BIONIC_RUN_ARGS=${BIONIC_RUN_ARGS:-}
BIONIC_EXTRA_ENV=${BIONIC_EXTRA_ENV:-}
BIONIC_MAIN=${BIONIC_MAIN:-}

case $ARCH in
	x86_64|amd64)
		ARCH=x86_64
		BIONIC_SYSIMAGE_URL=${BIONIC_SYSIMAGE_URL:-https://dl.google.com/android/repository/sys-img/android/x86_64-34_r04.zip}
		;;
	aarch64|arm64)
		ARCH=aarch64
		BIONIC_SYSIMAGE_URL=${BIONIC_SYSIMAGE_URL:-https://dl.google.com/android/repository/sys-img/android/arm64-v8a-34_r02.zip}
		;;
	*)
		echo "bionic-sharun: unsupported ARCH '$ARCH'" >&2
		exit 1
		;;
esac

# The runtime apex holds the linker and bionic itself, so it is never optional.
case " $BIONIC_APEXES " in
	*" com.android.runtime "*) ;;
	*) BIONIC_APEXES="com.android.runtime $BIONIC_APEXES" ;;
esac

# ART needs its boot class path and its timezone and ICU data, so pulling it in
# pulls in the apexes that carry them.
if [ "$BIONIC_ART" = 1 ]; then
	for need in com.android.art com.android.i18n com.android.conscrypt com.android.tzdata com.android.os.statsd; do
		case " $BIONIC_APEXES " in
			*" $need "*) ;;
			*) BIONIC_APEXES="$BIONIC_APEXES $need" ;;
		esac
	done
fi

# appimagetool, same pinned release and checksum quick-sharun uses
APPIMAGETOOL=${APPIMAGETOOL:-$BIONIC_CACHE/appimagetool}
APPIMAGETOOL_LINK=${APPIMAGETOOL_LINK:-https://github.com/pkgforge-dev/appimagetool/releases/download/0.7.1/appimagetool-full-$ARCH-linux}
case $ARCH in
	x86_64) APPIMAGETOOL_SHA=072f5650fd6bc480f33598cddb1ac96a4676f41bb3f38cdef88d381ab1916d10 ;;
	aarch64) APPIMAGETOOL_SHA=ebc46668f307d671e264e44f52812eaa7a2d44960166563933e0f2ff50ee03c6 ;;
	*) APPIMAGETOOL_SHA= ;;
esac

SANDBOX=$BIONIC_CACHE/$ARCH
IMAGE=$SANDBOX/apex

# ------------------------------------------------------------------ output ---
_echo() { printf '%s\n' "$*"; }
_step() { printf '\n==> %s\n' "$*"; }
_die() { printf 'bionic-sharun: %s\n' "$*" >&2; exit 1; }

_is_cmd() { command -v "$1" >/dev/null 2>&1; }

_fetch() {
	[ -s "$2" ] && return 0
	_echo "* downloading $1"
	mkdir -p "${2%/*}"
	curl -fL -sS --retry 3 --retry-delay 2 -o "$2.part" "$1" || _die "cannot download $1"
	mv "$2.part" "$2"
}

# ------------------------------------------------------------ helper tools ---
# The two helpers below are embedded so that this file is the only thing a
# project has to fetch. lpcarve reads an Android disk image; the C file is the
# interposer. Both are written out only when missing, so a project can override
# either by providing its own copy.

HELPERS=$BIONIC_CACHE/helpers
_write_lpcarve() {
	mkdir -p "$HELPERS"
	[ -s "$HELPERS/lpcarve.py" ] && return 0
	cat >"$HELPERS/lpcarve.py" <<'PYEOF'
#!/usr/bin/env python3
"""Carve one logical partition out of an Android emulator system.img.

An x86_64 emulator system.img (API 28 and later) is not a filesystem: it is a
whole GPT disk with a vbmeta partition and a super partition, and the real
partitions are logical ones living inside super under Android's liblp metadata.
Reading one of them means GPT -> liblp -> raw extent.

    ./lpcarve.py system.img system out.ext4
    ./lpcarve.py system.img -l
"""

import struct
import sys

SECTOR = 512
LP_GEOMETRY_MAGIC = 0x616C4467
LP_HEADER_MAGIC = 0x414C5030
GPT_MAGIC = b"EFI PART"


def le32(buf, off):
    return struct.unpack_from("<I", buf, off)[0]


def le64(buf, off):
    return struct.unpack_from("<Q", buf, off)[0]


def read_at(f, off, size):
    f.seek(off)
    data = f.read(size)
    if len(data) != size:
        raise SystemExit(f"short read at {off}: wanted {size}, got {len(data)}")
    return data


def gpt_partitions(f):
    header = read_at(f, SECTOR, 92)
    if not header.startswith(GPT_MAGIC):
        raise SystemExit("not a GPT disk image (no EFI PART at LBA 1)")
    entries_lba = le64(header, 72)
    count = le32(header, 80)
    entry_size = le32(header, 84)
    for i in range(min(count, 128)):
        entry = read_at(f, entries_lba * SECTOR + i * entry_size, entry_size)
        if not any(entry[:16]):
            continue
        name = entry[56:128].decode("utf-16-le", "replace").split("\0", 1)[0]
        yield name, le64(entry, 32), le64(entry, 40)


def lp_partitions(f, super_off):
    # The distance from the geometry to the metadata header has changed between
    # releases, so find both by their magic instead of trusting an offset.
    geometry_off = None
    for off in range(4096, 4096 + 65536, 4):
        if le32(read_at(f, super_off + off, 4), 0) == LP_GEOMETRY_MAGIC:
            geometry_off = off
            break
    if geometry_off is None:
        raise SystemExit("no liblp geometry header inside the super partition")

    geometry = read_at(f, super_off + geometry_off, 52)
    slot_size = le32(geometry, 40)

    header_off = None
    off = geometry_off + 52
    while off < 4096 + 65536:
        if le32(read_at(f, super_off + off, 4), 0) == LP_HEADER_MAGIC:
            header_off = off
            break
        off += 4
    if header_off is None:
        raise SystemExit(f"no liblp metadata header found (geometry at {geometry_off})")

    header = read_at(f, super_off + header_off, 128)
    tables = super_off + header_off + le32(header, 8)
    part_off, part_num, part_size = le32(header, 80), le32(header, 84), le32(header, 88)
    ext_off, ext_num, ext_size = le32(header, 92), le32(header, 96), le32(header, 100)

    extents = []
    for i in range(ext_num):
        entry = read_at(f, tables + ext_off + i * ext_size, ext_size)
        extents.append((le64(entry, 0), le64(entry, 12)))

    for i in range(part_num):
        entry = read_at(f, tables + part_off + i * part_size, part_size)
        name = entry[0:36].split(b"\0", 1)[0].decode()
        first = le32(entry, 40)
        num = le32(entry, 44)
        if num != 1:
            raise SystemExit(f"partition {name!r} has {num} extents; only 1 is supported")
        num_sectors, target_sector = extents[first]
        yield name, super_off + target_sector * SECTOR, num_sectors * SECTOR


def find_super(f):
    for name, first, last in gpt_partitions(f):
        if name == "super":
            return first * SECTOR
    raise SystemExit("no 'super' partition in the GPT")


def main(argv):
    if len(argv) < 3:
        sys.stderr.write("usage: lpcarve.py IMAGE {system|-l} [OUTFILE]\n")
        return 2

    path, want = argv[1], argv[2]
    with open(path, "rb") as f:
        super_off = find_super(f)
        parts = list(lp_partitions(f, super_off))
        if want == "-l":
            for name, off, size in parts:
                print(f"{name}\t{off}\t{size >> 20} MiB")
            return 0
        for name, off, size in parts:
            if name != want:
                continue
            if len(argv) < 4:
                raise SystemExit("an output filename is required")
            done = 0
            with open(argv[3], "wb") as out:
                while done < size:
                    chunk = read_at(f, off + done, min(8 << 20, size - done))
                    out.write(chunk)
                    done += len(chunk)
            print(f"{want}: {size >> 20} MiB written to {argv[3]}")
            return 0
    raise SystemExit(f"no logical partition named {want!r}")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PYEOF
}

_write_bionicfix() {
	mkdir -p "$HELPERS"
	[ -s "$HELPERS/bionicfix.c" ] && return 0
	cat >"$HELPERS/bionicfix.c" <<'CEOF'
/*
 * libbionicfix - the one thing device Android libraries cannot do off a device.
 *
 * libnativeloader preloads the entries of public.libraries.txt through
 * OpenSystemLibrary(), which lives in libnativebridge and only works when the
 * bionic linker exported a namespace:
 *
 *   android_namespace_t* ns = android_get_exported_namespace("system");
 *   if (ns == nullptr) ns = android_get_exported_namespace("default");
 *   LOG_ALWAYS_FATAL_IF(ns == nullptr, "Failed to get system namespace ...");
 *
 * The linker builds namespaces from an ld.config.txt at
 * /linkerconfig/ld.config.txt, a path compiled into it with no environment
 * override, which cannot exist on a desktop. The same function already has a
 * non-Android branch that is exactly what is needed:
 *
 *   #else
 *     return dlopen(path, flags);
 *
 * OpenSystemLibrary is extern "C" and the call is across a DSO boundary, so a
 * preloaded object defining the same symbol wins the lookup and the abort is
 * never reached. That is the whole fix: no namespace, no container, no chroot.
 *
 * A second interposition mirrors the log to stderr, because device binaries send
 * everything to /dev/socket/logdw and a normal user cannot create it.
 *
 * Built freestanding (-nostdlib): no libc, no sysroot, no NDK. Its only outside
 * symbols, dlopen and write, are provided by the bundled bionic at load time.
 */

extern void *dlopen(const char *filename, int flags);
extern long write(int fd, const void *buf, unsigned long count);

__attribute__((visibility("default"), used))
void *OpenSystemLibrary(const char *path, int flags) {
	return dlopen(path, flags);
}

static unsigned long bf_strlen(const char *s) {
	unsigned long n = 0;
	while (s[n]) n++;
	return n;
}

__attribute__((visibility("default"), used))
int __android_log_write(int prio, const char *tag, const char *text) {
	/* ANDROID_LOG_WARN is 5; drop INFO and DEBUG to keep output usable */
	if (prio < 5 || tag == 0 || text == 0) return 0;
	write(2, tag, bf_strlen(tag));
	write(2, ": ", 2);
	write(2, text, bf_strlen(text));
	write(2, "\n", 1);
	return 1;
}
CEOF
}

_build_interposer() {
	_write_bionicfix
	[ -s "$HELPERS/libbionicfix.so" ] && return 0
	_is_cmd cc || _die "cc is needed to build the interposer"
	_echo "* building libbionicfix.so"
	cc -shared -fPIC -nostdlib -fno-builtin -O2 \
		-o "$HELPERS/libbionicfix.so" "$HELPERS/bionicfix.c"
}

# ---------------------------------------------------------------- sources ----
# Everything below lands in a cache shared by every project using this script:
# the ~700 MB emulator image is downloaded and carved once per machine.
_populate_cache() {
	_write_lpcarve
	mkdir -p "$SANDBOX"

	# If every requested apex is already unpacked, nothing else is needed: this
	# also makes an offline build possible and lets a seeded cache be reused.
	missing=0
	for name in $BIONIC_APEXES; do
		[ -f "$IMAGE/$name/apex_manifest.pb" ] || missing=1
	done
	if [ $missing = 0 ]; then
		_echo "* using the sources already in $SANDBOX"
		return 0
	fi

	_is_cmd python3 || _is_cmd python || _die "python is needed to carve the system image"
	PY=$(command -v python3 || command -v python)
	_is_cmd debugfs || _die "debugfs (e2fsprogs) is needed to read the partitions"
	_is_cmd unzip || _die "unzip is needed to read the image and the apexes"

	_fetch "$BIONIC_SYSIMAGE_URL" "$BIONIC_CACHE/$(basename "$BIONIC_SYSIMAGE_URL")"
	ZIP=$BIONIC_CACHE/$(basename "$BIONIC_SYSIMAGE_URL")

	if [ ! -s "$SANDBOX/system.img" ]; then
		_echo "* extracting system.img"
		unzip -o -q "$ZIP" "*/system.img" -d "$SANDBOX"
		# unzip recreates the archive's own path, so flatten it
		if [ ! -s "$SANDBOX/system.img" ]; then
			found=$(find "$SANDBOX" -mindepth 2 -name system.img -print -quit)
			[ -n "$found" ] || _die "no system.img in $ZIP"
			mv "$found" "$SANDBOX/system.img"
		fi
		rm -rf "$SANDBOX/${ARCH:-x}" 2>/dev/null || true
	fi

	if [ ! -s "$SANDBOX/system.ext4" ]; then
		_echo "* carving the system logical partition"
		"$PY" "$HELPERS/lpcarve.py" "$SANDBOX/system.img" system "$SANDBOX/system.ext4"
	fi

	# Some images keep the tree under /system inside the partition, others at the
	# partition root, so probe rather than assume.
	if [ ! -s "$SANDBOX/.layout" ]; then
		if debugfs -R "dump /system/build.prop $SANDBOX/.probe" "$SANDBOX/system.ext4" >/dev/null 2>&1 &&
			[ -s "$SANDBOX/.probe" ]; then
			echo /system >"$SANDBOX/.layout"
		else
			echo / >"$SANDBOX/.layout"
		fi
		rm -f "$SANDBOX/.probe"
	fi
	PREF=$(cat "$SANDBOX/.layout")

	# debugfs recreates the last path component inside the target for some paths
	# and unpacks straight into it for others, so flatten either way.
	_rdump() {
		mkdir -p "$2"
		debugfs -R "rdump $1 $2" "$SANDBOX/system.ext4" >/dev/null 2>&1 || true
		base=${1##*/}
		if [ -d "$2/$base" ]; then
			cp -a "$2/$base"/. "$2"/ 2>/dev/null || true
			rm -rf "${2:?}/$base"
		fi
	}

	if [ ! -d "$SANDBOX/system/lib64" ]; then
		_echo "* reading $PREF from the system partition"
		_rdump "$PREF/lib64" "$SANDBOX/system/lib64"
		_rdump "$PREF/etc" "$SANDBOX/system/etc"
		_rdump "$PREF/apex" "$SANDBOX/system/apex"
	fi

	for name in $BIONIC_APEXES; do
		[ -f "$IMAGE/$name/apex_manifest.pb" ] && continue
		src=$SANDBOX/system/apex/$name.apex
		[ -s "$src" ] || src=$SANDBOX/system/apex/$name.capex
		[ -s "$src" ] || _die "no $name.apex or $name.capex in the image; is it in BIONIC_APEXES?"
		_echo "* unpacking apex $name"
		out=$IMAGE/$name
		tmp=$IMAGE/.tmp.$name
		rm -rf "$tmp" "$out"
		mkdir -p "$tmp" "$out"
		unzip -o -q "$src" -d "$tmp"
		# a compressed apex keeps the real one inside original_apex, and both
		# archives carry a META-INF, so merge instead of moving
		if [ -f "$tmp/original_apex" ]; then
			unzip -o -q "$tmp/original_apex" -d "$tmp/orig"
			cp -a "$tmp/orig"/. "$tmp"/
			rm -rf "$tmp/orig" "$tmp/original_apex"
		fi
		if [ -f "$tmp/apex_payload.img" ]; then
			debugfs -R "rdump / $out" "$tmp/apex_payload.img" >/dev/null 2>&1 || true
		else
			cp -a "$tmp"/. "$out"/
		fi
		rm -rf "$tmp"
	done
}

# Where a SONAME lives inside the cache. The bionic tree is not flat: libc sits
# in the runtime apex under lib64/bionic/, so search instead of guessing.
_find_lib() {
	for hit in "$IMAGE"/*/lib64/"$1" "$IMAGE"/*/lib64/*/"$1" \
		"$IMAGE"/*/lib/"$1" "$IMAGE"/*/lib/*/"$1" "$SANDBOX/system/lib64/$1"; do
		if [ -f "$hit" ]; then
			printf '%s\n' "$hit"
			return 0
		fi
	done
	return 1
}

# ------------------------------------------------------------------ deploy ---
_copy_tree_if_absent() {
	src=$1
	dst=$2
	[ -d "$src" ] || return 0
	mkdir -p "$dst"
	cp -a "$src"/. "$dst"/
}

# Iterate the DT_NEEDED closure of everything already deployed and pull whatever
# is still missing out of the cache. readelf only parses, so no bionic has to run
# during the build.
_resolve_closure() {
	_echo "* resolving the library closure"
	pass=0
	while [ $pass -lt 6 ]; do
		pass=$((pass + 1))
		changed=0
		needed=$(find "$ANDROID" "$APPDIR/bin" -type f \( -name '*.so' -o -perm -u+x \) \
			-exec readelf -d {} + 2>/dev/null |
			sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u)
		for lib in $needed; do
			[ -n "$(find "$ANDROID/lib64" -maxdepth 1 -name "$lib" -print -quit)" ] && continue
			if found=$(_find_lib "$lib"); then
				cp -a "$found" "$ANDROID/lib64/$lib"
				_echo "  + $lib"
				changed=1
			else
				_echo "  ! $lib is not in the image"
			fi
		done
		[ $changed = 1 ] || break
	done
}

_write_env() {
	_step "writing $APPDIR/.bionic-env"
	ENVFILE=$APPDIR/.bionic-env

	cat >"$ENVFILE" <<'EOF'
# Generated by bionic-sharun. Sourced by AppRun.
#
# Every path the payload cares about is an environment variable, which is why
# nothing has to sit at a compiled-in absolute location and no namespace, chroot
# or container is required.
BIONIC_HOME=${APPDIR:-$(cd "$(dirname "$0")" && pwd)}
ANDROID=$BIONIC_HOME/android
export ANDROID

# Anything the runtime writes goes beside the user's cache, never into the
# read-only AppImage mount.
BIONIC_DATA=${BIONIC_DATA:-${XDG_CACHE_HOME:-$HOME/.cache}/bionic-data}
mkdir -p "$BIONIC_DATA" 2>/dev/null || true
export ANDROID_DATA="$BIONIC_DATA"
export ANDROID_EXPAND="$BIONIC_DATA"
export ANDROID_ROOT="${ANDROID_ROOT:-$ANDROID/system}"
export SYSTEM_EXT_ROOT="${SYSTEM_EXT_ROOT:-$ANDROID/system}"
EOF

	if [ "$BIONIC_ART" = 1 ]; then
		cat >>"$ENVFILE" <<'EOF'
export ANDROID_ART_ROOT="$ANDROID/apex/com.android.art"
export ANDROID_I18N_ROOT="$ANDROID/apex/com.android.i18n"
export ANDROID_CONSCRYPT_ROOT="$ANDROID/apex/com.android.conscrypt"
export ANDROID_TZDATA_ROOT="$ANDROID/apex/com.android.tzdata"
export ART_APEX_DATA="$BIONIC_DATA/misc/apexdata/com.android.art"
mkdir -p "$ART_APEX_DATA/dalvik-cache" 2>/dev/null || true
# DEX2OATBOOTCLASSPATH has to stay a strict prefix of BOOTCLASSPATH: Android
# Runtime takes the first jar after the prefix as its mainline framework library.
export DEX2OATBOOTCLASSPATH="$ANDROID_ART_ROOT/javalib/core-oj.jar:$ANDROID_ART_ROOT/javalib/core-libart.jar"
export BOOTCLASSPATH="$DEX2OATBOOTCLASSPATH:$ANDROID_I18N_ROOT/javalib/core-icu4j.jar:$ANDROID_CONSCRYPT_ROOT/javalib/conscrypt.jar"
EOF
	fi

	# The library path is written last so every directory above already exists as
	# a variable; an unset one here is fatal under `set -u`.
	{
		printf 'LD_LIBRARY_PATH="$ANDROID/lib64"
'
		if [ "$BIONIC_ART" = 1 ]; then
			printf 'LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$ANDROID_ART_ROOT/lib64:$ANDROID_ROOT/lib64:$ANDROID_I18N_ROOT/lib64"
'
		fi
		printf 'export LD_LIBRARY_PATH
'
		if [ "$BIONIC_INTERPOSE" = 1 ]; then
			cat <<'EOF'
# Answers the namespace lookup inside OpenSystemLibrary with a plain dlopen, and
# mirrors log lines to stderr. This is the only reason no namespace is needed.
LD_PRELOAD="$ANDROID/lib64/libbionicfix.so"
export LD_PRELOAD
EOF
		fi
		if [ -n "${BIONIC_EXTRA_ENV:-}" ]; then
			printf '%s
' "$BIONIC_EXTRA_ENV"
		fi
	} >>"$ENVFILE"
}

_write_apprun() {
	[ -f "$APPDIR/AppRun" ] && return 0
	[ -n "${BIONIC_MAIN:-}" ] || return 0
	_step "writing $APPDIR/AppRun"
	{
		echo '#!/bin/sh'
		echo '# Generated by bionic-sharun.'
		echo 'set -eu'
		echo 'HERE=${APPDIR:-$(cd "$(dirname "$0")" && pwd)}'
		echo '. "$HERE/.bionic-env"'
		echo ''
		echo '# BIONIC_LIST=1 prints the linker view of the payload instead of'
		echo '# running it, which is the quickest way to see whether it is complete.'
		echo 'if [ "${BIONIC_LIST:-}" = 1 ]; then'
		printf '\texec "$ANDROID/bin/linker64" --list "$HERE/bin/%s"\n' "$BIONIC_MAIN"
		echo 'fi'
		echo ''
		echo '# The payload is loaded by the bundled bionic linker rather than by the'
		echo '# kernel, which is what makes PT_INTERP irrelevant and keeps the host'
		echo '# libc out of the picture entirely.'
		printf 'exec "$ANDROID/bin/linker64" "$HERE/bin/%s" %s"$@"\n' \
			"$BIONIC_MAIN" "${BIONIC_RUN_ARGS:+$BIONIC_RUN_ARGS }"
	} >"$APPDIR/AppRun"
	chmod +x "$APPDIR/AppRun"
}

_deploy() {
	_populate_cache

	ANDROID=$APPDIR/android
	# ANDROID_ROOT has to be a real directory: the runtime stats it before it
	# reads anything else, and public.libraries.txt lives under it.
	mkdir -p "$ANDROID/bin" "$ANDROID/lib64" "$APPDIR/bin" \
		"$ANDROID/system/lib64" "$ANDROID/system/etc"

	_step "deploying linker64"
	if [ ! -x "$ANDROID/bin/linker64" ]; then
		cp -a "$IMAGE/com.android.runtime/bin/linker64" "$ANDROID/bin/linker64" ||
			_die "no linker64 in the runtime apex"
	fi

	if [ "$BIONIC_INTERPOSE" = 1 ]; then
		_build_interposer
		cp -a "$HELPERS/libbionicfix.so" "$ANDROID/lib64/libbionicfix.so"
	fi

	# payload
	for bin in "$@"; do
		[ -e "$bin" ] || _die "no such file: $bin"
		_step "deploying $bin"
		cp -a "$bin" "$APPDIR/bin/"
		case $bin in
			*/lib*.so*) cp -a "$bin" "$ANDROID/lib64/" ;;
		esac
		[ -n "${BIONIC_MAIN:-}" ] || BIONIC_MAIN=${bin##*/}
	done

	for lib in $BIONIC_EXTRA_LIBS; do
		case $lib in
			/*) [ -f "$lib" ] && cp -a "$lib" "$ANDROID/lib64/" ;;
			*) if found=$(_find_lib "$lib"); then
					cp -a "$found" "$ANDROID/lib64/$lib"
				else
					_echo "  ! $lib is not in the image"
				fi
				;;
		esac
	done

	if [ "$BIONIC_ART" = 1 ]; then
		_step "deploying Android Runtime"
		_copy_tree_if_absent "$IMAGE/com.android.art" "$ANDROID/apex/com.android.art"
		_copy_tree_if_absent "$IMAGE/com.android.i18n" "$ANDROID/apex/com.android.i18n"
		_copy_tree_if_absent "$IMAGE/com.android.conscrypt" "$ANDROID/apex/com.android.conscrypt"
		_copy_tree_if_absent "$IMAGE/com.android.tzdata" "$ANDROID/apex/com.android.tzdata"
		_copy_tree_if_absent "$IMAGE/com.android.os.statsd" "$ANDROID/apex/com.android.os.statsd"
		# the art apex ships a compiler, tests and tools this does not need
		keep_only() {
			dir=$1
			shift
			[ -d "$dir" ] || return 0
			for entry in "$dir"/*; do
				[ -e "$entry" ] || continue
				base=${entry##*/}
				keep=0
				for name in "$@"; do
					[ "$base" = "$name" ] && keep=1
				done
				[ $keep = 1 ] || rm -rf "$entry"
			done
		}
		keep_only "$ANDROID/apex/com.android.art" bin lib64 etc javalib apex_manifest.pb
		keep_only "$ANDROID/apex/com.android.art/bin" dalvikvm64
		keep_only "$ANDROID/apex/com.android.art/etc" boot-image.prof classpaths sdkinfo.pb
		keep_only "$ANDROID/apex/com.android.art/javalib" core-oj.jar core-libart.jar
		keep_only "$ANDROID/apex/com.android.i18n" lib64 etc javalib apex_manifest.pb
		keep_only "$ANDROID/apex/com.android.i18n/lib64" libicu.so libicu_jni.so libicui18n.so libicuuc.so
		keep_only "$ANDROID/apex/com.android.i18n/javalib" core-icu4j.jar
		keep_only "$ANDROID/apex/com.android.conscrypt" javalib apex_manifest.pb
		keep_only "$ANDROID/apex/com.android.conscrypt/javalib" conscrypt.jar
		keep_only "$ANDROID/apex/com.android.tzdata" etc apex_manifest.pb
		keep_only "$ANDROID/apex/com.android.os.statsd" lib64 apex_manifest.pb
		BIONIC_MAIN=${BIONIC_MAIN:-dalvikvm64}
	fi

	# Libraries the payload dlopens instead of linking are invisible to the
	# closure walk, so they are named here.
	for lib in liblog.so libcutils.so libprocessgroup.so libselinux.so libcgrouprc.so \
		libpcre2.so libpackagelistparser.so libtombstoned_client.so libstatssocket.so \
		libbase.so libutils.so libhardware.so libz.so libziparchive.so \
		libartpalette-system.so libnativebridge.so libnativeloader.so libproperties.so; do
		[ -f "$ANDROID/lib64/$lib" ] && continue
		if found=$(_find_lib "$lib"); then
			cp -a "$found" "$ANDROID/lib64/$lib"
		fi
	done

	_resolve_closure

	# Android Runtime reads public.libraries.txt and gives up when it is missing,
	# then preloads every entry through the "system" namespace. libbionicfix turns
	# that into a plain dlopen, so only libraries that exist here may be listed.
	if [ "$BIONIC_ART" = 1 ]; then
		mkdir -p "$ANDROID/system/etc"
		cat >"$ANDROID/system/etc/public.libraries.txt" <<'EOF'
# Public libraries preloaded for Android Runtime. Only libraries that exist in
# this AppImage may be listed, and an empty file is not empty: the preload loop
# runs once with an empty soname and treats a null handle as fatal.
libc.so
EOF
		[ -f "$IMAGE/com.android.art/etc/boot-image.prof" ] &&
			cp -a "$IMAGE/com.android.art/etc/boot-image.prof" "$ANDROID/system/etc/" || true
	fi

	_write_env
	_write_apprun

	_step "deployed"
	_echo "  AppDir: $APPDIR ($(du -sh "$APPDIR" | cut -f1))"
	_echo "  main:   ${BIONIC_MAIN:-none}"
}

# --------------------------------------------------------------- packaging ---
_prepare_appdir() {
	_echo "------------------------------------------------------------"
	_echo "Making AppImage..."
	_echo "------------------------------------------------------------"

	[ -d "$APPDIR" ] || _die "no $APPDIR directory, run the deploy step first"
	[ -f "$APPDIR/AppRun" ] || _die "no $APPDIR/AppRun"
	chmod +x "$APPDIR/AppRun"

	DESKTOP_ENTRY=$(echo "$APPDIR"/*.desktop)
	if [ ! -f "$DESKTOP_ENTRY" ]; then
		[ -n "${DESKTOP:-}" ] || _die "no top level .desktop file in $APPDIR (set DESKTOP=)"
		case $DESKTOP in
			http*) _fetch "$DESKTOP" "$APPDIR/${DESKTOP##*/}" ;;
			*) cp -v "$DESKTOP" "$APPDIR" ;;
		esac
		DESKTOP_ENTRY=$(echo "$APPDIR"/*.desktop)
	fi
	# appimagetool wants exactly one, and DBusActivatable leads to broken apps
	# since no AppImage manager installs dbus services
	sed -i -e '/DBusActivatable=/d' "$DESKTOP_ENTRY"

	icon_name=$(awk -F= '/^Icon=/{print $2; exit}' "$DESKTOP_ENTRY")
	icon_name=${icon_name##*/}
	if [ ! -f "$APPDIR/.DirIcon" ]; then
		if [ -n "${ICON:-}" ]; then
			case $ICON in
				DUMMY) : >"$APPDIR/$icon_name.png" ;;
				http*) _fetch "$ICON" "$APPDIR/${ICON##*/}" ;;
				*) cp -v "$ICON" "$APPDIR" ;;
			esac
		else
			: >"$APPDIR/$icon_name.png"
		fi
		: >"$APPDIR/.DirIcon"
	fi

	if [ -f "$APPDIR/.env" ]; then
		LC_ALL=C awk '!seen[$0]++' "$APPDIR/.env" >"$APPDIR/.env.tmp"
		mv "$APPDIR/.env.tmp" "$APPDIR/.env"
	fi
}

_make_appimage() {
	_prepare_appdir

	if [ -z "${UPINFO:-}" ]; then
		if [ -n "${GITHUB_REPOSITORY:-}" ]; then
			UPINFO="gh-releases-zsync|${GITHUB_REPOSITORY%/*}|${GITHUB_REPOSITORY#*/}|latest|*$ARCH.AppImage.zsync"
			_echo "Guessed update information: $UPINFO"
		else
			_echo "No UPINFO set, the AppImage will not be updatable"
		fi
	fi

	if [ "${DEVEL_RELEASE:-0}" = 1 ]; then
		if ! grep -q '^Name=.*Nightly' "$DESKTOP_ENTRY"; then
			sed -i -e 's/^\(Name=.*\)$/\1 Nightly/' "$DESKTOP_ENTRY"
		fi
		[ -n "${UPINFO:-}" ] && UPINFO=$(echo "$UPINFO" | sed 's/|latest|/|nightly|/')
	fi

	mkdir -p "$OUTPATH"

	if [ ! -x "$APPIMAGETOOL" ]; then
		_echo "Downloading appimagetool from $APPIMAGETOOL_LINK"
		_fetch "$APPIMAGETOOL_LINK" "$APPIMAGETOOL"
		chmod +x "$APPIMAGETOOL"
		if [ -n "$APPIMAGETOOL_SHA" ]; then
			echo "$APPIMAGETOOL_SHA  $APPIMAGETOOL" | sha256sum -c - || _die "appimagetool checksum mismatch"
		fi
	fi

	export ARCH APPIMAGE_ARCH=$ARCH OUTPATH
	export UPINFO=${UPINFO:-}
	export SQUASHFS_METADATA_SIDECAR=${SQUASHFS_METADATA_SIDECAR:-1}
	export DEVEL_RELEASE=${DEVEL_RELEASE:-0}

	if ! "$APPIMAGETOOL" "$APPDIR" --output "$OUTPATH"; then
		_die "appimagetool failed"
	fi

	set -- "$OUTPATH"/*.AppImage
	[ -f "$1" ] || _die "no AppImage was produced"
	chmod +x "$1"
	_echo "------------------------------------------------------------"
	_echo "All done! AppImage at: $1"
	_echo "------------------------------------------------------------"
}

# ------------------------------------------------------------------- test ---
# Two things are worth checking and both are cheap: that every NEEDED entry
# resolves inside the payload, and that the payload starts without the loader
# complaining. A CLI that exits on its own is fine; a missing symbol is not.
_test() {
	[ $# -ge 1 ] || _die "--test needs an AppImage"
	APP=$1
	shift
	[ -x "$APP" ] || chmod +x "$APP"

	export ART_LIST=${ART_LIST:-1} BIONIC_LIST=${BIONIC_LIST:-1}

	_echo "------------------------------------------------------------"
	_echo "Testing '$APP'..."
	_echo "------------------------------------------------------------"

	LOG=$(mktemp)
	trap 'rm -f "$LOG"' EXIT
	if ! "$APP" "$@" >"$LOG" 2>&1; then
		status=$?
		case $status in
			0) ;;
			*) # exit codes are the payload's business, loader errors are not
				;;
		esac
	fi

	OUT=$(cat "$LOG")
	case $OUT in
		*'not found'*|*'symbol lookup error'*|*'error while loading shared libraries'*|*'CANNOT LINK EXECUTABLE'*)
			printf '%s\n' "$OUT" >&2
			_die "the payload does not resolve its own libraries"
			;;
	esac

	if [ -n "${TEST_EXPECT:-}" ]; then
		case $OUT in
			*"$TEST_EXPECT"*) ;;
			*)
				printf '%s\n' "$OUT" >&2
				_die "expected to see '$TEST_EXPECT' in the output"
				;;
		esac
	fi

	printf '%s\n' "$OUT" | tail -n 5
	_echo "------------------------------------------------------------"
	_echo "Test went OK."
	_echo "------------------------------------------------------------"
}

_help() {
	# the whole header comment, up to the first line of code
	awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"
}

# ------------------------------------------------------------------- main ---
case ${1:-} in
	-h|--help) _help; exit 0 ;;
	-V|--version) echo "bionic-sharun $VERSION_TEXT"; exit 0 ;;
	--make-appimage) shift; _make_appimage; exit 0 ;;
	--test) shift; _test "$@"; exit 0 ;;
	--sources) _populate_cache; _echo "sources are in $SANDBOX"; exit 0 ;;
esac

_deploy "$@"
