# Sig Repository Guide

A functional walkthrough of every part of the `sig` repository: what it is, how
the pieces fit together, and where to look when you need to change something.

---

## 1. What Sig Is

Sig is a **Zig 0.17.0-dev compiler fork** built by [SB0LTD](https://github.com/SB0LTD).
It keeps the Zig language and adds `lib/sig`, a library that works in fixed
buffers and bounded containers which the caller provides. Source files end in
`.sig`; the compiler does not accept `.zig` files.

```
sig 0.6.15 (zig 0.17.0)
```

The repo is sovereign: it owns its bootstrap, its own build system, its standard
library, its release pipeline, and two independent compilers. An automated
workflow collects upstream Zig changes on a review branch, and a person merges
them.

### Capacity errors in one table

| Error | When it fires |
|---|---|
| `BufferTooSmall` | Output exceeds the caller-provided buffer |
| `CapacityExceeded` | A bounded container is full |
| `DepthExceeded` | Recursion hit its limit |
| `QuotaExceeded` | A resource cap was reached |

These are ordinary Sig error unions. Same `try`/`catch` syntax, same
parser, same compiler.

The compiler does not reject allocators: a `.sig` file that uses `std` and its
allocators compiles. `src/sig_diagnostics*.sig` holds diagnostics for allocator
use, but nothing in the compiler calls them yet, so staying allocator-free is a
convention of each project and not a guarantee of the compiler.

---

## 2. The Two Compilers

The repo contains two distinct compiler implementations. Understanding which is
which is the single most important thing when navigating the codebase.

### 2.1 Main Compiler (the Zig fork) — `src/` + `lib/`

This is the production compiler. It is a fork of the Zig compiler where every
`.zig` source file has been renamed to `.sig`. It uses **LLVM 22.1.8** as its
primary backend and supports the full Zig
target matrix.

| Subsystem | Location | What it does |
|---|---|---|
| Entry point | `src/main.sig` | CLI parsing, target resolution, drives the compilation |
| Compilation orchestration | `src/Compilation.sig`, `src/Compilation/` | Manages modules, imports, the build graph |
| Semantic analysis | `src/Sema.sig`, `src/Sema/` | Type checking, comptime evaluation, error emission |
| AIR (Zig's IR) | `src/Air.sig`, `src/Air/` | Lowered intermediate representation |
| Intern pool | `src/InternPool.sig` | String/type/value deduplication |
| Type & value systems | `src/Type.sig`, `src/Value.sig` | Type layout, value representation |
| Zcu (compilation unit) | `src/Zcu.sig`, `src/Zcu/` | Per-module state |
| Codegen backends | `src/codegen/` | One subdirectory per target architecture (see §2.1.1) |
| Linkers | `src/link/` | Output container writers (see §2.1.2) |
| LLVM/Clang C++ bindings | `src/zig_llvm.cpp`, `src/zig_clang_*.cpp` | FFI into LLVM and Clang for codegen and C/C++ compilation |
| Target definitions | `lib/std/Target.sig`, `lib/std/Target/Query.sig` | The `Target`, `Os`, `Abi`, `Cpu` models — this is where target triples are parsed |
| Standard library | `lib/std/` | The full Zig `std` ported to `.sig` |
| Sig-specific std extensions | `lib/sig/` | Fixed-capacity containers, buffer-oriented I/O, JSON/tar/zip, OS wrappers — the zero-alloc standard library additions |
| Compiler runtime | `lib/compiler_rt/`, `lib/compiler_rt.sig` | Soft-float helpers, memcpy/memset intrinsics, atomics fallback |
| C interop | `lib/c/`, `lib/include/` | C headers for `sig cc` cross-compilation |
| Vendored libc runtimes | `lib/libc/`, `lib/libcxx/`, `lib/libcxxabi/`, `lib/libunwind/`, `lib/libtsan/` | Pre-built libc/c++/unwind/TSan for cross-compilation targets |
| Project templates | `lib/init/` | What `sig init` copies into a new project |
| Web build support | `lib/build-web/` | WASM/web output helpers |
| Documentation generator | `lib/docs/` | Language reference generation |

#### 2.1.1 Codegen backends (`src/codegen/`)

Each subdirectory is a self-hosted backend that lowers AIR to machine code or
another IR:

| Backend | Directory | Notes |
|---|---|---|
| x86_64 | `src/codegen/x86_64/` | Self-hosted x86_64 |
| AArch64 | `src/codegen/aarch64/` | Self-hosted ARM64 — also drives the SB0 native target |
| ARM (32-bit) | `src/codegen/arm/` | ARMv7 |
| RISC-V 64 | `src/codegen/riscv64/` | |
| LoongArch | `src/codegen/loongarch/` | |
| MIPS | `src/codegen/mips/` | |
| s390x | `src/codegen/s390x/` | IBM Z |
| SPARC64 | `src/codegen/sparc64/` | |
| SPIR-V | `src/codegen/spirv/` | GPU shaders |
| Spork8 | `src/codegen/spork8/` | Custom 8-bit target |
| WebAssembly | `src/codegen/wasm/` | wasm32/wasm64 |
| C backend | `src/codegen/c/`, `src/codegen/c.sig` | Emits C source (used in bootstrap) |
| LLVM backend | `src/codegen/llvm/`, `src/codegen/llvm.sig` | The primary release backend — LLVM 22.1.8 |

#### 2.1.2 Linkers (`src/link/`)

| Linker | File(s) | Output format |
|---|---|---|
| ELF (vendored LLD) | `src/link/Elf.sig`, `src/link/Elf/`, `src/link/Lld.sig` | ELF objects/executables |
| ELF2 (self-hosted) | `src/link/Elf2.sig` | New self-hosted ELF linker — used for Solana sBPF and SB0 |
| Mach-O | `src/link/MachO.sig`, `src/link/MachO/` | macOS executables |
| PE-COFF | `src/link/Coff.sig` | Windows executables |
| WebAssembly | `src/link/Wasm.sig`, `src/link/Wasm/` | WASM modules |
| SPIR-V | `src/link/SpirV.sig`, `src/link/SpirV/` | SPIR-V modules |
| SB0 native | `src/link/Sb0.sig`, `src/link/Sb0Format.sig` | SB0X/SB0K flat images |
| C backend | `src/link/C.sig` | C source output |
| Plan9 | `src/link/aarch64.sig`, `src/link/riscv.sig`, `src/link/loongarch.sig` | Plan9-style a.out |
| TAPI | `src/link/tapi.sig`, `src/link/tapi/` | Apple text API stubs |
| DWARF debug info | `src/link/Dwarf.sig`, `src/link/Dwarf2.sig` | Debug sections |
| String table | `src/link/StringTable.sig` | Symbol name tables |

### 2.2 Zero-Alloc Compiler — `compiler/`

A **from-scratch, zero-allocation compiler** written in Sig. This is a separate,
smaller compiler with its own tokenizer, parser, semantic analysis, IR, codegen,
and linker — all built on fixed-capacity containers with no heap allocation. It
is the compiler that targets SB0 natively and is the basis for the `sig_build`
build system.

| Subsystem | Location | What it does |
|---|---|---|
| Entry point | `compiler/main.sig` | Zero-alloc compiler CLI |
| Core types | `compiler/core/target.sig` | Simplified `Target_Triple`: 6 arches, 5 OSes, 6 ABIs, 6 output formats |
| Core types | `compiler/core/types.sig` | IR node types |
| Core types | `compiler/core/containers.sig` | Bounded containers: `RingBuffer`, `BoundedVec` |
| Core types | `compiler/core/capacity.sig` | Fixed capacity plan — all buffer sizes are comptime constants |
| Frontend | `compiler/frontend/tokenizer.sig` | Lexer |
| Frontend | `compiler/frontend/parser.sig` | Parser |
| Frontend | `compiler/frontend/sema.sig` | Semantic analysis |
| Backend | `compiler/backend/codegen.sig` | Multi-target code generation (streams to a ring buffer) |
| Backend | `compiler/backend/linker.sig` | Bounded linker (sections, relocations, symbol resolution) |
| Backend | `compiler/backend/deep_model.sig` | Deep model for capacity prediction |
| Pipeline | `compiler/pipeline/streaming.sig` | Streaming compilation pipeline |
| Pipeline | `compiler/pipeline/deps.sig` | Dependency tracking |
| Pipeline | `compiler/pipeline/diagnostics.sig` | Error/warning collection |
| Pipeline | `compiler/pipeline/eviction.sig` | Cache eviction |
| Pipeline | `compiler/pipeline/compat.sig` | Compatibility shims |
| Bootstrap config | `compiler/bootstrap.sig` | Bootstrap host/target strategy |
| SB0 native runner | `compiler/sb0_native_runner.sig` | Boots as the compiler service under QEMU |
| Verification | `compiler/verification.sig` | Build verification harness |
| Tests | `compiler/tests/` | Zero-alloc compiler test suite |

**Target model difference**: the zero-alloc compiler has a deliberately
simplified target enum. It does **not** carry the full Zig target matrix (no
Android/Bionic, no FreeBSD/NetBSD/OpenBSD, no glibc version ranges). Adding a
new target here means extending `compiler/core/target.sig`, then updating every
exhaustive switch in codegen and the linker.

---

## 3. The Build System — `tools/sig_build/`

Sig does not use CMake or Zig's `build.zig` runner for its own builds. It uses a
custom **zero-allocator build system** called `sig_build`:

| File | Purpose |
|---|---|
| `tools/sig_build/main.sig` | Build system entry point |
| `tools/sig_build/build_api.sig` | The build API: `Build_Context`, steps, dependencies, modules |
| `tools/sig_build/cli.sig` | CLI argument parsing for `sig build` |
| `tools/sig_build/build_host.sig` | Host platform detection |
| `tools/sig_build/benchmark_capacity.sig` | Capacity benchmarking |
| `tools/sig_build/smart_capacity.sig` | Adaptive capacity sizing |
| `tools/sig_build/model_predictor.sig` | Predicts resource needs for the build graph |
| `tools/sig_build/memory_budget.sig` | Memory budget of the steps running at once: estimates, admission, measured peaks |
| `tools/sig_build/shared_budget.sig` | The budget shared by builds side by side on one machine (ledger file and its lock) |

The build graph is defined in `build.sig` at the repo root. It:

1. Generates `config.sig` / `build_options.sig` (the `config:sig` step).
2. Registers the repo's `std` module (`lib/std/std.sig`).
3. Compiles the compiler itself (`src/main.sig` → `sig` binary), wiring in imports (`build_options`, `aro`, `std`).
4. Optionally builds the LLVM pipeline (C++ sources → `zigcpp` archive → LLVM link step).
5. Installs the `lib/` directory.

Key options: `-Dno-lib`, `-Dno-bin`, `-Dstatic-llvm`, `-Denable-llvm`, `-Dstrip`,
`-Dversion-string`, `-Dllvm-prefix`, `-Dcpp-compiler`, and LLVM target-feature
flags.

---

## 4. Bootstrap — `stage1/`

Sig builds Sig. The bootstrap chain never uses upstream Zig to produce a Sig
release:

```
zig1.wasm → zig1.c → zig1.exe → zig2.c → zig2.exe/bootstrap → sig release
```

| File | Purpose |
|---|---|
| `stage1/zig1.wasm` | The immutable bootstrap seed (a WASM module) |
| `stage1/wasm2c.c` | Compiles `zig1.wasm` to C (`zig1.c`) |
| `stage1/wasm.h` / `stage1/wasm2c.c` | WASM runtime headers |
| `stage1/config.zig.in` / `config.sig.in` | Config templates filled during bootstrap |
| `stage1/zig.h` | Main C header for the bootstrap compiler |
| `stage1/FuncGen.h` | C function generation for the bootstrap |
| `stage1/InputStream.h` | Stream reader for bootstrap input |
| `stage1/float_stubs.c` | Soft-float stubs for MSVC builds |
| `stage1/win_undef_environ.h` | Windows-specific macro cleanup |
| `stage1/compiler_rt_msvc_math.h` | MSVC math intrinsics |
| `stage1/panic.h` | Panic handler for bootstrap |
| `stage1/wasi.c` | WASI support for the bootstrap |

The bootstrap scripts at the root drive this:

| File | Purpose |
|---|---|
| `bootstrap.sh` | Linux/macOS bootstrap |
| `bootstrap.ps1` | Windows bootstrap |
| `bootstrap.c` | C bootstrap driver |

**Windows strategy** (from `AGENTS.md`): the C-backend bootstrap has Windows
UB/runtime issues. Until fixed, Windows releases are **cross-compiled from the
Linux bootstrap** with LLVM linked (`-fllvm -flld -target x86_64-windows`). Do
not rely on the native Windows bootstrap for release output.

---

## 5. Release Pipeline — `.github/workflows/` + `ci/`

The release train produces four LLVM-backed toolchains plus an SB0 native runner:

| Target | Backend | Artifact |
|---|---|---|
| `x86_64-linux-musl` | Full LLVM 22.1.8 | `sig-x86_64-linux.tar.xz` |
| `aarch64-linux-musl` | Full LLVM 22.1.8 | `sig-aarch64-linux.tar.xz` |
| `aarch64-macos-none` | Full LLVM 22.1.8 | `sig-aarch64-macos.tar.xz` |
| `x86_64-windows-gnu` | Full LLVM 22.1.8 | `sig-x86_64-windows.zip` |
| `aarch64-sb0` | Native allocator-free | `sig-aarch64-sb0-runner.sb0k` |

### 5.1 Workflows

| Workflow | Purpose |
|---|---|
| `build-llvm.yaml` | Builds the 7 immutable LLVM 22.1.8 closures |
| `build-bootstrap.yaml` | Builds the 4 verified host bootstraps |
| `release.yaml` | Full release train — compiles, verifies, packages, publishes |
| `release-nollvm.yaml` | No-LLVM release (for SB0/native targets) |
| `finalize-bootstrap-release.yaml` | Finalizes and publishes bootstrap artifacts |
| `regen-zig1-wasm.yaml` | Regenerates the `zig1.wasm` bootstrap seed |
| `sig-sync.yaml` | Merges upstream Zig commits onto the review branch `sig-sync/upstream` |
| `test-build-runner.yaml` | Tests the `sig_build` runner |
| `test-preservation.yaml` | Ensures the test suite is preserved across syncs |
| `self-test-runner.yml` | Self-test runner |
| `no-libc-runtime.yml` | Freestanding/no-libc runtime tests |

### 5.2 CI scripts (`ci/`)

Per-platform build and test scripts:

| Script | Target |
|---|---|
| `ci/aarch64-linux-{debug,release}.sh` | AArch64 Linux |
| `ci/aarch64-macos-{debug,release}.sh` | AArch64 macOS |
| `ci/aarch64-freebsd-{debug,release}.sh` | AArch64 FreeBSD |
| `ci/aarch64-netbsd-{debug,release}.sh` | AArch64 NetBSD |
| `ci/aarch64-openbsd-{debug,release}.sh` | AArch64 OpenBSD |
| `ci/aarch64-windows-{debug,release}.ps1` | AArch64 Windows |
| `ci/loongarch64-linux-{debug,release}.sh` | LoongArch64 Linux |
| `ci/powerpc64le-linux-{debug,release}.sh` | PowerPC64LE Linux |
| `ci/build-sb0-codegen.sh` | SB0 codegen build |
| `ci/build-self-hosted-release.sh` | Self-hosted release build |
| `ci/finalize-bootstrap-release.sh` | Bootstrap release finalization |
| `ci/prove-native-build.{sh,ps1}` | Native build proof |
| `ci/normalize-sovereign.sh` | Sovereign source normalization |

CI fixtures live in `ci/fixtures/native-build/`, and LLVM patches in
`ci/patches/`.

**CI/CD rules** (from `AGENTS.md`):
- Never cancel running workflows. Push fixes and trigger a new run.
- Jobs that download/build LLVM must free disk space first (see the cleanup block in `AGENTS.md`).
- Prefer zstd level 19 for large LLVM artifacts.

---

## 6. Test Suite — `test/` + `tests/`

### 6.1 Main test tree (`test/`)

| Directory | What it tests |
|---|---|
| `test/behavior/` | Language behavior tests (the canonical suite) |
| `test/cases/` | Individual test cases |
| `test/c_abi/` | C ABI conformance |
| `test/link/` | Linker output correctness |
| `test/standalone/` | Standalone compilation tests |
| `test/src/` | Source-level tests |
| `test/cli/` | CLI behavior |
| `test/incremental/` | Incremental compilation |
| `test/release/` | Release-mode tests |
| `test/sig_bench/` | Benchmarks |
| `test/sig_pbt/` | Property-based tests |
| `test/sig_unit/` | Unit tests |

SB0-specific probes (exercising the zero-alloc AArch64 backend):

| Probe | What it validates |
|---|---|
| `test/sb0_codegen_probe.sig` | Basic AArch64 codegen |
| `test/sb0_aggregate_load_probe.sig` | Aggregate by-value loads |
| `test/sb0_data_segment_probe.sig` | Initialized data pointers |
| `test/sb0_enum_codegen_probe.sig` | Tagged unions / enums |
| `test/sb0_float_errunion_probe.sig` | Floats in error unions |
| `test/sb0_overflow_probe.sig` | Checked arithmetic |
| `test/sb0_partsplit_probe.sig` | Part-straddling aggregates |
| `test/sb0_saturating_probe.sig` | Saturating arithmetic |
| `test/sb0_wide_int_probe.sig` | 129-4096 bit integers, wide saturating and count ops |
| `test/sb0_vector_probe.sig` | `@Vector` operators, masks, scan kernels |
| `test/sb0_builtins_probe.sig` | `@memset`, atomics, inline asm, page size (also `-ODebug`) |
| `test/sb0_os_layer_probe.sig` | SB0 `os.sig` layer: console, clock, threads, mutex, TLS |
| `test/sb0_errunion_optional_probe.sig` | Error unions of optionals |
| `test/sb0_database_codegen_probe.sig` | Real database engine |
| `test/sb0_custom_entry_probe.sig` | Custom entry points |
| `test/sb0_runner_probe.sig` | Native runner end-to-end |
| `test/sb0_target_contract.sig` | Target contract conformance |
| `test/sbpf_solana_entrypoint_probe.sig` | Solana sBPF entrypoint |

### 6.2 Integration tests (`tests/`)

| File | Purpose |
|---|---|
| `tests/test-bootstrap-build-exe.ps1` | Bootstrap build-exe verification |
| `tests/test-cross-compile-windows.sh` | Windows cross-compile verification |
| `tests/bug-condition-exploration.ps1` | Bug reproduction harness |

---

## 7. Tools — `tools/`

### 7.1 Build drivers

| File | Purpose |
|---|---|
| `tools/build-sbpf.ps1` | Solana sBPF build driver (`sig build-lib -dynamic -target sbf-solana-solana ...`) |

### 7.2 Codegen / spec generators

| File | Purpose |
|---|---|
| `tools/gen_spirv_spec.sig` | Generates the SPIR-V spec from the registry |
| `tools/gen_loongarch_encoding.sig` | LoongArch instruction encoding |
| `tools/gen_outline_atomics.sig` | Outline atomics generation |
| `tools/gen_parser_oracle.sig` | Parser oracle generation |
| `tools/gen_stubs.sig` | Stub generation |
| `tools/update_cpu_features.sig` | CPU feature database updater |
| `tools/update_clang_options.sig` | Clang option database updater |
| `tools/update-linux-headers.sig` | Linux header sync |
| `tools/update_glibc.sig` | glibc header sync |
| `tools/update_mingw.sig` | MinGW header sync |
| `tools/update_freebsd_libc.sig` | FreeBSD libc sync |
| `tools/update_netbsd_libc.sig` | NetBSD libc sync |
| `tools/update_openbsd_libc.sig` | OpenBSD libc sync |
| `tools/update_crc_catalog.sig` | CRC catalog updater |
| `tools/process_headers.sig` | Header processing |
| `tools/gen_macos_headers_c.sig` | macOS header generation |
| `tools/fetch_them_macos_headers.sig` | Fetches macOS SDK headers |
| `tools/macos-headers.c` | macOS header C helper |
| `tools/generate_linux_syscalls.sig` | Linux syscall table generator |

### 7.3 Sig-specific tools

| Tool | Purpose |
|---|---|
| `tools/setup-sig/` | Sig installation/setup tool |
| `tools/sig_build/` | The zero-alloc build system (see §3) |
| `tools/sig_coverage/` | Code coverage tool |
| `tools/sig_readme/` | Generator of the README before 0.6.15. Not used: README.md is edited by hand, and `tools/sig_sync/` writes its sync status |
| `tools/sig_sync/` | Upstream Zig sync automation |
| `tools/sig_sync_watcher/` | Watches for sync triggers |
| `tools/sig_conflict_resolver/` | Merge conflict resolver for sync |
| `tools/spirv/` | SPIR-V grammar tools |
| `tools/loongarch/` | LoongArch encoding tables |
| `tools/crc/` | CRC catalog |
| `tools/check_mingw.sig` | MinGW environment checker |
| `tools/doctest.sig` | Documentation test runner |
| `tools/docgen.sig` | Documentation generator |
| `tools/dump-cov.sig` | Coverage dump tool |
| `tools/incr-check.sig` | Incremental compilation checker |
| `tools/migrate_langref.sig` | Language reference migrator |
| `tools/generate_JSONTestSuite.sig` | JSON test suite generator |
| `tools/bsp.sig` | Build system probe |

---

## 8. Special Targets — `compiler/` docs

The repo supports several non-standard targets, each with an authoritative
contract document:

| Document | Target | Key points |
|---|---|---|
| `compiler/SB0_ABI_TARGET.md` | `aarch64-sb0` | Consolidated SB0 native userspace ABI. SB0X (userspace) and SB0K (kernel) are artifact kinds, not separate OS targets. Reserves `x18`. Trap wrappers use `svc #0`. Output is the native SB0 flat image, not ELF/PE. |
| `compiler/SB0_NATIVE_RUNNER.md` | SB0K runner | The wire contract for the SB0 native runner that boots as the compiler service under QEMU. Request/response format, fixed-capacity pipeline. |
| `compiler/SBPF_SOLANA_TARGET.md` | `sbf-solana-solana` | Solana sBPF on-chain programs. First-class target via `-target sbf-solana-solana -mcpu sbpfv3`. Self-hosted ELF linker (not LLD). Float-free, no-`compiler_rt` profile. SIMD-0178 static syscalls. |
| `compiler/ANDROID_SDK_ROADMAP.md` | Android (planned) | Roadmap for Android SDK support. Main compiler already has the target machinery; zero-alloc compiler and build drivers are the gap. |

---

## 9. Sync & Sovereignty

Sig takes upstream Zig's commits in through a review branch:

- The `sig-sync.yaml` workflow fires on every upstream Zig commit.
- It merges each waiting commit in Sig's names onto `sig-sync/upstream` and stops
  at a real conflict with Sig's code. A person settles that, opens the pull
  request and merges it. See `tools/sig_sync/README.md`.
- `tools/sig_sync/` holds the tools; `tools/sig_sync_watcher/` starts the workflow.
- `ci/normalize-sovereign.sh` ensures the repo stays sovereign (no `.zig` source
  files tracked; bootstrap and release use Sig, not upstream Zig).

The `.forgejo/` directory mirrors CI for a Forgejo instance, and
`.github/branch-protection.yml` enforces branch rules.

---

## 10. Top-Level File Reference

| File | Purpose |
|---|---|
| `build.sig` | The build graph (compiles the compiler via `sig_build`) |
| `build.sig.zon` | Package manifest (dependencies, paths) |
| `build_wasm.sig` | WASM build configuration |
| `bootstrap.sh` / `bootstrap.ps1` / `bootstrap.c` | Bootstrap scripts (platform-specific) |
| `build-llvm-local.ps1` | Local LLVM build helper |
| `CMakeLists.txt` | CMake config for stage1 (host OS detection, C backend flags) |
| `cmake/` | CMake modules |
| `CHANGELOG.md` | Release history (0.2.0 → 0.6.15) |
| `README.md` | Project readme (what Sig is, install, first program) |
| `REPO_GUIDE.md` | This file |
| `LICENSE` | MIT license |
| `AGENTS.md` | Agent guide (bootstrap rules, Windows strategy, CI/CD rules, specs to preserve, SB0 target) |
| `.gitattributes` / `.gitignore` / `.graphifyignore` / `.mailmap` | Git config |
| `main.exe` / `sig.lib` / `sig.ico` / `sig.rc` / `sig.png` | Windows resource files and build artifacts |
| `ci-log.txt` / `ci-out.txt` | CI log captures |

---

## 11. Where to Look When...

| You want to... | Start here |
|---|---|
| Add a new target triple to the main compiler | `lib/std/Target.sig`, `lib/std/Target/Query.sig` |
| Add a new target to the zero-alloc compiler | `compiler/core/target.sig` |
| Add a new codegen backend | `src/codegen/<arch>/` (main) or `compiler/backend/codegen.sig` (zero-alloc) |
| Add a new linker output format | `src/link/` (main) or `compiler/backend/linker.sig` (zero-alloc) |
| Change the build graph | `build.sig` |
| Change the build system itself | `tools/sig_build/` |
| Fix a bootstrap issue | `stage1/`, `bootstrap.{sh,ps1}`, `compiler/bootstrap.sig` |
| Add a CI target | `.github/workflows/`, `ci/` |
| Add a release target | `.github/workflows/release.yaml`, `ci/` |
| Understand the SB0 native target | `compiler/SB0_ABI_TARGET.md`, `compiler/SB0_NATIVE_RUNNER.md` |
| Understand the Solana sBPF target | `compiler/SBPF_SOLANA_TARGET.md`, `tools/build-sbpf.ps1` |
| Understand the Android roadmap | `compiler/ANDROID_SDK_ROADMAP.md` |
| Run the test suite | `test/` (see `test/tests.sig`, `test/behavior.sig`), `compiler/test_all.sig` |
| Sync from upstream Zig | `.github/workflows/sig-sync.yaml`, `tools/sig_sync/` |
| Understand allocator-free Sig | `README.md` (§"The Sig library"), §1 of this guide |
| Check the development rules | `AGENTS.md` |
