#!/usr/bin/env bash
# Build the compiler between two releases.
#
# The previous Sig cannot build today's source: the language and the CPU feature tables changed in
# between. It can build BRIDGE_REVISION once ci/bridge_tree.py has put the old spelling back, and
# that compiler builds today's source.
#
# Usage: build-bridge.sh STAGE0 STAGE0_LIB LLVM_PREFIX TARGET OUTPUT_DIR CACHE
#
# Writes OUTPUT_DIR/bin/sig[.exe] and OUTPUT_DIR/lib. Give that library to
# build-self-hosted-release.sh as SIG_RELEASE_LIB_DIR. It is today's library plus the C files that were
# removed since: the bridge compiler still asks for them when it builds libc.
set -euo pipefail

if [ "$#" -ne 6 ]; then
  echo "usage: $0 STAGE0 STAGE0_LIB LLVM_PREFIX TARGET OUTPUT_DIR CACHE" >&2
  exit 2
fi

# The newest commit that the previous release builds. It is part of this branch's history.
BRIDGE_REVISION="${BRIDGE_REVISION:-f6c4eba1342659ae7dd4a11ff7e25dffdb301a8d}"

STAGE0="$1"
STAGE0_LIB="$2"
LLVM_PREFIX="$3"
TARGET="$4"
mkdir -p "$5"
OUTPUT="$(cd "$5" && pwd)"
mkdir -p "$6"
CACHE="$(cd "$6" && pwd)"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

test -x "$STAGE0"
test -f "$STAGE0_LIB/std/std.sig"
git -C "$ROOT" cat-file -e "$BRIDGE_REVISION^{commit}" || {
  echo "bridge revision $BRIDGE_REVISION is missing: check out the full history" >&2
  exit 1
}

case "$TARGET" in
  *-windows-*) BINARY=sig.exe ;;
  *) BINARY=sig ;;
esac

rm -rf "$CACHE/tree" "$OUTPUT/lib"
mkdir -p "$CACHE/tree"
git -C "$ROOT" archive "$BRIDGE_REVISION" | tar -x -C "$CACHE/tree"
cp -r "$ROOT/lib" "$OUTPUT/lib"
(cd "$CACHE/tree/lib/libc" && find . -type f) | while IFS= read -r file; do
  [ -e "$OUTPUT/lib/libc/$file" ] && continue
  mkdir -p "$OUTPUT/lib/libc/$(dirname "$file")"
  cp "$CACHE/tree/lib/libc/$file" "$OUTPUT/lib/libc/$file"
done
"${PYTHON:-python3}" "$ROOT/ci/bridge_tree.py" "$CACHE/tree" "$STAGE0_LIB"

# The C and C++ libraries, Clang's built-in headers and the runtime library stay those of the previous
# compiler, which knows how to build them. Only the compiler's own code uses the new standard library.
SB0_SIG_ROOT="$CACHE/tree" \
SIG_RELEASE_LIB_DIR="$(cd "$STAGE0_LIB" && pwd)" \
SIG_RELEASE_FLAGS="--stack 67108864" \
  bash "$ROOT/ci/build-self-hosted-release.sh" "$STAGE0" "$LLVM_PREFIX" "$TARGET" "$OUTPUT/bin/$BINARY" "$CACHE/build"
