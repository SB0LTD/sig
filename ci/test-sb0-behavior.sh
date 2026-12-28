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
part = log.with_suffix('.part')
base = 0x40200000


def boot(first):
    """Runs the image from test number `first` until it ends, stops or takes too long."""
    part.unlink(missing_ok=True)
    process = subprocess.Popen([
        qemu, '-machine', 'virt', '-cpu', 'cortex-a57', '-m', '128M', '-display', 'none', '-monitor', 'none',
        '-serial', f'file:{part}', '-no-reboot', '-device', f'loader,file={image},addr={base:#x},force-raw=on',
        '-device', f'loader,addr=0x47000000,data={first},data-len=4',
        '-device', f'loader,addr={base + entry:#x},cpu-num=0',
    ])
    size, changed, text = 0, time.monotonic(), ''
    while time.monotonic() < changed + 60 and process.poll() is None:
        time.sleep(0.2)
        text = part.read_text(errors='replace') if part.exists() else ''
        if len(text) != size:
            size, changed = len(text), time.monotonic()
        if '\nEND\n' in text or 'SB0-PROBE-FAULT' in text:
            time.sleep(0.2)
            text = part.read_text(errors='replace')
            break
    process.kill()
    process.wait()
    return text


first, stops, texts = 0, 0, []
while True:
    text = boot(first)
    texts.append(text)
    if re.search(r'^DONE ', text, re.M):
        break
    lines = text.split('\n')
    ran = sum(line.startswith('T ') for line in lines)
    stops += 1
    print(f'{name}: stopped: ' + ' | '.join(line for line in lines[-6:] if line and line != 'END')[-400:])
    # Go on after the test that stopped the image, so that one run shows every failure.
    if ran == 0 or stops == 40:
        break
    first += ran
log.write_text(''.join(texts))
lines = ''.join(texts).split('\n')
failed = [lines[i - 1][2:] for i, line in enumerate(lines) if line == 'FAILED']
for test in failed:
    print(f'{name}: failed: {test}')
count = sum(line.startswith('T ') for line in lines)
print(f'{name}: {count} tests run, {len(failed)} failed, {stops} stopped')
sys.exit(bool(failed) or stops != 0 or count < 1500)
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
