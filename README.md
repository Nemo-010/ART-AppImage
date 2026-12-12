# ART AppImage

Android Runtime bundled with **bionic libc**, so a standalone `.dex` runs on any
Linux desktop. Not an APK runner: no framework, no zygote, no container, no
namespaces — ART used as a language runtime.

```sh
./ART-0.1-x86_64.AppImage Hello.dex Hello
# Hello from bionic ART
```

```sh
./ART-0.1-x86_64.AppImage -cp classes.jar com.example.Main arg1 arg2
```

This is the mirror image of a normal AppImage: instead of shipping glibc so that
one binary runs everywhere, it ships bionic so that *Android* binaries run on a
desktop. The host contributes a kernel and `/bin/sh` for `AppRun`; everything the
`.dex` touches comes from inside the AppImage.

## How it works without a container

Three separate device assumptions have to be undone, and none of them needs a
namespace, a chroot, `bwrap`, or a `pivot_root`:

**1. The kernel never has to understand bionic.** `dalvikvm64` is an ordinary
PIE ELF; its only Android-specific field is `PT_INTERP` (`/system/bin/linker64`),
and that field is not used when the binary is loaded *by* the linker rather than
by the kernel. `linker64` supports being run directly:

```
Usage: linker64 [--list] PROGRAM [ARGS-FOR-PROGRAM...]
```

so the whole launch is one `exec` of `linker64`, which honours `LD_LIBRARY_PATH`
and is perfectly happy with the AppImage mount as the library root.

**2. The compiled-in absolute paths are not actually required.**
`libartbase` reads every root from the environment — `ANDROID_ROOT`,
`SYSTEM_EXT_ROOT`, `ANDROID_DATA`, `ANDROID_EXPAND`, `ANDROID_ART_ROOT`,
`ANDROID_I18N_ROOT`, `ANDROID_CONSCRYPT_ROOT`, `ANDROID_TZDATA_ROOT`,
`ART_APEX_DATA` — so `/apex/...` and `/data/...` never have to exist. `AppRun`
sets all of them.

**3. One device-only function is interposed.** `libnativeloader.so` preloads the
entries of `public.libraries.txt` through `OpenSystemLibrary()`, which asks the
linker for an *exported namespace*:

```c
android_namespace_t* ns = android_get_exported_namespace("system");
if (ns == nullptr) ns = android_get_exported_namespace("default");
LOG_ALWAYS_FATAL_IF(ns == nullptr, "Failed to get system namespace for loading %s", path);
```

Namespaces come from an `ld.config.txt` at `/linkerconfig/ld.config.txt`, a path
compiled into the linker with no environment override, which cannot exist on a
desktop. But the same function has a non-Android branch that is exactly what is
needed:

```c
#else
  return dlopen(path, flags);
```

`OpenSystemLibrary` is `extern "C"` and the call is across a DSO boundary, so a
preloaded object that defines the same symbol wins the lookup and the abort is
never reached. [`tools/bionicfix.c`](tools/bionicfix.c) is that object, a
five-instruction `.so` built with `-nostdlib` — no libc, no sysroot, no NDK, one
undefined symbol (`dlopen`) that bionic resolves at load time.

bionic's sonames (`libc.so`, `libm.so`, `libdl.so`) also do not collide with
glibc's (`libc.so.6`, `libm.so.6`), so a bionic payload cannot cross-contaminate
a glibc one.

## Modes

`ART_MODE` selects how ART gets its boot class path:

| `ART_MODE` | What it does | Works |
| --- | --- | --- |
| `imageless` (default) | `-Xforcejitzygote`: no boot image, BCP jars verified at startup | yes |
| `int` | `imageless` plus `-Xint` | yes |
| `image` | `-Ximage:` the `boot.art` built at packaging time | no — see below |

`image` mode would start faster, but it makes ART dlopen the boot image OAT
through `art::GetSystemLinkerNamespace()`, i.e. the same missing exported
namespace. It is not worth a second interposition to save a verification pass, so
the payload ships `boot.art` for reference and does not use it.

`ART_LIST=1` prints the linker's dependency closure instead of running anything,
which is the fastest way to see whether the payload is complete.

## What is in the AppImage

Everything comes from a **prebuilt** Android emulator system image — the same
binaries that ship on devices. Nothing is compiled from AOSP, and the only
generated artifacts are the boot image (one `dex2oat` run) and the interposer.

| Path | Source |
| --- | --- |
| `android/apex/com.android.runtime` | `linker64`, bionic `libc`/`libm`/`libdl`, `libc++` |
| `android/apex/com.android.art` | `dalvikvm64`, `libart*`, `core-oj.jar`, `core-libart.jar` |
| `android/apex/com.android.i18n` | `libicu*.so`, `core-icu4j.jar` |
| `android/apex/com.android.conscrypt` | `conscrypt.jar` |
| `android/apex/com.android.tzdata` | the timezone database |
| `android/system/lib64` | `liblog`, `libbase`, `libutils`, … (dlopened, not linked) |
| `android/lib64/libbionicfix.so` | the interposer |
| `bin/mkdex.py` | builds a `.dex` with no JDK or `d8`, for testing |

## Build

```sh
sudo apt install e2fsprogs squashfs-tools zstd unzip python3 curl binutils
./build.sh          # -> ART-dev-x86_64.AppImage
./test.sh           # boots it against a freshly generated .dex
```

`build.sh` downloads a ~700 MB emulator image and needs about 4 GB of disk. It
carves the `system` logical partition out of the GPT disk image
(`tools/lpcarve.py`), unpacks the apexes, runs `dex2oat` once, computes the
`DT_NEEDED` closure of the whole payload and pulls in stragglers from the system
partition, builds the interposer, trims, and appends a squashfs to
[uruntime](https://github.com/VHSgunzo/uruntime).

CI does the same on every push and runs the boot check against a `.dex` and a
`.jar` generated in the same job, in both working modes. A payload that does not
actually execute code fails the workflow.

## Notes for anyone extending this

- Device ART logs only to `/dev/socket/logdw`, so every failure is a silent
  `SIGABRT`. [`tools/fakelogd.py`](tools/fakelogd.py) is a stand-in; the CI boot
  check starts one as root, which is how each of the errors below became visible.
- `DEX2OATBOOTCLASSPATH` must be a strict prefix of `BOOTCLASSPATH`; ART takes
  the first jar after the prefix as the "first mainline framework library".
- `public.libraries.txt` must exist, parse, and name a library that loads. An
  empty list is not empty: `base::Split("", ":")` yields one empty soname.
- ART's paths are `ANDROID_ROOT/framework/<isa>/boot.art` — `-Ximage:` gets the
  same `<isa>` insertion, so it also needs the subdirectory.
- `--compiler-filter=speed` needs well over 4 GB of RAM; `verify` needs about
  256 MB. The boot image here is built with `verify`.

### The `.dex` generator

`tools/mkdex.py` writes a 650-byte dex by hand, which turned into the smallest
available test of ART's verifier. Things it now gets right, each of which cost a
CI run to learn:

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
  runs interpreted. Adding `dex2oat64` back is a one-line change in `build.sh`
  and would let it AOT-compile on first run.
- x86_64 only for now. The same recipe works for arm64 with a different emulator
  image and `ARCH`.
- No GUI, no audio, no framework network stack: this is ART as a language
  runtime, used from a terminal.

## Not built with quick-sharun

`quick-sharun` deploys a *glibc* library closure for one binary. Here the payload
is a bionic-linked tree that has to stay exactly as AOSP built it, so the AppDir
is assembled directly and packaged with `uruntime` + `mksquashfs`. Nothing here
should be read as advice about quick-sharun packaging.
