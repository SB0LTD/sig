#!/usr/bin/env bash
# Pack a compiler and its library as the archive of a release, with its checksum and provenance.
#
# Usage: package-release.sh VERSION PLATFORM COMPILER DEST
#   VERSION   without `sig-`, for example 0.7.2-zig0.18.0.0123abc
#   PLATFORM  x86_64-linux, aarch64-linux, aarch64-macos (.tar.xz) or x86_64-windows (.zip)
#   DEST      a directory that does not have this archive yet
# Environment: SIG_VERSION, BOOTSTRAP_TAG, SOURCE_COMMIT and WORKFLOW_RUN go into the provenance.
set -euo pipefail
if [[ $# != 4 ]]; then
  sed -n '2,8p' "$0" >&2
  exit 2
fi
VERSION="$1" PLATFORM="$2"
COMPILER="$(realpath "$3")"
mkdir -p "$4"
DEST="$(realpath "$4")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${SIG_VERSION:?}" "${BOOTSTRAP_TAG:?}" "${SOURCE_COMMIT:?}" "${WORKFLOW_RUN:?}"

name="sig-$VERSION-$PLATFORM"
case "$PLATFORM" in
  *-linux) target="$PLATFORM-musl" binary=sig archive="$name.tar.xz" ;;
  *-macos) target="$PLATFORM-none" binary=sig archive="$name.tar.xz" ;;
  *-windows) target="$PLATFORM-gnu" binary=sig.exe archive="$name.zip" ;;
  *) echo "unknown platform $PLATFORM" >&2; exit 2 ;;
esac
# 7z would add to an archive that is there already.
if [[ -e "$DEST/$archive" ]]; then
  echo "$DEST/$archive exists already" >&2
  exit 1
fi
work="$(mktemp -d)"
mkdir -p "$work/$name/bin" "$work/$name/tools"
cp "$COMPILER" "$work/$name/bin/$binary"
chmod 755 "$work/$name/bin/$binary"
# Called as `Sig` the compiler reports the version of the language base alone. Only Linux gets a second
# name: file systems of macOS and Windows take sig and Sig for the same file, and extraction would fail.
if [[ "$PLATFORM" == *-linux ]]; then ln "$work/$name/bin/sig" "$work/$name/bin/Sig"; fi
cp -R "$ROOT/lib" "$work/$name/lib"
cp -R "$ROOT/tools/sig_build" "$work/$name/tools/sig_build"

cd "$work"
case "$archive" in
  *.tar.xz) XZ_OPT=-T0 tar -cJf "$DEST/$archive" "$name" ;;
  *.zip) 7z a -tzip -mx=9 "$DEST/$archive" "$name" >/dev/null ;;
esac
cd "$DEST"
sha256sum "$archive" > "$archive.sha256"
cat > "$archive.provenance.txt" <<EOF
schema=sb0.sig.release-artifact.v1
artifact=$archive
platform=$PLATFORM
target=$target
sig_version=$SIG_VERSION
source_commit=$SOURCE_COMMIT
zpm_commit=$(tr -d ' \r\n' < "$ROOT/ci/zpm.commit")
bootstrap_tag=$BOOTSTRAP_TAG
workflow_run=$WORKFLOW_RUN
EOF

# What a user gets out of it is what went in.
mkdir "$work/check"
case "$archive" in
  *.tar.xz) tar -xJf "$archive" -C "$work/check" ;;
  *.zip) 7z x -o"$work/check" "$archive" >/dev/null ;;
esac
diff -r "$work/$name" "$work/check/$name"
sha256sum --check --strict "$archive.sha256"
ls -l "$archive"
