#!/usr/bin/env bash
# Regression test for the shared LLVM-backed release command line. Uses a
# recording compiler so argument-vector behavior is tested without a full link.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p \
  "$TMP/bin" \
  "$TMP/llvm/include/llvm/Config" \
  "$TMP/llvm/lib" \
  "$TMP/source/src" \
  "$TMP/source/lib/std" \
  "$TMP/zpm/src/opt" \
  "$TMP/zpm/src/archive" "$TMP/zpm/src/pdb" "$TMP/zpm/src/assembler" "$TMP/zpm/src/cxx"

touch "$TMP/llvm/include/llvm/Config/llvm-config.h"
touch "$TMP/llvm/lib/libLLVMCore.a"
touch "$TMP/zpm/src/opt/opt.sig" "$TMP/zpm/src/archive/archive.sig" "$TMP/zpm/src/pdb/pdb.sig" "$TMP/zpm/src/assembler/assembler.sig" "$TMP/zpm/src/cxx/cxx.sig" "$TMP/source/src/main.sig" "$TMP/source/lib/std/std.sig"

cat > "$TMP/source/build.sig" <<'EOF'
const zig_version: std.SemanticVersion = .{ .major = 0, .minor = 18, .patch = 0 };
const sig_version_string = "0.3.1";
EOF

cat > "$TMP/bin/recording-sig" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$FAKE_ARGS_OUT"
output=""
for arg in "$@"; do
  case "$arg" in
    -femit-bin=*) output="${arg#-femit-bin=}" ;;
  esac
done
test -n "$output"
mkdir -p "$(dirname "$output")"
case "$FAKE_TARGET" in
  x86_64-windows-gnu) printf '\115\132' > "$output" ;;
  *) printf '\177ELF' > "$output" ;;
esac
EOF

cat > "$TMP/bin/file" <<'EOF'
#!/usr/bin/env bash
case "$FAKE_TARGET" in
  aarch64-macos-none) echo "$1: Mach-O 64-bit executable arm64" ;;
  x86_64-windows-gnu) echo "$1: PE32+ executable x86-64" ;;
  *) echo "$1: ELF 64-bit LSB executable x86-64" ;;
esac
EOF
chmod +x "$TMP/bin/recording-sig" "$TMP/bin/file"

run_probe() {
  local target="$1"
  local args="$TMP/${target}.args"
  PATH="$TMP/bin:$PATH" \
    FAKE_ARGS_OUT="$args" \
    FAKE_TARGET="$target" \
    SB0_SIG_ROOT="$TMP/source" \
    SIG_ZPM_DIR="$TMP/zpm" \
    "$ROOT/ci/build-self-hosted-release.sh" \
      "$TMP/bin/recording-sig" \
      "$TMP/llvm" \
      "$target" \
      "$TMP/out/$target/sig" \
      "$TMP/cache/$target"
  echo "$args"
}

mac_args="$(run_probe aarch64-macos-none | tail -1)"
if grep -qFx -- '-lole32' "$mac_args"; then
  echo "macOS release received Windows link libraries" >&2
  exit 1
fi
grep -qFx -- '-fno-lld' "$mac_args" || {
  echo "macOS release did not select the native Mach-O linker" >&2
  exit 1
}
if grep -qFx -- '-flld' "$mac_args"; then
  echo "macOS release selected unsupported Mach-O LLD" >&2
  exit 1
fi

windows_args="$(run_probe x86_64-windows-gnu | tail -1)"
grep -qFx -- '-flld' "$windows_args" || {
  echo "Windows release did not select LLD" >&2
  exit 1
}
grep -qFx -- "-Msig_opt=$TMP/zpm/src/opt/opt.sig" "$windows_args" || {
  echo "Windows release has no optimizer" >&2
  exit 1
}
grep -qFx -- "-Msig_archive=$TMP/zpm/src/archive/archive.sig" "$windows_args" || {
  echo "Windows release has no archive library" >&2
  exit 1
}
grep -qFx -- "-Msig_pdb=$TMP/zpm/src/pdb/pdb.sig" "$windows_args" || {
  echo "Windows release cannot write PDB files" >&2
  exit 1
}
grep -qFx -- "-Msig_asm=$TMP/zpm/src/assembler/assembler.sig" "$windows_args" || {
  echo "Windows release has no assembler" >&2
  exit 1
}
grep -qFx -- "-Msig_cxx=$TMP/zpm/src/cxx/cxx.sig" "$windows_args" || {
  echo "Windows release has no C++ front end" >&2
  exit 1
}
# What the two import, in front of the module as `--dep`.
for pair in "-Msig_asm=$TMP/zpm/src/assembler/assembler.sig|opt=sig_opt" "-Msig_cxx=$TMP/zpm/src/cxx/cxx.sig|assembler=sig_asm"; do
  grep -B1 -Fx -- "${pair%|*}" "$windows_args" | grep -qFx -- "${pair#*|}" || {
    echo "Windows release: a module is missing its import ${pair#*|}" >&2
    exit 1
  }
done
for flag in -lole32 -luuid -lversion -ladvapi32 -lshell32 -luser32 -lws2_32; do
  grep -qFx -- "$flag" "$windows_args" || {
    echo "Windows release is missing $flag" >&2
    exit 1
  }
done

echo "shared release builder optional-argument probes passed"
