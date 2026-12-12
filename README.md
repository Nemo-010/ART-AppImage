# ART AppImage

Android Runtime bundled with **bionic libc**, so a standalone `.dex` can be
executed on a normal Linux desktop. Not an APK runner: no framework, no zygote,
no host libc — ART used as a language runtime.

## Status: builds, does not boot yet

`build.sh` produces a 15 MB AppImage that contains real ART and real bionic, and
`dalvikvm64` gets as far as creating a runtime. It then stops, because ART is
built for a device and hits an assumption that cannot be satisfied from inside
an AppImage mount:

```
android::nativeloader::InitDefaultPublicLibraries
  -> OpenSystemLibrary() -> android_get_exported_namespace("default") == nullptr
     LOG_ALWAYS_FATAL("Failed to get system namespace for loading %s")
```

`OpenSystemLibrary()` only works when the linker has an **exported namespace**,
and the linker only creates namespaces from an `ld.config.txt` at
`/linkerconfig/ld.config.txt` — a path compiled into the binary, with no
environment override in production builds (`LD_CONFIG_FILE` exists only under
`USE_LD_CONFIG_FILE`). Without that file `init_default_namespace_no_config()`
creates the default namespace but never exports or names it.

Every way around it has the same shape, so pick one:

1. **Private root.** Launch through something that can synthesise `/apex`,
   `/system`, `/data`, `/dev/socket` and `/linkerconfig/ld.config.txt`: bundled
   `bwrap`, or a small static launcher doing `unshare(CLONE_NEWUSER |
   CLONE_NEWNS)` + tmpfs root + recursive binds + `pivot_root`. Needs
   unprivileged user namespaces on the target. This keeps the prebuilt
   binaries and is the shortest path.
2. **Patch ART**, the way
   [art_standalone](https://gitlab.com/android_translation_layer/art_standalone)
   does. Costs an AOSP/ART build, which the emulator image was chosen to avoid.

Everything below is what already works and what was learned getting there.

```sh
./ART-0.1-x86_64.AppImage Hello.dex Hello   # once the above is solved
```

This is the mirror image of a normal AppImage: instead of shipping glibc so that
one binary runs everywhere, it ships bionic so that *Android* binaries run on a
normal desktop. The host contributes a kernel and a `/bin/sh` for `AppRun`;
everything the `.dex` touches comes from inside the AppImage.

## Why bionic, and why it is not hard

The kernel never learns that these are Android binaries. `dalvikvm64` is an
ordinary PIE ELF whose only Android-specific field is `PT_INTERP`
(`/system/bin/linker64`), and that field is unused when the binary is loaded *by*
the linker rather than by the kernel. `linker64` supports being run directly:

```
Usage: linker64 [--list] PROGRAM [ARGS-FOR-PROGRAM...]
```

so the whole mechanism is one `exec`:

```
linker64 dalvikvm64 -Ximage:.../boot.art <your .dex arguments>
```

`linker64` honours `LD_LIBRARY_PATH`, `BOOTCLASSPATH` and friends, and the
absolute paths it needs (`/apex/com.android.art`, `/data/...`) are only consulted
through environment variables it reads (`ANDROID_ROOT`, `ANDROID_DATA`,
`ANDROID_ART_ROOT`). So no chroot, no `bwrap`, no mount namespace is required —
which is why this can be a plain AppImage that runs as an ordinary user.

bionic's sonames (`libc.so`, `libm.so`, `libdl.so`) do not collide with glibc's
(`libc.so.6`, `libm.so.6`), so a bionic payload next to a glibc one cannot
cross-contaminate either.

## What is in the AppImage

Everything comes from a **prebuilt** Android emulator system image — the same
binaries that ship on devices. Nothing is compiled from AOSP; the one generated
artifact is the boot image, from a single `dex2oat` run at build time.

| Path | Source |
| --- | --- |
| `android/apex/com.android.runtime` | `linker64`, bionic `libc/libm/libdl`, `libc++` |
| `android/apex/com.android.art` | `dalvikvm64`, `libart*`, `core-oj.jar`, `core-libart.jar` |
| `android/apex/com.android.conscrypt` | `conscrypt.jar` (mainline boot class path) |
| `android/system/framework/x86_64` | `boot.art` / `boot.oat` / `boot.vdex`, made by `dex2oat` |
| `bin/mkdex.py` | builds a `.dex` without a JDK or `d8`, for testing |

## Build

```sh
sudo apt install e2fsprogs squashfs-tools zstd unzip python3 curl
./build.sh          # -> ART-dev-x86_64.AppImage
./test.sh ART-dev-x86_64.AppImage
```

`build.sh` downloads a ~700 MB emulator image and needs about 4 GB of disk. It
carves the `system` logical partition out of the GPT disk image
(`tools/lpcarve.py`), unpacks the apexes, runs `dex2oat` for the boot image,
trims the payload to what ART actually needs, and appends a squashfs to
[uruntime](https://github.com/VHSgunzo/uruntime).

CI does the same thing on every push and tries to boot the result against a
freshly generated `.dex` in three different ART modes. The boot check is marked
`continue-on-error` while the namespace problem above is open: it reports what
failed, publishes the artifact either way, and does not block the build.

## Notes for anyone extending this

- `DEX2OATBOOTCLASSPATH` must be a strict prefix of `BOOTCLASSPATH`. ART takes
  the first jar after the prefix as the "first mainline framework library" and
  fails with `No mainline framework library found` — and then
  `Check failed: !location.empty()` — if the two are equal.
- ART wants its image at `<ANDROID_ROOT>/framework/<isa>/boot.art`;
  `-Ximage:...` gets the same `<isa>` insertion applied, so pointing it at
  `framework/boot.art` resolves to `framework/x86_64/boot.art`.
- Device builds log only to `/dev/socket/logdw`. Without a logd every failure is
  a silent `SIGABRT`; `tools/fakelogd.py` is a stand-in for it, and it is how the
  two problems above were found.
- ART wants a writable dalvik-cache, so `AppRun` points `ANDROID_DATA` at
  `${XDG_CACHE_HOME:-~/.cache}/art-appimage`, not at the read-only mount.

## Limits

- **APKs are out of scope.** Android apps need the framework and ART's zygote,
  not just a libc; that is a different problem with a different answer
  (`bionic_translation` + `art_standalone`).
- Interpreter only (`--compiler-filter=verify` at build time). There is no
  `dex2oat` in the image, so a `.dex` runs interpreted. Adding `dex2oat64` back
  is a one-line change if AOT speed matters more than size.
- x86_64 only for now. The same recipe works for arm64 with a different emulator
  image and `ARCH`.
- No GUI, no audio, no framework network stack: this is ART as a language
  runtime, used from a terminal.

## Not built with quick-sharun

`quick-sharun` deploys a *glibc* library closure for one binary. Here the payload
is a bionic-linked tree that has to stay exactly as AOSP built it, so the AppDir
is assembled directly and packaged with `uruntime` + `mksquashfs`. Nothing in
this repository should be read as advice about quick-sharun packaging.
