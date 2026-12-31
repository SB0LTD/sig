//! Vectors as arguments and results of C's functions, in what `opt.sig` translates. zpm's `cabi.vector` has
//! the rule for each processor, the one the C and C++ compiler goes by too; here its answers become the
//! `Passed` of the conventions, and values change between memory and how they travel: some have more
//! bytes for each element than in memory, as the bits of a vector of `bool`.

const std = @import("std");
const opt = @import("sig_opt");
const front = @import("opt.sig");
const general_only = @import("general_only.sig");
const cfront = @import("../cfront/cfront.sig");
const Type = @import("../Type.sig");

pub const cabi = opt.cabi;
const ir = opt.ir;
const Ty = ir.Ty;
const V = ir.V;
const Build = front.Build;
const Pieces = front.Pieces;
const Passed = front.Passed;
const Error = front.Error;
const no = front.no;

/// How the elements of a vector lie next to each other while it travels.
pub const Lanes = struct {
    /// How many there are; 0: all of it as in memory.
    n: u32 = 0,
    /// Bytes of each, an integer without a sign.
    size: u8 = 0,
    /// Bytes of each in memory; 0: one bit.
    own: u8 = 0,
};
/// Moves 16 bytes between memory and a vector register. No code of `opt.sig` uses these registers, so an
/// argument waits there until the call, and a result until it is stored.
pub const Move = struct {
    n: u8,
    store: bool,

    /// Its instruction.
    pub fn code(x: Move, target: *const std.Target) ?[6]u8 {
        var r: [6]u8 = undefined;
        if (target.cpu.arch == .s390x) {
            // vl or vst, with the address in r2.
            r = .{ 0xe7, (x.n & 15) << 4, 0x20, 0, if (x.n > 15) 8 else 0, if (x.store) 0x0e else 0x06 };
            return r;
        }
        return null;
    }
    /// The same for PowerPC: lvx or stvx, with the address in r3.
    pub fn word(x: Move) u32 {
        return 0x7c00_0000 | (@as(u32, x.n) << 21) | (3 << 11) | (@as(u32, if (x.store) 231 else 103) << 1);
    }
};
/// Does it, with the first register for an argument of C's functions.
pub fn move(b: *Build, x: Move, at: V) Error!void {
    const loc: u32 = switch (b.cg.arch) {
        .s390x => ir.Loc.gp(2),
        .ppc => ir.Loc.gp(3),
        else => return no("a vector register"),
    };
    const v = (try b.emitCall(.auto, try b.number(.{ .vector = x }), ir.none, &.{at}, &.{loc}, 0, &.{}))[0];
    b.f.call(v).gp_clobber = 0;
    b.f.call(v).sse_clobber = 0;
}

pub fn isVector(b: *const Build, ty: Type) bool {
    return ty.zigTypeTag(b.cg.pt.zcu) == .vector;
}
fn isBits(b: *const Build, ty: Type) bool {
    return ty.childType(b.cg.pt.zcu).zigTypeTag(b.cg.pt.zcu) == .bool;
}

/// What `cabi` counts, from the beginning of an argument list. The convention sets what is used already.
pub fn start(b: *const Build, abi: cabi.Abi, variadic: bool) cabi.State {
    var s: cabi.State = .init(abi, variadic);
    s.soft = general_only.needed(b.cg.target) or !b.cg.can.float;
    s.big = b.f.big;
    s.stack = 0;
    return s;
}

fn describe(b: *Build, abi: cabi.Abi, ty: Type, back: bool, leaf: *[1]cabi.Leaf) Error!cabi.Type {
    const zcu = b.cg.pt.zcu;
    const target = b.cg.target;
    const child = ty.childType(zcu);
    const bits = isBits(b, ty);
    const size = child.abiSize(zcu);
    const float = switch (child.zigTypeTag(zcu)) {
        .bool => false,
        .int => if (child.intInfo(zcu).bits == 8 * size) false else return no("a vector of odd integers in a function of the C convention"),
        .float => if (child.floatBits(target) == 8 * size) true else return no("a vector of f80 in a function of the C convention"),
        .pointer => if (child.isSlice(zcu)) return no("a vector of slices in a function of the C convention") else false,
        else => return no("a vector of this type in a function of the C convention"),
    };
    const soft = general_only.needed(target);
    const cpu = &target.cpu;
    const registers = !soft and switch (cpu.arch) {
        .arm, .thumb, .armeb, .thumbeb => cfront.arm(cpu).neon,
        .powerpc, .powerpc64, .powerpc64le => cpu.has(.powerpc, .altivec),
        .s390x => cpu.has(.s390x, .vx),
        .x86, .x86_64 => cpu.has(.x86, .avx),
        else => true,
    };
    return cabi.vector(abi, .{
        .size = std.math.cast(u32, b.tySize(ty)) orelse return no("a large vector"),
        .alignment = @intCast(b.tyAlign(ty).toByteUnits().?),
        .count = std.math.cast(u32, ty.vectorLen(zcu)) orelse return no("a large vector"),
        .element = @intCast(size),
        .float = float,
        .result = back,
        .registers = registers,
        .bits = bits,
        .big = b.f.big,
    }, leaf) catch return no("a vector of this size in a function of the C convention");
}
/// How `t` lies next to each other, as `Pieces` says it.
fn lanesOf(t: *const cabi.Type) Lanes {
    return if (t.lane == 0) .{} else .{ .n = t.count, .size = @intCast(t.lane), .own = @intCast(t.element) };
}
/// Integers of less than 4 bytes that have each a place of their own fill 4 there.
fn isNarrow(t: *const cabi.Type) bool {
    return t.vector == .split and t.lane == 0 and t.leaves[0].kind == .int and t.leaves[0].size < 4;
}

/// Where an argument is. `named`: it is not one behind `...`.
pub fn argument(b: *Build, ty: Type, s: *cabi.State, named: bool) Error!Passed {
    var leaf: [1]cabi.Leaf = undefined;
    var t = try describe(b, s.abi, ty, false, &leaf);
    var r: Passed = .{};
    if (b.tySize(ty) > 1 << 16) return no("a large argument");
    r.pieces.turned = turns(b, ty);
    if (t.vector == .split) {
        if (isNarrow(&t)) {
            t.lane = 4;
            t.element = leaf[0].size;
            leaf[0].size = 4;
            t.size = 4 * t.count;
        }
        r.pieces.lanes = lanesOf(&t);
        s.begin(t);
        const one = t.one();
        for (0..t.count) |k| {
            const p = s.arg(one, named);
            try add(b, &r, s.abi, one, &p, @intCast(k * one.size));
        }
        return r;
    }
    r.pieces.lanes = lanesOf(&t);
    const p = s.arg(t, named);
    switch (p.kind) {
        .pointer => {
            r.by_ref = true;
            try r.pieces.add(p.parts[0].loc, 0, b.ptr);
        },
        .parts, .stack => {
            if (b.f.big) try whole(&r.pieces, &t, &p);
            try add(b, &r, s.abi, t, &p, 0);
        },
        else => return no("a vector in a function of the C convention"),
    }
    return r;
}
/// Where the result is; null: in memory whose address the caller passes, as that of a large structure.
pub fn result(b: *Build, ty: Type, abi: cabi.Abi) Error!?Passed {
    var leaf: [1]cabi.Leaf = undefined;
    const t = try describe(b, abi, ty, true, &leaf);
    var s = start(b, abi, false);
    var r: Passed = .{};
    const p = s.ret(t);
    switch (p.kind) {
        .pointer => return null,
        .parts => {},
        else => return no("a vector as the result of a function of the C convention"),
    }
    r.pieces.turned = turns(b, ty);
    r.pieces.lanes = lanesOf(&t);
    if (isNarrow(&t)) {
        r.pieces.lanes = .{ .n = t.count, .size = 4, .own = @intCast(leaf[0].size) };
        for (p.slice(), 0..) |x, k| try r.pieces.add(x.loc, 4 * k, .i32);
        return r;
    }
    if (b.f.big) try whole(&r.pieces, &t, &p);
    try add(b, &r, abi, t, &p, 0);
    return r;
}
/// Highest byte first: a vector of a few bytes that is one number is at the lower end of its register, and
/// the number has 4 bytes there.
fn whole(r: *Pieces, t: *const cabi.Type, p: *const cabi.Pass) Error!void {
    if (t.lane != 0 or t.size >= 4 or p.n != 1 or p.parts[0].image) return;
    if (@as(ir.Loc, @bitCast(p.parts[0].loc)).kind != .gp) return;
    r.lanes = .{ .n = 1, .size = 4, .own = @intCast(t.size) };
}
/// The parts of `p`, which begin `from` bytes into the value or its lanes.
fn add(b: *Build, r: *Passed, abi: cabi.Abi, t: cabi.Type, p: *const cabi.Pass, from: u32) Error!void {
    const word = b.ptr.size();
    const wide: Ty = Ty.int(word);
    for (p.slice()) |*x| {
        const loc: ir.Loc = @bitCast(x.loc);
        const off = from + x.off;
        switch (loc.kind) {
            .sse => {
                if ((b.cg.arch == .ppc or b.cg.arch == .s390x) and loc.n >= cabi.first_vr) {
                    if (r.vr != 0 or p.n != 1 or x.size != 16) return no("a vector in several registers");
                    r.vr = @intCast(loc.n - cabi.first_vr);
                    continue;
                }
                try r.pieces.add(x.loc, off, switch (x.size) {
                    // What is behind a smaller one does no harm (x86).
                    1, 2, 4 => .f32,
                    8 => .f64,
                    16 => if (b.cg.can.vec) .v2i64 else return no("a vector in a register for vectors"),
                    else => return no("a vector in a register for vectors"),
                });
            },
            .gp => {
                if (x.size > 8 or !std.math.isPowerOfTwo(x.size)) return no("the size of a vector in a function of the C convention");
                // All of the register, as it would be loaded. What is behind a number does no harm.
                const full = x.size < word and t.vector != .split and (x.image or !b.f.big);
                try r.pieces.add(x.loc, off, if (full) wide else if (x.size < 4) .i32 else Ty.int(@intCast(x.size)));
            },
            .stack => {
                // z/Architecture: a number fills its 8 bytes there.
                const at = loc.n + if (b.f.big and abi != .s390x) cabi.State.inset(abi, t) else 0;
                var o: u32 = 0;
                while (o < x.size) {
                    const n = @min(word, std.math.floorPowerOfTwo(u32, x.size - o));
                    try r.pieces.add(ir.Loc.stack(at + o), off + o, Ty.int(n));
                    o += n;
                }
            },
        }
    }
}
/// Whether `va_arg` finds a variable argument where a call puts it.
pub fn inRow(b: *Build, ty: Type, x: *const Passed) bool {
    if (!isVector(b, ty)) return true;
    switch (b.cg.arch) {
        // Their conventions have always been so.
        .x86_64, .x86 => return true,
        .ppc, .s390x => return x.by_ref and !x.pieces.turned,
        else => {},
    }
    if (x.vr != 0 or x.pieces.turned or x.pieces.lanes.n != 0 or x.pieces.n > x.pieces.p.len) return false;
    // Those in registers are stored next to each other, and those on the stack are so.
    for (x.pieces.p[0..x.pieces.n]) |p| {
        if (x.pieces.n != 1 and p.ty.size() < b.ptr.size()) return false;
    }
    return true;
}

// Values.

/// Whether C has the bits of a vector of `bool` in another order in memory. Highest byte first: there the
/// first one is the highest of the first byte, here all of them are one number that begins with the last.
pub fn turns(b: *Build, ty: Type) bool {
    return b.f.big and isVector(b, ty) and isBits(b, ty) and ty.vectorLen(b.cg.pt.zcu) != 8;
}
/// A copy of the vector of `bool` at `from`, in C's order or, `back`, in the other one.
pub fn turn(b: *Build, ty: Type, from: V, back: bool) Error!V {
    const n = ty.vectorLen(b.cg.pt.zcu);
    const size = b.tySize(ty);
    const to = try b.fresh(std.mem.alignForward(u64, size, 8), .@"16");
    if (n < 8) {
        const x = try b.resize(try b.load(.i8, from, 0), .i8, false, .i32);
        try b.store(.i8, to, 0, try b.resize(try b.imm(if (back) .shr else .shl, .i32, x, @intCast(8 - n)), .i32, false, .i8));
        return to;
    }
    if (n % 8 != 0) return no("a vector of bool of this size in a function of the C convention");
    const bytes = n / 8;
    for (0..bytes) |k| try b.store(.i8, to, @intCast(bytes - 1 - k), try b.load(.i8, from, @intCast(k)));
    return to;
}
/// The address of a vector as it travels, `room` bytes of it.
pub fn image(b: *Build, ty: Type, x: []const V, ps: *const Pieces, room: u32) Error!V {
    const l = ps.lanes;
    const here = try b.inMemory(ty, x);
    const from = if (ps.turned and (l.n == 0 or l.own != 0)) try turn(b, ty, here, false) else here;
    const size: u32 = @max(room, l.n * l.size);
    const to = try b.fresh(std.mem.alignForward(u64, size, 8), .@"16");
    if (l.n == 0) {
        try b.copy(to, 0, from, 0, @min(size, b.tySize(ty)), b.multiple(ty));
        return to;
    }
    var o: u32 = l.n * l.size;
    // What belongs to no element is 0.
    while (o < size) : (o += 1) try b.store(.i8, to, o, try b.con(.i8, 0));
    const own = Ty.int(@max(1, l.own));
    const lane = Ty.int(l.size);
    var byte: V = ir.none;
    for (0..l.n) |k| {
        const y = if (l.own != 0) try b.loadAny(own, from, @intCast(k * l.own), .{}) else bit: {
            const i = if (b.f.big) l.n - 1 - k else k;
            if (byte == ir.none or (if (b.f.big) i % 8 == 7 else i % 8 == 0)) byte = try b.resize(try b.load(.i8, from, @intCast(i / 8)), .i8, false, .i32);
            const low = if (i % 8 == 0) byte else try b.imm(.shr, .i32, byte, @intCast(i % 8));
            break :bit try b.resize(try b.imm(.@"and", .i32, low, 1), .i32, false, .i8);
        };
        try b.store(lane, to, @intCast(k * l.size), try b.resize(y, own, false, lane));
    }
    return to;
}
/// The other way: the value that travelled as what is at `from`.
pub fn value(b: *Build, ty: Type, from: V, ps: *const Pieces) Error![]const V {
    const l = ps.lanes;
    var to = from;
    if (l.n != 0) {
        const own = Ty.int(@max(1, l.own));
        const lane = Ty.int(l.size);
        to = try b.fresh(std.mem.alignForward(u64, b.tySize(ty), 8), b.tyAlign(ty).max(.@"16"));
        var byte: V = ir.none;
        for (0..l.n) |j| {
            // The bits of one byte after each other, whatever the order of the elements is.
            const k = if (l.own == 0 and b.f.big) l.n - 1 - j else j;
            const y = try b.resize(try b.load(lane, from, @intCast(k * l.size)), lane, false, own);
            if (l.own != 0) {
                try b.store(own, to, @intCast(k * l.own), y);
                continue;
            }
            // Only the lowest bit counts.
            const low = try b.imm(.@"and", .i32, try b.resize(y, .i8, false, .i32), 1);
            const set = if (j % 8 == 0) low else try b.imm(.shl, .i32, low, @intCast(j % 8));
            byte = if (j % 8 == 0) set else try b.bin(.@"or", .i32, byte, set);
            if (j % 8 == 7 or j + 1 == l.n) try b.store(.i8, to, @intCast(j / 8), try b.resize(byte, .i32, false, .i8));
        }
    }
    if (ps.turned and (l.n == 0 or l.own != 0)) to = try turn(b, ty, to, true);
    if (b.flat(ty) == null) return b.keep(&.{to});
    return b.read(ty, to, 0, false);
}
/// `Build.split` for these.
pub fn split(b: *Build, ty: Type, x: []const V, ps: *const Pieces, out: []V) Error!void {
    const at = try image(b, ty, x, ps, ps.end());
    for (out, 0..) |*o, k| {
        const p = ps.at(k);
        o.* = try b.load(p.ty, at, p.off);
    }
}
/// `Build.join` for these.
pub fn join(b: *Build, ty: Type, vs: []const V, ps: *const Pieces) Error![]const V {
    const at = try b.fresh(std.mem.alignForward(u64, @max(ps.end(), b.tySize(ty)), 8), .@"16");
    for (vs, 0..) |v, k| {
        const p = ps.at(k);
        try b.store(p.ty, at, p.off, v);
    }
    return value(b, ty, at, ps);
}

test Move {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 0x7c40_18ce), (Move{ .n = 2, .store = false }).word());
    try testing.expectEqual(@as(u32, 0x7c40_19ce), (Move{ .n = 2, .store = true }).word());
}
