//! BTF, the types of a program for Linux' eBPF: what the kernel and libbpf have to know of
//! functions, variables and maps. `finish` gives the contents of the section `.BTF`.
//!
//! Types have numbers from 1 on, 0 is `void`. What refers to itself gets its number first, by
//! `reserve`.

const Btf = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

gpa: Allocator,
endian: std.lang.Endian,
/// The records, one behind the other, but not in the order of their numbers.
bytes: std.ArrayList(u8) = .empty,
/// By number - 1.
records: std.ArrayList(Record) = .empty,
strings: std.ArrayList(u8) = .empty,
string_at: std.StringHashMapUnmanaged(u32) = .empty,
/// The same type again gets the same number: by its bytes.
known: std.StringHashMapUnmanaged(Id) = .empty,

pub const Id = u32;
pub const void_id: Id = 0;
const Record = struct { at: u32, len: u32 };

const magic = 0xeb9f;
const header_len = 24;

const Kind = enum(u5) {
    int = 1,
    ptr = 2,
    array = 3,
    @"struct" = 4,
    @"union" = 5,
    @"enum" = 6,
    fwd = 7,
    typedef = 8,
    @"volatile" = 9,
    @"const" = 10,
    restrict = 11,
    func = 12,
    func_proto = 13,
    @"var" = 14,
    datasec = 15,
    float = 16,
};
/// There is a limit to the members of one type.
pub const max_members = 0xffff;

pub const Error = Allocator.Error;

pub fn init(gpa: Allocator, endian: std.lang.Endian) Error!Btf {
    var t: Btf = .{ .gpa = gpa, .endian = endian };
    // The empty name.
    try t.strings.append(gpa, 0);
    return t;
}
pub fn deinit(t: *Btf) void {
    var names = t.string_at.keyIterator();
    while (names.next()) |x| t.gpa.free(x.*);
    t.string_at.deinit(t.gpa);
    var types = t.known.keyIterator();
    while (types.next()) |x| t.gpa.free(x.*);
    t.known.deinit(t.gpa);
    t.bytes.deinit(t.gpa);
    t.records.deinit(t.gpa);
    t.strings.deinit(t.gpa);
    t.* = undefined;
}

/// Where a string is. It ends at a zero, if it has one.
pub fn string(t: *Btf, text: []const u8) Error!u32 {
    const s = std.mem.sliceTo(text, 0);
    if (s.len == 0) return 0;
    if (t.string_at.get(s)) |at| return at;
    const own = try t.gpa.dupe(u8, s);
    errdefer t.gpa.free(own);
    try t.strings.ensureUnusedCapacity(t.gpa, s.len + 1);
    try t.string_at.ensureUnusedCapacity(t.gpa, 1);
    const at: u32 = @intCast(t.strings.items.len);
    t.strings.appendSliceAssumeCapacity(s);
    t.strings.appendAssumeCapacity(0);
    t.string_at.putAssumeCapacity(own, at);
    return at;
}
/// The same, but the kernel only takes the names of C.
pub fn identifier(t: *Btf, text: []const u8) Error!u32 {
    var buf: [127]u8 = undefined;
    return t.string(cName(text, &buf));
}
/// `text` with other characters replaced, and cut where the kernel's limit is. Of a long one the
/// end says more.
pub fn cName(text: []const u8, buf: *[127]u8) []const u8 {
    const from = if (text.len > buf.len) text[text.len - buf.len ..] else text;
    for (from, buf[0..from.len]) |c, *o| o.* = if (std.ascii.isAlphanumeric(c)) c else '_';
    if (from.len != 0 and std.ascii.isDigit(buf[0])) buf[0] = '_';
    return buf[0..from.len];
}
/// Whether the kernel takes it as it is.
pub fn isName(text: []const u8) bool {
    if (text.len == 0 or text.len > 127 or std.ascii.isDigit(text[0])) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const Words = struct {
    list: std.ArrayList(u8) = .empty,
    t: *Btf,

    fn head(w: *Words, name: u32, kind: Kind, count: usize, flag: bool, size_or_type: u32) Error!void {
        try w.put(name);
        try w.put(@as(u32, @intCast(count)) | (@as(u32, @backingInt(kind)) << 24) | (@as(u32, @intFromBool(flag)) << 31));
        try w.put(size_or_type);
    }
    fn put(w: *Words, x: u32) Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, x, w.t.endian);
        try w.list.appendSlice(w.t.gpa, &b);
    }
    fn deinit(w: *Words) void {
        w.list.deinit(w.t.gpa);
    }
    /// Its number: that of the same type before, or a new one.
    fn add(w: *Words) Error!Id {
        const t = w.t;
        if (t.known.get(w.list.items)) |id| return id;
        const own = try t.gpa.dupe(u8, w.list.items);
        errdefer t.gpa.free(own);
        try t.known.ensureUnusedCapacity(t.gpa, 1);
        const id = try t.reserve();
        try w.fill(id);
        t.known.putAssumeCapacity(own, id);
        return id;
    }
    fn fill(w: *Words, id: Id) Error!void {
        const t = w.t;
        const at: u32 = @intCast(t.bytes.items.len);
        try t.bytes.appendSlice(t.gpa, w.list.items);
        t.records.items[id - 1] = .{ .at = at, .len = @intCast(w.list.items.len) };
    }
};

/// A number for a type that comes later: one of the functions `set...`.
pub fn reserve(t: *Btf) Error!Id {
    try t.records.append(t.gpa, .{ .at = 0, .len = 0 });
    return @intCast(t.records.items.len);
}

pub const Encoding = enum(u4) { unsigned = 0, signed = 1, char = 2, bool = 4 };
/// `size` in bytes, a power of 2 up to 16.
pub fn int(t: *Btf, name: []const u8, size: u32, bits: u32, encoding: Encoding) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    // C has names of more than one word for these.
    try w.head(try t.string(name), .int, 0, false, size);
    try w.put(bits | (@as(u32, @backingInt(encoding)) << 24));
    return w.add();
}
/// `size`: 2, 4, 8, 12 or 16.
pub fn float(t: *Btf, name: []const u8, size: u32) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.string(name), .float, 0, false, size);
    return w.add();
}
fn modify(t: *Btf, kind: Kind, to: Id) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(0, kind, 0, false, to);
    return w.add();
}
pub fn pointer(t: *Btf, to: Id) Error!Id {
    return t.modify(.ptr, to);
}
pub fn constant(t: *Btf, of: Id) Error!Id {
    return t.modify(.@"const", of);
}
pub fn volatileOf(t: *Btf, of: Id) Error!Id {
    return t.modify(.@"volatile", of);
}
pub fn typedef(t: *Btf, name: []const u8, of: Id) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .typedef, 0, false, of);
    return w.add();
}
pub fn array(t: *Btf, element: Id, count: u32) Error!Id {
    const index = try t.int("__ARRAY_SIZE_TYPE__", 4, 32, .unsigned);
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(0, .array, 0, false, 0);
    try w.put(element);
    try w.put(index);
    try w.put(count);
    return w.add();
}
/// A type of C that is only declared.
pub fn forward(t: *Btf, name: []const u8, is_union: bool) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .fwd, 0, is_union, 0);
    return w.add();
}

/// The same for a number of `reserve`.
pub fn setForward(t: *Btf, id: Id, name: []const u8, is_union: bool) Error!void {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .fwd, 0, is_union, 0);
    return w.fill(id);
}

pub const Member = struct {
    name: []const u8,
    type: Id,
    /// In bits, from the beginning.
    at: u32,
    /// Of a bit field; else 0.
    bits: u8 = 0,
};
/// Fills a number of `reserve`. The members in the order of their places.
pub fn setStruct(t: *Btf, id: Id, name: []const u8, size: u32, is_union: bool, members: []const Member) Error!void {
    const fields = for (members) |m| {
        if (m.bits != 0) break true;
    } else false;
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), if (is_union) .@"union" else .@"struct", members.len, fields, size);
    for (members) |m| {
        try w.put(try t.identifier(m.name));
        try w.put(m.type);
        try w.put(if (fields) (m.at & 0xff_ffff) | (@as(u32, m.bits) << 24) else m.at);
    }
    return w.fill(id);
}
pub const Value = struct { name: []const u8, value: i64 };
/// `size` 1, 2, 4 or 8. All values must fit in 32 bits.
pub fn enumeration(t: *Btf, name: []const u8, size: u32, signed: bool, values: []const Value) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .@"enum", values.len, signed, size);
    for (values) |v| {
        try w.put(try t.identifier(v.name));
        try w.put(@truncate(@as(u64, @bitCast(v.value))));
    }
    return w.add();
}
pub const Param = struct { name: []const u8 = "", type: Id };
/// More arguments: one more of type 0, without a name.
pub fn prototype(t: *Btf, ret: Id, params: []const Param) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(0, .func_proto, params.len, false, ret);
    for (params) |p| {
        try w.put(try t.identifier(p.name));
        try w.put(p.type);
    }
    return w.add();
}
pub const Linkage = enum(u2) { static = 0, global = 1, external = 2 };
pub fn function(t: *Btf, name: []const u8, proto: Id, linkage: Linkage) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .func, @backingInt(linkage), false, proto);
    // Two static functions may have one name; each one has its own number.
    const id = try t.reserve();
    try w.fill(id);
    return id;
}
pub fn variable(t: *Btf, name: []const u8, ty: Id, linkage: Linkage) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.identifier(name), .@"var", 0, false, ty);
    try w.put(@backingInt(linkage));
    const id = try t.reserve();
    try w.fill(id);
    return id;
}
pub const Entry = struct { type: Id, at: u32, size: u32 };
/// The variables of a section, in the order of their places. Its name keeps its dots.
pub fn section(t: *Btf, name: []const u8, size: u32, entries: []const Entry) Error!Id {
    var w: Words = .{ .t = t };
    defer w.deinit();
    try w.head(try t.string(name), .datasec, entries.len, false, size);
    for (entries) |e| {
        try w.put(e.type);
        try w.put(e.at);
        try w.put(e.size);
    }
    const id = try t.reserve();
    try w.fill(id);
    return id;
}

/// The contents of `.BTF`, for the caller to free. Every number of `reserve` must be filled.
pub fn finish(t: *Btf) Error![]u8 {
    var types_len: usize = 0;
    for (t.records.items) |r| types_len += r.len;
    const out = try t.gpa.alloc(u8, header_len + types_len + t.strings.items.len);
    const e = t.endian;
    std.mem.writeInt(u16, out[0..2], magic, e);
    out[2] = 1; // version
    out[3] = 0; // flags
    std.mem.writeInt(u32, out[4..8], header_len, e);
    std.mem.writeInt(u32, out[8..12], 0, e);
    std.mem.writeInt(u32, out[12..16], @intCast(types_len), e);
    std.mem.writeInt(u32, out[16..20], @intCast(types_len), e);
    std.mem.writeInt(u32, out[20..24], @intCast(t.strings.items.len), e);
    var at: usize = header_len;
    for (t.records.items) |r| {
        std.debug.assert(r.len != 0);
        @memcpy(out[at..][0..r.len], t.bytes.items[r.at..][0..r.len]);
        at += r.len;
    }
    @memcpy(out[at..], t.strings.items);
    return out;
}

/// `.BTF.ext`: which function begins where, and which line an instruction comes from.
pub const Ext = struct {
    pub const Func = struct { at: u32, type: Id };
    /// `file` and `text` are places of strings, `text` that of the source line itself (or 0).
    pub const Line = struct { at: u32, file: u32, text: u32 = 0, line: u32, column: u32 };
    pub const Section = struct {
        /// The place of its name.
        name: u32,
        /// Places in the section, in bytes, rising.
        funcs: []const Func,
        lines: []const Line,
    };
};
pub fn finishExt(gpa: Allocator, endian: std.lang.Endian, sections: []const Ext.Section) Error![]u8 {
    var funcs: usize = 4;
    var lines: usize = 4;
    for (sections) |s| {
        if (s.funcs.len != 0) funcs += 8 + 8 * s.funcs.len;
        if (s.lines.len != 0) lines += 8 + 16 * s.lines.len;
    }
    // Nothing at all is written as nothing.
    if (lines == 4) lines = 0;
    const out = try gpa.alloc(u8, header_len + funcs + lines);
    std.mem.writeInt(u16, out[0..2], magic, endian);
    out[2] = 1;
    out[3] = 0;
    for ([_]usize{ header_len, 0, funcs, funcs, lines }, 0..) |x, k|
        std.mem.writeInt(u32, out[4 + 4 * k ..][0..4], @intCast(x), endian);
    var at: usize = header_len;
    const put = struct {
        fn f(o: []u8, p: *usize, e: std.lang.Endian, xs: []const u32) void {
            for (xs) |x| {
                std.mem.writeInt(u32, o[p.*..][0..4], x, e);
                p.* += 4;
            }
        }
    }.f;
    put(out, &at, endian, &.{8});
    for (sections) |s| if (s.funcs.len != 0) {
        put(out, &at, endian, &.{ s.name, @intCast(s.funcs.len) });
        for (s.funcs) |x| put(out, &at, endian, &.{ x.at, x.type });
    };
    if (lines != 0) {
        put(out, &at, endian, &.{16});
        for (sections) |s| if (s.lines.len != 0) {
            put(out, &at, endian, &.{ s.name, @intCast(s.lines.len) });
            for (s.lines) |x| put(out, &at, endian, &.{ x.at, x.file, x.text, (x.line << 10) | @min(x.column, 1023) });
        };
    }
    std.debug.assert(at == out.len);
    return out;
}

test Btf {
    const gpa = std.testing.allocator;
    var t: Btf = try .init(gpa, .little);
    defer t.deinit();
    const u = try t.int("u32", 4, 32, .unsigned);
    try std.testing.expectEqual(1, u);
    try std.testing.expectEqual(u, try t.int("u32", 4, 32, .unsigned));
    // A list: it points to itself.
    const node = try t.reserve();
    const next = try t.pointer(node);
    try t.setStruct(node, "node.Node", 16, false, &.{
        .{ .name = "next", .type = next, .at = 0 },
        .{ .name = "value", .type = u, .at = 64 },
    });
    const bytes = try t.finish();
    defer gpa.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x9f, 0xeb, 1, 0, 24, 0, 0, 0, 0, 0, 0, 0 }, bytes[0..12]);
    const types = std.mem.readInt(u32, bytes[12..16], .little);
    try std.testing.expectEqual(16 + 12 + 24 + 12, types);
    // u32: its name, kind 1, 4 bytes, 32 bits
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0, 0, 0, 1, 4, 0, 0, 0, 32, 0, 0, 0 }, bytes[24..40]);
    // the struct: two members, 16 bytes
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 0, 4, 16, 0, 0, 0 }, bytes[44..52]);
    try std.testing.expectEqualStrings("\x00u32\x00node_Node\x00next\x00value\x00", bytes[24 + types ..]);
}
test finishExt {
    const gpa = std.testing.allocator;
    const x = try finishExt(gpa, .big, &.{.{ .name = 7, .funcs = &.{.{ .at = 0, .type = 3 }}, .lines = &.{.{ .at = 0, .file = 9, .line = 2, .column = 5 }} }});
    defer gpa.free(x);
    try std.testing.expectEqual(24 + 20 + 28, x.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xeb, 0x9f, 1, 0, 0, 0, 0, 24, 0, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 20, 0, 0, 0, 28 }, x[0..24]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 8, 5 }, x[x.len - 4 ..]);
}
test cName {
    var buf: [127]u8 = undefined;
    try std.testing.expectEqualStrings("a_b_c_", cName("a.b(c)", &buf));
    try std.testing.expectEqualStrings("_x", cName("1x", &buf));
    try std.testing.expect(!isName("a.b") and isName("a_b"));
}
