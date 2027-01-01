//! The arguments and variables of a function for debuggers, on the processors whose code comes
//! from opt.sig: `front.driveVars` lets them stay in memory in unoptimized code, `collect` keeps
//! where they are, as a part of the function's `Mir`, and `describe` writes that down.

const std = @import("std");
const link = @import("../link.sig");
const InternPool = @import("../InternPool.sig");
const Dwarf2 = link.File.Dwarf2;

pub const Vars = struct {
    list: []const Var = &.{},
    /// Of `Var.name`.
    names: []const u8 = &.{},
    /// By DWARF's number, what the places count from.
    reg: u32 = 0,

    pub const Var = struct {
        /// An argument may have none.
        name: struct { at: u32, len: u32 },
        arg: bool,
        ty: InternPool.Index,
        at: union(enum) {
            place: i64,
            /// The place of its address.
            pointer: i64,
            known: InternPool.Index,
        },
    };

    pub fn deinit(v: *Vars, gpa: std.mem.Allocator) void {
        gpa.free(v.list);
        gpa.free(v.names);
        v.* = undefined;
    }

    /// `varargs`: the function takes more arguments than its type names.
    pub fn describe(v: *const Vars, d: *Dwarf2.WipFunc.Debug, varargs: bool) link.Error!void {
        const Loc = Dwarf2.Loc;
        const target = d.pt.zcu.getTarget();
        // Arguments first, as they are in the type.
        for ([_]bool{ true, false }) |args| {
            for (v.list) |x| if (x.arg == args) {
                const text = v.names[x.name.at..][0..x.name.len];
                const name: ?[]const u8 = if (text.len == 0) null else text;
                const off = switch (x.at) {
                    .known => |value| {
                        try d.genLocalConstDebugInfo(if (args) .comptime_arg else .local_const, name, .fromInterned(value));
                        continue;
                    },
                    .place, .pointer => |n| n,
                };
                const base: Loc = .{ .breg = v.reg };
                const more: Loc = .{ .consts = off };
                const place: Loc = .{ .plus = .{ &base, &more } };
                try d.genLocalVarDebugInfo(if (args) .arg else .local_var, name, .fromInterned(x.ty), if (x.at == .pointer) .{ .deref_size = .{
                    .addr = &place,
                    .size = @intCast(@divExact(target.ptrBitWidth(), 8)),
                } } else place);
            };
            if (args and varargs) try d.genVarArgsDebugInfo();
        }
    }

    /// The same for Windows.
    pub fn describeCodeView(v: *const Vars, w: *link.File.CodeView.WipFunc) std.mem.Allocator.Error!void {
        for ([_]bool{ true, false }) |args| for (v.list) |x| {
            if (x.arg != args) continue;
            const text = v.names[x.name.at..][0..x.name.len];
            const name: ?[]const u8 = if (text.len == 0) null else text;
            switch (x.at) {
                .known => |value| try w.addConstant(name, value),
                .place => |n| try w.addVariable(name, x.ty, .{ .memory = .{ .reg = v.reg, .offset = std.math.cast(i32, n) orelse continue } }),
                .pointer => |n| try w.addVariable(name, x.ty, .{ .pointer = .{ .reg = v.reg, .offset = std.math.cast(i32, n) orelse continue } }),
            }
        };
    }
};

/// From the optimizer's function `f` when its code is written, and `front.Build.vars`.
pub fn collect(gpa: std.mem.Allocator, f: anytype, vars: anytype) std.mem.Allocator.Error!Vars {
    if (vars.len == 0 or f.slots_at.reg == std.math.maxInt(u32)) return .{};
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var list: std.ArrayList(Vars.Var) = .empty;
    defer list.deinit(gpa);
    for (vars) |x| {
        switch (x.at) {
            // Nothing in the code speaks of it: it is behind a return.
            .slot, .pointer => |n| if (!f.slots[n].used) continue,
            .known => {},
        }
        try list.append(gpa, .{
            .name = .{ .at = @intCast(names.items.len), .len = @intCast(x.name.len) },
            .arg = x.arg,
            .ty = x.ty.toIntern(),
            .at = switch (x.at) {
                .slot => |n| .{ .place = f.slots_at.off + f.slots[n].off },
                .pointer => |n| .{ .pointer = f.slots_at.off + f.slots[n].off },
                .known => |value| .{ .known = value.toIntern() },
            },
        });
        try names.appendSlice(gpa, x.name);
    }
    const own = try names.toOwnedSlice(gpa);
    errdefer gpa.free(own);
    return .{ .list = try list.toOwnedSlice(gpa), .names = own, .reg = f.slots_at.reg };
}
