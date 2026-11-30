#!/usr/bin/env bash
# Build the CPU-level fixture with this checkout's build runner and prove, on
# the machine it runs on:
#   - one kernel source becomes one object per level, each defining only its
#     level-suffixed entry points (checked by the runner and again with nm);
#   - the executable runs every level the machine supports with identical
#     results, selects the highest one, and never calls a level above it
#     (on Linux x86-64 also under emulated older processors, with qemu);
#   - the detected level matches the operating system's own report;
#   - the two authoring mistakes the runner must catch fail the build;
#   - -Dcpu sets the CPU model of the executable itself.
#
#   run.sh <sig compiler> <lib directory of the checkout> <work directory>
#
# REQUIRE_QEMU=1 fails when qemu-x86_64 is missing on Linux x86-64 (CI sets
# it); without it the emulated runs are skipped with a note.
set -euo pipefail

sig="$1"
lib="$2"
work="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

project="$work/cpu-levels"
cache="$work/cpu-levels-cache"
global_cache="$work/cpu-levels-global-cache"
rm -rf "$project"
mkdir -p "$project"
cp "$here"/*.sig "$project/"
cd "$project"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

build() {
  "$sig" build "$@" --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache"
}

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) os=windows ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  *) arch=other ;;
esac
if [ "$arch" = x86_64 ]; then levels="baseline v2 v3 v4"; else levels="baseline"; fi
if [ "$os" = windows ]; then exe_suffix=.exe; object_suffix=.obj; else exe_suffix=; object_suffix=.o; fi

rank() {
  case "$1" in baseline) echo 1 ;; v2) echo 2 ;; v3) echo 3 ;; v4) echo 4 ;; *) fail "unknown level '$1'" ;; esac
}

echo "== build: every level, a portable executable and the test"
build cpu-levels cpu-levels-test -Dcpu=baseline -Doptimize=ReleaseFast 2>&1 | tee build.log
exe="$project/sig-out/bin/cpu-levels$exe_suffix"
test -f "$exe" || fail "no executable at $exe"
# The tests call the entry points of every level: they only link, and pass,
# with the objects on the test's link line.
grep -q "nested 'sig test' returned exit=0" build.log || fail "the test step with the objects linked did not pass"

echo "== symbols: each object defines its level's entry points and nothing else"
if command -v nm >/dev/null; then nm_tool=nm; elif command -v llvm-nm >/dev/null; then nm_tool=llvm-nm; else nm_tool=; fi
for level in $levels; do
  object="$cache/obj/kernel-$level$object_suffix"
  test -f "$object" || fail "no object for level $level at $object"
  grep -q "kernel-$level$object_suffix defines 2 global symbol(s), all ending in '_$level'" build.log ||
    fail "the build runner did not report the symbol check of level $level"
  if [ -n "$nm_tool" ]; then
    # Independent of the runner's own reader: nm's defined external symbols.
    if [ "$os" = macos ]; then
      defined="$("$nm_tool" -gU "$object" | awk '{ print $NF }' | sed 's/^_//' | sort | tr '\n' ' ')"
    else
      defined="$("$nm_tool" -g --defined-only "$object" | awk '{ print $NF }' | sort | tr '\n' ' ')"
    fi
    expected="count_above_$level masked_sum_$level "
    test "$defined" = "$expected" || fail "level $level defines '$defined', expected '$expected'"
    echo "level $level: $nm_tool agrees: $defined"
  else
    echo "level $level: no nm here; the build runner's check stands alone"
  fi
done

echo "== run: every usable level, identical results"
"$exe" | tee run.log
grep -q '^RESULT: PASS' run.log || fail "the fixture did not pass"
grep -q '^compiled for: baseline' run.log || fail "-Dcpu=baseline did not produce a baseline executable"
detected="$(sed -n 's/^detected: //p' run.log)"
selected="$(sed -n 's/^selected: //p' run.log)"
test "$detected" = "$selected" || fail "detected $detected but selected $selected with every level built"
if [ "$arch" != x86_64 ]; then
  test "$detected" = baseline || fail "detected $detected on an architecture with a single level"
fi

if [ "$os" = linux ] && [ "$arch" = x86_64 ]; then
  echo "== detection: compare with the flags the kernel reports"
  flags=" $(grep -m1 '^flags' /proc/cpuinfo | cut -d: -f2) "
  has() {
    for flag in "$@"; do
      case "$flags" in *" $flag "*) ;; *) return 1 ;; esac
    done
  }
  system_level=baseline
  if has cx16 lahf_lm popcnt pni sse4_1 sse4_2 ssse3; then
    system_level=v2
    if has avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; then
      system_level=v3
      if has avx512f avx512bw avx512cd avx512dq avx512vl; then system_level=v4; fi
    fi
  fi
  echo "/proc/cpuinfo: $system_level, sig.cpu.detect: $detected"
  "$exe" --expect-detected="$system_level" >/dev/null || fail "sig.cpu.detect says $detected, /proc/cpuinfo says $system_level"
fi

echo "== dispatch: capped at each level the machine has"
for level in $levels; do
  if [ "$(rank "$level")" -le "$(rank "$detected")" ]; then
    "$exe" --cap="$level" --expect="$level" >cap.log || { cat cap.log; fail "capped at $level"; }
    grep -c 'above the usable level, not called' cap.log | sed "s/^/capped at $level: levels not called: /" || true
  fi
done

if [ "$os" = linux ] && [ "$arch" = x86_64 ]; then
  echo "== emulated older processors: no level above the machine is ever executed"
  if command -v qemu-x86_64 >/dev/null; then
    # The emulated machine runs every instruction of the process, so the
    # executable must not load the host's C library: a distribution may build
    # it for a level above the emulated processor. Without libc the executable
    # is static and all of it is compiled here, at the baseline.
    build cpu-levels -Dcpu=baseline -Dlink-libc=false -Doptimize=ReleaseFast --prefix "$work/cpu-levels-static" >static.log 2>&1 ||
      { cat static.log; fail "static build for emulation"; }
    static_exe="$work/cpu-levels-static/bin/cpu-levels"
    "$static_exe" --expect-detected="$detected" >/dev/null || fail "the static executable does not pass natively"
    # An instruction of a level the emulated processor lacks would end the
    # run with SIGILL; the expected level proves the dispatcher chose by CPUID.
    for pair in core2duo:baseline Nehalem:v2 Haswell:v3; do
      model="${pair%%:*}"
      level="${pair##*:}"
      qemu-x86_64 -cpu "$model" "$static_exe" --expect-detected="$level" --expect="$level" >qemu.log 2>qemu.err ||
        { cat qemu.log qemu.err; fail "emulated $model: expected level $level"; }
      grep -q '^RESULT: PASS' qemu.log || fail "emulated $model did not pass"
      echo "qemu -cpu $model: detected and selected $level, $(grep -c ': ok,' qemu.log) level(s) executed"
    done
  elif [ "${REQUIRE_QEMU:-0}" = 1 ]; then
    fail "qemu-x86_64 is required here and was not found"
  else
    echo "qemu-x86_64 not installed: emulated runs skipped"
  fi
fi

echo "== mistakes the build must refuse"
if build kernel-dirty -Dbreak=symbols >dirty.log 2>&1; then
  cat dirty.log
  fail "an object with a global outside its level was accepted"
fi
grep -q "defines global symbol '_\{0,1\}shared_helper'" dirty.log || { cat dirty.log; fail "the foreign symbol was not named"; }
grep "defines global symbol" dirty.log

if build cpu-levels -Dbreak=arch >arch.log 2>&1; then
  cat arch.log
  fail "a level of another architecture was accepted"
fi
grep -q "object step 'kernel-foreign': cpu .* is a CPU model of another architecture" arch.log || { cat arch.log; fail "the foreign level was not explained"; }
grep "kernel-foreign" arch.log

if [ "$arch" = x86_64 ]; then foreign_cpu=apple_m1; else foreign_cpu=x86_64_v3; fi
if build cpu-levels -Dcpu="$foreign_cpu" >cpu.log 2>&1; then
  cat cpu.log
  fail "-Dcpu=$foreign_cpu was accepted"
fi
grep -q -- "-Dcpu: cpu '$foreign_cpu' is a CPU model of another architecture" cpu.log || { cat cpu.log; fail "-Dcpu=$foreign_cpu was not explained"; }
grep -- "-Dcpu:" cpu.log

if [ "$arch" = x86_64 ]; then
  echo "== -Dcpu: the whole build at a higher level"
  build cpu-levels -Dcpu=x86_64_v2 -Doptimize=ReleaseFast --prefix "$work/cpu-levels-v2" >v2.log 2>&1 || { cat v2.log; fail "-Dcpu=x86_64_v2 build"; }
  "$work/cpu-levels-v2/bin/cpu-levels$exe_suffix" >v2-run.log || { cat v2-run.log; fail "-Dcpu=x86_64_v2 run"; }
  grep -q '^compiled for: v2' v2-run.log || { cat v2-run.log; fail "-Dcpu=x86_64_v2 did not reach the executable"; }
  grep '^compiled for:' v2-run.log
fi

echo "== timings on this machine ($os $arch, detected $detected)"
grep ': ok,' run.log
echo "RESULT: PASS"
