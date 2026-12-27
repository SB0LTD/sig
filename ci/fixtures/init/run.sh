#!/usr/bin/env bash
# Create projects with `sig init` from this checkout's templates and prove that
# they build, pass their tests and run, with this checkout's build runner.
#
#   run.sh <sig compiler> <lib directory of the checkout> <work directory>
#
# The compiler is this checkout's or a release that reads build.sig.zon
# templates: `sig init` itself is compiled from <lib directory>.
set -euo pipefail

sig="$1"
work="$3"
export SIG_LIB_DIR="$2"

rm -rf "$work/hello" "$work/minimal"
mkdir -p "$work/hello" "$work/minimal"
case "$(uname -s)" in Linux | Darwin) exe= ;; *) exe=.exe ;; esac

echo "== sig init, build, run, test"
cd "$work/hello"
"$sig" init
"$sig" build hello
output="$("./sig-out/bin/hello$exe" 2>&1 | tr -d '\r')"
echo "$output"
[ "$output" = "Hello, world!" ] || { echo "FAIL: unexpected output" >&2; exit 1; }
"$sig" build test

echo "== the same program for another machine"
"$sig" build hello -Dtarget=aarch64-linux-musl
test -f sig-out/bin/hello

echo "== sig init --minimal"
cd "$work/minimal"
"$sig" init --minimal
"$sig" build
echo "PASS: sig init"
