#!/usr/bin/env bash
# Test of ci/build-compiler.sh with a compiler that only records its arguments: what every release is
# built with, and that a file of the wrong kind is refused.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/source/src" "$TMP/source/lib/std"
for file in opt/opt archive/archive pdb/pdb assembler/assembler cxx/cxx; do
  mkdir -p "$TMP/zpm/src/${file%/*}"
  : > "$TMP/zpm/src/$file.sig"
done
cat > "$TMP/source/build.sig" <<'EOF'
const zig_version: std.SemanticVersion = .{ .major = 0, .minor = 18, .patch = 2 };
const sig_version_string = "0.3.1";
EOF

# Writes the beginning of a program for the target that it was asked for, or for $FAKE_TARGET.
cat > "$TMP/bin/sig" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$RECORD"
target="" output=""
while (($#)); do
  case "$1" in
    -target) target="$2" ;;
    -femit-bin=*) output="${1#-femit-bin=}" ;;
  esac
  shift
done
zeros() { head -c "$1" /dev/zero; }
case "${FAKE_TARGET:-$target}" in
  x86_64-linux-*) printf '\177ELF'; zeros 14; printf '\076\000' ;;
  aarch64-linux-*) printf '\177ELF'; zeros 14; printf '\267\000' ;;
  aarch64-macos-*) printf '\317\372\355\376\014\000\000\001' ;;
  x86_64-macos-*) printf '\317\372\355\376\007\000\000\001' ;;
  x86_64-windows-*) printf 'MZ'; zeros 58; printf '\000\001\000\000'; zeros 192; printf 'PE\000\000\144\206' ;;
  aarch64-windows-*) printf 'MZ'; zeros 58; printf '\000\001\000\000'; zeros 192; printf 'PE\000\000\144\252' ;;
esac > "$output"
EOF
chmod +x "$TMP/bin/sig"

build() {
  RECORD="$TMP/$1.args" SB0_SIG_ROOT="$TMP/source" SIG_ZPM_DIR="$TMP/zpm" \
    bash "$ROOT/ci/build-compiler.sh" "$TMP/bin/sig" "$1" "$TMP/out/$1/sig" "$TMP/cache/$1" > "$TMP/$1.log" 2>&1
}
has() { grep -qFx -- "$2" "$TMP/$1.args" || { echo "$1: the build has no argument $2" >&2; exit 1; }; }

for target in x86_64-linux-musl aarch64-linux-musl aarch64-macos-none x86_64-macos-none x86_64-windows-gnu aarch64-windows-gnu; do
  build "$target" || { echo "$target: the build failed" >&2; cat "$TMP/$target.log" >&2; exit 1; }
  for argument in -OReleaseFast -fstrip -fno-llvm -fno-lld 62914560 "$target" "--Sig-lib-dir" \
    "-Msig_opt=$TMP/zpm/src/opt/opt.sig" "-Msig_archive=$TMP/zpm/src/archive/archive.sig" \
    "-Msig_pdb=$TMP/zpm/src/pdb/pdb.sig" "-Msig_asm=$TMP/zpm/src/assembler/assembler.sig" \
    "-Msig_cxx=$TMP/zpm/src/cxx/cxx.sig"; do
    has "$target" "$argument"
  done
  # What two modules import stands in front of them as `--dep`.
  for pair in "-Msig_asm=$TMP/zpm/src/assembler/assembler.sig|opt=sig_opt" "-Msig_cxx=$TMP/zpm/src/cxx/cxx.sig|pdb=sig_pdb"; do
    grep -B1 -Fx -- "${pair%|*}" "$TMP/$target.args" | grep -qFx -- "${pair#*|}" || {
      echo "$target: a module is missing its import ${pair#*|}" >&2
      exit 1
    }
  done
  if grep -E '^-l|\.cpp$|^-cflags$|^-fllvm$|^-flld$' "$TMP/$target.args" | grep -qvFx -- -lc; then
    echo "$target: the build links a library or compiles C++" >&2
    exit 1
  fi
done

# The C library: that of the source, or that of an installed compiler.
has x86_64-linux-musl "$(cd "$TMP/source" && pwd)/lib"
mkdir -p "$TMP/lib/std"
touch "$TMP/lib/c.sig" "$TMP/lib/std/std.sig"
build x86_64-linux-musl
has x86_64-linux-musl "$(cd "$TMP/lib" && pwd)"
rm -r "$TMP/lib"

options="$TMP/cache/x86_64-linux-musl/build_options.sig"
grep -qFx 'pub const sig_version: [:0]const u8 = "0.3.1";' "$options"
grep -qFx 'pub const version: [:0]const u8 = "0.18.2";' "$options"
grep -qF '.major = 0, .minor = 18, .patch = 2 }' "$options"
grep -qF ' = .@"full";' "$options"
SIG_DEV=aarch64-linux SIG_VERSION_SUFFIX=-sb0-native.0123abc build x86_64-linux-musl
grep -qFx 'pub const sig_version: [:0]const u8 = "0.3.1-sb0-native.0123abc";' "$options"
grep -qF ' = .@"aarch64-linux";' "$options"

if FAKE_TARGET=aarch64-linux-musl build x86_64-linux-musl; then
  echo "a program for another processor was accepted" >&2
  exit 1
fi
if build sparc-linux-musl; then
  echo "a target without a release was accepted" >&2
  exit 1
fi
echo "ci/build-compiler.sh: all tests passed"
