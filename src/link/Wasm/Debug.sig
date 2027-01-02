//! What debuggers and stack traces are told of the program's own functions on WebAssembly: name,
//! code, and the line of each part of it, in DWARF 4 as compilers for C write it here. Flush.sig
//! collects it while it writes the code, and joins these sections with those of the objects.
//! Of inlined functions there are the lines, not the names; variables are not described.

const Debug = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const DW = std.dwarf;
const InternPool = @import("../../InternPool.sig");
const Zcu = @import("../../Zcu.sig");

functions: std.ArrayList(Function) = .empty,
lines: std.ArrayList(Line) = .empty,
/// Whether the function that is being written wants to be described.
on: bool = false,

pub const Function = struct {
    /// In `Wasm.functions`.
    index: u32,
    func: InternPool.Index,
    /// Where its code begins in the code section, behind its length.
    offset: u32,
    size: u32,
    /// In `lines`.
    first: u32,
    n: u32,
};
/// From `at` on. Until the function is written `at` counts from the start of the output, then from
/// the function's.
pub const Line = struct {
    at: u32,
    /// The one whose text it is, which may be inlined. `line` counts from its declaration.
    func: InternPool.Index,
    line: u32,
    column: u32,
};

pub const Kind = enum {
    info,
    abbrev,
    line,
    ranges,

    pub const n = @typeInfo(Kind).@"enum".field_names.len;
    pub fn name(k: Kind) []const u8 {
        return switch (k) {
            .info => ".debug_info",
            .abbrev => ".debug_abbrev",
            .line => ".debug_line",
            .ranges => ".debug_ranges",
        };
    }
};
pub const Reloc = struct {
    in: Kind,
    /// From the start of this part of the section.
    offset: u32,
    to: union(enum) {
        /// `add` bytes into the function with that number in `functions`; as large as an address.
        code: struct { function: u32, add: u32 },
        /// The start of what is said here in that section; 4 bytes.
        section: Kind,
    },
};
pub const Sections = struct {
    bytes: [Kind.n][]const u8,
    relocs: []const Reloc,
};

/// Where a file and the declarations in it are found.
pub const Place = struct { file: []const u8, line: u32 };

pub fn clear(d: *Debug) void {
    d.functions.clearRetainingCapacity();
    d.lines.clearRetainingCapacity();
    d.on = false;
}
pub fn deinit(d: *Debug, gpa: Allocator) void {
    d.functions.deinit(gpa);
    d.lines.deinit(gpa);
    d.* = undefined;
}

/// The code is written, from `start` to `end` of the output.
pub fn finish(d: *Debug, gpa: Allocator, index: u32, func: InternPool.Index, first: u32, offset: u32, start: u32, end: u32) Allocator.Error!void {
    d.on = false;
    for (d.lines.items[first..]) |*x| x.at -= start;
    try d.functions.append(gpa, .{
        .index = index,
        .func = func,
        .offset = offset,
        .size = end - start,
        .first = first,
        .n = @intCast(d.lines.items.len - first),
    });
}

/// Of the compiler, for `write`.
pub const Program = struct {
    zcu: *Zcu,
    arena: Allocator,
    paths: std.AutoHashMapUnmanaged(Zcu.File.Index, []const u8) = .empty,

    pub fn name(p: *Program, func: InternPool.Index) []const u8 {
        const ip = &p.zcu.intern_pool;
        return ip.getNav(p.zcu.funcInfo(func).owner_nav).fqn.toSlice(ip);
    }
    /// The declaration, from line 1 on; null: the source has changed, and it is gone.
    pub fn place(p: *Program, func: InternPool.Index) Allocator.Error!?Place {
        const zcu = p.zcu;
        const ip = &zcu.intern_pool;
        const resolved = ip.getNav(zcu.funcInfo(func).owner_nav).srcInst(ip).resolveFull(ip) orelse return null;
        const file = zcu.fileByIndex(resolved.file);
        const zir = file.zir orelse return null;
        const gop = try p.paths.getOrPut(p.arena, resolved.file);
        if (!gop.found_existing) {
            errdefer p.paths.removeByPtr(gop.key_ptr);
            gop.value_ptr.* = try file.path.toAbsolute(&zcu.comp.dirs, p.arena);
        }
        return .{ .file = gop.value_ptr.*, .line = zir.getDeclaration(resolved.inst).src_line + 1 };
    }
    /// Of the opening brace.
    pub fn begin(p: *Program, func: InternPool.Index) [2]u32 {
        const x = p.zcu.funcInfo(func);
        return .{ x.lbrace_line, x.lbrace_column };
    }
};

pub const About = struct { producer: []const u8, name: []const u8, dir: []const u8, address_size: u8 };

const Abbrev = enum(u8) { end, unit, function, nameless };

/// `program`: a pointer to a `Program`. Everything is in `arena`.
pub fn write(d: *const Debug, arena: Allocator, program: anytype, about: About) Allocator.Error!Sections {
    return d.writeInner(arena, program, about) catch return error.OutOfMemory;
}
fn writeInner(d: *const Debug, arena: Allocator, program: anytype, about: About) (Allocator.Error || Writer.Error)!Sections {
    var out: [Kind.n]Writer.Allocating = undefined;
    for (&out) |*x| x.* = .init(arena);
    var relocs: std.ArrayList(Reloc) = .empty;
    const info = &out[@backingInt(Kind.info)].writer;
    const abbrev = &out[@backingInt(Kind.abbrev)].writer;
    const line = &out[@backingInt(Kind.line)].writer;
    const ranges = &out[@backingInt(Kind.ranges)].writer;

    for ([_]struct { Abbrev, u16, bool, []const [2]u16 }{
        .{ .unit, DW.TAG.compile_unit, true, &.{
            .{ DW.AT.producer, DW.FORM.string },
            .{ DW.AT.language, DW.FORM.data2 },
            .{ DW.AT.name, DW.FORM.string },
            .{ DW.AT.comp_dir, DW.FORM.string },
            .{ DW.AT.stmt_list, DW.FORM.sec_offset },
            .{ DW.AT.low_pc, DW.FORM.addr },
            .{ DW.AT.ranges, DW.FORM.sec_offset },
        } },
        .{ .function, DW.TAG.subprogram, false, &.{
            .{ DW.AT.name, DW.FORM.string },
            .{ DW.AT.low_pc, DW.FORM.addr },
            .{ DW.AT.high_pc, DW.FORM.data4 },
            .{ DW.AT.decl_file, DW.FORM.udata },
            .{ DW.AT.decl_line, DW.FORM.udata },
        } },
        .{ .nameless, DW.TAG.subprogram, false, &.{
            .{ DW.AT.name, DW.FORM.string },
            .{ DW.AT.low_pc, DW.FORM.addr },
            .{ DW.AT.high_pc, DW.FORM.data4 },
        } },
    }) |x| {
        try abbrev.writeUleb128(@backingInt(x[0]));
        try abbrev.writeUleb128(x[1]);
        try abbrev.writeByte(@intFromBool(x[2]));
        for (x[3]) |a| {
            try abbrev.writeUleb128(a[0]);
            try abbrev.writeUleb128(a[1]);
        }
        try abbrev.splatByteAll(0, 2);
    }
    try abbrev.writeByte(0);

    // Files, numbered from 1.
    var files: std.array_hash_map.String(void) = .empty;
    for (d.functions.items) |*f| {
        if (try program.place(f.func)) |p| _ = try files.getOrPut(arena, p.file);
        for (d.lines.items[f.first..][0..f.n]) |*x| if (try program.place(x.func)) |p| {
            _ = try files.getOrPut(arena, p.file);
        };
    }

    try info.splatByteAll(0, 4);
    try info.writeInt(u16, 4, .little);
    try relocs.append(arena, .{ .in = .info, .offset = @intCast(info.end), .to = .{ .section = .abbrev } });
    try info.splatByteAll(0, 4);
    try info.writeByte(about.address_size);
    try info.writeUleb128(@backingInt(Abbrev.unit));
    try string(info, about.producer);
    try info.writeInt(u16, DW.LANG.Sig, .little);
    try string(info, about.name);
    try string(info, about.dir);
    try relocs.append(arena, .{ .in = .info, .offset = @intCast(info.end), .to = .{ .section = .line } });
    try info.splatByteAll(0, 4);
    // The ranges count from the start of the code.
    try info.splatByteAll(0, about.address_size);
    try relocs.append(arena, .{ .in = .info, .offset = @intCast(info.end), .to = .{ .section = .ranges } });
    try info.splatByteAll(0, 4);

    try line.splatByteAll(0, 4);
    try line.writeInt(u16, 4, .little);
    try line.splatByteAll(0, 4);
    const header = line.end;
    // The shortest instruction, instructions at once, whether a line is a statement, the first
    // step of a line, how many there are, the first opcode that is one.
    try line.writeAll(&.{ 1, 1, 1, @bitCast(line_base), line_range, opcode_base });
    try line.writeAll(&.{ 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 });
    // No folders: the names are whole.
    try line.writeByte(0);
    for (files.keys()) |name| {
        try string(line, name);
        try line.splatByteAll(0, 3);
    }
    try line.writeByte(0);
    std.mem.writeInt(u32, line.buffered()[header - 4 ..][0..4], @intCast(line.end - header), .little);

    for (d.functions.items, 0..) |*f, k| {
        const place = try program.place(f.func);
        try info.writeUleb128(@backingInt(@as(Abbrev, if (place == null) .nameless else .function)));
        try string(info, program.name(f.func));
        try relocs.append(arena, .{ .in = .info, .offset = @intCast(info.end), .to = .{ .code = .{ .function = @intCast(k), .add = 0 } } });
        try info.splatByteAll(0, about.address_size);
        try info.writeInt(u32, f.size, .little);
        if (place) |p| {
            try info.writeUleb128(files.getIndex(p.file).? + 1);
            try info.writeUleb128(p.line);
        }

        for ([_]u32{ 0, f.size }) |add| {
            try relocs.append(arena, .{ .in = .ranges, .offset = @intCast(ranges.end), .to = .{ .code = .{ .function = @intCast(k), .add = add } } });
            try ranges.splatByteAll(0, about.address_size);
        }

        try line.writeByte(DW.LNS.extended_op);
        try line.writeUleb128(1 + @as(u32, about.address_size));
        try line.writeByte(DW.LNE.set_address);
        try relocs.append(arena, .{ .in = .line, .offset = @intCast(line.end), .to = .{ .code = .{ .function = @intCast(k), .add = 0 } } });
        try line.splatByteAll(0, about.address_size);
        var now: Row = .{};
        if (place) |p| {
            const begin = program.begin(f.func);
            try now.step(line, .{ .at = 0, .file = @intCast(files.getIndex(p.file).? + 1), .line = p.line + begin[0], .column = begin[1] + 1 });
        }
        const list = d.lines.items[f.first..][0..f.n];
        for (list, 0..) |*x, i| {
            // Of several at one place the last one is meant.
            if (i + 1 < list.len and list[i + 1].at == x.at) continue;
            if (x.at >= f.size) break;
            const p = try program.place(x.func) orelse continue;
            try now.step(line, .{ .at = x.at, .file = @intCast(files.getIndex(p.file).? + 1), .line = p.line + x.line, .column = x.column + 1 });
        }
        try line.writeByte(DW.LNS.advance_pc);
        try line.writeUleb128(f.size - now.at);
        try line.writeAll(&.{ DW.LNS.extended_op, 1, DW.LNE.end_sequence });
    }
    try info.writeByte(0);
    try ranges.splatByteAll(0, 2 * @as(usize, about.address_size));
    for ([_]*Writer{ info, line }) |w| std.mem.writeInt(u32, w.buffered()[0..4], @intCast(w.end - 4), .little);

    var r: Sections = .{ .bytes = undefined, .relocs = relocs.items };
    for (&r.bytes, &out) |*to, *from| to.* = from.written();
    return r;
}

const line_base: i8 = -5;
const line_range = 14;
const opcode_base = 13;

const Row = struct {
    at: u32 = 0,
    file: u32 = 1,
    line: u32 = 1,
    column: u32 = 0,

    /// The code from `to.at` on, which is not before the last one, has that place.
    fn step(now: *Row, w: *Writer, to: Row) Writer.Error!void {
        if (to.file != now.file) {
            try w.writeByte(DW.LNS.set_file);
            try w.writeUleb128(to.file);
        }
        if (to.column != now.column) {
            try w.writeByte(DW.LNS.set_column);
            try w.writeUleb128(to.column);
        }
        const code = to.at - now.at;
        const lines = @as(i64, to.line) - now.line;
        now.* = to;
        if (lines >= line_base and lines < line_base + @as(i64, line_range)) {
            const op = @as(u64, @intCast(lines - line_base)) + @as(u64, line_range) * code + opcode_base;
            if (op <= 255) return w.writeByte(@intCast(op));
        }
        if (code != 0) {
            try w.writeByte(DW.LNS.advance_pc);
            try w.writeUleb128(code);
        }
        if (lines != 0) {
            try w.writeByte(DW.LNS.advance_line);
            try w.writeSleb128(lines);
        }
        try w.writeByte(DW.LNS.copy);
    }
};

fn string(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeAll(s);
    try w.writeByte(0);
}

test write {
    const Fake = struct {
        fn name(_: *@This(), func: InternPool.Index) []const u8 {
            return if (@backingInt(func) == 1) "one" else "two";
        }
        fn place(_: *@This(), func: InternPool.Index) Allocator.Error!?Place {
            return switch (@backingInt(func)) {
                1 => .{ .file = "/a.sig", .line = 10 },
                2 => .{ .file = "/b.sig", .line = 300 },
                else => null,
            };
        }
        fn begin(_: *@This(), _: InternPool.Index) [2]u32 {
            return .{ 0, 4 };
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one: InternPool.Index = @fromBackingInt(1);
    const two: InternPool.Index = @fromBackingInt(2);
    var d: Debug = .{};
    try d.lines.appendSlice(arena, &.{
        .{ .at = 103, .func = one, .line = 1, .column = 4 },
        // Inlined.
        .{ .at = 110, .func = two, .line = 2, .column = 0 },
        .{ .at = 110, .func = two, .line = 3, .column = 0 },
    });
    try d.finish(arena, 7, one, 0, 50, 100, 120);
    try std.testing.expectEqual(@as(u32, 3), d.lines.items[0].at);

    var fake: Fake = .{};
    const x = try d.write(arena, &fake, .{ .producer = "sig", .name = "m", .dir = "/", .address_size = 4 });
    const line = x.bytes[@backingInt(Kind.line)];
    try std.testing.expectEqual(line.len - 4, std.mem.readInt(u32, line[0..4], .little));
    // The lines behind the header.
    const program = line[10 + std.mem.readInt(u32, line[6..10], .little) ..];
    try std.testing.expectEqualSlices(u8, &.{
        0, 5, DW.LNE.set_address, 0, 0, 0, 0, //
        // Line 10 at the start, one more after 3 bytes.
        DW.LNS.set_column, 5, DW.LNS.advance_line, 9, DW.LNS.copy, //
        1 + 5 + 14 * 3 + 13, //
        DW.LNS.set_file, 2, DW.LNS.set_column, 1, DW.LNS.advance_pc, 7, DW.LNS.advance_line, 0xa4, 2, DW.LNS.copy, //
        DW.LNS.advance_pc, 10, 0, 1, DW.LNE.end_sequence,
    }, program);
    const ranges = x.bytes[@backingInt(Kind.ranges)];
    try std.testing.expectEqual(@as(usize, 16), ranges.len);
    const info = x.bytes[@backingInt(Kind.info)];
    try std.testing.expectEqual(info.len - 4, std.mem.readInt(u32, info[0..4], .little));
    try std.testing.expect(std.mem.find(u8, info, "one\x00") != null);
    var code: usize = 0;
    for (x.relocs) |r| {
        try std.testing.expect(r.offset + 4 <= x.bytes[@backingInt(r.in)].len);
        code += @intFromBool(r.to == .code);
    }
    try std.testing.expectEqual(@as(usize, 4), code);
    try std.testing.expectEqual(@as(usize, 7), x.relocs.len);
}
