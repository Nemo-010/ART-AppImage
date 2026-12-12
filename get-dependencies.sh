#!/bin/sh

set -eu

ARCH=$(uname -m)

echo "Installing package dependencies..."
echo "---------------------------------------------------------------"
# e2fsprogs - debugfs, for the ext4 images inside the system partition
# unzip     - the emulator image and the apexes are zip files
# python    - bionic-sharun's image carver, and mkdex.py for the boot check
# binutils  - readelf, for the library closure
# gcc       - bionic-sharun builds its interposer with -nostdlib
# curl      - the emulator image and appimagetool
#
# No squashfs, zstd or zsync tools: pkgforge's appimagetool is a single binary
# that brings mkdwarfs, uruntime and the SquashFS bits, and writes the .zsync.
pacman -Syu --noconfirm --needed \
	e2fsprogs \
	unzip     \
	python    \
	binutils  \
	gcc       \
	curl

echo "Installing debloated packages..."
echo "---------------------------------------------------------------"
get-debloated-pkgs --add-common --prefer-nano

echo "Preparing bionic-sharun..."
echo "---------------------------------------------------------------"
# Fetch the Android sources now so a network problem is not mistaken for a build
# problem later. They go into bionic-sharun's own shared cache
# ($XDG_CACHE_HOME/bionic-sharun), which the build step then reuses without
# touching the network.
./bionic-sharun.sh --sources
