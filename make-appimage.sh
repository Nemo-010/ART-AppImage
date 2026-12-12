#!/bin/sh
# Build the ART AppImage: Android Runtime on bionic libc, for .dex files.
#
# Nothing is compiled from AOSP. ART and bionic are taken from a prebuilt
# emulator system image -- the same binaries that ship on devices -- and the only
# generated artifacts are the boot image (one dex2oat run) and the five
# instruction interposer in tools/bionicfix.c.
#
# See README.md for why this needs no container: no namespace, no chroot, no
# bwrap, no pivot_root.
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
URUNTIME_URL=${URUNTIME_URL:-https://github.com/VHSgunzo/uruntime/releases/download/v0.8.5/uruntime-appimage-squashfs-$ARCH}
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
say "packaging with uruntime"
fetch "$URUNTIME_URL" "$DL/uruntime"
chmod +x "$DL/uruntime"

mkdir -p "$OUTPATH"
NAME=ART-$VERSION-$ARCH.AppImage
mksquashfs "$APPDIR" "$WORK/art.squashfs" -comp zstd -b 128K -noappend -no-progress \
	-root-owned -quiet >/dev/null
rm -f "$OUTPATH/$NAME"
cat "$DL/uruntime" "$WORK/art.squashfs" >"$OUTPATH/$NAME"

# The update information lives in the .upd_info section of the runtime, which is
# a reserved, fixed-size blob: writing into it does not move anything, so the
# AppImage stays byte-identical everywhere else.
if command -v readelf >/dev/null 2>&1; then
	read -r upd_off upd_size <<END
$(readelf -SW "$DL/uruntime" | awk '$2 == ".upd_info" { print "0x" $5, "0x" $6 }')
END
	if [ -n "${upd_off:-}" ] && [ -n "${upd_size:-}" ]; then
		dd if=/dev/zero of="$OUTPATH/$NAME" bs=1 seek=$((upd_off)) \
			count=$((upd_size)) conv=notrunc status=none
		printf '%s' "$UPINFO" | dd of="$OUTPATH/$NAME" bs=1 seek=$((upd_off)) \
			conv=notrunc status=none
		say "update information: $UPINFO"
	fi
fi
chmod +x "$OUTPATH/$NAME"

if command -v zsyncmake >/dev/null 2>&1; then
	say "making the zsync file"
	(cd "$OUTPATH" && zsyncmake -q -u "$NAME" -o "$NAME.zsync" "$NAME")
fi

# The AppDir is checked before it is packaged and the AppImage after; a payload
# that cannot run a .dex is not a build.
say "boot check"
ART_MODES=${ART_MODES:-imageless int} ./test.sh "$OUTPATH/$NAME"

cat >"$OUTPATH/appinfo" <<EOF
X-AppImage-Name=ART
X-AppImage-Version=$VERSION
EOF

say "All done! AppImage at: $OUTPATH/$NAME ($(du -h "$OUTPATH/$NAME" | cut -f1))"
exit 0
