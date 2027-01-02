#!/usr/bin/env bash
# Build a small native AArch64/SB0 compiler for this machine with the published Sig bootstrap: only what
# ARM64 programs need, so that it is built fast. SIG_DEV=full puts in every processor and command.
# Everything else is as in ci/build-compiler.sh.
set -euo pipefail
if [[ $# != 3 ]]; then
  echo "usage: $0 BOOTSTRAP OUTPUT CACHE" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The `version` output names the revision that the compiler was built from.
REVISION="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) target=x86_64-linux-musl ;;
  Linux-aarch64 | Linux-arm64) target=aarch64-linux-musl ;;
  MINGW*-x86_64 | MSYS*-x86_64) target=x86_64-windows-gnu ;;
  *) echo "no compiler for $(uname -sm)" >&2; exit 1 ;;
esac
SIG_DEV="${SIG_DEV:-aarch64-linux}" SIG_VERSION_SUFFIX="-sb0-native.$REVISION" \
  bash "$ROOT/ci/build-compiler.sh" "$1" "$target" "$2" "$3"
"$2" version
