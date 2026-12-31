//! The letters around the digits of a number in C, for macros that are translated as text.

const std = @import("std");

/// The names go into the translated program: `promoteIntLiteral` of std takes them.
pub const Prefix = enum {
    binary,
    octal,
    hex,
    decimal,

    /// `text` begins with a digit or a point.
    pub fn fromString(text: []const u8) Prefix {
        if (text.len < 2 or text[0] != '0') return .decimal;
        switch (text[1]) {
            'x', 'X' => return if (text.len == 2) .decimal else .hex,
            'b', 'B' => return if (text.len == 2) .decimal else .binary,
            '0'...'9', '\'' => {},
            // `0u`, `0.5`, `0e1`
            else => return .decimal,
        }
        // `012` but `012.5`, `08e1`
        return if (std.mem.findAny(u8, text, "eE.") == null) .octal else .decimal;
    }

    pub fn stringLen(p: Prefix) usize {
        return switch (p) {
            .binary, .hex => 2,
            .octal => 1,
            .decimal => 0,
        };
    }

    pub fn digitAllowed(p: Prefix, c: u8) bool {
        return switch (p) {
            .binary => c == '0' or c == '1',
            .octal => c >= '0' and c <= '7',
            .decimal => std.ascii.isDigit(c),
            .hex => std.ascii.isHex(c),
        };
    }
};

pub const Suffix = enum {
    None,
    U,
    L,
    UL,
    LL,
    ULL,
    I8,
    UI8,
    I16,
    UI16,
    I32,
    UI32,
    I64,
    UI64,
    F16,
    F,
    F32,
    F32x,
    F64,
    L_float,
    F64x,
    W,
    Q,
    F128,
    /// `wb`, `uwb`
    bit_int,
    /// `__bf16` and decimal numbers.
    rare_float,
    imaginary,

    /// Null: C has no such suffix. `sized`: Visual C++'s `i64`.
    pub fn fromString(text: []const u8, kind: enum { int, float }, sized: bool) ?Suffix {
        if (text.len > 6) return null;
        var buf: [6]u8 = undefined;
        std.ascii.lowerString(buf[0..text.len], text);
        const s = buf[0..text.len];
        if (kind == .float) {
            if (floats.get(s)) |x| return x;
            // `fi`, `if`
            if (s.len == 0) return null;
            if (isI(s[0]) and (s.len == 1 or floats.has(s[1..]))) return .imaginary;
            return if (isI(s[s.len - 1]) and floats.has(s[0 .. s.len - 1])) .imaginary else null;
        }
        // `lL` is none.
        if (std.mem.find(u8, text, "lL") != null or std.mem.find(u8, text, "Ll") != null) return null;
        if (sized) if (sizes.get(s)) |x| return x;
        if (ints.get(s)) |x| return x;
        for (s, 0..) |c, i| if (isI(c)) {
            var rest: [6]u8 = undefined;
            @memcpy(rest[0..i], s[0..i]);
            @memcpy(rest[i..][0 .. s.len - i - 1], s[i + 1 ..]);
            return if (ints.has(rest[0 .. s.len - 1])) .imaginary else null;
        };
        return null;
    }
    fn isI(c: u8) bool {
        return c == 'i' or c == 'j';
    }
};

const ints = std.StaticStringMap(Suffix).initComptime(.{
    .{ "", .None },   .{ "u", .U },      .{ "l", .L },     .{ "ul", .UL },       .{ "lu", .UL },
    .{ "ll", .LL },   .{ "ull", .ULL },  .{ "llu", .ULL }, .{ "wb", .bit_int }, .{ "uwb", .bit_int },
    .{ "wbu", .bit_int },
});
const sizes = std.StaticStringMap(Suffix).initComptime(.{
    .{ "i8", .I8 },     .{ "ui8", .UI8 },   .{ "i16", .I16 }, .{ "ui16", .UI16 },
    .{ "i32", .I32 },   .{ "ui32", .UI32 }, .{ "i64", .I64 }, .{ "ui64", .UI64 },
});
const floats = std.StaticStringMap(Suffix).initComptime(.{
    .{ "", .None },             .{ "f", .F },           .{ "l", .L_float },     .{ "f16", .F16 },
    .{ "f32", .F32 },           .{ "f64", .F64 },       .{ "f128", .F128 },     .{ "f32x", .F32x },
    .{ "f64x", .F64x },         .{ "w", .W },           .{ "q", .Q },           .{ "bf16", .rare_float },
    .{ "df", .rare_float },     .{ "dd", .rare_float }, .{ "dl", .rare_float }, .{ "d32", .rare_float },
    .{ "d64", .rare_float },    .{ "d128", .rare_float },
});

test "prefixes and suffixes" {
    const expect = std.testing.expect;
    try expect(Prefix.fromString("0") == .decimal);
    try expect(Prefix.fromString("0UL") == .decimal);
    try expect(Prefix.fromString("0777") == .octal);
    try expect(Prefix.fromString("09.5") == .decimal);
    try expect(Prefix.fromString("0x1e") == .hex);
    try expect(Prefix.fromString("0b11") == .binary);
    try expect(Suffix.fromString("uLL", .int, false) == .ULL);
    try expect(Suffix.fromString("lL", .int, false) == null);
    try expect(Suffix.fromString("ui64", .int, true) == .UI64);
    try expect(Suffix.fromString("ui64", .int, false) == null);
    try expect(Suffix.fromString("ULi", .int, false) == .imaginary);
    try expect(Suffix.fromString("L", .float, false) == .L_float);
    try expect(Suffix.fromString("fi", .float, false) == .imaginary);
    try expect(Suffix.fromString("abc", .int, false) == null);
}
