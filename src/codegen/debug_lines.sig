//! The lines of a function for debuggers and stack traces, on the processors whose code comes from
//! opt.sig: `Marks` finds in the finished code where lines change and where the copies of inlined
//! functions begin and end, `describe` writes that down.

const std = @import("std");
const link = @import("../link.sig");
const InternPool = @import("../InternPool.sig");
const Dwarf2 = link.File.Dwarf2;

/// From `at` on.
pub const Line = struct {
    at: u32,
    what: union(enum) {
        /// The code comes from there. Relative to the declaration of the function that is open.
        stmt: struct { line: u32, column: u32 },
        /// It is that of this function, called in the line before.
        enter: InternPool.Index,
        /// Back to the function around it.
        leave,
    },
};

pub const Marks = struct {
    list: std.ArrayList(Line) = .empty,
    /// The last place, and the copy of a function that is open: `ir.Func.places`, `scopes`.
    loc: u32 = 0,
    scope: u32 = 0,

    pub fn deinit(m: *Marks, gpa: std.mem.Allocator) void {
        m.list.deinit(gpa);
    }

    /// The code from `at` on has the place `loc` of `f`, an `ir.Func`; 0: nobody knows.
    pub fn step(m: *Marks, gpa: std.mem.Allocator, f: anytype, at: u32, loc: u32) std.mem.Allocator.Error!void {
        if (loc == 0 or loc == m.loc) return;
        m.loc = loc;
        try m.go(gpa, f, at, f.places[loc - 1].scope);
        try m.list.append(gpa, .{ .at = at, .what = stmt(f, loc) });
    }

    /// The end of the code: out of everything.
    pub fn finish(m: *Marks, gpa: std.mem.Allocator, f: anytype, at: u32) std.mem.Allocator.Error![]const Line {
        try m.go(gpa, f, at, 0);
        return m.list.toOwnedSlice(gpa);
    }

    /// A copy may be entered again and again: the optimizer mixes its code with other code.
    fn go(m: *Marks, gpa: std.mem.Allocator, f: anytype, at: u32, to: u32) std.mem.Allocator.Error!void {
        while (m.scope != to) {
            const next = f.nextScope(m.scope, to);
            if (next > m.scope) {
                const x = f.scopes[next - 1];
                // The place of the call is the last line of the caller.
                try m.list.append(gpa, .{ .at = at, .what = stmt(f, x.loc) });
                try m.list.append(gpa, .{ .at = at, .what = .{ .enter = @fromBackingInt(@intCast(x.func)) } });
            } else try m.list.append(gpa, .{ .at = at, .what = .leave });
            m.scope = next;
        }
    }
    fn stmt(f: anytype, loc: u32) @FieldType(Line, "what") {
        const x = f.places[loc - 1];
        return .{ .stmt = .{ .line = x.line, .column = x.column } };
    }
};

/// The line table, which begins at the function's opening brace, and what is inlined. `unit`: the
/// bytes that `Line.at` and `end` count. `body`: the end of the prologue, if that is known;
/// without, what has no place is taken for it.
pub fn describe(lines: []const Line, d: *Dwarf2.WipFunc.Debug, func_index: InternPool.Index, unit: u32, end: usize, body: ?u32) link.Error!void {
    const zcu = d.pt.zcu;
    const gpa = zcu.gpa;
    const func = zcu.funcInfo(func_index);
    var line = func.lbrace_line;
    var column = func.lbrace_column;
    var at: u32 = 0;
    var current = func_index;
    var callers: std.ArrayList(InternPool.Index) = .empty;
    defer callers.deinit(gpa);
    var begun = body != null and body.? == 0;
    for (lines) |x| {
        if (!begun and x.at >= (body orelse 0)) {
            begun = true;
            try d.setPrologueEnd();
        }
        const moved = switch (x.what) {
            .stmt => |to| {
                if (to.column != column) try d.setColumn(to.column);
                try d.advanceLineAndPc(@as(i33, to.line) - line, @as(u64, unit) * (x.at - at), false);
                line = to.line;
                column = to.column;
                at = x.at;
                continue;
            },
            .enter => |callee| moved: {
                try callers.append(gpa, current);
                current = callee;
                break :moved try d.enterInlineFunc(callee, @as(usize, unit) * x.at, line, column);
            },
            .leave => moved: {
                current = callers.pop().?;
                break :moved try d.leaveInlineFunc(current, @as(usize, unit) * x.at);
            },
        };
        // Lines count from the declaration; an incremental line table starts again there.
        if (moved) {
            line = 0;
            column = 0;
        }
    }
    try d.advanceLineAndPc(0, unit * (end - at), true);
}

/// The same for Windows, where the caller has said where the prologue ends.
pub fn describeCodeView(lines: []const Line, w: *link.File.CodeView.WipFunc, unit: u32) std.mem.Allocator.Error!void {
    for (lines) |x| {
        const at = @as(usize, unit) * x.at;
        switch (x.what) {
            .stmt => |to| try w.setLine(at, to.line, to.column, true),
            .enter => |callee| try w.enterInlineFunc(at, callee),
            .leave => try w.leaveInlineFunc(at),
        }
    }
}

test Marks {
    const Place = struct { line: u32, column: u32, scope: u32 = 0 };
    const Scope = struct { parent: u32, loc: u32, func: u32 };
    const Func = struct {
        places: []const Place,
        scopes: []const Scope,
        fn nextScope(f: *const @This(), at: u32, to: u32) u32 {
            var x = to;
            while (x > at) {
                const up = f.scopes[x - 1].parent;
                if (up == at) return x;
                x = up;
            }
            return f.scopes[at - 1].parent;
        }
    };
    const f: Func = .{
        .places = &.{ .{ .line = 1, .column = 0 }, .{ .line = 7, .column = 2, .scope = 1 }, .{ .line = 9, .column = 3, .scope = 2 } },
        .scopes = &.{ .{ .parent = 0, .loc = 1, .func = 40 }, .{ .parent = 1, .loc = 2, .func = 50 } },
    };
    const gpa = std.testing.allocator;
    var m: Marks = .{};
    defer m.deinit(gpa);
    try m.step(gpa, &f, 0, 0);
    try m.step(gpa, &f, 4, 3);
    try m.step(gpa, &f, 8, 3);
    try m.step(gpa, &f, 12, 1);
    const lines = try m.finish(gpa, &f, 16);
    defer gpa.free(lines);
    const want = [_]std.meta.Tag(@FieldType(Line, "what")){ .stmt, .enter, .stmt, .enter, .stmt, .leave, .leave, .stmt };
    try std.testing.expectEqual(want.len, lines.len);
    for (want, lines) |w, x| try std.testing.expect(w == x.what);
    try std.testing.expectEqual(@as(u32, 4), lines[4].at);
    try std.testing.expectEqual(@as(u32, 9), lines[4].what.stmt.line);
    try std.testing.expectEqual(@as(u32, 12), lines[7].at);
}
