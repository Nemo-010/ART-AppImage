#!/bin/sh
# Build an AppImage of Android Runtime that runs standalone .dex files on
# bionic libc -- no Android device, no framework, no host libc involved.
#
# Nothing is compiled from AOSP: the ART and bionic binaries come from a
# prebuilt emulator system image, which contains the same code that ships on
# devices. Only the boot image is generated, and that is one dex2oat run.
#
#   ./build.sh                     # full build into build/
#   WORK=/somewhere ./build.sh
set -eu

ARCH=${ARCH:-x86_64}
VERSION=${VERSION:-dev}
SYSIMG_URL=${SYSIMG_URL:-https://dl.google.com/android/repository/sys-img/android/x86_64-34_r04.zip}
URUNTIME_URL=${URUNTIME_URL:-https://github.com/VHSgunzo/uruntime/releases/download/v0.8.5/uruntime-appimage-squashfs-x86_64}
WORK=${WORK:-build}
# the bionic linker only accepts absolute paths when run as a loader
case $WORK in /*) ;; *) WORK=$(pwd)/$WORK ;; esac

# Libraries ART dlopens instead of linking, so the dynamic linker never reports
# them as DT_NEEDED. Anything missing here shows up as a "library ... not found"
# line from linker64, which is cheap to fix.
SYS_LIBS="liblog.so libcutils.so libprocessgroup.so libselinux.so libcgrouprc.so
libpcre2.so libpackagelistparser.so libtombstoned_client.so libstatssocket.so
libbase.so libutils.so libhardware.so libz.so libziparchive.so
libartpalette-system.so libnativebridge.so libnativeloader.so libproperties.so"

APEXES="com.android.runtime com.android.art com.android.conscrypt com.android.os.statsd\
 com.android.i18n com.android.tzdata"

DL=$WORK/dl
SYS=$WORK/system
APX=$WORK/apex
APPDIR=$WORK/AppDir
ANDROID=$APPDIR/android
BOOT=$WORK/boot

say() { printf '\n==> %s\n' "$*"; }
fetch() { [ -s "$2" ] || curl -fL --retry 3 --retry-delay 2 --progress-bar -o "$2" "$1"; }

mkdir -p "$DL" "$SYS" "$APX"

# ------------------------------------------------------------------ source --
say "fetching a prebuilt emulator system image"
fetch "$SYSIMG_URL" "$DL/sysimg.zip"
unzip -o -q "$DL/sysimg.zip" "x86_64/system.img" -d "$DL"

say "carving the system logical partition out of the GPT disk image"
if [ ! -s "$DL/x86_64/system.ext4" ]; then
	python3 tools/lpcarve.py "$DL/x86_64/system.img" -l
	python3 tools/lpcarve.py "$DL/x86_64/system.img" system "$DL/x86_64/system.ext4"
fi
IMG=$DL/x86_64/system.ext4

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

export LD_LIBRARY_PATH=$A/lib64:$R/lib64:$R/lib64/bionic:$SYS/lib64:$APX/com.android.os.statsd/lib64:$APX/com.android.i18n/lib64
# Every root ART and libcore read is an environment variable, so nothing has to
# live at a compiled-in absolute path. Written out in full because a missing one
# is a fatal error deep inside the runtime, and the messages do not say which.
export ANDROID_ROOT=$SYS
export SYSTEM_EXT_ROOT=$SYS
export ANDROID_DATA=$WORK/data
export ANDROID_EXPAND=$WORK/data
export ANDROID_ART_ROOT=$A
export ANDROID_I18N_ROOT=$APX/com.android.i18n
export ANDROID_CONSCRYPT_ROOT=$APX/com.android.conscrypt
export ANDROID_TZDATA_ROOT=$APX/com.android.tzdata
export ART_APEX_DATA=$WORK/data/misc/apexdata/com.android.art
# device order: core-oj, core-libart, core-icu4j, conscrypt. The prefix rule
# makes core-icu4j the "first mainline framework library", which only matters
# for naming a boot image extension.
export BOOTCLASSPATH=$A/javalib/core-oj.jar:$A/javalib/core-libart.jar:$APX/com.android.i18n/javalib/core-icu4j.jar:$CS/javalib/conscrypt.jar
export DEX2OATBOOTCLASSPATH=$A/javalib/core-oj.jar:$A/javalib/core-libart.jar
mkdir -p "$ANDROID_DATA"

# ART logs exclusively to /dev/socket/logdw, so without a logd every failure is
# silent. Keeping a stand-in around makes a broken build diagnosable.
LOGD_PID=
if [ "${ART_LOGD:-1}" = 1 ]; then
	mkdir -p "$WORK/logsock"
	python3 tools/fakelogd.py "$WORK/logsock/logdw" >>"$WORK/logd.txt" 2>&1 &
	LOGD_PID=$!
	trap '[ -n "$LOGD_PID" ] && kill $LOGD_PID 2>/dev/null || true' EXIT
fi

# -------------------------------------------------------------- boot image --
say "compiling the boot image with dex2oat"
if [ ! -s "$BOOT/x86_64/boot.art" ]; then
	rm -rf "$BOOT"
	mkdir -p "$BOOT/x86_64"
	"$R/bin/linker64" "$A/bin/dex2oat64" \
		--dex-file="$A/javalib/core-oj.jar" \
		--dex-file="$A/javalib/core-libart.jar" \
		--image="$BOOT/boot.art" \
		--oat-file="$BOOT/boot.oat" \
		--base=0x70000000 \
		--instruction-set=$ARCH \
		--runtime-arg -Xms64m --runtime-arg -Xmx512m \
		--compiler-filter=verify
	mv "$BOOT"/*.art "$BOOT"/*.oat "$BOOT"/*.vdex "$BOOT/x86_64/"
fi
ls -l "$BOOT/x86_64"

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
keep_only "$ANDROID/apex/com.android.conscrypt/javalib" conscrypt.jar
keep_only "$ANDROID/apex/com.android.conscrypt" javalib apex_manifest.pb
keep_only "$ANDROID/apex/com.android.os.statsd" lib64 apex_manifest.pb
# libjavacore loads libicu_jni.so, which lives in the i18n apex, and ART treats a
# failed LoadNativeLibrary as fatal
keep_only "$ANDROID/apex/com.android.i18n" lib64 etc javalib apex_manifest.pb
# libicu_jni.so registers JNI methods on com.android.icu.text.TimeZoneNamesNative,
# which lives in core-icu4j.jar and is part of the boot class path on a device
keep_only "$ANDROID/apex/com.android.i18n/javalib" core-icu4j.jar
keep_only "$ANDROID/apex/com.android.i18n/lib64" libicu.so libicu_jni.so libicui18n.so libicuuc.so
# libcore refuses to start without a timezone database
keep_only "$ANDROID/apex/com.android.tzdata" etc apex_manifest.pb

[ -f "$SYS/etc/boot-image.prof" ] && cp -a "$SYS/etc/boot-image.prof" "$ANDROID/system/etc/"

# public.libraries.txt has to exist, parse, and name at least one library that
# actually loads: an empty file still runs the preload loop once with an empty
# soname, because base::Split("", ":") yields a single empty string, and the
# loop treats a null handle as fatal. libc.so is already mapped, so it is the
# cheapest library to name -- nothing else in the device list exists here.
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

# Walk the DT_NEEDED closure of every bundled ELF and pull in whatever is still
# missing from the system partition. Guessing this list by hand means one CI run
# per forgotten library, and exactly which library ART misses is only visible
# through logd.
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

cp -a "$BOOT/x86_64" "$ANDROID/system/framework/"

say "building the bionic interposition shim"
# Freestanding on purpose: no libc, no sysroot, no NDK. The only outside symbol
# is dlopen, which the bionic libdl.so provides at load time.
cc -shared -fPIC -nostdlib -fno-builtin -O2 -o "$ANDROID/lib64/libbionicfix.so" tools/bionicfix.c
readelf -sW "$ANDROID/lib64/libbionicfix.so" | grep -w OpenSystemLibrary

cp tools/mkdex.py "$APPDIR/bin/"
python3 tools/mkdex.py "$APPDIR/bin/Hello.dex" "Hello from bionic ART" >/dev/null
cp tools/AppRun "$APPDIR/AppRun"
cp tools/art.desktop "$APPDIR/art.desktop"
chmod +x "$APPDIR/AppRun"

if [ -n "$LOGD_PID" ]; then
	sleep 1
	kill "$LOGD_PID" 2>/dev/null || true
	LOGD_PID=
	trap - EXIT
fi

say "AppDir is $(du -sh "$APPDIR" | cut -f1)"

# -------------------------------------------------------------- packaging ---
say "packaging with uruntime"
fetch "$URUNTIME_URL" "$DL/uruntime"
chmod +x "$DL/uruntime"
mksquashfs "$APPDIR" "$WORK/art.squashfs" -comp zstd -b 128K -noappend -no-progress \
	-root-owned -quiet >/dev/null
OUT=$(pwd)/ART-$VERSION-$ARCH.AppImage
cat "$DL/uruntime" "$WORK/art.squashfs" >"$OUT"
chmod +x "$OUT"
say "built $OUT ($(du -h "$OUT" | cut -f1))"
