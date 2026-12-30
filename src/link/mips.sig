//! Relocations of MIPS, 32 and 64 bits, both byte orders: where the addend is before linking, and
//! how the instructions and words change. The numbers and rules are those of the "System V ABI,
//! MIPS RISC Processor Supplement", the "64-bit ELF Object File Specification" and the "MIPS
//! Architecture for Programmers" (release 6).
//!
//! An object of the 64-bit ABI may name three relocations for one place, each of which takes the
//! result of the one before it as its addend. The linker knows the few combinations that occur by
//! the number `first | second << 8 | third << 16`.

const std = @import("std");
const elf = std.elf;
const R = elf.R_MIPS;

pub const Error = error{ RelocationOverflow, RelocationMisaligned };

/// Where $gp points, from the start of the GOT: one displacement of 16 bits reaches 64 KiB of it.
pub const gp_offset = 0x7ff0;
/// The thread pointer is this far behind the block of the executable,
pub const tp_offset = 0x7000;
/// and offsets in the block of a module count from here.
pub const dtp_offset = 0x8000;

/// What `apply` does; the linker does the rest itself. `value` below is what `value` says here.
pub const Kind = enum {
    // The address of the symbol, with the addend.
    /// j, jal: within the 256 MiB of the instruction behind the jump.
    jump26,
    hi16,
    lo16,
    higher,
    highest,
    pc16,
    pc21,
    pc26,
    pc19,
    pc18,
    pchi16,
    pclo16,
    // The distance of that from `_gp`.
    gprel16,
    gprel32,
    gprel64,
    // The distance of `_gp` from that.
    gpneg_hi,
    gpneg_lo,
    // `_gp` with the addend, for `_gp_disp`. The second one stands behind the first.
    gpdisp_hi,
    gpdisp_lo,
    // The distance of an entry of the GOT from `_gp`: of the symbol's,
    got,
    got_hi,
    got_lo,
    /// of the one for symbol and addend together,
    got_sum,
    /// of the one for the variable's distance from the thread pointer,
    got_tprel,
    /// of the two for its module and its offset there.
    got_gd,
    /// The place in the page that such an entry has: the addend's lower half.
    ofst,
    // From the thread pointer to the variable.
    tprel_hi,
    tprel_lo,
    // From where the offsets in its module begin.
    dtprel_hi,
    dtprel_lo,

    /// How `value` is made.
    pub const Base = enum { address, call, from_gp, to_gp, gp, got, got_sum, got_tprel, got_gd, addend, tprel, dtprel };
    pub fn base(k: Kind) Base {
        return switch (k) {
            .jump26, .pc16, .pc21, .pc26 => .call,
            .hi16, .lo16, .higher, .highest, .pc19, .pc18, .pchi16, .pclo16 => .address,
            .gprel16, .gprel32, .gprel64 => .from_gp,
            .gpneg_hi, .gpneg_lo => .to_gp,
            .gpdisp_hi, .gpdisp_lo => .gp,
            .got, .got_hi, .got_lo => .got,
            .got_sum => .got_sum,
            .got_tprel => .got_tprel,
            .got_gd => .got_gd,
            .ofst => .addend,
            .tprel_hi, .tprel_lo => .tprel,
            .dtprel_hi, .dtprel_lo => .dtprel,
        };
    }
    /// It says how far away the symbol is: no matter where the image is loaded.
    pub fn relative(k: Kind) bool {
        return switch (k) {
            .jump26, .hi16, .lo16, .higher, .highest => false,
            else => true,
        };
    }
    /// It changes when the GOT moves.
    pub fn movesWithGot(k: Kind) bool {
        return switch (k.base()) {
            .from_gp, .to_gp, .gp => true,
            else => false,
        };
    }
};

/// Null: one that the linker treats in another way, or does not know.
pub fn kind(r: R) ?Kind {
    return switch (r) {
        .@"26" => .jump26,
        .HI16 => .hi16,
        .LO16 => .lo16,
        .HIGHER => .higher,
        .HIGHEST => .highest,
        .PC16, .GNU_REL16_S2 => .pc16,
        .PC21_S2 => .pc21,
        .PC26_S2 => .pc26,
        .PC19_S2 => .pc19,
        .PC18_S3 => .pc18,
        .PCHI16 => .pchi16,
        .PCLO16 => .pclo16,
        .GPREL16, .LITERAL => .gprel16,
        .GPREL32 => .gprel32,
        .GPREL32_64 => .gprel64,
        .GPREL16_SUB_HI16 => .gpneg_hi,
        .GPREL16_SUB_LO16 => .gpneg_lo,
        .GOT16, .CALL16, .GOT_DISP => .got,
        .GOT_HI16, .CALL_HI16 => .got_hi,
        .GOT_LO16, .CALL_LO16 => .got_lo,
        .TLS_GOTTPREL => .got_tprel,
        .TLS_GD, .TLS_LDM => .got_gd,
        .TLS_TPREL_HI16 => .tprel_hi,
        .TLS_TPREL_LO16 => .tprel_lo,
        .TLS_DTPREL_HI16 => .dtprel_hi,
        .TLS_DTPREL_LO16 => .dtprel_lo,
        else => null,
    };
}

/// How the bytes hold the addend, where the relocation has none of its own (REL).
const Field = enum { none, half, high, branch16, branch21, branch26, scaled18, scaled19, jump, word, double };
fn field(r: R) Field {
    return switch (r) {
        .@"26" => .jump,
        .HI16, .PCHI16, .TLS_TPREL_HI16, .TLS_DTPREL_HI16, .GOT16, .GOT_HI16, .CALL_HI16 => .high,
        .LO16, .PCLO16, .TLS_TPREL_LO16, .TLS_DTPREL_LO16 => .half,
        .GPREL16, .LITERAL, .CALL16, .GOT_DISP, .GOT_LO16, .CALL_LO16, .GOT_PAGE, .GOT_OFST => .half,
        .TLS_GD, .TLS_LDM, .TLS_GOTTPREL, .@"16" => .half,
        .PC16, .GNU_REL16_S2 => .branch16,
        .PC21_S2 => .branch21,
        .PC26_S2 => .branch26,
        .PC18_S3 => .scaled18,
        .PC19_S2 => .scaled19,
        .@"32", .REL32, .GPREL32, .PC32, .TLS_DTPMOD32, .TLS_DTPREL32, .TLS_TPREL32 => .word,
        .@"64", .TLS_DTPMOD64, .TLS_DTPREL64, .TLS_TPREL64 => .double,
        else => .none,
    };
}
const Half = struct { family: enum(u8) { address, pc, tprel, dtprel }, upper: bool };
/// The two halves of an address are two relocations, and the upper one depends on both.
fn half(r: R) ?Half {
    return switch (r) {
        .HI16, .GOT16 => .{ .family = .address, .upper = true },
        .LO16 => .{ .family = .address, .upper = false },
        .PCHI16 => .{ .family = .pc, .upper = true },
        .PCLO16 => .{ .family = .pc, .upper = false },
        .TLS_TPREL_HI16 => .{ .family = .tprel, .upper = true },
        .TLS_TPREL_LO16 => .{ .family = .tprel, .upper = false },
        .TLS_DTPREL_HI16 => .{ .family = .dtprel, .upper = true },
        .TLS_DTPREL_LO16 => .{ .family = .dtprel, .upper = false },
        else => null,
    };
}

/// A relocation of an object file of 32 bits.
pub const Entry = struct {
    kind: R,
    symbol: u32,
    /// Nobody else can define the symbol.
    local: bool,
    at: u64,
    /// `complete` sets it if it is in the bytes.
    addend: i64,

    fn key(e: *const Entry, h: Half) u64 {
        return e.symbol | (@as(u64, @backingInt(h.family)) << 32);
    }
};
/// Gives each relocation of a section all of its addend, both halves too. `GOT16` has two
/// meanings, and that of the `LO16` behind it goes with them; there are only `GOT_PAGE`,
/// `GOT_OFST` and `GOT_DISP` afterwards. `bytes`: those of the section if they hold the addends.
/// False: a relocation is outside of them.
pub fn complete(
    gpa: std.mem.Allocator,
    entries: []Entry,
    bytes: ?[]const u8,
    endian: std.lang.Endian,
) std.mem.Allocator.Error!bool {
    if (bytes) |b| {
        for (entries) |*e| e.addend = implicitAddend(e.kind, b, e.at, endian) orelse return false;
        // For an upper half: the next lower one of the symbol.
        var lower: std.array_hash_map.Auto(u64, i64) = .empty;
        defer lower.deinit(gpa);
        var i = entries.len;
        while (i > 0) {
            i -= 1;
            const e = &entries[i];
            const h = half(e.kind) orelse continue;
            if (!h.upper) {
                try lower.put(gpa, e.key(h), e.addend);
            } else if (e.kind != .GOT16 or e.local) {
                e.addend += lower.get(e.key(h)) orelse 0;
            }
        }
    }
    // For a lower half: the last upper one of the symbol.
    const Upper = struct { addend: i64, table: bool };
    var upper: std.array_hash_map.Auto(u64, Upper) = .empty;
    defer upper.deinit(gpa);
    for (entries) |*e| {
        const h = half(e.kind) orelse continue;
        if (h.upper) {
            const table = e.kind == .GOT16;
            if (table) e.kind = if (e.local) .GOT_PAGE else .GOT_DISP;
            if (table and !e.local) continue;
            try upper.put(gpa, e.key(h), .{ .addend = (e.addend + 0x8000) & ~@as(i64, 0xffff), .table = table });
        } else if (upper.get(e.key(h))) |u| {
            if (bytes != null) e.addend += u.addend;
            if (u.table) e.kind = .GOT_OFST;
        }
    }
    return true;
}
/// The addend in the bytes at `at`. Null: outside of them.
pub fn implicitAddend(r: R, bytes: []const u8, at: u64, endian: std.lang.Endian) ?i64 {
    const f = field(r);
    const size: usize = switch (f) {
        .none => return 0,
        .double => 8,
        else => 4,
    };
    if (at > bytes.len or bytes.len - at < size) return null;
    const p = bytes[@intCast(at)..];
    if (f == .double) return std.mem.readInt(i64, p[0..8], endian);
    const w = std.mem.readInt(u32, p[0..4], endian);
    return switch (f) {
        .none, .double => unreachable,
        .word => @as(i32, @bitCast(w)),
        .half => @as(i16, @bitCast(@as(u16, @truncate(w)))),
        .high => @as(i64, @as(i16, @bitCast(@as(u16, @truncate(w))))) << 16,
        .branch16 => @as(i64, @as(i16, @bitCast(@as(u16, @truncate(w))))) << 2,
        .branch21 => @as(i64, @as(i21, @bitCast(@as(u21, @truncate(w))))) << 2,
        .branch26, .jump => @as(i64, @as(i26, @bitCast(@as(u26, @truncate(w))))) << 2,
        .scaled18 => @as(i64, @as(i18, @bitCast(@as(u18, @truncate(w))))) << 3,
        .scaled19 => @as(i64, @as(i19, @bitCast(@as(u19, @truncate(w))))) << 2,
    };
}
/// The opposite: for an object file, or for the dynamic loader. False: it does not fit.
pub fn putImplicitAddend(r: R, p: []u8, addend: i64, endian: std.lang.Endian) bool {
    const f = field(r);
    switch (f) {
        .none => return addend == 0,
        .double => {
            std.mem.writeInt(i64, p[0..8], addend, endian);
            return true;
        },
        else => {},
    }
    const old = std.mem.readInt(u32, p[0..4], endian);
    const x: u64 = @bitCast(addend);
    const mask: u32, const bits: u64 = switch (f) {
        .none, .double => unreachable,
        .word => .{ 0xffff_ffff, x },
        .half => .{ 0xffff, x },
        // With what the lower half borrows.
        .high => .{ 0xffff, (x +% 0x8000) >> 16 },
        .branch16 => .{ 0xffff, x >> 2 },
        .branch21 => .{ 0x1f_ffff, x >> 2 },
        .branch26, .jump => .{ 0x3ff_ffff, x >> 2 },
        .scaled18 => .{ 0x3_ffff, x >> 3 },
        .scaled19 => .{ 0x7_ffff, x >> 2 },
    };
    const new = (old & ~mask) | (@as(u32, @truncate(bits)) & mask);
    std.mem.writeInt(u32, p[0..4], new, endian);
    return switch (f) {
        .none, .double => unreachable,
        // Halves of an address: the other one has the rest.
        .word, .high => true,
        .half => switch (r) {
            .LO16, .PCLO16, .TLS_TPREL_LO16, .TLS_DTPREL_LO16 => true,
            else => implicitAddend(r, p, 0, endian).? == addend,
        },
        else => implicitAddend(r, p, 0, endian).? == addend,
    };
}

/// `value`: as `Kind.base` says, with the addend. `nowhere`: the symbol is weak and there is none.
pub fn apply(k: Kind, p: []u8, value: u64, place: u64, nowhere: bool, wide: bool, endian: std.lang.Endian) Error!void {
    const sixteen = struct {
        fn signed(x: i64) Error!u32 {
            return @as(u16, @bitCast(std.math.cast(i16, x) orelse return error.RelocationOverflow));
        }
        fn high(x: u64) u32 {
            return @as(u16, @truncate((x +% 0x8000) >> 16));
        }
    };
    const v: i64 = if (wide) @bitCast(value) else @as(i32, @bitCast(@as(u32, @truncate(value))));
    const from: i64 = if (wide) @bitCast(value -% place) else @as(i32, @bitCast(@as(u32, @truncate(value -% place))));
    const mask: u32, const bits: u32 = switch (k) {
        .gprel64 => return std.mem.writeInt(i64, p[0..8], v, endian),
        .gprel32 => .{ 0xffff_ffff, @bitCast(std.math.cast(i32, v) orelse return error.RelocationOverflow) },
        .jump26 => blk: {
            if (value & 3 != 0) return error.RelocationMisaligned;
            if (!nowhere and (value ^ (place +% 4)) >> 28 != 0) return error.RelocationOverflow;
            break :blk .{ 0x3ff_ffff, @as(u26, @truncate(value >> 2)) };
        },
        .hi16, .tprel_hi, .dtprel_hi, .gpneg_hi => blk: {
            if (std.math.cast(i32, @as(i128, v) + 0x8000) == null and wide) return error.RelocationOverflow;
            break :blk .{ 0xffff, sixteen.high(@bitCast(v)) };
        },
        .got_hi => .{ 0xffff, sixteen.high(@bitCast(v)) },
        .lo16, .tprel_lo, .dtprel_lo, .gpneg_lo, .got_lo, .ofst => .{ 0xffff, @as(u16, @truncate(value)) },
        .higher => .{ 0xffff, @as(u16, @truncate((value +% 0x8000_8000) >> 32)) },
        .highest => .{ 0xffff, @as(u16, @truncate((value +% 0x8000_8000_8000) >> 48)) },
        // From the first instruction in both.
        .gpdisp_hi, .pchi16 => .{ 0xffff, sixteen.high(@bitCast(from)) },
        .gpdisp_lo => .{ 0xffff, @as(u16, @truncate(@as(u64, @bitCast(from)) +% 4)) },
        .pclo16 => .{ 0xffff, @as(u16, @truncate(@as(u64, @bitCast(from)))) },
        .gprel16, .got, .got_sum, .got_tprel, .got_gd => .{ 0xffff, try sixteen.signed(v) },
        .pc16 => .{ 0xffff, try scaled(i16, from, 2, nowhere) },
        .pc21 => .{ 0x1f_ffff, try scaled(i21, from, 2, nowhere) },
        .pc26 => .{ 0x3ff_ffff, try scaled(i26, from, 2, nowhere) },
        .pc19 => .{ 0x7_ffff, try scaled(i19, from, 2, false) },
        .pc18 => .{ 0x3_ffff, try scaled(i18, v -% @as(i64, @bitCast(place & ~@as(u64, 7))), 3, false) },
    };
    const old = std.mem.readInt(u32, p[0..4], endian);
    std.mem.writeInt(u32, p[0..4], (old & ~mask) | bits, endian);
}
fn scaled(comptime I: type, x: i64, comptime shift: u6, nowhere: bool) Error!u32 {
    if (nowhere) return 0;
    if (x & ((1 << shift) - 1) != 0) return error.RelocationMisaligned;
    const y = std.math.cast(I, x >> shift) orelse return error.RelocationOverflow;
    return @as(@Int(.unsigned, @bitSizeOf(I)), @bitCast(y));
}

/// The field `r_info` of the little-endian 64-bit ABI is no number: it is the symbol, little-endian,
/// and behind it four bytes of which the last is the (first) type. `info` is as other machines have
/// it, with the symbol in the upper half; gives back what stands in the file, read as a number.
pub fn swapInfo(info: u64) u64 {
    return (info >> 32) | (@as(u64, @byteSwap(@as(u32, @truncate(info)))) << 32);
}
pub fn unswapInfo(info: u64) u64 {
    return (info << 32) | @byteSwap(@as(u32, @truncate(info >> 32)));
}

pub fn release6(target: *const std.Target) bool {
    return target.cpu.arch.isMipsR6() or target.cpu.hasAny(.mips, &.{ .mips32r6, .mips64r6 });
}
/// An entry of the PLT for a program at a fixed address or, with release 6, for any: `slot` is
/// where the dynamic loader puts the address of the function, which has to be in $t9.
/// Without either nothing leads here.
pub fn pltEntry(slot: u64, place: u64, wide: bool, six: bool, fixed: bool) [4]u32 {
    if (!six and !fixed) return @splat(0x0000000d); // break
    const x = if (six) slot -% place else slot;
    return .{
        // auipc or lui $15
        @as(u32, if (six) 0xedfe0000 else 0x3c0f0000) | @as(u16, @truncate((x +% 0x8000) >> 16)),
        // ld or lw $25, ($15)
        @as(u32, if (wide) 0xddf90000 else 0x8df90000) | @as(u16, @truncate(x)),
        // jr $25
        if (six) 0x03200009 else 0x03200008,
        0,
    };
}

/// `e_flags`: the ABI, the release of the architecture and how the code finds addresses.
pub fn flags(target: *const std.Target, pic: bool) u32 {
    const cpu = &target.cpu;
    const six = release6(target);
    const two = cpu.hasAny(.mips, &.{ .mips32r2, .mips64r2 });
    // Code calls through $t9 what others compiled (EF_MIPS_CPIC).
    var x: u32 = if (pic) 0x4 | 0x2 else 0x4;
    if (six or cpu.has(.mips, .nan2008)) x |= 0x400;
    if (cpu.arch.isMips64()) {
        x |= if (six) 0xa000_0000 else if (two) 0x8000_0000 else 0x6000_0000;
    } else {
        x |= 0x1000;
        x |= if (six) 0x9000_0000 else if (two) 0x7000_0000 else 0x5000_0000;
    }
    return x;
}

test "MIPS addresses in halves" {
    const t = std.testing;
    for ([_]std.lang.Endian{ .big, .little }) |e| {
        var b: [8]u8 = undefined;
        // lui $2,0; addiu $2,$2,0
        std.mem.writeInt(u32, b[0..4], 0x3c020000, e);
        std.mem.writeInt(u32, b[4..8], 0x24420000, e);
        try apply(.hi16, b[0..4], 0x12348765, 0, false, false, e);
        try apply(.lo16, b[4..8], 0x12348765, 0, false, false, e);
        try t.expectEqual(0x3c021235, std.mem.readInt(u32, b[0..4], e));
        try t.expectEqual(0x24428765, std.mem.readInt(u32, b[4..8], e));
        // As addends of an object they are the same number again.
        const hi = implicitAddend(.HI16, &b, 0, e).?;
        const lo = implicitAddend(.LO16, &b, 4, e).?;
        try t.expectEqual(0x12348765, hi + lo);
        try t.expect(putImplicitAddend(.HI16, b[0..4], -4, e));
        try t.expect(putImplicitAddend(.LO16, b[4..8], -4, e));
        try t.expectEqual(0x3c020000, std.mem.readInt(u32, b[0..4], e));
        try t.expectEqual(0x2442fffc, std.mem.readInt(u32, b[4..8], e));
    }
}
test "MIPS jumps" {
    const t = std.testing;
    var b: [4]u8 = undefined;
    // jal
    std.mem.writeInt(u32, &b, 0x0c000000, .big);
    try apply(.jump26, &b, 0x0040_1238, 0x0040_0000, false, false, .big);
    try t.expectEqual(0x0c10048e, std.mem.readInt(u32, &b, .big));
    try t.expectError(error.RelocationOverflow, apply(.jump26, &b, 0x1040_1238, 0x0040_0000, false, false, .big));
    try t.expectError(error.RelocationMisaligned, apply(.jump26, &b, 0x0040_1236, 0x0040_0000, false, false, .big));
    // bal, whose addend is -4: to the instruction 16 bytes further on.
    std.mem.writeInt(u32, &b, 0x0411ffff, .big);
    try t.expectEqual(-4, implicitAddend(.PC16, &b, 0, .big).?);
    try apply(.pc16, &b, 0x1010 - 4, 0x1000, false, false, .big);
    try t.expectEqual(0x04110003, std.mem.readInt(u32, &b, .big));
}
test "MIPS $gp" {
    const t = std.testing;
    var b: [4]u8 = undefined;
    // o32: the function is at 0x1000, `_gp` at 0x28ff0. The addend is 0 at its start.
    std.mem.writeInt(u32, &b, 0x3c1c0000, .little);
    try apply(.gpdisp_hi, &b, 0x28ff0, 0x1000, false, false, .little);
    try t.expectEqual(0x3c1c0002, std.mem.readInt(u32, &b, .little));
    std.mem.writeInt(u32, &b, 0x279c0000, .little);
    try apply(.gpdisp_lo, &b, 0x28ff0, 0x1004, false, false, .little);
    try t.expectEqual(0x279c7ff0, std.mem.readInt(u32, &b, .little));
    // An entry of the GOT.
    std.mem.writeInt(u32, &b, 0x8f820000, .little);
    try apply(.got, &b, @bitCast(@as(i64, 8 - gp_offset)), 0, false, false, .little);
    try t.expectEqual(0x8f828018, std.mem.readInt(u32, &b, .little));
    try t.expectError(error.RelocationOverflow, apply(.got, &b, 0x8000, 0, false, false, .little));
}
test "MIPS relocations without addends" {
    const t = std.testing;
    var b: [20]u8 = undefined;
    // lui $2,1; lw $3,-4($2) of one local symbol, the same through the GOT, and one of another.
    for ([5]u32{ 0x3c020001, 0x8c43fffc, 0x8f820002, 0x24428000, 0x8f840000 }, 0..) |w, i|
        std.mem.writeInt(u32, b[i * 4 ..][0..4], w, .big);
    const kinds = [5]R{ .HI16, .LO16, .GOT16, .LO16, .GOT16 };
    var e: [5]Entry = undefined;
    for (&e, kinds, 0..) |*x, k, i| x.* = .{ .kind = k, .symbol = if (i < 4) 7 else 8, .local = i < 4, .at = i * 4, .addend = 0 };
    try t.expect(try complete(t.allocator, &e, &b, .big));
    for (e, [5]R{ .HI16, .LO16, .GOT_PAGE, .GOT_OFST, .GOT_DISP }, [5]i64{ 0xfffc, 0xfffc, 0x18000, 0x18000, 0 }) |x, k, a| {
        try t.expectEqual(k, x.kind);
        try t.expectEqual(a, x.addend);
    }
    e[0].at = 18;
    try t.expect(!try complete(t.allocator, e[0..1], &b, .big));
}
test "MIPS PLT" {
    const t = std.testing;
    try t.expectEqual([4]u32{ 0x3c0f0042, 0x8df98010, 0x03200008, 0 }, pltEntry(0x418010, 0x400010, false, false, true));
    try t.expectEqual([4]u32{ 0xedfe0002, 0xddf98000, 0x03200009, 0 }, pltEntry(0x418010, 0x400010, true, true, false));
}
test "MIPS r_info" {
    const t = std.testing;
    // Symbol 5, R_MIPS_GPREL16, R_MIPS_SUB, R_MIPS_HI16.
    const info: u64 = (5 << 32) | 0x51807;
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, swapInfo(info), .little);
    try t.expectEqualSlices(u8, &.{ 5, 0, 0, 0, 0, 5, 0x18, 7 }, &b);
    try t.expectEqual(info, unswapInfo(swapInfo(info)));
}
