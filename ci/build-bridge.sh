#!/usr/bin/env bash
# Build the compiler between two releases.
#
# The previous Sig cannot build today's source: the language and the CPU feature tables changed in
# between. It can build BRIDGE_REVISION once ci/bridge_tree.py has put the old spelling back, and
# that compiler builds today's source.
#
# Usage: build-bridge.sh STAGE0 STAGE0_LIB LLVM_PREFIX TARGET OUTPUT CACHE
set -euo pipefail

if [ "$#" -ne 6 ]; then
  echo "usage: $0 STAGE0 STAGE0_LIB LLVM_PREFIX TARGET OUTPUT CACHE" >&2
  exit 2
fi

# The newest commit that the previous release builds. It is part of this branch's history.
BRIDGE_REVISION="${BRIDGE_REVISION:-f6c4eba1342659ae7dd4a11ff7e25dffdb301a8d}"

STAGE0="$1"
STAGE0_LIB="$2"
LLVM_PREFIX="$3"
TARGET="$4"
OUTPUT="$5"
mkdir -p "$6"
CACHE="$(cd "$6" && pwd)"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test -x "$STAGE0"
test -f "$STAGE0_LIB/compiler_rt.sig"
git -C "$ROOT" cat-file -e "$BRIDGE_REVISION^{commit}" || {
  echo "bridge revision $BRIDGE_REVISION is missing: check out the full history" >&2
  exit 1
}

rm -rf "$CACHE/tree"
mkdir -p "$CACHE/tree"
git -C "$ROOT" archive "$BRIDGE_REVISION" | tar -x -C "$CACHE/tree"
"${PYTHON:-python3}" "$ROOT/ci/bridge_tree.py" "$CACHE/tree" "$STAGE0_LIB"

# Clang's built-in headers belong to the Clang inside the previous compiler.
rm -rf "$CACHE/tree/lib/include"
cp -r "$STAGE0_LIB/include" "$CACHE/tree/lib/include"

# 128-bit integers and floats changed how they are passed to the runtime library, so the calls that
# the previous compiler emits need the previous compiler's own library.
# -fno-builtin: otherwise LLVM turns the copy loop inside memcpy into a call to memcpy.
"$STAGE0" build-obj "$STAGE0_LIB/compiler_rt.sig" \
  -target "$TARGET" \
  -mcpu=baseline \
  -OReleaseFast \
  -fno-builtin \
  -fstrip \
  --cache-dir "$CACHE/compiler_rt" \
  "-femit-bin=$CACHE/compiler_rt.o"

SB0_SIG_ROOT="$CACHE/tree" \
SIG_RELEASE_FLAGS="$CACHE/compiler_rt.o -fno-compiler-rt --stack 67108864" \
  bash "$ROOT/ci/build-self-hosted-release.sh" "$STAGE0" "$LLVM_PREFIX" "$TARGET" "$OUTPUT" "$CACHE/build"
