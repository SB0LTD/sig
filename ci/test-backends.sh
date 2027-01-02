#!/usr/bin/env bash
# One suite of language tests with Sig's own backends and linker, in every mode.
#
# Usage: test-backends.sh SIG SUITE TARGET WORK
#   SUITE    behavior, compiler-rt, libc (our C library), c-abi (against C code that Sig compiles) or std
#   TARGET   native or a Linux target, which runs in QEMU's user mode (qemu-user), for example
#            riscv64-linux-musl
# Environment: MODES, default "Debug ReleaseSafe ReleaseFast ReleaseSmall"; SIG_OPTIMIZER=off leaves out
# the optimizer. All modes run, also after one that failed.
set -euo pipefail
if [[ $# != 4 ]]; then
  sed -n '2,9p' "$0" >&2
  exit 2
fi
SIG="$(realpath "$1")" SUITE="$2" TARGET="$3"
mkdir -p "$4"
WORK="$(realpath "$4")"
cd "$(dirname "${BASH_SOURCE[0]}")/.."

arguments=(--Sig-lib-dir lib --stack 33554432)
if [[ "$TARGET" == native ]]; then
  c_target=x86_64-linux-musl
  [[ "$(uname -m)" == x86_64 ]] || c_target="$(uname -m)-linux-musl"
else
  c_target="$TARGET"
  case "${TARGET%%-*}" in
    x86) qemu=i386 ;;
    thumb) qemu=arm ;;
    thumbeb) qemu=armeb ;;
    powerpc) qemu=ppc ;;
    powerpc64) qemu=ppc64 ;;
    powerpc64le) qemu=ppc64le ;;
    sparc) qemu=sparc32plus ;;
    *) qemu="${TARGET%%-*}" ;;
  esac
  command -v "qemu-$qemu" >/dev/null || { echo "qemu-$qemu is missing" >&2; exit 1; }
  arguments+=(-target "$TARGET" --test-cmd "qemu-$qemu" --test-cmd-bin)
fi
case "$SUITE" in
  behavior) inputs=(test/behavior.sig) ;;
  compiler-rt) inputs=(lib/compiler_rt.sig) ;;
  std) inputs=(lib/std/std.sig) ;;
  libc)
    inputs=(lib/c.sig -lc)
    [[ "$TARGET" != native ]] || arguments+=(-target "$c_target")
    ;;
  c-abi)
    inputs=(test/c_abi/main.sig -cflags -std=c99 -- test/c_abi/cfuncs.c -lc)
    [[ "$TARGET" != native ]] || arguments+=(-target "$c_target")
    ;;
  *) echo "unknown suite $SUITE" >&2; exit 2 ;;
esac

status=0
for mode in ${MODES:-Debug ReleaseSafe ReleaseFast ReleaseSmall}; do
  log="$WORK/$SUITE-$TARGET-$mode.log"
  code=0
  "$SIG" test "${inputs[@]}" "-O$mode" "${arguments[@]}" \
    --cache-dir "$WORK/cache" --global-cache-dir "$WORK/global-cache" >"$log" 2>&1 || code=$?
  echo "== $SUITE $TARGET $mode: exit $code, $(grep -aE '^(All )?[0-9]+ .*passed' "$log" | tail -1)"
  if [[ $code != 0 ]]; then
    # What a test wrote stands between its name and the verdict.
    grep -aE -B4 'FAIL|error:|panic' "$log" | cut -c1-300 | head -60 || true
    tail -c 2000 "$log"
    status=1
  fi
done
exit "$status"
