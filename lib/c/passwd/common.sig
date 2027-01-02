//! Lines of fields between colons, and the functions of C that read them.

const std = @import("std");

const network = @import("../network/common.sig");

pub const symbol = network.symbol;
pub const E = network.E;
pub const disableCancel = network.disableCancel;
pub const restoreCancel = network.restoreCancel;
pub const getErrno = network.getErrno;
pub const setErrno = network.setErrno;

pub const FILE = opaque {};

pub const c = struct {
    pub extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
    pub extern "c" fn fdopen(fd: c_int, mode: [*:0]const u8) ?*FILE;
    pub extern "c" fn fclose(file: *FILE) c_int;
    pub extern "c" fn ferror(file: *FILE) c_int;
    pub extern "c" fn fread(out: *anyopaque, size: usize, count: usize, file: *FILE) usize;
    pub extern "c" fn fgets(out: [*]u8, size: c_int, file: *FILE) ?[*:0]u8;
    pub extern "c" fn fputc(ch: c_int, file: *FILE) c_int;
    pub extern "c" fn fprintf(file: *FILE, format: [*:0]const u8, ...) c_int;
    pub extern "c" fn flockfile(file: *FILE) void;
    pub extern "c" fn funlockfile(file: *FILE) void;
    extern "c" fn getline(line: *?[*]u8, size: *usize, file: *FILE) isize;

    pub const malloc = network.c.malloc;
    pub const calloc = network.c.calloc;
    pub const realloc = network.c.realloc;
    pub const free = network.c.free;
    pub const close = network.c.close;
};

/// What a search looks for.
pub const Key = union(enum) {
    name: [*:0]const u8,
    id: c_uint,

    pub fn matches(key: Key, name: [*:0]const u8, id: c_uint) bool {
        return switch (key) {
            .name => |wanted| std.mem.eql(u8, std.mem.span(wanted), std.mem.span(name)),
            .id => |wanted| wanted == id,
        };
    }
};

/// The value that a function gives its caller for an error, which also sets `errno` if there is one.
pub fn finish(e: E) c_int {
    if (e != .SUCCESS) setErrno(e);
    return @backingInt(e);
}

/// Why a read of `file` gave nothing.
pub fn readError(file: *FILE, at_end: E) E {
    return if (c.ferror(file) != 0) getErrno() else at_end;
}

/// Memory from `malloc` with the text of an entry.
pub const Buffer = struct {
    ptr: ?[*]u8 = null,
    size: usize = 0,

    /// The next line with its newline, or null at the end and for errors.
    pub fn readLine(b: *Buffer, file: *FILE) ?[:0]u8 {
        const len = c.getline(&b.ptr, &b.size, file);
        if (len < 1) return null;
        return b.ptr.?[0..@intCast(len) :0];
    }

    pub fn reserve(b: *Buffer, size: usize) ?[*]u8 {
        if (b.ptr) |ptr| if (size <= b.size) return ptr;
        const new: [*]u8 = @ptrCast(c.realloc(b.ptr, size) orelse return null);
        b.* = .{ .ptr = new, .size = size };
        return new;
    }

    pub fn clear(b: *Buffer) void {
        c.free(b.ptr);
        b.* = .{};
    }

    /// The place in `copy` of a text in this buffer.
    pub fn moved(b: *const Buffer, text: ?[*:0]u8, copy: [*]u8) [*:0]u8 {
        return @ptrCast(copy + (@intFromPtr(text.?) - @intFromPtr(b.ptr.?)));
    }
};

/// Takes a line apart in its place.
pub const Fields = struct {
    rest: [:0]u8,

    /// `line` as `getline` gives it. The last character is the newline, and is dropped even if it is not.
    pub fn init(line: [:0]u8) Fields {
        line[line.len - 1] = 0;
        return .{ .rest = cString(line[0 .. line.len - 1 :0]) };
    }

    /// Without what is after a zero byte.
    pub fn cString(line: [:0]u8) [:0]u8 {
        const len = std.mem.findScalar(u8, line, 0) orelse line.len;
        return line[0..len :0];
    }

    /// Everything to the next colon, of which the first `min` characters may be anything. Null if there is no colon.
    pub fn text(f: *Fields, min: usize) ?[*:0]u8 {
        if (f.rest.len < min) return null;
        const colon = std.mem.findScalarPos(u8, f.rest, min, ':') orelse return null;
        f.rest[colon] = 0;
        defer f.rest = f.rest[colon + 1 ..];
        return f.rest[0..colon :0].ptr;
    }

    /// A number before a colon; no digits are 0.
    pub fn number(f: *Fields) ?c_uint {
        const value = f.digits(c_uint);
        if (f.rest.len == 0 or f.rest[0] != ':') return null;
        f.rest = f.rest[1..];
        return value;
    }

    /// A number before `end`, or -1 if there are no characters before a colon or newline.
    pub fn optionalNumber(f: *Fields, end: u8) ?c_long {
        const none = f.rest.len != 0 and (f.rest[0] == ':' or f.rest[0] == '\n');
        const value: c_long = if (none) -1 else f.digits(c_long);
        if (f.rest.len == 0 or f.rest[0] != end) return null;
        f.rest = f.rest[1..];
        return value;
    }

    fn digits(f: *Fields, comptime T: type) T {
        var value: T = 0;
        var i: usize = 0;
        while (i < f.rest.len and std.ascii.isDigit(f.rest[i])) : (i += 1) value = value *% 10 +% (f.rest[i] - '0');
        f.rest = f.rest[i..];
        return value;
    }
};

test Fields {
    const expectEqual = std.testing.expectEqual;
    var line = ":x:12::-1:5:end\n".*;
    var f: Fields = .init(&line);
    try std.testing.expectEqualStrings(":x", std.mem.span(f.text(1).?));
    try expectEqual(12, f.number().?);
    try expectEqual(0, f.number().?);
    try expectEqual(null, f.number());
    try std.testing.expectEqualStrings("-1", std.mem.span(f.text(0).?));
    try expectEqual(5, f.optionalNumber(':').?);
    try std.testing.expectEqualStrings("end", f.rest);
    try expectEqual(null, f.text(0));

    var empty = "\n".*;
    f = .init(&empty);
    try expectEqual(null, f.text(1));
}
