#!/usr/bin/env bash
# The language tests and test/arm64_systems.sig for ARM64 Linux, Windows and macOS,
# with the optimizer and without it, and test/standalone/mixed_modes, which has both in one program.
# On Windows also our C library: its own tests and the C programs of test/standalone/windows_c_library.
#   test-arm64-systems.sh build SIG DEST   on any machine; tests of SYSTEM go to DEST/SYSTEM
#   test-arm64-systems.sh run DIR          on an ARM64 machine of that system
set -euo pipefail
if [[ "${1:-}" == run && $# == 2 ]]; then
  cd "$2"
  status=0 count=0
  for file in *.test *.test.exe; do
    [[ -f "$file" ]] || continue
    chmod +x "$file"
    code=0
    "./$file" >"$file.log" 2>&1 || code=$?
    echo "== $file: exit $code, $(grep -aE '^(All )?[0-9]+ .*passed' "$file.log" | tail -1)"
    if [[ $code != 0 ]]; then
      grep -a 'FAIL' "$file.log" | cut -c1-200 | head -60 || true
      tail -c 1500 "$file.log"
      status=1
    elif [[ -f "$file.txt" ]] && ! diff "$file.txt" "$file.log"; then
      status=1
    fi
    count=$((count + 1))
  done
  expected=10
  [[ ! -f text.test.exe.txt ]] || expected=14
  [[ $count == "$expected" ]] || { echo "$count test programs instead of $expected" >&2; exit 1; }
  exit "$status"
fi
if [[ "${1:-}" != build || $# != 3 ]]; then
  sed -n '2,6p' "$0" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIG="$(realpath "$2")"
mkdir -p "$3"
DEST="$(realpath "$3")"
cd "$ROOT"
one() {
  local system="$1" test="$2" mode="$3" optimizer="$4"
  local name="$test-$mode-$optimizer" suffix=""
  [[ $system != windows ]] || suffix=.exe
  local file="$DEST/$system/$name.test$suffix" cache="$DEST/cache-$system-$name"
  # Debug information changes where arguments are kept: one test has it, the large one does not.
  local strip=()
  [[ $test != behavior ]] || strip=(-fstrip)
  mkdir -p "$DEST/$system"
  SIG_OPTIMIZER="$optimizer" "$SIG" test "test/$test.sig" --test-no-exec -target "aarch64-$system" "-O$mode" \
    ${strip[@]+"${strip[@]}"} --Sig-lib-dir lib --cache-dir "$cache" "-femit-bin=$file" >"$cache.log" 2>&1 || {
    echo "$system $name does not compile:" >&2
    rm -f "$file"
    grep -aE 'error|panic|note:' "$cache.log" | cut -c1-300 | head -30 >&2 || tail -20 "$cache.log" >&2
    return 1
  }
  rm -rf "$cache"
}
# The main module and the one that `one` stands for in the first mode, `two` in the other.
mixed() {
  local system="$1" mode="$2" other="$3"
  local name="mixed-$mode-$other" suffix=""
  [[ $system != windows ]] || suffix=.exe
  local file="$DEST/$system/$name.test$suffix" cache="$DEST/cache-$system-$name" from=test/standalone/mixed_modes
  mkdir -p "$DEST/$system"
  "$SIG" test --test-no-exec -target "aarch64-$system" --Sig-lib-dir lib --cache-dir "$cache" "-femit-bin=$file" \
    "-O$mode" --dep common --dep one --dep two "-Mroot=$from/main.sig" \
    "-O$mode" "-Mcommon=$from/common.sig" \
    "-O$mode" --dep common "-Mone=$from/one.sig" \
    "-O$other" --dep common "-Mtwo=$from/two.sig" >"$cache.log" 2>&1 || {
    echo "$system $name does not compile:" >&2
    rm -f "$file"
    grep -aE 'error|panic|note:' "$cache.log" | cut -c1-300 | head -30 >&2 || tail -20 "$cache.log" >&2
    return 1
  }
  rm -rf "$cache"
}
c_library() {
  local cache="$DEST/cache-windows-c" from=test/standalone/windows_c_library to="$DEST/windows"
  local options=(-target aarch64-windows-gnu -O2 -w -fno-sanitize=undefined -lole32 -luuid -lws2_32)
  export SIG_LIB_DIR="$ROOT/lib" SIG_LOCAL_CACHE_DIR="$cache" SIG_GLOBAL_CACHE_DIR="$cache"
  mkdir -p "$to"
  {
    "$SIG" test lib/c.sig -lc -lws2_32 --gc-sections -ffunction-sections -fdata-sections --test-no-exec \
      -target aarch64-windows-gnu -OReleaseSafe "-femit-bin=$to/c-library.test.exe" &&
      "$SIG" cc "${options[@]}" "$from/text.c" -o "$to/text.test.exe" &&
      "$SIG" cc "${options[@]}" "$from/numbers.c" -o "$to/numbers.test.exe" &&
      "$SIG" c++ "${options[@]}" "$from/threads.cpp" -o "$to/threads.test.exe"
  } >"$cache.log" 2>&1 || {
    echo "the C library for Windows does not compile:" >&2
    grep -aE 'error|panic|note:' "$cache.log" | cut -c1-300 | head -30 >&2 || tail -20 "$cache.log" >&2
    return 1
  }
  cp "$from/text.txt" "$to/text.test.exe.txt"
  cp "$from/numbers.txt" "$to/numbers.test.exe.txt"
  rm -rf "$cache"
}
declare -a jobs=()
status=0
for system in linux windows macos; do
  for variant in ReleaseFast:on ReleaseFast:off ReleaseSafe:on ReleaseSafe:off; do
    for test in behavior arm64_systems; do
      if ((${#jobs[@]} >= ${JOBS:-3})); then
        wait "${jobs[0]}" || status=1
        jobs=("${jobs[@]:1}")
      fi
      one "$system" "$test" "${variant%:*}" "${variant#*:}" &
      jobs+=($!)
    done
  done
done
for system in linux windows macos; do
  mixed "$system" Debug ReleaseFast || status=1
  mixed "$system" ReleaseFast Debug || status=1
done
(c_library) || status=1
for job in "${jobs[@]}"; do wait "$job" || status=1; done
exit "$status"
