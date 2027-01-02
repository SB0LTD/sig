//! `iconv`. Its tables are musl's: two bytes per character, low byte first.

const builtin = @import("builtin");
const std = @import("std");
const E = std.os.linux.E;
const symbol = @import("../../c.sig").symbol;
const multibyte = @import("../multibyte.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&iconv_open, "iconv_open");
        symbol(&iconv, "iconv");
        symbol(&iconv_close, "iconv_close");
    }
}

const iconv_t = ?*anyopaque;
const wchar_t = std.c.wchar_t;

/// A character set that is no table of 256 characters. Programs may only convert from the sets
/// with the numbers from `gb18030`, not to them.
const Kind = enum(u8) {
    utf32be = 0xc0,
    utf16le = 0xc1,
    utf16be = 0xc2,
    utf32le = 0xc3,
    ucs2be = 0xc4,
    ucs2le = 0xc5,
    wchar = 0xc6,
    ascii = 0xc7,
    utf8 = 0xc8,
    utf16 = 0xca,
    utf32 = 0xcb,
    ucs2 = 0xcc,
    euc_jp = 0xd0,
    shift_jis = 0xd1,
    iso2022_jp = 0xd2,
    gb18030 = 0xd8,
    gbk = 0xd9,
    gb2312 = 0xda,
    big5 = 0xe0,
    euc_kr = 0xe8,
    /// The number of groups of four characters that are ASCII, or Latin-1, at the start of a table.
    _,
};

/// For each character set: its names, each with a zero behind it; an empty name; its `Kind`; and,
/// if it is a table, five bytes for each four characters that differ from Latin-1, with ten bits
/// for each of them. Those are a character below 256, or a place in `legacy_chars` after that.
/// A set is known by the place of its `Kind`.
const charmaps = "utf8\x00char\x00\x00\xc8" ++
    "wchart\x00\x00\xc6" ++
    "ucs2be\x00\x00\xc4" ++
    "ucs2le\x00\x00\xc5" ++
    "utf16be\x00\x00\xc2" ++
    "utf16le\x00\x00\xc1" ++
    "ucs4be\x00utf32be\x00\x00\xc0" ++
    "ucs4le\x00utf32le\x00\x00\xc3" ++
    "ascii\x00usascii\x00iso646\x00iso646us\x00\x00\xc7" ++
    "utf16\x00\x00\xca" ++
    "ucs4\x00utf32\x00\x00\xcb" ++
    "ucs2\x00\x00\xcc" ++
    "eucjp\x00\x00\xd0" ++
    "shiftjis\x00sjis\x00cp932\x00\x00\xd1" ++
    "iso2022jp\x00\x00\xd2" ++
    "gb18030\x00\x00\xd8" ++
    "gbk\x00\x00\xd9" ++
    "gb2312\x00\x00\xda" ++
    "big5\x00bigfive\x00cp950\x00big5hkscs\x00\x00\xe0" ++
    "euckr\x00ksc5601\x00ksx1001\x00cp949\x00\x00\xe8" ++
    @embedFile("data/codepages.bin");

const legacy_chars = @embedFile("data/legacychars.bin");
const jis0208 = @embedFile("data/jis0208.bin"); // [84][94]
const rev_jis = @embedFile("data/revjis.bin"); // places in jis0208, in the order of their characters
const gb18030 = @embedFile("data/gb18030.bin"); // [126][190]
const big5 = @embedFile("data/big5.bin"); // [89][157]
const hkscs = @embedFile("data/hkscs.bin"); // [31][157], and a bit for each: add 0x20000
const ksc = @embedFile("data/ksc.bin"); // [93][94]

fn entry(table: []const u8, index: usize) u16 {
    return std.mem.readInt(u16, table[index * 2 ..][0..2], .little);
}

/// Compares without case, and skips what is no letter or digit in the program's name.
fn sameName(name: [*:0]const u8, known: [*:0]const u8) bool {
    var a = name;
    var b = known;
    while (a[0] != 0 and b[0] != 0) : ({
        a += 1;
        b += 1;
    }) {
        while (a[0] != 0 and !std.ascii.isAlphanumeric(a[0])) a += 1;
        if (a[0] | 32 != b[0]) return false;
    }
    return a[0] == b[0];
}

fn findCharmap(wanted: [*:0]const u8) ?usize {
    const name: [*:0]const u8 = if (wanted[0] == 0) "utf8" else wanted;
    var at: usize = 0;
    while (charmaps[at] != 0) {
        var found = false;
        while (charmaps[at] != 0) {
            const known: [*:0]const u8 = @ptrCast(charmaps[at..].ptr);
            if (sameName(name, known)) found = true;
            at += std.mem.len(known) + 1;
        }
        at += 1;
        if (found) return at;
        const kind: usize = charmaps[at];
        at += 1;
        if (kind <= 0x80) at += (64 - kind) * 5;
    }
    return null;
}

/// What a descriptor points at if the set to convert from has a state. Otherwise it is the value
/// of `base`, which is odd.
const Stateful = extern struct {
    base: usize,
    /// The byte order, once it is known, as a `Kind`; or the set that ISO-2022-JP has on.
    state: c_uint,
};

const Pair = struct {
    from: usize,
    to: usize,

    fn pack(pair: Pair) usize {
        return (pair.from << 16) | (pair.to << 1) | 1;
    }

    fn unpack(descriptor: usize) Pair {
        return .{ .from = descriptor >> 16, .to = (descriptor >> 1) & 0x7fff };
    }
};

fn kindAt(place: usize) Kind {
    return @fromBackingInt(charmaps[place]);
}

fn iconv_open(to_name: [*:0]const u8, from_name: [*:0]const u8) callconv(.c) iconv_t {
    const failed: iconv_t = @ptrFromInt(std.math.maxInt(usize));
    const to = findCharmap(to_name);
    const from = findCharmap(from_name);
    if (to == null or from == null or charmaps[to.?] >= @backingInt(Kind.gb18030)) {
        std.c._errno().* = @backingInt(E.INVAL);
        return failed;
    }
    const descriptor = (Pair{ .from = from.?, .to = to.? }).pack();
    switch (kindAt(from.?)) {
        .utf16, .utf32, .ucs2, .iso2022_jp => {
            const memory = std.c.malloc(@sizeOf(Stateful)) orelse return failed;
            const stateful: *Stateful = @ptrCast(@alignCast(memory));
            stateful.* = .{ .base = descriptor, .state = 0 };
            return stateful;
        },
        else => return @ptrFromInt(descriptor),
    }
}

fn iconv_close(cd: iconv_t) callconv(.c) c_int {
    if (@intFromPtr(cd) & 1 == 0) std.c.free(cd);
    return 0;
}

const Error = error{
    /// The bytes are no character of the set.
    Invalid,
    /// A character starts that goes on behind the end.
    Incomplete,
    /// The character has no room in the output.
    NoRoom,
};

/// What `len` bytes are. One character is usual; an escape sequence is none.
const Decoded = struct {
    len: usize,
    chars: [2]u32 = undefined,
    count: usize = 1,

    fn one(len: usize, char: u32) Decoded {
        return .{ .len = len, .chars = .{ char, undefined } };
    }
};

fn need(in: []const u8, len: usize) Error!void {
    if (in.len < len) return error.Incomplete;
}

fn unlessZero(char: u32) Error!u32 {
    return if (char == 0) error.Invalid else char;
}

/// The character for a byte of a set that is a table.
fn legacyMap(place: usize, byte: u32) u32 {
    const same = 4 * @as(u32, charmaps[place]);
    if (byte < same) return byte;
    const index = byte - same;
    const at = place + 1 + index * 5 / 4;
    const shift: u4 = @intCast((2 * index) % 8);
    const bits = (std.mem.readInt(u16, charmaps[at..][0..2], .little) >> shift) & 1023;
    return if (bits < 256) bits else entry(legacy_chars, bits - 256);
}

/// Halfwidth katakana, from 0xff61, have one byte in Shift JIS and its relatives.
const first_katakana = 0xff61;
fn isKatakana(char: u32) bool {
    return char >= first_katakana and char <= first_katakana + 0xdf - 0xa1;
}

fn jisChar(row: u32, column: u32) Error!u32 {
    if (row >= 84 or column >= 94) return error.Invalid;
    return unlessZero(entry(jis0208, row * 94 + column));
}

/// The characters that a table does not have follow each other in the numbers that the set gives
/// to them. Returns the one that is `count` such characters behind `start`.
fn skipKnown(table: []const u8, start: u32, count: u32) u32 {
    var first = start;
    var last = start + count;
    while (first <= last) {
        var known: u32 = 0;
        for (0..table.len / 2) |i| {
            const char = entry(table, i);
            if (char >= first and char <= last) known += 1;
        }
        // Surrogates are no characters, so no set has numbers for them.
        if (last >= 0xd800 and first < 0xe000) known += @min(last, 0xdfff) - @max(first, 0xd800) + 1;
        first = last + 1;
        last += known;
    }
    return last;
}

/// Reads one character from `in`, which has at least one byte.
fn decode(kind: Kind, place: usize, state: ?*c_uint, in: []const u8) Error!Decoded {
    const c: u32 = in[0];
    switch (kind) {
        .utf8 => {
            const char = try multibyte.decodeUtf8(in);
            return .one(char.len, char.code);
        },
        .ascii => return if (c < 128) .one(1, c) else error.Invalid,
        .wchar, .utf32be, .utf32le => {
            try need(in, 4);
            const order: std.lang.Endian = switch (kind) {
                .utf32be => .big,
                .utf32le => .little,
                else => builtin.cpu.arch.endian(),
            };
            const char = std.mem.readInt(u32, in[0..4], order);
            if (char >= 0x110000 or (char >= 0xd800 and char < 0xe000)) return error.Invalid;
            return .one(4, char);
        },
        .ucs2be, .ucs2le, .utf16be, .utf16le => {
            try need(in, 2);
            const order: std.lang.Endian = if (kind == .ucs2be or kind == .utf16be) .big else .little;
            const first = std.mem.readInt(u16, in[0..2], order);
            if (first & 0xfc00 == 0xdc00) return error.Invalid;
            if (first & 0xfc00 != 0xd800) return .one(2, first);
            if (kind == .ucs2be or kind == .ucs2le) return error.Invalid;
            try need(in, 4);
            const second = std.mem.readInt(u16, in[2..4], order);
            if (second & 0xfc00 != 0xdc00) return error.Invalid;
            return .one(4, 0x10000 + ((@as(u32, first) - 0xd800) << 10) + (second - 0xdc00));
        },
        .shift_jis => {
            if (c < 128) return .one(1, c);
            if (c >= 0xa1 and c <= 0xdf) return .one(1, c - 0xa1 + first_katakana);
            try need(in, 2);
            const d: u32 = in[1];
            const row = 2 * switch (c) {
                0x81...0x9f => c - 0x81,
                0xe0...0xef => c - 0xc1,
                else => return error.Invalid,
            };
            return switch (d) {
                0x40...0x7e => .one(2, try jisChar(row, d - 0x40)),
                0x80...0x9e => .one(2, try jisChar(row, d - 0x41)),
                0x9f...0xfc => .one(2, try jisChar(row + 1, d - 0x9f)),
                else => error.Invalid,
            };
        },
        .euc_jp => {
            if (c < 128) return .one(1, c);
            try need(in, 2);
            const d: u32 = in[1];
            if (c == 0x8e) {
                if (d < 0xa1 or d > 0xdf) return error.Invalid;
                return .one(2, d - 0xa1 + first_katakana);
            }
            return .one(2, try jisChar(c -% 0xa1, d -% 0xa1));
        },
        .iso2022_jp => {
            const set = state.?;
            if (c >= 128) return error.Invalid;
            if (c == 0x1b) {
                try need(in, 3);
                set.* = if (std.mem.eql(u8, in[1..3], "(B"))
                    0
                else if (std.mem.eql(u8, in[1..3], "(J"))
                    1
                else if (std.mem.eql(u8, in[1..3], "$@"))
                    2
                else if (std.mem.eql(u8, in[1..3], "$B"))
                    3
                else if (std.mem.eql(u8, in[1..3], "(I"))
                    4
                else
                    return error.Invalid;
                return .{ .len = 3, .count = 0 };
            }
            switch (set.*) {
                1 => return .one(1, switch (c) {
                    '\\' => 0xa5,
                    '~' => 0x203e,
                    else => c,
                }),
                2, 3 => {
                    try need(in, 2);
                    return .one(2, try jisChar(c -% 0x21, @as(u32, in[1]) -% 0x21));
                },
                4 => return switch (c) {
                    0x21...0x5f => .one(1, c - 0x21 + first_katakana),
                    0x60...0x7e => error.Invalid,
                    else => .one(1, c),
                },
                else => return .one(1, c),
            }
        },
        .gb2312, .gbk, .gb18030 => {
            if (c < 128) return .one(1, c);
            if (kind == .gb2312 and c < 0xa1) return error.Invalid;
            if (c < 0x81 or c - 0x81 >= 126) return error.Invalid;
            const row = c - 0x81;
            try need(in, 2);
            const d: u32 = in[1];
            if (kind == .gb2312 and d < 0xa1) return error.Invalid;
            if (d < 0x40 or d == 127 or d == 255) {
                if (kind != .gb18030 or d < '0' or d > '9') return error.Invalid;
                try need(in, 4);
                if (in[2] < 0x81 or in[2] == 0xff or in[3] < '0' or in[3] > '9') return error.Invalid;
                const number = ((row * 10 + (d - '0')) * 126 + (in[2] - 0x81)) * 10 + (in[3] - '0');
                // Up to U+FFFF they fill the gaps of the table, and behind are the other planes.
                if (number < 39420) return .one(4, skipKnown(gb18030, 128, number));
                if (number < 189000 or number - 189000 >= 0x100000) return error.Invalid;
                return .one(4, number - 189000 + 0x10000);
            }
            const column = if (d > 127) d - 0x41 else d - 0x40;
            return .one(2, entry(gb18030, row * 190 + column));
        },
        .big5 => {
            if (c < 128) return .one(1, c);
            try need(in, 2);
            const d: u32 = in[1];
            if (d < 0x40 or d == 255 or (d >= 127 and d < 0xa1)) return error.Invalid;
            const column = if (d >= 0xa1) d - 0x62 else d - 0x40;
            if (c >= 0xa1 and c < 0xfa) {
                const row = c - 0xa1;
                const char: u32 = entry(big5, row * 157 + column);
                if (char == 0) return error.Invalid;
                const high = row == 0x27 and (column == 0x3a or column == 0x3c or column == 0x42);
                return .one(2, if (high) char + 0x20000 else char);
            }
            // The supplement of Hong Kong has the rows around those of Big5.
            if (c < 0x87 or c == 0xff) return error.Invalid;
            const index = (if (c < 0xa1) c - 0x87 else c - 0x87 - (0xfa - 0xa1)) * 157 + column;
            const high: u32 = (entry(hkscs, 4867 + index / 16) >> @intCast(index % 16)) & 1;
            const char = (high << 17) | entry(hkscs, index);
            if (char == 0) return error.Invalid;
            if (char >> 8 != 0xdc) return .one(2, char);
            // Four characters are two in Unicode. The table has a surrogate for them.
            return .{
                .len = 2,
                .chars = .{
                    if (char & 8 == 0) 0xca else 0xea, // E or e with a circumflex,
                    if (char & 4 == 0) 0x304 else 0x30c, // and a macron or a caron over it
                },
                .count = 2,
            };
        },
        .euc_kr => {
            if (c < 128) return .one(1, c);
            try need(in, 2);
            const d: u32 = in[1];
            const row = c -% 0xa1;
            const column = d -% 0xa1;
            if (row < 93 and column < 94) return .one(2, try unlessZero(entry(ksc, row * 94 + column)));
            // The syllables that the table does not have, in the order of Unicode.
            if (c < 0x81 or c > 0xc6 or (c == 0xc6 and d > 0x52)) return error.Invalid;
            const index: u32 = switch (d) {
                'A'...'Z' => d - 'A',
                'a'...'z' => d - 'a' + 26,
                0x81...0xfe => d - 0x81 + 52,
                else => return error.Invalid,
            };
            const lead = c - 0x81;
            const number = if (lead < 0x20) 178 * lead + index else 178 * 0x20 + 84 * (lead - 0x20) + index;
            return .one(2, skipKnown(ksc, 0xac00, number));
        },
        else => {
            if (c == 0) return .one(1, 0);
            return .one(1, try unlessZero(legacyMap(place, c)));
        },
    }
}

/// The place of a character in JIS X 0208, with 0x21 added to both parts; 0 if it has none.
fn jisPlace(char: u32) u32 {
    var base: usize = 0;
    var count: usize = rev_jis.len / 2;
    while (true) {
        const place: u32 = entry(rev_jis, base + count / 2);
        const other = entry(jis0208, (place >> 8) * 94 + (place & 255));
        if (other == char) return place + 0x2121;
        if (count == 1) return 0;
        if (char < other) {
            count /= 2;
        } else {
            base += count / 2;
            count -= count / 2;
        }
    }
}

const Encoded = struct {
    bytes: [8]u8 = undefined,
    len: usize,
    /// Another character stands for one that the set does not have.
    replaced: bool = false,

    fn of(bytes: []const u8) Encoded {
        var encoded: Encoded = .{ .len = bytes.len };
        @memcpy(encoded.bytes[0..bytes.len], bytes);
        return encoded;
    }

    fn replacement(byte: u8) Encoded {
        var encoded: Encoded = .of(&.{byte});
        encoded.replaced = true;
        return encoded;
    }

    fn number(comptime T: type, value: T, order: std.lang.Endian) Encoded {
        var encoded: Encoded = .{ .len = @sizeOf(T) };
        std.mem.writeInt(T, encoded.bytes[0..@sizeOf(T)], value, order);
        return encoded;
    }
};

fn legacyByte(place: usize, char: u32) ?u8 {
    if (char < 256 and legacyMap(place, char) == char) return @intCast(char);
    var byte = 4 * @as(u32, charmaps[place]);
    while (byte < 256) : (byte += 1) if (legacyMap(place, byte) == char) return @intCast(byte);
    return null;
}

fn encode(kind: Kind, place: usize, char: u32) Error!Encoded {
    switch (kind) {
        .wchar => return .number(u32, char, builtin.cpu.arch.endian()),
        .utf8 => {
            var bytes: [4]u8 = undefined;
            const len = multibyte.encodeUtf8(char, &bytes) orelse return error.Invalid;
            return .of(bytes[0..len]);
        },
        .utf32, .utf32be => return .number(u32, char, .big),
        .utf32le => return .number(u32, char, .little),
        .ucs2, .ucs2be, .ucs2le => {
            const unit: u16 = if (char < 0x10000) @intCast(char) else 0xfffd;
            return .number(u16, unit, if (kind == .ucs2le) .little else .big);
        },
        .utf16, .utf16be, .utf16le => {
            const order: std.lang.Endian = if (kind == .utf16le) .little else .big;
            if (char < 0x10000) return .number(u16, @intCast(char), order);
            const rest = char - 0x10000;
            var encoded: Encoded = .{ .len = 4 };
            std.mem.writeInt(u16, encoded.bytes[0..2], @truncate((rest >> 10) | 0xd800), order);
            std.mem.writeInt(u16, encoded.bytes[2..4], @intCast((rest & 0x3ff) | 0xdc00), order);
            return encoded;
        },
        .ascii => return if (char < 128) .of(&.{@intCast(char)}) else .replacement('*'),
        .shift_jis, .euc_jp, .iso2022_jp => return encodeJapanese(kind, char),
        else => {
            if (legacyByte(place, char)) |byte| return .of(&.{byte});
            return .replacement(legacyByte(place, '*') orelse '*');
        },
    }
}

fn encodeJapanese(kind: Kind, char: u32) Encoded {
    if (char < 128) return .of(&.{@intCast(char)});
    switch (kind) {
        .shift_jis => {
            if (char == 0xa5) return .replacement('\\');
            if (char == 0x203e) return .replacement('~');
            if (isKatakana(char)) return .of(&.{@intCast(char - first_katakana + 0xa1)});
        },
        .euc_jp => {
            if (isKatakana(char)) return .of(&.{ 0x8e, @intCast(char - first_katakana + 0xa1) });
        },
        else => {
            // Each character switches to its set and back, so that the output needs no state.
            if (char == 0xa5) return .of("\x1b(J\\\x1b(B");
            if (char == 0x203e) return .of("\x1b(J~\x1b(B");
            if (isKatakana(char))
                return .of(&.{ 0x1b, '(', 'I', @intCast(char - first_katakana + 0x21), 0x1b, '(', 'B' });
        },
    }
    const jis = jisPlace(char);
    if (jis == 0) return .replacement('*');
    const row = jis >> 8;
    const column = jis & 255;
    return switch (kind) {
        .shift_jis => .of(&.{
            @intCast((row + 1) / 2 + @as(u32, if (row < 95) 112 else 176)),
            @intCast(if (row % 2 == 1) column + 31 + column / 96 else column + 126),
        }),
        .euc_jp => .of(&.{ @intCast(row + 0x80), @intCast(column + 0x80) }),
        else => .of(&.{ 0x1b, '$', 'B', @intCast(row), @intCast(column), 0x1b, '(', 'B' }),
    };
}

/// Finds the byte order of text in a set that may have either. Returns the length of the mark.
fn findOrder(kind: Kind, state: *c_uint, in: []const u8) Error!usize {
    if (state.* != 0) return 0;
    if (kind == .utf32) {
        try need(in, 4);
        const mark = std.mem.readInt(u32, in[0..4], .big);
        state.* = @backingInt(if (mark == 0xfffe0000) Kind.utf32le else Kind.utf32be);
        return if (mark == 0xfffe0000 or mark == 0xfeff) 4 else 0;
    }
    try need(in, 2);
    const mark = std.mem.readInt(u16, in[0..2], .big);
    const little = mark == 0xfffe;
    state.* = @backingInt(if (kind == .ucs2)
        (if (little) Kind.ucs2le else Kind.ucs2be)
    else
        (if (little) Kind.utf16le else Kind.utf16be));
    return if (little or mark == 0xfeff) 2 else 0;
}

fn iconv(
    cd: iconv_t,
    noalias maybe_in: ?*?[*]const u8,
    noalias in_left: ?*usize,
    noalias out: ?*[*]u8,
    noalias out_left: ?*usize,
) callconv(.c) usize {
    const in = maybe_in orelse return 0;
    if (in.* == null or in_left.?.* == 0) return 0;

    const address = @intFromPtr(cd);
    const stateful: ?*Stateful = if (address & 1 == 0) @ptrFromInt(address) else null;
    const pair: Pair = .unpack(if (stateful) |s| s.base else address);
    var replaced: usize = 0;
    convert(pair, if (stateful) |s| &s.state else null, in, in_left.?, out.?, out_left.?, &replaced) catch |err| {
        std.c._errno().* = @backingInt(switch (err) {
            error.Invalid => E.ILSEQ,
            error.NoRoom => E.@"2BIG",
            error.Incomplete => E.INVAL,
        });
        return std.math.maxInt(usize);
    };
    return replaced;
}

/// Moves the pointers behind each character when it is written.
fn convert(
    pair: Pair,
    state: ?*c_uint,
    in: *?[*]const u8,
    in_left: *usize,
    out: *[*]u8,
    out_left: *usize,
    replaced: *usize,
) Error!void {
    var from = kindAt(pair.from);
    const to = kindAt(pair.to);
    switch (from) {
        .utf16, .utf32, .ucs2 => {
            const mark = try findOrder(from, state.?, in.*.?[0..in_left.*]);
            in.* = in.*.? + mark;
            in_left.* -= mark;
            from = @fromBackingInt(@as(u8, @intCast(state.?.*)));
        },
        else => {},
    }
    while (in_left.* != 0) {
        const char = try decode(from, pair.from, state, in.*.?[0..in_left.*]);

        var bytes: [2 * 8]u8 = undefined;
        var len: usize = 0;
        var any_replaced = false;
        for (char.chars[0..char.count]) |code| {
            const encoded = try encode(to, pair.to, code);
            @memcpy(bytes[len..][0..encoded.len], encoded.bytes[0..encoded.len]);
            len += encoded.len;
            any_replaced = any_replaced or encoded.replaced;
        }
        if (len > out_left.*) return error.NoRoom;
        @memcpy(out.*[0..len], bytes[0..len]);
        out.* += len;
        out_left.* -= len;
        in.* = in.*.? + char.len;
        in_left.* -= char.len;
        replaced.* += @intFromBool(any_replaced);
    }
}

fn testConvert(to: [*:0]const u8, from: [*:0]const u8, in: []const u8, expected: []const u8, replaced: usize) !void {
    const pair: Pair = .{ .to = findCharmap(to).?, .from = findCharmap(from).? };
    try std.testing.expectEqual(pair, Pair.unpack(pair.pack()));
    var state: c_uint = 0;
    var in_ptr: ?[*]const u8 = in.ptr;
    var in_left = in.len;
    var buffer: [64]u8 = undefined;
    var out_ptr: [*]u8 = &buffer;
    var out_left: usize = buffer.len;
    var count: usize = 0;
    try convert(pair, &state, &in_ptr, &in_left, &out_ptr, &out_left, &count);
    try std.testing.expectEqualSlices(u8, expected, buffer[0 .. buffer.len - out_left]);
    try std.testing.expectEqual(0, in_left);
    try std.testing.expectEqual(replaced, count);
}

test "conversions" {
    try testConvert("UTF-8", "ISO-8859-1", "caf\xe9", "caf\xc3\xa9", 0);
    try testConvert("latin1", "", "caf\xc3\xa9\xe2\x82\xac", "caf\xe9*", 1);
    try testConvert("utf8", "windows-1252", "\x80", "\xe2\x82\xac", 0);
    try testConvert("cp1252", "utf8", "\xe2\x82\xac", "\x80", 0);
    try testConvert("KOI8-R", "UTF-8", "\xd0\x9f", "\xf0", 0);
    try testConvert("US-ASCII", "UTF-8", "a\xc3\xa9", "a*", 1);
    try testConvert("UTF-16LE", "UTF-8", "A\xf0\x9f\x98\x80", "A\x00\x3d\xd8\x00\xde", 0);
    try testConvert("UTF-8", "UTF-16", "\xff\xfeA\x00\x3d\xd8\x00\xde", "A\xf0\x9f\x98\x80", 0);
    try testConvert("UTF-8", "UTF-16", "\x00A", "A", 0);
    try testConvert("UTF-32", "UTF-8", "A", "\x00\x00\x00A", 0);
    try testConvert("UTF-8", "UTF-32", "\xff\xfe\x00\x00A\x00\x00\x00", "A", 0);
    try testConvert("UCS-2LE", "UTF-8", "\xf0\x9f\x98\x80", "\xfd\xff", 0);
}

test "Chinese, Japanese and Korean" {
    const nihongo = "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e";
    try testConvert("UTF-8", "Shift_JIS", "\x93\xfa\x96\x7b\x8c\xea", nihongo, 0);
    try testConvert("SJIS", "UTF-8", nihongo, "\x93\xfa\x96\x7b\x8c\xea", 0);
    try testConvert("UTF-8", "EUC-JP", "\xc6\xfc\xcb\xdc\xb8\xec", nihongo, 0);
    try testConvert("EUC-JP", "UTF-8", nihongo ++ "\xef\xbd\xb1", "\xc6\xfc\xcb\xdc\xb8\xec\x8e\xb1", 0);
    try testConvert("UTF-8", "ISO-2022-JP", "\x1b$BF|K\\\x1b(B!", "\xe6\x97\xa5\xe6\x9c\xac!", 0);
    try testConvert("ISO-2022-JP", "UTF-8", "\xe6\x97\xa5", "\x1b$BF|\x1b(B", 0);
    try testConvert("UTF-8", "GB2312", "\xd6\xd0\xce\xc4", "\xe4\xb8\xad\xe6\x96\x87", 0);
    try testConvert("UTF-8", "GB18030", "\x81\x30\x81\x30", "\xc2\x80", 0);
    try testConvert("UTF-8", "GB18030", "\x84\x31\xa4\x39", "\xef\xbf\xbf", 0);
    try testConvert("UTF-8", "GB18030", "\x90\x30\x81\x30", "\xf0\x90\x80\x80", 0);
    try testConvert("UTF-8", "GB18030", "\xe3\x32\x9a\x35", "\xf4\x8f\xbf\xbf", 0);
    try testConvert("UTF-8", "BIG5", "\xa4\xa4\xa4\xe5", "\xe4\xb8\xad\xe6\x96\x87", 0);
    try testConvert("UTF-8", "BIG5", "\x88\x62\x88\xa5", "\xc3\x8a\xcc\x84\xc3\xaa\xcc\x8c", 0);
    try testConvert("UTF-8", "EUC-KR", "\xb0\xa1\x81\x41", "\xea\xb0\x80\xea\xb0\x82", 0);
}

test "wrong text" {
    const expectError = std.testing.expectError;
    try expectError(error.Invalid, testConvert("UTF-8", "UTF-8", "\xff", "", 0));
    try expectError(error.Incomplete, testConvert("UTF-8", "UTF-8", "a\xe2\x82", "", 0));
    try expectError(error.Invalid, testConvert("UTF-8", "UTF-16BE", "\xdc\x00", "", 0));
    try expectError(error.Incomplete, testConvert("UTF-8", "Shift_JIS", "\x93", "", 0));
    try expectError(error.Invalid, testConvert("UTF-8", "EUC-JP", "\xff\xff", "", 0));
    try expectError(error.NoRoom, testConvert("UTF-32", "UTF-8", "0123456789abcdefg", "", 0));
}
