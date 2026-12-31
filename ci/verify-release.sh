#!/usr/bin/env bash
# Run the compiler of a release archive on a machine of its platform (Linux or macOS): its version, the
# build system, the compiler's own tests, the standard library, the language tests, ARM64 code, C, C++.
#
# Usage: verify-release.sh ARCHIVE SIG_VERSION ZIG_VERSION WORK
# WORK/<archive name>/bin/sig is the compiler afterwards.
set -euo pipefail
if [[ $# != 4 ]]; then
  sed -n '2,6p' "$0" >&2
  exit 2
fi
ARCHIVE="$1" SIG_VERSION="$2" ZIG_VERSION="$3"
mkdir -p "$4"
WORK="$(cd "$4" && pwd)"
tar -xJf "$ARCHIVE" -C "$WORK"
root="$WORK/$(basename "$ARCHIVE" .tar.xz)"
sig="$root/bin/sig"

file "$sig"
"$sig" version | tee "$WORK/version.txt"
grep -qF "sig $SIG_VERSION" "$WORK/version.txt"
# Under the name `Sig` it reports the version of the language base.
mkdir -p "$WORK/alias"
cp "$sig" "$WORK/alias/Sig"
base="$("$WORK/alias/Sig" version)"
[[ "$base" == "$ZIG_VERSION" || "$base" == "$ZIG_VERSION"[-+]* ]]
[[ "$base" != *sig* ]]
if [[ "$(uname -s)" == Linux ]]; then
  cmp "$sig" "$root/bin/Sig"
else
  # A second name would be the same file there, and extraction would fail.
  [[ "$(tar -tJf "$ARCHIVE" | grep -c '/bin/[Ss]ig$')" == 1 ]]
fi

cd "$(dirname "${BASH_SOURCE[0]}")/.."
RUNNER_TEMP="$WORK" bash ci/prove-native-build.sh "$sig" "$root/lib"

caches=(--Sig-lib-dir "$root/lib" --cache-dir "$WORK/cache" --global-cache-dir "$WORK/global-cache")
"$sig" ast-check compiler/core/target.sig
"$sig" test compiler/test_all.sig "${caches[@]}" --stack 33554432
"$sig" build-obj compiler/core/target.sig -target aarch64-freestanding-none -mcpu=baseline -OReleaseFast \
  -fno-stack-check "${caches[@]}" "-femit-bin=$WORK/aarch64.o"
file "$WORK/aarch64.o" | grep -q 'ARM aarch64'
# All of the standard library compiles.
"$sig" test "$root/lib/std/std.sig" "${caches[@]}" --test-no-exec --stack 33554432
# The language tests, without the optimizer and with it.
for mode in Debug ReleaseSafe ReleaseFast ReleaseSmall; do
  "$sig" test test/behavior.sig "-O$mode" "${caches[@]}" --stack 33554432
done
# C and C++ with the libraries that come with the compiler.
cat > "$WORK/hello.c" <<'EOF'
#include <stdio.h>
int main(void) { return printf("C %d\n", 6 * 7) == 5 ? 0 : 1; }
EOF
cat > "$WORK/hello.cpp" <<'EOF'
#include <iostream>
#include <string>
int main() {
  std::string s = "C++";
  std::cout << s << ' ' << s.size() << std::endl;
  try { throw 7; } catch (int n) { return n - 7; }
}
EOF
export SIG_LIB_DIR="$root/lib" SIG_LOCAL_CACHE_DIR="$WORK/cache" SIG_GLOBAL_CACHE_DIR="$WORK/global-cache"
"$sig" cc -O2 -o "$WORK/hello-c" "$WORK/hello.c"
[[ "$("$WORK/hello-c")" == "C 42" ]]
"$sig" c++ -O2 -o "$WORK/hello-cpp" "$WORK/hello.cpp"
[[ "$("$WORK/hello-cpp")" == "C++ 3" ]]
echo "release archive passed: $ARCHIVE"
