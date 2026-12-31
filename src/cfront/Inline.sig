//! Small C functions are copied to where they are called (`opt.whole`).
//!
//! A callee is lowered a first time when somebody calls it, and kept as it was built. It is only
//! made for itself when a call or its address is left in some function (`needLeft`), so a
//! `static inline` function of a header leaves nothing behind where every call got a copy.
//!
//! Symbols have the same numbers in the whole file; only instructions as text are new in every
//! function. cxx/inline.sig in zpm does the same for C++.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const whole = opt.whole;
const machine = @import("machine.sig");
const Lower = @import("Lower.sig");
const Lto = @import("Lto.sig");
const Module = @import("Module.sig");
const Error = Module.Error;

const Inline = @This();

/// Memory for the functions that are looked at; `Module.mem` belongs to the one being made.
mem: []align(16) u8 = &.{},
/// Every symbol's own number, but for text while a copy with it is made.
same: std.ArrayList(u32) = .empty,
changed: []const Blob = &.{},
/// `Module.symOf` and `calleeOf` leave it to `needLeft` to say what is needed.
later: bool = false,
/// What symbols stand for.
globals: std.AutoHashMapUnmanaged(u32, *Module.Global) = .empty,
/// How often the file names its static functions, but for their declarations.
uses: std.StringHashMapUnmanaged(u32) = .empty,
/// Data of reports in the functions that are kept.
data: std.ArrayList(u8) = .empty,
counted: bool = false,

const Blob = struct { sym: u32, text: []const u8 };
pub const Fn = struct {
    kept: whole.Kept,
    blobs: []const Blob,
    /// From another file: its symbols.
    outside: ?*const Lto.Pack = null,
    /// Its name for the linker, if it is in an archive.
    pulled: ?[]const u8 = null,
    leaves_out: u3 = 0,
    /// What of an x86 it may use.
    x86: opt.x86_lower.Set = .{},
};

pub fn deinit(x: *Inline, gpa: std.mem.Allocator) void {
    gpa.free(x.mem);
    x.same.deinit(gpa);
    x.globals.deinit(gpa);
    x.uses.deinit(gpa);
    x.data.deinit(gpa);
}

/// At least `size` bytes for a function that is only looked at.
pub fn memory(m: *Module, size: usize) Error![]align(16) u8 {
    if (m.inl.mem.len < size) {
        m.gpa.free(m.inl.mem);
        m.inl.mem = &.{};
        m.inl.mem = try m.gpa.alignedAlloc(u8, .@"16", size);
    }
    return m.inl.mem;
}

/// Whether the function that runs is this one, and may be copied.
pub fn isEligible(m: *const Module, g: *const Module.Global) bool {
    if (g.kind != .function or g.def == null or g.noinline_ or g.noreturn_ or g.naked or g.interrupt or g.returns_twice) return false;
    if (g.alias != null or g.ifunc != null or g.weakref != null) return false;
    if (g.isLocal()) return true;
    // The linker may take another one, or in a shared library the loader.
    if (g.weak or g.selectany) return false;
    return m.format != .elf or machine.isWasm(m.arch) or !m.o.pic or m.o.pie or (g.visibility orelse m.o.visibility) != .default;
}

/// What this file watches or protects its functions with and `g` does not want: such code and other code
/// are not mixed, unless one has to be copied.
pub fn leavesOut(m: *const Module, g: *const Module.Global) u3 {
    var r: u3 = 0;
    if (m.o.tsan and g.no_tsan) r |= 1;
    if (m.o.coverage.any() and g.no_coverage) r |= 2;
    if (m.protect != null and g.unprotected) r |= 4;
    return r;
}

/// Whether one copy is all that is needed of `g`. It only says how large the copy may be, so a name
/// that means something else somewhere does no harm.
fn isOnce(m: *Module, g: *const Module.Global) Error!bool {
    if (!g.static or g.used or g.constructor != null or g.destructor != null) return false;
    const x = &m.inl;
    const ids = m.tree.tokens.items(.id);
    if (!x.counted) {
        x.counted = true;
        for (m.globals.values()) |y| if (y.static and y.kind == .function and y.def != null) try x.uses.put(m.gpa, y.name, 0);
        var depth: u32 = 0;
        for (ids, 0..) |id, t| switch (id) {
            .l_brace => depth += 1,
            .r_brace => depth -|= 1,
            .identifier, .extended_identifier => {
                // Outside of braces a name in front of a parenthesis is declared there.
                if (depth == 0 and t + 1 < ids.len and ids[t + 1] == .l_paren) continue;
                if (x.uses.getPtr(m.tree.tokSlice(@intCast(t)))) |n| n.* += 1;
            },
            else => {},
        };
    }
    return x.uses.get(g.name) == 1;
}

/// Lowers `g` once, only to see whether its callers want a copy.
pub fn look(m: *Module, g: *Module.Global) Error!void {
    if (g.looked_at) return;
    g.looked_at = true;
    if (!isEligible(m, g)) return;
    const body = m.bodyTokens(g.def.?);
    const tokens = body[1] - body[0];
    if (tokens > @as(u32, if (g.always_inline) 20_000 else if (try isOnce(m, g)) 8000 else 2500)) return;
    const why = m.why;
    defer m.why = why;
    const insts = @max(4000, tokens * 8);
    // What it writes would be taken back with the text of the caller, but others may get copies too.
    const text = m.out.writer.end;
    defer m.out.writer.end = text;
    Lower.keepFunction(m, g, insts) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // It is called as before, and says then what is wrong with it.
        error.Reported => m.problem = null,
        error.NoSpace, error.Unsupported => {},
    };
    if (g.kept != null) try m.inl.data.appendSlice(m.gpa, m.out.written()[text..]);
}

/// Keeps the function in `l`, which is as it was built, if a caller may want it.
pub fn keep(l: *Lower, g: *Module.Global, s: *ir.Scratch) Error!void {
    const m = l.m;
    const f = l.f;
    if (l.dynamic or l.va.on or l.volatile_locals or l.pads != null) return;
    // At its end it clears the upper halves of all registers (`x86_vectors.leave`), its caller's too.
    if (m.x86.has(.avx) and !m.x86_all.has(.avx)) return;
    const wish: whole.Wish = if (g.always_inline) .always else if (g.any_inline) .hinted else .plain;
    const once = try isOnce(m, g);
    if (f.n > @as(u32, if (wish == .always) whole.max_always else if (once) 4 * whole.max_insts else whole.max_insts)) return;
    var blobs: std.ArrayList(Blob) = .empty;
    for (f.insts[0..f.n]) |*i| {
        // It asks about its own call.
        if (i.op == .frame) return;
        if (i.op != .call or i.aux == ir.none) continue;
        const y = m.syms.items[i.aux];
        if (y.kind != .blob) continue;
        if (!whole.isMovable(y.text)) return;
        try blobs.append(m.arena, .{ .sym = i.aux, .text = y.text });
    }
    const k = try m.arena.create(Fn);
    k.* = .{
        .kept = .{
            .body = undefined,
            .cost = 0,
            .id = numberOf(m, g),
            .wish = wish,
            .once = once,
            .gp = l.touched_gp,
            .sse = l.touched_sse,
        },
        .blobs = blobs.items,
        .leaves_out = leavesOut(m, g),
        .x86 = m.x86,
    };
    const b = opt.inliner.body(f);
    const insts = try m.arena.dupe(ir.Inst, b.insts);
    const blocks = try m.arena.dupe(ir.Block, b.blocks);
    const extra = try m.arena.dupe(u32, b.extra);
    const slots = try m.arena.dupe(ir.Slot, b.slots);
    if (wish != .always) {
        try opt.optimize(f, s, .{});
        k.kept.cost = whole.cost(f);
        g.never_returns = whole.neverReturns(f);
        if (k.kept.cost > @as(u32, if (once) whole.max_once else whole.max_cost)) return;
    }
    k.kept.body = .{ .insts = insts, .blocks = blocks, .extra = extra, .slots = slots };
    g.kept = k;
}

fn numberOf(m: *Module, g: *Module.Global) u32 {
    if (g.number == ir.none) {
        g.number = m.numbered;
        m.numbered += 1;
    }
    return g.number;
}

/// Puts copies in place of the calls in `l` that are worth it.
pub fn run(l: *Lower, g: *Module.Global, s: *ir.Scratch) Error!void {
    if (!l.f.has_call) return;
    var host: Host = .{ .m = l.m, .leaves_out = leavesOut(l.m, g), .x86 = l.m.x86 };
    defer {
        l.touched_gp |= host.gp;
        l.touched_sse |= host.sse;
    }
    whole.run(l.f, s, numberOf(l.m, g), .{ .small = l.m.o.small }, &host) catch |e| return host.failure orelse e;
}

pub const Host = struct {
    m: *Module,
    /// Registers that text in the copies writes.
    gp: u32 = 0,
    sse: u32 = 0,
    /// Only functions no other file can name, and those that have to be copied.
    only_local: bool = false,
    leaves_out: u3 = 0,
    /// What of an x86 the caller may use: a function that needs more is called.
    x86: opt.x86_lower.Set,
    /// What `ir.Error` has no name for.
    failure: ?Error = null,

    pub fn find(h: *Host, sym: u32) ir.Error!?*const whole.Kept {
        return h.search(sym) catch |e| {
            h.failure = e;
            return error.Unsupported;
        };
    }
    fn search(h: *Host, sym: u32) Error!?*const whole.Kept {
        const m = h.m;
        const g = m.inl.globals.get(sym);
        if (g) |x| if (h.only_local and !x.isLocal() and !x.always_inline) return null;
        if (g) |x| try look(m, x);
        const k = (if (g) |x| x.kept else null) orelse (if (h.only_local) null else try Lto.find(m, sym, g)) orelse return null;
        if (k.kept.wish != .always and (!m.o.inlining or k.leaves_out != h.leaves_out)) return null;
        if (h.x86.lacks(k.x86) != null) return null;
        return &k.kept;
    }
    pub fn isEnd(h: *Host, sym: u32) bool {
        return if (h.m.inl.globals.get(sym)) |g| g.never_returns else false;
    }
    /// C has no landing pads.
    pub fn isQuiet(_: *Host, _: u32) bool {
        return false;
    }
    pub fn symbols(h: *Host, k: *const whole.Kept) ir.Error![]const u32 {
        const x = &h.m.inl;
        const of: *const Fn = @alignCast(@fieldParentPtr("kept", k));
        if (of.pulled) |name| h.m.lto.pulled.put(h.m.gpa, name, {}) catch |e| {
            h.failure = e;
            return error.Unsupported;
        };
        return (if (of.outside != null) Lto.numbers(h.m, of) else h.numbers(of, x)) catch |e| {
            h.failure = e;
            return error.Unsupported;
        };
    }
    fn numbers(h: *Host, of: *const Fn, x: *Inline) Error![]const u32 {
        const m = h.m;
        for (x.changed) |y| x.same.items[y.sym] = y.sym;
        x.changed = &.{};
        const known = m.syms.items.len;
        try x.same.ensureTotalCapacity(m.gpa, known);
        while (x.same.items.len < known) x.same.appendAssumeCapacity(@intCast(x.same.items.len));
        x.changed = of.blobs;
        for (of.blobs) |y| x.same.items[y.sym] = try m.blob(y.text);
        return x.same.items;
    }
    pub fn took(h: *Host, k: *const whole.Kept) void {
        h.gp |= k.gp;
        h.sse |= k.sse;
    }
};

/// What the finished function in `f` names has to be made.
pub fn needLeft(m: *Module, f: *const ir.Func) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != ir.none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if ((i.op != .call and i.op != .sym) or i.aux == ir.none) continue;
            if (m.inl.globals.get(i.aux)) |g| try m.need(g);
        }
    }
}
