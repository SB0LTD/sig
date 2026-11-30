#!/usr/bin/env bash
# Ask `sig build` for many steps at once and prove, with this checkout's build
# runner, that:
#   - 40 step names (more than the old limit of 32), one of them repeated, run
#     each named step once;
#   - -D options, -j, --keep-going and --prefix given with them reach the build
#     host (a full forwarding command used to drop them without a word);
#   - more steps than a build can have, an overlong step name, an option
#     without its value and an unknown step are refused with the limit or the
#     problem named, and an unknown step lists every step there is.
#
#   run.sh <sig compiler> <lib directory of the checkout> <work directory>
set -euo pipefail

sig="$1"
lib="$2"
work="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

project="$work/request-steps"
cache="$work/request-steps-cache"
global_cache="$work/request-steps-global-cache"
prefix="$work/request-steps-prefix"
rm -rf "$project" "$cache"
mkdir -p "$project"
cp "$here"/*.sig "$project/"
cd "$project"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# build <log> <arguments...>: a build, its output kept.
build() {
  local log="$1"
  shift
  "$sig" build "$@" --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache" >"$log" 2>&1
}

# expect <log> <pattern> <what>: the log has a line matching the pattern.
expect() {
  grep -E -- "$2" "$1" >/dev/null || {
    cat "$1"
    fail "$3 (no line matching: $2)"
  }
}

# refused <log> <pattern> <what> <arguments...>: the build fails and says why.
refused() {
  local log="$1" pattern="$2" what="$3"
  shift 3
  if build "$log" "$@"; then
    cat "$log"
    fail "$what was accepted"
  fi
  expect "$log" "$pattern" "$what is refused with its reason"
}

steps=()
for i in $(seq 0 39); do steps+=("step-$(printf '%02d' "$i")"); done
options=()
for i in $(seq 0 29); do options+=("-Dk$(printf '%02d' "$i")=v$i"); done

echo "== 40 steps, one named twice, with options and flags"
build many.log "${steps[@]}" step-07 options "${options[@]}" -Dmarker=forwarded -j3 --keep-going --prefix "$prefix" ||
  { cat many.log; fail "the 40-step build"; }
ran="$(grep -c '^ran step-' many.log || true)"
test "$ran" = 40 || { cat many.log; fail "$ran of the 40 steps ran"; }
for step in "${steps[@]}"; do
  test "$(grep -cx "ran $step" many.log)" = 1 || { cat many.log; fail "$step did not run exactly once"; }
done
expect many.log '^options: marker=forwarded, k29=v29, 31 options, 3 threads$' "the -D options and -j reach the build host"
grep -qxF "install prefix: $prefix" many.log || { cat many.log; fail "--prefix reaches the build host"; }
expect many.log '^Build summary: .* 41 succeeded, .* 0 failed' "every requested step succeeds"
echo "ran $ran steps; options, -j and --prefix forwarded"

echo "== refusals name the limit"
many=()
for i in $(seq 0 1024); do many+=("s$i"); done
refused too-many.log 'more than 1024 different steps requested: a build has at most 1024 steps \(MAX_STEPS\)' \
  "1025 different steps" "${many[@]}"
long="$(printf 'n%.0s' $(seq 1 65))"
refused long-name.log "step name '$long' is 65 bytes: step names are at most 64 bytes \(NAME_BUF_SIZE\)" \
  "a 65-byte step name" "$long"
refused no-prefix.log '^error: --prefix needs a value' "--prefix without a path" step-00 --prefix
refused unknown.log "^error: unknown step 'nope'. Available steps:" "an unknown step" step-00 nope
expect unknown.log '^  step-39$' "the unknown-step message lists the steps"
expect unknown.log '^  options$' "the unknown-step message lists every step"

echo "RESULT: PASS"
