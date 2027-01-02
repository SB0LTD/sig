//! BPF for the linker (Elf2.sig): the files that a program ends up in. Elf2 collects functions and
//! data (`bpfPieces`), this makes a file of them: for Solana's versions 0 to 2 (`program`) or for
//! Linux (`object`). A program of version 3 is written by Elf2 itself.
//! Nothing here knows the compiler, so that it can be tested alone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const elf = std.elf;

pub const Error = Allocator.Error;

/// Which of Solana's processors that is, or null: their names are those of -mcpu.
pub fn solanaVersion(target: *const std.Target) ?u2 {
    if (target.os.tag != .solana or target.cpu.arch != .bpfel) return null;
    for ([_][]const u8{ "sbpfv0", "sbpfv1", "sbpfv2", "sbpfv3" }, 0..) |name, v| {
        if (std.mem.eql(u8, target.cpu.model.name, name)) return @intCast(v);
    }
    return null;
}
/// Which of the kernel's, or null.
pub fn kernelVersion(target: *const std.Target) ?u3 {
    if (target.os.tag == .solana or !target.cpu.arch.isBpf()) return null;
    for ([_][]const u8{ "v1", "v2", "v3", "v4" }, 1..) |name, v| {
        if (std.mem.eql(u8, target.cpu.model.name, name)) return @intCast(v);
    }
    return null;
}
/// `e_flags` of a file for `target`.
pub fn flags(target: *const std.Target) u32 {
    return if (target.os.tag != .solana) 0 else solanaVersion(target) orelse 3;
}
/// Solana's functions of the system have names of this kind; everything else is a function of the
/// program.
pub fn isSyscall(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "sol_") or std.mem.eql(u8, name, "abort");
}
/// The number such a function is called by: MurmurHash3 (32 bits, seed 0) of its name.
pub fn syscallNumber(name: []const u8) u32 {
    var h: u32 = 0;
    var rest = name;
    while (rest.len >= 4) : (rest = rest[4..]) {
        h ^= mix(std.mem.readInt(u32, rest[0..4], .little));
        h = std.math.rotl(u32, h, 13) *% 5 +% 0xe654_6b64;
    }
    var last: u32 = 0;
    for (rest, 0..) |c, k| last |= @as(u32, c) << @intCast(8 * k);
    h ^= mix(last);
    h ^= @intCast(name.len);
    h = (h ^ (h >> 16)) *% 0x85eb_ca6b;
    h = (h ^ (h >> 13)) *% 0xc2b2_ae35;
    return h ^ (h >> 16);
}
fn mix(x: u32) u32 {
    return std.math.rotl(u32, x *% 0xcc9e_2d51, 15) *% 0x1b87_3593;
}

/// The other relocations, which `std.elf.R_BPF` does not name.
pub const abs32: elf.R_BPF = @fromBackingInt(3);
/// 32 bits that whoever loads the program leaves alone.
pub const nodyld32: elf.R_BPF = @fromBackingInt(4);

/// The addend that stands in the place itself: files for BPF have relocations of the form `Rel`.
/// Null when the place is not inside of `bytes`, or for a kind that is not known.
pub fn implicitAddend(kind: elf.R_BPF, bytes: []const u8, at: u64, endian: std.lang.Endian) ?i64 {
    if (at > bytes.len) return null;
    const b = bytes[@intCast(at)..];
    switch (kind) {
        .NONE => return 0,
        .@"64_64" => {
            if (b.len < 16) return null;
            const lo: u64 = std.mem.readInt(u32, b[4..8], endian);
            const hi: u64 = std.mem.readInt(u32, b[12..16], endian);
            return @bitCast(lo | (hi << 32));
        },
        .@"64_ABS64" => return if (b.len < 8) null else std.mem.readInt(i64, b[0..8], endian),
        // The instruction it goes to, counted from the one behind it.
        .@"64_32" => return if (b.len < 8) null else 8 * (@as(i64, std.mem.readInt(i32, b[4..8], endian)) + 1),
        _ => {
            if (kind != abs32 and kind != nodyld32) return null;
            return if (b.len < 4) null else std.mem.readInt(u32, b[0..4], endian);
        },
    }
}
/// The other way. False: it does not fit.
pub fn putImplicitAddend(kind: elf.R_BPF, b: []u8, addend: i64, endian: std.lang.Endian) bool {
    const x: u64 = @bitCast(addend);
    switch (kind) {
        .NONE => {},
        .@"64_64" => {
            if (b.len < 16) return false;
            std.mem.writeInt(u32, b[4..8], @truncate(x), endian);
            std.mem.writeInt(u32, b[12..16], @truncate(x >> 32), endian);
        },
        .@"64_ABS64" => {
            if (b.len < 8) return false;
            std.mem.writeInt(u64, b[0..8], x, endian);
        },
        .@"64_32" => {
            if (b.len < 8 or @mod(addend, 8) != 0) return false;
            const n = std.math.cast(i32, @divExact(addend, 8) - 1) orelse return false;
            std.mem.writeInt(i32, b[4..8], n, endian);
        },
        _ => {
            if (b.len < 4 or (kind != abs32 and kind != nodyld32)) return false;
            std.mem.writeInt(u32, b[0..4], std.math.cast(u32, addend) orelse return false, endian);
        },
    }
    return true;
}

/// Bytes of a file that grows.
const Out = struct {
    list: std.ArrayList(u8) = .empty,
    gpa: Allocator,
    endian: std.lang.Endian,

    fn deinit(o: *Out) void {
        o.list.deinit(o.gpa);
    }
    fn at(o: *const Out) u64 {
        return o.list.items.len;
    }
    fn pad(o: *Out, alignment: u64) Error!void {
        const to = std.mem.alignForward(u64, o.at(), @max(alignment, 1));
        try o.list.appendNTimes(o.gpa, 0, @intCast(to - o.at()));
    }
    fn bytes(o: *Out, b: []const u8) Error!void {
        try o.list.appendSlice(o.gpa, b);
    }
    fn int(o: *Out, comptime T: type, x: T) Error!void {
        var b: [@divExact(@typeInfo(T).int.bits, 8)]u8 = undefined;
        std.mem.writeInt(T, &b, x, o.endian);
        try o.bytes(&b);
    }
    fn header(o: *Out, x: struct { type: u16, flags: u32, entry: u64, phoff: u64, shoff: u64, phnum: u16, shnum: u16 }) void {
        var b: [64]u8 = @splat(0);
        b[0..4].* = "\x7fELF".*;
        b[4] = 2; // 64 bits
        b[5] = if (o.endian == .little) 1 else 2;
        b[6] = 1;
        const e = o.endian;
        std.mem.writeInt(u16, b[16..18], x.type, e);
        std.mem.writeInt(u16, b[18..20], 247, e); // EM_BPF
        std.mem.writeInt(u32, b[20..24], 1, e);
        std.mem.writeInt(u64, b[24..32], x.entry, e);
        std.mem.writeInt(u64, b[32..40], x.phoff, e);
        std.mem.writeInt(u64, b[40..48], x.shoff, e);
        std.mem.writeInt(u32, b[48..52], x.flags, e);
        std.mem.writeInt(u16, b[52..54], 64, e);
        std.mem.writeInt(u16, b[54..56], if (x.phnum == 0) 0 else 56, e);
        std.mem.writeInt(u16, b[56..58], x.phnum, e);
        std.mem.writeInt(u16, b[58..60], 64, e);
        std.mem.writeInt(u16, b[60..62], x.shnum, e);
        // The table of names is the last section.
        std.mem.writeInt(u16, b[62..64], x.shnum - 1, e);
        @memcpy(o.list.items[0..64], &b);
    }
    const Section = struct { name: []const u8, type: u32, flags: u64 = 0, addr: u64 = 0, at: u64 = 0, size: u64 = 0, link: u32 = 0, info: u32 = 0, @"align": u64 = 1, entry: u64 = 0 };
    /// `.shstrtab` and the table of `sections`, with an empty one before and that one behind them.
    fn sections(o: *Out, list: []const Section) Error!u64 {
        const names_at = o.at();
        try o.bytes("\x00");
        for (list) |s| {
            try o.bytes(s.name);
            try o.bytes("\x00");
        }
        const own: u32 = @intCast(o.at() - names_at);
        try o.bytes(".shstrtab\x00");
        const names_len = o.at() - names_at;
        try o.pad(8);
        const table = o.at();
        try o.list.appendNTimes(o.gpa, 0, 64);
        var name: u32 = 1;
        for (list) |s| {
            try o.sectionHeader(name, s);
            name += @intCast(s.name.len + 1);
        }
        try o.sectionHeader(own, .{ .name = "", .type = 3, .at = names_at, .size = names_len });
        return table;
    }
    fn sectionHeader(o: *Out, name: u32, s: Section) Error!void {
        try o.int(u32, name);
        try o.int(u32, s.type);
        for ([_]u64{ s.flags, s.addr, s.at, s.size }) |x| try o.int(u64, x);
        try o.int(u32, s.link);
        try o.int(u32, s.info);
        try o.int(u64, s.@"align");
        try o.int(u64, s.entry);
    }
    fn symbol(o: *Out, name: u32, info: u8, section: u16, value: u64, size: u64) Error!void {
        try o.int(u32, name);
        try o.bytes(&.{ info, 0 });
        try o.int(u16, section);
        try o.int(u64, value);
        try o.int(u64, size);
    }
};

/// A program for Solana's versions 0 to 2. Its addresses are those in the file, `base` further.
pub const Program = struct {
    version: u2,
    /// Placed by `layout`; every address in it is final.
    text: []const u8,
    rodata: []const u8,
    /// Into `text`.
    entry: u64,
    syscalls: []const Syscall,

    pub const base = 1 << 32;
    /// A call in `text` of the system's function `name`.
    pub const Syscall = struct { at: u64, name: []const u8 };
    const headers = 4;
    pub const text_at = 64 + headers * 56;
};
/// Where the constants begin in the file.
pub fn rodataAt(text_len: u64, alignment: u64) u64 {
    return std.mem.alignForward(u64, Program.text_at + text_len, @max(alignment, 8));
}

/// The file, for the caller to free. Its sections stand in the order of their places and carry the
/// addresses the loader asks for; what the loader completes is the number of every function of the
/// system, by its name in `.dynsym`.
pub fn program(gpa: Allocator, x: Program, rodata_at: u64) Error![]u8 {
    var o: Out = .{ .gpa = gpa, .endian = .little };
    errdefer o.deinit();
    try o.list.appendNTimes(gpa, 0, Program.text_at);
    try o.bytes(x.text);
    // A call that the loader completes has no number yet, and no register says what it is.
    for (x.syscalls) |s| o.list.items[@intCast(Program.text_at + s.at)..][0..8].* = .{ 0x85, 0, 0, 0, 0xff, 0xff, 0xff, 0xff };
    if (x.rodata.len != 0) {
        try o.list.appendNTimes(gpa, 0, @intCast(rodata_at - o.at()));
        try o.bytes(x.rodata);
    }
    const loaded_end = o.at();

    var sections: [6]Out.Section = undefined;
    var n: usize = 0;
    const alloc = elf.SHF_ALLOC;
    sections[n] = .{ .name = ".text", .type = 1, .flags = alloc | elf.SHF_EXECINSTR, .addr = Program.text_at, .at = Program.text_at, .size = x.text.len, .@"align" = 8 };
    n += 1;
    if (x.rodata.len != 0) {
        sections[n] = .{ .name = ".rodata", .type = 1, .flags = alloc, .addr = rodata_at, .at = rodata_at, .size = x.rodata.len, .@"align" = 8 };
        n += 1;
    }

    var dynamic: ?Out.Section = null;
    if (x.syscalls.len != 0) {
        // Each name once.
        var numbers: std.array_hash_map.String(void) = .empty;
        defer numbers.deinit(gpa);
        for (x.syscalls) |s| try numbers.put(gpa, s.name, {});
        var names_len: u64 = 1;
        for (numbers.keys()) |name| names_len += name.len + 1;

        try o.pad(8);
        const dynamic_at = o.at();
        const dynamic_len = 7 * 16;
        const dynsym_at = dynamic_at + dynamic_len;
        const dynsym_len: u64 = 24 * (1 + @as(u64, numbers.count()));
        const dynstr_at = dynsym_at + dynsym_len;
        const rel_at = std.mem.alignForward(u64, dynstr_at + names_len, 8);
        const rel_len: u64 = 16 * @as(u64, x.syscalls.len);
        for ([7][2]u64{
            .{ 17, rel_at }, // DT_REL
            .{ 18, rel_len }, // DT_RELSZ
            .{ 19, 16 }, // DT_RELENT
            .{ 6, dynsym_at }, // DT_SYMTAB
            .{ 11, 24 }, // DT_SYMENT
            .{ 5, dynstr_at }, // DT_STRTAB
            .{ 0, 0 },
        }) |d| for (d) |w| try o.int(u64, w);
        const link: u32 = @intCast(n + 1);
        dynamic = .{ .name = ".dynamic", .type = 6, .flags = alloc, .addr = dynamic_at, .at = dynamic_at, .size = dynamic_len, .link = link + 2, .@"align" = 8, .entry = 16 };
        sections[n] = dynamic.?;
        n += 1;

        try o.symbol(0, 0, 0, 0, 0);
        var name_at: u32 = 1;
        for (numbers.keys()) |name| {
            try o.symbol(name_at, 0x10, 0, 0, 0); // global, undefined
            name_at += @intCast(name.len + 1);
        }
        sections[n] = .{ .name = ".dynsym", .type = 11, .flags = alloc, .addr = dynsym_at, .at = dynsym_at, .size = dynsym_len, .link = link + 2, .info = 1, .@"align" = 8, .entry = 24 };
        n += 1;
        try o.bytes("\x00");
        for (numbers.keys()) |name| {
            try o.bytes(name);
            try o.bytes("\x00");
        }
        sections[n] = .{ .name = ".dynstr", .type = 3, .flags = alloc, .addr = dynstr_at, .at = dynstr_at, .size = names_len };
        n += 1;
        try o.pad(8);
        for (x.syscalls) |s| {
            try o.int(u64, Program.text_at + s.at);
            try o.int(u64, (@as(u64, numbers.getIndex(s.name).? + 1) << 32) | 10); // R_BPF_64_32
        }
        sections[n] = .{ .name = ".rel.dyn", .type = 9, .flags = alloc, .addr = rel_at, .at = rel_at, .size = rel_len, .link = link + 1, .@"align" = 8, .entry = 16 };
        n += 1;
    }
    const dynamic_end = o.at();
    const table = try o.sections(sections[0..n]);

    var phnum: u16 = 0;
    const Segment = struct { type: u32, flags: u32, from: u64, to: u64 };
    for ([_]?Segment{
        .{ .type = 1, .flags = 5, .from = Program.text_at, .to = Program.text_at + x.text.len },
        if (x.rodata.len != 0) .{ .type = 1, .flags = 4, .from = rodata_at, .to = loaded_end } else null,
        if (dynamic) |d| .{ .type = 1, .flags = 4, .from = d.at, .to = dynamic_end } else null,
        if (dynamic) |d| .{ .type = 2, .flags = 4, .from = d.at, .to = d.at + d.size } else null,
    }) |maybe| if (maybe) |s| {
        const h = o.list.items[64 + 56 * @as(usize, phnum) ..][0..56];
        std.mem.writeInt(u32, h[0..4], s.type, .little);
        std.mem.writeInt(u32, h[4..8], s.flags, .little);
        for ([_]u64{ s.from, s.from, s.from, s.to - s.from, s.to - s.from, 8 }, 0..) |w, k|
            std.mem.writeInt(u64, h[8 + 8 * k ..][0..8], w, .little);
        phnum += 1;
    };
    o.header(.{ .type = 3, .flags = x.version, .entry = Program.text_at + x.entry, .phoff = 64, .shoff = table, .phnum = phnum, .shnum = @intCast(n + 2) });
    return o.list.toOwnedSlice(gpa);
}

/// An object file for Linux: what libbpf and the like load.
pub const Object = struct {
    endian: std.lang.Endian,
    sections: []const Section,
    /// The local ones first; the places of the others are for `Reloc.symbol`, too.
    symbols: []const Symbol,
    relocs: []const Reloc,
    btf: []const u8,
    btf_ext: []const u8,

    pub const Section = struct {
        name: []const u8,
        code: bool,
        write: bool,
        alignment: u64,
        bytes: []const u8,
    };
    pub const Symbol = struct {
        name: []const u8,
        /// Of `sections`; null: somebody else has it.
        section: ?u16,
        value: u64 = 0,
        size: u64 = 0,
        /// `section`: the section itself; it has no name.
        kind: enum(u4) { none = 0, data = 1, code = 2, section = 3 } = .none,
        bind: enum(u4) { local = 0, global = 1, weak = 2 },
    };
    /// Its addend is in the section's bytes.
    pub const Reloc = struct { section: u16, at: u64, symbol: u32, kind: elf.R_BPF };
};
/// The file, for the caller to free.
pub fn object(gpa: Allocator, x: Object) Error![]u8 {
    var o: Out = .{ .gpa = gpa, .endian = x.endian };
    errdefer o.deinit();
    try o.list.appendNTimes(gpa, 0, 64);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: std.ArrayList(Out.Section) = .empty;
    for (x.sections) |s| {
        const zero = !s.code and s.write and std.mem.startsWith(u8, s.name, ".bss");
        if (!zero) try o.pad(s.alignment);
        try list.append(arena, .{
            .name = s.name,
            .type = if (zero) 8 else 1,
            .flags = @as(u64, elf.SHF_ALLOC) | (if (s.code) @as(u64, elf.SHF_EXECINSTR) else 0) | (if (s.write) @as(u64, elf.SHF_WRITE) else 0),
            .at = o.at(),
            .size = s.bytes.len,
            .@"align" = @max(s.alignment, 1),
        });
        if (!zero) try o.bytes(s.bytes);
    }
    var tables: u32 = 0;
    for (0..x.sections.len) |k| for (x.relocs) |r| if (r.section == k) {
        tables += 1;
        break;
    };
    const more = @as(u32, @intFromBool(x.btf.len != 0)) + @intFromBool(x.btf_ext.len != 0);
    const symtab: u32 = @intCast(1 + x.sections.len + tables + more);
    for (x.sections, 0..) |s, k| {
        try o.pad(8);
        const at = o.at();
        for (x.relocs) |r| if (r.section == k) {
            try o.int(u64, r.at);
            // The empty symbol is before all others.
            try o.int(u64, (@as(u64, r.symbol + 1) << 32) | @backingInt(r.kind));
        };
        if (o.at() == at) continue;
        try list.append(arena, .{
            .name = try std.mem.concat(arena, u8, &.{ ".rel", s.name }),
            .type = 9,
            .at = at,
            .size = o.at() - at,
            .link = symtab,
            .info = @intCast(k + 1),
            .@"align" = 8,
            .entry = 16,
        });
    }
    for ([_][]const u8{ ".BTF", ".BTF.ext" }, [_][]const u8{ x.btf, x.btf_ext }) |name, b| if (b.len != 0) {
        try o.pad(4);
        try list.append(arena, .{ .name = name, .type = 1, .at = o.at(), .size = b.len, .@"align" = 4 });
        try o.bytes(b);
    };
    try o.pad(8);
    const symbols_at = o.at();
    try o.symbol(0, 0, 0, 0, 0);
    var name: u32 = 1;
    var locals: u32 = 1;
    for (x.symbols) |s| {
        try o.symbol(name, (@as(u8, @backingInt(s.bind)) << 4) | @backingInt(s.kind), if (s.section) |k| k + 1 else 0, s.value, s.size);
        name += @intCast(s.name.len + 1);
        if (s.bind == .local) locals += 1;
    }
    try list.append(arena, .{ .name = ".symtab", .type = 2, .at = symbols_at, .size = o.at() - symbols_at, .link = symtab + 1, .info = locals, .@"align" = 8, .entry = 24 });
    const names_at = o.at();
    try o.bytes("\x00");
    for (x.symbols) |s| {
        try o.bytes(s.name);
        try o.bytes("\x00");
    }
    try list.append(arena, .{ .name = ".strtab", .type = 3, .at = names_at, .size = o.at() - names_at });
    const table = try o.sections(list.items);
    o.header(.{ .type = 1, .flags = 0, .entry = 0, .phoff = 0, .shoff = table, .phnum = 0, .shnum = @intCast(list.items.len + 2) });
    return o.list.toOwnedSlice(gpa);
}

test syscallNumber {
    try std.testing.expectEqual(0x207559bd, syscallNumber("sol_log_"));
    try std.testing.expectEqual(0x717cc4a3, syscallNumber("sol_memcpy_"));
    try std.testing.expect(isSyscall("abort") and !isSyscall("aborted"));
}
test implicitAddend {
    var b: [16]u8 = @splat(0);
    for ([_]std.lang.Endian{ .little, .big }) |e| {
        for ([_]elf.R_BPF{ .@"64_64", .@"64_ABS64", .@"64_32", abs32 }, [_]i64{ 0x1_2345_6789, -5, 64, 77 }) |kind, x| {
            try std.testing.expect(putImplicitAddend(kind, &b, x, e));
            try std.testing.expectEqual(x, implicitAddend(kind, &b, 0, e).?);
        }
    }
    try std.testing.expect(!putImplicitAddend(.@"64_32", &b, 4, .little));
    try std.testing.expectEqual(null, implicitAddend(.@"64_64", &b, 8, .little));
}

const TestSection = struct { name: []const u8, type: u32, addr: u64, at: u64, size: u64, link: u32 };
fn testSection(file: []const u8, k: usize) TestSection {
    const shoff: usize = @intCast(std.mem.readInt(u64, file[40..48], .little));
    const h = file[shoff + 64 * k ..][0..64];
    const names = std.mem.readInt(u16, file[62..64], .little);
    const names_at: usize = @intCast(std.mem.readInt(u64, file[shoff + 64 * @as(usize, names) + 24 ..][0..8], .little));
    return .{
        .name = std.mem.sliceTo(file[names_at + std.mem.readInt(u32, h[0..4], .little) ..], 0),
        .type = std.mem.readInt(u32, h[4..8], .little),
        .addr = std.mem.readInt(u64, h[16..24], .little),
        .at = std.mem.readInt(u64, h[24..32], .little),
        .size = std.mem.readInt(u64, h[32..40], .little),
        .link = std.mem.readInt(u32, h[40..44], .little),
    };
}
test program {
    const gpa = std.testing.allocator;
    // sol_log_(); abort(); sol_log_(); exit
    const text = [_]u8{ 0x85, 0, 0, 0, 0, 0, 0, 0 } ** 3 ++ [_]u8{ 0x95, 0, 0, 0, 0, 0, 0, 0 };
    const at = rodataAt(text.len, 16);
    const file = try program(gpa, .{ .version = 1, .text = &text, .rodata = "hello", .entry = 8, .syscalls = &.{
        .{ .at = 0, .name = "sol_log_" }, .{ .at = 8, .name = "abort" }, .{ .at = 16, .name = "sol_log_" },
    } }, at);
    defer gpa.free(file);
    try std.testing.expectEqual(1, std.mem.readInt(u32, file[48..52], .little));
    try std.testing.expectEqual(Program.text_at + 8, std.mem.readInt(u64, file[24..32], .little));
    try std.testing.expectEqual(4, std.mem.readInt(u16, file[56..58], .little));
    const shnum = std.mem.readInt(u16, file[60..62], .little);
    try std.testing.expectEqual(8, shnum);
    // What the loader asks for: rising places, addresses equal to them, nothing over another.
    var end: u64 = Program.text_at;
    for (1..shnum) |k| {
        const s = testSection(file, k);
        try std.testing.expect(s.at >= end and s.name.len <= 16);
        if (s.addr != 0) try std.testing.expectEqual(s.at, s.addr);
        end = s.at + s.size;
    }
    try std.testing.expect(end <= std.mem.readInt(u64, file[40..48], .little));
    try std.testing.expectEqualStrings("hello", file[@intCast(at)..][0..5]);
    const rel = testSection(file, 6);
    try std.testing.expectEqualStrings(".rel.dyn", rel.name);
    try std.testing.expectEqual(48, rel.size);
    const strings = testSection(file, 5);
    const symbols = testSection(file, 4);
    for ([_][]const u8{ "sol_log_", "abort", "sol_log_" }, 0..) |name, k| {
        const r = file[@intCast(rel.at + 16 * k)..][0..16];
        const place: usize = @intCast(std.mem.readInt(u64, r[0..8], .little));
        try std.testing.expectEqual(Program.text_at + 8 * k, place);
        try std.testing.expectEqualSlices(u8, &.{ 0x85, 0, 0, 0, 0xff, 0xff, 0xff, 0xff }, file[place..][0..8]);
        const symbol = std.mem.readInt(u32, r[12..16], .little);
        const name_at = std.mem.readInt(u32, file[@intCast(symbols.at + 24 * @as(u64, symbol))..][0..4], .little);
        try std.testing.expectEqualStrings(name, std.mem.sliceTo(file[@intCast(strings.at + name_at)..], 0));
    }
}
test object {
    const gpa = std.testing.allocator;
    const file = try object(gpa, .{
        .endian = .little,
        .sections = &.{
            .{ .name = "xdp", .code = true, .write = false, .alignment = 8, .bytes = &@as([24]u8, @splat(0x95)) },
            .{ .name = ".maps", .code = false, .write = true, .alignment = 8, .bytes = &@as([32]u8, @splat(0)) },
        },
        .symbols = &.{
            .{ .name = "counts", .section = 1, .size = 32, .kind = .data, .bind = .local },
            .{ .name = "main", .section = 0, .size = 24, .kind = .code, .bind = .global },
        },
        .relocs = &.{.{ .section = 0, .at = 0, .symbol = 0, .kind = .@"64_64" }},
        .btf = "types",
        .btf_ext = "",
    });
    defer gpa.free(file);
    for ([_][]const u8{ "xdp", ".maps", ".relxdp", ".BTF", ".symtab", ".strtab", ".shstrtab" }, 1..) |name, k|
        try std.testing.expectEqualStrings(name, testSection(file, k).name);
    try std.testing.expectEqual(5, testSection(file, 3).link);
    const rel = testSection(file, 3);
    try std.testing.expectEqual((1 << 32) | 1, std.mem.readInt(u64, file[@intCast(rel.at + 8)..][0..8], .little));
    try std.testing.expectEqualStrings("types", file[@intCast(testSection(file, 4).at)..][0..5]);
}
