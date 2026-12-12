<div align="center">

# ART-AppImage 🐧

[![GitHub Downloads](https://img.shields.io/github/downloads/Nemo-010/ART-AppImage/total?logo=github&label=GitHub%20Downloads)](https://github.com/Nemo-010/ART-AppImage/releases/latest)
[![CI Build Status](https://github.com/Nemo-010/ART-AppImage/actions/workflows/appimage.yml/badge.svg)](https://github.com/Nemo-010/ART-AppImage/releases/latest)
[![Latest Stable Release](https://img.shields.io/github/v/release/Nemo-010/ART-AppImage)](https://github.com/Nemo-010/ART-AppImage/releases/latest)

| Latest Stable Release | Upstream URL |
| :---: | :---: |
| [Click here](https://github.com/Nemo-010/ART-AppImage/releases/latest) | [Click here](https://android.googlesource.com/platform/art/) |

</div>

---

Android Runtime, bundled with the **bionic libc** it is built against, so a
standalone `.dex` runs on any Linux desktop:

```sh
./ART-0.1-anylinux-x86_64.AppImage Hello.dex Hello
# Hello from bionic ART
```

```sh
./ART-0.1-anylinux-x86_64.AppImage -cp classes.jar com.example.Main arg1 arg2
```

This is the mirror image of a normal AppImage: instead of shipping glibc so that
one binary runs everywhere, it ships bionic so that *Android* binaries run on a
desktop. Not an APK runner — no framework, no zygote, no `waydroid`, no
container, no namespaces. ART is used as a language runtime.

**It bundles everything and works on any Linux distro, including old and
musl-based ones**, because nothing from the host libc is involved: the host
contributes a kernel and `/bin/sh` for `AppRun`.

This AppImage doesn't require FUSE to run, thanks to [uruntime](https://github.com/VHSgunzo/uruntime).
Update information is embedded and a `.zsync` is published, so AppImageUpdate and
AppImage managers that check for updates can handle it.

---

# bionic-sharun

The repository is also the home of **`bionic-sharun.sh`**, the piece that makes
this repeatable: the counterpart of
[quick-sharun](https://github.com/pkgforge-dev/Anylinux-AppImages/blob/main/useful-tools/quick-sharun.sh)
for payloads built against **bionic** instead of glibc.

Both tools prepare an AppDir that pkgforge's
[appimagetool](https://github.com/pkgforge-dev/appimagetool) then packages, and
both are configured entirely by environment variables, so a project's
`make-appimage.sh` stays short. What differs is the deployment step:

| | quick-sharun | bionic-sharun |
| --- | --- | --- |
| payload | a glibc ELF for the host | a bionic ELF for Android |
| libraries | `ldd` closure from the host | closure from a prebuilt Android system image |
| loader | host `ld.so`, via [userland-execve](https://github.com/pkgforge-dev/userland-execve-rust) | the bundled bionic `linker64`, via `execve(2)` |
| `/proc/self/exe` | fixed by userland-execve | **still points at the loader** — see below |
| needs | nothing special | the one interposer below, and no container |

### Anylinux-sharun is not used, and that has a cost

[Anylinux-sharun](https://github.com/pkgforge-dev/Anylinux-sharun) is the
runtime behind `quick-sharun`'s deployment. It is not part of this AppImage and
cannot be, for one reason: **sharun is a static musl binary that execs the
glibc `ld.so` inside the AppDir.** A bionic payload has to be loaded by the
bionic linker instead, and sharun has no code path for that — a search of its
tree for `bionic`, `android`, `linker64` or `apex` finds nothing.

The FAQ's `/proc/self/exe` problem is real here, and it is not worked around.
Because `AppRun` does `execve(2)` on `linker64`, the kernel sets
`/proc/self/exe` (and `AT_EXECFN`) to `.../android/bin/linker64`, so any payload
that asks "what am I?" gets the loader. Measured on this project's own payload:

```
PAYLOAD: /proc/self/exe -> /tmp/fin/AppDir/android/bin/linker64
AT_EXECFN              -> /tmp/fin/AppDir/android/bin/linker64
```

On a device both would say `/apex/com.android.art/bin/dalvikvm64`. sharun fixes
exactly this for glibc by replacing `execve(2)` with
[userland-execve](https://github.com/pkgforge-dev/userland-execve-rust), which
lets it choose what the kernel reports.

It does not bite here yet, and that is luck rather than design: of the bundled
payload only bionic's own `libc.so` and `linker64` mention `/proc/self/exe` at
all, and neither Android Runtime nor `dalvikvm64` consults it or `AT_EXECFN`.
The things that break first on glibc payloads — window classes, self-relaunch,
resource lookup next to the executable — are GUI and APK concerns, which this
AppImage deliberately does not have.

**A bionic payload that does read `/proc/self/exe` will break**, and the same
two answers apply as for glibc: interpose the reader (a small
`readlink`/`getauxval` interposer over `libbionicfix.c` would do for most cases),
or bring in a userland `execve` equivalent. Neither is implemented; see the
Limits section. Anyone building a GUI bionic AppImage should expect to need it.

## Using it in a new project

Copy [TEMPLATE-AppImage](https://github.com/pkgforge-dev/TEMPLATE-AppImage) as
usual, then in `get-dependencies.sh` fetch the script:

```sh
curl -fL -o bionic-sharun.sh \
	https://raw.githubusercontent.com/Nemo-010/ART-AppImage/main/bionic-sharun.sh
chmod +x bionic-sharun.sh
```

and `make-appimage.sh` becomes about as short as the rest of the family:

```sh
#!/bin/sh
set -eu
ARCH=$(uname -m)
VERSION=$(cat ~/version)
export ARCH VERSION
export OUTPATH=./dist
export UPINFO="gh-releases-zsync|${GITHUB_REPOSITORY%/*}|${GITHUB_REPOSITORY#*/}|latest|*$ARCH.AppImage.zsync"
export ICON=DUMMY
export DESKTOP=./myapp.desktop

# which Android libraries the payload needs; the runtime apex is always included
export BIONIC_APEXES="com.android.runtime"

./bionic-sharun.sh ./path/to/your-bionic-binary

./bionic-sharun.sh --make-appimage
./bionic-sharun.sh --test ./dist/*.AppImage
```

That is a complete, working build: it downloads a prebuilt emulator image into a
shared cache (`$XDG_CACHE_HOME/bionic-sharun`, reused across projects and across
runs), unpacks the apexes, copies the payload, resolves its library closure,
writes the environment and an `AppRun`, and packages it.

For an ART-based project, add:

```sh
export BIONIC_ART=1                     # deploy Android Runtime and its boot class path
export BIONIC_APEXES="com.android.conscrypt com.android.os.statsd com.android.i18n com.android.tzdata"
export BIONIC_MAIN=dalvikvm64
```

and ship your own `AppRun` if the command line should look different — this repo
does exactly that.

## What it does, in order

1. **Sources.** Downloads an emulator system image (the binaries that ship on
   devices, so nothing is compiled from AOSP), finds the GPT `super` partition,
   carves the `system` logical partition out of it via liblp
   (the carver is embedded, so this file is all you need), and unpacks the
   requested apexes. All of it lands in the shared cache.
2. **Payload.** Copies your binaries to `AppDir/bin` and the bionic linker to
   `AppDir/android/bin/linker64`.
3. **Closure.** Walks the `DT_NEEDED` entries of everything deployed with
   `readelf` and copies whatever is missing out of the image, plus a short list
   of libraries Android binaries `dlopen` instead of linking. `readelf` only
   parses, so no Android code runs during the build.
4. **Interposer.** Builds `libbionicfix.so` (`-nostdlib`, no libc, no sysroot, no
   NDK) which is what removes the need for a container — see below.
5. **Environment.** Writes `AppDir/.bionic-env`, every export the payload needs.
   Your own `AppRun` can simply `. "$APPDIR/.bionic-env"`.
6. **Packaging** with `--make-appimage`: the same pinned pkgforge appimagetool
   and checksum quick-sharun uses, DWARFS, embedded update info, `.zsync`,
   `appinfo`, and `SQUASHFS_METADATA_SIDECAR=1`.

`--test` fails if any `NEEDED` library resolves to nothing, or if the payload
prints a loader error; `TEST_EXPECT="text"` additionally requires that text in
the output.

## Environment variables

| Variable | Meaning |
| --- | --- |
| `APPDIR` | AppDir to fill (`./AppDir`) |
| `ARCH` | target arch (`uname -m`; `x86_64` and `aarch64` have image defaults) |
| `BIONIC_APEXES` | apexes to take from the image; the runtime apex is always included |
| `BIONIC_ART=1` | deploy Android Runtime, its jars and its boot class path |
| `BIONIC_MAIN` | binary the generated `AppRun` starts |
| `BIONIC_EXTRA_LIBS` | extra sonames or paths from the image's `/system` |
| `BIONIC_EXTRA_ENV` | extra lines appended to `.bionic-env` |
| `BIONIC_INTERPOSE=0` | do not deploy or preload the interposer |
| `BIONIC_CACHE` | where sources and builders are cached |
| `BIONIC_DATA` | writable data directory baked into `.bionic-env` |
| `OUTPATH`, `UPINFO`, `VERSION`, `ICON`, `DESKTOP`, `DEVEL_RELEASE` | as in quick-sharun |

## How this works without a container

Three device assumptions have to be undone, and none of them needs a namespace,
a chroot, `bwrap` or a `pivot_root`:

**1. The kernel never has to understand bionic.** An Android binary is an
ordinary PIE ELF; its only Android-specific field is `PT_INTERP`
(`/system/bin/linker64`), and that field is unused when the binary is loaded *by*
the linker rather than by the kernel. `linker64` supports being run directly:

```
Usage: linker64 [--list] PROGRAM [ARGS-FOR-PROGRAM...]
```

so the launch is one `exec`, and `LD_LIBRARY_PATH` is honoured.

**2. The compiled-in absolute paths are not required.** ART's `libartbase` reads
every root from the environment — `ANDROID_ROOT`, `SYSTEM_EXT_ROOT`,
`ANDROID_DATA`, `ANDROID_EXPAND`, `ANDROID_ART_ROOT`, `ANDROID_I18N_ROOT`,
`ANDROID_CONSCRYPT_ROOT`, `ANDROID_TZDATA_ROOT`, `ART_APEX_DATA` — so `/apex` and
`/data` never have to exist. `.bionic-env` sets all of them.

**3. One device-only function is interposed.** `libnativeloader` preloads the
entries of `public.libraries.txt` through `OpenSystemLibrary()`, which asks the
linker for an exported namespace:

```c
android_namespace_t* ns = android_get_exported_namespace("system");
if (ns == nullptr) ns = android_get_exported_namespace("default");
LOG_ALWAYS_FATAL_IF(ns == nullptr, "Failed to get system namespace for loading %s", path);
```

Namespaces come from an `ld.config.txt` at `/linkerconfig/ld.config.txt`, a path
compiled into the linker with no environment override, which cannot exist on a
desktop. The same function already has a non-Android branch that is exactly what
is needed:

```c
#else
  return dlopen(path, flags);
```

`OpenSystemLibrary` is `extern "C"` and called across a DSO boundary, so a
preloaded object defining the same symbol wins the lookup and the abort is never
reached. Four instructions, built freestanding, and the container becomes
unnecessary.

bionic's sonames (`libc.so`, `libm.so`, `libdl.so`) also do not collide with
glibc's (`libc.so.6`, `libm.so.6`), so a bionic payload cannot cross-contaminate
a glibc one, and vice versa.

## Usage of this AppImage

| Variable | Meaning |
| --- | --- |
| `ART_MODE` | `imageless` (default) or `int`; both work |
| `ART_LIST=1` | print the linker's view of the payload instead of running it |
| `BIONIC_DATA` | where the writable dalvik-cache and data live |
| `APPIMAGE_DEBUG=1` | write a debug log for a bug report and print its path |

`ART_MODE=image` is refused with an explanation: it makes ART dlopen the boot
image OAT through the same missing exported namespace, so it cannot work off a
device. That is also why this build ships no boot image and does not run
`dex2oat`, which keeps the build free of its 4 GB memory requirement.

## Build

```sh
/bin/sh ./get-dependencies.sh      # pacman packages + warm the source cache
/bin/sh ./make-appimage.sh         # deploy, package, boot-check -> dist/
```

This repository's `make-appimage.sh` is 25 lines because everything is in
`bionic-sharun.sh`; it only says *what* to deploy (`BIONIC_ART=1`) and *how a
`.dex` is spelled on the command line* (its own `tools/AppRun`).

CI does the same on every push and runs the boot check against a `.dex` **and** a
`.jar` generated in the same job, in both working modes. A payload that does not
actually execute code fails the workflow.

## Notes for anyone extending this

- Device ART logs only to `/dev/socket/logdw`, so every failure is a silent
  `SIGABRT`. The interposer mirrors `WARN` and above to stderr;
  [`tools/fakelogd.py`](tools/fakelogd.py) is a stand-in logd when you need the
  full record.
- `DEX2OATBOOTCLASSPATH` must be a strict prefix of `BOOTCLASSPATH`; ART takes
  the first jar after the prefix as the "first mainline framework library".
- `public.libraries.txt` must exist, parse, and name a library that loads. An
  empty list is not empty: `base::Split("", ":")` yields one empty soname.
- ART looks for its image at `ANDROID_ROOT/framework/<isa>/boot.art` and applies
  the same `<isa>` insertion to `-Ximage:`, so that needs the subdirectory too.

### The `.dex` generator

[`tools/mkdex.py`](tools/mkdex.py) writes a 650-byte dex by hand, which turned
into the smallest available test of ART's verifier. Things it gets right, each of
which cost a CI run to learn:

- `invoke-virtual` is format 35c: the argument registers are nibbles `C..G` in
  the *second* code unit, receiver first.
- every id table is sorted by a different rule (strings by UTF-16 code point,
  type ids by their descriptor's string index, protos by return type then
  parameter list, fields and methods by class, name, then their own index).
- `field_id_item` is `(class, type, name)`, not `(class, name, type)`.
- `string_data_item` is 1-byte aligned and the verifier walks the section
  sequentially, so padding between strings desynchronises it.

## Limits

- **APKs are out of scope.** Android apps need the framework and ART's zygote,
  not just a libc; that is a different problem with a different answer
  (`bionic_translation` + `art_standalone`).
- Interpreted execution only: there is no `dex2oat` in the image.
- x86_64 only for this project; `bionic-sharun` also knows the arm64 image URL,
  but that path is untested.
- No GUI, no audio, no framework network stack: this is ART as a language
  runtime, used from a terminal.
- **`/proc/self/exe` points at the loader**, not the payload, because nothing
  replaces `execve(2)` the way Anylinux-sharun does for glibc. Harmless for ART
  (nothing in the payload reads it) and fatal for a payload that does. Fixing it
  means a `readlink`/`getauxval` interposer or a userland-execve equivalent.
- No icon of its own exists, so the build takes quick-sharun's `ICON=DUMMY` path:
  an empty placeholder named after the desktop entry's `Icon=` key, plus
  `.DirIcon`.
