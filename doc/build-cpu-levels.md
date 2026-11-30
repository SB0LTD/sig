# CPU feature levels in one portable binary

A portable x86-64 binary is compiled for the baseline (SSE2), so hand-vectorized
kernels run far below what the machine can do: on an AVX-512 host a top-K kernel
measured 0.70 ms at the baseline, 0.50 ms at `x86_64_v3` and 0.067 ms at
`x86_64_v4`. `sig build` can compile the same module once per feature level,
link all of them into one executable, and let the program pick one at startup
from what the processor and the operating system support.

A complete, tested example is in `ci/fixtures/cpu-levels/` (`build.sig`,
`kernel.sig`, `dispatch.sig`, `main.sig`, `levels_test.sig`).

## The pieces

| Piece | Where | What it does |
|---|---|---|
| `ctx.addObjectStep(.{...})` | `build.sig` | compiles a module to an object file with its own CPU model |
| `ctx.linkObject(step, object)` | `build.sig` | links that object into a compile or test step |
| `@import("cpu_level")` | the kernel module | the level's name, as a comptime string |
| `sig.cpu.detect()` | the program | the level this process may execute here |
| `-Dcpu=<model>` | command line | CPU model of every step that sets none |

## build.sig

```zig
const Level = struct { name: []const u8, cpu: []const u8 };
const x86_64_levels = [_]Level{
    .{ .name = "baseline", .cpu = "x86_64" },
    .{ .name = "v2", .cpu = "x86_64_v2" },
    .{ .name = "v3", .cpu = "x86_64_v3" },
    .{ .name = "v4", .cpu = "x86_64_v4" },
};
const baseline_only = [_]Level{.{ .name = "baseline", .cpu = "baseline" }};

pub fn build(ctx: *sig_build.Build_Context) !void {
    const exe = try ctx.addCompileStep(.{ ... });
    const x86_64 = std.mem.eql(u8, ctx.targetArch(), "x86_64");
    const levels: []const Level = if (x86_64) &x86_64_levels else &baseline_only;
    for (levels) |level| {
        const object = try ctx.addObjectStep(.{
            .name = ...,              // "kernel-v3": unique, also the file name
            .source_path = "src/kernel.sig",
            .imports = &kernel_imports,
            .cpu = level.cpu,         // -mcpu
            .level = level.name,      // @import("cpu_level").name, symbol suffix
            .optimize = .ReleaseFast, // null: the build's -Doptimize
        });
        try ctx.linkObject(exe, object);
    }
}
```

`Object_Options`:

| Field | Meaning |
|---|---|
| `name` | Step name and object file name: `<cache>/obj/<name>.o` (`.obj` for Windows targets). Letters, digits, `_`, `-`, `.`. |
| `source_path` | Root source file of the module. |
| `imports` | Module imports of the root module, as for a compile step. |
| `cpu` | CPU model and features in `-mcpu` syntax: `x86_64_v3`, `znver4`, `x86_64_v3+aes`. Empty: `-Dcpu` when given, else the compiler's default. |
| `level` | Feature-level name. When set, the step provides the `cpu_level` module and checks the object's symbols (below). Letters, digits and `_`. |
| `optimize` | Optimize mode of this object; `null` uses the build's. |

`addObjectStep` returns a step handle like any other: it can be requested by
name (`sig build kernel-v3`) and other steps can depend on it. `linkObject(step,
object)` adds the object file to the link line of `step`, which must be a
compile step (`addCompileStep`) or a test step (`addTestStep`), and makes `step`
run after the object step.

Object steps compile for the build's target (`-Dtarget`), the same as compile
steps. A `cpu` that does not belong to the target architecture is refused when
`build.sig` runs, before any step starts:

```
error: object step 'kernel-v3': cpu 'x86_64_v3' is a CPU model of another architecture (target architecture: aarch64)
```

so give each architecture its own level list, as above. On aarch64 (Apple
Silicon included) the example builds the single baseline variant.

Test steps are compiled for the host. A test step that links objects therefore
links only when the build has no `-Dtarget` for another machine.

Limits (fixed capacity): 256 object steps and 1024 `linkObject` calls per build.

## The kernel module: one source, N sets of symbols

An object step with a `level` gives its root module an import named
`cpu_level`:

```zig
@import("cpu_level").name   // "v3"         the level given in build.sig
@import("cpu_level").cpu    // "x86_64_v3"  the CPU model the compiler was given
```

The module exports its entry points under names that end in the level:

```zig
const level = @import("cpu_level");

fn maskedSum(values: [*]const u32, len: usize, threshold: u32) callconv(.c) u64 {
    ...  // written with @Vector; the compiler uses the level's instructions
}

comptime {
    @export(&maskedSum, .{ .name = "masked_sum_" ++ level.name });
}
```

**Symbol naming scheme: `<entry>_<level>`**, for example `masked_sum_baseline`,
`masked_sum_v2`, `masked_sum_v3`, `masked_sum_v4`. The file is not copied: the
four object steps compile the same path with four different `cpu_level`
modules. (The module is a small generated file next to the object,
`<cache>/obj/<name>.cpu_level.sig`.)

### The object defines its entry points and nothing else

Every global symbol an object defines takes part in the link of the whole
executable. If the `v4` object defined `memcpy`, or any helper under a fixed
name, the linker could give that copy to baseline code, and the program would
die with an illegal instruction on a processor without AVX-512. So:

- object steps are compiled without compiler-rt, without the sanitizer runtime
  and without libc (`-fno-compiler-rt -fno-ubsan-rt`, no `-lc`); helpers such as
  `memcpy` are references that the executable satisfies with its own,
  baseline-compiled copies;
- after compiling, the step reads the object's symbol table (ELF, COFF and
  Mach-O) and fails if any global symbol it defines does not end in
  `_<level>`:

```
object step 'kernel-dirty': .../obj/kernel-dirty.o defines global symbol 'shared_helper', which does not end in '_dirty'
```

Functions that are not exported are local to the object and are fine: each
level gets its own private copy. `export fn` and `@export` under a name without
the level suffix are what the check refuses.

## The program: detect once, dispatch through a table

`sig.cpu` (`lib/sig/cpu.sig`, no libc, no allocator) reports the level the
process may execute:

```zig
const sig = @import("sig");
const level: sig.cpu.Level = sig.cpu.detect();   // .baseline, .v2, .v3 or .v4
```

On x86-64 a level is reported only when the processor has every feature of it
(CPUID) **and** the operating system saves the registers it uses (XGETBV): `v3`
needs the YMM state enabled, `v4` the opmask and ZMM state. A machine with an
AVX2 processor under a kernel that does not save YMM state is `v2`. On macOS the
AVX-512 state is enabled per thread at first use, so its bits are taken as set
when the YMM state is. Other architectures report `.baseline`. `Level` is an
ordered scale (`level.includes(.v3)`), `Level.name()` gives the symbol suffix,
and `sig.cpu.x86Level(features)` is the pure function behind `detect` for tests.

The dispatch pattern is a table of entry points per level and one pointer
chosen at startup:

```zig
const MaskedSum = *const fn ([*]const u32, usize, u32) callconv(.c) u64;
const Kernels = struct { level: sig.cpu.Level, masked_sum: MaskedSum };

fn kernelsOf(comptime level: sig.cpu.Level) Kernels {
    return .{
        .level = level,
        .masked_sum = @extern(MaskedSum, .{ .name = "masked_sum_" ++ @tagName(level) }),
    };
}

// The levels build.sig builds for this architecture, lowest first.
const built = switch (builtin.cpu.arch) {
    .x86_64 => [_]Kernels{ kernelsOf(.baseline), kernelsOf(.v2), kernelsOf(.v3), kernelsOf(.v4) },
    else => [_]Kernels{kernelsOf(.baseline)},
};

var active: *const Kernels = &built[0];

pub fn init() void {                    // once, at startup
    const usable = sig.cpu.detect();
    for (&built) |*kernels| {
        if (usable.includes(kernels.level)) active = kernels;
    }
}

// every scan: one indirect call
const total = active.masked_sum(values.ptr, values.len, threshold);
```

The level list exists in two places, `build.sig` and the table: a level in the
table that was not built is an undefined symbol at link time, so they cannot
drift silently.

## Pitfalls

- **Nothing is inlined across the level boundary.** The objects are compiled
  separately and called through a pointer. That is the point (baseline code
  never contains level instructions), and it has a price: the call cannot be
  optimized away.
- **Keep entry points coarse.** Pay the indirect call per block or per scan,
  not per row: an entry point takes a pointer and a length and loops inside.
  A per-value entry point loses more to the call than the level gains.
- **The ABI at the boundary must not depend on the level.** Entry points are
  `callconv(.c)` and take pointers, lengths and scalars only. No vector types by
  value (the System V ABI passes a `@Vector(8, u32)` in a YMM register when the
  code is compiled with AVX and in memory when it is not, so a baseline caller
  and a `v3` callee disagree), no error unions, optionals, slices or structs by
  value. Pass vectors and aggregates by pointer and return status as an integer.
- **No global state under a fixed name.** A table or counter the levels share
  belongs in the executable; pass a pointer in. An `export var` in the kernel
  module is refused by the symbol check.
- **The executable must be compiled for the lowest level it should run on.**
  Without `-Dtarget` and `-Dcpu` the compiler targets the build machine's own
  processor, and the result is not portable no matter what the dispatcher does.
  Build releases with `-Dcpu=baseline` (or with `-Dtarget=...`, which implies
  the target's baseline).
- **Level objects do not link libc.** Kernels are compute code; code that needs
  the C library belongs in the executable.
- **Spelling.** CPU models use underscores: `x86_64_v3`, not `x86-64-v3` (a
  `-` in `-mcpu` syntax removes a feature).

## The whole-build CPU model: `-Dcpu`

```
sig build -Dcpu=baseline          portable: the architecture's baseline
sig build -Dcpu=x86_64_v3         everything may use AVX2
sig build -Dcpu=native            the build machine's processor (not portable)
```

`-Dcpu=<model>` passes `-mcpu=<model>` to every compile step, every object step
whose `cpu` is empty, and, when the build has no `-Dtarget`, every test step
(tests are compiled for the host). Without it the compiler's default applies:
the build machine's own processor when there is no `-Dtarget`, the target's
baseline when there is. The value is checked against the target architecture
before any step runs. An object step's own `cpu` always wins, so the level
objects keep their levels whatever `-Dcpu` says.

## Testing a build on processors you do not have

The fixture's `run.sh` shows the method CI uses on Linux: run the executable
under QEMU user-mode emulation with an older CPU model and require the expected
level. An instruction above the emulated processor ends the run with SIGILL.

```
qemu-x86_64 -cpu core2duo ./app     # baseline
qemu-x86_64 -cpu Nehalem  ./app     # v2
qemu-x86_64 -cpu Haswell  ./app     # v3
```

The emulated processor runs every instruction of the process, including the
C library the executable loads. A distribution may build its libc for a level
above the baseline (GitHub's Linux runners use `x86-64-v3` packages), and then
a dynamically linked program dies inside libc under `-cpu core2duo` whatever
its own code does. Test a static executable: the fixture builds its emulation
variant with `-Dcpu=baseline -Dlink-libc=false`.
