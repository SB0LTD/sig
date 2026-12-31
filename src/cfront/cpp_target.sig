//! Which machine and system zpm's front end (cpp.sig) is told about, and the macros of both that only
//! the target of this compiler knows: versions, consoles, the devices of AVR, the kinds of BPF.

const std = @import("std");
const cxx = @import("sig_cxx");
const cfront = @import("cfront.sig");

const Allocator = std.mem.Allocator;
const Text = std.ArrayList(u8);
const Target = cxx.target.Target;
const starts = std.mem.startsWith;

/// What the machine of the front end is called; null: it knows none like it.
pub fn of(t: *const std.Target) ?Target {
    const arch: Target.Arch = switch (t.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .x86 => .x86,
        .arm => .arm,
        .thumb => .thumb,
        .riscv64 => .riscv64,
        .riscv32 => .riscv32,
        .loongarch64 => .loongarch64,
        .mips, .mipsr6 => .mips,
        .mipsel, .mipsr6el => .mipsel,
        .mips64, .mips64r6 => .mips64,
        .mips64el, .mips64r6el => .mips64el,
        .powerpc => .powerpc,
        .powerpc64 => .powerpc64,
        .powerpc64le => .powerpc64le,
        .s390x => .s390x,
        .sparc64 => .sparc64,
        // Another one of V8 would change nothing at once that several threads share.
        .sparc => if (t.cpu.hasAny(.sparc, &.{ .v9, .hasleoncasa })) .sparc else return null,
        .m68k => .m68k,
        .avr => .avr,
        .bpfel => .bpfel,
        .bpfeb => .bpfeb,
        .wasm32 => .wasm32,
        .wasm64 => .wasm64,
        else => return null,
    };
    // The front end only asks which macros the system has, and `macros` below writes those.
    if (arch.isWasm()) return if (t.ofmt == .wasm) .{ .arch = arch, .os = .linux, .libc = .musl, .system = .none } else null;
    // Without a unit for floats x86 has no such type: 0 is then the usual one.
    const long_double = t.cTypeBitSize(.longdouble) orelse 0;
    // PowerPC with the GNU library has one of 128 bits, which the front end does not know there.
    if (arch.isPpc() and long_double != 64) return null;
    var r: Target = .{ .arch = arch, .libc = if (t.abi.isMusl()) .musl else .gnu, .long_double = @intCast(long_double) };
    switch (t.os.tag) {
        .windows, .uefi => {
            if (t.ofmt != .coff) return null;
            r.os = .windows;
            if (t.os.tag == .uefi) {
                r.system = .uefi;
                r.libc = .msvc;
            } else if (t.abi == .msvc) r.libc = .msvc else if (!t.abi.isGnu()) return null;
            return r;
        },
        else => |tag| if (tag.isDarwin()) {
            if (t.ofmt != .macho) return null;
            r.os = .macos;
            return r;
        },
    }
    if (t.ofmt != .elf) return null;
    r.os = .linux;
    r.system = switch (t.os.tag) {
        .linux => if (t.abi.isAndroid()) .android else .usual,
        .freebsd => .freebsd,
        .netbsd => .netbsd,
        .openbsd => .openbsd,
        .dragonfly => .dragonfly,
        .haiku => .haiku,
        .hurd => .hurd,
        .illumos => .illumos,
        .fuchsia => .fuchsia,
        .serenity => .serenity,
        .ps4, .ps5 => .playstation,
        else => .none,
    };
    return r;
}

/// Whether nothing there could go up from a function to who called it.
pub fn neverUnwinds(t: *const std.Target) bool {
    return t.cpu.arch == .avr or t.cpu.arch.isBpf() or t.os.tag == .uefi;
}
/// Why the tables for exceptions cannot be made; null: they can.
pub fn noExceptions(t: *const std.Target, wasm_exceptions: bool) ?[]const u8 {
    if (neverUnwinds(t)) return "this target";
    // Its unwinder has no registers of this processor.
    if (t.cpu.arch == .m68k) return "m68k";
    if (t.cpu.arch == .x86 and t.os.tag == .windows and t.abi.isGnu()) return "32-bit MinGW";
    if (t.cpu.arch == .wasm64 and wasm_exceptions) return "WebAssembly with 64 bits";
    return null;
}

/// The macros of the system that say more than which one it is.
pub fn system(arena: Allocator, text: *Text, t: *const std.Target) Allocator.Error!void {
    const name: []const u8 = switch (t.os.tag) {
        .freebsd => {
            const n = t.os.version_range.semver.min.major;
            return text.print(arena, "#define __FreeBSD__ {d}\n#define __FreeBSD_cc_version {d}\n", .{ n, n * 10_000 + 1 });
        },
        .ps4, .ps5 => return text.appendSlice(arena, "#define __FreeBSD__ 9\n#define __FreeBSD_cc_version 900001\n"),
        .@"switch" => "__SWITCH__",
        .@"3ds" => "__3DS__",
        .gba => "__GBA__",
        .psp => "__PSP__",
        .psx => "__psx__",
        .vita => "__vita__",
        .wiiu => "__WIIU__",
        else => |tag| {
            if (tag.isDarwin()) try apple(arena, text, t);
            return;
        },
    };
    return text.print(arena, "#define {s} 1\n", .{name});
}
fn apple(arena: Allocator, text: *Text, t: *const std.Target) Allocator.Error!void {
    const v = t.os.version_range.semver.min;
    const n = v.major * 10_000 + @min(v.minor, 99) * 100 + @min(v.patch, 99);
    const own: ?[]const u8 = switch (t.os.tag) {
        .macos => "MAC_OS_X",
        .ios, .maccatalyst => "IPHONE_OS",
        .tvos => "TV_OS",
        .watchos => "WATCH_OS",
        .driverkit => "DRIVERKIT",
        // Glasses have only the one that all have.
        else => null,
    };
    if (own) |x| try text.print(arena, "#define __ENVIRONMENT_{s}_VERSION_MIN_REQUIRED__ {d}\n", .{ x, n });
    try text.print(arena, "#define __ENVIRONMENT_OS_VERSION_MIN_REQUIRED__ {d}\n", .{n});
    // The Mac's own headers ask for these; for all others they are how a program tells them apart.
    if (t.os.tag == .macos) return;
    const tag = t.os.tag;
    const simulator = t.abi == .simulator;
    const phone = tag == .ios or tag == .maccatalyst or tag == .tvos or tag == .watchos or tag == .visionos;
    const Pair = struct { []const u8, bool };
    for ([_]Pair{
        .{ "MAC", true },             .{ "OSX", false },              .{ "IPHONE", phone },
        .{ "IOS", tag == .ios or tag == .maccatalyst },               .{ "TV", tag == .tvos },
        .{ "WATCH", tag == .watchos }, .{ "VISION", tag == .visionos }, .{ "DRIVERKIT", tag == .driverkit },
        .{ "MACCATALYST", tag == .maccatalyst },                      .{ "SIMULATOR", simulator },
        .{ "EMBEDDED", phone and tag != .maccatalyst and !simulator }, .{ "NANO", tag == .watchos },
        .{ "UIKITFORMAC", tag == .maccatalyst },
    }) |p| try text.print(arena, "#define TARGET_OS_{s} {d}\n", .{ p[0], @intFromBool(p[1]) });
    try text.print(arena, "#define TARGET_IPHONE_SIMULATOR {d}\n", .{@intFromBool(simulator)});
}

/// AVR: the device by the name that its headers know, and what it has.
pub fn avr(arena: Allocator, text: *Text, cpu: *const std.Target.Cpu) Allocator.Error!void {
    const name = cpu.model.name;
    if (starts(u8, name, "at")) {
        // ATmega328P, ATtiny85, ATxmega128A1, AT90CAN128
        try text.appendSlice(arena, "#define __AVR_AT");
        var rest = name[2..];
        for ([_][]const u8{ "mega", "tiny", "xmega" }) |x| if (starts(u8, rest, x)) {
            try text.appendSlice(arena, x);
            rest = rest[x.len..];
            break;
        };
        for (rest) |c| try text.append(arena, std.ascii.toUpper(c));
        try text.print(arena, "__ 1\n#define __AVR_DEVICE_NAME__ {s}\n", .{name});
    }
    const arch = cfront.avrArch(cpu);
    try text.print(arena, "#define __AVR_ARCH__ {d}\n#define __AVR_SFR_OFFSET__ 0x{s}\n", .{ arch, if (arch >= 100) "0" else "20" });
    const F = std.Target.avr.Feature;
    const Pair = struct { F, []const u8 };
    for ([_]Pair{
        .{ .xmega, "__AVR_XMEGA__" },       .{ .mul, "__AVR_ENHANCED__" },      .{ .mul, "__AVR_HAVE_MUL__" },
        .{ .movw, "__AVR_HAVE_MOVW__" },    .{ .lpmx, "__AVR_HAVE_LPMX__" },    .{ .elpm, "__AVR_HAVE_ELPM__" },
        .{ .elpm, "__AVR_HAVE_RAMPZ__" },   .{ .elpmx, "__AVR_HAVE_ELPMX__" },  .{ .jmpcall, "__AVR_MEGA__" },
        .{ .jmpcall, "__AVR_HAVE_JMP_CALL__" }, .{ .eijmpcall, "__AVR_HAVE_EIJMP_EICALL__" }, .{ .eijmpcall, "__AVR_3_BYTE_PC__" },
    }) |p| if (cpu.has(.avr, p[0])) try text.print(arena, "#define {s} 1\n", .{p[1]});
    if (!cpu.has(.avr, .eijmpcall)) try text.appendSlice(arena, "#define __AVR_2_BYTE_PC__ 1\n");
    try text.print(arena, "#define __AVR_HAVE_{s}BIT_SP__ 1\n", .{if (cpu.has(.avr, .smallstack)) "8" else "16"});
}

/// BPF: for the kernel, which version of it; or Solana.
pub fn bpf(arena: Allocator, text: *Text, t: *const std.Target, cpu: *const std.Target.Cpu) Allocator.Error!void {
    const facts = cfront.bpf(t, cpu);
    if (facts.solana != null) return text.appendSlice(arena, "#define __sbf__ 1\n#define __SBF__ 1\n#define __solana__ 1\n");
    try text.print(arena, "#define __BPF_CPU_VERSION__ {d}\n", .{facts.version});
    const Since = struct { u8, []const u8 };
    for ([_]Since{
        .{ 2, "JMP_EXT" }, .{ 3, "JMP32" },      .{ 4, "LDSX" },  .{ 4, "MOVSX" },
        .{ 4, "BSWAP" },   .{ 4, "SDIV_SMOD" },  .{ 4, "GOTOL" }, .{ 4, "ST" },
    }) |x| if (facts.version >= x[0]) try text.print(arena, "#define __BPF_FEATURE_{s} 1\n", .{x[1]});
    if (cpu.has(.bpf, .alu32)) try text.appendSlice(arena, "#define __BPF_FEATURE_ALU32 1\n");
}

fn testOf(arena: Allocator, triple: []const u8, cpu: ?[]const u8) !std.Target {
    var diags: std.sig.system.ResolveTargetDiagnostics = .none;
    const query: std.Target.Query = try .parse(.{ .arch_os_abi = triple, .cpu_features = cpu });
    return std.sig.system.resolveTargetQuery(std.testing.io, arena, query, &diags);
}

test "systems of the front end and their macros" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, @FieldType(Target, "os"), cxx.target.Target.Arch, @FieldType(Target, "system"), []const u8 };
    for ([_]Case{
        .{ "x86_64-freebsd", .linux, .x86_64, .freebsd, "#define __FreeBSD_cc_version " },
        .{ "aarch64-netbsd", .linux, .aarch64, .netbsd, "" },
        .{ "x86-openbsd", .linux, .x86, .openbsd, "" },
        .{ "x86_64-dragonfly", .linux, .x86_64, .dragonfly, "" },
        .{ "x86_64-freestanding", .linux, .x86_64, .none, "" },
        .{ "x86_64-uefi", .windows, .x86_64, .uefi, "" },
        .{ "aarch64-ios", .macos, .aarch64, .usual, "#define TARGET_OS_IPHONE 1\n" },
        .{ "aarch64-macos", .macos, .aarch64, .usual, "#define __ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__ " },
        .{ "x86-windows-gnu", .windows, .x86, .usual, "" },
        .{ "wasm64-freestanding", .linux, .wasm64, .none, "" },
        .{ "bpfel-freestanding", .linux, .bpfel, .none, "" },
    }) |x| {
        const t = try testOf(a, x[0], null);
        const r = of(&t) orelse return error.TestUnexpectedResult;
        try testing.expect(r.os == x[1] and r.arch == x[2] and r.system == x[3]);
        var text: Text = .empty;
        try system(a, &text, &t);
        try testing.expect(std.mem.find(u8, text.items, x[4]) != null);
    }
    const small = try testOf(a, "avr-freestanding", "atmega328p");
    try testing.expect(of(&small).?.arch == .avr and noExceptions(&small, false) != null);
    var text: Text = .empty;
    try avr(a, &text, &small.cpu);
    for ([_][]const u8{ "#define __AVR_ATmega328P__ 1\n", "#define __AVR_ARCH__ 5\n", "#define __AVR_HAVE_MUL__ 1\n", "#define __AVR_2_BYTE_PC__ 1\n" }) |line| try testing.expect(std.mem.find(u8, text.items, line) != null);
}
