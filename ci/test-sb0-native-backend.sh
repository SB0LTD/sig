#!/usr/bin/env bash
# Build and execute the aarch64-sb0 native backend runtime probes as SB0K images under QEMU.
# Every probe is built in ReleaseSafe (-fno-compiler-rt) and ReleaseSmall (unless its entry lists other
# modes), must print its PASS marker and must not print its FAIL marker or the SB0-PROBE-FAULT line of the
# shared boot (test/sb0_probe_boot.sig). The compile step runs under `timeout` so a compiler
# hang (for example a non-terminating FieldPartIterator request) fails the test instead of the job.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "usage: $0 SIG OUTPUT_DIRECTORY" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIG="$(realpath "$1")"
mkdir -p "$2"
WORK="$(realpath "$2")"
QEMU="${SB0_QEMU:-qemu-system-aarch64}"
COMPILE_TIMEOUT="${SB0_COMPILE_TIMEOUT:-120}"
cd "$ROOT"
# name|probe source|PASS marker (the FAIL marker is the PASS marker with PASS replaced by FAIL)[|modes|seconds|flags]
# flags: `mt` builds with -fno-single-threaded (threadlocal variables), `sig` gives the probe the `sig`
# module (lib/sig/sig.sig), `rt` links compiler_rt in ReleaseSafe too (memcpy for large vectors; this
# also builds compiler_rt itself in ReleaseSafe, which needs the wide int_cast_safe expansion). The wide integer and OS layer probes need compiler_rt helpers, so they only
# run in ReleaseSmall.
PROBES=(
  "database|test/sb0_database_codegen_probe.sig|SB0-DATABASE-CODEGEN-PASS"
  "partsplit|test/sb0_partsplit_probe.sig|SB0-PARTSPLIT-PASS"
  "float-eu|test/sb0_float_errunion_probe.sig|SB0-FLOAT-EU-PASS"
  "eu-opt|test/sb0_errunion_optional_probe.sig|SB0-EU-OPT-PASS"
  "aggregate|test/sb0_aggregate_load_probe.sig|SB0-AGG-PASS"
  "global-field|test/sb0_global_field_ptr_probe.sig|SB0-GFIELD-PASS"
  "optional-array|test/sb0_optional_array_probe.sig|SB0-OPTARR-PASS"
  "log-header|test/sb0_log_header_probe.sig|SB0-LOGHDR-PASS"
  "const-byte|test/sb0_const_byte_run_probe.sig|SB0-CONSTBYTE-PASS"
  "overflow|test/sb0_overflow_probe.sig|SB0-OVF-PASS"
  "enum|test/sb0_enum_codegen_probe.sig|SB0-TAGNAME-PASS"
  "sat|test/sb0_saturating_probe.sig|SB0-SAT-PASS"
  "wide|test/sb0_wide_int_probe.sig|SB0-WIDE-PASS|ReleaseSmall|90"
  "vector|test/sb0_vector_probe.sig|SB0-VECTOR-PASS|ReleaseSafe ReleaseSmall|30|rt"
  "builtins|test/sb0_builtins_probe.sig|SB0-BUILTINS-PASS|ReleaseSafe ReleaseSmall Debug|30|rt"
  "os-layer|test/sb0_os_layer_probe.sig|SB0-OSLAYER-PASS|ReleaseSmall|20|mt sig"
)
for entry in "${PROBES[@]}"; do
  IFS='|' read -r name source marker modes limit flags <<<"$entry"
  # SB0_PROBES="name name ..." runs only those probes (and skips the negative test).
  if [[ -n "${SB0_PROBES:-}" && " $SB0_PROBES " != *" $name "* ]]; then continue; fi
  modes="${modes:-ReleaseSafe ReleaseSmall}"
  limit="${limit:-8}"
  for mode in $modes; do
    image="$WORK/$name-$mode.sb0k"
    runtime=()
    if [[ "$mode" == ReleaseSafe ]]; then runtime=(-fno-compiler-rt); fi
    module=()
    roots=("$source")
    for flag in ${flags:-}; do
      case "$flag" in
        mt) module+=(-fno-single-threaded) ;;
        rt) runtime=() ;;
        sig) roots=(--dep sig "-Mroot=$source" "-Msig=$ROOT/lib/sig/sig.sig") ;;
        *) echo "unknown probe flag $flag" >&2; exit 2 ;;
      esac
    done
    timeout "$COMPILE_TIMEOUT" "$SIG" build-exe \
      -target aarch64-sb0 -mcpu=baseline "-O$mode" \
      --Sig-lib-dir "$ROOT/lib" --script test/sb0_runner.ld \
      -fno-stack-check -fno-stack-protector -fno-unwind-tables -fstrip "${runtime[@]}" "${module[@]}" \
      --cache-dir "$WORK/cache-$name-$mode" "${roots[@]}" "-femit-bin=$image"
    python3 - "$QEMU" "$image" "$WORK/$name-$mode.serial.log" "$marker" "$limit" <<'PY'
import os, pathlib, select, struct, subprocess, sys, time
qemu, path, log, marker, limit = sys.argv[1:]
limit = float(limit)
assert marker.endswith('-PASS')
fail_marker = marker[:-len('PASS')] + 'FAIL'
data = pathlib.Path(path).read_bytes()
assert data[:4] == b'SB0K' and len(data) >= 64
assert struct.unpack_from('<HHH', data, 4) == (1, 64, 1)
entry, size = struct.unpack_from('<QQ', data, 16)
assert size == len(data) and 64 <= entry < size
command = [qemu, '-machine', 'virt', '-cpu', 'cortex-a57', '-m', '128M',
           '-display', 'none', '-monitor', 'none', '-serial', 'stdio', '-no-reboot',
           '-device', f'loader,file={path},addr=0x40200000,force-raw=on',
           '-device', f'loader,addr={0x40200000 + entry:#x},cpu-num=0']
process = subprocess.Popen(command, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
# Read the serial output until the probe reports (the probes park after the marker) or the time limit ends.
output = b''
deadline = time.monotonic() + limit
while time.monotonic() < deadline:
    ready, _, _ = select.select([process.stdout], [], [], 0.2)
    if ready:
        chunk = os.read(process.stdout.fileno(), 65536)
        if not chunk:
            break
        output += chunk
        if (marker + '\n').encode() in output or b'mismatches=' in output:
            break
        # test/sb0_probe_boot.sig reports any exception on one line and parks.
        fault = output.find(b'SB0-PROBE-FAULT')
        if fault >= 0 and b'\n' in output[fault:]:
            break
    elif process.poll() is not None:
        break
process.terminate()
try:
    rest, errors = process.communicate(timeout=3)
except subprocess.TimeoutExpired:
    process.kill()
    rest, errors = process.communicate(timeout=3)
output += rest
pathlib.Path(log).write_bytes(output + errors)
assert (marker + '\n').encode() in output, (output, errors)
assert fail_marker.encode() not in output, output
assert b'SB0-PROBE-FAULT' not in output, output
print(f'native backend probe passed: {path}')
PY
  done
done

# With SB0_PROBES set the negative tests run only when SB0_NEGATIVE=1 (SB0_PROBES=none runs just them).
if [[ -n "${SB0_PROBES:-}" && "${SB0_NEGATIVE:-0}" != 1 ]]; then exit 0; fi

# Vectors of elements that are neither whole bytes nor 1, 2 or 4 bits (`u12`) have no element access in
# the aarch64-sb0 backend: they must be rejected with a diagnostic naming the vector type (compiler exit
# status 1), not crash the compiler.
cat >"$WORK/vector_u12.sig" <<'SIG'
const std = @import("std");
pub const panic = std.debug.no_panic;
export fn _start() callconv(.c) noreturn {
    var a: @Vector(4, u12) = .{ 1, 2, 3, 4 };
    _ = &a;
    const r: [4]u12 = a +% a;
    while (r[0] == 0) {}
    while (true) {}
}
SIG
set +e
negative_output="$(timeout "$COMPILE_TIMEOUT" "$SIG" build-exe "$WORK/vector_u12.sig" \
  -target aarch64-sb0 -mcpu=baseline -OReleaseSmall --Sig-lib-dir "$ROOT/lib" --script test/sb0_runner.ld \
  -fno-stack-check -fno-stack-protector -fno-unwind-tables -fstrip \
  --cache-dir "$WORK/cache-vector-u12" "-femit-bin=$WORK/vector_u12.sb0k" 2>&1)"
negative_status=$?
set -e
if [[ "$negative_status" != 1 ]] || ! grep -Eq 'error:.*Vector\(4, u12\)' <<<"$negative_output"; then
  echo "a vector of u12 must fail with a diagnostic (status $negative_status):" >&2
  echo "$negative_output" >&2
  exit 1
fi
echo "native backend negative test passed: a vector of u12 is rejected"

# The SB0 linker refuses images that cannot run: a call to an extern that nothing defines, and an SB0X
# executable with no entry point. Each must fail with its diagnostic and leave no image (an empty file).
expect_link_error() {
  local name="$1" pattern="$2"
  set +e
  link_output="$(timeout "$COMPILE_TIMEOUT" "$SIG" build-exe "$WORK/$name.sig" \
    -target aarch64-sb0 -mcpu=baseline -OReleaseSmall --Sig-lib-dir "$ROOT/lib" \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables -fstrip \
    --cache-dir "$WORK/cache-$name" "-femit-bin=$WORK/$name.sbx" 2>&1)"
  link_status=$?
  set -e
  if [[ "$link_status" == 0 ]] || ! grep -Eq "$pattern" <<<"$link_output" || [[ -s "$WORK/$name.sbx" ]]; then
    echo "$name must fail to link with /$pattern/ (status $link_status):" >&2
    echo "$link_output" >&2
    exit 1
  fi
  echo "native backend negative test passed: $name"
}
cat >"$WORK/link_undefined.sig" <<'SIG'
const std = @import("std");
pub const panic = std.debug.no_panic;
extern fn sb0NothingDefinesThis(x: u64) u64;
export fn _start() callconv(.c) noreturn {
    var x: u64 = 1;
    _ = &x;
    while (sb0NothingDefinesThis(x) != 0) {}
    while (true) {}
}
SIG
expect_link_error link_undefined 'undefined SB0 symbol: sb0NothingDefinesThis'
cat >"$WORK/link_no_entry.sig" <<'SIG'
const std = @import("std");
pub const panic = std.debug.no_panic;
export fn notTheEntry() callconv(.c) u64 {
    return 7;
}
SIG
expect_link_error link_no_entry 'SB0X executable has no entry point'
