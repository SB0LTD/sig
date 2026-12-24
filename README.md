<p align="center">
  <img src="sig.png" alt="Sig" width="420" />
</p>

<h1 align="center">Sig</h1>

<p align="center">
  <strong>The Sig compiler that knows how much memory it has.</strong>
</p>

<p align="center">
  <a href="https://github.com/SB0LTD/sig/releases"><img src="https://img.shields.io/github/v/release/SB0LTD/sig?label=latest&color=f7a41d&style=flat-square" alt="Release"></a>
  <a href="https://codeberg.org/ziglang/zig"><img src="https://img.shields.io/badge/language-base-Zig%200.17.0--dev-blue?style=flat-square" alt="Language base"></a>
  <a href="https://github.com/SB0LTD/sig/actions/workflows/sig-sync.yaml"><img src="https://img.shields.io/github/actions/workflow/status/SB0LTD/sig/sig-sync.yaml?label=sync&style=flat-square" alt="Sync Status"></a>
  <a href="https://github.com/SB0LTD/sig/actions/workflows/release.yaml"><img src="https://img.shields.io/github/actions/workflow/status/SB0LTD/sig/release.yaml?label=release&style=flat-square" alt="Release Status"></a>
</p>

<p align="center">
  <code>sig</code> retains Zig language compatibility. Rename a file to <code>.sig</code> and the compiler starts caring about where your bytes come from.
</p>

---

## 0.6.14 — LLVM Backend: Signed to Unsigned Integer Casts

`@intCast` from a signed integer to a narrower unsigned one could silently give
wrong results for values in the upper half of the destination's range: vector
casts saturated (`i32` 200 became `u8` 127), and for scalars a later test of the
top bit or a comparison such as `b >= 128` could come out wrong. Rebuild
anything compiled with the LLVM backend of an earlier 0.6 release.

```
$ sig version
sig 0.6.14 (zig 0.17.0)
```

## 0.6.13 — Build Runner: One Memory Budget for Builds Side by Side

`sig build` processes running at once on one machine (several terminals,
agents or CI jobs) now share one memory budget instead of each claiming 3/4 of
the free memory as its own. They meet in a small ledger file in the temp
directory, updated under an operating-system file lock; a step still starts
whenever nothing runs on the machine, and no build waits forever. The compiler
and its output are unchanged from 0.6.12.

```
$ sig version
sig 0.6.13 (zig 0.17.0)
```

- [Builds side by side](doc/build-memory-budget.md#builds-side-by-side):
  `SIG_BUILD_SHARED_BUDGET=<file>` moves the ledger, `0` turns sharing off.

## 0.6.12 — Native `aarch64-sb0` Backend: Constant Byte Runs

Bug-fix release for the native `aarch64-sb0` backend; every other target is
unchanged. Loads from byte-sized array constants (`[N]u8` with undefined
elements, `[N]i8`, `[N]enum(u8)`) embedded wrong bytes that changed from build
to build. They now read correctly, and builds are reproducible.

```
$ sig version
sig 0.6.12 (zig 0.17.0)
```

## 0.6.11 — Native `aarch64-sb0` Backend: Four Silent Wrong-Code Fixes

Bug-fix release for the native `aarch64-sb0` backend; every other target is
unchanged. Fixes found running RamSQL's full server on Galaxy: global slice
`.len`, struct fields past 16 MiB, arrays of optionals, and a stack spill more
than 4 KiB down that could be overwritten by its own address. CI now runs on
the latest runner images.

```
$ sig version
sig 0.6.11 (zig 0.17.0)
```

## 0.6.10 — Full Programs on `aarch64-sb0`: Vectors, Wide Integers, Threads and TLS

Compiler and runtime release for the native (non-LLVM) AArch64 backend that
the `aarch64-sb0` targets use, and for the SB0 native linker. Code generation
for every other target is unchanged, and existing `build.sig` files build as
before. RAMSQL's full PostgreSQL server now builds for SB0 with no
workarounds.

```
$ sig version
sig 0.6.10 (zig 0.17.0)
```

- `@Vector` in the native backend: parameters and results, every operator,
  `@splat`, `@reduce`, `@select`, `@shuffle`, element access and bool-vector
  masks.
- Integers up to 4096 bits, `*|`/`@popCount` on `u128`, `@clz`/`@ctz` above
  128 bits, 128-bit atomics and float conversions of wide integers, through
  compiler_rt.
- Threads and `threadlocal` variables on SB0 (`-fno-single-threaded`), and an
  SB0 layer in `lib/sig/os.sig` (console, clock, threads, mutex, exit).
- `-ODebug` builds for SB0; `@memset` of any element size; `.Nand`/`.Max`/
  `.Min` atomics; register-pinned inline assembly.
- The SB0 linker refuses undefined symbols and images without `_start`, no
  longer writes zero-fill into the file, and fixes the addresses of
  linker-defined symbols.
- Fixed silent wrong code: inline assembly clobbering a live value, `*%` and
  `@ctz` on 65 to 128 bit integers.
- `-fllvm` is not available for `aarch64-sb0`: SB0 is served by the native
  backend only. See the changelog for the full list.

## 0.6.9 — Android Targets, Atomics on Pointer Types in the Native AArch64 Backend

Patch release; existing `build.sig` files build as before.

- Atomics on pointers, optional pointers, bools and enums in the native
  AArch64 backend (`aarch64-sb0`).
- Linux `struct stat` per architecture (32-bit arm and x86, Darwin).
- Android NDK libc files, and `tools/build-android.sh`/`.ps1` to build an
  Android `.so` for arm64-v8a, x86_64, x86 and armeabi-v7a from Sig source.

## 0.6.8 — Adaptive Build Scheduling

- The default worker pool follows the logical CPUs available to the process
  and the number of selected steps; explicit `-j` still wins.
- Parallel builds start steps on longer dependency chains first, within the
  build's memory budget.

## 0.6.7 — Build Runner: CPU Feature Levels in One Binary, a Memory Budget

Build-runner and runtime release with one compiler fix: outside the native
AArch64 backend (the `aarch64-sb0` targets) the compiler and every target's
output are unchanged from 0.6.6. `sig build` can compile one kernel for
several CPU feature levels (baseline, `x86_64_v2`, `v3`, `v4`), link all of
them into one portable executable and let it pick a level at startup, and it
keeps the memory of the steps running at once within a budget instead of
starting `-j` compiles whatever they need.

```
$ sig version
sig 0.6.7 (zig 0.17.0)
```

- [CPU feature levels in one portable binary](doc/build-cpu-levels.md):
  `ctx.addObjectStep`, `ctx.linkObject`, `@import("cpu_level")`,
  `sig.cpu.detect()`, `-Dcpu=<model>`.
- [A memory budget for parallel steps](doc/build-memory-budget.md):
  `--maxrss`, `SIG_BUILD_MAXRSS`, `ctx.setStepMaxRss`,
  `ctx.setDefaultStepMaxRss`, measured peaks in `--verbose`.
- Step and module paths up to 4096 bytes; the `aarch64-sb0` probes run with
  the MMU on and in CI.
- Build requests can name all 1,024 registered steps. Arguments use a pooled
  command buffer and are forwarded completely or refused with a capacity
  error. Direct `Command_Buffer.args` users migrate to `getArg`/`getArgZ` and
  the append methods; `MAX_ARG_LEN` is removed.
- Native AArch64 backend: functions returning an error union of an optional
  compile, and two silent wrong-code faults are fixed (an early return of
  `error{..}!?u8`, values passed by reference).

## 0.6.6 — Native `aarch64-sb0` Backend: Atomics, Stack Arguments, Wrong-Code Fixes

Bug-fix release for the native `aarch64-sb0` backend (SB0X and SB0K images). It
fixes a compiler crash ("vector alias used as general register") and the
problems it was hiding: two silent wrong-code bugs (registers read before they
were written after a copy through memory, and a 16-byte argument split between
`x7` and the stack being overwritten), stack-passed arguments wider than a
register, and large aggregates. The backend gains integer atomics on baseline
Armv8-A and 128-bit `@max`/`@min`. Only the self-hosted AArch64 backend
changed; LLVM-backed output is the same as 0.6.5.

```
$ sig version
sig 0.6.6 (zig 0.17.0)
```

- RAMSQL on the current ZPM builds as SB0X and SB0K images again and passes
  its QEMU loader tests, with SQL errors and messages matching a host build.
- See the changelog for the remaining known limits on `aarch64-sb0`.

## 0.6.5 — No-libc Runtime I/O and Build-Runner Fixes

Runtime and build-runner release; the compiler and every target's output are
unchanged from 0.6.4. Programs that link no libc on Linux now get file I/O,
the monotonic clock and exit from the Sig runtime itself (raw system calls and
the vDSO), `-Dlink-libc=false` is honoured for cross targets, and
`sig build <step> --self-test` works in any project.

```
$ sig version
sig 0.6.5 (zig 0.17.0)
```

## 0.6.4 — Native `aarch64-sb0` Backend: Checked Arithmetic, `@tagName`, Wide Integers

Bug-fix release for the native `aarch64-sb0` backend (SB0X and SB0K images). The
backend now implements `@mulWithOverflow`, `@shlWithOverflow`, checked
multiplication, `@tagName`, saturating `+|`/`-|`/`<<|`, and integers of
129..1024 bits, copies oversized by-value element loads through memory, and no
longer overflows its stack or hangs on part-straddling aggregates. It also fixes
two silent wrong-code bugs in multi-limb overflow arithmetic and 128-bit
multiply. Every other target is byte-identical to 0.6.3.

```
$ sig version
sig 0.6.4 (zig 0.17.0)
```

- A database engine of this size (RAMSQL on ZPM) now builds as both SB0X and
  SB0K images and passes its QEMU loader tests.
- Atomics, vectors and some 128-bit builtins are still unimplemented on
  `aarch64-sb0`; see the changelog for the full list of known limits.
## 0.6.3 — `sig objdump -d` Disassembles Section-less sBPF Programs

Bug-fix release. `sig objdump -d` now disassembles Solana sBPF shared objects,
which are deliberately emitted without a section table (`shnum=0`) per
SIMD-0189. The disassembler is now section-aware-or-segment-fallback: when no
executable section is present it walks the `PT_LOAD` program segments carrying
the execute flag and decodes from there, so the entrypoint, instruction stream,
and SIMD-0178 static syscalls are shown for programs the loader reads via
program headers.

```
$ sig version
sig 0.6.3 (zig 0.17.0)

$ sig objdump -d log.so
log.so: ELF 64 shared object

Disassembly (sbpfv3):
            ; entrypoint
100000000:  ...
            call 0x207559bd  <sol_log_>
            exit
```

- `objdump` disassembly falls back to executable `PT_LOAD` segments (base
  `pc` = segment `vaddr`) when sections are absent; the section path is
  unchanged when sections are present.
- The sBPF emitter is unchanged — section stripping is intentional per
  SIMD-0189 and the loadable artifact stays byte-identical.
- `call <imm>` static syscalls show the raw immediate alongside the resolved
  name (e.g. `sol_log_`) via the SIMD-0178 murmur3 hash reverse-map.

## 0.6.2 — Typed ELF Model: Unified `Elf32`/`Elf64` Structs + Constants

Internal cleanup release. `lib/std/elf.sig` drops every deprecated declaration —
the flat `Elf32_*`/`Elf64_*` structs, the `switch(@sizeOf)` aliases, the scalar
aliases, and the deprecated integer-constant aliases (`SHT_*`, `SHF_*`, `STB_*`,
`STT_*`, `STV_*`, `ELFCLASS*`, `ELFDATA*`, `EI_*`) — in favor of the typed
`Elf32`/`Elf64` namespaces with enum section/symbol types and packed-struct flag
fields. The compiler's linker, codegen reloc paths, aro backend, and the runtime
startup/`dlopen` paths were all migrated to the typed model. No user-facing
behavior change; ELF output is byte-for-byte identical.

```
$ sig version
sig 0.6.2 (zig 0.17.0)
```

- `SHN_*`, `PF_X/W/R`, `DT_*`, `NT_*`, `VER_FLG_*`, `PN_XNUM`, and `Auxv` are kept
  (not deprecated); the deprecated families are gone.
- Relocation records use a packed `Rel.Info` (`type` low 32, `sym` high 32),
  bit-identical to the old `(sym << 32) | type` layout.
- Foreign-endian serialization and Linux process-startup `Auxv` reads verified
  against the typed layout.

## 0.6.1 — Native sBPF (Solana) Backend + Link/Deploy Path

Sig can now build and link a loadable Solana on-chain program end-to-end with no
external toolchain beyond `sig`. A trivial entrypoint deploys and executes on a
current `solana-test-validator`, and Solana syscalls resolve at runtime via the
SIMD-0178 static-syscall encoding.

```
$ sig version
sig 0.6.1 (zig 0.17.0)

$ sig build-lib -dynamic -target sbf-solana-solana -mcpu sbpfv3 \
      -O ReleaseSmall -femit-bin=program.so entry.sig
```

- First-class `sbf-solana-solana` target (OS+ABI+CPU over the reused `.bpfel`
  codegen path, not a new arch), with `sbpfv1`/`sbpfv2`/`sbpfv3` CPU models and a
  default `-mcpu sbpfv3`. Listed in `sig targets`.
- The self-hosted ELF linker accepts `EM_BPF` (the vendored LLD is bypassed for
  Solana), applies the `R_SBF_*` relocation family, and emits a relocation-free
  `ET_DYN` conforming to the SIMD-0189 stricter-ELF-header contract.
- SIMD-0178 static syscalls: a no-library `extern fn … callconv(.c)` lowers to a
  `call imm` of `murmur3_32(name)` with no relocation.
- No-`compiler_rt`, float-free on-chain profile by default for the Solana
  target, and `-dynamic` support so a `.so` is produced.
- Build driver `tools/build-sbpf.ps1` and the full contract/recipe in
  `compiler/SBPF_SOLANA_TARGET.md`.

Scope is compiler/toolchain only; the on-chain library lives in `SB0LTD/zpm`.

## 0.5.9 — Native SB0X Userspace: Correct Absolute Data Pointers

A pointer embedded in an SB0X userspace image's initialized data — such as the
`.ptr` of a `[]const u8` global that references a string literal — now resolves
to the correct run-time address, so a real userspace program (e.g. a native LSP
server) runs without faulting.

```
$ sig version
sig 0.5.9 (zig 0.17.0)
```

- SB0X userspace images are anchored at the fixed virtual load base
  (`SB0X_IMAGE_BASE` = `0x0040_0000`, matching the SB0/Nexus loader) instead of
  being linked base-relative to 0. An `abs64` relocation (a 64-bit pointer
  stored in data that points at another symbol) is therefore written with the
  correct absolute address; previously it was a base-0 offset that dereferenced
  a bogus low address at run time.
- PC-relative code relocations (`adrp`/`add`/`branch`) are unaffected — they
  cancel the base — and the container layout is unchanged (segment offsets and
  the entry offset stay image-relative). Kernel (SB0K) images are unaffected.

Builds on 0.5.8's full inline-assembler coverage and 0.5.7's two-segment SB0X
userspace images. Found via the SB0/Nexus userspace apps
([`sls`](https://github.com/SB0LTD/sls), [`stools`](https://github.com/SB0LTD/stools)):
each ships a native `*.sb0x` loaded at runtime by the generic Nexus kernel. See
the [changelog](CHANGELOG.md) for 0.5.9 and 0.5.8 details.

## 0.5.5 — AArch64 Runtime-Indexed Element Address Fix

A self-hosted AArch64 back-end miscompile corrupted the address of a
**runtime-indexed** array element whose element type is large and **not a power
of two** in size. Const-indexed accesses were fine, so the bug only appeared with
a runtime index into an array of big records.

```
$ sig version
sig 0.5.5 (zig 0.17.0)
```

- `elemPtr` now materializes the element size into its **own** register for the
  general multiply. The result register could alias the index register, and since
  instructions emit in reverse the size overwrote the index before the multiply
  ran — computing `index * index + base` instead of `index * elem_size + base`.

Found via [`sls`](https://github.com/SB0LTD/sls): its fixed-slot document store
(`[N]Document`, ~128 KiB per slot) silently dropped writes, so the `aarch64-sb0`
image returned an empty `documentSymbol` under QEMU. With the fix the same image
returns the expected symbols. See the [changelog](CHANGELOG.md) for details.

## 0.5.4 — Freestanding AArch64 Emits and Links a Complete SB0 Image

The self-hosted AArch64 back end and SB0 flat-image linker now take a real
bare-metal `aarch64-sb0` program **all the way to a bootable image** — including
the soft-float (`f80`/`f128`) `compiler_rt` routines and the compiler-synthesized
memory intrinsics that any non-trivial program pulls in. 0.5.3 could compile
those routines, but the linker failed to resolve them (`undefined SB0 symbol`
plus cascading relocation overflows); 0.5.4 closes that gap end to end.

```
$ sig version
sig 0.5.4 (zig 0.17.0)
```

What this unlocked, all with no LLVM/LLD:

- The back end legalizes sub-range **vector-part copies** (e.g. the two 8-byte
  halves of a 16-byte `f128` in a `Q` register) and materializes wide (>64-bit)
  integer constants into vector registers — the last codegen gaps the soft-float
  `compiler_rt` hit.
- The SB0 linker resolves a definition **exported under several names**
  (`compiler_rt`'s comparisons export one body as `__cmptf2`/`__eqtf2`/`__lttf2`/…)
  and binds compiler-synthesized runtime libcalls (`memcpy`/`memset`/`memmove`)
  to their `compiler_rt` bodies.
- The SB0 linker evaluates the **linker script's location counter** to define
  boundary symbols (`__stack_top`, `__bss_start`/`__bss_end`, …), so a
  freestanding reset entry can reference them from inline asm.
- The inline assembler accepts `//` line comments and encodes `b .` as a
  self-branch.

The result: the [`sls`](https://github.com/SB0LTD/sls) language server links to a
valid `SB0K` image and boots under QEMU, serving LSP over the PL011 UART. See the
[changelog](CHANGELOG.md) for the full 0.5.4 fix list.

## 0.5.0 — Self-Hosted AArch64 Compiles the Whole Compiler for SB0

The self-hosted AArch64 back end is now complete enough to compile the **entire
compiler** for the native `aarch64-sb0` target — with no LLVM, no LLD, and no
foreign object container. The self-hosted SB0 linker also emits a bootable
`SB0K` kernel image (selected by the presence of a linker script) alongside the
`SB0X` userspace image.

```
$ sig version
sig 0.5.0 (zig 0.17.0)
```

Under the hood this required full code generation for aggregate optionals
(e.g. `?Token`), tagged-union field extraction, and correct sret/aggregate
field stores in the AArch64 code generator — enough that
`compiler/sb0_native_runner.sig`, which imports all of `main.sig`, compiles
cleanly for `aarch64-sb0` and boots in QEMU as the compiler service itself.

**Dependency resolution in `sig build`.** A project's `build.sig.zon` can now
declare dependencies as fetched tarballs:

```zig
.dependencies = .{
    .zpm = .{
        .url = "https://github.com/SB0LTD/zpm/archive/<ref>.tar.gz",
        .hash = "<sha256>",
    },
},
```

`sig build` fetches each dependency into the global cache, verifies its SHA-256,
extracts it, and exposes its modules to `build.sig` via
`ctx.getDependency("zpm").modulePath("src/...")` — no vendored source, no
hardcoded paths. See the
[changelog](CHANGELOG.md) for the full 0.5.0 capability set and limitations.

## 0.4.1 — Self-Hosted SB0 Linking

Sig gains a pure-Sig, self-hosted linker for the native SB0 target. Compiling
`aarch64-sb0` with `-ofmt=raw -fno-llvm` emits a complete SB0X image directly —
no LLD, no ELF/PE intermediate. The linker resolves external, global, and lazy
symbols, so ordinary programs (slices, loops, optionals, error unions, and the
`memset`/`memcpy` runtime they reference) compile end to end through the
self-hosted AArch64 code generator with no LLVM.

```
$ sig version
sig 0.4.1 (zig 0.17.0)
```

The SB0X/SB0K native image format is now a canonical, dependency-free
[zpm](https://github.com/SB0LTD/zpm) module (`platform/sb0x`), mirrored
byte-for-byte inside the compiler. The self-hosted backend is not yet the
default for the LLVM platforms; LLVM remains the release backend there. See the
[changelog](CHANGELOG.md#041--2026-08-29--self-hosted-sb0-linking) for the
verified capability and current limitations.

## 0.4.0 — Sovereign

The compiler, standard library, native build runner, and canonical test suite are
Sig source. The repository tracks no `.zig` source files, and the bootstrap and
release stages invoke Sig—not an upstream Zig executable.

```
$ sig version
sig 0.4.0 (zig 0.17.0)
```

`sig build` executes `build.sig` through the fixed-capacity native runner. The
production graph compiles Sig, installs the library, and runs the real 224-test
compiler suite. `-target aarch64-sb0` remains a first-class native target with
no libc or dynamic-linker fallback.

The packaged `Sig` alias preserves the upstream-compatible machine-readable
version-only output, while `sig version` identifies both the Sig and Zig-base
versions.

| Platform | Backend | Download |
|---|---|---|
| x86_64-linux | Full LLVM 22.1.8 | [tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-linux.tar.xz) |
| aarch64-linux | Full LLVM 22.1.8 | [tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-linux.tar.xz) |
| aarch64-macos | Full LLVM 22.1.8 | [tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-macos.tar.xz) |
| x86_64-windows | Full LLVM 22.1.8 | [zip](https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-windows.zip) |
| aarch64-sb0 | Native allocator-free SB0K runner | [sb0k](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-sb0-runner.sb0k) |

Every package contains the same full LLVM target set and the same Sig standard
library. Linux and macOS execute on their build hosts, Windows executes on a
Windows runner, and aarch64 Linux executes under QEMU user-mode before the
release can be published.

The SB0K release asset boots as the compiler service itself: it accepts one
bounded SB0C request, compiles through the SB0-only fixed-capacity pipeline,
and returns an SB0X image. Its request encoder and response extractor are also
strict `.sig` programs using fixed storage and raw syscalls—Python is not part
of the runner or its release gate. See
[compiler/SB0_NATIVE_RUNNER.md](compiler/SB0_NATIVE_RUNNER.md) for the wire
contract and reproducible QEMU invocation.

The final release is produced by Sig itself. CMake and upstream Zig are absent
from the bootstrap and release stages: an immutable native Sig stage0 creates
the four verified bootstraps, and those bootstraps compile the final LLVM-backed
Sig executables with immutable LLVM closures.

---

## What makes it strict

The `.sig` extension activates strict mode. Same syntax. Same parser. Same compiler. But allocator usage becomes a compile error.

```Sig
// foo.sig — business as usual
var list = std.ArrayList(u8).init(allocator);
try list.appendSlice(data);

// foo.sig — you bring the buffer, you know the cost
var buf: [4096]u8 = undefined;
const result = try sig.fmt.formatInto(&buf, "{s}: {d}", .{ name, count });
```

Four errors replace silent reallocation:

| Error | When |
|---|---|
| `BufferTooSmall` | Output exceeds the caller-provided buffer |
| `CapacityExceeded` | Bounded container is full |
| `DepthExceeded` | Recursion hit its limit |
| `QuotaExceeded` | Resource cap reached |

Standard Sig error unions. `try`, `catch`, `orelse`. Nothing new to learn.

---

## The Spoon

Sig stays synchronized with upstream Zig while maintaining its sovereign compiler,
strict-mode, build-runner, and release layers.

When a new commit lands in `ziglang/zig`, it fires a GitHub dispatch. The sig-sync workflow cherry-picks the commit, resolves conflicts (keeping Sig-owned files), validates the bootstrap, and pushes. If the standard library changed in a way that breaks the bootstrap, it triggers a rebuild chain automatically.

The result: sig never drifts. You get upstream bug fixes, optimizations, and new features without waiting.

<!-- Updated automatically by sig-sync workflow -->

| | |
|---|---|
| **Latest upstream commit** | [`b7104c95`](https://codeberg.org/ziglang/zig/commit/b7104c95f249e42d0068bc2a94f7f426c0c740f3) |
| **Last sync** | 2026-09-17 |
| **Upstream** | [codeberg.org/ziglang/zig](https://codeberg.org/ziglang/zig) |
| **Base version** | Sig 0.17.0-dev - LLVM 22.1.8 |
| **Sync frequency** | Every commit (< 1 min latency) |

---

## Getting started

```bash
# Download the latest release
mkdir -p sig-toolchain
curl -sL https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-linux.tar.xz \
  | tar -xJ -C sig-toolchain --strip-components=1
export PATH="$PWD/sig-toolchain/bin:$PATH"

# Or build from source (requires an existing Sig compiler)
git clone https://github.com/SB0LTD/sig.git && cd sig
sig build -OReleaseFast
```

The executable and `lib/` directory are a matched toolchain unit. Normally Sig
finds the adjacent library automatically. If `SIG_LIB_DIR` is set globally,
unset it or point it at the extracted `sig-toolchain/lib`; mixing compiler and
library versions can make the build runner fail before your build begins.

It's language-compatible by design. Existing `.zig` files compile unchanged;
rename a source file to `.sig` when you're ready to enable strict mode.

## How it's built

```
build-llvm                 →  build-bootstrap              →  release
7 immutable LLVM closures    4 verified host bootstraps      4 LLVM-backed toolchains
```

Each stage publishes an exact manifest, SHA-256 set, source commit, producer,
and workflow run. Drafts become visible only after every required artifact and
target-specific execution probe succeeds. Bootstrap and final compilers also
run the canonical 224-test native compiler graph with an explicit fixed stack
budget, then cross-compile and validate an AArch64 object.

## License

Same as upstream Zig — MIT. See [LICENSE](LICENSE).
