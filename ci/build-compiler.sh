#!/usr/bin/env bash
# Build the Sig compiler with a Sig compiler: code generation and linking by Sig's own backends, no
# LLVM, no C++ compiler. The machine and the target need not match.
#
# Usage: build-compiler.sh SIG TARGET OUTPUT CACHE
#   SIG      a released Sig (ci/install-bootstrap.sh) or a compiler built from this source
#   TARGET   what the compiler runs on: x86_64-linux-musl, aarch64-linux-musl, aarch64-macos-none,
#            x86_64-macos-none, x86_64-windows-gnu, aarch64-windows-gnu
# A compiler for macOS has to be built by a compiler from this source: current macOS versions do not
# start what the linker of Sig 0.7.1 writes.
# Environment:
#   SIG_DEV              which parts it has (src/dev.sig); default: full, every processor and command
#   SIG_VERSION_SUFFIX   added to the version that it reports, for example -sb0-native.0123abc
#   SIG_ZPM_DIR          a checkout of zpm; default: the commit in ci/zpm.commit, fetched into CACHE
#   SIG_RELEASE_OPTIMIZE default: ReleaseFast
#   SIG_RELEASE_FLAGS    more arguments for the build, separated by spaces
set -euo pipefail
if [[ $# != 4 ]]; then
  sed -n '2,17p' "$0" >&2
  exit 2
fi

# realpath without -m, which macOS does not have.
absolute() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$PWD" "$(basename "$1")"); }

ROOT="${SB0_SIG_ROOT:-$(dirname "${BASH_SOURCE[0]}")/..}"
ROOT="$(cd "$ROOT" && pwd)"
SIG="$(absolute "$1")"
TARGET="$2"
mkdir -p "$(dirname "$3")" "$4"
OUTPUT="$(absolute "$3")"
CACHE="$(cd "$4" && pwd)"
OPTIMIZE="${SIG_RELEASE_OPTIMIZE:-ReleaseFast}"
test -x "$SIG"

case "$TARGET" in
  x86_64-linux-musl | aarch64-linux-musl | aarch64-macos-none | x86_64-macos-none | x86_64-windows-gnu | aarch64-windows-gnu) ;;
  *) echo "unsupported target for a compiler: $TARGET" >&2; exit 2 ;;
esac
case "$OPTIMIZE" in
  Debug | ReleaseSafe | ReleaseFast | ReleaseSmall) ;;
  *) echo "unsupported optimization mode: $OPTIMIZE" >&2; exit 2 ;;
esac

SIG_VERSION="$(sed -n 's/^const sig_version_string = "\([^"]*\)";.*/\1/p' "$ROOT/build.sig" | head -1)"
ZIG_VERSION="$(sed -n 's/^const zig_version:.*major = \([0-9]*\), \.minor = \([0-9]*\), \.patch = \([0-9]*\).*/\1.\2.\3/p' "$ROOT/build.sig" | head -1)"
[[ -n "$SIG_VERSION" ]] || { echo "sig_version_string not found in build.sig" >&2; exit 1; }
[[ -n "$ZIG_VERSION" ]] || { echo "zig_version not found in build.sig" >&2; exit 1; }
IFS=. read -r major minor patch <<<"$ZIG_VERSION"

# The optimizer, the machine code generators, the assembler, the C++ front end and more come from zpm.
ZPM="${SIG_ZPM_DIR:-}"
if [[ -z "$ZPM" ]]; then
  ZPM="$CACHE/zpm"
  bash "$(dirname "${BASH_SOURCE[0]}")/fetch-zpm.sh" "$ZPM"
fi
ZPM="$(cd "$ZPM" && pwd)"
for file in opt/opt archive/archive pdb/pdb assembler/assembler cxx/cxx; do test -f "$ZPM/src/$file.sig"; done

OPTIONS="$CACHE/build_options.sig"
cat > "$OPTIONS" <<EOF
pub const have_optimizer: bool = true;
pub const have_archive: bool = true;
pub const have_pdb: bool = true;
pub const have_assembler: bool = true;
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
pub const sig_version: [:0]const u8 = "$SIG_VERSION${SIG_VERSION_SUFFIX:-}";
pub const semver: @import("std").SemanticVersion = .{ .major = $major, .minor = $minor, .patch = $patch };
pub const dev: enum { full, bootstrap, core, c_source, ast_gen, sema, cbe, @"aarch64-linux", @"bpf-solana", @"loongarch-linux", @"powerpc-linux", @"riscv64-linux", spirv, spork8, wasm, @"x86_64-linux", @"x86_64-windows" } = .@"${SIG_DEV:-full}";
EOF

# The C library and compiler_rt are those of SIG itself when it is an installed one (DIR/bin/sig or
# DIR/sig, DIR/lib): an older compiler need not understand the ones of this source. A compiler
# without a library next to it was built from this source.
LIB="$ROOT/lib"
for near in "$(dirname "$SIG")/lib" "$(dirname "$SIG")/../lib"; do
  if [[ -f "$near/std/std.sig" && -f "$near/c.sig" ]]; then LIB="$(cd "$near" && pwd)"; break; fi
done

cd "$ROOT"
# With few processors the main thread generates code too, so it gets the stack of a worker thread
# (thread_stack_size in src/main.sig): the default of 16 MiB is too little for large functions.
# shellcheck disable=SC2086 # SIG_RELEASE_FLAGS is a list
"$SIG" build-exe --stack 62914560 --name sig --Sig-lib-dir "$LIB" -target "$TARGET" -mcpu=baseline \
  "-O$OPTIMIZE" -fstrip -fno-llvm -fno-lld ${SIG_RELEASE_FLAGS:-} \
  --dep build_options --dep std --dep sig_opt --dep sig_archive --dep sig_pdb --dep sig_asm --dep sig_cxx \
  -Mroot=src/main.sig \
  "-Mbuild_options=$OPTIONS" \
  "-Msig_opt=$ZPM/src/opt/opt.sig" \
  "-Msig_archive=$ZPM/src/archive/archive.sig" \
  "-Msig_pdb=$ZPM/src/pdb/pdb.sig" \
  --dep opt=sig_opt "-Msig_asm=$ZPM/src/assembler/assembler.sig" \
  --dep opt=sig_opt --dep assembler=sig_asm --dep pdb=sig_pdb "-Msig_cxx=$ZPM/src/cxx/cxx.sig" \
  "-Mstd=$ROOT/lib/std/std.sig" \
  --cache-dir "$CACHE/objects" -lc "-femit-bin=$OUTPUT"

# The container and the processor, read from the file itself: `file` says it differently on each system.
bytes() { od -An -tx1 -j"$1" -N"$2" "$OUTPUT" | tr -d ' \n'; }
case "$TARGET" in
  x86_64-linux-*) expected=7f454c46.3e00 actual="$(bytes 0 4).$(bytes 18 2)" ;;
  aarch64-linux-*) expected=7f454c46.b700 actual="$(bytes 0 4).$(bytes 18 2)" ;;
  aarch64-macos-*) expected=cffaedfe.0c000001 actual="$(bytes 0 4).$(bytes 4 4)" ;;
  x86_64-macos-*) expected=cffaedfe.07000001 actual="$(bytes 0 4).$(bytes 4 4)" ;;
  *-windows-*)
    # The file offset of the PE header is at 0x3c, the processor behind its signature.
    header=0
    for byte in $(od -An -tu1 -j60 -N4 "$OUTPUT" | awk '{ print $4, $3, $2, $1 }'); do header=$((header * 256 + byte)); done
    machine=6486
    [[ "$TARGET" == x86_64-* ]] || machine=64aa
    expected="4d5a.50450000.$machine" actual="$(bytes 0 2).$(bytes "$header" 4).$(bytes $((header + 4)) 2)"
    ;;
esac
if [[ "$actual" != "$expected" ]]; then
  echo "$OUTPUT is not a program for $TARGET: $actual instead of $expected" >&2
  exit 1
fi
if command -v sha256sum >/dev/null; then sha256sum "$OUTPUT"; else shasum -a 256 "$OUTPUT"; fi
