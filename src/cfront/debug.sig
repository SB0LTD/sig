//! What debuggers want to know about a C file, as the tables of zpm's `pdb.model`: functions with
//! their blocks, parameters and variables, the variables of the program, and every type they lead
//! to. zpm writes them as DWARF or, for Windows, as CodeView.
//!
//! A function is added when its code is written, everything else at the end. The places of variables
//! are those in the frame, or for optimized x86-64 and ARM64 what the optimizer says of them; the
//! other processors show there only what it has kept in the frame.

const std = @import("std");
const aro = @import("aro");
const pdb = @import("sig_pdb");
const model = pdb.model;
const Tree = aro.Tree;
const Node = Tree.Node;
const QualType = aro.QualType;
const Module = @import("Module.sig");
const Lower = @import("Lower.sig");
const machine = @import("machine.sig");
const Error = Module.Error;
const none = model.none;

pub const Scope = model.Scope;
pub const Mark = model.Mark;
pub const Point = model.Point;

/// A variable or parameter as Lower.sig finds it.
pub const Name = struct { node: Node.Index, tok: Tree.TokenIndex, name: []const u8, qt: QualType, scope: u32, kind: enum { parameter, local, static } };

/// Of CodeView; null: a processor of which it knows nothing.
pub fn cpuOf(arch: Module.Arch) ?pdb.cv.Cpu {
    return switch (arch) {
        .x86 => .x86,
        .x86_64 => .x64,
        .arm, .thumb => .arm,
        .aarch64 => .arm64,
        else => null,
    };
}

pub const Debug = struct {
    m: *Module,
    functions: std.ArrayList(model.Function) = .empty,
    scopes: std.ArrayList(model.Scope) = .empty,
    ranges: std.ArrayList(model.Range) = .empty,
    variables: std.ArrayList(model.Variable) = .empty,
    /// Of variables that move.
    pieces: std.ArrayList(model.Piece) = .empty,
    points: std.ArrayList(model.Point) = .empty,
    globals: std.ArrayList(model.Global) = .empty,
    types: std.ArrayList(model.Type) = .empty,
    members: std.ArrayList(model.Member) = .empty,
    params: std.ArrayList(u32) = .empty,
    numbers: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// The tree has a type of its own for each `int *`.
    derived: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    /// Structs, unions and enumerations whose members are not looked at yet.
    open: std.ArrayList(struct { u32, QualType }) = .empty,

    const Key = struct { kind: model.Type.Kind, of: u32, count: u64, known: bool, cv: u2 };

    /// The code of the function in `l` is written: it is the last one in `m.ranges`.
    pub fn function(d: *Debug, l: *const Lower) Error!void {
        const m = d.m;
        const a = m.arena;
        const g = l.g;
        const r = m.ranges.items[m.ranges.items.len - 1];
        var f: model.Function = .{
            .name = g.name,
            .link = g.link,
            .external = !g.isLocal(),
            .no_return = g.noreturn_,
            .optimized = m.o.optimize,
            .start = r.start,
            .end = r.end,
            .group = if (g.selectany and m.format == .coff) g.link else "",
            .first_scope = @intCast(d.scopes.items.len),
            .first = @intCast(d.variables.items.len),
        };
        try d.at(&f, g.tok);
        if (l.f.built) |x| f.frame = .{ .size = x.size, .saved = x.saved, .reg = l.f.slots_at.reg };
        if (m.o.debug_types) {
            f.type = try d.number(g.qt);
            try d.scopes.appendSlice(a, l.debug_scopes.items);
            const scopes = d.scopes.items[f.first_scope..];
            for (scopes, 0..) |*s, i| {
                s.first = @intCast(d.ranges.items.len);
                // The first is the function.
                if (i != 0) try model.rangesOf(scopes, @intCast(i), l.marks.items, r.end, Ranges{ .d = d });
                s.n = @intCast(d.ranges.items.len - s.first);
            }
            f.scopes = @intCast(scopes.len);
            const first_point: u32 = @intCast(d.points.items.len);
            try d.points.appendSlice(a, l.points.items);
            for (l.names.items) |*x| {
                var v: model.Variable = .{
                    .name = x.name,
                    .type = try d.number(x.qt),
                    .scope = x.scope,
                    .parameter = x.kind == .parameter,
                    .place = if (x.kind == .static) blk: {
                        // One that nobody uses is not made.
                        const s = m.statics.get(x.node) orelse continue;
                        break :blk if (s.thread_local) .gone else .{ .static = s.link };
                    } else try d.place(l, l.locals.get(x.node) orelse continue, x.qt.sizeofOrNull(m.comp) orelse 0, first_point),
                };
                try d.at(&v, x.tok);
                try d.variables.append(a, v);
            }
            f.n = @intCast(d.variables.items.len - f.first);
        }
        try d.functions.append(a, f);
    }
    const Ranges = struct {
        d: *Debug,

        pub fn add(x: Ranges, r: model.Range) Error!void {
            try x.d.ranges.append(x.d.m.arena, r);
        }
    };

    const Pieces = struct {
        d: *Debug,

        pub fn add(x: Pieces, y: model.Piece) Error!void {
            try x.d.pieces.append(x.d.m.arena, y);
        }
        /// Names that need quotes are left out.
        pub fn symbol(x: Pieces, s: u32) ?[]const u8 {
            const y = &x.d.m.syms.items[s];
            return if (y.kind == .direct and y.text.len != 0 and y.text[0] != '"') y.text else null;
        }
    };

    /// `size`: of the variable; `point`: the number of the first point of the function.
    fn place(d: *Debug, l: *const Lower, x: Lower.Local, size: u64, point: u32) Error!model.Place {
        var slots = l.f.slots_at;
        var frame = l.f.frame_at;
        // `alloca` moves the stack pointer: these processors keep its old value in another register.
        if (l.dynamic) if (machine.base(l.m.arch)) |r| {
            if (frame.reg == slots.reg) frame.reg = r;
            slots.reg = r;
        };
        switch (x) {
            .slot, .pointer => |k| {
                const s = &l.f.slots[k];
                if (s.apart) {
                    const first: u32 = @intCast(d.pieces.items.len);
                    const n = try model.piecesOf(l.f, k, .{ .reg = slots.reg, .off = slots.off }, point, Pieces{ .d = d });
                    if (n == 0) return .gone;
                    return .{ .pieces = .{ .first = first, .n = n, .size = if (x == .slot) @intCast(@min(size, s.size)) else s.size, .behind = x == .pointer } };
                }
                if (slots.reg == none or !s.used) return .gone;
                const to: model.Place.At = .{ .reg = slots.reg, .off = slots.off + s.off };
                return if (x == .slot) .{ .memory = to } else .{ .behind = to };
            },
            // Its address is not a sum: it is rounded up.
            .aligned => return .gone,
            .caller => |off| return if (frame.reg == none) .gone else .{ .memory = .{ .reg = frame.reg, .off = frame.off + off } },
        }
    }

    /// Where the source says it.
    fn at(d: *Debug, to: anytype, tok: Tree.TokenIndex) Error!void {
        const p = d.m.tree.tokens.items(.loc)[tok];
        if (p.id.index == .generated or p.id.index == .unused) return;
        to.file = try d.m.fileNumber(p.id);
        to.line = p.line;
    }

    // Types.

    fn add(d: *Debug, t: model.Type) Error!u32 {
        try d.types.append(d.m.arena, t);
        return @intCast(d.types.items.len - 1);
    }
    fn derive(d: *Debug, t: model.Type) Error!u32 {
        const e = try d.derived.getOrPut(d.m.arena, .{
            .kind = t.kind,
            .of = t.of,
            .count = t.count orelse 0,
            .known = t.count != null,
            .cv = @as(u2, @intFromBool(t.is_const)) | (@as(u2, @intFromBool(t.is_volatile)) << 1),
        });
        if (!e.found_existing) {
            errdefer _ = d.derived.remove(e.key_ptr.*);
            e.value_ptr.* = try d.add(t);
        }
        return e.value_ptr.*;
    }
    /// `none`: void.
    pub fn number(d: *Debug, given: QualType) Error!u32 {
        var qt = given;
        // Nobody asks for it.
        qt.restrict = false;
        const key: u32 = @bitCast(qt);
        if (d.numbers.get(key)) |n| return n;
        const n = if (qt.@"const" or qt.@"volatile")
            try d.derive(.{ .kind = .qualified, .of = try d.number(qt.unqualified()), .is_const = qt.@"const", .is_volatile = qt.@"volatile" })
        else
            try d.plain(qt);
        try d.numbers.put(d.m.arena, key, n);
        return n;
    }
    fn plain(d: *Debug, qt: QualType) Error!u32 {
        const m = d.m;
        const comp = m.comp;
        const size = qt.sizeofOrNull(comp) orelse 0;
        switch (qt.type(comp)) {
            .void => return none,
            .typeof => |x| return d.number(x.base),
            .typedef => |x| {
                var t: model.Type = .{ .kind = .typedef, .name = x.name.lookup(comp), .of = try d.number(x.base), .size = size };
                try d.declared(&t, x.decl_node);
                return d.add(t);
            },
            .pointer => |x| return d.derive(.{ .kind = .pointer, .of = try d.number(x.child), .size = size }),
            // An object of the runtime with the function in it.
            .block => return d.derive(.{ .kind = .pointer, .size = size }),
            .atomic => |x| return d.derive(.{ .kind = .atomic, .of = try d.number(x), .size = size }),
            .vector => |x| return d.derive(.{ .kind = .vector, .of = try d.number(x.elem), .size = size, .count = x.len }),
            .array => |x| return d.derive(.{ .kind = .array, .of = try d.number(x.elem), .size = size, .count = switch (x.len) {
                .fixed, .static => |n| n,
                .incomplete, .variable, .unspecified_variable => null,
            } }),
            .func => |x| {
                const of = try d.number(x.return_type);
                // Those of a parameter may add to the list too.
                const list = try m.arena.alloc(u32, x.params.len);
                for (list, x.params) |*to, p| to.* = try d.number(p.qt);
                const first: u32 = @intCast(d.params.items.len);
                try d.params.appendSlice(m.arena, list);
                return d.add(.{ .kind = .function, .of = of, .first = first, .n = @intCast(list.len), .variadic = x.kind == .variadic });
            },
            .@"struct", .@"union", .@"enum" => {
                // It may contain a pointer to itself.
                const n = try d.add(.{ .kind = .structure, .complete = false });
                try d.open.append(m.arena, .{ n, qt });
                return n;
            },
            .bool, .nullptr_t, .int, .float, .storage_float, .complex, .bit_int => {},
        }
        var w: std.Io.Writer.Allocating = .init(m.arena);
        qt.print(comp, &w.writer) catch return error.OutOfMemory;
        var t: model.Type = .{ .kind = .base, .name = w.written(), .size = size };
        switch (qt.type(comp)) {
            .bool => t.encoding = .boolean,
            .nullptr_t => t.encoding = .nullptr,
            .float => t.encoding = .float,
            .complex => |x| t.encoding = if (x.isFloat(comp)) .complex else .unknown,
            .int => |x| {
                t.long = x == .long or x == .ulong;
                t.encoding = switch (x) {
                    .char => .char,
                    .schar => .signed_char,
                    .uchar => .unsigned_char,
                    else => if (qt.signedness(comp) == .signed) .signed else .unsigned,
                };
            },
            .bit_int => |x| t.encoding = if (x.signedness == .signed) .signed else .unsigned,
            else => {},
        }
        return d.add(t);
    }
    fn declared(d: *Debug, t: *model.Type, node: Node.Index) Error!void {
        return d.at(t, node.tok(d.m.tree));
    }

    /// The members of a struct, union or enumeration.
    fn fill(d: *Debug, n: u32, qt: QualType) Error!void {
        const m = d.m;
        const comp = m.comp;
        var t: model.Type = .{ .kind = .structure, .size = qt.sizeofOrNull(comp) orelse 0 };
        const name = switch (qt.type(comp)) {
            .@"struct", .@"union" => |x| x.name.lookup(comp),
            .@"enum" => |x| x.name.lookup(comp),
            else => unreachable, // `plain` puts nothing else there
        };
        // Without a name it is "(anonymous struct at ...)".
        if (name.len != 0 and name[0] == '(') t.unique = name else t.name = name;
        switch (qt.type(comp)) {
            .@"struct", .@"union" => |x| {
                if (qt.type(comp) == .@"union") t.kind = .@"union";
                t.complete = x.layout != null;
                if (x.decl_node.unpack()) |node| try d.declared(&t, node);
                if (t.complete) {
                    var list: std.ArrayList(model.Member) = .empty;
                    for (x.fields) |f| {
                        const bits = f.bit_width.unpack();
                        const named = f.name_tok != 0;
                        // Only room.
                        if (bits != null and !named) continue;
                        var y: model.Member = .{
                            .kind = if (bits != null) .bits else .field,
                            .name = if (named) f.name.lookup(comp) else "",
                            .type = try d.number(f.qt),
                            .offset = f.layout.offset_bits / 8,
                            .bit = f.layout.offset_bits,
                            .bits = bits orelse 0,
                        };
                        if (named) try d.at(&y, f.name_tok);
                        try list.append(m.arena, y);
                    }
                    t.first = @intCast(d.members.items.len);
                    t.n = @intCast(list.items.len);
                    try d.members.appendSlice(m.arena, list.items);
                }
            },
            .@"enum" => |x| {
                t.kind = .enumeration;
                t.complete = !x.incomplete;
                if (x.tag) |tag| t.of = try d.number(tag);
                try d.declared(&t, x.decl_node);
                t.first = @intCast(d.members.items.len);
                if (t.complete) switch (x.decl_node.get(m.tree)) {
                    .enum_decl => |decl| for (decl.fields) |node| {
                        const f = switch (node.get(m.tree)) {
                            .enum_field => |f| f,
                            else => continue,
                        };
                        const v = m.tree.value_map.get(node) orelse continue;
                        const value: @FieldType(model.Member, "value") = if (v.toInt(i64, comp)) |s| (if (s < 0) .{ .i = s } else .{ .u = @intCast(s) }) else .{ .u = v.toInt(u64, comp) orelse continue };
                        try d.members.append(m.arena, .{ .kind = .enumerator, .name = m.tree.tokSlice(f.name_tok), .value = value });
                    },
                    else => {},
                };
                t.n = @intCast(d.members.items.len - t.first);
            },
            else => unreachable, // as above
        }
        d.types.items[n] = t;
    }

    /// Everything, behind the code and data of the file.
    pub fn end(d: *Debug) Error!void {
        const m = d.m;
        if (m.o.debug_types) for (m.globals.values()) |g| {
            if (g.kind != .variable or g.def == null or !g.needed) continue;
            var x: model.Global = .{
                .name = g.name,
                .link = g.link,
                .type = try d.number(g.qt),
                .external = !g.isLocal(),
                .thread_local = g.thread_local and m.hasThreads(),
                .group = if (g.selectany and m.format == .coff) g.link else "",
            };
            try d.at(&x, g.tok);
            try d.globals.append(m.arena, x);
        };
        var i: usize = 0;
        // Each may ask for more.
        while (i < d.open.items.len) : (i += 1) {
            const x = d.open.items[i];
            try d.fill(x[0], x[1]);
        }
        const all: model.Model = .{
            .language = .c,
            .producer = "Sig",
            .path = m.main_path,
            .directory = m.directory,
            .version = m.version,
            .types = d.types.items,
            .members = d.members.items,
            .params = d.params.items,
            .functions = d.functions.items,
            .scopes = d.scopes.items,
            .ranges = d.ranges.items,
            .variables = d.variables.items,
            .pieces = d.pieces.items,
            .points = d.points.items,
            .globals = d.globals.items,
        };
        const w = &m.out.writer;
        if (!m.o.codeview) return pdb.dwarf.write(&all, .{
            .w = w,
            .format = switch (m.format) {
                .elf => .elf,
                .coff => .coff,
                .macho => .macho,
            },
            .word = @intCast(machine.word(m.arch)),
            .sigil = m.sigil(),
            .version = m.o.dwarf,
            .wasm = machine.isWasm(m.arch),
            .split = if (m.o.split) |name| .{ .name = name, .directory = m.directory } else null,
            .big = m.arch.isBig(),
            .shapes = try m.arena.alloc(u32, 20_000),
        }) catch error.OutOfMemory;
        const from = w.end;
        var size = pdb.codeview.memoryFor(&all);
        while (true) {
            const mem = try m.gpa.alignedAlloc(u8, .@"16", size);
            defer m.gpa.free(mem);
            pdb.codeview.write(&all, .{ .w = w, .cpu = cpuOf(m.arch).?, .files = m.spelled.items, .mem = mem }) catch |e| switch (e) {
                error.NoSpace => {
                    // Long names take more.
                    if (size >= 1 << 30) return error.OutOfMemory;
                    size *= 2;
                    w.end = from;
                    continue;
                },
                error.TooLong, error.Invalid => return m.fail(0, "a type of this file has too many parts for CodeView: compile with -gdwarf or -g1", .{}),
            };
            return;
        }
    }
};
