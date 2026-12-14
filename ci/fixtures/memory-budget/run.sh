#!/usr/bin/env bash
# Build the memory-budget fixture with this checkout's build runner and prove:
#   - a low budget runs two steps one after the other that otherwise overlap;
#   - the budget comes from --maxrss, then SIG_BUILD_MAXRSS, then 3/4 of the
#     memory available at start, and -j applies next to it;
#   - a child's peak memory is measured, shown, kept in the cache directory
#     (also for a step that fails) and used as the next run's estimate;
#   - a step that uses more than its estimate holds back further steps;
#   - a project default replaces the built-in guess on a cold cache;
#   - four equal memory-heavy steps run all at once without a budget and two
#     at a time with one, once their peaks have been measured;
#   - two builds started side by side share one budget: the second build's
#     step waits for the first build's, and does not with sharing turned off.
#
#   run.sh <sig compiler> <lib directory of the checkout> <work directory>
set -euo pipefail

sig="$1"
lib="$2"
work="$3"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

project="$work/memory-budget"
cache="$work/memory-budget-cache"
global_cache="$work/memory-budget-global-cache"
rm -rf "$project" "$cache" "$cache-a" "$cache-b"
mkdir -p "$project"
cp "$here"/*.sig "$project/"
cd "$project"
unset SIG_BUILD_MAXRSS
# A ledger of the fixture's own: builds elsewhere on this machine must not
# change what these builds decide.
export SIG_BUILD_SHARED_BUDGET="$work/memory-budget-ledger.bin"
rm -f "$SIG_BUILD_SHARED_BUDGET"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# build <log> <cache dir> <arguments...>: a verbose build, its output kept.
build() {
  local log="$1" cache_dir="$2"
  shift 2
  "$sig" build "$@" --verbose --Sig-lib-dir "$lib" --cache-dir "$cache_dir" --global-cache-dir "$global_cache" >"$log" 2>&1
}

# expect <log> <pattern> <what>: the log has a line matching the pattern.
expect() {
  grep -E -- "$2" "$1" || {
    cat "$1"
    fail "$3 (no line matching: $2)"
  }
}

echo "== a roomy budget: the two 600 MiB steps run together"
build roomy.log "$cache" overlap-check --maxrss 4G -Dexpect=overlap || { cat roomy.log; fail "roomy build"; }
expect roomy.log '^memory budget: 4096 MiB \(--maxrss\), [0-9]+ jobs' "the budget in force is printed"
expect roomy.log '^overlap-check: hold-a and hold-b ran together' "the steps overlap"

echo "== a low budget: one after the other"
build tight.log "$cache" overlap-check --maxrss 1G -Dexpect=serial || { cat tight.log; fail "tight build"; }
expect tight.log '^memory budget: 1024 MiB \(--maxrss\)' "the budget in force is printed"
expect tight.log '^  WAIT:  hold-b \(memory: needs 600 MiB, 600 of 1024 MiB in use by 1 running\)' "the step held back says why"
expect tight.log '^overlap-check: hold-a and hold-b ran one after the other' "the steps are serialized"

echo "== the environment variable, and the flag over it"
SIG_BUILD_MAXRSS=1G build env.log "$cache" overlap-check -Dexpect=serial || { cat env.log; fail "SIG_BUILD_MAXRSS build"; }
expect env.log '^memory budget: 1024 MiB \(SIG_BUILD_MAXRSS\)' "the variable sets the budget"
SIG_BUILD_MAXRSS=1G build flag.log "$cache" overlap-check --maxrss=4G -Dexpect=overlap || { cat flag.log; fail "flag over variable"; }
expect flag.log '^memory budget: 4096 MiB \(--maxrss\)' "the flag wins over the variable"

echo "== no flag, no variable: three quarters of the available memory"
# Whether the two steps overlap here depends on the machine, so only the
# budget line is checked: the figure and what it was derived from.
build default.log "$cache" overlap-check || { cat default.log; fail "default budget build"; }
expect default.log '^memory budget: [0-9]+ MiB \(3/4 of [0-9]+ MiB available\)' "the default budget and its basis are printed"
available_mib="$(sed -n 's/^memory budget: [0-9]* MiB (3\/4 of \([0-9]*\) MiB available).*/\1/p' default.log)"
budget_mib="$(sed -n 's/^memory budget: \([0-9]*\) MiB (3\/4 of .*/\1/p' default.log)"
test "$available_mib" -ge 256 || fail "implausible available memory: $available_mib MiB"
# 3/4, within the rounding of whole mebibytes.
test "$budget_mib" -ge $((available_mib * 3 / 4 - 2)) && test "$budget_mib" -le $((available_mib * 3 / 4 + 2)) ||
  fail "budget $budget_mib MiB is not 3/4 of $available_mib MiB"

echo "== -j applies next to the budget"
build jobs.log "$cache" overlap-check -j1 --maxrss 4G -Dexpect=serial || { cat jobs.log; fail "-j1 build"; }
expect jobs.log '^  WAIT:  hold-b \(jobs: 1 of 1 running\)' "the step held back by -j says so"

echo "== --maxrss 0: no limit; a malformed size is refused"
build none.log "$cache" overlap-check --maxrss 0 -Dexpect=overlap || { cat none.log; fail "--maxrss 0 build"; }
expect none.log '^memory budget: none \(--maxrss\)' "no limit is printed as such"
if build bad.log "$cache" overlap-check --maxrss 12Q; then
  cat bad.log
  fail "--maxrss 12Q was accepted"
fi
expect bad.log "invalid --maxrss '12Q'" "a malformed size is explained"

echo "== a step that outgrows its estimate holds back the next one"
build held.log "$cache" live-check --maxrss 400M -Dexpect-live=held || { cat held.log; fail "live correction build"; }
expect held.log '^  START: hog \(estimate 2048 MiB, default' "a compile without history uses the built-in default"
expect held.log '^  START: hog-big \(estimate 16 MiB, declared' "the declared estimate is used"
expect held.log '^  GROW:  hog-big uses [0-9]+ MiB, above its estimate of 16 MiB' "the growth is seen while the child runs"
expect held.log '^  WAIT:  late \(memory: needs 200 MiB, [0-9]+ of 400 MiB in use by 1 running\)' "the next step waits for it"
expect held.log '^live-check: late started after hog-big finished' "late was held back"
peak="$(sed -n 's/^  DONE:  hog-big (peak \([0-9]*\) MiB, estimate 16 MiB)$/\1/p' held.log)"
test -n "$peak" || { cat held.log; fail "hog-big's measured peak was not printed"; }
test "$peak" -ge 300 || fail "hog-big held 300 MiB but its measured peak is $peak MiB"
test "$peak" -le 340 || fail "hog-big held 300 MiB but its measured peak is $peak MiB"
echo "hog-big: measured peak $peak MiB (held 300 MiB)"
test -f "$cache/step_rss.bin" || fail "no step_rss.bin in the cache directory"

echo "== with room, the same step is not held back; the compile now has a measured estimate"
build free.log "$cache" live-check --maxrss 4G -Dexpect-live=free || { cat free.log; fail "control build"; }
expect free.log '^live-check: late started while hog-big was running' "late runs beside hog-big"
expect free.log '^  START: hog \(estimate [0-9]+ MiB, measured last run' "the measured peak is the estimate"
expect free.log '^step peaks loaded: [1-9][0-9]* entries' "the peak file is read"

echo "== a failed step's peak is kept"
if build fail-1.log "$cache" hog-fail --maxrss 4G; then
  cat fail-1.log
  fail "hog-fail did not fail"
fi
expect fail-1.log '^  PEAK:  hog-fail reached [0-9]+ MiB before it failed' "the peak of the failed step is printed"
if build fail-2.log "$cache" hog-fail --maxrss 4G; then fail "hog-fail did not fail"; fi
expect fail-2.log '^  START: hog-fail \(estimate 3[0-9][0-9] MiB, measured last run' "the failed run's peak is the next estimate"

echo "== no history (the peak file removed): the built-in default, then the project's own"
rm -f "$cache/step_rss.bin"
build cold-a.log "$cache" units --maxrss 5G || { cat cold-a.log; fail "cold build"; }
expect cold-a.log '^  START: unit-b \(estimate 2048 MiB, default; 4096 of 5120 MiB in use by 2 running\)' "two unknown compiles fit 5 GiB at 2 GiB each"
rm -f "$cache/step_rss.bin"
build cold-b.log "$cache" units --maxrss 5G -Dproject-default-gib=3 || { cat cold-b.log; fail "project default build"; }
expect cold-b.log '^  START: unit-a \(estimate 3072 MiB, project default' "the project default is the estimate"
expect cold-b.log '^  WAIT:  unit-b \(memory: needs 3072 MiB, 3072 of 5120 MiB in use by 1 running\)' "at 3 GiB each they run one after the other"
build warm-b.log "$cache" units --maxrss 5G -Dproject-default-gib=3 || { cat warm-b.log; fail "warm build"; }
expect warm-b.log '^  START: unit-a \(estimate [0-9]+ MiB, measured last run' "the second run uses what the first measured"
expect warm-b.log '^  START: unit-b \(estimate [0-9]+ MiB, measured last run; [0-9]+ of 5120 MiB in use by 2 running\)' "and runs them together again"

echo "== four 300 MiB steps: all at once without a budget, two at a time within 800 MiB"
"$sig" build hogs --benchmark -j4 --maxrss 0 --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache" >hogs-before.log 2>&1 || { cat hogs-before.log; fail "unbudgeted hogs build"; }
expect hogs-before.log '^most steps at once: 4; largest sum of estimates in use: [0-9]+ MiB' "without a budget the four run together"
"$sig" build hogs --benchmark -j4 --maxrss 800M --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache" >hogs-after.log 2>&1 || { cat hogs-after.log; fail "budgeted hogs build"; }
expect hogs-after.log '^most steps at once: 2; largest sum of estimates in use: [0-9]+ MiB; steps held back by memory: 2' "with their measured peaks, two fit 800 MiB"
echo "without a budget: $(sed -n 's/^Build summary: .* in \([0-9]* ms\)$/\1/p' hogs-before.log); within 800 MiB: $(sed -n 's/^Build summary: .* in \([0-9]* ms\)$/\1/p' hogs-after.log)"

echo "== --benchmark: the measured peaks and the budget"
"$sig" build units --benchmark --maxrss 5G --Sig-lib-dir "$lib" --cache-dir "$cache" --global-cache-dir "$global_cache" >benchmark.log 2>&1 || { cat benchmark.log; fail "benchmark build"; }
expect benchmark.log '^memory budget: 5120 MiB \(--maxrss\)' "the budget is in the benchmark report"
expect benchmark.log '^\| unit-a \| [0-9]+ MiB \| [0-9]+ MiB \|' "each step's measured peak is in the report"
expect benchmark.log '^\| Peak RSS \| [0-9]+ MiB \(largest step\) \|' "the summary has the largest step"

# wait_for <log> <pattern> <what>: until the log, written by a build still
# running, has a matching line (at most 120 s).
wait_for() {
  local waited=0
  until grep -qE -- "$2" "$1" 2>/dev/null; do
    sleep 0.2
    waited=$((waited + 1))
    if [ "$waited" -ge 600 ]; then cat "$1"; fail "$3 (no line matching: $2)"; fi
  done
}

# side_by_side <name> <expect>: build A runs shared-hold (600 MiB) with room
# to spare and keeps it running; build B then runs shared-late (600 MiB)
# within 1 GiB. Once B has either waited or run its step, the script releases
# A's step. Each build has its own cache directory, as separate checkouts or
# agents would. No timing is assumed: B may take any time to start.
side_by_side() {
  local name="$1" expect_shared="$2" marker="$project/$1.done" release="$project/$1.release"
  rm -f "$marker" "$release" "$name-a.log" "$name-b.log"
  build "$name-a.log" "$cache-a" shared-hold --maxrss 4G -Drelease="$release" -Dmarker="$marker" &
  local first=$!
  wait_for "$name-a.log" '^  START: shared-hold' "$name: the first build starts shared-hold"
  build "$name-b.log" "$cache-b" shared-late --maxrss 1G -Dmarker="$marker" -Dexpect-shared="$expect_shared" &
  local second=$!
  wait_for "$name-b.log" '^  WAIT:  shared-late|^shared-late: started' "$name: the second build waits or runs"
  : >"$release"
  wait "$second" || { cat "$name-a.log" "$name-b.log"; fail "$name: second build"; }
  wait "$first" || { cat "$name-a.log"; fail "$name: first build"; }
}

echo "== two builds side by side share one budget"
# Compile each build's host first: the runs below then start quickly.
build warm-a.log "$cache-a" shared-hold || { cat warm-a.log; fail "warm-up of the first build"; }
build warm-b.log "$cache-b" shared-late || { cat warm-b.log; fail "warm-up of the second build"; }
side_by_side shared held
expect shared-b.log '^memory budget shared through .*memory-budget-ledger\.bin: 1 other builds, 600 MiB in use by 1 running steps' "the second build sees the first"
expect shared-b.log '^  WAIT:  shared-late \(memory: needs 600 MiB, 600 of 1024 MiB in use by 0 running here and 600 MiB by 1 running in 1 other builds\)' "the step held back by the other build says why"
expect shared-b.log "^shared-late: started after the other build's step finished" "the second build waited for the first"

echo "== sharing turned off: each build has the machine to itself"
SIG_BUILD_SHARED_BUDGET=0 side_by_side unshared free
expect unshared-b.log "^shared-late: started while the other build's step was running" "without sharing the builds overlap"
if grep -q '^memory budget shared through' unshared-b.log; then cat unshared-b.log; fail "SIG_BUILD_SHARED_BUDGET=0 still shared"; fi

echo "RESULT: PASS"
