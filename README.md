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
Update information is embedded in the AppImage and a `.zsync` is published, so
the AppImageUpdate family of tools and AppImage managers that check for updates
can handle it. There is no built-in update prompt.

### Packaged like every other Anylinux AppImage

Both halves are the pkgforge ones. The layout (`get-dependencies.sh`,
`make-appimage.sh`, `dist/`, the release workflow) is from
[TEMPLATE-AppImage](https://github.com/pkgforge-dev/TEMPLATE-AppImage), and the
packaging is `quick-sharun --make-appimage`'s: pkgforge's
[appimagetool](https://github.com/pkgforge-dev/appimagetool) 0.7.1, with the same
pinned checksum, turns the AppDir into a DWARFS AppImage, embeds the update
information, and writes the `.zsync` and the `appinfo` sidecar. The
`SQUASHFS_METADATA_SIDECAR` is on, and `DEVEL_RELEASE=1` produces a `Nightly`
build the same way.

What *is* different is the deployment step: `quick-sharun` collects the **glibc**
library closure of one host binary, and this payload is a bionic-linked tree that
has to stay exactly as AOSP built it, so the AppDir is assembled from the
emulator image instead. Nothing gets copied into it by hand — the apexes come
straight out of the system partition and the closure is computed with `readelf`.

---

## How it works without a container

Three device assumptions have to be undone, and none of them needs a namespace,
a chroot, `bwrap`, or a `pivot_root`:

**1. The kernel never has to understand bionic.** `dalvikvm64` is an ordinary PIE
ELF; its only Android-specific field is `PT_INTERP` (`/system/bin/linker64`), and
that field is not used when the binary is loaded *by* the linker rather than by
the kernel. `linker64` supports being run directly:

```
Usage: linker64 [--list] PROGRAM [ARGS-FOR-PROGRAM...]
```

so the whole launch is one `exec` of `linker64`, which honours `LD_LIBRARY_PATH`
and is happy with the AppImage mount as the library root.

**2. The compiled-in absolute paths are not actually required.** `libartbase`
reads every root from the environment — `ANDROID_ROOT`, `SYSTEM_EXT_ROOT`,
`ANDROID_DATA`, `ANDROID_EXPAND`, `ANDROID_ART_ROOT`, `ANDROID_I18N_ROOT`,
`ANDROID_CONSCRYPT_ROOT`, `ANDROID_TZDATA_ROOT`, `ART_APEX_DATA` — so `/apex/...`
and `/data/...` never have to exist. `AppRun` sets all of them.

**3. One device-only function is interposed.** `libnativeloader.so` preloads the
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

`OpenSystemLibrary` is `extern "C"` and the call is across a DSO boundary, so a
preloaded object defining the same symbol wins the lookup and the abort is never
reached. [`tools/bionicfix.c`](tools/bionicfix.c) is that object, built with
`-nostdlib` — no libc, no sysroot, no NDK, and two undefined symbols (`dlopen`,
`write`) that bionic resolves at load time. It also mirrors ART's WARN-and-above
log lines to stderr, because device ART logs only to `/dev/socket/logdw`.

bionic's sonames (`libc.so`, `libm.so`, `libdl.so`) do not collide with glibc's
(`libc.so.6`, `libm.so.6`), so a bionic payload cannot cross-contaminate a glibc
one, and vice versa.

## Usage

| Variable | Meaning |
| --- | --- |
| `ART_MODE` | `imageless` (default) or `int`; both work. `image` is unsupported — see below. |
| `ART_LIST=1` | print the linker's dependency closure instead of running anything |
| `ART_CACHE_DIR` | where the writable dalvik-cache goes (default `~/.cache/art-appimage`) |
| `APPIMAGE_DEBUG=1` | write a debug log for a bug report and print its path |

`--appimage-extract-and-run`, `--appimage-extract`, `--appimage-offset` and the
portable-directory options all come from uruntime.

### Why `image` mode is unsupported

It would start faster, but it makes ART dlopen the boot image OAT through
`art::GetSystemLinkerNamespace()`, i.e. the same missing exported namespace. It
is not worth a second interposition to save a verification pass, so the payload
ships `boot.art` for reference and starts imageless.

## What is in the AppImage

Everything comes from a **prebuilt** Android emulator system image — the same
binaries that ship on devices. Nothing is compiled from AOSP; the only generated
artifacts are the boot image (one `dex2oat` run) and the interposer.

| Path | Source |
| --- | --- |
| `android/apex/com.android.runtime` | `linker64`, bionic `libc`/`libm`/`libdl`, `libc++` |
| `android/apex/com.android.art` | `dalvikvm64`, `libart*`, `core-oj.jar`, `core-libart.jar` |
| `android/apex/com.android.i18n` | `libicu*.so`, `core-icu4j.jar` |
| `android/apex/com.android.conscrypt` | `conscrypt.jar` |
| `android/apex/com.android.tzdata` | the timezone database |
| `android/system/lib64` | `liblog`, `libbase`, `libutils`, … (dlopened, not linked) |
| `android/lib64/libbionicfix.so` | the interposer |
| `.DirIcon`, `utilities-terminal.png` | empty placeholders (see Limits) |
| `bin/mkdex.py` | builds a `.dex` with no JDK or `d8`, for testing |

## Build

```sh
/bin/sh ./get-dependencies.sh      # pacman packages + the interposer
/bin/sh ./make-appimage.sh         # -> dist/ART-<version>-<arch>.AppImage
```

`get-dependencies.sh` installs the tools that read an Android disk image
(`e2fsprogs`, `unzip`, `python`, `binutils`, `gcc`) and compiles
`tools/bionicfix.c`; appimagetool brings its own `mkdwarfs` and `uruntime`, so no
squashfs or zsync tools are needed. `make-appimage.sh` downloads a ~700 MB
emulator image and needs about 4 GB of disk: it carves the `system` logical
partition out of the GPT disk image (`tools/lpcarve.py`), unpacks the apexes,
runs `dex2oat` once, computes the `DT_NEEDED` closure of the whole payload and
pulls in stragglers from the system partition, trims, then hands the AppDir to
appimagetool.

CI does the same on every push and runs the boot check against a `.dex` **and** a
`.jar` generated in the same job, in both working modes. A payload that does not
actually execute code fails the workflow.

## Notes for anyone extending this

- Device ART logs only to `/dev/socket/logdw`, so every failure is a silent
  `SIGABRT`. [`tools/fakelogd.py`](tools/fakelogd.py) is a stand-in for it, and
  the interposer mirrors WARN and above to stderr; between them the errors are
  readable.
- `DEX2OATBOOTCLASSPATH` must be a strict prefix of `BOOTCLASSPATH`; ART takes
  the first jar after the prefix as the "first mainline framework library".
- `public.libraries.txt` must exist, parse, and name a library that loads. An
  empty list is not empty: `base::Split("", ":")` yields one empty soname.
- ART looks for its image at `ANDROID_ROOT/framework/<isa>/boot.art`, and applies
  the same `<isa>` insertion to `-Ximage:`, so that also needs the subdirectory.
- `--compiler-filter=speed` needs well over 4 GB of RAM; `verify` needs about
  256 MB. The boot image here is built with `verify`.

### The `.dex` generator

`tools/mkdex.py` writes a 650-byte dex by hand, which turned into the smallest
available test of ART's verifier. Things it gets right, each of which cost a CI
run to learn:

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
- Interpreted execution only: there is no `dex2oat` in the image, so a `.dex`
  runs interpreted. Adding `dex2oat64` back is a one-line change in
  `make-appimage.sh` and would let it AOT-compile on first run.
- x86_64 only. The recipe is arch-independent but the emulator image is not;
  `make-appimage.sh` has the `aarch64` slot ready and untested.
- No GUI, no audio, no framework network stack: this is ART as a language
  runtime, used from a terminal.
- No icon of its own exists. The build takes quick-sharun's `ICON=DUMMY` path,
  which writes an empty placeholder named after the desktop entry's `Icon=` key
  (`utilities-terminal`) plus `.DirIcon`; nothing is drawn. If there is ever a
  real icon, point `ICON=` at it in `make-appimage.sh`.
