#!/bin/sh
# Build dependencies for the ART AppImage.
#
# This is not a quick-sharun deployment: the payload is a bionic-linked tree
# taken from a prebuilt Android system image, not a glibc closure for one host
# binary, so quick-sharun cannot assemble it. What is installed here is the
# small set of tools that read an Android disk image and append a squashfs.
set -eu

ARCH=$(uname -m)

echo "Installing package dependencies..."
echo "---------------------------------------------------------------"
# e2fsprogs   - debugfs, for the ext4 images inside the system partition
# squashfs-tools, zstd - the AppImage filesystem
# zsync       - .zsync for the update information, if available
# unzip       - apexes are zip files
# python      - lpcarve.py and mkdex.py
# binutils    - readelf for the library closure, objcopy-free .upd_info patching
# gcc         - builds tools/bionicfix.c with -nostdlib
pacman -Syu --noconfirm --needed \
	e2fsprogs squashfs-tools zstd zsync unzip python binutils gcc curl

echo "---------------------------------------------------------------"
echo "Building the bionic interposer..."
echo "---------------------------------------------------------------"
# Freestanding on purpose: no libc, no sysroot, no NDK, so it loads into a
# bionic process and into nothing else.
cc -shared -fPIC -nostdlib -fno-builtin -O2 \
	-o tools/libbionicfix.so tools/bionicfix.c
readelf -sW tools/libbionicfix.so | grep -w OpenSystemLibrary

echo "---------------------------------------------------------------"
echo "Done."
echo "---------------------------------------------------------------"
