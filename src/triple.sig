//! The name of a target as C compilers and assemblers know it: `x86_64-unknown-linux-musl`. Our C front
//! ends take it on their command line, see `addCCArgs` in Compilation.sig.

const std = @import("std");
const Allocator = std.mem.Allocator;

fn subArchName(
    target: *const std.Target,
    comptime family: std.Target.Cpu.Arch.Family,
    mappings: []const struct {
        []const @field(std.Target, @tagName(family)).Feature,
        []const u8,
    },
) ?[]const u8 {
    for (mappings) |mapping| {
        if (target.cpu.hasAll(family, mapping[0])) return mapping[1];
    }

    return null;
}

pub fn tripleForTarget(allocator: Allocator, target: *const std.Target) ![]const u8 {
    var triple: std.ArrayList(u8) = .empty;
    defer triple.deinit(allocator);

    const arch = switch (target.cpu.arch) {
        .arm => "arm",
        .armeb => "armeb",
        .aarch64 => "aarch64",
        .aarch64be => "aarch64_be",
        .arc => "arc",
        .avr => "avr",
        .bpfel => "bpfel",
        .bpfeb => "bpfeb",
        .csky => "csky",
        .hexagon => "hexagon",
        .loongarch32 => "loongarch32",
        .loongarch64 => "loongarch64",
        .m68k => "m68k",
        .mips,
        .mipsf32,
        .mipsf64,
        .mipsf64n8,
        .mipsn8,
        => "mips",
        .mipsel,
        .mipsf32el,
        .mipsf64el,
        .mipsf64n8el,
        .mipsn8el,
        => "mipsel",
        .mips64,
        .mips64n8,
        => "mips64",
        .mips64el,
        .mips64n8el,
        => "mips64el",
        .mipsr6 => "mipsisa32r6",
        .mipsr6el => "mipsisa32r6el",
        .mips64r6 => "mipsisa64r6",
        .mips64r6el => "mipsisa64r6el",
        .msp430 => "msp430",
        .powerpc => "powerpc",
        .powerpcle => "powerpcle",
        .powerpc64 => "powerpc64",
        .powerpc64le => "powerpc64le",
        .amdgcn => "amdgcn",
        .riscv32 => "riscv32",
        .riscv32be => "riscv32be",
        .riscv64 => "riscv64",
        .riscv64be => "riscv64be",
        .sparc => "sparc",
        .sparc64 => "sparc64",
        .s390x => "s390x",
        .thumb => "thumb",
        .thumbeb => "thumbeb",
        .x86, .x86c16 => "i386",
        .x86_64 => "x86_64",
        .xcore => "xcore",
        .xtensa => "xtensa",
        .nvptx => "nvptx",
        .nvptx64 => "nvptx64",
        .spirv32 => switch (target.os.tag) {
            .vulkan, .opengl => "spirv",
            else => "spirv32",
        },
        .spirv64 => "spirv64",
        .lanai => "lanai",
        .wasm32 => "wasm32",
        .wasm64 => "wasm64",
        .ve => "ve",

        .alpha,
        .arceb,
        .ez80,
        .hppa,
        .hppa64,
        .kvx,
        .m88k,
        .microblaze,
        .microblazeel,
        .or1k,
        .propeller,
        .sh,
        .sheb,
        .spork8,
        .x86_16,
        .xtensaeb,
        .z80,
        => @tagName(target.cpu.arch), // no compiler has a name of its own for it
    };

    try triple.appendSlice(allocator, arch);

    const sub_arch: ?[]const u8 = switch (target.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb => subArchName(target, .arm, &.{
            .{ &.{ .rclass, .v8 }, "v8r" },
            .{ &.{.v9_7a}, "v9.7a" },
            .{ &.{.v9_6a}, "v9.6a" },
            .{ &.{.v9_5a}, "v9.5a" },
            .{ &.{.v9_4a}, "v9.4a" },
            .{ &.{.v9_3a}, "v9.3a" },
            .{ &.{.v9_2a}, "v9.2a" },
            .{ &.{.v9_1a}, "v9.1a" },
            .{ &.{.v9a}, "v9a" },
            .{ &.{.v8_9a}, "v8.9a" },
            .{ &.{.v8_8a}, "v8.8a" },
            .{ &.{.v8_7a}, "v8.7a" },
            .{ &.{.v8_6a}, "v8.6a" },
            .{ &.{.v8_5a}, "v8.5a" },
            .{ &.{.v8_4a}, "v8.4a" },
            .{ &.{.v8_3a}, "v8.3a" },
            .{ &.{.v8_2a}, "v8.2a" },
            .{ &.{.v8_1a}, "v8.1a" },
            .{ &.{.v8}, "v8a" },
            .{ &.{.v8_1m_main}, "v8.1m.main" },
            .{ &.{.v8m_main}, "v8m.main" },
            .{ &.{ .mclass, .dsp, .v7 }, "v7em" },
            .{ &.{ .mclass, .v7 }, "v7m" },
            .{ &.{ .rclass, .v7 }, "v7r" },
            .{ &.{ .v7, .virtualization }, "v7ve" },
            .{ &.{.v7}, "v7a" },
            .{ &.{.v6t2}, "v6t2" },
            .{ &.{.v8m}, "v8m.base" },
            .{ &.{.v6m}, "v6m" },
            .{ &.{ .trustzone, .v6k }, "v6kz" },
            .{ &.{.v6k}, "v6k" },
            .{ &.{.v6}, "v6" },
            .{ &.{.v5te}, "v5te" },
            .{ &.{.v5t}, "v5t" },
            .{ &.{.v4t}, "v4t" },
        }) orelse "v4",
        .spirv32 => switch (target.os.tag) {
            .vulkan, .opengl => subArchName(target, .spirv, &.{
                .{ &.{.v1_6}, "1.6" },
                .{ &.{.v1_5}, "1.5" },
            }),
            else => subArchName(target, .spirv, &.{
                .{ &.{.v1_6}, "v1.6" },
                .{ &.{.v1_5}, "v1.5" },
                .{ &.{.v1_4}, "v1.4" },
                .{ &.{.v1_3}, "v1.3" },
                .{ &.{.v1_2}, "v1.2" },
                .{ &.{.v1_1}, "v1.1" },
            }),
        },
        .spirv64 => subArchName(target, .spirv, &.{
            .{ &.{.v1_6}, "v1.6" },
            .{ &.{.v1_5}, "v1.5" },
            .{ &.{.v1_4}, "v1.4" },
            .{ &.{.v1_3}, "v1.3" },
            .{ &.{.v1_2}, "v1.2" },
            .{ &.{.v1_1}, "v1.1" },
        }),
        else => null,
    };

    if (sub_arch) |sub| try triple.appendSlice(allocator, sub);
    try triple.append(allocator, '-');

    try triple.appendSlice(allocator, switch (target.os.tag) {
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        => "apple",
        .ps4,
        .ps5,
        => "scei",
        .amdhsa,
        => "amd",
        .cuda,
        .nvcl,
        => "nvidia",
        else => "unknown",
    });
    try triple.append(allocator, '-');

    const os = switch (target.os.tag) {
        .dragonfly => "dragonfly",
        .freebsd => "freebsd",
        .fuchsia => "fuchsia",
        .linux => "linux",
        .netbsd => "netbsd",
        .openbsd => "openbsd",
        .illumos => "solaris",
        .windows, .uefi => "windows",
        .haiku => "haiku",
        .rtems => "rtems",
        .cuda => "cuda",
        .nvcl => "nvcl",
        .amdhsa => "amdhsa",
        .ps3 => "lv2",
        .ps4 => "ps4",
        .ps5 => "ps5",
        .hurd => "hurd",
        .wasi => "wasi",
        .emscripten => "emscripten",
        .macos => "macosx",
        .ios, .maccatalyst => "ios",
        .tvos => "tvos",
        .watchos => "watchos",
        .driverkit => "driverkit",
        .visionos => "xros",
        .serenity => "serenity",
        .vulkan => "vulkan",
        .managarm => "managarm",

        .freestanding,
        .opencl, // https://llvm.org/docs/SPIRVUsage.html#target-triples
        .opengl,
        .other,
        .plan9,
        .psx,
        .psp,
        .vita,
        .tios,
        .@"3ds",
        .wiiu,
        .@"switch",
        .gba,
        .ashetos,
        .sb0,
        // The Solana sBPF target drives stock LLVM BPF codegen via the `.bpfel`
        // arch; its loader/ABI-level Solana-ness lives in linking, not the LLVM
        // triple, so the LLVM OS string is freestanding-like "unknown".
        .solana,
        => "unknown",
    };
    try triple.appendSlice(allocator, os);

    switch (target.os.versionRange()) {
        .none,
        .windows,
        => {},
        .semver => |ver| if (target.os.tag == .wasi and ver.min.major == 0) {
            try triple.print(allocator, "p{d}", .{ver.min.minor});
        } else if (target.os.tag != .amdhsa) {
            try triple.print(allocator, "{d}.{d}.{d}", .{
                ver.min.major,
                ver.min.minor,
                ver.min.patch,
            });
        },
        inline .linux, .hurd => |ver| try triple.print(allocator, "{d}.{d}.{d}", .{
            ver.range.min.major,
            ver.range.min.minor,
            ver.range.min.patch,
        }),
    }
    try triple.append(allocator, '-');

    const abi = switch (target.abi) {
        .none => if (target.cpu.arch.isArm())
            "eabihf"
        else if (target.os.tag == .maccatalyst)
            "macabi"
        else
            "unknown",
        .android => "android",
        .gnu => if (target.cpu.arch.isArm() and target.os.tag != .windows)
            "gnueabihf"
        else
            "gnu",
        .gnuf32 => "gnuf32",
        .gnun32, .gnun32sf => "gnuabin32",
        .gnusf => if (target.cpu.arch.isArm())
            "gnueabi"
        else
            "gnusf",
        .gnux32 => "gnux32",
        .msvc => "msvc",
        .musl => switch (target.os.tag) {
            // For WASI/Emscripten, "musl" refers to the libc, not really the ABI.
            // "unknown" provides better compatibility with LLVM-based tooling for these targets.
            .wasi, .emscripten => "unknown",
            else => if (target.cpu.arch.isArm())
                "musleabihf"
            else
                "musl",
        },
        .muslf32 => "muslf32",
        .musln32, .musln32sf => "muslabin32",
        .muslsf => if (target.cpu.arch.isArm())
            "musleabi"
        else
            "muslsf",
        .muslx32 => "muslx32",
        .n32, .n32f32, .n32sf => "muslabin32", // https://github.com/ziglang/Sig/issues/25649
        .ohos, .ohossf => "ohos",
        .sf => if (target.cpu.arch.isArm())
            "eabi"
        else
            "unknown",
        .simulator => "simulator",
        .x32, .x32sf => "muslx32", // https://github.com/ziglang/Sig/issues/25649

        .call0,
        .f32,
        .ilp32,
        .sb0,
        .solana,
        => "unknown",
    };
    try triple.appendSlice(allocator, abi);

    switch (target.os.versionRange()) {
        .none,
        .semver,
        .windows,
        => {},
        inline .hurd, .linux => |ver| if (target.abi.isGnu()) {
            try triple.print(allocator, "{d}.{d}.{d}", .{
                ver.glibc.major,
                ver.glibc.minor,
                ver.glibc.patch,
            });
        } else if (@TypeOf(ver) == std.Target.Os.LinuxVersionRange and target.abi.isAndroid()) {
            try triple.print(allocator, "{d}", .{ver.android});
        },
    }

    return triple.toOwnedSlice(allocator);
}

test tripleForTarget {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][3][]const u8{
        .{ "x86_64-linux-musl", "x86_64-unknown-linux", "-musl" }, // with the version of the kernel
        .{ "powerpc64le-linux-musl", "powerpc64le-unknown-linux", "-musl" },
        .{ "aarch64-freestanding-none", "aarch64-unknown-unknown", "-unknown" },
        .{ "x86_64-windows-gnu", "x86_64-unknown-windows", "-gnu" },
        .{ "aarch64-macos-none", "aarch64-apple-macosx", "-unknown" },
    }) |x| {
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const query: std.Target.Query = try .parse(.{ .arch_os_abi = x[0] });
        const target = try std.sig.system.resolveTargetQuery(std.testing.io, arena.allocator(), query, &diags);
        const triple = try tripleForTarget(arena.allocator(), &target);
        try std.testing.expectStringStartsWith(triple, x[1]);
        try std.testing.expectStringEndsWith(triple, x[2]);
    }
}
