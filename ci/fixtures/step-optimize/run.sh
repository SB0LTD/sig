#!/usr/bin/env bash
# Build one source as several programs of one build and prove, by running
# them, with this checkout's build runner, that:
#   - a compile step's own optimize mode counts, whatever -Doptimize says;
#   - a step without one follows -Doptimize;
#   - with one cache directory for all builds, a program built in one mode is
#     never reused for another, and the memory measured is kept per mode;
#   - a compile step's own target counts, and -Dcpu stays with the build's.
#
#   run.sh <sig compiler> <lib directory of the checkout> <work directory>
set -euo pipefail

sig="$1"
lib="$2"
work="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

project="$work/step-optimize"
cache="$work/step-optimize-cache"
global_cache="$work/step-optimize-global-cache"
rm -rf "$project" "$cache"
mkdir -p "$project"
cp "$here"/*.sig "$project/"
cd "$project"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

build() {
  "$sig" build "$@" --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache" >build.log 2>&1 || {
    cat build.log
    fail "sig build $*"
  }
}

case "$(uname -s)" in Linux | Darwin) exe= ;; *) exe=.exe ;; esac

# expect <program> <mode>: the program says it was compiled in that mode, in
# the compiler's own names: debug, safe, fast, small.
expect() {
  local mode
  mode="$("./sig-out/bin/$1$exe" 2>&1 | tr -d '\r')"
  echo "$1: $mode"
  [ "$mode" = "$2" ] || fail "$1 was compiled in $mode, expected $2"
}

echo "== no -Doptimize: the app is Debug, the engine its own ReleaseFast"
build app engine
expect app debug
expect engine fast

echo "== -Doptimize=ReleaseSafe: the app follows, the engine does not"
build app engine -Doptimize=ReleaseSafe
expect app safe
expect engine fast

echo "== the engine's own mode changes and changes back, with the same cache"
build engine -Dengine=ReleaseSafe -Doptimize=Debug --verbose
expect engine safe
if grep -q 'START: engine (.*measured last run' build.log; then fail "the ReleaseSafe engine was given the memory measured for the ReleaseFast one"; fi
build engine -Doptimize=Debug --verbose
expect engine fast
grep -q 'START: engine (.*measured last run' build.log || { cat build.log; fail "the memory measured for the ReleaseFast engine was not used again"; }
build app
expect app debug

echo "== a target of its own"
case "$(uname -m)" in x86_64 | amd64) cpu=x86_64_v2 ;; *) cpu=apple_m1 ;; esac
build web "-Dcpu=$cpu" -Dlink-libc=false
magic="$(od -An -tx1 -N4 sig-out/bin/web | tr -d ' \r\n')"
[ "$magic" = 0061736d ] || fail "web is not a WebAssembly module (starts with $magic)"

echo "step-optimize fixture passed"
