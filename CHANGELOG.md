# Changelog

All notable changes to Sig are documented here.

Sig follows [Semantic Versioning](https://semver.org/). Release tags encode both the Sig version and the upstream Zig language-base version: `sig-X.Y.Z-zigA.B.C.<sha>`.

## [Unreleased]

Sig no longer contains or uses LLVM, Clang or LLD. Sig alone builds every release, and a release
reproduces itself.

### Removed
- `-fllvm`, `-flld`, `-fclang`, `-femit-llvm-*` and the commands `clang`, `ld.lld` and `wasm-ld` are errors.
  The `-fno-` forms do nothing. `std.sig.llvm` is gone.
- Targets that only LLVM had: Hexagon, Lanai, MSP430, NVPTX, AMD GCN, VE, XCore, ARC, C-SKY, Xtensa and
  PA-RISC. They give a clear error, and so does x86-64 with pointers of 32 bits (x32).

### Changed
- C files no longer go through Aro: C is a mode of the C++ front end in zpm (`src/cxx`).
- The C source of the bootstrap is half as large: `zig2` has the code generator and the linker of its own
  computer only. GCC gets through it with 5 GB of memory.
- The newer ELF linker is the default for every ELF target. It links about three times as fast.
  `-fno-new-linker` picks the older one.
- M68k: `long double` has 80 bits (an ABI change).
- macOS: `-fincremental` no longer picks the unfinished linker, which crashed. Programs built without it
  have no room for updates in them, and are up to half as large. The compiler for a Mac links in a third
  of the time.
- Linker options that Sig does not implement are errors. They were ignored before.
- Optimized programs no longer contain functions that nothing refers to, mostly those that were copied
  into all their callers. `--no-gc-sections` keeps them.
- x86-64: jumps take two bytes where that is enough.

### Added
- An optimizer of our own, written in Sig and free of allocators, for every processor Sig has. It lives in
  zpm (`src/opt`), and release builds take it from the commit in `ci/zpm.commit`. `SIG_OPTIMIZER=off` in
  the environment turns it off, `SIG_OPT_OFF` leaves out passes by name, `SIG_OPTIMIZER_WHY=1` prints
  the functions it left alone and why.
- Code for x86 and x86-64, ARM, Thumb and ARM64, RISC-V, LoongArch, PowerPC, MIPS, s390x, SPARC, 68000,
  AVR, WebAssembly, Solana sBPF v0 to v3 and Linux eBPF v1 to v4 (with BTF, maps and ksyms).
- C, C++, Objective-C and Objective-C++ (macOS, with ARC and blocks) in a front end of our own. It builds
  musl, libc++, libc++abi and libunwind, and takes `*-windows-msvc` as well. What is missing is in zpm's
  `docs/CXX.md`.
- C and C++: `<immintrin.h>` up to AVX2 and AVX-512 on vectors of 128 and 256 bits, `arm_neon.h`,
  `arm_sve.h`, `arm_acle.h` and `wasm_simd128.h`; `target("...")`, `asm goto`, `_Float16`, soft-float
  targets and atomics of 16 bytes.
- C and glibc for LoongArch of 32 bits (`loongarch32-linux-gnu` and `-gnusf`), with and without the
  feature 32s. Its libunwind has no code for that processor: no C++ exceptions.
- Windows with Visual C++'s headers and libraries: `<windows.h>` in C and C++ up to C++20 for x86-64, ARM64 and
  32-bit x86, with exceptions, objects by value, `__ptr32`, `__ptr64` and, on 32 bits, `__asm { }` and
  `__declspec(naked)`.
- `sig cc` works as a compiler driver for make, CMake and autoconf.
- An assembler of our own for `.s` and `.S` files, inline and global assembly, with the vector
  instructions of every processor above.
- `-flto`: small functions are copied between files of C, C++ and Sig, and from archives.
- ELF linker: IFUNC, calls beyond the reach of a branch on ARM, Thumb, ARM64 and PowerPC,
  `--hash-style=both`, constructor priorities, `--icf`, and linker scripts for PIE, shared libraries and
  thread-local variables.
- COFF linker: PDB files, `sig lld-link` with the command line of link.exe, several inputs in one object.
- `ar` and import libraries are written by Sig.
- The stack protector, stack probes, `-fcf-protection`, `-mbranch-protection`, `-fsanitize-thread`,
  `-ffuzz` and the checks for undefined behavior work on C, C++ and Sig code.
- Debuggers see the types, variables and blocks of C and C++, find variables in registers on x86-64 and
  ARM64, and stack traces of optimized programs show inlined calls. `-gz` and `-gsplit-dwarf` work.
- Vectors are arguments and results of C functions on every processor, in C, C++ and Sig. On Windows the
  C convention test passes on x86-64 and x86, with vectors of every size and with AVX.
- `sig build` has steps for the other test suites: `test-standalone`, `test-cli`, `test-compiler`,
  `test-errors`, `test-incremental`, `test-safety`, `test-stack-traces`, `test-error-traces` and
  `test-debugger`.

### Fixed
- Linux programs with glibc: a variable of the C library that has several names, such as `environ`, was a
  different one in the program than in the library, so the programs it started got no environment.
- Calls with more than four results, such as vectors of six elements on SPARC, did not compile.
- MIPS: exceptions through functions that save floats, and floats that outlive a caught exception:
  libunwind never copied them, and swapped the halves on big-endian O32.
- C++: what `if (x) Lock l(m);` declares without braces is destroyed with the branch, not behind it.
- C and C++: a directory for headers that is named twice is searched once, which `#include_next` needs.
- ThreadSanitizer's library is built without Clang; `-fsanitize-coverage-trace-pc-guard` on Linux.
- `sig build --summary all` no longer crashes now and then at the end of a build with temporary files.
- Shared libraries without libc: thread-local variables come from the program's loader.
- `std.DynLib` finds symbols without a version in a library with a table of versions.
- M68k: a struct with an array of one float comes back in `fp0`, as in C.
- ARM64 without the optimizer: a result with a part of no bytes made the compiler crash.
- Windows: writing one byte many times to a file made a system call for each of them.
- ARM64 Windows: functions with 64 KB and more of variables did not compile in C, nor in Sig with a tail call.
- ARM64 without the optimizer: an optional of an empty array as the result of a block made the compiler crash.
- ARM64 without the optimizer: `@memset` of 2, 4 or 8-byte elements could leave the slice with a length of 0;
  a branch, a comparison of optionals or one of two `f80` or `f128` could overwrite a value when every
  register was in use; and a `switch` prong with several ranges of more than 32 values took the wrong
  values. What that way cannot do goes through the optimizer, in every mode.
- ARM64 and x86-64: functions with an `f16`, and those of more than 40,000 instructions, are optimized as well.
- ARM64: conditional jumps of more than 32 KB (1 MB) in optimized functions.
- The assembler takes Apple's spelling of the SHA-2 instructions, `sha256h.4s q0, q1, v2`.
- Thumb: error traces name the right line of calls that are in each other.
- RISC-V with 32 bits and floats of 64 (`ilp32d`): a struct of two `f64`, or of an `f64` and an integer, is
  an argument and a result of C functions in registers, as other compilers have it. It went by address.
- 32-bit Windows programs have lines and variables for debuggers, and stack traces name the right line.
- Windows: names in stack traces are those of the functions alone, as on other systems, and the debug
  sections of C files built with `-gdwarf` stay in the program.
- C for Windows with MinGW: data of another DLL (`__declspec(dllimport)`) is read through its pointer.
- ELF linker: unwinding past a function that an incremental update had replaced stopped there, and `-r` lost
  `.eh_frame`.
- MIPS release 6: some debug programs did not compile.
- LoongArch with 32 bits goes through the optimizer in every mode; functions with floats made the
  compiler crash.
- `-femit-asm` works with `-fno-emit-bin`.
- `sig doc` compiles again, and `b.addConfigHeader` writes the same file on every system.
- ELF linker: the compiler could crash while it wrote the debug information of an empty block or inlined
  function, when that made the file grow.
- ELF linker: constants with addresses in object files (`.data.rel.ro`) stayed writable in the program.
- Solana: objects with a section for each function had nothing in these sections, so that C programs did
  not find the functions of the compiler's library.
- WebAssembly: an object made with `nontrapping_bulk_memory_len0` could not be linked.
- `translate-c`: a member of an unnamed struct or union could be read from the wrong field.
- Optimized programs for macOS with debug information made the compiler crash, as did `-fno-new-linker`:
  functions that are only in the places of their calls had no entry.
- WebAssembly: slices travel as two values, so that a tail call can pass one on; an optional of an empty
  value with an alignment (`?[0]u64`) made an invalid module.
- A byte stored in a small array at a variable index could be lost in optimized 32-bit programs.
- C and C++: files of more than 32 million tokens, functions with more than 512 labels,
  `__builtin_prefetch`, and the built-in functions of `_Float16` and `__float128` (`__builtin_inff128`,
  `__builtin_sqrtf16` ...). `fabsl` and `copysignl` need no library.
- `stage1/zig1.wasm` is made by Sig alone, and a compiler without zpm's packages compiles again.
- Windows: stack traces went wrong after a function that ends in a call which does not return, such as a
  panic.
- Inline assembly for ARM64 in debug builds takes symbols next to operands, `adrp %[x], name`.
- ELF linker: `--icf` also folds functions on ARM.
- On Windows the compiler could stop with `INVALID_PARAMETER`, about once in 1000
  compilations, when several ran at once. Windows returns it for a valid call that opens
  a cache file. `std.Io` now repeats the call.
- Windows programs could crash on processors without AVX when built with `-fno-lld`: object files did not
  say how their constants must be aligned, and the linker took 1 byte.
- With `-fno-lld`, `-femit-bin=DIR/program.exe` failed for Windows: the import library's path had `DIR` twice.
- Current macOS versions did not start programs built without LLVM ("vm address out of order"): the
  linker listed the segments in another order than their addresses.
- Without LLVM and LLD on macOS, a variable that only holds a pointer to another one started as null, and
  variables aligned to more than 16 bytes could miss their alignment.
- With `-fno-lld`, large Windows programs could reserve so much address space that Windows refused to
  start them.
- With `-fno-lld`, thread local variables of Windows programs could miss their alignment, and every
  thread got a block of 64 KB for them. The block has the size and alignment they need now.
- The aarch64 backend read a field of an extern variable from the wrong address.
- The aarch64 backend passed a struct that starts with an integer and goes on with floats, such as
  `{ i64, f64 }`, in the wrong registers. C functions got wrong values.
- Byte swaps of odd-sized integers used a shift amount of the wrong type inside the
  compiler, which a compiler built with checks rejected.
- The aarch64 backend (SB0) accepts asm inputs that share an output's register
  (`"0"`). std.crypto uses them since 0.7.0 and did not compile without them.
- The aarch64 backend keeps a value alive in a loop when only an asm input in
  the loop uses it.
- The compiler could crash in the aarch64 backend (SB0) on a large function that
  calls another one returning a struct, when the values in use filled all registers.
- The SB0 linker freed the name of a `.global` label in global asm twice, which could
  abort the compiler.
- The compiler read one element too many for `"ab" ** 3` and other repeated
  arrays with a sentinel.
- Without LLVM, x86-64 multiplication of integers wider than 64 bits could miss
  an overflow: `@mulWithOverflow` answered 0, `*|` did not saturate, and the
  safety check of `*` stayed silent. The product itself was right.
- Without LLVM, converting an `f16` to an `f128` on x86-64 Windows gave 0. The
  compiler itself did this at compile time in such a build, so constants could be
  wrong as well.
- ARM64 without LLVM, wrong results: shifts of 65 to 128 bit integers, `@abs` of them
  and `@errorName` could give both halves of the result the same register when registers
  ran out, and `@mod` of `f80` and `f128` with operands of different signs was wrong.
- ARM64 without LLVM, programs with debug information: a struct of floats passed as an argument, such as
  `{ f64, f64 }`, had wrong values after the first.
- ARM64 without LLVM, compiler crashes and refusals: checked addition of integers above
  128 bits, `f128` in an array argument, tuples of one 16-byte union, comparing optional
  errors and `?void`, `switch` on a pointer or on the smallest `i64`, unions without
  payload made from their tag, constant extern structs with function pointers, and
  atomics on `f16`, `f32`, `f64` and integers of odd widths.
- Windows programs linked without LLD: the linker could write past the end of its list of
  nodes when it added the jump to an imported function.
- ARM64 without LLVM, wrong results: `@unionInit` with a value known only at run time put
  it where the tag belongs when no payload of the union needs a greater alignment than the tag,
  and setting the tag of a union with a single field wrote past the end of the union.
- ARM64 without LLVM: `undefined` is written as 0xaa bytes in the safe modes, `@freeze`
  of a `bool` gives a `bool`, a success stored in an error union whose payload has no bits
  is stored, and `bitpack` values that started out undefined compare by their own bits.
- ARM64 without LLVM: float `@mod` could overwrite values that live across it, and gave wrong results for `f16`; `<<|` by 32 or 64 bits and more did not saturate, and shift amounts of more than 64 bits did not compile; `@cVaArg` of `f16` and `f32` read the wrong bits; a 16-byte union without a tag and a one-element vector of `f128` crashed the compiler.
- Windows without LLVM: `@mod` of `f128`, and of vectors of `f80`, passed wrong arguments.
- ARM without an ABI name in the target (`arm-freestanding-none`): converting between `f16` and `f32` asked for
  functions that compiler_rt has under other names, and the program did not link.
- Without LLVM, a function on x86-64 that ends in `unreachable` could crash the compiler.
- Windows: several exports with one name crashed the linker. The strong one now
  wins over the weak ones, as elsewhere.
- The SB0 linker respects the alignment of globals, constants and functions, exports
  constants, and prefers a strong export to a weak one.
- The aarch64 backend (SB0) has the operations it lacked: `@freeze`, labeled
  `switch` with `continue`, `switch` on integers wider than 64 bits, error checks
  through a pointer, bit casts of arrays and of vectors with odd elements, vectors
  of `f80`, conversions between `f80` and very wide integers, and values made of
  three floats.
- `@cVaArg` on aarch64 read the wrong place after the first float.
- Vectors of odd-sized integers have the same layout on aarch64 (SB0) as on x86-64:
  every element takes whole bytes. Only vectors of `bool` are packed.

## [0.7.1] — No more crash on machines with few processors

A fix for 0.7.0. If you come from 0.6, your code needs edits first: they are
listed under 0.7.0.

### Fixed
- The compiler could crash without a message when it compiled very large functions
  on a machine with few processors, such as a small CI runner. Its main thread,
  which then generates code too, had a 16 MiB stack. It now has 60 MiB, like the
  other threads. Older versions have the same problem.
- `sig build` shows a step's errors again when there are very many of them. It
  printed only that the step had failed. It shows the first 4 KiB and says when
  there may be more.

### Added
- `sig build`: a program can set the stack size of its main thread, with
  `.stack_size = 64 << 20` in `addCompileStep`. Without it the default stays
  16 MiB.

## [0.7.0] — All of Zig, LLVM 23

Every change of upstream Zig up to `f914f9f602` of 26 December 2026 is in: 577
since 0.6.15, 37 of them settled by hand where Zig and Sig had changed the same
lines. The compiler is built on LLVM 23.1.8 (was 22.1.8).

Zig changed the language and the standard library in this stretch, so most
programs need edits. What to change is listed first.

### What to change in your code
- `packed struct` and `packed union` are spelled `bitpack`. The old word still
  works for now, and `sig fmt` rewrites it.
- Mixing operators whose order is easy to misread needs parentheses: `<<` and
  `>>` with arithmetic or with `|` and `&`; `|`, `&` and `^` with each other;
  `%` with `*` and `/`; `and` with `or`; `orelse` and `catch` with arithmetic
  after them or with each other. The error names the two operators. The order
  itself did not change.
- `std.debug.assert` is `std.safety.assert`.
- Containers start as `.empty`, not `.{}`. The managed hash maps and lists are
  gone: pass the allocator to each call. `std.StringArrayHashMapUnmanaged` and
  its relatives are `std.array_hash_map.String`, `.Auto` and `.Custom`.
- `std.ascii.lowerString` and `upperString` return nothing.
- `std.elf` constants are typed enums: `std.elf.DT_NEEDED` is `.NEEDED`.
- `std.Target` names follow one spelling: `isAARCH64` is `isAarch64`,
  `isPowerPC` is `isPowerpc`, `aarch64_be` is `aarch64be`. Some CPU features
  were renamed or removed.
- **ABI names changed.** `gnueabihf` is `gnu`, `musleabihf` is `musl`, `eabi` is
  `sf`. Targets without an operating system now pass floats in integer registers
  (`sf`) unless the target names an ABI: name one if your kernel or firmware uses
  floating point registers across calls.
- AVR and AMD GPU targets need an explicit CPU model.
- The CPU model `generic` is gone from most architectures: name the
  architecture instead, such as `armv8a` for ARM64, or use `baseline`.
- `sig objdump` has new options and tables; see `sig objdump --help`.

### Added
- From Zig: `@freeze`, `@deprecated`, `.len` on vectors and `++` of vectors,
  SPIR-V acceleration structures and ray queries, and more of the C library
  written in the language itself instead of C.
- `sig build`: `-Dlog=<err|warn|info|debug>` selects which compiler log messages
  are built in. A plain `-Dlog` still means all of them.

### Kept, although Zig removed it
- `.rc` files and icons in Windows programs, `sig rc` and `sig translate-c`. Zig moved
  these out to packages; Sig programs use them.
- `sig objdump` still disassembles sBPF programs (`-d`, `--disassemble=`), prints
  one-line summaries (`--summary`) and lists Mach-O and WebAssembly files.
- The `sbf` spelling of the Solana architecture and its default CPU.

### Fixed
- ARM64 native backend: returning the error of an error union whose value is 9
  to 16 bytes, such as a slice, through an inlined function left two registers
  reserved for the rest of the function.
- ARM64 native backend: initialising a `bitpack` struct crashed the compiler.
- Native COFF linker: libraries it wrote could not be read back. A weak symbol
  with a definition in the same file carried an address where the format
  requires 0.
- Two Sig releases built from the same Zig version shared cache entries, and the
  second one could crash on files the first had cached. The key now holds the
  Sig version.
- `sig fmt` leaves code between `// zig fmt: off` and `// zig fmt: on` alone, as
  it does for `// Sig fmt:`. It used to reformat such code in files from Zig.

### Building Sig
- 0.6.15 cannot build this source directly, because the language changed in
  between. `ci/build-bridge.sh` makes the compiler that can. The published
  bootstrap already contains that step.

## [0.6.15] — In Sync with Zig Again, Structs by Value on x86-64

129 changes from upstream Zig, fixes for silent wrong results, and build-runner
additions. The language is Zig 0.18.0-dev now (was 0.17.0-dev). Rebuild
anything compiled with the LLVM backend that passes structs by value to or from
C on x86-64 Linux, macOS or BSD, that passes 16-byte aligned structs to or from
C on ARM64, or that uses float `@mod` with a negative divisor.

### Added
- `sig build`: a compile step's own `optimize` and `target` count. Both fields
  existed and were ignored; every program took the build's `-Doptimize` and
  `-Dtarget`. A step that sets neither still follows the build, and test steps
  still compile in Debug.
- CI runs the C ABI and behavior tests through the LLVM backend in every
  optimize mode, and builds the projects that `sig init` creates.

### Upstream Zig
- Sig contains Zig up to `6c78e9250d` of 6 October 2026: 129 changes, 13 of them
  settled by hand where Zig and Sig had changed the same lines. Zig's next
  change moves to LLVM 23, which Sig has not done yet; the sync continues there.
- Among the fixes: RSA-PSS signature verification, strict Ed25519 decoding,
  constant-time selection in `std.crypto.ff`, AES-SIV with empty input, a
  double free in the build system's web server, `@shrExact` in safe modes, and
  a miscompiled `switch` in the native x86-64 backend.
- Faster `std.crypto`: AES and AEGIS without hardware AES, ECDSA and secp256k1
  verification, vectorized Argon2, parallel BLAKE3 and KangarooTwelve.
- **Removed by Zig:** WASI with libc (`-lc` for `wasm32-wasi`; `sig build`
  no longer asks for it there), and the linkages
  `.internal` and `.link_once` of `@export` and `@extern`.
- **Moved by Zig:** start-up of thread-local storage is part of compiler-rt.
  `std.os.linux.getauxval` is for programs without libc; with libc, use
  `std.c.getauxval`. `gcc_dir` in a libc file is `cc_dir`; the old name still
  works.

### Changed
- `sig build`: one step or module can have 256 imports (was 64), and a build
  over the limit names the step, its count and the limit. Before, it stopped
  with a bare `CapacityExceeded`.
- README rewritten: what Sig is, how to install it and a first program. The
  release notes it carried are all in this file. The Spoon is back, with a
  status that the upstream sync writes itself. It no longer says that
  allocator use in a `.sig` file is a compile error, or that `.zig` files
  compile unchanged: neither is true of the compiler.

### Fixed
- `sig init` works again. The template asked for a build API that no longer
  exists and a file it did not ship. It now creates a program, a module with
  tests and a `build.sig` that connects the Sig library; `--minimal` creates a
  `build.sig` that builds.
- LLVM backend, x86-64 Linux/macOS/BSD: structs passed by value to or from C
  could arrive with garbage. The six integer registers' limit was applied to
  integer and floating point arguments added together, so for example the third
  `struct { double x, y; }` after two integers was looked for on the stack while
  C had put it in registers. Both directions were affected, in every optimize
  mode that uses LLVM. Registers of the two kinds are now counted separately,
  and the hidden return pointer counts as an integer one.
- LLVM backend: a struct that has to be passed in memory to a variadic C
  function was passed as a pointer instead.
- LLVM backend, ARM64: a 16-byte struct aligned to 16 bytes could arrive with
  garbage when passed to or from C after an odd number of integers. C skips a
  register to start it at an even one; Sig did not. PowerPC64 had the same
  fault. Port of upstream Zig `a6e5656401`.
- Float `@mod` with a negative divisor gave the remainder instead: `@mod(5.5,
  -3.0)` was 2.5, not -0.5. At run time this affected the LLVM backend; at
  compile time, every backend. Port of upstream Zig `961d5c8c5b`, plus a fix of
  Sig's own for compile time.
- LLVM backend: copying a constant with a nested struct or union whose field has
  a lowered alignment (`u16 align(1)`), or an array of unions with trailing
  padding, gave wrong bytes. Port of upstream Zig `bca1cc3eef`.
- `@mulAdd` on processors without the hardware instruction returned NaN for some
  valid inputs and rounded others twice. Port of upstream Zig `ea7667f5a5`.
- `slice[start..][0..len]`: when `start + len` wrapped around, the bounds check
  of the safe modes passed. It is now an integer overflow panic. Port of
  upstream Zig `60f9649756`.
- `std.crypto.ff`: stricter overflow checks when converting to and from integers
  and bytes. Port of upstream Zig `20af0e10a1`.
- `std.Io.Reader`: a very large length no longer overflows in `discardAll`,
  `fill` and `streamExactPreserve`. Port of upstream Zig `79aba0d08a`.
- `sig --help` names `sig` and `build.sig`, not `zig` and `build.zig`.
- The upstream sync works again, after failing since 17 September. It collects
  Zig's commits on the branch `sig-sync/upstream` for review and stops at a real
  conflict. Before, a conflict replaced Sig's file with Zig's on master.
- `sig build test-c-abi` pointed at a file that no longer exists.

## [0.6.14] — LLVM Backend: Signed to Unsigned Integer Casts

Bug-fix release for silent wrong results. Rebuild anything compiled with the
LLVM backend of an earlier 0.6 release.

### Fixed
- LLVM backend: `@intCast` from a signed integer to a narrower unsigned one
  silently gave wrong results for values in the upper half of the destination's
  range. The truncation carried `nsw`, which makes those values poison. Vector
  casts saturated (`i32` 200 to `u8` 127). For scalars the narrowed value itself
  was right, but the optimizer could take its top bit as clear, so
  `b & 0x80 != 0`, `b >= 128` or a sign test after `@bitCast` came out wrong;
  a comparison could be wrong in Debug as well. Code built with 0.6.13 or an
  earlier affected release should be rebuilt. Port of upstream Zig `efa5bfa9bf2d`.

## [0.6.13] — Build Runner: One Memory Budget for Builds Side by Side

Build-runner and runtime-library release: the compiler and every target's
output are unchanged from 0.6.12.

### Added
- `sig build`: builds running side by side on one machine share one memory
  budget ([doc](doc/build-memory-budget.md#builds-side-by-side)). Each build's
  running steps count against every build's budget, through a ledger file in
  the temp directory that every scheduler pass reads and updates under an
  operating-system file lock. A step still always starts when nothing runs on
  the machine; a build that has waited 10 seconds with nothing running gets
  priority; a crashed build's share lapses after 10 seconds. The default
  budget adds back what the other builds hold. `SIG_BUILD_SHARED_BUDGET`
  moves the ledger or (`0`) turns sharing off. Before, two builds started
  together each took 3/4 of the free memory as their own.
- `lib/sig/os.sig`: `openReadWriteCreate`, `lockFileExclusive`, `unlockFile`
  (`flock` / `LockFileEx`) and `sleepMs`.

## [0.6.12] — Native `aarch64-sb0` Backend: Constant Byte Runs

Bug-fix release for the native (non-LLVM) AArch64 backend that the
`aarch64-sb0` targets use. Code generation for every other target is
unchanged.

### Fixed
- A register-sized load from a byte-sized array constant (`[N]u8`, `[N]i8`,
  `[N]enum(u8)`, `[N]bool`) read every element as an unsigned integer. An
  `undefined` element, a negative `i8` or an enum value read another field of
  the interned value and embedded a byte that depended on the compiler's
  thread scheduling: wrong values, and builds of one source that differed
  from run to run (RamSQL's SB0X server came out in many variants). Elements
  are now read by kind; undefined bytes read 0xaa like every other undefined
  constant. RamSQL's SB0X server now builds to the same image every time.
- QEMU regression probe `test/sb0_const_byte_run_probe.sig`.

### Release
- The macOS compiler (`aarch64-macos`) is cross-built on Linux, like the
  Windows one, so a release no longer waits hours for a macOS runner. A Mac
  runs the published compiler afterwards (`verify-macos`: version, the
  compiler's tests, an AArch64 object) without blocking publication. The
  archive no longer carries a `bin/Sig` alias (macOS volumes are
  case-insensitive; `sig` answers to `Sig`).

### Known
- With `-j1` or `-j2`, code generation runs on the main thread and can
  overflow its default 8 MiB stack on deeply nested functions; use a larger
  stack (`ulimit -s 65536`) or more jobs.

## [0.6.11] — Native `aarch64-sb0` Backend: Four Silent Wrong-Code Fixes

Bug-fix release for the native (non-LLVM) AArch64 backend that the
`aarch64-sb0` targets use. Found by running RamSQL's full PostgreSQL server
as an SB0X app on Galaxy; each produced wrong code without a diagnostic.
Code generation for every other target is unchanged.

### Fixed
- `&s.len` of a global slice read the slice's pointer instead of its length.
- Struct fields 16 MiB or more into a struct were addressed modulo 16 MiB.
- Arrays of optionals: `for (ports) |p| p orelse continue` saw only nulls.
- A value spilled to a stack slot more than 4 KiB below the frame could be
  overwritten by its own address register during the store.
- QEMU regression probes `test/sb0_global_field_ptr_probe.sig`,
  `test/sb0_optional_array_probe.sig` and `test/sb0_log_header_probe.sig`.

### CI
- Every workflow runs on the latest runner images (`macos-latest`,
  `windows-latest`, `ubuntu-latest`); Visual Studio is located with
  `vswhere`; apt installs retry up to five times.

## [0.6.10] — Full Programs on aarch64-sb0: Vectors, Wide Integers, Threads and TLS

Compiler and runtime release for the native (non-LLVM) AArch64 backend that
the `aarch64-sb0` target uses, and for the SB0 native linker. It closes the
gaps that stopped RamSQL's full server from building for SB0. Code generation
for every other target is unchanged. Existing `build.sig` files build as
before.

### Added
- **`@Vector` in the native AArch64 backend.** Vectors are passed to and
  returned from functions (8 and 16 byte vectors in SIMD registers, AAPCS64;
  others in general registers or by reference), loaded from and stored to
  arrays, and support every arithmetic, bitwise, shift and comparison
  operator, `@splat`, `@reduce`, `@select`, `@shuffle`, element reads and
  writes with run-time indices, and bit casts between bool vectors and integer
  masks (`@as(u16, @bitCast(chunk == @as(@Vector(16, u8), @splat(k))))`).
  Operations are lowered element by element; vectors of elements that are
  neither whole bytes nor 1, 2 or 4 bits (`@Vector(4, u12)`) are rejected with
  a diagnostic.
- **Integers wider than 1024 bits** (up to 4096) on aarch64-sb0. They live in
  memory and every operation calls new big-integer helpers in compiler_rt
  (`lib/compiler_rt/bigint.sig`). The helpers also give `*|` on `u128`,
  `@popCount` on `u128`, and `@clz`/`@ctz` above 128 bits.
- **Threads and thread-local storage on SB0.** `-fno-single-threaded` is
  accepted for aarch64-sb0 (single threaded stays the default). `threadlocal`
  variables use local-exec TLS through TPIDR_EL0; the SB0X header carries the
  TLS template and the linker defines `__sb0_tls_start`,
  `__sb0_tls_template_size` and `__sb0_tls_bss_size`.
- **An SB0 layer in `lib/sig/os.sig`**: stdout and stderr through the
  `debug_print` trap, the generic timer as the monotonic clock, native
  threads, a yielding mutex and condition variable, and process exit. File,
  directory and socket calls report `Unsupported`.
- **128-bit atomics** (`@atomicLoad`, `@atomicStore`, every `@atomicRmw`
  operation, `@cmpxchgStrong`/`@cmpxchgWeak` on `u128`/`i128`) call
  compiler_rt's `__atomic_*_16` functions, which compiler_rt now builds for
  SB0.
- `@floatFromInt` and `@intFromFloat` with integers wider than 128 bits, through
  compiler_rt's `__floateidf`/`__fixdfei` family.
- `@memset` with elements of any size; `@atomicRmw` with `.Nand`, `.Max` and
  `.Min`; `@call(.never_inline, ...)`; inline assembly with register-pinned
  outputs and inputs (`={x5}`, `{x8}`); the generic timer system registers.
- QEMU regression probes `test/sb0_vector_probe.sig`,
  `test/sb0_builtins_probe.sig` and `test/sb0_os_layer_probe.sig`, and wider
  `test/sb0_wide_int_probe.sig`. `ci/test-sb0-native-backend.sh` takes
  `SB0_PROBES="name ..."` to run a subset.

### Fixed
- **The SB0 linker accepted broken programs.** An unresolved external symbol
  is now an `undefined symbol` error, and an SB0X executable without `_start`
  (or `sb0_entry`) is refused. Zero-filled data is no longer written into the
  image: it only adds to the segment's memory size, so large static tables no
  longer inflate the file.
- **The address of an `extern` variable was read from the variable.** Code
  reaches an extern symbol through a GOT load, and SB0 images have no GOT: the
  load returned the 8 bytes stored at the symbol, so `&__bss_start` and every
  linker-defined symbol gave garbage. The linker now relaxes the load to an
  address computation.
- **Inline assembly could clobber a live value.** An output pinned to a
  register (`={x2}`) did not keep that register from values live across the
  asm, such as a pointer parameter arriving in x2.
- A failed SB0 link leaves an empty output file instead of the incremental
  node bytes.
- `*%` on 65 to 127 bit integers and `@ctz` on 65 to 128 bit integers
  returned wrong results.
- A compiler crash (infinite recursion, stack overflow) reloading 3, 5, 6 or 7
  byte values under register pressure, and a leaked scratch register for
  element sizes such as 28 bytes (`[2][7]u32` copies).
- ReleaseSafe builds of compiler_rt's `f128` casts (`int_cast_safe` above
  64 bits is expanded).
- `std.heap` uses 4 KiB pages on aarch64-sb0; libubsan is not built for SB0
  (`-ODebug` no longer needs it).
- **The SB0 native code-generation compiler named itself 0.6.3.**
  `ci/build-sb0-codegen.sh` wrote a fixed `sig_version` of
  `0.6.3-ramsql-native`. It now reads `sig_version_string` from `build.sig`
  and adds the short source revision:
  `sig 0.6.10-sb0-native.<rev> (zig 0.17.0)`.

### Known limits
- `-fllvm` is refused for `aarch64-sb0`: SB0 targets are built by the native
  backend only.
- Vectors whose elements are wider than 8 bits but not whole bytes
  (`@Vector(4, u12)`) are rejected with a diagnostic.
- Zero-filled data no longer takes file bytes but still counts toward an SB0X
  image's `image_size`, which the loader limits.

## [0.6.9] — Android Targets, Atomics on Pointer Types in the Native AArch64 Backend

Patch release. Two compiler fixes and Android build support; existing
`build.sig` files build as before.

### Fixed
- **Atomics on pointers, optional pointers, bools and enums in the native
  (non-LLVM) AArch64 backend**, which the `aarch64-sb0` targets use.
  `@atomicLoad`, `@atomicStore`, `@atomicRmw(.Xchg)` and `@cmpxchgStrong`/
  `@cmpxchgWeak` accepted only integer operands and failed with
  "unsupported atomic integer type" for `?*const fn (...)`, `?*T`, `*T` and
  `bool`. They now move through memory as the unsigned integer of their ABI
  size. A compare-exchange on a pointer returns its `?*T` result as one
  register, zero on success. The SB0 database codegen probe runs these on
  QEMU in ReleaseSafe and ReleaseSmall.
- **Linux `struct stat` per architecture** (#50). `lib/sig/os.sig` used the
  x86-64 layout on every target, which is wrong for 32-bit arm and x86
  (Android armeabi-v7a and x86) and for Darwin. It now has the asm-generic
  layout for aarch64, riscv64 and loongarch64, the 32-bit `stat64` layout read
  through `fstat64`, and a comptime check of the `st_size` offset and struct
  size against the C headers. Darwin and the BSDs go through `std.c.fstat`.

### Added
- **Android NDK libc files** (#50). A libc file for an Android target with an
  empty `gcc_dir` uses `crt_dir`, where the NDK keeps `crtbegin`/`crtend`
  objects. A missing `gcc_dir` on other targets now reports
  "libc installation is missing gcc_dir" instead of a missing crt directory.
- **`tools/build-android.sh` and `tools/build-android.ps1`** (#50) build an
  Android `.so` for arm64-v8a, x86_64, x86 and armeabi-v7a from Sig source,
  using the NDK only as a sysroot.
- `REPO_GUIDE.md` (#50), a walkthrough of the repository.

### Removed
- Build cache files committed by mistake under `.zig-cache/`; the directory is
  now ignored.

## [0.6.8] — Adaptive Build Scheduling

- Size the default worker pool to the logical CPUs available to the process
  and the number of selected steps. Explicit `-j` settings still control
  worker count.
- Start ready steps on longer dependency chains first in parallel builds.
  Continue to admit work within the build's memory budget.

## [0.6.7] — Build Runner: CPU Feature Levels in One Binary, a Memory Budget for Parallel Steps
Build-runner and runtime release, with one compiler fix in the native
(non-LLVM) AArch64 backend, which the `aarch64-sb0` targets use. For every
other target the compiler, code generation, linkers and output are unchanged
from 0.6.6: the only file changed under `src/`, `lib/std/` or `lib/compiler/`
is `src/codegen/aarch64/Select.sig`. Existing `build.sig` files build as
before.
### Added
- **One kernel compiled for several CPU feature levels, selected at startup**
  (#45). A portable x86-64 binary targets the baseline (SSE2), and `sig build`
  had no CPU option at all; a hand-vectorized top-K kernel measured 0.70 ms at
  the baseline, 0.50 ms at `x86_64_v3` and 0.067 ms at `x86_64_v4`.
  `ctx.addObjectStep` compiles a module to an object file for the build's
  target with its own `-mcpu`, imports and optimize mode, and
  `ctx.linkObject(step, object)` links it into a compile or test step. With a
  `level` the step gives the module an import `cpu_level` (`name`, `cpu`), so
  one source file compiled N times exports `<entry>_<level>` symbols and all
  of them link into one executable. Level objects are built without
  compiler-rt, the sanitizer runtime and libc, and the step fails if an object
  defines any global symbol that does not end in `_<level>` (ELF64, COFF and
  Mach-O symbol tables are read), so a helper compiled for a high level can
  never be linked into baseline code. See `doc/build-cpu-levels.md`.
- **`-Dcpu=<model>`** (#45) sets the CPU model of every compile, test and
  object step that has none. CPU values are checked against the target
  architecture with the compiler's own model and feature names before any
  step runs: an x86-64 level on an aarch64 build is reported as such.
- **`sig.cpu`** (#45, `lib/sig/cpu.sig`, no libc, no allocator).
  `sig.cpu.detect()` returns the x86-64 level this process may execute
  (`baseline`, `v2`, `v3`, `v4`): CPUID for the processor's features and
  XGETBV for the register state the operating system saves, so AVX and
  AVX-512 are reported only when their state is saved. Other architectures
  report their baseline.
- **A memory budget for the steps that run at once** (#46). `--maxrss` was
  accepted and ignored, and four database compiles of 2 to 8 GB each ran
  together and exhausted 16 GB machines. A ready step now starts only when a
  job slot is free and its peak-memory estimate fits the budget next to the
  running steps; a step always starts when nothing is running. The budget is
  `--maxrss <n>[K|M|G|T]`, else `SIG_BUILD_MAXRSS`, else 3/4 of the memory
  available when the build starts; `0` means no limit. A step's estimate is
  what `build.sig` declared (`ctx.setStepMaxRss`), else the peak measured the
  last time it ran plus 1/8, else the project default
  (`ctx.setDefaultStepMaxRss`), else 2 GiB for steps that run the compiler.
  See `doc/build-memory-budget.md`.
- **Measured step memory** (#46). Each child's peak resident memory is read
  when it exits and kept in `<cache>/step_rss.bin`, for failed steps too;
  running children are sampled four times a second, and a step seen above its
  estimate counts for what it uses. `--verbose` prints the budget, why a step
  waited (`memory` or `jobs`) and every measured peak; `--benchmark` adds a
  per-step table.
- Runtime additions these features use (`lib/sig`): `File.seekTo`,
  `Condition.timedWaitUncancelable`, `os.availableMemoryBytes`,
  `os.processResidentBytes`, and `process.runCommandObserved` with the
  child's peak memory.
- CI runs both features' fixtures and the build runner's unit tests on Linux,
  macOS and Windows; the CPU-level fixture also runs under emulated Core 2,
  Nehalem and Haswell processors.
### Changed
- The build scheduler starts a ready step as soon as a job slot is free,
  instead of waiting for every step of the current wave to finish. Step
  order, the step cache, failure handling and `--keep-going` are unchanged.
- `--verbose` `START` and `DONE` lines carry the step's estimate and measured
  peak.
### Fixed
- **Build requests and argument forwarding** (#49). A request may name all
  1,024 registered steps; repeated names run once. Every `-D` option and build
  flag reaches the host or produces a capacity error. The host executable path
  remains in caller-owned storage, and host diagnostics are inherited without
  a 4 KiB capture limit. `Command_Buffer` now uses one 128 KiB byte pool with
  16,384 argument slots; Windows command lines are checked against the real
  32,767 UTF-16-unit bound before spawning. Direct users of `.args` and the
  removed `MAX_ARG_LEN` constant must migrate to `getArg`/`getArgZ` and the
  append methods. Tests cover forwarding, refusal boundaries, Unicode and
  quoting on Linux, macOS and Windows.
- **Native AArch64 backend: error unions of optionals, and values passed by
  reference** (#48). A function returning `error{..}!?S` with an 8-byte `S`
  did not compile (`Value.FieldPartIterator.only`), which stopped RAMSQL's
  `aarch64-sb0` images from building. Two more faults produced wrong code
  without an error: an `error{..}!?u8` returned early came back as null, and
  a value behind a pointer (an optional over 8 bytes or a struct over 16,
  passed as an argument) was read through a freed scratch register with its
  offset dropped, so a database join skipped every stage and returned one
  empty row. In `src/codegen/aarch64/Select.sig` a source that is still whole
  is split the way its destination is, a part iterator that would step into
  padding reports it instead of asserting, `ret` gives each return register a
  matching part or the bytes of the value's memory image, a value held whole
  in one register is assembled from all of its parts, and a by-reference
  value's pointer gets a register of its own with the offset applied. The new
  probe `test/sb0_errunion_optional_probe.sig` runs 32 shapes for 23 payload
  types from 1 to 24 bytes and every outcome (payload, each error, null),
  with the other SB0 native probes in CI. The LLVM backends were not
  affected.
- **Step and module paths up to 4096 bytes in the build runner** (#44). A
  compile, test, C++ or install step kept its source path in a 256-byte
  description and a module in a 512-byte slot, so `sig build` failed with
  `build.sig build() failed: BufferTooSmall` when a project compiled a file
  from a fetched dependency under a long global cache path. Paths now live in
  fixed pools; the stack-resident `Build_Context` keeps its size.
- **The `aarch64-sb0` probes boot with the MMU on and report faults** (#43).
  With the MMU off every unaligned access faults on real hardware and under
  QEMU 10.2, and seven of the 17 probe runs printed nothing. The probes share
  one boot (`test/sb0_probe_boot.sig`) that builds an identity map, enables
  the MMU and installs vectors that print `SB0-PROBE-FAULT` with ESR, FAR and
  ELR. A new workflow runs the probes on every pull request and push to
  master.
### Known limits
- Test steps are compiled for the host, so a test step that links level
  objects links only when the build has no `-Dtarget` for another machine.
- An estimate cannot take back a start: steps admitted in the same instant on
  low estimates run together. Declare heavy steps, or keep `step_rss.bin`
  between CI runs.
- The measured figure is a per-process peak, not a sum over a process tree.
- The native AArch64 backend still cannot build the whole RAMSQL engine in
  ReleaseSafe or Debug: safety-checked casts (`int_cast_safe`) of enums and
  of integers over 64 bits are not implemented there.

## [0.6.6] — Native aarch64-sb0 Backend: Atomics, Stack Arguments, Wrong-Code Fixes
Bug-fix release for the native `aarch64-sb0` backend (SB0X and SB0K images).
A newer RAMSQL/ZPM build crashed the compiler; behind the crash were fifteen
codegen errors and three silent wrong-code bugs, all fixed here. Only the
self-hosted AArch64 backend changed (`src/codegen/aarch64/`): no LLVM, linker,
runtime, x86_64 or C-backend file changed, so LLVM-backed output is the same
as 0.6.5.
### Fixed
- **Compiler crash "vector alias used as general register"** (#41). Taking
  the pointer or length of a comptime string at run time (`@memcpy` from a
  string literal) made a part of a constant the copy's destination;
  `Value.defReg` then hit `unreachable`, which in the ReleaseFast compiler
  read the constant's index as a stack slot. Only instruction operands are
  aliased now, and `defReg` reports a constant or indirect root as a compile
  error instead of reaching undefined behaviour.
- **Silent wrong code: register parts left unwritten.** When a value was
  copied through memory (`copyIntoField`'s memcpy and store paths), a later
  use that took the destination's parts into registers read registers that
  were never written. `return scan() catch |err| ...` on a 64-byte
  `error{..}!T` returned garbage, and `writer.print("{s}", .{text})` passed
  a garbage tuple. The parts are now loaded from the copied bytes.
- **Silent wrong code: overlapping stack arguments** (AAPCS64 C.11/C.13). A
  16-byte argument that met one free register was split between `x7` and the
  stack, and the next stack argument overwrote its second half. It now goes
  on the stack whole.
- **Stack-passed arguments wider than a register** failed to split
  (`store of []const u8 cannot decompose its 16-byte register part at byte
  32`): the slot's displacement was used as a position inside the argument.
- **Large aggregates.** A struct literal with more than 16 fields over 256
  bytes, or an array of more than 16 one-byte elements, failed with
  `FieldPartIterator.only`; such fields are copied through memory.
- **9..16-byte ABI arguments and returns** split a field that crosses two
  general-register lanes, and a null optional initialises its whole inactive
  representation, so typed slice fills can use native zeroing.
- Narrow aggregate fields returned through caller storage keep their sign.
### Added
- **Integer atomics on baseline Armv8-A** for naturally aligned 8-, 16-, 32-
  and 64-bit integers: `@atomicLoad` and `@atomicStore` (acquire/release
  instructions where the ordering needs them), `@cmpxchgWeak` and
  `@cmpxchgStrong`, and `@atomicRmw` Add, Sub, Xchg, And, Or and Xor
  (load/store-exclusive loops).
- `@max` and `@min` of 65..128-bit integers.
- `test/sb0_database_codegen_probe.sig` covers every case above under QEMU
  (Cortex-A57) in ReleaseSafe and ReleaseSmall, and checks the emitted atomic
  instruction encodings.
### Known limits
- `@atomicRmw` Nand, Max and Min, vectors, and `@splat` to arrays and vectors
  are still unimplemented (diagnostic, not a crash).
- A safety-checked `@intCast` from 64 bits to `i128` fails with `too big
  int_cast_safe` in ReleaseSafe.
- `-femit-asm` crashes while disassembling a large SB0 image.
- The other limits listed under 0.6.4 still apply.

## [0.6.5] — No-libc Runtime I/O, Honest `-Dlink-libc=false` Cross Builds, Working `--self-test`
Runtime and build-runner release. The compiler, code generation, linkers and
every target's output are unchanged from 0.6.4.
### Added
- **No-libc Linux file I/O and clocks in the Sig runtime** (#36). `lib/sig/os.sig`
  opens, reads, writes and closes files, takes the monotonic clock (through the
  vDSO) and exits with raw Linux system calls when a program links no libc, so
  an allocator-free server using the native clone/TLS worker links without
  libc. Linux libc builds, Windows and macOS keep their current backend. A
  standalone contract (`test/standalone/sig_no_libc_io`) checks a 4,096-byte
  round trip, file size, EOF, a missing path, the monotonic clock and native
  exit, on x86_64 and AArch64 Linux in CI.
### Fixed
- **`-Dlink-libc=false` is honoured for cross targets** (#37). The build runner
  overrode an explicit no-libc choice whenever a cross target was set, so
  portable allocator-free Linux workers could not be built from another host.
  The option now holds in the executable and compilation-context paths;
  defaults are unchanged. The build contract cross-compiles a baseline target
  and asserts `builtin.link_libc == false` at run time.
- **`sig build <step> --self-test` works outside the Sig checkout** (#38). The
  rebuild named the runner's root as a path relative to the user's project and
  compared against the build host's image instead of the runner. Ported from
  `release/0.4.0-backfill` without its LLVM 23 hunks (master stays on the
  validated LLVM 22 toolchain).

## [0.6.4] — Native aarch64-sb0 Backend: Checked Arithmetic, `@tagName`, Wide Integers
Bug-fix release for the native `aarch64-sb0` backend (SB0X and SB0K images). A
large database engine (RAMSQL on ZPM) exposed missing lowerings, silent
wrong-code bugs and a compiler stack overflow. No change to any other target:
sample programs for aarch64-linux, aarch64-macos, x86_64-linux, x86_64-windows
and x86_64-macos are byte-identical to 0.6.3, and no x86_64, riscv64, LLVM,
linker or C-backend file changed.
### Fixed
- **Compiler stack overflow / hang / crash on `aarch64-sb0`.** A cycle in
  `FieldPartIterator.next` / `copyAdvanced` looped or recursed without bound
  when a request straddled a part (it also underflowed a `u64`). Requests and
  recursion are now bounded and register-class mix-ups panic with the function
  name. An `error{..}!f32` payload no longer reaches a vector instruction from a
  general-purpose register, and 9..16 byte error-union payloads in `x0`/`x1` are
  no longer miscompiled.
- **Silent wrong code.** Multi-limb add/sub with overflow locked the overflow
  register at the start of every 8-byte part and erased a live operand; a
  128-bit multiply gave both halves of a spilled result the same scratch
  register, so `u128` division was wrong for divisors above 64 bits.
- **Oversized by-value element loads** (`slice_elem_val`, `array_elem_val`,
  `ptr_elem_val`) now copy with `memcpy` like `.load` instead of failing with
  `load of aggregate too large for register decomposition`. A union wider than a
  register stored into a field is copied through memory.
### Added
- `@mulWithOverflow` and `@shlWithOverflow` (previously `unimplemented
  mul_with_overflow`), and checked multiplication (`mul_safe`), for integers up
  to 128 bits, via new `compiler_rt` helpers `__mulobi128` / `__umulobi128`.
- `@tagName` lowering (previously `unimplemented tag_name`), as a compare chain
  over the enum fields with the `[:0]const u8` names interned.
- Integers of 129..1024 bits: arithmetic, bitwise, shifts, comparison, casts,
  overflow, and 128-bit `rem`/`mod`/`div_floor`, lowered to new width-generic
  `compiler_rt` big-integer helpers.
- Saturating `+|`, `-|` below the register width, and `<<|`.
### Known limits
- Not implemented (diagnostic, not a crash): atomics, vectors, `@splat` to
  arrays and vectors, 128-bit saturating add/sub/mul, and some 128-bit builtins
  (`@min`/`@max`/`@popCount`/`@bitReverse`, `@memset([]u128)`).
- `@intCast` of integers above 64 bits is still `too big` in ReleaseSafe (the
  wide-integer probe runs in ReleaseSmall). `aarch64-windows` and
  `riscv64-linux` do not build with 0.6.3 or 0.6.4.
- A ReleaseSafe compiler panics in `link/Sb0.sig assembleGlobalAsm` for SB0
  images; the ReleaseFast compiler used by releases does not.
- Auto-layout bare `union { i64, [24]u8 }` built field-wise is miscompiled in
  ReleaseSmall, and an AIR block with two `br` of an aggregate containing a wide
  element returns a stack address. Both also reproduce with 0.6.3.
## [0.6.3] — `sig objdump -d` Disassembles Section-less sBPF Programs

Bug-fix release. `sig objdump -d` disassembled nothing on Solana sBPF shared
objects because they are emitted without a section table (`shnum=0`) by design
(SIMD-0189, loader reads via program headers), and the disassembler only located
code by walking executable sections. No user-facing behavior change outside
`objdump`; the sBPF emitter and loadable artifact are unchanged.

### Fixed
- **`sig objdump -d` now disassembles section-less ELF images.** The disassembler
  is section-aware-or-segment-fallback: when no `SHF_EXECINSTR` section exists it
  iterates program headers, selects `PT_LOAD` segments with the execute flag,
  materializes their bytes (wrap-safe EOF bounds check), and decodes with the
  decode base `pc` set to the segment's `vaddr`. The section path is unchanged
  when sections are present (`<no instructions>` only when nothing decodes).
- For sBPFv3 this surfaces the entrypoint note at `MM_PROGRAM_START`
  (`0x100000000`), the full instruction stream, and `call <imm>` static syscalls
  annotated with the resolved SIMD-0178 syscall name alongside the raw immediate
  (e.g. `call 0x207559bd <sol_log_>`).

### Unchanged (intentional)
- The sBPF ELF emitter still strips the section table (`e_shoff=e_shnum=0`) per
  SIMD-0189; the Solana loader ignores sections and the section-less image is
  validator-verified. `src/link/Elf2.sig` was not modified — tooling reaches code
  via the segment fallback instead.

## [0.6.2] — Typed ELF Model: Unified `Elf32`/`Elf64` Structs + Constants

Internal cleanup release with no user-facing behavior change. `lib/std/elf.sig`
is unified onto the typed `Elf32`/`Elf64` namespaces: every deprecated
declaration is removed and all of std plus every in-tree consumer is migrated to
the typed enums and packed structs. ELF output is byte-for-byte identical to
0.6.1.

### Added

- **`sig objdump` now inspects ELF, Mach-O, and Wasm files**, alongside the
  existing COFF/PE support. The format is auto-detected from the magic bytes;
  the COFF path is unchanged (byte-identical output). ELF inspection is built on
  the typed `std.elf` model: file headers (class/data/os-abi/type/machine with
  decoded `e_flags`, including the sBPF version for `EM.BPF`), section headers,
  symbol and dynamic-symbol tables, relocations and dynamic relocations with
  per-architecture symbolic type names (`R_BPF_*`/`R_X86_64_*`/`R_AARCH64_*`/
  `R_RISCV_*`), and the dynamic section. Mach-O covers 64-bit object/exec/dylib
  headers, `SEGMENT_64` sections, and the symbol table; fat/universal and 32-bit
  Mach-O report a clear "unsupported variant" error rather than a stub. Wasm
  verifies the magic/version and prints a core section inventory. All numeric
  fields honor the existing `--redact`/`-s` snapshot machinery.
- **New `sig objdump` flags:** `--program-headers`/`--segments`, `--dynamic`,
  `--dynamic-symbols`, `--dynamic-relocs`, and `--summary` (a one-line,
  machine-parseable file summary) for ELF; plus disassembly flags
  `-d`/`--disassemble`, `--disassemble-all`, and `--disassemble=<symbol>`.
  `--all-headers` now also composes the program headers and dynamic section.
- **From-scratch sBPF disassembler.** `-d` disassembles executable sections of a
  Solana sBPF (`EM.BPF`) ELF, decoding the ALU/ALU64, JMP/JMP32, and LD/LDX/ST/
  STX classes plus the 16-byte `lddw` immediate-load pair per the authoritative
  Solana sBPF bytecode table. `call` immediates are annotated with the matching
  SIMD-0178 static syscall name (resolved via an in-tree `murmur3_32` whose
  hashes match sig's own codegen) or a local symbol, and load/store/`lddw`
  addresses get sBPF memory-region notes. A short instruction tail is reported
  as `<truncated>` without any out-of-bounds read, and an unknown opcode renders
  inline so the walk continues. Disassembly is sBPF-only for 0.6.2; other
  machines print a clear "disassembly not implemented for &lt;machine&gt;"
  message rather than a stub.

### Fixed
- **`sig objdump -d` now disassembles section-less sBPF `.so` files.** Solana
  sBPF shared objects are emitted with no section-header table (`e_shoff =
  e_shnum = 0`, mandated by SIMD-0189), so the section-walking disassembler found
  nothing and printed only the banner. `-d` now falls back to disassembling the
  executable `PT_LOAD` program segments (sections when present, segments
  otherwise), anchoring the entrypoint note and `call` syscall annotations at the
  segment's `vaddr` (`MM_PROGRAM_START` = `0x100000000`). The emitted sBPF
  artifact is unchanged.

### Changed
- **Removed every `/// Deprecated` declaration from `lib/std/elf.sig`:** the flat
  `Elf32_*`/`Elf64_*` structs, the `switch(@sizeOf)` struct aliases, the scalar
  aliases (`Elf*_Addr/Off/Section/Xword/Sxword`), and the deprecated
  integer-constant aliases `SHT_*`, `SHF_*`, `STB_*`, `STT_*`, `STV_*`,
  `ELFCLASS*`, `ELFDATA*`, `EI_*`. Niche zero-consumer structs (`Elf*_Move`,
  `Elf32_gptab`, `Elf32_RegInfo`, `Elf_Options*`, `Elf*_Lib`, `Elf32_Conflict`,
  `Elf_MIPS_ABIFlags_v0`, and the top-level `Syminfo`/`Nhdr`/`Verneed`/`auxv_t`
  duplicates) were deleted outright.
- **Typed model is now authoritative:** section/symbol/program types are enums
  (`SHT`, `STB`, `STT`, `STV`, `PT`, `ET`, `EM`), section/segment flags are
  packed structs (`SHF`, `PF`), and relocation records use a packed `Rel.Info`
  (`type` in the low 32 bits, `sym` in the high 32 — bit-identical to the former
  `(sym << 32) | type`).
- **Migrated all consumers:** the self-hosted ELF linker (`src/link/Elf*`), the
  codegen relocation construction sites (aarch64/loongarch/x86_64/riscv64), the
  aro ELF backend, `std.debug.ElfFile`, `std.dynamic_library`, the PIE
  self-relocation path, `objcopy`, `gen_stubs`, and the Linux
  startup/`Auxv` reads in `start.sig` and `os/linux.sig`.

### Kept (not deprecated)
- `SHN_*`, `PF_X/W/R`, `DT_*`, `NT_*`, `VER_FLG_*`, `PN_XNUM`, and `Auxv`
  (now resolving to the `ElfN.Auxv` twin), plus the typed `R_*`/enum items.

### Verified
- 3-layer gate green (compiler graph type-check, `sig test lib/std/elf.sig`,
  `sig test lib/std/dynamic_library.sig`) and `compiler/test_all.sig` 224/224.
- The three highest-risk paths — foreign-endian byte-swap serialization, the
  Linux process-startup `Auxv` reads, and the reloc `Info` bit-packing — were
  reviewed and confirmed layout-identical.

## [0.6.1] — Native sBPF (Solana) Backend + Link/Deploy Path

Sig 0.6.1 adds a first-class Solana sBPF target so the compiler can build and
link a loadable on-chain program end-to-end with no external toolchain beyond
`sig`. A trivial Sig entrypoint deploys and executes on a current
`solana-test-validator`, and Solana syscalls resolve at runtime via the
SIMD-0178 static-syscall encoding. Scope is compiler/toolchain only; the
on-chain library (entrypoint deserializer, `AccountInfo`, PDA, syscall wrappers)
lives in `SB0LTD/zpm`. See `compiler/SBPF_SOLANA_TARGET.md` for the full
contract and build/deploy recipe.

### Added

- **First-class `sbf-solana-solana` target.** Reachable as
  `-target sbf-solana-solana -mcpu sbpfv3`, distinct from generic `bpfel`. The
  Solana-ness is an OS+ABI+CPU property (`{ .bpfel, .solana, .solana }`), not a
  new arch, so the verified LLVM BPF codegen path is reused unchanged. Adds
  `Os.Tag.solana`, `Abi.solana`, `isSolana`, the `sbf` arch alias, a default
  `-mcpu sbpfv3`, and the `sbpfv1`/`sbpfv2`/`sbpfv3` CPU models. They appear in
  `sig targets`.
- **sBPF linking in the self-hosted ELF linker (`src/link/Elf2.sig`).** The
  linker now accepts `EM_BPF` (247) — the vendored LLD, which rejects it, is
  bypassed for `os == .solana` — adds the `R_SBF_*` relocation family
  (`R_BPF_64_64`/`64_ABS64`/`64_32`, PC2-measured values) with the two-slot
  `lddw` immediate split, and emits a relocation-free `ET_DYN` shaped to the
  SIMD-0189 stricter-ELF-header contract: `e_phoff = 64`, two ordered `PT_LOAD`
  segments (ro-data `PF_R` @ vaddr 0, bytecode `PF_X` @ vaddr `0x100000000`),
  `e_entry` at the `entrypoint` symbol, and no `.dynamic`/`.dynsym`/`.got`/
  `.plt`/section-header table. A BPF-only finalization pass
  (`finalizeBpfSolanaObject`) performs this rewrite keyed strictly on
  `machine == .BPF`, so non-BPF targets are byte-identical to the stage0
  compiler. The pass rebases absolute `.rodata` pointers to the loader's VA-0
  rodata base by walking the recorded `R_SBF_64_64` (`.sbf_lddw`) relocation
  sites — the exact `lddw` slots the linker resolved against `.rodata` —
  rather than scanning `.text` for `0x18` opcode bytes, so a non-`lddw` qword
  or an in-range numeric constant can never be mis-rewritten; each site is
  structurally asserted to be a real `lddw` pair (first-slot `0x18`,
  second-slot `0x00` pseudo) and the trailing-zero `.text` trim asserts the
  final slot is a recognized terminator (`exit`/`ja`).
- **SIMD-0178 static-syscall lowering (`src/codegen/llvm.sig`).** Under
  `os == .solana`, a no-library `extern fn … callconv(.c)` is lowered to a BPF
  `call imm` whose 32-bit immediate is `murmur3_32(name)`, with no relocation —
  so syscalls resolve at runtime without a syscall relocation table.
- **No-`compiler_rt`, float-free on-chain profile.** `want_compiler_rt` defaults
  to `false` for `os == .solana`, keeping the soft-float helpers that cannot
  lower for BPF (`__negxf2` et al.) out of on-chain builds.
- **Dynamic linking for the Solana target.** `canDynamicLink` is true for BPF
  iff `os == .solana`, so `sig build-lib -dynamic -target sbf-solana-solana`
  produces a `.so` (generic `bpfel-freestanding` stays non-dynamic).
- **Build/deploy driver and docs.** `tools/build-sbpf.ps1` (a pure `sig`
  invocation, works on Windows and all Sig hosts) and
  `compiler/SBPF_SOLANA_TARGET.md` (target triple, sBPFv3 decision, flags,
  float-free profile, syscall contract, measured ELF/relocation layout, and the
  WSL deploy/invoke recipe).

### Fixed

- **Clearer install-dir discovery failure (`lib/std/sig.sig`).** When
  `sig build`/`sig env` (and other install-dir-dependent subcommands) cannot
  locate the standard library, the error now names the concrete marker it
  probed (`lib/std/std.sig`), states that it searched the executable's
  directory and each parent above it, and hints that the install may be
  incomplete (missing `lib/std`) or the executable was moved out of its install
  tree — instead of a bare `FileNotFound`. Discovery behavior and the happy
  path are unchanged; only the failure message is more legible.
- **Windows `-Denable-llvm` build-system fixes (`tools/sig_build`), separable
  from the sBPF feature.** `Step_Registry.addDep` is now idempotent (a duplicate
  `sig → config` edge under `-Denable-llvm` was misreported as a dependency
  cycle); the subprocess compile step wires the ZigLLVM C++ wrapper sources and
  the LLVM/Clang/LLD/system libraries so a `-Denable-llvm` build links a working
  `sig.exe`; and the Windows system libraries LLVM Support needs (`ole32`,
  `uuid`, `advapi32`, `shell32`, `oleaut32`, `psapi`) are added to the LLVM
  linker args.
- **sBPF release gate now byte-verifies the SIMD-0189 program-header layout.**
  `ci/test-sbpf-solana-target.sh` asserted only the ELF header magic/class/
  data/type/machine and the static-syscall immediate; it now also checks the
  final `finalizeBpfSolanaObject` shape (`e_phoff = 64`, `e_phnum = 2`,
  `e_phentsize = 56`, `e_shoff = e_shnum = 0`, and both `PT_LOAD` headers'
  type/flags/vaddr), so a regression that bypasses the finalizer and reverts to
  the pre-SIMD-0189 multi-segment layout fails the release build. This gate
  (wired into `release.yaml`) is the authoritative reproduction of the
  LLVM-backed `.so` byte-verification; it runs under Linux CI where the LLVM 22
  toolchain is available (a `-Denable-llvm` build is not reproducible on a
  Windows dev host that lacks LLVM, though plain `sig build`/`sig build test`
  pass there).

## [0.6.0] — 2026-09-15 — Windows Resources: Working `.rc` Compilation + Native `build.sig` Icons

Sig 0.6.0 repairs Windows resource-script (`.rc`) compilation, which was
completely broken, and adds first-class native resource embedding to the
`sig_build` API so a project can link an application icon, version info, or
manifest into its executable with `sig build` alone — no external resource
compiler and no post-build tooling.

### Fixed

- The bundled resource compiler (`lib/compiler/resinator`) failed to compile
  due to an internal field-name mismatch: `LazyIncludePaths` declared the field
  one way but its initializer and reader referenced another, so any
  `sig build-exe main.sig resource.rc` errored (`no field named ...`) before
  doing any work. The field name is now consistent, so `.rc` compilation and
  linking work again. The affected identifiers were also renamed to Sig-branded
  names (`sig_lib_dir` / `SIG_LIB_DIR` / `sig_integration`); the CLI flags
  (`--Sig-lib=`, `--Sig-integration`) are unchanged.

### Added

- `sig_build` `Compile_Options.win32_resource`: an optional path to a `.rc`
  file. When set, the build step compiles and links the resource into the
  executable (the file is emitted as a positional attached to the root module,
  so its `.res` links in). This makes `sig build` embed an app icon/manifest
  natively — a project just sets `.win32_resource = "src/app.rc"` on its
  `addCompileStep`.

## [0.5.9] — 2026-09-13 — Native SB0X Userspace: Correct Absolute Data Pointers
Sig 0.5.9 fixes absolute (`abs64`) relocations in SB0X userspace images so a
pointer embedded in initialized data resolves to the correct run-time address.
This is what a real userspace program (e.g. an LSP server holding a `[]const u8`
whose `.ptr` references a string literal, or any global slice/pointer field)
needs to run without faulting.
### Fixed
- SB0X userspace images are now anchored at the fixed virtual load base
  (`SB0X_IMAGE_BASE` = `0x0040_0000`, matching the SB0/Nexus loader), rather
  than being linked base-relative to 0. Previously an `abs64` relocation — a
  64-bit pointer stored *in* initialized data that points at another symbol
  (a code/rodata/data address) — was written as a base-0 offset, and since the
  loader maps the image at a fixed base and applies no load-time relocations,
  the pointer dereferenced a bogus low address at run time (e.g. a native LSP
  server faulted reading its own server-name string). PC-relative code
  relocations (`adrp`/`add`/`branch`) are unaffected — they cancel the base —
  so this only changes absolute in-data pointers. Segment `vaddr_offset`s and
  the entry offset stay image-relative (computed as `value - base_vaddr`), so
  the container layout is unchanged. Kernel (SB0K) images are unaffected (they
  were already anchored at their physical base).

## [0.5.8] — 2026-09-13 — Native SB0X Userspace: Full Inline-Assembler Coverage
Sig 0.5.8 rounds out the `aarch64-sb0` inline assembler so a complete
hand-written SB0 userspace program — one that touches SIMD state, thread-ID and
floating-point system registers, halfword/register-offset memory, logical
immediates, and its own named labels and inline string data — assembles
natively with no external assembler. This is what a full SB0 ABI conformance
process (and real userspace apps) require end to end.
### Added
- **Load/store coverage.** `LDRH`/`STRH` (immediate: base, unsigned-offset,
  pre/post-index) and register-offset addressing `[Xn, Xm, LSL #s]` for
  `LDR`/`STR` now assemble. The store-side encoders (`str`/`strh`/`strb`) gained
  the register-offset form so `str w9, [x28, x9, lsl #2]` and
  `str xzr, [x28, x9, lsl #3]` encode directly; the load side already supported
  it and is now exposed via patterns.
- **SIMD `MOVI` (vector immediate).** `movi Vd.<T>, #imm8` (e.g.
  `movi v7.16b, #0x5a`) assembles across the byte/halfword/word arrangements.
- **128-bit SIMD register pairs.** `STP`/`LDP` of quad registers
  (`stp q7, q31, [sp, #160]`) assemble in the base, signed-offset, and
  pre/post-index forms.
- **Floating-point and thread-ID system registers.** `msr`/`mrs` now address
  `fpcr`, `fpsr`, and `tpidrro_el0` as system registers. (`tpidrro_el0` was
  previously mis-declared as `tpidrro_el3`; `fpcr`/`fpsr` were only register
  aliases, not addressable via `msr`/`mrs`.)
- **Logical (bitmask) immediates.** `AND <Wd|WSP>, <Wn>, #imm` (and the X form)
  assemble for any legal bitmask immediate (e.g. `and w9, w9, #0xffff`), and
  `LSR <Wd>, <Wn>, #shift` (the `UBFM` alias) now has an immediate form.
- **Named local labels and inline data in function-level asm.** A function-body
  `asm volatile` block may now define and reference its own named local labels
  (`.Lfill_surface:`, `.Lthread_child:`, …) from any branch — including
  `b.<cond>`/`cbz`/`cbnz`/`tbz`/`tbnz` and `adr` — and may embed data via
  `.ascii`/`.asciz`/`.string` and align with `.balign`/`.p2align`/`.align`.
  Named-label targets that are not block-local still relocate as external
  symbols. Previously only numeric local labels (`1f`/`2b`) and straight-line
  instructions were allowed inside a function-level block.

## [0.5.7] — 2026-09-13 — Native SB0X Userspace: Two-Segment Images and `cmp`/`cmn`
Sig 0.5.7 makes `sig build-exe -target aarch64-sb0` (no linker script) emit a
proper multi-segment SB0X userspace image directly, so native SB0 applications
that hold writable state — and large zero-initialized buffers — run correctly
and stay small. It also fills two inline-assembler gaps that real hand-written
SB0 startup/ABI code hits.
### Added
- The SB0 flat-image linker now emits a **two-segment** SB0X userspace image: a
  read-execute segment (code + read-only data) and a separate read-write
  segment (mutable data + BSS). Previously everything was pooled into a single
  read-execute segment, so a userspace process could not write its own globals
  (the pages were read-only) and a large zero-initialized buffer was
  materialized as literal zero bytes in the file. Symbols are classified by kind
  (code / rodata / data / bss); the read-write segment's BSS tail is
  `mem_size`-only (`file_size < mem_size`), so, e.g., an 8 MiB capture buffer or
  document store costs no image bytes. Kernel (SB0K) images are unchanged.
### Fixed
- The AArch64 inline assembler now assembles `cmp`/`cmn` — the flag-setting
  aliases of `subs`/`adds` with the zero register as destination — in the
  register, 12-bit immediate, and `LSL #12` immediate forms (e.g. `cmp w9, w10`,
  `cmp x0, #0x2a`, `cmp w9, #4096`). Hand-written SB0 asm such as the ABI
  conformance probe previously failed with "unable to assemble: 'cmp w9, w10'".

## [0.5.6] — 2026-09-10 — Freestanding AArch64: Constant-Expression Immediates and Global Assembly
Sig 0.5.6 completes the freestanding `aarch64-sb0` toolchain: the inline
assembler evaluates constant expressions in `mov` immediates, and the SB0
flat-image linker now emits and resolves symbols defined in module-level global
assembly — the two remaining pieces a real bare-metal image needs to assemble
its startup sequence and link its syscall trap stubs.
### Fixed
- The AArch64 inline assembler now evaluates constant-expression immediates in
  `mov <reg>, #<expr>` — parentheses, shifts (`<<` `>>`), bitwise `| ^ &`,
  arithmetic (`+ - *`), and unary `- ~` over 64-bit wrapping math — matching GNU
  as. For example `mov x1, #(3 << 20)` (setting `cpacr_el1` in a bare-metal
  `_start`) now assembles instead of failing with "unable to assemble:
  '(3 << 20)'". Literal leaves still accept hex/binary/octal/decimal and
  character literals.
- The SB0 flat-image linker now assembles module-level (file-scope) global
  assembly blocks and registers the symbols they define. A `.global`-exported
  function defined in a top-level `asm(...)` (e.g. a `svc #0` syscall trap stub)
  is assembled into the image, given a real address, and bound by name, so a
  `bl`/`adrp` to it resolves. Previously such a symbol was never emitted, so a
  reference to it relocated against address 0 and the linker failed with "SB0
  relocation overflow". The in-tree AArch64 assembler gained support for the
  `.global`/`.globl`, `.p2align`/`.align`/`.balign`, and `.type` directives and
  named (non-local) label definitions this requires.

## [0.5.5] — 2026-09-10 — AArch64 Runtime-Indexed Element Address Fix
Sig 0.5.5 fixes a self-hosted AArch64 back-end miscompile that corrupted the
address of a runtime-indexed array element whose element type is large and not a
power of two in size. Const-indexed accesses were unaffected, so the defect only
surfaced with a runtime index into an array of big records — for example a
fixed-slot document store (`[N]Document`, each slot ~128 KiB) in a language
server: `store.open` appeared to succeed yet the document was written to the
wrong address, so later lookups found nothing. Reproduced end to end as an
`aarch64-sb0` LSP server returning an empty `documentSymbol` result under QEMU;
after the fix the same image returns the expected symbols.
### Fixed
- The AArch64 element-pointer lowering (`elemPtr`) now materializes the element
  size into its own register for the general (non-power-of-two) multiply. The
  result register could alias the index register, and because instructions are
  emitted in reverse the size was written into that shared register before the
  multiply consumed the index, computing `index * index + base` instead of
  `index * elem_size + base`. Using a dedicated size register keeps the `madd`/
  `msub` operands independent of the destination, so runtime-indexed element
  addresses for large, non-power-of-two element types are correct.

## [0.5.4] — 2026-09-10 — Freestanding AArch64 Emits and Links a Complete SB0 Image
Sig 0.5.4 completes freestanding `aarch64-sb0` linking: a real bare-metal image
that pulls in soft-float compiler_rt (`f80`/`f128`) and the compiler-synthesized
memory intrinsics now links end to end, boots under QEMU, and runs. 0.5.3 could
compile these routines but the self-hosted SB0 flat-image linker failed to
resolve them, producing `undefined SB0 symbol` and cascading relocation
overflows.
### Fixed
- The self-hosted AArch64 back end now legalizes sub-range vector-part copies
  (a vector value assembled from narrower parts, e.g. two 8-byte `D` halves of a
  16-byte `f128` in a `Q` register) via lane `INS`, instead of asserting that a
  vector part fully covers its value.
- Wide (>64-bit) integer constants materialized into a vector register (reached
  by `f80`/`f128` compiler_rt) are now emitted as 64-bit halves through a temp
  GPR, mirroring the existing `f128` float-constant path, rather than hitting an
  `unreachable` in the immediate-materialization switch.
- The SB0 linker now resolves references to an exported definition even when the
  definition is exported under several names (compiler_rt's comparison routines
  export one body as `__cmptf2`/`__eqtf2`/`__lttf2`/… ); previously only the last
  alias survived on a symbol's single `extern_name`, leaving the rest undefined.
- The SB0 linker now binds compiler-synthesized runtime libcalls — `memcpy`,
  `memset`, `memmove` emitted for aggregate copies/zeroing — to their exported
  compiler_rt bodies (`memcpySmall`/`memsetSmall`/`memmoveSmall`), resolving the
  distinct reference `Nav` to the defining `Nav` by name. Previously these were
  `undefined SB0 symbol`s whose zero addresses overflowed the `bl` range.
- The SB0 linker evaluates the linker script's location counter to define its
  boundary symbols (`__sb0_image_start`, `__bss_start`, `__bss_end`,
  `__stack_top`, `__sb0_file_end`), so a freestanding entry may reference them
  from inline asm (`adrp x0, __stack_top`) and BSS-zeroing loops.
- The AArch64 inline assembler now skips GNU/LLVM-style `//` line comments inside
  an `asm` block, and encodes `b .` / `bl .` (branch to the current location) as
  a self-relative branch rather than a reference to a symbol literally named `.`.
- Fixed memory leaks in the AArch64 code path: inline-asm symbol-reloc names
  (owned by the `Mir` and now freed in `Mir.deinit`) and the `"S"` operand's
  duplicated symbol name (now freed with the assembler's operand map).

## [0.5.3] — 2026-09-05 — Freestanding AArch64 Links Soft-Float and Symbol-Address Inline Asm
Sig 0.5.3 lands the last pieces a real bare-metal `aarch64-sb0` program needs to
link: PC-relative symbol-address inline assembly, the self-contained compiler_rt
for the SB0 flat-image target, and the `"S"` inline-asm constraint as a true
symbolic operand.
### Fixed
- The AArch64 inline assembler now accepts PC-relative symbol addressing:
  `adrp <reg>, <symbol>`, `adr <reg>, <symbol>`, and `add <reg>, <reg>, :lo12:<symbol>`,
  emitting the correct in-image relocations (page-hi21 / abs-lo12). Symbol
  operands may be written literally or as an `"S"`-constrained `%[name]`
  reference (e.g. `adrp x0, %[sym]`).
- The `"S"` inline-asm constraint is now a symbolic-address operand: `%[name]`
  substitutes the referenced symbol's name into the instruction text, so
  `bl %[main]` lowers to a relocated branch and `adrp x0, %[main]` to a page
  relocation, matching the GCC/Clang `"S"` semantics. Previously `"S"` was
  rejected, then (0.5.2) mis-handled as a register.
- compiler_rt is now injected directly into the compilation for the SB0
  flat-image target for every output mode (not just objects). The SB0 linker
  produces a single self-contained image and never merges a separate
  compiler_rt object, so soft-float routines such as `__cmptf2`/`__cmpxf2`
  (f80/f128 comparisons) are now present in the image instead of being reported
  as undefined symbols.

## [0.5.2] — 2026-09-05 — Freestanding AArch64 Builds Bare-Metal Projects End To End
Sig 0.5.2 lands the remaining self-hosted AArch64 back-end pieces a freestanding
`aarch64-sb0` program actually needs: wide byte swaps, the `S` inline-assembly
constraint, and the `DMB` barrier. 0.5.1 fixed the compiler_rt trigger but the
back end still rejected these when building a real bare-metal image.
### Fixed
- Scalar integer `@byteSwap` wider than 64 bits (e.g. `u72`, `u120`, reached via
  `std.mem.readPackedIntBig`/`writePackedIntBig` for the `f80`/`f128` soft-float
  routines) is now legalized into a byte-wise reconstruction
  (`shr`/`trunc`/`int_cast`/`shl_exact`/`bit_or`) through a new `expand_byte_swap`
  legalize feature, instead of failing instruction selection with
  "too big byte_swap". Enabled for the AArch64 back end.
- The AArch64 back end now accepts the `"S"` inline-assembly input constraint (an
  absolute symbolic-address operand such as `&func`), materializing the symbol
  address into a general register like `"r"`.
- The AArch64 assembler can now encode `DMB <option>` / `DMB #imm` (e.g.
  `dmb ish`); previously only `DSB` and `ISB` had assembler patterns even though
  the `DMB` encoding already existed.

## [0.5.1] — 2026-09-05 — Freestanding AArch64 Builds Projects Using f80/f128 compiler_rt
Sig 0.5.1 fixes the self-hosted AArch64 back end so freestanding `aarch64-sb0`
projects that pull in the soft-float `f80`/`f128` compiler_rt routines build
end to end. 0.5.0 aborted compiler_rt sub-compilation on these targets.
### Fixed
- compiler_rt soft-float `f80`/`f128` ABI conversion no longer round-trips
  through a packed struct, which forced a `>64`-bit packed memory load the
  self-hosted AArch64 back end cannot lower. It now uses a scalar `u80`/`u128`
  integer bitcast plus shifts (bit-identical, ordinary integer ops).
- The self-hosted AArch64 back end now legalizes `div_ceil` (expanded to
  truncating division plus a remainder adjustment) and packed loads/stores
  (expanded to plain load/shift/truncate), so integer `div_ceil` and packed
  integer access — reached via `std` `readPackedInt` for `f80`/`f128` — compile
  instead of failing isel with "unimplemented div_ceil" / non-power-of-two
  `byte_swap`.

## [0.5.0] — 2026-08-29 — Self-Hosted AArch64 Compiles the Whole Compiler for SB0; SB0K Kernel Images

Sig 0.5.0 completes the self-hosted AArch64 back end far enough to compile the
entire compiler for the native `aarch64-sb0` target with no LLVM, no LLD, and no
foreign object container, and teaches the self-hosted SB0 linker to emit a
bootable `SB0K` kernel image in addition to the `SB0X` userspace image. All
release artifacts remain produced by Sig itself.

### Added
- Complete code generation for non-payload optionals (e.g. `?Token`, a 12-byte
  struct payload plus a one-byte has-value flag) in the self-hosted AArch64
  back end (`src/codegen/aarch64/Select.sig`). Optionals whose payload fits one
  general register keep a clean `[payload][flag]` register decomposition
  matching the ABI; larger ones are treated as memory-resident and copied via
  `memcpy`, so `optional_payload`, `wrap_optional`, `is_null`, the error-union
  unwraps, `store`/`load`/`ret`, and equality comparison all handle aggregate
  optional payloads. New `copyFromField`/`copyIntoField` helpers centralize the
  register-vs-`memcpy` field-copy decision. With these in place the whole
  compiler (`compiler/sb0_native_runner.sig`, which imports all of `main.sig`)
  compiles cleanly for `aarch64-sb0`.
- `SB0K` bootable kernel-image emission in the self-hosted SB0 linker
  (`src/link/Sb0.sig`). The SB0 artifact kind is selected by the presence of a
  linker script: an `aarch64-sb0` link with a linker script (e.g.
  `test/sb0_runner.ld`) emits a fixed-layout `SB0K` image — a 64-byte kernel
  header immediately followed by the reset/entry code at offset 64, with
  `entry_offset`/`total_image_bytes` recorded and no segment table — while a
  link without one emits an `SB0X` userspace image as before. For a fixed-layout
  `SB0K` image the linker anchors the relocation base at
  `preferred_physical_base + header size` so absolute relocations resolve to
  correct load-time addresses.
- Inline-assembly support for `b`/`bl <symbol>` branches to named symbols
  (assembled as relocated branches), and the `CurrentEL` AArch64 system register
  for `mrs`.
- Freestanding `memcpy`/`memset` in the SB0 native runner so a self-contained
  SB0 image links with no external runtime.

### Changed
- The self-hosted SB0 `CallAbiIterator` passes non-payload optionals whose
  payload does not fit a single general register indirectly (by reference),
  keeping only single-register optionals in registers.
- `ci/test-sb0-runner.sh` bounds the native SB0K runner at 64 MiB instead of
  64 KiB: the runner embeds the whole self-hosted compiler and is a
  multi-megabyte kernel image, not a tiny shell. All `SB0K` header-field
  assertions are retained.

### Breaking
- The standard-library compiler-frontend namespace has been renamed from
  `std.zig` to `std.sig`, completing the sovereign rename in the public API.
  There is **no `std.zig` compatibility alias** — `std.zig` is removed. Code
  that used the tokenizer/parser/AST/ZIR surface must migrate:

  | 0.4.x and earlier | 0.5.0+ |
  | --- | --- |
  | `std.zig.Tokenizer` | `std.sig.Tokenizer` |
  | `std.zig.Token` | `std.sig.Token` |
  | `std.zig.Ast` | `std.sig.Ast` |
  | `std.zig.Zir` | `std.sig.Zir` |
  | `std.zig.parse` / `std.zig.render` / `std.zig.fmt` | `std.sig.parse` / `std.sig.render` / `std.sig.fmt` |
  | `std.zig.*` (any member) | `std.sig.*` |

  Migration is a mechanical rename of `std.zig` to `std.sig` in your source.
  Any project or tool that manipulates Sig source (formatters, linters, AST
  tooling) built against 0.4.x will fail to compile on 0.5.0 with
  `error: root source file struct 'std' has no member named 'zig'` until
  updated. This is intentional: Sig's standard library is sovereign, and the
  frontend namespace matches the language name.

## [0.4.2] — 2026-08-29 — spork8 Co-existence & Full Array Multiplication

Sig 0.4.2 reconciles the upstream `spork8` raw-backend feature with the native
SB0 backend so both live in the same tree (the consolidated "Option 3"), and
restores full `**` array-multiplication support that had been missing from the
self-hosted `Sema`. All release artifacts remain produced by Sig itself; no
upstream Zig is used in the release pipeline.

### Added
- Full `a ** b` array/tuple multiplication in the self-hosted `Sema`
  (`src/Sema.sig`): the `array_mul` ZIR instruction is now analyzed end to end.
  The comptime path folds to a constant (with a single-element splat fast path
  and sentinel preservation), the tuple path repeats fields, and the runtime
  path emits either a pointer-address-space allocation with element stores or a
  flat aggregate-init. Previously the ZIR `array_mul` tag had no `Sema` handler,
  so any use of `**` failed to compile.
- `std.Target.isSb0()` predicate: true for the consolidated native SB0 identity
  (`aarch64` + `sb0` OS + `sb0` ABI). Used by the SB0 target-contract tests and
  the codegen probe.

### Changed
- Dual raw-backend co-existence (Option 3): the linker's `fromObjectFormat` maps
  the `raw` object format to the native SB0 backend when `os.tag == .sb0` and to
  the upstream `spork8` backend otherwise, so both raw backends ship together
  without one clobbering the other. `.sb0` is re-established as a first-class
  linker tag/type and `dev` feature (`sb0_linker`).
- The SB0 ABI is now the default ABI for a bare `aarch64-sb0` triple
  (`Target.Abi.default`), so `-target aarch64-sb0` resolves to the full SB0
  contract without an explicit `-sb0` ABI suffix. An explicit ABI
  (e.g. `aarch64-sb0-none`) still overrides the default.
- SB0 targets now force-reserve `x18` during target resolution
  (`std.sig.system.resolveTargetQuery`). The reservation is part of the SB0 ABI
  contract and is mandatory even if the caller attempts to subtract the backend
  feature.

### Fixed
- Sovereign-tree reconciliation after the upstream `spork8` merge, which had
  reintroduced `std.zig` references and dropped `.sig`-mode handling: restored
  `.Sig` (vs `.zig`) mode dispatch in `Sema.doImport` and re-sovereignized the
  affected `Target`/`system` paths.

## [0.4.1] — 2026-08-29 — Self-Hosted SB0 Linking

Sig gains a pure-Sig, self-hosted linker for the native SB0 target. Compiling
`aarch64-sb0` code with `-ofmt=raw -fno-llvm` no longer routes through LLD or
panics with "TODO implement raw object format"; the self-hosted backend emits a
complete SB0X image directly.

### Added
- `src/link/Sb0.sig`: a self-hosted SB0 native linker backend built on the
  incremental `MappedFile` node substrate. It collects AArch64 machine code from
  the self-hosted code generator, resolves relocations in place
  (`branch26`, `adrp`, `add_abs_lo12`, `ldst_abs_lo12`, `abs64`) via the shared
  `link/aarch64.sig` relocation writers, and emits a flat SB0X userspace image
  (64-byte header + one RX segment descriptor + payload).
- External, global, and lazy symbol resolution in the SB0 linker: named runtime
  references (`memset`, `memcpy`, `memmove`, compiler-rt helpers, panic handlers)
  are collected during code generation and bound to in-image definitions at
  flush; genuinely undefined symbols are reported rather than silently dropped.
  This lets ordinary Sig programs — slices, loops, `for`, optionals, error
  unions, bounds checks — compile end to end through the self-hosted path with no
  LLVM.
- A canonical SB0X/SB0K image-format encoder published as the pure, dependency
  free `zpm` module `platform/sb0x` (single source of truth), mirrored
  bootstrap-safely in the compiler as `src/link/Sb0Format.sig` and cross-checked
  by byte-pinned tests so the two cannot drift.
- Cross-OS executable emitters in the zero-alloc compiler's linker for the
  shipped target matrix: AArch64 ELF and PE/COFF alongside the existing x86_64
  paths, and a real (previously header-only) Mach-O executable emitter for
  x86_64 and aarch64.
- GNU-style local labels and label-relative branches in the self-hosted AArch64
  inline assembler (`src/codegen/aarch64/Assemble.sig`, `Select.sig`). Numeric
  label definitions (`1:`) and references (`1b` backward, `1f` forward) are now
  understood, and the full family of immediate branches resolves against them:
  `b`, `bl`, `b.<cond>`, `cbz`, `cbnz`, `tbz`, `tbnz`. Displacements are computed
  in forward program order and back-patched after the block is assembled, so
  self-referential loops such as `1: wfe; b 1b` assemble to the exact expected
  encoding under `-fno-llvm`. Previously such asm errored with
  "unable to assemble: '1:'".
- `callconv(.naked)` support in the self-hosted AArch64 code generator
  (`src/codegen/aarch64.sig`). Naked functions now emit only their body with no
  compiler-managed frame — no register saves, no stack allocation, and no
  epilogue/`ret`. Previously every function, naked or not, received a standard
  `stp x29, x30, [sp, #-16]!; mov x29, sp` prologue, which buried a naked entry
  point's instructions and broke bare-metal SB0 reset/entry code.
- Wide-immediate `mov <reg>, #<imm>` in the self-hosted AArch64 inline assembler:
  any immediate expressible as a single `movz`/`movn` (a 16-bit part shifted by
  0/16/32/48) now assembles, e.g. `mov x9, #0x09000000` → `movz x9, #0x900,
  lsl #16`. Character-literal immediates (`#'S'`, `#'\n'`) are accepted too.
  Previously `mov` only encoded a bare 16-bit value.
- `STRB`/`LDRB` (store/load byte) immediate-addressing patterns in the
  self-hosted AArch64 assembler (`instructions.zon`): base, unsigned-offset, and
  (for STRB) pre/post-indexed forms, needed by bare-metal MMIO code such as the
  SB0 runner probe's PL011 UART writes.

### Changed
- `Config.resolve` routes every SB0 target to the self-hosted backend
  exclusively (SB0X is the native container, not an LLVM/LLD object format);
  `-fllvm` on an SB0 target now errors instead of silently selecting LLVM.

### AArch64 self-hosted code generation
The AArch64 instruction selector gained the lowerings that were blocking
ordinary programs. Verified through a category test corpus that compiles each
form for `aarch64-sb0` with `-fno-llvm`:
- Signed saturating `add_sat`/`sub_sat` (32/64-bit).
- Packed-struct field extraction, both the in-register case and loads from
  memory, via `ubfm`/`sbfm` bitfield extract over the host container.
- Safety-checked `@intFromFloat` (`int_from_float_safe` /
  `int_from_float_optimized_safe`).
- Confirmed that 128-bit float arithmetic and conversions lower correctly to the
  standard compiler-rt routines (`__addtf3`, `__trunctfdf2`, `__extenddftf2`);
  those routines are a runtime-library dependency, not a code-generation gap.

The corpus (wide integers, signed saturation, aggregate ABI, packed structs,
switch ranges, native floats plus int/float conversion, and a representative
program using slices, loops, `for`, optionals, and error unions) compiles fully
through the self-hosted path with no LLVM.

### Known limitations
- The self-hosted backend is **not** yet the default or a full LLVM replacement.
  LLVM remains the release backend for the four LLVM platforms;
  `selfHostedBackendIsAsRobustAsLlvm` still blesses only x86_64-ELF, so this
  release does not flip the default backend selection.
- 128-bit float programs require the compiler-rt routines to be linked (as any
  freestanding image must supply its runtime); the compiler emits the calls but
  does not bundle the library into an SB0 image automatically.
- The safety trap for out-of-range `int_from_float_safe` is not yet emitted; the
  converted value is correct for in-range inputs.
- SB0 self-hosted output is verified to produce structurally valid SB0X images
  and to link real programs on this host; runtime execution of that output is
  validated by the SB0 loader/ABI gates, not by the host build.

## [0.4.0] — 2026-08-28 — Sovereign

Sig now owns its native build and release path end to end. The tracked compiler,
standard library, build runner, and tests contain only `.sig` sources. `sig build`
loads `build.sig` through the allocator-free native runner, and the production
graph compiles the compiler, installs the Sig library, and runs the canonical
213-test compiler suite instead of a placeholder step.

### Added
- An allocation-free, cross-platform directory enumeration layer used by the
  native build runner on Linux, macOS, and Windows.
- A source-sovereignty release gate that rejects tracked `.zig` files, `.zig`
  imports, and upstream `zig` executable calls in bootstrap or release scripts.
- Immutable stage0 provenance in bootstrap manifests.

### Changed
- Normalized Sig-native build, package, environment, protocol, and builtin names
  across the compiler and standard library.
- Restored native `build.sig` dispatch and fixed subprocess output, error-pipe
  draining, Windows standard-handle inheritance, fixed-buffer formatting, and
  real compiler test execution.
- Self-hosted Linux bootstrap builds use the portable LLVM 22.1.8 libc++ closure,
  eliminating the mixed libstdc++/libc++ ABI failure in the abandoned 0.3.3
  bootstrap attempt.
- The release remains on stable LLVM 22.1.8; LLVM 23 was still in release-candidate
  status when 0.4.0 was cut.

## [0.3.3] — 2026-08-26 — Pure .sig Bootstrap

Full bootstrap cycle from 0.3.2 to 0.3.3. The compiler now emits
`sig_backend` in generated builtins, the standard library uses `.sig`
file extensions natively, and all renamed identifiers are resolved
(EnvVar, FileExt, DWARF constants, LLVM builder targets). The `sb0`
OS tag and ABI are handled in the LLVM triple builder. Stage1
(self-hosted backend) compiles cleanly; full LLVM release built on CI.

## [0.3.2] — 2026-08-11 — First-Class SB0 Target

Patch release making the consolidated native SB0 ABI a production compiler
target rather than a freestanding compatibility spelling.

### Added
- First-class `aarch64-sb0` parsing and target identity in the production Sig
  compiler, standard target model, and allocator-free native build API.
- `std.Target.Os.Tag.sb0`, `std.Target.Abi.sb0`, and the strict
  `Target.isSb0()` predicate.
- A release-gating SB0 contract test that compiles a real AArch64 image and
  verifies target identity through `@import("builtin")`.
- A native allocator-free `aarch64-sb0` compiler-service release artifact in
  an SB0K v1 container. The gate boots the artifact, submits source through a
  bounded SB0C frame, and proves the in-guest result is SB0X.
- Strict `.sig` request and response tools backed by fixed 64 KiB storage and
  raw syscalls; the native-runner path has no Python client or validator.
- In-place reset operations for fixed-capacity compiler containers. Native
  phase initialization no longer embeds multi-megabyte zero templates, and the
  release gate caps the compiler-service SB0K file at 64 KiB.

### Changed
- Pinned the 0.3.2 release chain to the four-platform
  `bootstrap-sig-v51` set while retaining the immutable
  `llvm-22.1.8-sig-0.3.1` compiler closure.
- `aarch64-sb0` now defaults to the SB0 ABI, native raw output, no dynamic
  linker, no libc, and no libc++.
- AArch64 register x18 is reserved after every command-line CPU-feature
  override, so callers cannot accidentally produce an ABI-incompatible image.
- LLVM code generation lowers SB0 internally through the platform-neutral
  AAPCS64 triple while retaining `sb0/sb0` in Sig's public target identity.

### Fixed
- SB0 kernels with a custom entry such as `_image_start` incorrectly
  instantiating the POSIX `_start` path and `std.Io.Threaded`. `.sb0` now uses
  the same no-runtime startup policy as freestanding targets, with a raw
  custom-entry release regression.
- Nexus builds having to masquerade as `aarch64-freestanding-none` and
  manually request `+reserve_x18`.
- Invalid `x86_64-sb0`, mismatched OS/ABI, and foreign SB0 output-format
  combinations reaching code generation. They now fail with targeted
  diagnostics.
- Native SB0 output being described as complete without a compiler-level gate
  proving that no ELF header survives the output boundary.

## [0.3.1] — 2026-08-11 — Nexus Compatibility

Patch release adding Nexus array repetition support and merging outstanding
compiler branches into the release train.

### Added
- Array repetition (`array_mul`) ZIR instruction printing support for Nexus
  compatibility.

### Changed
- Bumped the Sig language/toolchain version to 0.3.1.
- Pinned the complete release, regeneration, preservation, sync, and watcher
  chain to the four-platform `bootstrap-sig-v49` set and the immutable
  `llvm-22.1.8-sig-0.3.1` closure.
- Merged `codex/nexus-sig-compat` branch: restores `.**` array repetition
  parsing and ZIR generation required by Nexus workloads.

### Fixed
- Upstream Maker migration routing `sig build` through transitional
  `build.sig`/`std.Build` instead of the native fixed-capacity `build.sig`
  runner. Native dispatch is explicit again, supports custom `.sig` build
  files, reports the resolved graph in `--help`, and is package-tested by
  executing both callback and nested compiler steps with no `build.sig`
  present.
- An old-base conflict resolution in the Nexus array-repetition merge that
  replaced modern parser recovery and pointer-modifier behavior. The restored
  `**` grammar now composes with current parser recovery, type-info, and
  formatter semantics.
- Nested compile and test steps sharing the build host's local compiler cache,
  which could poison manifests and make every child command exit silently.
  Each scheduled step now gets a deterministic fixed-capacity local namespace,
  while the global compiler cache remains explicitly shared for reuse.
- `print_zir.sig` missing handler for the `array_mul` instruction (introduced
  alongside `from_backing_int` in the same instruction range).
- Native build-step names borrowing the process iterator's reusable argument
  buffer. A following `-D` option could corrupt a requested step such as
  `update-zig1`; the runner now copies every name into bounded owned storage.
- Per-module target, optimization, and strip flags being appended after the
  root module declaration, which silently emitted a host binary for requested
  cross targets. The package proof now compiles and verifies a wasm target.
- `zig1.wasm` regeneration still routing through the transitional
  `build_wasm.sig`. A native zero-allocation `build_wasm.sig` now owns the
  exact wasm32-wasi command, canonical bootstrap options, and output check.
- The refreshed `zig1.wasm` importing WASI path timestamp operations without a
  matching native host shim. File-descriptor and path timestamp updates now
  implement WASI flag validation and metadata semantics. The stage-1 WASI
  namespace also exposes a host-root preopen so absolute generated modules are
  not silently rebased onto the source directory. Every bootstrap release now
  proves the complete wasm-to-C link and uses the resulting zig1 compiler to
  compile the real compiler entry point before downloading LLVM closures.
- The shared final-release builder expanding an empty Bash array under
  `set -u`, which is accepted by newer Linux Bash but aborts on macOS Bash 3.2.
  Optional platform link arguments now use the shell's always-defined
  positional vector, preserving the Windows libraries without a macOS special
  case. Bootstrap and stable release preflights now regression-test both the
  empty macOS vector and the complete Windows library vector before building.
  Release concurrency is keyed by the complete source identity, so a corrected
  immutable revision can run without cancelling or waiting behind an already
  doomed older revision.
- The shared builder forcing LLD for Mach-O even though the bundled linker only
  supports the ELF/PE release paths. Target policy now selects Apple's native
  linker for aarch64 macOS and retains LLD for Linux and Windows; the preflight
  rejects either policy regressing.
- Upstream sync using fork ancestry even though integration is intentionally
  cherry-pick based. The durable upstream cursor now prevents duplicate
  dispatches from replaying the same commits, and the sync manifest records
  the exact bootstrap/LLVM pair used by subsequent builds and releases.
- Upstream sync blindly reusing the next numeric bootstrap identity and then
  polling a failed draft for three hours. Rebuilds now skip every existing
  draft/tag, track the exact dispatched workflow, fail immediately on any
  terminal non-success conclusion, and require its published four-platform
  manifest plus a fresh consumer probe.
- `setup-sig` still resolving releases from the former repository, deriving a
  Sig toolchain version from Sig manifest metadata, accepting unverified
  downloads, and using an unpinned legacy cache action. Resolution now targets
  immutable SB0LTD release identities, supports Sig semver, verifies aggregate
  release checksums fail-closed, and pins the current Node 24 cache action.
- The Cloud Run sync watcher still consuming the obsolete flat `.tar.gz`
  bootstrap layout while fetching an unrelated library snapshot from master.
  It now compiles its `.sig` source from one checksum-verified bootstrap archive
  and that archive's bundled matching standard library.

## [0.3.0] — 2026-08-10 — Native by Construction

Sig 0.3.0 turns the release pipeline into a fail-closed, four-target release
train and establishes the allocator-free native SB0 compiler foundation.

### Highlights
- **Four full LLVM toolchains** — x86_64 Linux, aarch64 Linux, aarch64 macOS,
  and x86_64 Windows ship with the same LLVM 22.1.8 target closure.
- **Sig builds every final Sig** — the production release stage never invokes
  upstream Sig; Windows is cross-compiled by the proven Linux Sig and then
  executed on a Windows runner.
- **Native SB0 target foundation** — strict, fixed-capacity target modeling,
  parsing, semantic analysis, code generation, linking, and SB0X verification.
- **Immutable provenance** — LLVM, bootstrap, and final releases carry exact
  source commits, workflow runs, per-archive SHA-256 hashes, and aggregate
  machine-readable manifests.

### Added
- Full `aarch64-linux-musl` LLVM closure and release executable.
- Native LLVM bootstrap closures for Linux, macOS, and Windows plus target
  closures and verified bootstrap packages for all four release platforms.
- Packaged execution, strict `.sig` parsing, and AArch64 object-generation
  probes on Linux, macOS, Windows, and QEMU aarch64 Linux.
- Native packages launch the build runner against their own matching library
  tree, catching incomplete archives and stale `SIG_LIB_DIR` overrides.
- One canonical 210-test compiler graph covering every native compiler module;
  the same graph runs in bootstrap and final-release jobs on every host.
- Fixed-capacity native compiler modules under `compiler/`, including the
  consolidated SB0 ABI target and deterministic SB0X emission/validation.
- Convenience release assets with stable names alongside immutable versioned
  archives.

### Changed
- Bumped the Sig language/toolchain version to 0.3.0.
- Upgraded the pinned LLVM source from 22.1.3 to 22.1.8.
- LLVM 22.1.8 is pinned to the official signed tag's peeled commit
  `ca7933e47d3a3451d81e72ac174dcb5aa28b59d1`; relative to 22.1.7 it carries
  11 upstream patch commits, including LLD symbol initialization and Hexagon,
  BPF, RISC-V, WebAssembly, and vector-code-generation fixes.
- Bootstrap archives now include their matching standard library and Sig build
  runner, and use zstd level 19 for fast extraction.
- Release publication is atomic at the workflow boundary: incomplete builds
  remain drafts and cannot become a public LLVM or bootstrap dependency.
- GitHub Actions used by every workflow are pinned to exact commits; checkout,
  artifact upload, and artifact download use their current Node.js 24 releases
  so the release train has no forced Node.js 20 compatibility fallback.
- LLVM source, zlib, zstd, and host-native TableGen inputs are commit-pinned;
  cross closures cannot start until their native TableGen tools are proven.
- Annotated dependency tags are recorded by their peeled source commits rather
  than tag-object IDs, so provenance checks identify the trees actually built.
- Windows release jobs install the official zstd 1.5.6 executable from an
  immutable SHA-256-pinned archive instead of relying on a nonexistent package.
- Serialized upstream-sync runs resolve the live `master` tip when they start,
  preventing delayed dispatches from replaying already-integrated commits.
- The `zig1.wasm` regeneration bridge accepts the legacy v41 gzip bootstrap
  only after verifying GitHub's recorded SHA-256 digest; v42 and later continue
  to require their release checksum sidecars.
- `zig1.wasm` regeneration now passes Maker's mandatory first
  `--Sig-lib=<path>` argument instead of the compiler-subcommand-only
  `--Sig-lib-dir` spelling.
- Native LLVM packaging selects GNU `sha256sum` or BSD/macOS `shasum`
  explicitly and verifies the computed digest, so a completed macOS build
  cannot fail merely because GNU coreutils is absent.
- Native LLVM jobs exercise CMake, Ninja, tar, zstd, and a known SHA-256 vector
  before compilation, moving packaging-environment failures ahead of the
  hour-long all-target build.
- Immutable LLVM tag validation derives its prefix from the canonical
  `LLVM_VERSION`, eliminating a duplicated patch-version literal during LLVM
  upgrades while retaining strict Sig semantic-version validation.
- Incomplete LLVM draft releases can be repaired by closure scope after all
  existing asset triples, GitHub digests, provenance, source pins, and release
  commit identity are re-verified. This preserves successful multi-hour builds
  without weakening the immutable published-release boundary.
- LLVM finalization has an explicit no-rebuild recovery scope and repository
  context, so a manifest/publication failure can revalidate a complete draft
  without rerunning any multi-hour closure build.

### Fixed
- Native LLVM closures recording a producer-only absolute static-zstd path in
  `llvm-config`. Native discovery now relocates missing absolute system-library
  entries by basename into the verified closure, fails early when no exact
  replacement exists, and has a focused CMake regression test. Future Linux
  closures also emit portable `-lzstd` metadata and prove it after relocation.
- Native Windows LLVM version verification now captures `llvm-config` output,
  process status, and the normalized version in PowerShell. This replaces a
  silent `cmd | findstr` failure that occurred after an otherwise successful
  5,939-target build and install.
- Stale `bootstrap-sig-v40` sync manifest override that repeatedly selected a
  compiler too old for `@backingInt`, `@fromBackingInt`, and `@divCeil`.
- Missing Windows assets and invalid/non-executable Windows release binaries.
- macOS releases silently using the no-LLVM backend despite release claims.
- Missing aarch64 Linux artifact despite the documented four-target contract.
- Native `.sig` source files being classified as foreign modules during import
  resolution.
- Bounded build graphs leaking module state or failing when repository-scale
  dependency counts exceeded the original small graph.
- Release jobs deleting and recreating tags, accepting partial matrices, or
  publishing without target-native compiler execution.
- Test-only runtime conditions incorrectly expressed as unconditional
  `@compileError` paths, which made hundreds of assertions compile-time no-ops.
- O(capacity) compile-time free-list initialization at the 65,536-node parser
  bound; recycled object-pool indices now use an O(1) bump-plus-stack design.
- Type interning comparing padded structs and inactive union bytes; equality is
  now semantic and tag-directed.
- Hash maps advertising more entries than buckets. Symbol and external maps now
  derive power-of-two capacities with a compile-time load factor at most 1/2.
- Linker format tests allocating less space than the minimum ELF/PE image and
  omitting the four-byte SB0 entry body from the expected image size.
- `zig1.wasm` regeneration downloading an unpinned upstream nightly instead of
  using a verified, checksummed Sig bootstrap.
- `build_wasm.sig` retaining stale Sig 0.16/Sig 0.1.2 identities; regeneration
  now requires both canonical versions derived from `build.sig`.
- Release executables reporting only the upstream Sig version. `sig version`
  now identifies both toolchains, while the `Sig` alias retains its compatible
  machine-readable semantic-version output.
- Installed compilers crashing in Maker when a process-level `SIG_LIB_DIR`
  selected an older, incompatible library tree; validation now treats that
  version-skew risk as an installation error.
- Source builds feeding Sig's hyphenated release tags into upstream Sig's
  compatibility-version derivation; `git describe` now selects numeric tags.

## [0.2.0] — 2026-06-12 — No More Excuses

Self-sustained release pipeline. Sig builds sig. Three platforms ship.

### Highlights
- **Sig builds sig** — The compiler compiles itself. No cmake, no external Sig, no hand-holding.
- **LLVM 22 on Linux** — Full backend with all LLVM targets. One static binary, zero runtime deps.
- **macOS + Windows ship** — Self-hosted backends for aarch64-macos and x86_64-windows.
- **Two-stage pipeline** — Stage 1 builds natively with the bootstrap. Stage 2 cross-compiles for other targets.
- **Upstream Sig 0.17.0-dev** — Continuous sync from Codeberg, every commit within minutes.

### Changed
- Release pipeline completely rewritten: two-stage architecture (native → cross)
- Linux binary now includes full LLVM 22 (all targets, all backends)
- macOS/Windows binaries use self-hosted backends (no LLVM dependency)
- Bootstrap upgraded to v28 (LLVM-enabled, handles Sig 0.17.0 source)
- build.sig replaces build.sig as the primary build definition
- Version tagging: `sig-X.Y.Z-zigA.B.C.<sha>` format

### Added
- Dynamic LLVM library discovery in release pipeline (no hardcoded lib lists)
- libc++ include path injection for C++ cross-compilation
- Disk space optimization for GitHub Actions runners
- GCP Cloud Run watcher for sub-minute upstream sync latency
- `release-nollvm.yaml` — lightweight no-LLVM release for bootstrap binaries

### Fixed
- C++ standard headers (`<type_traits>`, `<optional>`) not found during cross-compilation
- LLVM static libraries not linked in release builds (undefined symbol errors)
- Disk exhaustion on GitHub free runners during cross-compilation
- sig-sync watcher token permissions (403 on repository_dispatch)

## [0.1.2] — 2026-04-16

LLVM 22 port, self-sustained three-stage release pipeline, and upstream Sig 0.16.0 sync.

### Highlights
- **LLVM 22.1.3** — Full port from LLVM 21, all C++ interface layers updated
- **Three-stage CI pipeline** — `build-llvm` → `build-bootstrap` → `release`, fully automated
- **All 3 platforms** — x86_64-linux, aarch64-macos, x86_64-windows ship from the same pipeline
- **Upstream sync** — Merged latest Sig 0.16.0 from codeberg (including `@cImport` removal, `round_op` rename, incremental compilation fixes)
- **Sub-6-minute releases** — Down from 4+ hours by packaging bootstrap binaries directly

### Changed
- Ported C++ LLVM interface layer from LLVM 21 to LLVM 22
  - `zig_llvm.cpp`: OptBisect API → interval-based, CPU feature filter for unrecognized features
  - `zig_llvm-ar.cpp`: explicit `StringMap<int, MallocAllocator>`, `AllocatorBase` include
  - Clang driver files: `clang/Driver/Options.h` → `clang/Options/Options.h`
  - `zig_clang_cc1_main.cpp`: `createDiagnostics()` and `createFileManager()` signature updates
  - `zig_clang_cc1as_main.cpp`: deprecated Triple APIs → new overloads
- CMake Find modules updated for LLVM 22 (new libs: `clangOptions`, `clangAnalysisLifetimeSafety`, `clangAnalysisScalable`, `clangFormat`, `clangTooling`, etc.)
- Merged upstream Sig 0.16.0: `@cImport` removed, `round_cast` → `round_op`, incremental compilation fixes
- Release pipeline packages bootstrap binaries directly (no 4-hour recompilation)
- `dev.sig`: `.core` now includes `version_command`, `env_command`, `help_command`, `targets_command`, `zen_command`
- `dev.sig`: `.bootstrap` now includes `.legalize` (required by C backend)

### Added
- Three-stage release pipeline: `build-llvm.yaml` → `build-bootstrap.yaml` → `release.yaml`
- Pre-built LLVM 22.1.3 artifacts for all 3 platforms (one-time build, reused across releases)
- `build_wasm.sig` — Minimal build.sig for zig1.wasm generation via Sig build system
- `regen-zig1-wasm.yaml` — Automated zig1.wasm regeneration using `setup-sig` action
- `tools/setup-sig` — GitHub Action for installing sig in CI workflows
- `stage1/float_stubs.c` — f16/f80 soft-float stubs for Windows bootstrap linking
- `environ` and `_environ` added to C backend reserved identifiers (Windows UCRT macro collision)
- Windows: `#undef environ` in `Sig.h`, `_msize` wrapper for const-qualifier mismatch
- Windows: `zig_static_assert` suppressed on MSVC (struct padding mismatch with old zig1.wasm)
- Windows: `/MD` CRT globally for clang-cl compatibility with pre-built LLVM libs
- `CHANGELOG.md` covering all versions from 0.0.1 through 0.1.2

### Fixed
- `process.sig`: `.unknown` variant is `u32`, not enum — removed erroneous `@intFromEnum`
- `Sema.sig`: `cmp_lte_errors_len` typo, `writeToPackedMemory` type, `resolveValue`/`resolveInst` try removal
- `wasm2c.c`: improved error message for invalid wasm magic bytes
- CMakeLists.txt: `-lm` removal on Windows, circular static lib deps, `_CRT_SECURE_NO_WARNINGS`
- CMakeLists.txt: `MSVC_RUNTIME_LIBRARY` set on all targets for clang-cl
- macOS Gatekeeper quarantine handling in bootstrap download
- zig1.wasm: fixed zstd compression issue (wasm2c expects raw wasm, not compressed)

## [0.1.0] — 2026-04-04

First release built entirely by the sig build system. No cmake, no `std.Build`.

### Added
- Self-hosting release pipeline: `sig build` produces release binaries
- Automated 4-target matrix (x86_64-linux, aarch64-linux, aarch64-macos, x86_64-windows)
- Binary verification (PE/ELF format, `have_llvm` check)
- LLVM package caching in CI
- Bootstrap compiler workflow (`build-bootstrap.yaml`)
- Continuous sig-sync integration (every 6 hours)

### Changed
- Release pipeline migrated from cmake to sig build system
- Bootstrap uses previous sig release (no upstream Sig dependency for non-LLVM builds)

### Fixed
- Windows stack overflow in bootstrap (128MB stack)
- Cross-platform packaging (tar.xz for Unix, zip for Windows)


## [0.0.4] — 2026-04-01

Build system maturity and CI stabilization.

### Added
- LLVM 21 pre-built artifacts (`build-llvm.yaml`)
- Sig build runner: fixed-capacity step/module registries, binary cache, topological sort scheduler
- `sig build` as primary build command (replaces cmake for sig-specific builds)

### Changed
- Bootstrap pipeline uses sig 0.0.4 release binaries
- Switched from cmake-based release to sig build system (iterative)

### Fixed
- Build runner compilation on all platforms
- Cache ordering in CI (restore before install)

## [0.0.3-dev] — 2026-03-31

Build system bootstrap experiments.

### Added
- First bootstrap compiler binaries (`bootstrap-sig-v1`)
- Initial sig build runner implementation
- `.sig` file extension support in the compiler

### Changed
- Exploring self-hosting: sig builds sig via `sig build`

## [0.0.2] — 2026-03-29

First published release with binaries.

### Added
- Release binaries for x86_64-linux, aarch64-linux, aarch64-macos, x86_64-windows
- Sig compiler: Sig spoon with `.sig` file extension
- Strict mode: allocator usage diagnostics (warnings in `.sig`, errors in `.sig`)
- Capacity-first standard library APIs (`sig.fmt`, `sig.containers`, `sig.io`)
- Four explicit capacity errors: `BufferTooSmall`, `CapacityExceeded`, `DepthExceeded`, `QuotaExceeded`
- Sig_Sync: continuous upstream Sig integration
- LLVM 21 backend support

## [0.0.1] — 2026-03-24

Initial commit. Sig compiler fork with sig extensions.

### Added
- Forked from upstream Sig (codeberg.org/ziglang/Sig)
- Basic project structure
- License (same as upstream Sig)
