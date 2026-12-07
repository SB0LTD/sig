# Android Target — Toolchain Contract and Build Recipe

How to compile Sig code for Android: target triples, the libc contract with
the NDK, required link flags, the ELF properties Android checks at load time,
and the known gaps. Parallel to `SBPF_SOLANA_TARGET.md` and
`SB0_ABI_TARGET.md`.

Scope: compiler/toolchain only. The app runtime, renderer, UI, packaging and
signing (no Java, no Gradle, no Google build tools) live in the Sig Android
SDK (`SB0LTD/androidsdk`), whose `sig-android` tool drives everything below.

Every statement here was checked on: the Pixel 8 emulator image (Android 17,
API 37, x86_64, 16 KB pages), a Pixel 6 (Android 17, arm64), and a Huawei
STK-L21 (Android 9, API 28, arm64).

---

## 1. Targets

| Android ABI   | Sig target                    | NDK sysroot triple        | Extra flags                    |
|---------------|-------------------------------|---------------------------|--------------------------------|
| `arm64-v8a`   | `aarch64-linux-android.<API>` | `aarch64-linux-android`   |                                |
| `x86_64`      | `x86_64-linux-android.<API>`  | `x86_64-linux-android`    |                                |
| `x86`         | `x86-linux-android.<API>`     | `i686-linux-android`      |                                |
| `armeabi-v7a` | `arm-linux-androideabi.<API>` | `arm-linux-androideabi`   | `-mcpu generic+v7a+neon`       |

- `<API>` is the minimum Android API level, e.g. `aarch64-linux-android.29`.
  **29 is the recommended minimum:** it is the first level with native ELF
  TLS (`threadlocal` works without emulation). 28 works for code that uses no
  thread-locals (tested on the API 28 phone).
- `armeabi-v7a` must build in **ARM mode, not Thumb**: std's inline assembly
  is not Thumb-2 clean. `-mcpu generic+v7a+neon` selects ARM mode with NEON
  (every armeabi-v7a device Google Play still serves has NEON).

## 2. libc: the NDK as a sysroot only

The NDK is used **only as a reference sysroot**: Bionic headers, the libc /
libm / liblog / libandroid stubs, and `crtbegin_so.o` / `crtend_so.o`. It never
compiles or links anything; every object is produced by `sig`.

Pass a libc paths file with `--libc FILE`:

```
include_dir=<sysroot>/usr/include
sys_include_dir=<sysroot>/usr/include/<triple>
crt_dir=<sysroot>/usr/lib/<triple>/<API>
msvc_lib_dir=
kernel32_lib_dir=
gcc_dir=<sysroot>/usr/lib/<triple>/<API>
```

`<sysroot>` is `<ndk>/toolchains/llvm/prebuilt/<host>/sysroot`; its contents
are the same for every host, so a Windows NDK works from WSL. Use forward
slashes in the file.

`gcc_dir` **must** be set (to `crt_dir`): the NDK keeps the crtbegin/crtend
objects there. An empty `gcc_dir` used to fail with the misleading error
"missing crt directory". `lib/std/sig/LibCInstallation.sig` now defaults
`gcc_dir` to `crt_dir` for Android and reports a distinct error; the matching
`src/Compilation.sig` change still needs a full LLVM build to be exercised.

## 3. Shared libraries (NativeActivity apps)

```
sig build-lib -dynamic -target aarch64-linux-android.29 -O ReleaseSafe \
    --libc libc-aarch64-29.txt -L <crt_dir> -z max-page-size=16384 \
    -lc -llog -landroid -lEGL -lGLESv3 \
    --name app -femit-bin=lib/arm64-v8a/libapp.so [-fstrip] app.sig
```

- `-z max-page-size=16384` is **required**: devices with 16 KB pages (and
  Google Play for apps targeting Android 15+) refuse libraries whose
  `PT_LOAD` segments are only 4 KB aligned.
- `-L <crt_dir>` lets the linker find the Bionic stub libraries.
- `-fstrip` shrinks ReleaseSafe libraries about tenfold; keep debug info for
  Debug builds.
- Modules: `--dep NAME` applies to the next `-M` module. To let dependency
  modules import each other, give every module a `--dep` on all the others:

  ```
  --dep sig_android --dep sig_render -Mapp=app.sig \
  --dep sig_render -Msig_android=runtime/runtime.sig \
  --dep sig_android -Msig_render=render/render.sig
  ```

What Android checks when loading the library (the SDK's `sig-android build`
verifies all four on every build):

1. every `PT_LOAD` aligned to 16 KB (or 64 KB);
2. `DT_NEEDED` lists only system libraries (`libc.so`, `libm.so`, `libdl.so`,
   `liblog.so`, `libandroid.so`, `libEGL.so`, `libGLESv3.so`, ...);
3. no text relocations (`DT_TEXTREL` / `DF_TEXTREL`);
4. the entry point is exported: `ANativeActivity_onCreate` as a global
   function in `.dynsym`.

Sig's output meets 2–4 by default; 1 needs the `-z` flag.

## 4. Executables

Command-line executables (e.g. test binaries pushed with `adb`) need
`-dynamic -z max-page-size=16384` too. Without `-dynamic` the result is
static-PIE-like and the 16 KB-page loader rejects it with a misleading
`DT_HASH` error.

## 5. Library support on Bionic

| Area | State |
|---|---|
| `std.c` on Bionic | works (threads, pipes, `ALooper`, `clock_gettime`, file I/O) |
| `lib/sig/os.sig` | works; `posix.Stat` layouts verified against the C headers for 12 Linux targets |
| ELF TLS | API 29+ |
| `@cImport` | removed from the language; declare NDK functions as `extern "c"` |
| `sig translate-c` on NDK headers | fails: Aro rejects Bionic's `_Nullable` in array parameters. Write declarations by hand (the SDK's `runtime/ndk.sig` covers ANativeActivity, ALooper, AInputQueue, AChoreographer, EGL) |
| JNI | works through the `JNIEnv` function table (no Java source needed) |

## 6. Drivers

- `tools/build-android.ps1` / `tools/build-android.sh` (this repo): Sig source
  to `<out>/lib/<abi>/lib<name>.so` for any set of ABIs; byte-identical
  output from both scripts. Useful for building a `.so` without the SDK.
- The SDK's `sig-android` (`cli/` in `SB0LTD/androidsdk`): the same compile
  step (byte-identical `.so`), plus the ELF checks above, manifest encoding,
  APK packing, signing (APK Signature Scheme v2), install, launch and log.

## 7. Open items

- `src/Compilation.sig` `gcc_dir` fix: compile-tested only with a full LLVM
  build (CI).
- `translate-c` support for Bionic headers (`_Nullable` in array params).
- A CI job in this repo that builds an Android `.so` and checks items 1–4 of
  §3 (the SDK's CI does this from the SDK side).
