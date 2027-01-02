//! Files with the translations of messages, as GNU's `msgfmt` makes them, and the expressions in
//! them that choose the plural.

const std = @import("std");
const impl = @import("impl.sig");

pub fn fromMap(map: *const impl.LocaleMap) []align(4) const u8 {
    return @as([*]align(4) const u8, @ptrCast(@alignCast(map.map.?)))[0..map.map_size];
}

const magic = 0x950412de;

const Reader = struct {
    bytes: []align(4) const u8,
    swapped: bool,

    fn word(reader: Reader, index: usize) u32 {
        const words: [*]const u32 = @ptrCast(reader.bytes.ptr);
        return if (reader.swapped) @byteSwap(words[index]) else words[index];
    }

    /// The text that a pair of words describes: its length without the zero at its end, and where
    /// it starts.
    fn text(reader: Reader, index: usize) ?[:0]const u8 {
        const len = reader.word(index);
        const start = reader.word(index + 1);
        const size = reader.bytes.len;
        if (start >= size or len >= size - start or reader.bytes[start + len] != 0) return null;
        return reader.bytes[start..][0..len :0];
    }
};

/// `__mo_lookup`: the translation of a message, with its plurals behind it, each after a zero.
pub fn find(file: []align(4) const u8, msg: [*:0]const u8) ?[:0]const u8 {
    if (file.len < 5 * 4) return null;
    var reader: Reader = .{ .bytes = file, .swapped = false };
    reader.swapped = reader.word(0) != magic;
    const count: usize = reader.word(2);
    const originals: usize = reader.word(3);
    const translations: usize = reader.word(4);
    if (count == 0 or count >= file.len / 4) return null;
    const table_size = 8 * count;
    for ([_]usize{ originals, translations }) |table| {
        if (table % 4 != 0 or table >= file.len or file.len - table < table_size) return null;
    }

    var low: usize = 0;
    var high: usize = count;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const original = reader.text(originals / 4 + 2 * middle) orelse return null;
        // A message with plurals has those behind a zero, which ends the comparison.
        switch (std.mem.orderZ(u8, msg, original.ptr)) {
            .eq => return reader.text(translations / 4 + 2 * middle),
            .lt => high = middle,
            .gt => low = middle + 1,
        }
    }
    return null;
}

/// The arithmetic is that of `unsigned long`. Parentheses may be about 30 deep.
///
///     Start = Expr ';'
///     Expr  = Or | Or '?' Expr ':' Expr
///     Or    = And | Or '||' And
///     And   = Eq | And '&&' Eq
///     Eq    = Rel | Eq '==' Rel | Eq '!=' Rel
///     Rel   = Add | Rel '<=' Add | Rel '>=' Add | Rel '<' Add | Rel '>' Add
///     Add   = Mul | Add '+' Mul | Add '-' Mul
///     Mul   = Prim | Mul '*' Prim | Mul '/' Prim | Mul '%' Prim
///     Prim  = '(' Expr ')' | '!' Prim | decimal | 'n'
const Parser = struct {
    rest: [*:0]const u8,
    n: c_ulong,

    const Error = error{Invalid};
    const Op = enum { either, both, equal, unequal, at_least, at_most, more, less, add, sub, mul, rem, div };

    fn skipSpace(p: *Parser) void {
        while (std.ascii.isWhitespace(p.rest[0])) p.rest += 1;
    }

    fn take(p: *Parser, char: u8) bool {
        if (p.rest[0] != char) return false;
        p.rest += 1;
        return true;
    }

    fn primary(p: *Parser, depth: u8) Error!c_ulong {
        if (depth == 0) return error.Invalid;
        p.skipSpace();
        defer p.skipSpace();
        if (std.ascii.isDigit(p.rest[0])) {
            var value: c_ulong = 0;
            while (std.ascii.isDigit(p.rest[0])) : (p.rest += 1) {
                value = std.math.mul(c_ulong, value, 10) catch return error.Invalid;
                value = std.math.add(c_ulong, value, p.rest[0] - '0') catch return error.Invalid;
            }
            return value;
        }
        if (p.take('n')) return p.n;
        if (p.take('!')) return @intFromBool(try p.primary(depth - 1) == 0);
        if (!p.take('(')) return error.Invalid;
        const value = try p.expression(depth - 1);
        return if (p.take(')')) value else error.Invalid;
    }

    const Operator = struct { op: Op, strength: u8, len: u8 };

    fn known(op: Op, strength: u8, len: u8) Operator {
        return .{ .op = op, .strength = strength, .len = len };
    }

    /// The operator that comes next, if it binds stronger than `above`.
    fn operator(p: *Parser, above: u8) ?Operator {
        const char = p.rest[0];
        const then: u8 = if (char == 0) 0 else p.rest[1];
        const next = switch (char) {
            '|' => if (then == '|') known(.either, 1, 2) else return null,
            '&' => if (then == '&') known(.both, 2, 2) else return null,
            '=' => if (then == '=') known(.equal, 3, 2) else return null,
            '!' => if (then == '=') known(.unequal, 3, 2) else return null,
            '>' => if (then == '=') known(.at_least, 4, 2) else known(.more, 4, 1),
            '<' => if (then == '=') known(.at_most, 4, 2) else known(.less, 4, 1),
            '+' => known(.add, 5, 1),
            '-' => known(.sub, 5, 1),
            '*' => known(.mul, 6, 1),
            '%' => known(.rem, 6, 1),
            '/' => known(.div, 6, 1),
            else => return null,
        };
        if (next.strength <= above) return null;
        p.rest += next.len;
        return next;
    }

    fn binary(p: *Parser, above: u8, depth: u8) Error!c_ulong {
        if (depth == 0) return error.Invalid;
        var a = try p.primary(depth - 1);
        while (p.operator(above)) |next| {
            const b = try p.binary(next.strength, depth - 1);
            a = switch (next.op) {
                .either => @intFromBool(a != 0 or b != 0),
                .both => @intFromBool(a != 0 and b != 0),
                .equal => @intFromBool(a == b),
                .unequal => @intFromBool(a != b),
                .at_least => @intFromBool(a >= b),
                .at_most => @intFromBool(a <= b),
                .more => @intFromBool(a > b),
                .less => @intFromBool(a < b),
                .add => a +% b,
                .sub => a -% b,
                .mul => a *% b,
                .rem => if (b == 0) return error.Invalid else a % b,
                .div => if (b == 0) return error.Invalid else a / b,
            };
        }
        return a;
    }

    fn expression(p: *Parser, depth: u8) Error!c_ulong {
        if (depth == 0) return error.Invalid;
        const condition = try p.binary(0, depth - 1);
        if (!p.take('?')) return condition;
        const yes = try p.expression(depth - 1);
        if (!p.take(':')) return error.Invalid;
        const no = try p.expression(depth - 1);
        return if (condition != 0) yes else no;
    }
};

/// `__pleval`: which plural the number `n` has. `null` if the expression is wrong.
pub fn plural(rule: [*:0]const u8, n: c_ulong) ?c_ulong {
    var parser: Parser = .{ .rest = rule, .n = n };
    const value = parser.expression(100) catch return null;
    return if (parser.rest[0] == ';') value else null;
}

test plural {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0, plural("n!=1;", 1).?);
    try expectEqual(1, plural("n!=1;", 0).?);
    const russian = "n%10==1 && n%100!=11 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2;";
    for ([_][2]c_ulong{ .{ 1, 0 }, .{ 21, 0 }, .{ 11, 2 }, .{ 2, 1 }, .{ 24, 1 }, .{ 12, 2 }, .{ 5, 2 } }) |case| {
        try expectEqual(case[1], plural(russian, case[0]).?);
    }
    try expectEqual(5, plural(" 10 - 2 - 3 ;", 0).?);
    try expectEqual(7, plural("1+2*3;", 0).?);
    try expectEqual(1, plural("!!n;", 9).?);
    for ([_][*:0]const u8{ "", "n", "n/0;", "n%0;", "(n;", "n ? 1;", "n & 1;", "99999999999999999999999;" }) |wrong| {
        try std.testing.expect(plural(wrong, 1) == null);
    }
    const deep: [1000:0]u8 = @splat('(');
    try std.testing.expect(plural(&deep, 1) == null);
}

test find {
    // Two messages: "" has the header, and "cat\x00cats" two plurals.
    const words = [_]u32{ magic, 0, 2, 20, 36, 0, 52, 8, 53, 3, 62, 10, 66 };
    const strings = "\x00" ++ "cat\x00cats\x00" ++ "top\x00" ++ "chat\x00chats\x00";
    var bytes: [words.len * 4 + strings.len]u8 align(4) = undefined;
    @memcpy(bytes[0 .. words.len * 4], std.mem.asBytes(&words));
    bytes[words.len * 4 ..].* = strings.*;
    try std.testing.expectEqualStrings("top", find(&bytes, "").?);
    try std.testing.expectEqualStrings("chat\x00chats", find(&bytes, "cat").?);
    try std.testing.expect(find(&bytes, "dog") == null);

    for (0..words.len) |i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @byteSwap(words[i]), @import("builtin").cpu.arch.endian());
    try std.testing.expectEqualStrings("top", find(&bytes, "").?);
}
