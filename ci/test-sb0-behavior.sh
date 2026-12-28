#!/usr/bin/env bash
# Run the language tests (test/behavior.sig) on the native aarch64-sb0 backend, as SB0K images under
# QEMU: release modes with the optimizer and without it.
set -euo pipefail
if [[ $# != 2 ]]; then
  echo "usage: $0 SIG WORK" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIG="$(realpath "$1")"
mkdir -p "$2"
WORK="$(realpath "$2")"
QEMU="${SB0_QEMU:-qemu-system-aarch64}"
cd "$ROOT"
# compiler_rt exports nothing in a test build, because it is linked from outside elsewhere. Here it is
# part of the image.
rm -rf "$WORK/lib"
cp -r lib "$WORK/lib"
sed -i 's/if (!builtin.is_test) @export(func, .{/@export(func, .{/' "$WORK/lib/compiler_rt.sig"
grep -q '^    @export(func, \.{' "$WORK/lib/compiler_rt.sig"

run() {
  local mode="$1" optimizer="$2" name="$1-$2"
  SIG_OPTIMIZER="$optimizer" "$SIG" test test/behavior.sig --test-runner test/sb0_behavior_runner.sig --test-no-exec \
    -target aarch64-sb0 -mcpu=baseline "-O$mode" --Sig-lib-dir "$WORK/lib" --script test/sb0_runner.ld \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables -fstrip -fcompiler-rt \
    --cache-dir "$WORK/cache-$name" "-femit-bin=$WORK/$name.sb0k" >"$WORK/$name.build.log" 2>&1 || {
    echo "$name does not compile:" >&2
    tail -40 "$WORK/$name.build.log" >&2
    return 1
  }
  python3 - "$QEMU" "$WORK/$name.sb0k" "$WORK/$name.serial.log" "$name" <<'PY'
import pathlib, re, struct, subprocess, sys, time

qemu, image, log, name = sys.argv[1:]
entry = struct.unpack_from('<Q', pathlib.Path(image).read_bytes(), 16)[0]
log = pathlib.Path(log)
log.unlink(missing_ok=True)
base = 0x40200000
process = subprocess.Popen([
    qemu, '-machine', 'virt', '-cpu', 'cortex-a57', '-m', '128M', '-display', 'none', '-monitor', 'none',
    '-serial', f'file:{log}', '-no-reboot', '-device', f'loader,file={image},addr={base:#x},force-raw=on',
    '-device', f'loader,addr={base + entry:#x},cpu-num=0',
])
deadline = time.monotonic() + 240
text = ''
while time.monotonic() < deadline and process.poll() is None:
    time.sleep(0.2)
    text = log.read_text(errors='replace') if log.exists() else ''
    if '\nEND\n' in text or 'SB0-PROBE-FAULT' in text:
        time.sleep(0.2)
        text = log.read_text(errors='replace')
        break
process.kill()
process.wait()
lines = text.split('\n')
failed = [lines[i - 1][2:] for i, line in enumerate(lines) if line == 'FAILED']
done = re.search(r'^DONE ok (\d+) skip (\d+) bad (\d+)$', text, re.M)
for test in failed:
    print(f'{name}: failed: {test}')
if not done:
    print(f'{name}: stopped: ' + ' | '.join(line for line in lines[-6:] if line))
    sys.exit(1)
print(f'{name}: {done[1]} passed, {done[2]} skipped, {done[3]} failed')
sys.exit(done[3] != '0' or int(done[1]) < 1500)
PY
}
declare -a jobs=()
for variant in ReleaseFast:on ReleaseFast:off ReleaseSafe:on ReleaseSafe:off; do
  run "${variant%:*}" "${variant#*:}" &
  jobs+=($!)
  if ((${#jobs[@]} % ${SB0_JOBS:-2} == 0)); then wait "${jobs[-1]}" || true; fi
done
status=0
for job in "${jobs[@]}"; do wait "$job" || status=1; done
exit "$status"
