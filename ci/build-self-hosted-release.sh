#!/usr/bin/env bash
# Build a full LLVM-backed Sig release binary using an existing Sig compiler.
# Usage: build-self-hosted-release.sh BOOTSTRAP LLVM_PREFIX TARGET OUTPUT CACHE
# SIG_RELEASE_FLAGS: more arguments for the build, separated by spaces.
# SIG_ZPM_DIR: a zpm checkout to take the optimizer and the PDB writer from (default: the commit in ci/zpm.commit).
# SIG_RELEASE_LIB_DIR: the library directory for everything but the compiler's own code (default: lib).
set -euo pipefail

if [ "$#" -ne 5 ]; then
  echo "usage: $0 BOOTSTRAP LLVM_PREFIX TARGET OUTPUT CACHE" >&2
  exit 2
fi

absolute_existing() {
  local input="$1"
  local directory
  local leaf
  directory="$(dirname "$input")"
  leaf="$(basename "$input")"
  (cd "$directory" && printf '%s/%s\n' "$PWD" "$leaf")
}

absolute_output() {
  local input="$1"
  local directory
  local leaf
  directory="$(dirname "$input")"
  leaf="$(basename "$input")"
  mkdir -p "$directory"
  (cd "$directory" && printf '%s/%s\n' "$PWD" "$leaf")
}

BOOTSTRAP="$(absolute_existing "$1")"
LLVM_PREFIX="$(absolute_existing "$2")"
TARGET="$3"
OUTPUT="$(absolute_output "$4")"
CACHE="$(absolute_output "$5")"
ROOT="$(absolute_existing "${SB0_SIG_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}")"
LIB_DIR="${SIG_RELEASE_LIB_DIR:-$ROOT/lib}"
OPTIMIZE="${SIG_RELEASE_OPTIMIZE:-ReleaseFast}"
STRIP="${SIG_RELEASE_STRIP:-true}"

case "$TARGET" in
  native|x86_64-linux-musl|x86_64-linux-gnu|aarch64-linux-musl|aarch64-macos-none|x86_64-windows-gnu) ;;
  *) echo "unsupported release target: $TARGET" >&2; exit 2 ;;
esac

case "$OPTIMIZE" in
  Debug|ReleaseSafe|ReleaseFast|ReleaseSmall) ;;
  *) echo "unsupported optimization mode: $OPTIMIZE" >&2; exit 2 ;;
esac

case "$STRIP" in
  true) strip_flag=-fstrip ;;
  false) strip_flag=-fno-strip ;;
  *) echo "SIG_RELEASE_STRIP must be true or false" >&2; exit 2 ;;
esac

test -x "$BOOTSTRAP"
test -f "$LLVM_PREFIX/include/llvm/Config/llvm-config.h"
test -f "$LLVM_PREFIX/lib/libLLVMCore.a"
test -f "$ROOT/src/main.sig"
test -f "$ROOT/lib/std/std.sig"
mkdir -p "$(dirname "$OUTPUT")" "$CACHE"
ZPM_DIR="${SIG_ZPM_DIR:-}"
if [ -z "$ZPM_DIR" ]; then
  ZPM_DIR="$CACHE/zpm"
  bash "$(dirname "${BASH_SOURCE[0]}")/fetch-zpm.sh" "$ZPM_DIR"
fi
ZPM_DIR="$(absolute_existing "$ZPM_DIR")"
test -f "$ZPM_DIR/src/opt/opt.sig"
test -f "$ZPM_DIR/src/archive/archive.sig"
test -f "$ZPM_DIR/src/pdb/pdb.sig"
test -f "$ZPM_DIR/src/assembler/assembler.sig"
test -f "$ZPM_DIR/src/cxx/cxx.sig"

ZIG_VERSION="$(sed -n 's/^const zig_version:.*major = \([0-9]*\), \.minor = \([0-9]*\), \.patch = \([0-9]*\).*/\1.\2.\3/p' "$ROOT/build.sig" | head -1)"
SIG_VERSION="$(sed -n 's/^const sig_version_string = "\([^"]*\)".*/\1/p' "$ROOT/build.sig" | head -1)"
test -n "$ZIG_VERSION"
test -n "$SIG_VERSION"

BUILD_OPTIONS="$CACHE/release_build_options.sig"
cat > "$BUILD_OPTIONS" <<EOF
pub const have_llvm: bool = true;
pub const have_optimizer: bool = true;
pub const have_archive: bool = true;
pub const have_pdb: bool = true;
pub const have_assembler: bool = true;
pub const llvm_has_m68k: bool = true;
pub const llvm_has_csky: bool = true;
pub const llvm_has_arc: bool = true;
pub const llvm_has_xtensa: bool = true;
pub const log_level: @import("std").log.Level = .err;
pub const enable_debug_extensions: bool = false;
pub const enable_link_snapshots: bool = false;
pub const debug_gpa: bool = false;
pub const enable_tracy: bool = false;
pub const enable_tracy_callstack: bool = false;
pub const enable_tracy_allocation: bool = false;
pub const tracy_callstack_depth: u32 = 6;
pub const value_tracing: bool = false;
pub const mem_leak_frames: u32 = 0;
pub const io_mode: enum { threaded, evented } = .threaded;
pub const value_interpret_mode: enum { direct, by_name } = .direct;
pub const version: [:0]const u8 = "$ZIG_VERSION";
pub const sig_version: [:0]const u8 = "$SIG_VERSION";
pub const semver: @import("std").SemanticVersion = .{ .major = ${ZIG_VERSION%%.*}, .minor = $(cut -d. -f2 <<<"$ZIG_VERSION"), .patch = ${ZIG_VERSION##*.} };
pub const dev: enum { full, bootstrap, ast_gen, sema, cbe, @"aarch64-linux", @"powerpc-linux", @"riscv64-linux", spirv, wasm, @"x86_64-linux" } = .full;
EOF

llvm_link_flags=()
for library in "$LLVM_PREFIX"/lib/lib*.a; do
  [ -f "$library" ] || continue
  [[ "$library" == *.dll.a ]] && continue
  name="$(basename "$library" .a)"
  llvm_link_flags+=("-l${name#lib}")
done
if [ "${#llvm_link_flags[@]}" -eq 0 ]; then
  echo "no static LLVM libraries found under $LLVM_PREFIX/lib" >&2
  exit 1
fi

# Bash 3.2 (the system shell on macOS runners) treats an empty array expansion
# as an unbound variable under `set -u`. Positional parameters are defined even
# when empty, so use them as the optional platform-link-flag vector.
lld_flag=-flld
# C++ stdlib flags for compiling the LLVM C++ shims. Must match the C++ stdlib
# the LLVM closure was built with:
#   - native Linux LLVM: built with system gcc/g++ (libstdc++)
#   - cross Linux/macOS/Windows LLVM: built with Sig-cxx (libc++)
cxx_stdlib_flags=()
set --
case "$TARGET" in
  aarch64-macos-none)
    # Sig's bundled LLD does not implement Mach-O linking. A native macOS
    # release must use Apple's system linker from the runner toolchain.
    lld_flag=-fno-lld
    cxx_stdlib_flags=(-stdlib=libc++ -isystem "$LIB_DIR/libcxx/include" -isystem "$LIB_DIR/libcxxabi/include")
    set -- -lc++
    ;;
  native)
    # native Linux LLVM closure is built with system gcc/g++ (libstdc++).
    lld_flag=-fno-lld
    cxx_stdlib_flags=(-stdlib=libstdc++)
    # Locate the system libstdc++.a so the linker can resolve GCC C++ symbols.
    GCC_LIBSTDCXX="$(dirname "$(g++ -print-file-name=libstdc++.a)")"
    set -- \
      -L"$GCC_LIBSTDCXX" -lstdc++ -lm -lz -lzstd -lpthread -ldl -lrt
    ;;
  x86_64-linux-musl|x86_64-linux-gnu|aarch64-linux-musl)
    # cross Linux LLVM closure is built with Sig-cxx (libc++).
    # Use the compiler's bundled ELF LLD. A host system linker cannot reliably
    # link the musl/aarch64 closures and previously mixed the host C++ ABI in.
    lld_flag=-flld
    cxx_stdlib_flags=(-stdlib=libc++ -isystem "$LIB_DIR/libcxx/include" -isystem "$LIB_DIR/libcxxabi/include")
    set -- \
      -lc++ -lc++abi -lm -lz -lzstd -lpthread -ldl -lrt
    ;;
  x86_64-windows-gnu)
    cxx_stdlib_flags=(-stdlib=libc++ -isystem "$LIB_DIR/libcxx/include" -isystem "$LIB_DIR/libcxxabi/include")
    set -- \
      -lc++ -lole32 -luuid -lversion -ladvapi32 -lshell32 -luser32 -lws2_32
    ;;
esac

cd "$ROOT"
# The bootstrap's own library is older than this source: its C library must not be
# compiled against this checkout's std.
# The main thread generates code too when the machine has few processors, so it
# gets the stack of a worker thread (thread_stack_size in src/main.sig). The
# linker's default is 16 MiB, which large functions overflow.
# shellcheck disable=SC2086 # SIG_RELEASE_FLAGS is a list
"$BOOTSTRAP" build-exe --stack 62914560 ${SIG_RELEASE_FLAGS:-} \
  --Sig-lib-dir "$LIB_DIR" \
  -target "$TARGET" \
  -mcpu=baseline \
  "-O$OPTIMIZE" \
  "$strip_flag" \
  -fllvm \
  "$lld_flag" \
  -cflags \
    -std=c++17 \
    "${cxx_stdlib_flags[@]}" \
    -fno-exceptions \
    -fno-rtti \
    -fno-stack-protector \
    -DNDEBUG \
    -D__STDC_CONSTANT_MACROS \
    -D__STDC_FORMAT_MACROS \
    -D__STDC_LIMIT_MACROS \
    "-I$LLVM_PREFIX/include" \
  -- \
  src/zig_llvm.cpp \
  src/zig_llvm-ar.cpp \
  src/zig_clang_driver.cpp \
  src/zig_clang_cc1_main.cpp \
  src/zig_clang_cc1as_main.cpp \
  --dep build_options \
  --dep aro \
  --dep std \
  --dep sig_opt \
  --dep sig_archive \
  --dep sig_pdb \
  --dep sig_asm \
  --dep sig_cxx \
  -Mroot=src/main.sig \
  "-Mbuild_options=$BUILD_OPTIONS" \
  -Maro=lib/compiler/aro/aro.sig \
  "-Msig_opt=$ZPM_DIR/src/opt/opt.sig" \
  "-Msig_archive=$ZPM_DIR/src/archive/archive.sig" \
  "-Msig_pdb=$ZPM_DIR/src/pdb/pdb.sig" \
  --dep opt=sig_opt "-Msig_asm=$ZPM_DIR/src/assembler/assembler.sig" \
  --dep opt=sig_opt --dep assembler=sig_asm --dep pdb=sig_pdb "-Msig_cxx=$ZPM_DIR/src/cxx/cxx.sig" \
  "-Mstd=$ROOT/lib/std/std.sig" \
  --name sig \
  --cache-dir "$CACHE/compiler" \
  -lc \
  -L "$LLVM_PREFIX/lib" \
  "${llvm_link_flags[@]}" \
  "$@" \
  "-femit-bin=$OUTPUT"

case "$TARGET" in
  x86_64-windows-gnu)
    test "$(od -An -tx1 -N2 "$OUTPUT" | tr -d ' \n')" = 4d5a
    file "$OUTPUT" | grep -q 'PE32+.*x86-64'
    ;;
  x86_64-linux-musl)
    test "$(od -An -tx1 -N4 "$OUTPUT" | tr -d ' \n')" = 7f454c46
    file "$OUTPUT" | grep -q 'ELF 64-bit.*x86-64'
    ;;
  aarch64-linux-musl)
    test "$(od -An -tx1 -N4 "$OUTPUT" | tr -d ' \n')" = 7f454c46
    file "$OUTPUT" | grep -q 'ELF 64-bit.*ARM aarch64'
    ;;
  aarch64-macos-none)
    # macOS's file(1) prints "Mach-O 64-bit executable arm64", Linux's
    # "Mach-O 64-bit arm64 executable" (the macOS compiler is cross-built on
    # Linux); accept both and show what was found.
    file "$OUTPUT" | tee /dev/stderr | grep -q 'Mach-O 64-bit.*executable'
    file "$OUTPUT" | grep -q 'arm64'
    ;;
esac

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum "$OUTPUT"
else
  shasum -a 256 "$OUTPUT"
fi
