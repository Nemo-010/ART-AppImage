#!/bin/sh

set -eu

ARCH=$(uname -m)
VERSION=$(cat .version)
export ARCH VERSION
export OUTPATH=./dist
export APPDIR=./AppDir
REPO=${GITHUB_REPOSITORY:-Nemo-010/ART-AppImage}
export UPINFO="gh-releases-zsync|${REPO%/*}|${REPO#*/}|latest|*$ARCH.AppImage.zsync"
export ICON=DUMMY   # no icon of its own; the empty file keeps menus from being blank
export DESKTOP=./tools/art.desktop

# Android Runtime, plus the apexes it reads its jars and data from
export BIONIC_ART=1
export BIONIC_APEXES="com.android.conscrypt com.android.os.statsd com.android.i18n com.android.tzdata"

# Deploy the runtime and its bionic libc into ./AppDir
./bionic-sharun.sh

# This project owns its entry point: the runtime is deployed above, but what a
# .dex looks like on the command line is ART-AppImage's business
install -m755 tools/AppRun ./AppDir/AppRun
install -m755 tools/mkdex.py tools/fakelogd.py ./AppDir/bin/
python3 tools/mkdex.py ./AppDir/bin/Hello.dex "Hello from bionic ART" >/dev/null

# Turn AppDir into AppImage, then boot it against a .dex and a .jar
./bionic-sharun.sh --make-appimage
./test.sh ./dist/*.AppImage
