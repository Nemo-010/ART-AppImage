#!/bin/sh
# Build the ART AppImage: Android Runtime on bionic libc, for .dex files.
#
# Nothing is compiled from AOSP. ART and bionic are taken from a prebuilt
# emulator system image -- the same binaries that ship on devices -- and the only
# generated artifacts are the boot image (one dex2oat run) and the five
# instruction interposer in tools/bionicfix.c.
#
# Packaging is the same as `quick-sharun --make-appimage`: pkgforge's
# appimagetool turns the AppDir into a DWARFS AppImage with embedded update
# information, a .zsync and an appinfo sidecar.
#
# See README.md for why running it needs no container: no namespace, no chroot,
# no bwrap, no pivot_root.
set -eu

ARCH=${ARCH:-$(uname -m)}
VERSION=${VERSION:-$(cat .version 2>/dev/null || echo 0.1)}
OUTPATH=${OUTPATH:-./dist}
DEVEL_RELEASE=${DEVEL_RELEASE:-0}
WORK=$(pwd)/build

case $ARCH in
	x86_64) SYSIMG=x86_64-34_r04.zip ;;
	# untested: needs the matching arm64 emulator image
	aarch64) SYSIMG=arm64-v8a-34_r02.zip ;;
	*) echo "unsupported ARCH: $ARCH" >&2; exit 1 ;;
esac

SYSIMG_URL=${SYSIMG_URL:-https://dl.google.com/android/repository/sys-img/android/$SYSIMG}
# appimagetool brings its own pinned uruntime, so there is nothing to fetch for
# the runtime here.
REPO=${GITHUB_REPOSITORY:-Nemo-010/ART-AppImage}
UPINFO="gh-releases-zsync|${REPO%/*}|${REPO#*/}|latest|*$ARCH.AppImage.zsync"

export ARCH VERSION

# Android libraries ART dlopens instead of linking, so the dynamic linker never
# reports them as DT_NEEDED.
SYS_LIBS="liblog.so libcutils.so libprocessgroup.so libselinux.so libcgrouprc.so
libpcre2.so libpackagelistparser.so libtombstoned_client.so libstatssocket.so
libbase.so libutils.so libhardware.so libz.so libziparchive.so
libartpalette-system.so libnativebridge.so libnativeloader.so libproperties.so"

APEXES="com.android.runtime com.android.art com.android.conscrypt com.android.os.statsd
com.android.i18n com.android.tzdata"

DL=$WORK/dl
SYS=$WORK/system
APX=$WORK/apex
APPDIR=$WORK/AppDir
ANDROID=$APPDIR/android
BOOT=$WORK/boot

say() { printf '\n==> %s\n' "$*"; }
fetch() { [ -s "$2" ] || curl -fL --retry 3 --retry-delay 2 -o "$2" "$1"; }

mkdir -p "$DL" "$SYS" "$APX"

# ------------------------------------------------------------------ source --
say "fetching a prebuilt emulator system image"
fetch "$SYSIMG_URL" "$DL/sysimg.zip"
unzip -o -q "$DL/sysimg.zip" "$ARCH/system.img" -d "$DL"

say "carving the system logical partition out of the GPT disk image"
if [ ! -s "$DL/$ARCH/system.ext4" ]; then
	python tools/lpcarve.py "$DL/$ARCH/system.img" -l
	python tools/lpcarve.py "$DL/$ARCH/system.img" system "$DL/$ARCH/system.ext4"
fi
IMG=$DL/$ARCH/system.ext4

say "reading the parts of the system partition we need"
# debugfs rdump sometimes recreates the last path component inside the target
# and sometimes unpacks straight into it, so flatten afterwards either way.
rdump() {
	mkdir -p "$2"
	debugfs -R "rdump $1 $2" "$IMG" >/dev/null 2>&1 || true
	base=$(basename "$1")
	if [ -d "$2/$base" ]; then
		cp -a "$2/$base"/. "$2"/ 2>/dev/null || true
		rm -rf "${2:?}/$base"
	fi
}

# Some images keep the tree in the partition root, others under /system.
PREF=
debugfs -R "dump /system/build.prop $WORK/.probe" "$IMG" >/dev/null 2>&1 || true
[ -s "$WORK/.probe" ] && PREF=/system
rm -f "$WORK/.probe"
say "system partition layout: /${PREF#/}"

rdump "$PREF/lib64" "$SYS/lib64"
rdump "$PREF/etc" "$SYS/etc"
rdump "$PREF/apex" "$SYS/apex"

# ------------------------------------------------------------ apex payloads --
unpack_apex() {
	name=$1
	out=$APX/$name
	[ -f "$out/apex_manifest.pb" ] && return 0
	src=$SYS/apex/$name.apex
	[ -s "$src" ] || src=$SYS/apex/$name.capex
	if [ ! -s "$src" ]; then
		echo "no $name.apex or $name.capex in the system partition" >&2
		ls "$SYS/apex" >&2
		exit 1
	fi

	say "unpacking $name"
	tmp=$APX/.tmp.$name
	rm -rf "$tmp" "$out"
	mkdir -p "$tmp" "$out"
	unzip -o -q "$src" -d "$tmp"
	# a compressed apex keeps the real one inside original_apex
	if [ -f "$tmp/original_apex" ]; then
		unzip -o -q "$tmp/original_apex" -d "$tmp/orig"
		# both archives carry a META-INF, so merge instead of moving
		cp -a "$tmp/orig"/. "$tmp"/
		rm -rf "$tmp/orig" "$tmp/original_apex"
	fi
	if [ -f "$tmp/apex_payload.img" ]; then
		debugfs -R "rdump / $out" "$tmp/apex_payload.img" >/dev/null 2>&1 || true
	else
		cp -a "$tmp"/. "$out"/
	fi
	rm -rf "$tmp"
}

for name in $APEXES; do
	unpack_apex "$name"
done

R=$APX/com.android.runtime
A=$APX/com.android.art
CS=$APX/com.android.conscrypt
I18N=$APX/com.android.i18n

# Every root ART and libcore read is an environment variable, which is why
# nothing has to live at a compiled-in absolute path. Written out in full
# because a missing one is fatal deep inside the runtime and the message does
# not say which.
export LD_LIBRARY_PATH=$A/lib64:$R/lib64:$R/lib64/bionic:$SYS/lib64:$APX/com.android.os.statsd/lib64:$I18N/lib64
export ANDROID_ROOT=$SYS
export SYSTEM_EXT_ROOT=$SYS
export ANDROID_DATA=$WORK/data
export ANDROID_EXPAND=$WORK/data
export ANDROID_ART_ROOT=$A
export ANDROID_I18N_ROOT=$I18N
export ANDROID_CONSCRYPT_ROOT=$CS
export ANDROID_TZDATA_ROOT=$APX/com.android.tzdata
export ART_APEX_DATA=$WORK/data/misc/apexdata/com.android.art
export BOOTCLASSPATH=$A/javalib/core-oj.jar:$A/javalib/core-libart.jar:$I18N/javalib/core-icu4j.jar:$CS/javalib/conscrypt.jar
export DEX2OATBOOTCLASSPATH=$A/javalib/core-oj.jar:$A/javalib/core-libart.jar
mkdir -p "$ART_APEX_DATA/dalvik-cache/$ARCH"

# -------------------------------------------------------------- boot image --
say "compiling the boot image with dex2oat"
if [ ! -s "$BOOT/$ARCH/boot.art" ]; then
	rm -rf "$BOOT"
	mkdir -p "$BOOT/$ARCH"
	"$R/bin/linker64" "$A/bin/dex2oat64" \
		--dex-file="$A/javalib/core-oj.jar" \
		--dex-file="$A/javalib/core-libart.jar" \
		--image="$BOOT/boot.art" \
		--oat-file="$BOOT/boot.oat" \
		--base=0x70000000 \
		--instruction-set=$ARCH \
		--runtime-arg -Xms64m --runtime-arg -Xmx512m \
		--compiler-filter=verify
	mv "$BOOT"/*.art "$BOOT"/*.oat "$BOOT"/*.vdex "$BOOT/$ARCH/"
fi
ls -l "$BOOT/$ARCH"

# ------------------------------------------------------------------ AppDir --
say "assembling the AppDir"
rm -rf "$APPDIR"
mkdir -p "$ANDROID/apex" "$ANDROID/system/etc" "$ANDROID/system/lib64" \
	"$ANDROID/system/framework" "$ANDROID/lib64" "$APPDIR/bin"

for name in $APEXES; do
	cp -a "$APX/$name" "$ANDROID/apex/$name"
done

# keep only what the runtime actually needs out of each apex
keep_only() {
	dir=$1
	shift
	for entry in "$dir"/*; do
		[ -e "$entry" ] || continue
		base=$(basename "$entry")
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
keep_only "$ANDROID/apex/com.android.conscrypt" javalib apex_manifest.pb
keep_only "$ANDROID/apex/com.android.conscrypt/javalib" conscrypt.jar
keep_only "$ANDROID/apex/com.android.os.statsd" lib64 apex_manifest.pb
# libjavacore loads libicu_jni.so, which lives in the i18n apex, and ART treats a
# failed LoadNativeLibrary as fatal. It registers JNI methods on
# com.android.icu.text.TimeZoneNamesNative, which is in core-icu4j.jar and is the
# third entry of BOOTCLASSPATH on a device.
keep_only "$ANDROID/apex/com.android.i18n" lib64 etc javalib apex_manifest.pb
keep_only "$ANDROID/apex/com.android.i18n/lib64" libicu.so libicu_jni.so libicui18n.so libicuuc.so
keep_only "$ANDROID/apex/com.android.i18n/javalib" core-icu4j.jar
# libcore refuses to start without a timezone database
keep_only "$ANDROID/apex/com.android.tzdata" etc apex_manifest.pb

[ -f "$SYS/etc/boot-image.prof" ] && cp -a "$SYS/etc/boot-image.prof" "$ANDROID/system/etc/"

# public.libraries.txt has to exist, parse, and name at least one library that
# actually loads: an empty file still runs the preload loop once with an empty
# soname, because base::Split("", ":") yields a single empty string, and the
# loop treats a null handle as fatal. libc.so is already mapped, so it is the
# cheapest library to name.
cat >"$ANDROID/system/etc/public.libraries.txt" <<'EOF'
# Public libraries preloaded for ART. libbionicfix turns the namespace lookup
# inside OpenSystemLibrary into a plain dlopen, so only libraries that exist in
# this AppImage may be listed here.
libc.so
EOF

for lib in $SYS_LIBS; do
	if [ -f "$SYS/lib64/$lib" ]; then
		cp -a "$SYS/lib64/$lib" "$ANDROID/system/lib64/"
	else
		echo "  ! $lib is not in the system partition"
	fi
done

cp -a "$BOOT/$ARCH" "$ANDROID/system/framework/"

# Walk the DT_NEEDED closure of every bundled ELF and pull in whatever is still
# missing from the system partition. Guessing this list by hand costs one CI run
# per forgotten library.
say "resolving the library closure"
pass=0
while [ $pass -lt 5 ]; do
	pass=$((pass + 1))
	changed=0
	needed=$(find "$ANDROID" -type f \( -name '*.so' -o -perm -u+x \) -exec \
		readelf -d {} + 2>/dev/null |
		sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u)
	for lib in $needed; do
		[ -n "$(find "$ANDROID" -type f -name "$lib" -print -quit)" ] && continue
		if [ -f "$SYS/lib64/$lib" ]; then
			cp -a "$SYS/lib64/$lib" "$ANDROID/system/lib64/$lib"
			echo "  + $lib"
			changed=1
		else
			echo "  ! $lib is not in the system partition"
		fi
	done
	[ $changed = 1 ] || break
done

say "deploying the bionic interposer"
cp -a tools/libbionicfix.so "$ANDROID/lib64/libbionicfix.so"

cp tools/AppRun "$APPDIR/AppRun"
cp tools/art.desktop "$APPDIR/art.desktop"
cp tools/fakelogd.py tools/mkdex.py "$APPDIR/bin/"
python3 "$APPDIR/bin/mkdex.py" "$APPDIR/bin/Hello.dex" "Hello from bionic ART" >/dev/null
chmod +x "$APPDIR/AppRun" "$APPDIR/bin/mkdex.py" "$APPDIR/bin/fakelogd.py"

# nightly builds are distinguishable in menus, like quick-sharun does for the
# rest of the Anylinux AppImages
if [ "$DEVEL_RELEASE" = 1 ]; then
	sed -i 's/^\(Name=.*\)$/\1 Nightly/' "$APPDIR/art.desktop"
	UPINFO=$(echo "$UPINFO" | sed 's/|latest|/|nightly|/')
fi

say "AppDir is $(du -sh "$APPDIR" | cut -f1)"

# -------------------------------------------------------------- packaging ---
# Packaged exactly the way `quick-sharun --make-appimage` does it: the AppDir is
# prepared to appimagetool's rules, then pkgforge's appimagetool builds the
# DWARFS image, embeds the update information, and writes the .zsync and the
# appinfo sidecar. Nothing here appends a squashfs by hand.
say "preparing the AppDir for appimagetool"

DESKTOP_ENTRY=$(echo "$APPDIR"/*.desktop)
if [ ! -f "$DESKTOP_ENTRY" ]; then
	echo "no top level .desktop file in $APPDIR" >&2
	exit 1
fi
# appimagetool wants exactly one, and DBusActivatable leads to broken apps since
# no AppImage manager installs dbus services
sed -i -e '/DBusActivatable=/d' "$DESKTOP_ENTRY"
chmod +x "$APPDIR/AppRun"

# No icon of this project's own exists, so this is quick-sharun's ICON=DUMMY path:
# an empty placeholder named after the desktop entry's Icon= key, plus .DirIcon.
# Nothing is drawn or invented here.
icon_name=$(awk -F'=' '/^Icon=/{print $2; exit}' "$DESKTOP_ENTRY")
icon_name=${icon_name##*/}
if [ -z "$icon_name" ]; then
	echo "the desktop entry has no Icon= key" >&2
	exit 1
fi
: >"$APPDIR/$icon_name.png"
: >"$APPDIR/.DirIcon"

# deduplicate the .env file, as quick-sharun does; harmless when there is none
if [ -f "$APPDIR/.env" ]; then
	LC_ALL=C awk '!seen[$0]++' "$APPDIR/.env" >"$APPDIR/.env.tmp"
	mv "$APPDIR/.env.tmp" "$APPDIR/.env"
fi

UPINFO=${UPINFO:-gh-releases-zsync|${REPO%/*}|${REPO#*/}|latest|*$ARCH.AppImage.zsync}
export UPINFO
say "update information: $UPINFO"

if [ "$DEVEL_RELEASE" = 1 ]; then
	if ! grep -q '^Name=.*Nightly' "$DESKTOP_ENTRY"; then
		sed -i -e 's/^\(Name=.*\)$/\1 Nightly/' "$DESKTOP_ENTRY"
	fi
	UPINFO=$(echo "$UPINFO" | sed 's/|latest|/|nightly|/')
	export UPINFO
fi

mkdir -p "$OUTPATH"

# The same pinned appimagetool, from the same release, with the same checksum
# quick-sharun uses. The -full build carries mkdwarfs, uruntime and the SquashFS
# tools, so nothing else has to be fetched.
APPIMAGETOOL=${APPIMAGETOOL:-$DL/appimagetool}
APPIMAGETOOL_LINK=${APPIMAGETOOL_LINK:-https://github.com/pkgforge-dev/appimagetool/releases/download/0.7.1/appimagetool-full-$ARCH-linux}
case $ARCH in
	x86_64) APPIMAGETOOL_SHA=072f5650fd6bc480f33598cddb1ac96a4676f41bb3f38cdef88d381ab1916d10 ;;
	aarch64) APPIMAGETOOL_SHA=ebc46668f307d671e264e44f52812eaa7a2d44960166563933e0f2ff50ee03c6 ;;
	riscv64) APPIMAGETOOL_SHA=31864d12cf189fd33ea62040f9313b06ea27f12f81aef1819dab92dd65473630 ;;
	ppc64) APPIMAGETOOL_SHA=ef277696276f8465420d49377ff33804cfbdcd53848a5bd1e93cfd62bc65997d ;;
	ppc64le) APPIMAGETOOL_SHA=a1f2739c8f14b9863f08bf85072222bf306c40fcb95ca1cc9a23c3676ccf1892 ;;
	loongarch64) APPIMAGETOOL_SHA=0c470f4c726bb0fa4524c41fbc889808c937482a80fa98624f5a49b1bc4132df ;;
	*) APPIMAGETOOL_SHA= ;;
esac

if [ ! -x "$APPIMAGETOOL" ]; then
	say "downloading appimagetool from $APPIMAGETOOL_LINK"
	fetch "$APPIMAGETOOL_LINK" "$APPIMAGETOOL"
	chmod +x "$APPIMAGETOOL"
	if [ -n "$APPIMAGETOOL_SHA" ]; then
		echo "$APPIMAGETOOL_SHA  $APPIMAGETOOL" | sha256sum -c -
	fi
fi

say "packaging with appimagetool"
export ARCH APPIMAGE_ARCH=$ARCH VERSION OUTPATH
# a fixed-size SquashFS metadata sidecar, so SquashFS-only thumbnailers and
# desktop integration tools work with a DWARFS AppImage
export SQUASHFS_METADATA_SIDECAR=1
export DEVEL_RELEASE

if ! "$APPIMAGETOOL" "$APPDIR" --output "$OUTPATH"; then
	echo "appimagetool failed" >&2
	exit 1
fi

set -- "$OUTPATH"/*.AppImage
if [ ! -f "$1" ]; then
	echo "no AppImage was produced" >&2
	exit 1
fi
chmod +x "$1"

# A payload that cannot run a .dex is not a build. The AppDir is checked before
# packaging and the finished AppImage after, because the two differ in what they
# see: the runtime's env, the mount point, and the read-only filesystem.
say "boot check"
ART_MODES=${ART_MODES:-imageless int} ./test.sh "$1"

say "All done! AppImage at: $1 ($(du -h "$1" | cut -f1))"
say "version $(awk -F= '/X-AppImage-Version/{print $2}' "$OUTPATH/appinfo")"
exit 0
