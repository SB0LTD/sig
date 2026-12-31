//! A finished function for WebAssembly as assembly text, and what the format wants to know besides:
//! the types of all functions, the stack pointer, the features of the processor.
//!
//! The backend gives instructions with their locals and depths; the types of the locals stand in
//! front of them, so everything is kept until the end. A blob takes its operands from the operand
//! stack and leaves its results there; one that starts with `@LOCALS@` and types has locals of its
//! own, called `@L0@` and so on in its text.

const std = @import("std");
const opt = @import("sig_opt");
const sig_asm = @import("sig_asm");
const ir = opt.ir;
const none = ir.none;
const cpu = opt.wasm;
const as = cpu.as;
const Lower = @import("Lower.sig");
const Module = @import("Module.sig");
const machine = @import("machine.sig");
const Around = @import("x86_64_text.sig").Around;
const Error = Module.Error;

/// What a text with locals of its own begins with.
pub const with_locals = "@LOCALS@";

const Text = struct {
    pub const Fail = Error;

    l: *Lower,
    m: *Module,
    items: std.ArrayList(as.M) = .empty,
    locals: std.ArrayList(as.Val) = .empty,
    /// Of the blobs with locals, in order: the number of the first one.
    bases: std.ArrayList(u32) = .empty,
    loc: u32 = 0,

    pub fn begin(t: *Text, frame: cpu.Frame) Error!void {
        try t.locals.appendSlice(t.l.arena, frame.locals);
    }
    pub fn inst(t: *Text, i: as.M) Error!void {
        var x = i;
        // The list is in memory the backend uses again.
        if (i.labels.len != 0) x.labels = try t.l.arena.dupe(u32, i.labels);
        try t.items.append(t.l.arena, x);
    }

    fn p(t: *Text, comptime fmt: []const u8, args: anytype) Error!void {
        return t.m.print(fmt, args);
    }
    fn blobOf(t: *const Text, i: *const as.M) ?[]const u8 {
        if (i.op != .call) return null;
        const s = &t.m.syms.items[i.aux];
        return if (s.kind == .blob) s.text else null;
    }

    fn finish(t: *Text, params: usize) Error!void {
        for (t.items.items) |*i| {
            const text = t.blobOf(i) orelse {
                if (i.op == .@"catch") t.m.tags.cpp = true;
                continue;
            };
            // Those of `__builtin_wasm_throw` and of C++.
            if (std.mem.eql(u8, text, "\tthrow __cpp_exception\n")) t.m.tags.cpp = true;
            if (std.mem.eql(u8, text, "\tthrow __c_longjmp\n")) t.m.tags.longjmp = true;
            const rest = std.mem.cutPrefix(u8, text, with_locals) orelse continue;
            try t.bases.append(t.l.arena, @intCast(params + t.locals.items.len));
            var it = std.mem.tokenizeScalar(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len], ' ');
            while (it.next()) |w| try t.locals.append(t.l.arena, std.meta.stringToEnum(as.Val, w) orelse return error.Unsupported);
        }
        for (t.locals.items, 0..) |v, k| {
            // Not too many in one line.
            if (k % 32 == 0) try t.p("{s}\t.local {t}", .{ if (k == 0) "" else "\n", v }) else try t.p(", {t}", .{v});
        }
        if (t.locals.items.len != 0) try t.p("\n", .{});
        const list = t.items.items;
        if (list.len == 0 or list[list.len - 1].op != .end) return error.Unsupported;
        var next: usize = 0;
        for (list[0 .. list.len - 1]) |*i| {
            if (i.loc != t.loc and i.loc != 0 and t.m.o.debug_lines) {
                t.loc = i.loc;
                const where = t.l.locs.items[i.loc - 1];
                try t.p("\t.loc {d} {d} 0\n", .{ try t.m.fileNumber(where.file), where.line });
            }
            if (t.blobOf(i)) |text| {
                if (std.mem.cutPrefix(u8, text, with_locals)) |rest| {
                    const n = std.mem.findScalar(u8, rest, '\n') orelse return error.Unsupported;
                    try t.blob(rest[n + 1 ..], t.bases.items[next]);
                    next += 1;
                } else try t.p("{s}", .{text});
            } else try t.one(i);
        }
        try t.p("\tend_function\n", .{});
    }
    /// With the numbers of its locals.
    fn blob(t: *Text, text: []const u8, base: u32) Error!void {
        var rest = text;
        while (std.mem.find(u8, rest, "@L")) |at| {
            const n = std.mem.findScalar(u8, rest[at + 2 ..], '@') orelse break;
            const k = std.fmt.parseInt(u32, rest[at + 2 ..][0..n], 10) catch {
                try t.p("{s}", .{rest[0 .. at + 2]});
                rest = rest[at + 2 ..];
                continue;
            };
            try t.p("{s}{d}", .{ rest[0..at], base + k });
            rest = rest[at + 3 + n ..];
        }
        try t.p("{s}", .{rest});
    }
    fn one(t: *Text, i: *const as.M) Error!void {
        const m = t.m;
        const ptr: []const u8 = if (m.arch == .wasm64) "i64" else "i32";
        switch (i.op) {
            .address => {
                const s = &m.syms.items[i.aux];
                if (s.kind == .blob) return error.Unsupported;
                try t.p("\t{s}.const {s}", .{ ptr, s.text });
                if (i.imm > 0) try t.p("+{d}", .{i.imm});
                if (i.imm < 0) try t.p("{d}", .{i.imm});
                return t.p("\n", .{});
            },
            .stack_get => return t.p("\tglobal.get __stack_pointer\n", .{}),
            .stack_set => return t.p("\tglobal.set __stack_pointer\n", .{}),
            .select_t => return t.p("\tselect {t}\n", .{@as(as.Val, @fromBackingInt(@intCast(i.aux)))}),
            .@"catch" => return t.p("\tcatch __cpp_exception\n", .{}),
            .atomic_fence => return t.p("\tatomic.fence\n", .{}),
            else => {},
        }
        var buf: [48]u8 = undefined;
        const tag = @tagName(i.op);
        @memcpy(buf[0..tag.len], tag);
        const name = sig_asm.wasm.spelling(buf[0..tag.len]);
        var digits: [40]u8 = undefined;
        switch (as.immOf(i.op)) {
            // Blocks leave nothing on the stack.
            .none, .block => try t.p("\t{s}\n", .{name}),
            .label, .index, .lane => try t.p("\t{s} {d}\n", .{ name, i.aux }),
            .labels => {
                try t.p("\t{s} {{", .{name});
                for (i.labels, 0..) |x, k| try t.p("{s}{d}", .{ if (k == 0) "" else ", ", x });
                try t.p("}}\n", .{});
            },
            .func => {
                const s = &m.syms.items[i.aux];
                if (s.kind == .blob) return error.Unsupported;
                try t.p("\t{s} {s}\n", .{ name, s.text });
            },
            .type_table => {
                if (i.aux >= m.indirect.items.len) return error.Unsupported;
                // Where there may be more than one table the linker says which it is.
                try t.p("\t{s} {s}", .{ name, if (m.wasm.reference_types) "__indirect_function_table, " else "" });
                try signature(m, &m.indirect.items[i.aux]);
                try t.p("\n", .{});
            },
            .mem => try t.p("\t{s} {d}:p2align={d}\n", .{ name, i.imm, i.aux }),
            .i32 => try t.p("\t{s} {d}\n", .{ name, ir.signExtend(i.imm, 32) }),
            .i64 => try t.p("\t{s} {d}\n", .{ name, i.imm }),
            .f32 => try t.p("\t{s} {s}\n", .{ name, number(f32, u32, @truncate(@as(u64, @bitCast(i.imm))), &digits) }),
            .f64 => try t.p("\t{s} {s}\n", .{ name, number(f64, u64, @bitCast(i.imm), &digits) }),
            .v128 => try t.p("\t{s} {d}, {d}\n", .{ name, i.imm, i.high }),
            .lanes => {
                try t.p("\t{s} ", .{name});
                for (0..16) |k| {
                    const half: u64 = @bitCast(if (k < 8) i.imm else i.high);
                    try t.p("{s}{d}", .{ if (k == 0) "" else ", ", (half >> @intCast(8 * (k % 8))) & 0xff });
                }
                try t.p("\n", .{});
            },
            .memory => try t.p("\t{s} 0\n", .{name}),
            .memories => try t.p("\t{s} 0, 0\n", .{name}),
            .valtypes => return error.Unsupported,
        }
    }
};

/// All bits of a float in a spelling that says them exactly.
fn number(comptime T: type, comptime U: type, bits: U, buf: *[40]u8) []const u8 {
    const digits: usize = if (T == f32) 6 else 13;
    const fraction_bits = if (T == f32) 23 else 52;
    const exponent_mask: U = if (T == f32) 0xff else 0x7ff;
    const bias: i32 = if (T == f32) 127 else 1023;
    const sign: []const u8 = if (bits >> (@bitSizeOf(U) - 1) != 0) "-" else "";
    const fraction = bits & ((@as(U, 1) << fraction_bits) - 1);
    const top = (bits >> fraction_bits) & exponent_mask;
    const exponent: i32 = @intCast(top);
    var w: std.Io.Writer = .fixed(buf);
    // Four bits a digit: those of a small float have one more behind them.
    const shown = fraction << (4 * digits - fraction_bits);
    (if (top == exponent_mask)
        (if (fraction == 0) w.print("{s}infinity", .{sign}) else w.print("{s}nan:0x{x}", .{ sign, fraction }))
    else if (top != 0)
        w.print("{s}0x1.{x:0>[2]}p{[3]d}", .{ sign, shown, digits, exponent - bias })
    else if (fraction != 0)
        w.print("{s}0x0.{x:0>[2]}p{[3]d}", .{ sign, shown, digits, 1 - bias })
    else
        w.print("{s}0", .{sign})) catch unreachable;
    return w.buffered();
}

/// `(i32, f64) -> (i32)`
fn signature(m: *Module, s: *const Module.Signature) Error!void {
    try m.print("(", .{});
    for (s.params, 0..) |v, k| try m.print("{s}{t}", .{ if (k == 0) "" else ", ", v });
    try m.print(") -> (", .{});
    if (s.ret) |v| try m.print("{t}", .{v});
    try m.print(")", .{});
}
pub fn functype(m: *Module, name: []const u8, s: *const Module.Signature) Error!void {
    try m.print("\t.functype {s} ", .{name});
    try signature(m, s);
    try m.print("\n", .{});
}

/// Globals that the linker makes.
pub fn header(m: *Module) Error!void {
    const ptr: []const u8 = if (m.arch == .wasm64) "i64" else "i32";
    try m.print("\t.globaltype __stack_pointer, {s}\n", .{ptr});
    if (!m.hasThreads()) return;
    try m.print("\t.globaltype __tls_base, {s}\n\t.globaltype __tls_size, {s}, immutable\n\t.globaltype __tls_align, {s}, immutable\n", .{ ptr, ptr, ptr });
}

/// The functions that others define, and what this file uses of the processor.
pub fn end(m: *Module) Error!void {
    for (m.signatures.keys(), m.signatures.values()) |name, *s| if (!s.here) try functype(m, name, s);
    const ptr: []const u8 = if (m.arch == .wasm64) "i64" else "i32";
    if (m.tags.cpp) try m.print("\t.tagtype __cpp_exception {s}\n", .{ptr});
    if (m.tags.longjmp) try m.print("\t.tagtype __c_longjmp {s}\n", .{ptr});
    const list = m.wasm.features;
    if (list.len == 0) return;
    if (list.len > 127) return error.Unsupported;
    try m.print("\t.section .custom_section.target_features,\"\",@\n\t.int8 {d}\n", .{list.len});
    for (list) |x| try m.print("\t.int8 43\n\t.int8 {d}\n\t.ascii \"{s}\"\n", .{ x.len, x });
}

pub fn write(l: *Lower, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    // So that there is a frame to come back from: the stack pointer is set at the end.
    if (l.dynamic) f.slots[try f.newSlot(1, 0)].keep = true;
    const name = try m.quoted(l.g.link);
    // C++ has said it already.
    if (!m.signatures.contains(name)) try Lower.declared(m, l.g, true);
    const own = m.signatures.getPtr(name).?;
    own.here = true;
    const params = own.params;
    const type_ = own.*;
    const w = &m.wasm;
    const bulk = w.bulk_memory;
    const ptr: as.Val = if (m.arch == .wasm64) .i64 else .i32;
    var library: [3]u32 = @splat(none);
    if (!bulk) for (&library, [_][]const u8{ "memcpy", "memmove", "memset" }, 0..) |*to, x, k| {
        to.* = try m.library(x);
        try m.sign(m.syms.items[to.*].text, .{ .params = &.{ ptr, if (k == 2) .i32 else ptr, ptr }, .ret = ptr });
    };
    var why: []const u8 = "";
    var t: Text = .{ .l = l, .m = m };
    cpu.generate(f, s, .{
        .params = params,
        .sign_ext = w.sign_ext,
        .sat_convert = w.sat_convert,
        .bulk_memory = bulk,
        .len0 = w.len0,
        .simd = w.simd,
        .atomics = w.atomics,
        .table64 = m.arch == .wasm64,
        .library = library,
        .stack_align = machine.stackAlign(m.arch),
        .dynamic = l.dynamic,
        .landing = l.pad_symbol,
        .why = &why,
    }, &t) catch |e| {
        if (e == error.Unsupported and why.len != 0) m.why = why;
        return e;
    };
    const x: Around = try .begin(l);
    try functype(m, name, &type_);
    try t.finish(params.len);
    try x.end(l);
}

test "floats keep their bits" {
    var buf: [40]u8 = undefined;
    const eq = std.testing.expectEqualStrings;
    try eq("0x1.800000p1", number(f32, u32, 0x4040_0000, &buf));
    try eq("-0x1.0000000000000p0", number(f64, u64, 0xbff0_0000_0000_0000, &buf));
    try eq("0x1.999999999999ap-4", number(f64, u64, 0x3fb9_9999_9999_999a, &buf));
    try eq("0x0.000002p-126", number(f32, u32, 1, &buf));
    try eq("-0", number(f64, u64, 1 << 63, &buf));
    try eq("-infinity", number(f32, u32, 0xff80_0000, &buf));
    try eq("nan:0x400000", number(f32, u32, 0x7fc0_0000, &buf));
}
