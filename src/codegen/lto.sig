//! `-flto`: small functions go from C and C++ to Sig, and those that Sig exports go the other way.
//! They travel as in the section `.sig_lto` (cfront/Lto.sig, `opt.lto`); Compilation/Lto.sig says when.
//!
//! What is C's is decoded here once, before code is generated for the first function of Sig:
//! `Inliner.run` then finds it by the name of an `extern fn`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const opt = @import("sig_opt");
const ir = opt.ir;
const lto = opt.lto;
const whole = opt.whole;
const front = @import("opt.sig");
const Inliner = front.Inliner;
const Sym = front.Sym;
const InternPool = @import("../InternPool.sig");
const Module = @import("../Module.sig");
const Zcu = @import("../Zcu.sig");
const none = ir.none;

const build_options = @import("build_options");
/// Whether this compiler reads C itself.
const have = @hasDecl(build_options, "have_assembler") and build_options.have_assembler;

/// C's functions by their names in C.
pub const Outside = struct {
    names: std.StringHashMapUnmanaged(Entry) = .empty,
    /// What the names and bodies are in.
    arena: ?std.heap.ArenaAllocator = null,

    pub const Entry = struct {
        kept: Inliner.Kept,
        key: lto.Key,
        /// Two files have one, and nobody knows which the linker takes.
        twice: bool = false,
    };

    pub fn deinit(x: *Outside, gpa: Allocator) void {
        x.names.deinit(gpa);
        if (x.arena) |*a| a.deinit();
    }
    /// `keys`: of the caller's module.
    pub fn find(x: *const Outside, name: []const u8, keys: *const Keys) ?*const Inliner.Kept {
        const e = x.names.getPtr(name) orelse return null;
        if (e.twice) return null;
        for (keys) |*k| if (std.mem.eql(u8, k, &e.key)) return &e.kept;
        return null;
    }
};

/// What C's packages may be called whose code this module may have: there are the machine and its
/// features in it, and two things about C that Sig has no word for.
pub const Keys = [4]lto.Key;
pub fn keysOf(mod: *const Module) Keys {
    if (comptime !have) unreachable;
    const cfront = @import("../cfront/cfront.sig");
    const target = &mod.resolved_target.result;
    var r: Keys = undefined;
    for (&r, 0..) |*k, i| k.* = cfront.keyOf(target, &target.cpu, cfront.strict(&target.cpu), i & 1 != 0, i & 2 != 0);
    return r;
}

/// Whether functions go from one language to the other at all: WebAssembly's calls have types that a
/// package does not name.
pub fn works(target: *const std.Target) bool {
    return have and !target.cpu.arch.isWasm() and target.cpu.arch != .bpfel and target.cpu.arch != .bpfeb;
}

/// `link` as C writes it.
fn nameInC(target: *const std.Target, link: []const u8) ?[]const u8 {
    if (target.ofmt != .macho) return link;
    return std.mem.cutPrefix(u8, link, "_");
}

/// Reads packages. Where they are damaged C's compiler says so; here nothing more is taken.
pub fn take(in: *Inliner, pt: Zcu.PerThread, bytes: []const u8) Allocator.Error!void {
    const gpa = pt.zcu.gpa;
    const target = pt.zcu.comp.getTarget();
    if (!works(target)) return;
    if (in.outside.arena == null) in.outside.arena = .init(gpa);
    const arena = in.outside.arena.?.allocator();
    var from: lto.In = .{ .bytes = bytes };
    while (lto.Package.next(&from) catch return) |p| {
        var r = lto.Reader.init(p) catch return;
        var symbols: std.ArrayList(lto.Symbol) = .empty;
        defer symbols.deinit(gpa);
        while (r.symbol() catch return) |s| try symbols.append(gpa, s);
        const kinds = try gpa.alloc(lto.Kind, symbols.items.len);
        defer gpa.free(kinds);
        for (kinds, symbols.items) |*to, s| to.* = s.kind;
        // Each symbol as Sig has it, when somebody asked.
        const known = try gpa.alloc(?Sym, symbols.items.len);
        defer gpa.free(known);
        @memset(known, null);
        while (r.function() catch return) |f| {
            if (kinds[f.symbol] != .callee) return;
            const name = nameInC(target, symbols.items[f.symbol].name) orelse continue;
            if (in.outside.names.getPtr(name)) |e| {
                e.twice = true;
                continue;
            }
            const k = decode(pt, arena, &f, symbols.items, kinds, known) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return,
                error.NoSpace, error.Unsupported => continue,
            };
            try in.outside.names.put(gpa, try arena.dupe(u8, name), .{ .kept = k, .key = p.key });
        }
    }
}

fn decode(pt: Zcu.PerThread, arena: Allocator, p: *const lto.Packed, symbols: []const lto.Symbol, kinds: []const lto.Kind, known: []?Sym) (Allocator.Error || error{ Invalid, NoSpace, Unsupported })!Inliner.Kept {
    const gpa = pt.zcu.gpa;
    const target = pt.zcu.comp.getTarget();
    if (p.cost > whole.max_cost) return error.Unsupported;
    const mem = try gpa.alignedAlloc(u8, .@"16", p.body.len * 160 + (1 << 16));
    defer gpa.free(mem);
    var s: ir.Scratch = .{ .mem = mem };
    const b = try lto.decode(p.body, &s, .int(@divExact(target.ptrBitWidth(), 8)), kinds);
    var syms: std.ArrayList(Sym) = .empty;
    // The body's own number for each symbol of the package.
    const number = try s.fill(u32, symbols.len, none);
    for (@constCast(b.insts)) |*i| {
        if ((i.op != .call and i.op != .sym) or i.aux == none) continue;
        if (number[i.aux] == none) {
            number[i.aux] = @intCast(syms.items.len);
            if (known[i.aux] == null) known[i.aux] = try symbolOf(pt, arena, &symbols[i.aux]);
            try syms.append(arena, known[i.aux].?);
        }
        i.aux = number[i.aux];
    }
    return .{
        .body = .{
            .insts = try arena.dupe(ir.Inst, b.insts),
            .blocks = try arena.dupe(ir.Block, b.blocks),
            .extra = try arena.dupe(u32, b.extra),
            .slots = try arena.dupe(ir.Slot, b.slots),
        },
        .syms = syms.items,
        .cost = p.cost,
        .call_align = @max(8, target.stackAlignment()),
        .mod = null,
    };
}

fn symbolOf(pt: Zcu.PerThread, arena: Allocator, x: *const lto.Symbol) (Allocator.Error || error{Unsupported})!Sym {
    const comp = pt.zcu.comp;
    switch (x.kind) {
        .callee => return .{ .name = try arena.dupe(u8, nameInC(comp.getTarget(), x.name) orelse return error.Unsupported) },
        // How far away it is depends on the linker, which the back ends ask only about what Sig declares.
        .address => return error.Unsupported,
        .bytes => {
            const ty = try pt.arrayType(.{ .len = x.name.len, .child = .u8_type });
            const text = try pt.zcu.intern_pool.getOrPutString(comp.gpa, comp.io, pt.tid, x.name, .maybe_embedded_nulls);
            const val = try pt.intern(.{ .aggregate = .{ .ty = ty.toIntern(), .storage = .{ .bytes = text } } });
            const ptr = try pt.ptrType(.{
                .child = ty.toIntern(),
                .flags = .{ .is_const = true, .alignment = .fromByteUnits(@as(u64, 1) << @intCast(x.log2_align)) },
            });
            return .{ .uav = .{ .val = val, .orig_ty = ptr.toIntern() } };
        },
    }
}

/// Finds out which functions other languages can name, for `Inliner.summarize`.
pub fn findExports(in: *Inliner, zcu: *Zcu) Allocator.Error!void {
    const comp = zcu.comp;
    if (!works(comp.getTarget())) return;
    // In a library that the program's loader puts in place another one may come before it.
    if (comp.config.output_mode == .Lib) return;
    for (zcu.single_exports.values()) |i| try one(in, zcu, i);
    for (zcu.multi_exports.values()) |r| for (0..r.len) |k| try one(in, zcu, @fromBackingInt(@intCast(r.index + k)));
}
fn one(in: *Inliner, zcu: *Zcu, i: Zcu.Export.Index) Allocator.Error!void {
    const x = i.ptr(zcu);
    if (x.opts.linkage != .strong) return;
    const nav = switch (x.exported) {
        .nav => |n| n,
        .uav => return,
    };
    const e = try in.exports.getOrPut(zcu.gpa, nav);
    if (!e.found_existing) e.value_ptr.* = .{ .name = x.opts.name };
}

/// The packages of what Sig exports. The caller frees them.
pub fn give(in: *Inliner, zcu: *Zcu) Allocator.Error![]u8 {
    const gpa = zcu.gpa;
    var size: usize = 1 << 16;
    while (true) : (size *= 2) {
        const mem = try gpa.alloc(u8, 3 * size);
        defer gpa.free(mem);
        return write(in, zcu, size, mem) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoSpace => if (size < 1 << 26) continue else return gpa.alloc(u8, 0),
        };
    }
}
fn write(in: *Inliner, zcu: *Zcu, size: usize, mem: []u8) (Allocator.Error || error{NoSpace})![]u8 {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const target = zcu.comp.getTarget();
    const ptr: ir.Ty = .int(@divExact(target.ptrBitWidth(), 8));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Every module has its own processor features: a package for each.
    var done: std.array_hash_map.Auto(*const Module, void) = .empty;
    defer done.deinit(gpa);
    for (in.exports.values()) |*x| if (x.kept) |k| try done.put(gpa, k.mod.?, {});
    for (done.keys()) |mod| {
        if (mod.sanitize_thread or mod.fuzz) continue;
        var b: lto.Builder = .{ .symbols = .{ .mem = mem[0..size] }, .functions = .{ .mem = mem[size..][0..size] } };
        var numbers: std.StringHashMapUnmanaged(u32) = .empty;
        defer numbers.deinit(gpa);
        var names: std.heap.ArenaAllocator = .init(gpa);
        defer names.deinit();
        for (in.exports.values()) |*x| {
            const k = x.kept orelse continue;
            if (k.mod.? != mod) continue;
            function(in, ip, target, ptr, &b, &numbers, names.allocator(), x.name.toSlice(ip), k) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoSpace => return error.NoSpace,
                // Something in it has no name for others.
                error.Unsupported => {},
            };
        }
        if (b.nfunctions == 0) continue;
        for (keysOf(mod)) |key| {
            var o: lto.Out = .{ .mem = mem[2 * size ..] };
            b.finish(key, &o) catch return error.NoSpace;
            try out.appendSlice(gpa, o.slice());
        }
    }
    return out.toOwnedSlice(gpa);
}

fn function(
    in: *const Inliner,
    ip: *const InternPool,
    target: *const std.Target,
    ptr: ir.Ty,
    b: *lto.Builder,
    numbers: *std.StringHashMapUnmanaged(u32),
    names: Allocator,
    name: []const u8,
    k: *const Inliner.Kept,
) (Allocator.Error || ir.Error)!void {
    const gpa = names;
    const of = try gpa.alloc(u32, k.syms.len);
    @memset(of, none);
    for (k.body.insts) |*i| {
        // Addresses of data stay here.
        if (i.op == .sym) return error.Unsupported;
        if (i.op != .call or i.aux == none or of[i.aux] != none) continue;
        const to: []const u8 = switch (k.syms[i.aux]) {
            .name => |n| n,
            .nav => |nav| if (in.exports.get(nav)) |y| y.name.toSlice(ip) else if (ip.getNav(nav).getExtern(ip)) |y|
                (if (y.linkage == .strong and !y.is_dll_import and !y.is_threadlocal) y.name.toSlice(ip) else return error.Unsupported)
            else
                return error.Unsupported,
            else => return error.Unsupported,
        };
        of[i.aux] = try symbol(b, numbers, names, target, to);
    }
    const own = try symbol(b, numbers, names, target, name);
    const mem = try gpa.alignedAlloc(u8, .@"16", k.body.insts.len * 200 + k.body.extra.len * 16 + k.body.blocks.len * 200 + (1 << 16));
    var s: ir.Scratch = .{ .mem = mem };
    try b.function(&s, own, &.{ .body = k.body, .cost = k.cost, .id = 0 }, ptr, of);
}
fn symbol(b: *lto.Builder, numbers: *std.StringHashMapUnmanaged(u32), names: Allocator, target: *const std.Target, name: []const u8) (Allocator.Error || ir.Error)!u32 {
    for (name) |c| if (c < ' ' or c == '"' or c == '\\' or c == 0x7f) return error.Unsupported;
    if (name.len == 0) return error.Unsupported;
    const link = if (target.ofmt == .macho) try std.fmt.allocPrint(names, "_{s}", .{name}) else name;
    if (numbers.get(link)) |n| return n;
    const n = try b.symbol(.{ .kind = .callee, .name = link });
    try numbers.put(names, link, n);
    return n;
}
