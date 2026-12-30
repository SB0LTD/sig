//! The names 32-bit x86 Windows gives to C symbols: `_name` for cdecl functions and data,
//! `_name@N` for stdcall and `@name@N` for fastcall, where N is the size of the parameters.

const std = @import("std");

pub const Kind = enum { cdecl, stdcall, fastcall };

/// The bytes `write` needs for a name of `len` bytes.
pub fn capacity(len: usize) usize {
    return len + 1 + 1 + 10;
}

/// `buf` holds at least `capacity(name.len)` bytes. A name that starts with the byte 1 is
/// already complete, and so is a C++ name.
pub fn write(buf: []u8, name: []const u8, kind: Kind, parameter_bytes: u32) []const u8 {
    if (std.mem.startsWith(u8, name, "\x01")) return copy(buf, name[1..]);
    if (std.mem.startsWith(u8, name, "?")) return copy(buf, name);
    buf[0] = if (kind == .fastcall) '@' else '_';
    @memcpy(buf[1..][0..name.len], name);
    var n = 1 + name.len;
    if (kind != .cdecl) {
        buf[n] = '@';
        n += 1;
        var digits: [10]u8 = undefined;
        var left = parameter_bytes;
        var count: usize = 0;
        while (count == 0 or left != 0) : (count += 1) {
            digits[count] = '0' + @as(u8, @intCast(left % 10));
            left /= 10;
        }
        while (count != 0) : (n += 1) {
            count -= 1;
            buf[n] = digits[count];
        }
    }
    return buf[0..n];
}

fn copy(buf: []u8, name: []const u8) []const u8 {
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// The name in the C source, as DLLs without an import library export it.
pub fn undecorate(name: []const u8) []const u8 {
    if (name.len < 2) return name;
    if (name[0] != '_' and name[0] != '@') return name;
    const rest = name[1..];
    const at = std.mem.lastIndexOfScalar(u8, rest, '@') orelse return rest;
    if (at == 0 or at + 1 == rest.len) return rest;
    for (rest[at + 1 ..]) |c| if (c < '0' or c > '9') return rest;
    return rest[0..at];
}

test "decorated names" {
    const eq = std.testing.expectEqualStrings;
    var buf: [64]u8 = undefined;
    try eq("_memcpy", write(&buf, "memcpy", .cdecl, 12));
    try eq("_ExitProcess@4", write(&buf, "ExitProcess", .stdcall, 4));
    try eq("_GetTickCount@0", write(&buf, "GetTickCount", .stdcall, 0));
    try eq("@f@120", write(&buf, "f", .fastcall, 120));
    try eq("__alldiv", write(&buf, "\x01__alldiv", .stdcall, 16));
    try eq("ExitProcess", undecorate("_ExitProcess@4"));
    try eq("_tls_used", undecorate("__tls_used"));
    try eq("f", undecorate("@f@120"));
    try eq("a@b", undecorate("_a@b"));
}
