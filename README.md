<p align="center">
  <img src="sig.png" alt="Sig" width="360" />
</p>

<h1 align="center">Sig</h1>

<p align="center">
  <strong>Memory is not a guess.</strong><br />
  A systems language and toolchain for programs that know what they use:<br />
  Zig's language, a library that never allocates, and one download that builds for everything.
</p>

<p align="center">
  <a href="https://github.com/SB0LTD/sig/releases/latest"><img src="https://img.shields.io/github/v/release/SB0LTD/sig?label=latest&color=f7a41d&style=flat-square" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT license"></a>
  <a href="https://codeberg.org/ziglang/zig"><img src="https://img.shields.io/badge/language-Zig%200.18.0--dev-blue?style=flat-square" alt="Language base: Zig 0.18.0-dev"></a>
  <a href="#the-spoon"><img src="https://img.shields.io/badge/last%20Zig%20sync-2026--12--30-2ea44f?style=flat-square" alt="Last sync with upstream Zig"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#your-first-program">First program</a> ·
  <a href="#the-sig-library">Library</a> ·
  <a href="#one-toolchain-many-targets">Targets</a> ·
  <a href="#builds-that-respect-your-machine">Builds</a> ·
  <a href="#the-spoon">The Spoon</a> ·
  <a href="#coming-from-zig">Coming from Zig</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

---

```zig
const std = @import("std");
const sig = @import("sig");

const Order = struct { id: u32, cents: u64 };

pub fn main() !void {
    var orders: sig.containers.BoundedVec(Order, 256) = .{};
    try orders.push(.{ .id = 1, .cents = 1999 });
    try orders.push(.{ .id = 2, .cents = 4250 });

    var total: u64 = 0;
    for (orders.slice()) |order| total += order.cents;

    var buf: [64]u8 = undefined;
    const line = try sig.fmt.formatInto(&buf, "{d} orders, {d} cents", .{ orders.length(), total });
    std.debug.print("{s}\n", .{line});
}
```

```console
$ sig build
$ ./sig-out/bin/orders
2 orders, 6249 cents
```

There is no allocator to pass around, nothing to free and no hidden growth. The
capacity is in the type, the buffer is on the stack, and running out of either
is an ordinary error that you handle where it happens:

```zig
orders.push(order) catch return error.TryAgainLater;
```

## Why Sig

- **Memory you can read in the source.** The Sig library works in buffers and
  capacities that you provide. What a function can use is written where you call it.
- **Full is an error, not a surprise.** A full container returns
  `CapacityExceeded` and a short buffer returns `BufferTooSmall`.
- **One download, no dependencies.** The compiler, linker, standard library, C
  and C++ compiler and build system come in one archive, and all of them are Sig's
  own: there is no LLVM inside.
- **Cross-compiling is a flag.** Build for ARM Linux from Windows, for Solana
  from your laptop, or for bare metal, with the same command.
- **Builds that fit in memory.** `sig build` measures what each step needs and
  schedules within a budget, even across several builds at once.
- **Zig's language.** Comptime, error unions, slices, `defer` and `@Vector` all
  work the way you know them.

## Install

| Platform | Download |
|---|---|
| Linux x86-64 | [sig-x86_64-linux.tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-linux.tar.xz) |
| Linux ARM64 | [sig-aarch64-linux.tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-linux.tar.xz) |
| macOS Apple silicon | [sig-aarch64-macos.tar.xz](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-macos.tar.xz) |
| Windows x86-64 | [sig-x86_64-windows.zip](https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-windows.zip) |

**Linux and macOS** (pick your archive from the table):

```bash
mkdir -p ~/.local/sig
curl -fL https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-linux.tar.xz \
  | tar -xJ -C ~/.local/sig --strip-components=1
export PATH="$HOME/.local/sig/bin:$PATH"
sig version
```

**Windows** (PowerShell):

```powershell
Invoke-WebRequest https://github.com/SB0LTD/sig/releases/latest/download/sig-x86_64-windows.zip -OutFile sig.zip
Expand-Archive sig.zip -DestinationPath .
$env:PATH = "$((Get-Item sig-*-x86_64-windows).FullName)\bin;$env:PATH"
sig version
```

Keep `bin/` and `lib/` together: they are one matched unit. If you have
`SIG_LIB_DIR` set from an older version, unset it. Checksums for every file are
on the [release page](https://github.com/SB0LTD/sig/releases/latest).

## Your first program

```bash
mkdir hello && cd hello
sig init
sig build
./sig-out/bin/hello
```

`sig init` writes a small project: a program, a module with tests, and a
`build.sig` that wires in the Sig library.

```bash
sig build test                                  # run the tests
sig build hello -Doptimize=ReleaseFast          # an optimized build
sig build hello -Dtarget=aarch64-linux-musl     # the same program for ARM Linux
sig build --help                                # every step and option
```

The build file is Sig too. Add a program with `addCompileStep`, tests with
`addTestStep`, and share code between them with modules.

## The Sig library

`@import("sig")` ships with the compiler, next to the full `std`. The build
file from `sig init` already connects it.

| Module | What it gives you |
|---|---|
| `sig.containers` | `BoundedVec`, `RingBuffer`, `FixedPool`, `SlotMap`, `BoundedDeque`, `BoundedPriorityQueue`, `BoundedStringMap` and more |
| `sig.fmt`, `sig.string`, `sig.parse` | Formatting, text and parsing into your buffers |
| `sig.json`, `sig.zon`, `sig.uri` | Data formats |
| `sig.fs`, `sig.io`, `sig.process`, `sig.os` | Files, I/O, processes and the operating system |
| `sig.http` | HTTP |
| `sig.tar`, `sig.zip`, `sig.compress` | Archives and compression |
| `sig.hash`, `sig.hash_index`, `sig.math`, `sig.mem` | Hashing, indexes and numerics |
| `sig.cpu` | Which CPU features this machine has |

Four errors cover running out of room:

| Error | Meaning |
|---|---|
| `BufferTooSmall` | The output does not fit the buffer you gave |
| `CapacityExceeded` | The container is full |
| `DepthExceeded` | Nesting or recursion reached its limit |
| `QuotaExceeded` | A resource cap was reached |

Sig gives you the tools to write without allocating; it does not forbid it. The
compiler accepts code that uses `std` and its allocators, so staying
allocator-free is a choice your project makes.

## One toolchain, many targets

**C and C++, included.** `sig cc` is a C compiler that cross-compiles, with the
libc it needs in the box:

```bash
sig cc hello.c -o hello
sig cc -target aarch64-linux-musl hello.c -o hello-arm
```

**Solana programs.** Sig compiles and links on-chain programs on its own, with no
other toolchain:

```zig
extern fn sol_log_(message: [*]const u8, len: u64) callconv(.c) void;

export fn entrypoint(input: [*]u8) callconv(.c) u64 {
    _ = input;
    const message = "hello, Solana";
    sol_log_(message, message.len);
    return 0;
}
```

```bash
sig build-lib -dynamic -target sbf-solana-solana -mcpu sbpfv3 \
  -O ReleaseSmall -femit-bin=program.so entry.sig
```

**Bare metal.** `aarch64-sb0` is Sig's own operating-system target. It has a
native code generator and linker, and
[a build of the compiler that boots by itself](https://github.com/SB0LTD/sig/releases/latest/download/sig-aarch64-sb0-runner.sb0k).

**Android.** [`tools/build-android.sh`](tools/build-android.sh) and
[`.ps1`](tools/build-android.ps1) turn Sig source into native libraries for
arm64-v8a, x86_64, x86 and armeabi-v7a, using the NDK's headers and libraries.

Run `sig targets` for the full list. Read more:
[Solana](compiler/SBPF_SOLANA_TARGET.md) ·
[SB0](compiler/SB0_ABI_TARGET.md) ·
[the bootable compiler](compiler/SB0_NATIVE_RUNNER.md)

## Builds that respect your machine

**A memory budget.** `-j` counts jobs, not gigabytes. `sig build` also measures
each step's peak memory and starts only what fits. Builds in other terminals or
agents share the same budget, and it needs no setup.
[How it works](doc/build-memory-budget.md)

**One binary, every CPU.** Compile a hot kernel once per x86-64 feature level,
link every version into one program and choose at startup. In our measurements a
top-K kernel went from 0.70 ms at the baseline to 0.067 ms with AVX-512.
[How to do it](doc/build-cpu-levels.md)

**Settings for each program.** One build can hold a server tuned for speed, a tool
for another platform and a program that needs a deep stack. Give a step its own
`optimize`, `target` or `stack_size` in `addCompileStep`; the others keep the
build's settings.

**Dependencies by hash.** Name a URL and its SHA-256 in `build.sig.zon`.
`sig build` downloads, verifies and caches it:

```zig
.dependencies = .{
    .zpm = .{
        .url = "https://github.com/SB0LTD/zpm/archive/<commit>.tar.gz",
        .hash = "<sha256>",
    },
},
```

Then use it from `build.sig` with `ctx.getDependency("zpm")`.

## The Spoon

**Zig has forks. Sig is a spoon.**

A fork takes a copy and walks away. A year later it misses a thousand fixes and
nobody dares to merge. Sig keeps eating from the same bowl: Zig's compiler and
standard library keep flowing in, and Sig adds its own on top.

| From Zig, kept in sync | Sig's own |
|---|---|
| The language and `std` | The allocation-free `sig` library |
| The compiler front end | The optimizer, assemblers and linkers for every target |
| libc and libc++ for every target | The C++ compiler, the SB0 and Solana targets |
| | `build.sig`, its memory budget and CPU levels |

How a change in Zig reaches Sig:

1. **Collect.** A workflow takes each new Zig commit in order, translates it to
   Sig's names and merges it line by line with Sig's own changes. The original
   author and message stay on every commit.
2. **Stop at doubt.** When Zig and Sig changed the same lines, nothing is guessed
   or overwritten. The sync stops there and a person settles it.
3. **Review.** The result waits on a branch until its tests pass and a person
   merges it. Nothing reaches a release by itself.

Where Sig stands right now, written by the sync itself:

<!-- sig-sync:begin (written by tools/sig_sync/integrate.py, do not edit) -->

| Upstream Zig | In Sig now |
|---|---|
| **Latest upstream commit** | [`818f34e0`](https://codeberg.org/ziglang/zig/commit/818f34e07a97758802c6955d58198e364910c067) of 2026-12-30 |
| **Last sync** | 2026-12-30 |
| **Language and `std`** | Zig 0.18.0-dev |

<!-- sig-sync:end -->

[See the sync run](https://github.com/SB0LTD/sig/actions/workflows/sig-sync.yaml) ·
[How it works](tools/sig_sync/README.md)

## Built with Sig

- [**RamSQL**](https://github.com/SB0LTD/ramsql): an in-memory SQL database without
  an allocator, speaking the PostgreSQL, MySQL and SQL Server protocols.
- [**zpm**](https://github.com/SB0LTD/zpm): the package collection behind these projects.
- [**sls**](https://github.com/SB0LTD/sls): the Sig language server for your editor.
- [**stools**](https://github.com/SB0LTD/stools): command-line tools with no dependencies.
- **Sig itself**: the compiler, standard library and build system are Sig source,
  and each release is built by an earlier Sig.

## Coming from Zig

The language and `std` are Zig's, so what you know carries over. Two
things are different in practice:

- **Files end in `.sig`.** The compiler does not accept `.zig` files. Rename them,
  and update each `@import("name.zig")` to `@import("name.sig")`.
- **`build.sig` has its own API**, built for fixed capacities. A `build.zig` needs
  rewriting; `sig init` gives you a working starting point.

**Updating from Sig 0.6?** Zig's language changed in between, and most programs need
small edits, such as parentheses around mixed operators. The
[changelog](CHANGELOG.md) lists what to change under 0.7.0.

## Contributing

Bug reports and pull requests are welcome. A small program that shows the
problem is the best bug report.

- [Open an issue](https://github.com/SB0LTD/sig/issues)
- [Repository guide](REPO_GUIDE.md): where everything lives and how it fits together
- [Changelog](CHANGELOG.md): what changed in every version

## License

MIT, the same as Zig. See [LICENSE](LICENSE).
