//! `-flto`: functions of C are copied to callers in other files.
//!
//! Every object gets a section `.sig_lto` with the small functions other files may call
//! (`opt.lto` has the format). When a program is made from several C files, Compilation.sig compiles
//! each of them, collects these sections and compiles once more with them (`Job.packages`). Then
//! `Inline` finds here what the file itself does not define.
//!
//! Only what means the same everywhere leaves a file: no static variables, no instructions as
//! text, no weak names. Static functions that are called go along inside of their callers.

const std = @import("std");
const opt = @import("sig_opt");
const ir = opt.ir;
const lto = opt.lto;
const whole = opt.whole;
const machine = @import("machine.sig");
const Inline = @import("Inline.sig");
const Module = @import("Module.sig");
const Error = Module.Error;
const none = ir.none;

const Lto = @This();

/// Functions of other files by their name for the linker.
names: std.StringHashMapUnmanaged(Entry) = .empty,
/// Names of this file.
links: std.StringHashMapUnmanaged(*Module.Global) = .empty,
/// What `callee` numbers stand for that this file does not declare.
callees: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
/// Functions of archives that were copied. Their members stay part of the program: more than these
/// functions may be in them, and what runs before `main`.
pulled: std.StringHashMapUnmanaged(void) = .empty,

pub const Pack = struct {
    symbols: []const lto.Symbol,
    kinds: []const lto.Kind,
    /// This file's number for each symbol: as a function to call, and behind those as an address.
    table: []u32,
};
const Entry = struct { pack: *Pack, archived: bool, body: lto.Packed, state: enum { unknown, no, yes } = .unknown, made: ?*const Inline.Fn = null };

pub fn deinit(x: *Lto, gpa: std.mem.Allocator) void {
    x.names.deinit(gpa);
    x.links.deinit(gpa);
    x.callees.deinit(gpa);
    x.pulled.deinit(gpa);
}

fn wrong(m: *Module) Error {
    return m.fail(0, "the functions of other files for -flto are damaged", .{});
}

/// Reads `m.packages`, once everything at file level is declared.
pub fn open(m: *Module) Error!void {
    const x = &m.lto;
    if (m.packages.len == 0 and m.archived.len == 0) return;
    for (m.globals.values()) |g| {
        const e = try x.links.getOrPut(m.gpa, g.link);
        if (!e.found_existing or !e.value_ptr.*.isDefined()) e.value_ptr.* = g;
    }
    try read(m, m.packages, false);
    // An object without a type for the name cannot ask for the member.
    if (!machine.isWasm(m.arch)) try read(m, m.archived, true);
}
fn read(m: *Module, bytes: []const u8, archived: bool) Error!void {
    const x = &m.lto;
    var in: lto.In = .{ .bytes = bytes };
    while (lto.Package.next(&in) catch return wrong(m)) |p| {
        // Another processor or system: nothing of it may be mixed with this.
        if (!std.mem.eql(u8, &p.key, &m.key)) continue;
        var r = lto.Reader.init(p) catch return wrong(m);
        var symbols: std.ArrayList(lto.Symbol) = .empty;
        while (r.symbol() catch return wrong(m)) |s| try symbols.append(m.arena, s);
        const kinds = try m.arena.alloc(lto.Kind, symbols.items.len);
        for (kinds, symbols.items) |*to, s| to.* = s.kind;
        const pack = try m.arena.create(Pack);
        pack.* = .{ .symbols = symbols.items, .kinds = kinds, .table = try m.arena.alloc(u32, 2 * kinds.len) };
        @memset(pack.table, none);
        while (r.function() catch return wrong(m)) |f| {
            if (kinds[f.symbol] != .callee) return wrong(m);
            const e = try x.names.getOrPut(m.gpa, symbols.items[f.symbol].name);
            if (e.found_existing) {
                // Nobody knows which one the linker will take.
                e.value_ptr.state = .no;
            } else e.value_ptr.* = .{ .pack = pack, .archived = archived, .body = f };
        }
    }
}

/// The function another file has for the symbol `sym`; `g` is its declaration, if there is one.
pub fn find(m: *Module, sym: u32, g: ?*const Module.Global) Error!?*const Inline.Fn {
    const x = &m.lto;
    if (x.names.count() == 0) return null;
    const link = if (g) |y| y.link else x.callees.get(sym) orelse return null;
    if (g) |y| if (y.kind != .function or y.def != null or y.weak or y.alias != null or y.ifunc != null or y.weakref != null or
        y.noinline_ or y.noreturn_ or y.returns_twice or y.naked or y.dllimport) return null;
    const e = x.names.getPtr(link) orelse return null;
    if (e.state == .unknown) {
        e.made = try make(m, e);
        e.state = if (e.made == null) .no else .yes;
    }
    return if (e.state == .yes) e.made else null;
}

fn make(m: *Module, e: *const Entry) Error!?*const Inline.Fn {
    if (e.body.wish != .always and e.body.cost > whole.max_cost) return null;
    var s: ir.Scratch = .{ .mem = try Inline.memory(m, e.body.body.len * 160 + (1 << 16)) };
    const b = lto.decode(e.body.body, &s, .int(machine.word(m.arch)), e.pack.kinds) catch |err| switch (err) {
        error.NoSpace, error.Unsupported => return null,
        error.Invalid => return wrong(m),
    };
    const n: u32 = @intCast(e.pack.symbols.len);
    const insts = try m.arena.dupe(ir.Inst, b.insts);
    for (insts) |*i| if ((i.op == .call or i.op == .sym) and i.aux != none) {
        const y = e.pack.symbols[i.aux];
        // A static thing of this file with the same name is another one.
        if (y.kind != .bytes) if (m.lto.links.get(y.name)) |g| {
            if (g.isLocal()) return null;
        } else if (machine.isWasm(m.arch)) {
            // Its type is not known.
            return null;
        };
        if (i.op == .sym) i.aux += n;
    };
    const k = try m.arena.create(Inline.Fn);
    k.* = .{
        .kept = .{
            .body = .{
                .insts = insts,
                .blocks = try m.arena.dupe(ir.Block, b.blocks),
                .extra = try m.arena.dupe(u32, b.extra),
                .slots = try m.arena.dupe(ir.Slot, b.slots),
            },
            .cost = e.body.cost,
            .id = m.numbered,
            .wish = e.body.wish,
        },
        .blobs = &.{},
        .outside = e.pack,
        .x86 = m.x86_all,
        .pulled = if (e.archived) e.pack.symbols[e.body.symbol].name else null,
    };
    m.numbered += 1;
    return k;
}

/// This file's numbers for what `k` names.
pub fn numbers(m: *Module, k: *const Inline.Fn) Error![]const u32 {
    const p = k.outside.?;
    const n = p.symbols.len;
    for (k.kept.body.insts) |*i| {
        if ((i.op != .call and i.op != .sym) or i.aux == none or p.table[i.aux] != none) continue;
        const y = p.symbols[i.aux % n];
        p.table[i.aux] = if (y.kind == .bytes)
            try m.constant(y.name, @as(u32, 1) << @intCast(y.log2_align))
        else if (i.op == .call) call: {
            if (m.lto.links.get(y.name)) |g| break :call try m.calleeOf(g);
            const s = try m.symNamed(y.name, false);
            try m.lto.callees.put(m.gpa, s, y.name);
            break :call s;
        } else if (m.lto.links.get(y.name)) |g|
            try m.symOf(g)
        else
            // It is in another file, and may be in a shared library.
            try m.symNamed(y.name, switch (m.format) {
                .elf => m.o.pic or m.o.pie,
                .macho => true,
                .coff => false,
            });
    }
    return p.table;
}

// ---- writing ----

const Writer = struct {
    b: lto.Builder,
    /// Twice a symbol of this file, plus one for its address, to the one of the package.
    known: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Of every symbol: its name for the linker.
    links: []const []const u8,
    /// Constants: "alignment:bytes".
    constants: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,
    /// Names nobody else knows.
    locals: std.StringHashMapUnmanaged(void) = .empty,
};

/// The section with what other files may copy.
pub fn write(m: *Module) Error!void {
    if (!m.o.optimize) return;
    const gpa = m.gpa;
    var w: Writer = .{ .b = .{ .symbols = .{ .mem = &.{} }, .functions = .{ .mem = &.{} } }, .links = undefined };
    defer {
        gpa.free(w.b.symbols.mem);
        gpa.free(w.b.functions.mem);
        w.known.deinit(gpa);
        w.constants.deinit(gpa);
        w.locals.deinit(gpa);
    }
    w.b.symbols.mem = try gpa.alloc(u8, 1 << 16);
    w.b.functions.mem = try gpa.alloc(u8, 1 << 19);
    // Before anything is named: functions nobody in this file calls have not been looked at.
    const list = try m.arena.dupe(*Module.Global, m.globals.values());
    for (list) |g| if (isShared(m, g)) try Inline.look(m, g);
    for (list) |g| if (g.isLocal()) try w.locals.put(gpa, g.link, {});
    var it = m.statics.valueIterator();
    while (it.next()) |s| try w.locals.put(gpa, s.*.link, {});
    var c = m.constants.iterator();
    while (c.next()) |e| try w.constants.put(gpa, e.value_ptr.*, e.key_ptr.*);
    for (list) |g| {
        if (!isShared(m, g) or g.kept == null) continue;
        // Copies of static functions may bring new symbols of text, which are not shared anyway.
        const links = try m.arena.alloc([]const u8, m.syms.items.len);
        @memset(links, "");
        var x = m.sym_index.iterator();
        while (x.next()) |e| links[e.value_ptr.*] = e.key_ptr.*[1..];
        w.links = links;
        break;
    }
    var any = false;
    for (list) |g| {
        if (!isShared(m, g)) continue;
        const k = g.kept orelse continue;
        while (true) {
            share(m, &w, g, k) catch |e| switch (e) {
                error.OutOfMemory, error.Reported => return e,
                // Something in it does not leave the file.
                error.Unsupported => {},
                error.NoSpace => {
                    // With this much room left it is the function itself that is too large.
                    const free = @min(w.b.symbols.mem.len - w.b.symbols.n, (w.b.functions.mem.len - w.b.functions.n) / 8);
                    if (free > 1 << 16 or w.b.functions.mem.len >= 1 << 28) break;
                    w.b.symbols.mem = try gpa.realloc(w.b.symbols.mem, 2 * w.b.symbols.mem.len);
                    w.b.functions.mem = try gpa.realloc(w.b.functions.mem, 2 * w.b.functions.mem.len);
                    continue;
                },
            };
            break;
        }
        any = any or w.b.nfunctions != 0;
    }
    if (!any) return;
    const mem = try gpa.alloc(u8, w.b.symbols.n + w.b.functions.n + 100);
    defer gpa.free(mem);
    var out: lto.Out = .{ .mem = mem };
    try w.b.finish(m.key, &out);
    switch (m.format) {
        // Linkers leave these out of what they make.
        .elf => if (machine.isWasm(m.arch)) try m.print("\t.section .sig_lto,\"\",@\n", .{}) else try m.print("\t.section .sig_lto,\"e\",{c}progbits\n", .{m.sigil()}),
        .coff => try m.print("\t.section .sig_lto,\"yn\"\n", .{}),
        .macho => try m.print("\t.section __DWARF,__sig_lto,regular,debug\n", .{}),
    }
    try m.writeBytes(out.slice());
}

/// Asks for the members of archives that functions were copied from.
pub fn end(m: *Module) Error!void {
    var it = m.lto.pulled.keyIterator();
    while (it.next()) |name| try m.print("\t.globl {s}\n", .{try m.quoted(name.*)});
}

fn isShared(m: *Module, g: *const Module.Global) bool {
    // The key of a package says what the processor of the file has.
    return !g.isLocal() and g.x86 == null and Inline.leavesOut(m, g) == 0 and Inline.isEligible(m, g);
}

/// Whether these registers are more than any call may change here. Calls count as what they may change;
/// where a copy ends up they are looked at again.
fn changesMore(m: *const Module, gp: u32, sse: u32) bool {
    const c = machine.clobbers(m.arch, m.abi);
    return ((gp & ~c.gp) | (sse & ~c.sse)) != 0;
}

fn share(m: *Module, w: *Writer, g: *const Module.Global, k: *const Inline.Fn) Error!void {
    if (k.blobs.len != 0 or changesMore(m, k.kept.gp, k.kept.sse) or !isName(g.link)) return error.Unsupported;
    const b = k.kept.body;
    // All functions are written: their memory is free.
    const insts: u32 = @intCast(2 * b.insts.len + 6000);
    const size = @as(usize, insts) * 300 + (1 << 16);
    if (m.mem.len < size) {
        m.gpa.free(m.mem);
        m.mem = &.{};
        m.mem = try m.gpa.alignedAlloc(u8, .@"16", size);
    }
    var s: ir.Scratch = .{ .mem = m.mem };
    var f: ir.Func = try .init(&s, .{ .insts = insts, .blocks = insts / 4 + @as(u32, @intCast(b.blocks.len)), .extra = insts + @as(u32, @intCast(b.extra.len)), .slots = insts / 4 + @as(u32, @intCast(b.slots.len)) });
    @memcpy(f.insts[0..b.insts.len], b.insts);
    @memcpy(f.blocks[0..b.blocks.len], b.blocks);
    @memcpy(f.extra[0..b.extra.len], b.extra);
    @memcpy(f.slots[0..b.slots.len], b.slots);
    f.n = @intCast(b.insts.len);
    f.nb = @intCast(b.blocks.len);
    f.ne = @intCast(b.extra.len);
    f.ns = @intCast(b.slots.len);
    f.ptr = .int(machine.word(m.arch));
    f.big = m.arch.isBig();
    f.apart = false;
    f.has_call = true;
    // Static functions have no name out there.
    var host: Inline.Host = .{ .m = m, .only_local = true, .x86 = m.x86_all };
    whole.run(&f, &s, k.kept.id, .{ .small = m.o.small, .growth = 3000 }, &host) catch |e| return host.failure orelse e;
    if (changesMore(m, host.gp, host.sse)) return error.Unsupported;

    const n: u32 = @intCast(w.links.len);
    const table = try s.fill(u32, 2 * @as(usize, n), none);
    for (f.insts[0..f.n]) |*i| {
        // The type of a call by address has a number of this file.
        if (i.op == .call and i.block != none and i.aux == none and machine.isWasm(m.arch)) return error.Unsupported;
        if ((i.op != .call and i.op != .sym) or i.aux == none or i.block == none) continue;
        if (i.aux >= n) return error.Unsupported;
        const is_address = i.op == .sym;
        table[i.aux + if (is_address) n else 0] = try symbolOf(m, w, i.aux, is_address);
        if (is_address) i.aux += n;
    }
    const own = opt.inliner.body(&f);
    const body: opt.inliner.Body = .{
        .insts = try m.arena.dupe(ir.Inst, own.insts),
        .blocks = try m.arena.dupe(ir.Block, own.blocks),
        .extra = try m.arena.dupe(u32, own.extra),
        .slots = try m.arena.dupe(ir.Slot, own.slots),
    };
    try opt.optimize(&f, &s, .{});
    const cost = whole.cost(&f);
    if (k.kept.wish != .always and cost > whole.max_cost) return;
    const name = try add(m, w, (1 << 40) | @as(u64, g.number), .{ .kind = .callee, .name = g.link });
    s.pos = 0;
    // The table has to stay.
    const numbers_ = try m.arena.dupe(u32, table);
    try w.b.function(&s, name, &.{ .body = body, .cost = cost, .id = 0, .wish = k.kept.wish }, .int(machine.word(m.arch)), numbers_);
}

fn isName(x: []const u8) bool {
    if (x.len == 0) return false;
    for (x) |c| if (c < ' ' or c == '"' or c == '\\' or c == 0x7f) return false;
    return true;
}

/// The package's symbol for one of this file.
fn symbolOf(m: *Module, w: *Writer, sym: u32, is_address: bool) Error!u32 {
    const key = 2 * @as(u64, sym) + @intFromBool(is_address);
    if (w.known.get(key)) |x| return x;
    const y = m.syms.items[sym];
    if (y.kind == .blob or (m.format == .coff and y.kind == .indirect)) return error.Unsupported;
    if (w.constants.get(sym)) |text| {
        if (!is_address) return error.Unsupported;
        const colon = std.mem.findScalar(u8, text, ':').?;
        const al = std.fmt.parseInt(u32, text[0..colon], 10) catch return error.Unsupported;
        if (!std.math.isPowerOfTwo(al) or al > 4096) return error.Unsupported;
        return add(m, w, key, .{ .kind = .bytes, .log2_align = @intCast(@ctz(al)), .name = text[colon + 1 ..] });
    }
    const link = w.links[sym];
    if (!isName(link) or w.locals.contains(link)) return error.Unsupported;
    // Labels of this file: data of reports.
    if (std.mem.startsWith(u8, link, if (m.format == .macho) "L" else ".L")) return error.Unsupported;
    if (m.inl.globals.get(sym)) |g| if (g.weakref != null or (g.weak and !g.isDefined()) or g.dllimport or g.thread_local) return error.Unsupported;
    return add(m, w, key, .{ .kind = if (is_address) .address else .callee, .name = link });
}
fn add(m: *Module, w: *Writer, key: u64, x: lto.Symbol) Error!u32 {
    const e = try w.known.getOrPut(m.gpa, key);
    if (e.found_existing) return e.value_ptr.*;
    errdefer _ = w.known.remove(key);
    e.value_ptr.* = try w.b.symbol(x);
    return e.value_ptr.*;
}
