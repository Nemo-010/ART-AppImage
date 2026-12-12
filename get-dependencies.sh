#!/bin/sh
# Build dependencies for the ART AppImage.
#
# The deployment is not quick-sharun's -- the payload is a bionic-linked tree
# taken from a prebuilt Android system image, not a glibc closure for one host
# binary -- but the packaging is: the same pkgforge appimagetool, downloaded by
# make-appimage.sh. What is installed here is the small set of tools that read an
# Android disk image.
set -eu

ARCH=$(uname -m)

echo "Installing package dependencies..."
echo "---------------------------------------------------------------"
# e2fsprogs - debugfs, for the ext4 images inside the system partition
# unzip     - apexes are zip files
# python    - lpcarve.py and mkdex.py
# binutils  - readelf for the library closure
# gcc       - builds tools/bionicfix.c with -nostdlib
# curl      - the emulator image and appimagetool
#
# No squashfs, zstd or zsync tools: pkgforge's appimagetool is a single binary
# that brings mkdwarfs, uruntime and the SquashFS bits, and writes the .zsync
# itself.
pacman -Syu --noconfirm --needed \
	e2fsprogs unzip python binutils gcc curl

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
