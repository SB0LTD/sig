# A memory budget for parallel steps

`sig build` runs up to `-j` steps at once. By default it uses the logical
CPU count available to the process, capped by the selected step count and
the 64-worker pool. One
compile of a large module can peak at several gigabytes: database contract
compiles were measured at 2 to 8 GB each, and four of them at once exhausted
16 GB CI runners and a 15 GB virtual machine. `-j` alone cannot prevent that,
because the right number of steps depends on how much memory each one needs.

The scheduler therefore keeps the peak memory of the steps running at once
within a budget. It needs no configuration; the options below are for the cases
where the defaults are not enough.

A tested example is in `ci/fixtures/memory-budget/`.

## The rule

A ready step starts when

1. a job slot is free (`-j`), **and**
2. its peak-memory estimate, added to what the running steps count for, is
   within the budget.

Both limits apply. Two guarantees hold whatever the numbers are:

- **A step always starts when nothing is running.** An estimate larger than the
  whole budget does not stop the build: that step runs alone.
- **The build never waits forever.** Every wait ends when a running step
  finishes, and when nothing is running the first ready step starts.

Parallel builds consider ready steps in order of longest dependent chain, with
registration order as the tie breaker. A step that does not fit stays ready, and a later, smaller
ready step may start before it. Dependencies, the step cache, failure handling
and `--keep-going` are unchanged.

## The budget

| Source | Value |
|---|---|
| `--maxrss <n>` (or `--maxrss=<n>`) | as given |
| else `SIG_BUILD_MAXRSS=<n>` | as given |
| else | 3/4 of the memory available when the build starts |

`<n>` is a number of bytes with an optional binary suffix: `K`, `M`, `G`, `T`
(`12G`, `1536M`, `8GiB`). `0` means no limit: only `-j` applies, as before this
feature existed.

"Available" is what the operating system says can be given to new processes
without swapping: `MemAvailable` on Linux (and no more than the headroom of a
cgroup v2 memory limit at `/sys/fs/cgroup`, in a container), available physical
memory on Windows, free plus inactive pages on macOS. The remaining quarter is
headroom for the build runner, the file cache and estimates that turn out low.
If the system does not report the figure there is no limit.

## Builds side by side

Separate `sig build` processes on one machine (several terminals, agents or CI
jobs in one virtual machine) share the machine's memory, so they share one
budget. Without this, each build would claim 3/4 of the memory that was free
when it started, and two contract builds started together could each admit an
8 GiB compile.

The builds meet in a small ledger file, one slot per running build:

| | |
|---|---|
| where | `SIG_BUILD_SHARED_BUDGET=<file>`, else `sig-build-budget.bin` in the temp directory (`$TMPDIR` or `/tmp`; `%TEMP%` on Windows) |
| off | `SIG_BUILD_SHARED_BUDGET=0`; also a build with no limit (`--maxrss 0`) does not take part |
| size | 2.3 KB, 64 slots; a 65th build at once runs on its own budget |

On every scheduler pass (four times a second while steps run) a build takes an
exclusive lock on the file, reads what the other builds' running steps count
for, decides what to start, writes its own figure and releases the lock. Two
builds therefore never both see the same free memory. The lock is the
operating system's (`flock` on Linux and macOS, `LockFileEx` on Windows): it
is released when a process ends, so a crashed build never leaves the file
locked.

With other builds, the rule becomes:

1. their running steps count against the budget beside this build's own;
2. **a step always starts when nothing is running on the machine**, so an
   estimate larger than the whole budget still runs, alone;
3. a build held back only by the others checks again every 250 ms;
4. **no build starves.** A build that has waited 10 seconds with nothing
   running gets priority: the others start nothing new until it has started.
   Its wait then ends when their running steps finish.

The default budget counts what the other builds' steps hold as available: it
is part of what all of them share. A build started next to one that holds
6 GiB on a machine with 9 GiB free takes 3/4 of 15 GiB, not 3/4 of 9 GiB.
`--maxrss` and `SIG_BUILD_MAXRSS` are used as given. Each build keeps its own
`-j`.

A build that stops refreshing its slot for 10 seconds (it crashed or was
killed) no longer counts. Slots hold a random token, counts and timestamps,
no paths or names. A file that cannot be created, opened or locked leaves the
build on its own budget, as before; so does a damaged file or one from another
version, which is treated as empty.

`--verbose` shows the ledger in use, and names the other builds when they hold
a step back:

```
memory budget shared through /tmp/sig-build-budget.bin: 1 other builds, 6912 MiB in use by 1 running steps
  WAIT:  contract-index (memory: needs 5120 MiB, 6912 of 11264 MiB in use by 0 running here and 6912 MiB by 1 running in 1 other builds)
```

To give a group of builds a budget of their own (one per container, say),
point them at a ledger of their own with `SIG_BUILD_SHARED_BUDGET`.

## The estimate of a step

In this order:

1. **Declared in `build.sig`**, when the author knows it:

   ```zig
   const engine = try ctx.addCompileStep(.{ ... });
   try ctx.setStepMaxRss(engine, 6 * sig_build.memory_budget.GIB);
   ```

   `setStepMaxRss(step, bytes)` works on any step, including steps with a custom
   function. A declaration is used as written.

2. **Measured the last time the same step ran.** When a child process of a step
   exits, the runner reads its peak resident memory and stores the step's
   largest peak in the cache directory. The next run uses that peak plus one
   eighth. "The same step" means the same step name, optimize mode, target and
   `-Dcpu`: a Debug build does not inherit the estimates of a ReleaseSafe one.
   A step's own `optimize` or `target` counts here instead of the build's.
   The peak is kept for a step that failed too: a compile the system killed for
   its memory is exactly the estimate the next run needs.

3. **The project default**, for steps that run the compiler (compile, test and
   object steps) and have nothing declared or measured:

   ```zig
   ctx.setDefaultStepMaxRss(4 * sig_build.memory_budget.GIB);
   ```

4. **The built-in default: 2 GiB** for steps that run the compiler. Other steps
   (custom functions, installs) count for nothing until something is declared
   or measured for them.

### First builds and CI

On a first build nothing has been measured, and that is the normal case in CI.
With the built-in 2 GiB guess, four engine compiles of 4 to 8 GB each would
still be admitted together on a 16 GB runner. Two things make a cold build
safe:

- Declare what you know: `setStepMaxRss` for the heavy steps, or
  `setDefaultStepMaxRss` for a project whose compiles are all heavy.
- Keep the measurements between CI runs. They are one small file,
  **`<cache directory>/step_rss.bin`** (`.sig-cache/step_rss.bin` in the
  project by default, or under `--cache-dir`). Restore it with the runner's
  cache action before the build and save it after:

  ```yaml
  - uses: actions/cache@v4
    with:
      path: .sig-cache/step_rss.bin
      key: sig-step-peaks-${{ runner.os }}-${{ github.sha }}
      restore-keys: sig-step-peaks-${{ runner.os }}-
  ```

  Restoring a stale file is safe. Entries are only estimates: a step that
  changed is corrected while it runs (next section) and its entry is rewritten
  when it finishes; entries of steps that no longer exist are ignored; a file
  that is damaged or from another version is treated as empty. The file holds
  no paths and no source content: a hash of each step's identity and a number.
  Deleting it only brings back the defaults.

## Correction while steps run

While it waits for steps to finish, the scheduler samples the resident memory
of every running child four times a second. A step that uses more than it is
counted for counts for what it uses from then on. One wrong guess therefore
stops further admissions instead of compounding: if two compiles guessed at
2 GiB are seen at 7 and 6 GiB on a 12 GiB budget, nothing else starts until one
of them ends.

This cannot take back a start that already happened. Steps admitted in the
same instant on low estimates do run together; declarations and the measured
peaks of earlier runs are what prevent that.

Sampling is cheap on all three systems: `VmHWM` from `/proc/<pid>/status` on
Linux, the peak working set on Windows, the current resident size
(`proc_pid_rusage`) on macOS.

## What is measured

The peak resident memory of the processes a step starts through
`sig_build.runCommand`, which is how compile, test and object steps run the
compiler. A custom step function that uses `runCommand` is measured the same
way; a step that does its work inside the build runner itself is not.

- Linux, macOS: the largest resident set among the child and the descendants
  it waited for (`wait4`).
- Windows: the child's peak working set. This can include pages that the
  system or security software touched in the process, so a first run of a new
  executable may read higher than the program asked for.

When a step runs several children one after another, its peak is the largest
of them. The figure is a per-process peak, not a sum over a process tree.

## Seeing what happened

`--verbose` prints the budget, why each step started or waited, and each
step's measured peak:

```
memory budget: 11264 MiB (3/4 of 15019 MiB available), 4 jobs
  START: contract-sql (estimate 6912 MiB, measured last run; 6912 of 11264 MiB in use by 1 running)
  START: contract-wal (estimate 2048 MiB, default; 8960 of 11264 MiB in use by 2 running)
  WAIT:  contract-index (memory: needs 5120 MiB, 8960 of 11264 MiB in use by 2 running)
  WAIT:  contract-scan (jobs: 4 of 4 running)
  GROW:  contract-wal uses 3900 MiB, above its estimate of 2048 MiB; 10812 of 11264 MiB in use
  DONE:  contract-sql (peak 6140 MiB, estimate 6912 MiB)
  PEAK:  contract-big reached 7400 MiB before it failed (estimate 2048 MiB)
```

`WAIT` names the limit that held the step back: `memory` or `jobs`. `GROW` is
the correction of a running step. The budget line names its source: `--maxrss`,
`SIG_BUILD_MAXRSS`, or the available memory it was derived from.

`--benchmark` prints the budget, a table of every executed step with its
measured peak and its estimate, the most steps that ran at once, the largest
sum of estimates in use and how many steps the budget held back.

## Reference

| | |
|---|---|
| `ctx.setStepMaxRss(step, bytes)` | declare a step's peak; `0` removes the declaration |
| `ctx.setDefaultStepMaxRss(bytes)` | project default for compiler steps; `0` restores 2 GiB |
| `sig_build.memory_budget.KIB`, `MIB`, `GIB` | byte units for the two calls |
| `--maxrss <n>`, `SIG_BUILD_MAXRSS` | the budget; `0` = no limit |
| `-j<N>` | job slots; applies together with the budget |
| `<cache>/step_rss.bin` | measured peaks; safe to cache, restore stale, or delete |
| `SIG_BUILD_SHARED_BUDGET` | the ledger shared by builds on one machine; `0` = do not share |
