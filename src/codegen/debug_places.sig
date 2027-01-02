//! Where the arguments and variables of optimized functions are, for debuggers: in registers and on
//! the stack, now here and now there. `front.Build.vars` names them, the optimizer says where they
//! are (`sig_opt`'s variables.sig), `collect` keeps that as a part of the function's `Mir`, and
//! `describe` and `describeCodeView` write it down when the code has its bytes.

const std = @import("std");
const Writer = std.Io.Writer;
const LLE = std.dwarf.LLE;
const OP = std.dwarf.OP;
const CodeView = @import("../link/CodeView.sig");
const InternPool = @import("../InternPool.sig");
const Zcu = @import("../Zcu.sig");

pub const Places = struct {
    vars: []const Var = &.{},
    /// Of `Var.name`.
    names: []const u8 = &.{},
    pieces: []const Piece = &.{},
    points: []const Point = &.{},

    /// In front of the instruction `at`, as the backend counts them, or with `less` one byte before.
    pub const Point = struct { at: u32, less: bool };
    /// `off` bytes after what the register holds that has this number in DWARF.
    pub const At = struct { reg: u32, off: i64 };
    /// `size` bytes of a variable from `off` on, between two of the points.
    pub const Piece = struct {
        start: u32,
        end: u32,
        off: u32,
        size: u32,
        at: union(enum) { reg: u16, memory: At, address: At, constant: i64 },
    };
    pub const Var = struct {
        /// An argument may have none.
        name: struct { at: u32, len: u32 },
        arg: bool,
        ty: InternPool.Index,
        at: union(enum) {
            /// Nothing of it is left.
            gone,
            known: InternPool.Index,
            /// There from the prologue to the epilogue.
            place: At,
            /// The place of its address.
            pointer: At,
            moving: Moving,
        },
    };
    pub const Moving = struct {
        first: u32,
        n: u32,
        /// Of the variable, or with `behind` of its address, which is what the pieces are of.
        size: u32,
        behind: bool,
    };

    pub fn deinit(p: *Places, gpa: std.mem.Allocator) void {
        gpa.free(p.vars);
        gpa.free(p.names);
        gpa.free(p.pieces);
        gpa.free(p.points);
        p.* = undefined;
    }

    fn nameOf(p: *const Places, x: *const Var) ?[]const u8 {
        return if (x.name.len == 0) null else p.names[x.name.at..][0..x.name.len];
    }

    /// To `d`, which writes DWARF and whose places are `Loc`. `starts`: for each point the byte of
    /// the function.
    pub fn describe(p: *const Places, gpa: std.mem.Allocator, comptime Loc: type, d: anytype, starts: []const u32, endian: std.lang.Endian) !void {
        var list: Writer.Allocating = .init(gpa);
        defer list.deinit();
        // Arguments first, as they are in the type.
        for ([_]bool{ true, false }) |args| for (p.vars) |*x| {
            if (x.arg != args) continue;
            const name = p.nameOf(x);
            const ty: @import("../Type.sig") = .fromInterned(x.ty);
            switch (x.at) {
                .known => |value| try d.genLocalConstDebugInfo(if (args) .comptime_arg else .local_const, name, .fromInterned(value)),
                .gone => try d.genLocalVarDebugInfo(if (args) .arg else .local_var, name, ty, .empty),
                .place, .pointer => |at| {
                    const base: Loc = .{ .breg = at.reg };
                    const off: Loc = .{ .consts = at.off };
                    const place: Loc = .{ .plus = .{ &base, &off } };
                    try d.genLocalVarDebugInfo(if (args) .arg else .local_var, name, ty, if (x.at == .pointer) .{ .deref = &place } else place);
                },
                .moving => |v| {
                    list.clearRetainingCapacity();
                    const any = writeList(&list.writer, p.pieces, v, starts, endian) catch return error.OutOfMemory;
                    if (any and name != null)
                        try d.genLocalVarLocations(if (args) .arg else .local_var, name.?, ty, list.written())
                    else
                        try d.genLocalVarDebugInfo(if (args) .arg else .local_var, name, ty, .empty);
                },
            }
        };
    }

    /// The same for Windows. It has no way to say that something is a constant only for a while.
    pub fn describeCodeView(p: *const Places, w: *CodeView.WipFunc, starts: []const u32) std.mem.Allocator.Error!void {
        for ([_]bool{ true, false }) |args| for (p.vars) |*x| {
            if (x.arg != args) continue;
            const name = p.nameOf(x);
            switch (x.at) {
                .gone => {},
                .known => |value| try w.addConstant(name, value),
                .place, .pointer => |at| {
                    const off = std.math.cast(i32, at.off) orelse continue;
                    try w.addVariable(name, x.ty, if (x.at == .place)
                        .{ .memory = .{ .reg = at.reg, .offset = off } }
                    else
                        .{ .pointer = .{ .reg = at.reg, .offset = off } });
                },
                .moving => |v| {
                    const first = w.parts.items.len;
                    for (p.pieces[v.first..][0..v.n]) |*y| {
                        const whole = y.off == 0 and y.size >= v.size;
                        // The record has 12 bits for it.
                        if (y.off > 0xfff or (v.behind and !whole)) continue;
                        const start = starts[y.start];
                        const end = starts[y.end];
                        if (start >= end) continue;
                        try w.parts.append(w.gpa, .{
                            .start = start,
                            .end = end,
                            .off = y.off,
                            .size = y.size,
                            .whole = whole,
                            .at = switch (y.at) {
                                .reg => |r| .{ .reg = r },
                                .memory => |at| .{ .memory = .{ .reg = at.reg, .offset = std.math.cast(i32, at.off) orelse continue } },
                                .address, .constant => continue,
                            },
                        });
                    }
                    try w.addMoving(name, x.ty, x.arg, v.behind, first);
                },
            }
        };
    }
};

/// From the optimizer's function `f` when its code is written, and `front.Build.vars`. `points` are
/// those the generator has been told, in their order.
pub fn collect(gpa: std.mem.Allocator, zcu: *const Zcu, f: anytype, vars: anytype, points: []const Places.Point) std.mem.Allocator.Error!Places {
    if (vars.len == 0) return .{};
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var pieces: std.ArrayList(Places.Piece) = .empty;
    defer pieces.deinit(gpa);
    const list = try gpa.alloc(Places.Var, vars.len);
    errdefer gpa.free(list);
    const base = f.slots_at;
    const framed = base.reg != std.math.maxInt(u32);
    for (vars, list) |x, *to| {
        to.* = .{
            .name = .{ .at = @intCast(names.items.len), .len = @intCast(x.name.len) },
            .arg = x.arg,
            .ty = x.ty.toIntern(),
            .at = .gone,
        };
        try names.appendSlice(gpa, x.name);
        const n = switch (x.at) {
            .known => |value| {
                to.at = .{ .known = value.toIntern() };
                continue;
            },
            .slot, .pointer => |n| n,
        };
        const behind = x.at == .pointer;
        // Greater numbers are those of variables that never had memory.
        if (n < f.slots.len and !f.slots[n].apart) {
            if (!f.slots[n].used or !framed) continue;
            const at: Places.At = .{ .reg = base.reg, .off = base.off + f.slots[n].off };
            to.at = if (behind) .{ .pointer = at } else .{ .place = at };
            continue;
        }
        const first: u32 = @intCast(pieces.items.len);
        for (f.vars.locations) |*y| if (y.slot == n) try pieces.append(gpa, .{
            .start = y.start,
            .end = y.end,
            .off = y.off,
            .size = y.size,
            .at = switch (y.place) {
                .reg => |r| .{ .reg = r },
                .constant => |v| .{ .constant = v },
                .slot, .address => |z| at: {
                    if (!f.slots[z.slot].used or !framed) continue;
                    const at: Places.At = .{ .reg = base.reg, .off = base.off + f.slots[z.slot].off + z.off };
                    break :at if (y.place == .slot) .{ .memory = at } else .{ .address = at };
                },
                // It would need the linker.
                .symbol => continue,
            },
        });
        const count: u32 = @intCast(pieces.items.len - first);
        if (count == 0) continue;
        const size: u32 = if (behind) @divExact(zcu.getTarget().ptrBitWidth(), 8) else @intCast(@min(x.ty.abiSize(zcu), std.math.maxInt(u32)));
        to.at = .{ .moving = .{ .first = first, .n = count, .size = size, .behind = behind } };
    }
    const own_names = try names.toOwnedSlice(gpa);
    errdefer gpa.free(own_names);
    const own_pieces = try pieces.toOwnedSlice(gpa);
    errdefer gpa.free(own_pieces);
    return .{ .vars = list, .names = own_names, .pieces = own_pieces, .points = try gpa.dupe(Places.Point, points) };
}

/// The entries of a list of DWARF 5 behind the one with the address of the function, and its end.
/// False: there are none, and nothing is written.
fn writeList(w: *Writer, pieces: []const Places.Piece, v: Places.Moving, starts: []const u32, endian: std.lang.Endian) Writer.Error!bool {
    const list = pieces[v.first..][0..v.n];
    // Each step looks at all of them. Nobody writes that by hand.
    if (list.len > 2000) return false;
    var any = false;
    var at: u32 = 0;
    while (true) {
        var next: u32 = std.math.maxInt(u32);
        for (list) |*y| if (y.start < y.end) {
            if (y.start > at) next = @min(next, y.start) else if (y.end > at) next = @min(next, y.end);
        };
        if (next == std.math.maxInt(u32)) break;
        const from = at;
        at = next;
        if (starts[from] >= starts[next]) continue;
        var buf: [1024]u8 = undefined;
        var e: Writer = .fixed(&buf);
        // One that does not fit is left out.
        if (!(expression(&e, list, from, v, endian) catch continue)) continue;
        try w.writeByte(LLE.offset_pair);
        try w.writeUleb128(starts[from]);
        try w.writeUleb128(starts[next]);
        try w.writeUleb128(e.end);
        try w.writeAll(e.buffered());
        any = true;
    }
    if (any) try w.writeByte(LLE.end_of_list);
    return any;
}

/// Where the parts of the variable are from the point `at` on. False: nothing is known there.
fn expression(e: *Writer, list: []const Places.Piece, at: u32, v: Places.Moving, endian: std.lang.Endian) Writer.Error!bool {
    var done: u32 = 0;
    var known = false;
    while (true) {
        var best: ?*const Places.Piece = null;
        for (list) |*y| {
            if (y.start > at or y.end <= at or y.off < done) continue;
            if (best == null or y.off < best.?.off) best = y;
        }
        const y = best orelse return known;
        const whole = y.off == 0 and y.size >= v.size;
        // Half an address is nothing.
        if (v.behind and !whole) return false;
        // The bytes in front of it are nowhere.
        if (y.off > done) {
            try e.writeByte(OP.piece);
            try e.writeUleb128(y.off - done);
        }
        done = y.off + y.size;
        switch (y.at) {
            .reg => |r| if (v.behind) try based(e, .{ .reg = r, .off = 0 }) else if (r < 32)
                try e.writeByte(OP.reg0 + @as(u8, @intCast(r)))
            else {
                try e.writeByte(OP.regx);
                try e.writeUleb128(r);
            },
            .memory => |to| {
                try based(e, to);
                if (v.behind) try e.writeByte(OP.deref);
            },
            .address => |to| {
                try based(e, to);
                if (!v.behind) try e.writeByte(OP.stack_value);
            },
            .constant => |n| {
                if (v.behind or y.size > 8) return false;
                try e.writeByte(OP.implicit_value);
                try e.writeUleb128(y.size);
                const bits: u64 = @bitCast(n);
                for (0..y.size) |k| {
                    const from = if (endian == .big) y.size - 1 - k else k;
                    try e.writeByte(@truncate(bits >> @intCast(8 * from)));
                }
            },
        }
        known = true;
        if (whole) return true;
        try e.writeByte(OP.piece);
        try e.writeUleb128(y.size);
    }
}
fn based(e: *Writer, at: Places.At) Writer.Error!void {
    if (at.reg < 32) try e.writeByte(OP.breg0 + @as(u8, @intCast(at.reg))) else {
        try e.writeByte(OP.bregx);
        try e.writeUleb128(at.reg);
    }
    try e.writeSleb128(at.off);
}

test writeList {
    const pieces = [_]Places.Piece{
        // Another variable's.
        .{ .start = 0, .end = 3, .off = 0, .size = 8, .at = .{ .reg = 0 } },
        .{ .start = 0, .end = 2, .off = 0, .size = 8, .at = .{ .reg = 3 } },
        .{ .start = 1, .end = 3, .off = 8, .size = 8, .at = .{ .memory = .{ .reg = 7, .off = 16 } } },
    };
    var buf: [100]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const starts = [_]u32{ 0, 4, 9, 200 };
    try std.testing.expect(try writeList(&w, &pieces, .{ .first = 1, .n = 2, .size = 16, .behind = false }, &starts, .little));
    try std.testing.expectEqualSlices(u8, &.{
        LLE.offset_pair, 0,    4,   3, OP.reg0 + 3, OP.piece, 8, //
        LLE.offset_pair, 4,    9,   7, OP.reg0 + 3, OP.piece, 8,
        OP.breg0 + 7,    16,   OP.piece, 8, //
        LLE.offset_pair, 9,    0xc8, 1, 6,           OP.piece, 8,
        OP.breg0 + 7,    16,   OP.piece, 8, //
        LLE.end_of_list,
    }, w.buffered());

    // An address that is known to be a constant for a while says nothing.
    w.end = 0;
    const number = [_]Places.Piece{.{ .start = 0, .end = 1, .off = 0, .size = 8, .at = .{ .constant = 0x102 } }};
    try std.testing.expect(!try writeList(&w, &number, .{ .first = 0, .n = 1, .size = 8, .behind = true }, &starts, .little));
    try std.testing.expectEqual(@as(usize, 0), w.end);
    try std.testing.expect(try writeList(&w, &number, .{ .first = 0, .n = 1, .size = 2, .behind = false }, &starts, .big));
    try std.testing.expectEqualSlices(u8, &.{ LLE.offset_pair, 0, 4, 10, OP.implicit_value, 8, 0, 0, 0, 0, 0, 0, 1, 2, LLE.end_of_list }, w.buffered());
}
