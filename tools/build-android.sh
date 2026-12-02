#!/usr/bin/env bash
# build-android.sh — Build an Android native library (.so) from Sig source.
#
# Bash mirror of tools/build-android.ps1 (same sig command line). The Android
# NDK is used only as a sysroot reference (Bionic headers, libc stubs,
# crtbegin/crtend objects); every object is produced by `sig`.
#
# Usage:
#   tools/build-android.sh --entry app.sig
#   tools/build-android.sh --entry app.sig --name game --abi arm64-v8a --lib EGL,GLESv3
#
# Output layout (ready to drop into an APK):
#   <out-dir>/lib/<abi>/lib<name>.so
#
# Options (defaults in brackets):
#   --entry PATH       Root .sig module (required).
#   --name NAME        Library name -> lib<NAME>.so [app]
#   --out-dir DIR      Output root [zig-out/android]
#   --abi LIST         Comma-separated ABIs [arm64-v8a,x86_64]
#                      Supported: arm64-v8a, x86_64, x86, armeabi-v7a
#   --api N            Minimum Android API level [29]
#   --optimize MODE    Debug|ReleaseSafe|ReleaseFast|ReleaseSmall [ReleaseSmall]
#   --lib LIST         Extra NDK system libs, e.g. EGL,GLESv3 (always: c,log,android)
#   --ndk DIR          NDK root [$ANDROID_NDK_HOME, $ANDROID_NDK_ROOT, newest in $ANDROID_HOME/ndk]
#   --sig PATH         sig compiler [$SIG_COMPILER, else sig on PATH]
#   --dep NAME=PATH    Module the entry can @import (repeatable)
#   --strip            Strip debug info and symbols (-fstrip)

set -euo pipefail

fail() { echo "error: $*" >&2; exit 1; }

entry="" name="app" out_dir="zig-out/android" abis="arm64-v8a,x86_64" api=29
optimize="ReleaseSmall" extra_libs="" ndk="" sig="" deps=() strip=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --entry)    entry="$2"; shift 2 ;;
        --name)     name="$2"; shift 2 ;;
        --out-dir)  out_dir="$2"; shift 2 ;;
        --abi)      abis="$2"; shift 2 ;;
        --api)      api="$2"; shift 2 ;;
        --optimize) optimize="$2"; shift 2 ;;
        --lib)      extra_libs="$2"; shift 2 ;;
        --ndk)      ndk="$2"; shift 2 ;;
        --sig)      sig="$2"; shift 2 ;;
        --dep)      deps+=("$2"); shift 2 ;;
        --strip)    strip=1; shift ;;
        -h|--help)  sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          fail "unknown argument: $1 (see --help)" ;;
    esac
done

[[ -n "$entry" ]] || fail "--entry is required"
[[ -f "$entry" ]] || fail "entry source not found: $entry"
case "$optimize" in Debug|ReleaseSafe|ReleaseFast|ReleaseSmall) ;; *) fail "bad --optimize: $optimize" ;; esac

# ── Locate sig ───────────────────────────────────────────────────────────────
if [[ -z "$sig" ]]; then
    if [[ -n "${SIG_COMPILER:-}" ]]; then sig="$SIG_COMPILER"
    elif command -v sig >/dev/null 2>&1; then sig="sig"
    else fail "sig compiler not found. Put it on PATH or set SIG_COMPILER / --sig."
    fi
fi

# ── Locate the NDK ───────────────────────────────────────────────────────────
if [[ -z "$ndk" ]]; then
    if [[ -n "${ANDROID_NDK_HOME:-}" ]]; then ndk="$ANDROID_NDK_HOME"
    elif [[ -n "${ANDROID_NDK_ROOT:-}" ]]; then ndk="$ANDROID_NDK_ROOT"
    else
        sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
        if [[ -n "$sdk" && -d "$sdk/ndk" ]]; then
            ndk="$(ls -1d "$sdk"/ndk/*/ 2>/dev/null | sort -V | tail -n 1)"
            ndk="${ndk%/}"
        fi
    fi
fi
[[ -n "$ndk" && -d "$ndk" ]] || fail "Android NDK not found. Set ANDROID_NDK_HOME or pass --ndk."

case "$(uname -s)" in
    Linux*)               host_tag="linux-x86_64" ;;
    Darwin*)              host_tag="darwin-x86_64" ;;
    MINGW*|MSYS*|CYGWIN*) host_tag="windows-x86_64" ;;
    *)                    fail "unsupported host: $(uname -s)" ;;
esac
prebuilt="$ndk/toolchains/llvm/prebuilt/$host_tag"
sysroot="$prebuilt/sysroot"
[[ -d "$sysroot" ]] || fail "NDK sysroot not found at $sysroot (is this an r19+ NDK?)"

readelf=""
for candidate in "$prebuilt/bin/llvm-readelf" "$prebuilt/bin/llvm-readelf.exe"; do
    [[ -x "$candidate" ]] && readelf="$candidate" && break
done

# Paths written into the libc file are read by sig itself, so on Windows hosts
# they must be native (C:/...) rather than MSYS (/c/...) paths.
native_path() {
    if [[ "$host_tag" == windows-* ]] && command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

abi_target() {
    case "$1" in
        arm64-v8a)   echo "aarch64-linux-android aarch64-linux-android" ;;
        x86_64)      echo "x86_64-linux-android x86_64-linux-android" ;;
        x86)         echo "x86-linux-android i686-linux-android" ;;
        armeabi-v7a) echo "arm-linux-androideabi arm-linux-androideabi" ;;
        *)           return 1 ;;
    esac
}

links=(c log android)
IFS=',' read -r -a more <<< "$extra_libs"
for l in "${more[@]}"; do
    [[ -z "$l" ]] && continue
    [[ " ${links[*]} " == *" $l "* ]] || links+=("$l")
done

libc_dir="$out_dir/.libc"
mkdir -p "$libc_dir"

echo "Building Android library lib$name.so"
echo "  compiler: $sig"
echo "  ndk:      $ndk"
echo "  entry:    $entry"
echo "  api:      $api   optimize: $optimize"
echo "  libs:     ${links[*]}"
echo

IFS=',' read -r -a abi_list <<< "$abis"
built=0
for abi in "${abi_list[@]}"; do
    read -r target triple < <(abi_target "$abi") || fail "unsupported ABI '$abi' (supported: arm64-v8a, x86_64, x86, armeabi-v7a)"

    crt_dir="$sysroot/usr/lib/$triple/$api"
    [[ -f "$crt_dir/crtbegin_so.o" ]] || fail "NDK has no API $api libraries for $triple: $crt_dir"

    # gcc_dir points at crt_dir: the NDK keeps crtbegin_so.o / crtend_so.o there.
    libc_file="$libc_dir/$triple-$api.txt"
    cat > "$libc_file" <<EOF
include_dir=$(native_path "$sysroot/usr/include")
sys_include_dir=$(native_path "$sysroot/usr/include/$triple")
crt_dir=$(native_path "$crt_dir")
msvc_lib_dir=
kernel32_lib_dir=
gcc_dir=$(native_path "$crt_dir")
EOF

    abi_out="$out_dir/lib/$abi"
    mkdir -p "$abi_out"
    so_path="$abi_out/lib$name.so"

    args=(build-lib -dynamic -target "$target.$api")
    # ARM (not Thumb) mode: std inline asm is not Thumb-2 clean.
    [[ "$abi" == "armeabi-v7a" ]] && args+=(-mcpu generic+v7a+neon)
    args+=(-O "$optimize" --libc "$libc_file" -L "$crt_dir" -z max-page-size=16384
           --name "$name" "-femit-bin=$so_path")
    [[ $strip -eq 1 ]] && args+=(-fstrip)
    for l in "${links[@]}"; do args+=("-l$l"); done

    # Module wiring: `--dep` flags apply to the next -M module. The root sees
    # every dependency, and every dependency sees all the others, so
    # dependency modules can import each other (e.g. sig_ui -> sig_render).
    if [[ ${#deps[@]} -gt 0 ]]; then
        names=()
        for d in "${deps[@]}"; do
            [[ "$d" == *=* ]] || fail "--dep entry must be 'name=path': $d"
            names+=("${d%%=*}")
        done
        for n in "${names[@]}"; do args+=(--dep "$n"); done
        args+=("-M$name=$entry")
        for d in "${deps[@]}"; do
            for n in "${names[@]}"; do [[ "$n" != "${d%%=*}" ]] && args+=(--dep "$n"); done
            args+=("-M$d")
        done
    else
        args+=("$entry")
    fi

    echo "[$abi] $sig ${args[*]}"
    "$sig" "${args[@]}" || fail "[$abi] build failed"
    [[ -f "$so_path" ]] || fail "[$abi] expected output not produced: $so_path"

    if [[ -n "$readelf" ]]; then
        aligns="$("$readelf" -lW "$so_path" | awk '$1 == "LOAD" { print $NF }')"
        [[ -n "$aligns" ]] || fail "[$abi] no PT_LOAD segments found"
        while read -r a; do
            [[ "$a" == "0x4000" || "$a" == "0x10000" ]] || fail "[$abi] PT_LOAD segment not 16 KB aligned (align $a)"
        done <<< "$aligns"
    fi

    built=$((built + 1))
    echo "[$abi] ok -> $so_path"
    echo
done

echo "Done. Built $built librar$([[ $built -eq 1 ]] && echo y || echo ies) under $out_dir/lib"
