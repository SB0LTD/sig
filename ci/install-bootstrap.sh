#!/usr/bin/env bash
# Install the pinned Sig release (ci/bootstrap.env) for this machine.
#
# Usage: install-bootstrap.sh DIRECTORY
#
# Prints the path of the compiler as its last line; under GitHub Actions it also
# sets SIG for the steps that follow.
set -euo pipefail

directory="${1:?usage: install-bootstrap.sh DIRECTORY}"
root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=ci/bootstrap.env
source "$root/ci/bootstrap.env"

extension=tar.xz
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) target=x86_64-linux ;;
  Linux-aarch64 | Linux-arm64) target=aarch64-linux ;;
  Darwin-arm64) target=aarch64-macos ;;
  MINGW*-x86_64 | MSYS*-x86_64) target=x86_64-windows extension=zip ;;
  *) echo "no Sig release for $(uname -sm)" >&2; exit 1 ;;
esac
checksum="SHA256_${target//-/_}"
expected="${!checksum}"

if command -v cygpath >/dev/null; then directory="$(cygpath -m "$directory")"; fi
mkdir -p "$directory"
name="$BOOTSTRAP_TAG-$target"
archive="$directory/$name.$extension"
curl -fL --retry 3 "https://github.com/SB0LTD/sig/releases/download/$BOOTSTRAP_TAG/${archive##*/}" -o "$archive"
if command -v sha256sum >/dev/null; then sum=(sha256sum); else sum=(shasum -a 256); fi
actual="$("${sum[@]}" < "$archive" | awk '{ print $1 }')"
if [ "$actual" != "$expected" ]; then
  echo "checksum of ${archive##*/} is $actual, expected $expected" >&2
  exit 1
fi
if [ "$extension" = zip ]; then
  unzip -q "$archive" -d "$directory"
else
  tar -xJf "$archive" -C "$directory"
fi
rm "$archive"

compiler="$directory/$name/bin/sig"
if [ -f "$compiler.exe" ]; then compiler="$compiler.exe"; fi
"$compiler" version
if [ -n "${GITHUB_ENV:-}" ]; then echo "SIG=$compiler" >> "$GITHUB_ENV"; fi
echo "$compiler"
