#!/usr/bin/env bash
# Objects for Linux' eBPF: compiles test/bpf_kernel_probe.sig for every version and either order of
# bytes, and looks at the header and the sections. With `llvm-readelf`/`readelf` on PATH also at
# the relocations. BPF_LOAD=1 (root, bpftool): the running kernel's verifier has to accept it.
#
# Usage: test-bpf-kernel-target.sh SIG [SIG_SOURCE_ROOT]
set -euo pipefail

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: $0 SIG [SIG_SOURCE_ROOT]" >&2
  exit 2
fi
SIG="$(cd "$(dirname "$1")" && printf '%s/%s\n' "$PWD" "$(basename "$1")")"
ROOT="$(cd "${2:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"
TMP="$(mktemp -d "${RUNNER_TEMP:-/tmp}/sig-bpf-kernel.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

bytes() { od -An -v -tx1 -j"$2" -N"$3" "$1" | tr -d ' \n'; }

for arch in bpfel bpfeb; do
  for cpu in v1 v2 v3 v4; do
    out="$TMP/$arch-$cpu.o"
    "$SIG" build-obj -target "$arch-freestanding" -mcpu "$cpu" -OReleaseSmall ${BPF_SIG_FLAGS:--fno-llvm} \
      --Sig-lib-dir "$ROOT/lib" --cache-dir "$TMP/cache" --global-cache-dir "$TMP/global-cache" \
      -femit-bin="$out" "$ROOT/test/bpf_kernel_probe.sig"
    test "$(bytes "$out" 0 4)" = 7f454c46
    if [ "$arch" = bpfel ]; then
      test "$(bytes "$out" 4 2)" = 0201
      test "$(bytes "$out" 16 4)" = 0100f700 # ET_REL, EM_BPF
      btf=9feb01
    else
      test "$(bytes "$out" 4 2)" = 0202
      test "$(bytes "$out" 16 4)" = 000100f7
      btf=eb9f01
    fi
    for name in license .maps .bss .rodata .text .BTF .BTF.ext .symtab \
      .reltracepoint/syscalls/sys_enter_execve counts next_programs count copied; do
      grep -aqF "$name" "$out" || { echo "bpf-kernel: $arch $cpu: no $name" >&2; exit 1; }
    done
    od -An -v -tx1 "$out" | tr -d ' \n' | grep -q "$btf" || { echo "bpf-kernel: $arch $cpu: no BTF" >&2; exit 1; }
    if command -v readelf >/dev/null 2>&1; then
      readelf -SrW "$out" >"$TMP/readelf.txt" 2>&1 || { cat "$TMP/readelf.txt" >&2; exit 1; }
    fi
    if [ "${BPF_LOAD:-0}" = 1 ] && [ "$arch" = bpfel ]; then
      bpftool btf dump file "$out" >/dev/null
      bpftool prog loadall "$out" "/sys/fs/bpf/sig-probe-$cpu"
      rm -r "/sys/fs/bpf/sig-probe-$cpu"
    fi
    # The same in C, by the compiler's own front end.
    out="$TMP/$arch-$cpu-c.o"
    "$SIG" build-obj -target "$arch-freestanding" -mcpu "$cpu" -OReleaseSmall ${BPF_SIG_FLAGS:--fno-llvm} \
      --Sig-lib-dir "$ROOT/lib" --cache-dir "$TMP/cache" --global-cache-dir "$TMP/global-cache" \
      -femit-bin="$out" "$ROOT/test/bpf_kernel_probe.c"
    test "$(bytes "$out" 0 4)" = 7f454c46
    for name in license .maps .bss .rodata .BTF .BTF.ext c_counts c_next c_count max_entries; do
      grep -aqF "$name" "$out" || { echo "bpf-kernel: C, $arch $cpu: no $name" >&2; exit 1; }
    done
    od -An -v -tx1 "$out" | tr -d ' \n' | grep -q "$btf" || { echo "bpf-kernel: C, $arch $cpu: no BTF" >&2; exit 1; }
    if [ "${BPF_LOAD:-0}" = 1 ] && [ "$arch" = bpfel ]; then
      bpftool prog loadall "$out" "/sys/fs/bpf/sig-probe-c-$cpu"
      rm -r "/sys/fs/bpf/sig-probe-c-$cpu"
    fi
    echo "bpf-kernel: $arch $cpu passed"
  done
done
echo "bpf target contract passed: $SIG"
