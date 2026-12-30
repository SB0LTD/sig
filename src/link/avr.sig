//! AVR for the linker (Elf2.sig): what its relocations write, and the memory of its devices.
//!
//! The processor has one address space for programs and one for data. In a file the addresses of
//! data stand behind those of programs, from `ram` on.

const std = @import("std");
const R = std.elf.R_AVR;

/// Where the addresses of data begin in a file.
pub const ram = 0x80_0000;
/// Code this far away has no address of 16 bits, which count words.
pub const near = 0x2_0000;

pub const Error = error{ RelocationOverflow, RelocationMisaligned, UnimplementedRelocation };

/// Bytes of the field that a relocation changes; null: not known here. 0: there is nothing to do.
pub fn size(kind: R) ?u8 {
    return switch (kind) {
        // Nothing here moves code that is finished, so that the distances of `DIFF` stay as they are.
        .NONE, .DIFF8, .DIFF16, .DIFF32 => 0,
        .@"8", .@"8_LO8", .@"8_HI8", .@"8_HLO8" => 1,
        .@"32", .@"32_PCREL", .CALL => 4,
        // The short forms of processors with 16 registers.
        .LDS_STS_16, _ => null,
        else => 2,
    };
}
/// Whether the field is an address in words that a register or a variable of 16 bits keeps: code
/// from `near` on needs a jump that is not as far.
pub fn isPointer(kind: R) bool {
    return switch (kind) {
        .@"16_PM", .LO8_LDI_PM, .HI8_LDI_PM, .HH8_LDI_PM, .LO8_LDI_PM_NEG, .HI8_LDI_PM_NEG, .HH8_LDI_PM_NEG => true,
        .LO8_LDI_GS, .HI8_LDI_GS => true,
        else => false,
    };
}

/// Writes the address `val`, with its addend, into the field at `place`. `wraps`: the processor
/// has only 8 KB for programs, and relative jumps go around.
pub fn apply(kind: R, val: i64, place: i64, wraps: bool, dest: []u8) Error!void {
    switch (kind) {
        .NONE, .DIFF8, .DIFF16, .DIFF32 => {},
        .@"32" => std.mem.writeInt(u32, dest[0..4], @truncate(@as(u64, @bitCast(val))), .little),
        .@"32_PCREL" => std.mem.writeInt(u32, dest[0..4], @truncate(@as(u64, @bitCast(val - place))), .little),
        // Without `ram`, and without the number of the 64 KB of program memory.
        .@"16" => std.mem.writeInt(u16, dest[0..2], @truncate(@as(u64, @bitCast(val))), .little),
        .@"16_PM" => std.mem.writeInt(u16, dest[0..2], std.math.cast(u16, try half(val)) orelse return error.RelocationOverflow, .little),
        .@"8" => {
            if (val < -128 or val > 255) return error.RelocationOverflow;
            dest[0] = byte(val, 0);
        },
        .@"8_LO8" => dest[0] = byte(val, 0),
        .@"8_HI8" => dest[0] = byte(val, 8),
        .@"8_HLO8" => dest[0] = byte(val, 16),

        .@"7_PCREL" => {
            const words = try half(val - place - 2);
            if (words < -64 or words > 63) return error.RelocationOverflow;
            merge(dest, 0x3f8, @as(u16, @as(u7, @bitCast(@as(i7, @intCast(words))))) << 3);
        },
        .@"13_PCREL" => {
            var words = try half(val - place - 2);
            if (wraps) words = @as(i12, @truncate(words));
            if (words < -2048 or words > 2047) return error.RelocationOverflow;
            merge(dest, 0xfff, @as(u12, @bitCast(@as(i12, @intCast(words)))));
        },
        .CALL => {
            const words = std.math.cast(u22, try half(val)) orelse return error.RelocationOverflow;
            const upper: u16 = @intCast(words >> 16);
            merge(dest, 0x1f1, (upper & 1) | ((upper >> 1) << 4));
            std.mem.writeInt(u16, dest[2..4], @truncate(words), .little);
        },

        .LDI => {
            if (val < -128 or val > 255) return error.RelocationOverflow;
            ldi(dest, byte(val, 0));
        },
        .LO8_LDI => ldi(dest, byte(val, 0)),
        .HI8_LDI => ldi(dest, byte(val, 8)),
        .HH8_LDI => ldi(dest, byte(val, 16)),
        .MS8_LDI => ldi(dest, byte(val, 24)),
        .LO8_LDI_NEG => ldi(dest, byte(-val, 0)),
        .HI8_LDI_NEG => ldi(dest, byte(-val, 8)),
        .HH8_LDI_NEG => ldi(dest, byte(-val, 16)),
        .MS8_LDI_NEG => ldi(dest, byte(-val, 24)),
        .LO8_LDI_PM, .LO8_LDI_GS => ldi(dest, byte(try half(val), 0)),
        .HI8_LDI_PM, .HI8_LDI_GS => ldi(dest, byte(try half(val), 8)),
        .HH8_LDI_PM => ldi(dest, byte(try half(val), 16)),
        .LO8_LDI_PM_NEG => ldi(dest, byte(-try half(val), 0)),
        .HI8_LDI_PM_NEG => ldi(dest, byte(-try half(val), 8)),
        .HH8_LDI_PM_NEG => ldi(dest, byte(-try half(val), 16)),

        .@"6" => {
            const x: u16 = std.math.cast(u6, val) orelse return error.RelocationOverflow;
            merge(dest, 0x2c07, (x & 7) | ((x & 0x18) << 7) | ((x & 0x20) << 8));
        },
        .@"6_ADIW" => {
            const x: u16 = std.math.cast(u6, val) orelse return error.RelocationOverflow;
            merge(dest, 0xcf, (x & 0xf) | ((x & 0x30) << 2));
        },
        .PORT6 => {
            const x: u16 = std.math.cast(u6, val) orelse return error.RelocationOverflow;
            merge(dest, 0x60f, (x & 0xf) | ((x & 0x30) << 5));
        },
        .PORT5 => {
            const x: u16 = std.math.cast(u5, val) orelse return error.RelocationOverflow;
            merge(dest, 0xf8, x << 3);
        },
        .LDS_STS_16, _ => return error.UnimplementedRelocation,
    }
}
fn half(val: i64) error{RelocationMisaligned}!i64 {
    if (val & 1 != 0) return error.RelocationMisaligned;
    return val >> 1;
}
fn byte(val: i64, down: u6) u8 {
    return @truncate(@as(u64, @bitCast(val >> down)));
}
fn merge(dest: []u8, mask: u16, bits: u16) void {
    const old = std.mem.readInt(u16, dest[0..2], .little);
    std.mem.writeInt(u16, dest[0..2], (old & ~mask) | (bits & mask), .little);
}
fn ldi(dest: []u8, x: u8) void {
    merge(dest, 0xf0f, (x & 0xf) | (@as(u16, x >> 4) << 8));
}

/// `e_flags`: which processor the code is for. avr-ld and simulators want the right one.
pub fn flags(cpu: *const std.Target.Cpu) u32 {
    // By memory sizes, which the processor's features do not tell: the names do.
    const named = std.StaticStringMap(u32).initComptime(.{
        .{ "avrxmega1", 101 }, .{ "avrxmega2", 102 }, .{ "avrxmega3", 103 }, .{ "avrxmega4", 104 },
        .{ "avrxmega5", 105 }, .{ "avrxmega6", 106 }, .{ "avrxmega7", 107 },
    });
    if (named.get(cpu.model.name)) |n| return n;
    // Each contains what stands below it.
    const F = std.Target.avr.Feature;
    for ([_]struct { F, u32 }{
        .{ .avrtiny, 100 }, .{ .xmega, 106 }, .{ .xmega4, 104 }, .{ .xmega2, 102 },
        .{ .xmega3, 103 },  .{ .avr6, 6 },    .{ .avr51, 51 },   .{ .avr5, 5 },
        .{ .avr4, 4 },      .{ .avr35, 35 },  .{ .avr31, 31 },   .{ .avr3, 3 },
        .{ .avr25, 25 },    .{ .avr2, 2 },
    }) |x| if (std.Target.avr.featureSetHas(cpu.features, x[0])) return x[1];
    return 1;
}

pub const Memory = struct {
    /// The first address, and how many bytes.
    start: u16,
    size: u16,
};
/// The RAM of a device, from its data sheet; null: a device that is not in the list, or only the
/// name of a family.
pub fn memory(device: []const u8) ?Memory {
    var name = device;
    // Letters at the end that tell packages and revisions apart.
    while (true) {
        for (&devices) |*d| {
            var it = std.mem.splitScalar(u8, d.names, ' ');
            while (it.next()) |x| if (std.mem.eql(u8, x, name)) return d.memory;
        }
        const last = if (name.len > 6) name[name.len - 1] else return null;
        if (last != 'a' and last != 'b' and last != 'p') return null;
        name = name[0 .. name.len - 1];
    }
}
const devices = [_]struct { names: []const u8, memory: Memory }{
    // Registers and peripherals below 0x60.
    .{ .names = "attiny13", .memory = .{ .start = 0x60, .size = 64 } },
    .{ .names = "at90s2313 at90s2323 at90s2333 at90s2343 at90s4433 attiny22 attiny2313 attiny24 attiny25 attiny26 attiny261", .memory = .{ .start = 0x60, .size = 128 } },
    .{ .names = "at90s4414 at90s4434 attiny4313 attiny44 attiny45 attiny461 attiny43u", .memory = .{ .start = 0x60, .size = 256 } },
    .{ .names = "at90s8515 at90s8535 atmega8515 atmega8535 attiny84 attiny85 attiny861", .memory = .{ .start = 0x60, .size = 512 } },
    .{ .names = "atmega8 atmega16 atmega161 atmega163", .memory = .{ .start = 0x60, .size = 1024 } },
    .{ .names = "atmega32 atmega323", .memory = .{ .start = 0x60, .size = 2048 } },
    .{ .names = "atmega103", .memory = .{ .start = 0x60, .size = 4000 } },
    // Below 0x100.
    .{ .names = "attiny48 attiny441 at90pwm81", .memory = .{ .start = 0x100, .size = 256 } },
    .{ .names = "attiny87 attiny88 attiny167 attiny828 attiny841 atmega48 atmega8u2 atmega16u2 atmega8hva atmega16hva at90usb82 at90usb162 at90pwm1 at90pwm2 at90pwm3", .memory = .{ .start = 0x100, .size = 512 } },
    .{ .names = "attiny1634 atmega88 atmega168 atmega162 atmega164 atmega165 atmega169 atmega32u2 atmega16hvb atmega16hvbrev atmega16m1 at90pwm161 at90pwm216 at90pwm316", .memory = .{ .start = 0x100, .size = 1024 } },
    .{ .names = "atmega16u4", .memory = .{ .start = 0x100, .size = 1280 } },
    .{ .names = "atmega328 atmega324 atmega325 atmega3250 atmega329 atmega3290 atmega32hvb atmega32hvbrev atmega32m1 atmega32c1 atmega406 at90can32", .memory = .{ .start = 0x100, .size = 2048 } },
    .{ .names = "atmega32u4", .memory = .{ .start = 0x100, .size = 2560 } },
    .{ .names = "atmega64 atmega128 atmega644 atmega645 atmega6450 atmega649 atmega6490 atmega64m1 atmega64c1 at90can64 at90can128 at90usb646 at90usb647 at90scr100", .memory = .{ .start = 0x100, .size = 4096 } },
    .{ .names = "at90usb1286 at90usb1287", .memory = .{ .start = 0x100, .size = 8192 } },
    .{ .names = "atmega1284", .memory = .{ .start = 0x100, .size = 16384 } },
    // Below 0x200.
    .{ .names = "atmega640 atmega1280 atmega1281 atmega2560 atmega2561 atmega64rfr2 atmega644rfr2", .memory = .{ .start = 0x200, .size = 8192 } },
    .{ .names = "atmega128rfa1 atmega128rfr2 atmega1284rfr2", .memory = .{ .start = 0x200, .size = 16384 } },
    .{ .names = "atmega256rfr2 atmega2564rfr2", .memory = .{ .start = 0x200, .size = 32768 } },
    // Ends at 0x3fff.
    .{ .names = "attiny202 attiny204 attiny212 attiny214", .memory = .{ .start = 0x3f80, .size = 128 } },
    .{ .names = "attiny402 attiny404 attiny406 attiny412 attiny414 attiny416 attiny417", .memory = .{ .start = 0x3f00, .size = 256 } },
    .{ .names = "attiny804 attiny806 attiny807 attiny814 attiny816 attiny817", .memory = .{ .start = 0x3e00, .size = 512 } },
    .{ .names = "attiny1604 attiny1606 attiny1607 atmega808 atmega809", .memory = .{ .start = 0x3c00, .size = 1024 } },
    .{ .names = "attiny1614 attiny1616 attiny1617 attiny1624 attiny1626 attiny1627 attiny3216 attiny3217 atmega1608 atmega1609", .memory = .{ .start = 0x3800, .size = 2048 } },
    .{ .names = "attiny3224 attiny3226 attiny3227", .memory = .{ .start = 0x3400, .size = 3072 } },
    .{ .names = "atmega3208 atmega3209", .memory = .{ .start = 0x3000, .size = 4096 } },
    .{ .names = "atmega4808 atmega4809", .memory = .{ .start = 0x2800, .size = 6144 } },
    // Ends at 0x7fff.
    .{ .names = "avr16dd20 avr16dd28 avr16dd32 avr16du14 avr16du20 avr16du28 avr16du32 avr16ea28 avr16ea32 avr16ea48 avr16eb14 avr16eb20 avr16eb28 avr16eb32", .memory = .{ .start = 0x7800, .size = 2048 } },
    .{ .names = "avr32da28 avr32da32 avr32da48 avr32db28 avr32db32 avr32db48 avr32dd14 avr32dd20 avr32dd28 avr32dd32 avr32du14 avr32du20 avr32du28 avr32du32 avr32ea28 avr32ea32 avr32ea48", .memory = .{ .start = 0x7000, .size = 4096 } },
    .{ .names = "avr64ea28 avr64ea32 avr64ea48", .memory = .{ .start = 0x6800, .size = 6144 } },
    .{ .names = "avr64da28 avr64da32 avr64da48 avr64da64 avr64db28 avr64db32 avr64db48 avr64db64 avr64dd14 avr64dd20 avr64dd28 avr64dd32 avr64du28 avr64du32", .memory = .{ .start = 0x6000, .size = 8192 } },
    .{ .names = "avr128da28 avr128da32 avr128da48 avr128da64 avr128db28 avr128db32 avr128db48 avr128db64", .memory = .{ .start = 0x4000, .size = 16384 } },
};

/// Of a finished program.
pub const Section = struct {
    name: []const u8,
    kind: enum { code, data, zero, debug },
    addr: u32 = 0,
    /// Where a programmer writes it.
    load: u32 = 0,
    /// Nothing for `.zero`.
    bytes: []u8,
    size: u32,
};
pub const Symbol = struct {
    name: []const u8,
    value: u32,
    size: u32 = 0,
    code: bool = false,
    global: bool = false,
    /// From 1; 0: absolute.
    section: u16 = 0,

    pub fn before(_: void, a: Symbol, b: Symbol) bool {
        if (a.global != b.global) return b.global;
        return a.value < b.value;
    }
};
pub const Program = struct {
    sections: []const Section,
    /// Those for others last.
    symbols: []const Symbol,
    entry: u32,
    flags: u32,
};
/// The file of a program, for the caller to free. The computer it runs on stores numbers with the
/// lowest byte first.
pub fn writeFile(gpa: std.mem.Allocator, p: Program) std.mem.Allocator.Error![]u8 {
    const E = std.elf.Elf32;
    var strings: std.ArrayList(u8) = .empty;
    defer strings.deinit(gpa);
    try strings.append(gpa, 0);
    var headers: std.ArrayList(E.Phdr) = .empty;
    defer headers.deinit(gpa);
    // Nothing, theirs, the symbols, the strings.
    const shdrs = try gpa.alloc(E.Shdr, p.sections.len + 3);
    defer gpa.free(shdrs);
    @memset(std.mem.sliceAsBytes(shdrs), 0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var nloads: usize = 0;
    for (p.sections) |*x| {
        if (x.kind != .debug and x.size != 0) nloads += 1;
    }
    try out.appendNTimes(gpa, 0, @sizeOf(E.Ehdr) + nloads * @sizeOf(E.Phdr));

    for (p.sections, shdrs[1..][0..p.sections.len]) |*x, *h| {
        const at: u32 = @intCast(out.items.len);
        try out.appendSlice(gpa, x.bytes);
        h.* = .{
            .name = try string(gpa, &strings, x.name),
            .type = if (x.kind == .zero) .NOBITS else .PROGBITS,
            .flags = .{ .shf = .{
                .ALLOC = x.kind != .debug,
                .EXECINSTR = x.kind == .code,
                .WRITE = x.kind == .data or x.kind == .zero,
            } },
            .addr = x.addr,
            .offset = at,
            .size = x.size,
            .link = 0,
            .info = 0,
            .addralign = if (x.kind == .code) 2 else 1,
            .entsize = 0,
        };
        if (x.kind == .debug or x.size == 0) continue;
        try headers.append(gpa, .{
            .type = .LOAD,
            .offset = at,
            .vaddr = x.addr,
            .paddr = x.load,
            .filesz = @intCast(x.bytes.len),
            .memsz = x.size,
            .flags = .{ .R = true, .W = x.kind != .code, .X = x.kind == .code },
            .@"align" = 1,
        });
    }

    try out.appendNTimes(gpa, 0, std.mem.alignForward(usize, out.items.len, 4) - out.items.len);
    const symbols_at: u32 = @intCast(out.items.len);
    try out.appendNTimes(gpa, 0, @sizeOf(E.Sym));
    var locals: u32 = 1;
    for (p.symbols) |*x| {
        if (!x.global) locals += 1;
        const sym: E.Sym = .{
            .name = try string(gpa, &strings, x.name),
            .value = x.value,
            .size = x.size,
            .info = .{ .type = if (x.section == 0) .NOTYPE else if (x.code) .FUNC else .OBJECT, .bind = if (x.global) .GLOBAL else .LOCAL },
            .other = .{ .visibility = .DEFAULT },
            .shndx = if (x.section == 0) std.elf.SHN_ABS else x.section,
        };
        try out.appendSlice(gpa, std.mem.asBytes(&sym));
    }
    const names: [2]u32 = .{ try string(gpa, &strings, ".symtab"), try string(gpa, &strings, ".strtab") };
    const strings_at: u32 = @intCast(out.items.len);
    try out.appendSlice(gpa, strings.items);
    for (shdrs[shdrs.len - 2 ..], names, [_]std.elf.SHT{ .SYMTAB, .STRTAB }, 0..) |*h, name, kind, k| h.* = .{
        .name = name,
        .type = kind,
        .flags = .{ .shf = .{} },
        .addr = 0,
        .offset = if (k == 0) symbols_at else strings_at,
        .size = if (k == 0) strings_at - symbols_at else @intCast(strings.items.len),
        .link = if (k == 0) @intCast(shdrs.len - 1) else 0,
        .info = if (k == 0) locals else 0,
        .addralign = if (k == 0) 4 else 1,
        .entsize = if (k == 0) @sizeOf(E.Sym) else 0,
    };
    try out.appendNTimes(gpa, 0, std.mem.alignForward(usize, out.items.len, 4) - out.items.len);
    const shdrs_at: u32 = @intCast(out.items.len);
    try out.appendSlice(gpa, std.mem.sliceAsBytes(shdrs));

    const ehdr: E.Ehdr = .{
        .ident = .{
            .class = .@"32",
            .data = .@"2LSB",
            .version = 1,
            .osabi = .NONE,
            .abiversion = 0,
        },
        .type = .EXEC,
        .machine = .AVR,
        .version = 1,
        .entry = p.entry,
        .phoff = @sizeOf(E.Ehdr),
        .shoff = shdrs_at,
        .flags = .{ .int = p.flags },
        .ehsize = @sizeOf(E.Ehdr),
        .phentsize = @sizeOf(E.Phdr),
        .phnum = @intCast(headers.items.len),
        .shentsize = @sizeOf(E.Shdr),
        .shnum = @intCast(shdrs.len),
        .shstrndx = @intCast(shdrs.len - 1),
    };
    @memcpy(out.items[0..@sizeOf(E.Ehdr)], std.mem.asBytes(&ehdr));
    const phdrs = std.mem.sliceAsBytes(headers.items);
    @memcpy(out.items[@sizeOf(E.Ehdr)..][0..phdrs.len], phdrs);
    return out.toOwnedSlice(gpa);
}
fn string(gpa: std.mem.Allocator, strings: *std.ArrayList(u8), x: []const u8) std.mem.Allocator.Error!u32 {
    const at: u32 = @intCast(strings.items.len);
    try strings.appendSlice(gpa, x);
    try strings.append(gpa, 0);
    return at;
}

test "AVR: relocations" {
    const S = struct {
        fn one(kind: R, val: i64, place: i64, code: u32) !u32 {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, code, .little);
            try apply(kind, val, place, false, &b);
            return std.mem.readInt(u32, &b, .little);
        }
    };
    const eq = std.testing.expectEqual;
    // ldi r24, ...
    try eq(@as(u32, 0xe18f), try S.one(.LO8_LDI, 0x80_021f, 0, 0xe080));
    try eq(@as(u32, 0xe082), try S.one(.HI8_LDI, 0x80_021f, 0, 0xe080));
    try eq(@as(u32, 0xe88d), try S.one(.LO8_LDI_PM, 0x11a, 0, 0xe080));
    // call 0x2468a, rcall and brne back to 0x100
    try eq(@as(u32, 0x2345_940f), try S.one(.CALL, 0x2468a, 0, 0x940e));
    try eq(@as(u32, 0xdffe), try S.one(.@"13_PCREL", 0x100, 0x102, 0xd000));
    try eq(@as(u32, 0xf7f1), try S.one(.@"7_PCREL", 0x100, 0x102, 0xf401));
    // ldd r24, Y+63; adiw r24, 63
    try eq(@as(u32, 0xad8f), try S.one(.@"6", 63, 0, 0x8188 & ~@as(u32, 0x2c07)));
    try eq(@as(u32, 0x96cf), try S.one(.@"6_ADIW", 63, 0, 0x9600));
    try std.testing.expectError(error.RelocationOverflow, S.one(.@"7_PCREL", 0x200, 0x100, 0));
    try std.testing.expectError(error.RelocationMisaligned, S.one(.CALL, 0x201, 0x100, 0));
    // 8 KB around.
    var b: [2]u8 = .{ 0, 0xc0 };
    try apply(.@"13_PCREL", 0, 0x1ffe, true, &b);
    try eq([2]u8{ 0, 0xc0 }, b);
}
test "AVR: devices" {
    try std.testing.expectEqual(@as(?Memory, .{ .start = 0x100, .size = 2048 }), memory("atmega328p"));
    try std.testing.expectEqual(@as(?Memory, .{ .start = 0x100, .size = 1024 }), memory("atmega164pa"));
    try std.testing.expectEqual(@as(?Memory, null), memory("avr5"));
}
test "AVR: file" {
    const gpa = std.testing.allocator;
    var code: [2]u8 = .{ 0xff, 0xcf };
    const file = try writeFile(gpa, .{
        .sections = &.{
            .{ .name = ".text", .kind = .code, .bytes = &code, .size = 2 },
            .{ .name = ".bss", .kind = .zero, .addr = ram + 0x100, .load = ram + 0x100, .bytes = &.{}, .size = 5 },
        },
        .symbols = &.{.{ .name = "f", .value = 0, .size = 2, .code = true, .section = 1, .global = true }},
        .entry = 0,
        .flags = 5,
    });
    defer gpa.free(file);
    const ehdr = std.mem.bytesToValue(std.elf.Elf32.Ehdr, file[0..@sizeOf(std.elf.Elf32.Ehdr)]);
    try std.testing.expectEqual(std.elf.EM.AVR, ehdr.machine);
    try std.testing.expectEqual(@as(u16, 2), ehdr.phnum);
    try std.testing.expectEqual(@as(usize, ehdr.shoff + 5 * 40), file.len);
}
