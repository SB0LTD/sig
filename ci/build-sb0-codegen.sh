#!/usr/bin/env bash
# Build a small native AArch64/SB0 compiler with the published Sig bootstrap.
# This compiler profile has no LLVM dependency; the bootstrap uses its own
# LLVM backend to build the Linux host executable. SB0 output stays native.
# SIG_DEV=full puts in every processor, not only ARM64.
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "usage: $0 BOOTSTRAP OUTPUT CACHE" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$(realpath "$1")"
mkdir -p "$(dirname "$2")" "$3"
OUTPUT="$(realpath -m "$2")"
CACHE="$(realpath "$3")"
OPTIONS="$CACHE/build_options.sig"
# Report the source's own release version (build.sig), so the compiler's
# `version` output names the revision it was built from.
SIG_VERSION="$(sed -n 's/^const sig_version_string = "\([^"]*\)";.*/\1/p' "$ROOT/build.sig")"
if [[ -z "$SIG_VERSION" ]]; then
  echo "sig_version_string not found in build.sig" >&2
  exit 1
fi
ZIG_VERSION="$(sed -n 's/^const zig_version:.*major = \([0-9]*\), \.minor = \([0-9]*\), \.patch = \([0-9]*\).*/\1.\2.\3/p' "$ROOT/build.sig")"
if [[ -z "$ZIG_VERSION" ]]; then
  echo "zig_version not found in build.sig" >&2
  exit 1
fi
REVISION="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
# The optimizer and the PDB writer come from zpm, as in release builds.
ZPM_DIR="${SIG_ZPM_DIR:-}"
if [[ -z "$ZPM_DIR" ]]; then
  ZPM_DIR="$CACHE/zpm"
  bash "$ROOT/ci/fetch-zpm.sh" "$ZPM_DIR"
fi
ZPM_DIR="$(realpath "$ZPM_DIR")"
cat > "$OPTIONS" <<EOF
pub const have_optimizer: bool = true;
pub const have_archive: bool = true;
pub const have_pdb: bool = true;
pub const have_assembler: bool = true;
pub const have_llvm: bool = false;
pub const llvm_has_m68k: bool = false;
pub const llvm_has_csky: bool = false;
pub const llvm_has_arc: bool = false;
pub const llvm_has_xtensa: bool = false;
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
pub const sig_version: [:0]const u8 = "$SIG_VERSION-sb0-native.$REVISION";
pub const semver: @import("std").SemanticVersion = .{ .major = ${ZIG_VERSION%%.*}, .minor = $(cut -d. -f2 <<<"$ZIG_VERSION"), .patch = ${ZIG_VERSION##*.} };
pub const dev: enum { full, bootstrap, ast_gen, sema, cbe, @"aarch64-linux", @"powerpc-linux", @"riscv64-linux", spirv, wasm, @"x86_64-linux" } = .@"${SIG_DEV:-aarch64-linux}";
EOF
cd "$ROOT"
# With every processor LLVM takes more memory than the machines of GitHub have; the bootstrap's own
# generator takes half of that.
backend=(-fllvm -flld)
if [[ "${SIG_DEV:-}" == full ]]; then backend=(-target "$(uname -m)-linux-musl" -fstrip -fno-llvm -fno-lld); fi
"$BOOTSTRAP" build-exe --stack 62914560 --Sig-lib-dir "$ROOT/lib" -mcpu=baseline -OReleaseFast "${backend[@]}" \
  --dep build_options --dep aro --dep std --dep sig_opt --dep sig_archive --dep sig_pdb --dep sig_asm --dep sig_cxx -Mroot=src/main.sig \
  "-Mbuild_options=$OPTIONS" -Maro=lib/compiler/aro/aro.sig \
  "-Msig_opt=$ZPM_DIR/src/opt/opt.sig" "-Msig_archive=$ZPM_DIR/src/archive/archive.sig" "-Msig_pdb=$ZPM_DIR/src/pdb/pdb.sig" --dep opt=sig_opt "-Msig_asm=$ZPM_DIR/src/assembler/assembler.sig" --dep opt=sig_opt --dep assembler=sig_asm --dep pdb=sig_pdb "-Msig_cxx=$ZPM_DIR/src/cxx/cxx.sig" "-Mstd=$ROOT/lib/std/std.sig" --cache-dir "$CACHE/objects" -lc "-femit-bin=$OUTPUT"
"$OUTPUT" version
