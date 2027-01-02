//! Characters of several bytes. In the "C" locale a byte above 0x7f is a character of its own,
//! which has one of the codes from 0xdf80; in every other locale text is UTF-8.

const builtin = @import("builtin");
const std = @import("std");
const wchar_t = std.c.wchar_t;
const wint_t = std.c.wint_t;
const currentUtf8 = @import("locale/impl.sig").currentUtf8;
const E = std.os.linux.E;
const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&btowc, "btowc");
        symbol(&wctob, "wctob");
        symbol(&mblen, "mblen");
        symbol(&mbtowc, "mbtowc");
        symbol(&wctomb, "wctomb");
        symbol(&mbsinit, "mbsinit");
        symbol(&mbrlen, "mbrlen");
        symbol(&mbrtowc, "mbrtowc");
        symbol(&wcrtomb, "wcrtomb");
        symbol(&mbrtoc16, "mbrtoc16");
        symbol(&c16rtomb, "c16rtomb");
        symbol(&mbrtoc32, "mbrtoc32");
        symbol(&c32rtomb, "c32rtomb");
        symbol(&mbstowcs, "mbstowcs");
        symbol(&mbsrtowcs, "mbsrtowcs");
        symbol(&mbsnrtowcs, "mbsnrtowcs");
        symbol(&wcstombs, "wcstombs");
        symbol(&wcsrtombs, "wcsrtombs");
        symbol(&wcsnrtombs, "wcsnrtombs");
    }
}

/// What a program sees as `(size_t)-1`: the bytes are no character.
const invalid = std.math.maxInt(usize);
/// `(size_t)-2`: the bytes are the start of a character.
const incomplete = invalid - 1;
/// `(size_t)-3`: the character comes from bytes that were read before.
const pending = invalid - 2;

/// The first member of `mbstate_t`. 0 at the start of a character.
const State = c_uint;

fn failInvalid() usize {
    std.c._errno().* = @backingInt(E.ILSEQ);
    return invalid;
}

fn codeUnit(byte: u8) wchar_t {
    return @as(wchar_t, 0xdf00) + byte;
}

fn isCodeUnit(wc: u32) bool {
    return wc >= 0xdf80 and wc <= 0xdfff;
}

// A state has the bits of the character so far at its low end, and above them what may follow.
// Every byte moves it up by six bits. The topmost bit is set as long as another byte has to
// follow. The six highest bits are a negative number that checks the next byte's range: it is too
// low for the second bytes that would make an overlong form, a surrogate or a code that is too
// large.

const first_lead = 0xc2;
const last_lead = 0xf4;

/// The bits that let a byte from `from` to before `to` follow, where `from` is 0x80 or `to` 0xc0.
fn range(from: u32, to: u32) u32 {
    return (if (from == 0x80) 0x40 -% to else 0 -% from) << 23;
}

const any_follows = range(0x80, 0xc0);

/// The state behind each first byte of a character.
const lead_states: [last_lead - first_lead + 1]u32 = blk: {
    var states: [last_lead - first_lead + 1]u32 = undefined;
    for (&states, 0..) |*state, i| {
        const lead: u32 = @intCast(first_lead + i);
        state.* = switch (lead) {
            0xc2...0xdf => any_follows | (lead & 0x1f),
            0xe0...0xef => (any_follows >> 6) | (lead & 0xf) | switch (lead) {
                0xe0 => range(0xa0, 0xc0),
                0xed => range(0x80, 0xa0),
                else => any_follows,
            },
            else => (any_follows >> 6) | (any_follows >> 12) | (lead & 7) | switch (lead) {
                0xf0 => range(0x90, 0xc0),
                0xf4 => range(0x80, 0x90),
                else => any_follows,
            },
        };
    }
    break :blk states;
};

fn outOfRange(state: u32, byte: u8) bool {
    const high: i32 = byte >> 3;
    const offset = @as(i32, @bitCast(state)) >> 26;
    return ((high - 0x10) | (high + offset)) & ~@as(i32, 7) != 0;
}

const Step = union(enum) {
    /// `len` counts the bytes of this call only.
    done: struct { code: u32, len: usize },
    partial: u32,
    invalid,
};

/// Reads one character of UTF-8 from at most `n` bytes. It reads no byte behind a wrong one, so
/// `n` may be too large for text that ends with a zero.
fn step(start: u32, s: [*]const u8, n: usize) Step {
    var state = start;
    var i: usize = 0;
    if (n == 0) return .{ .partial = state };
    if (state == 0) {
        if (s[0] < 0x80) return .{ .done = .{ .code = s[0], .len = 1 } };
        if (s[0] < first_lead or s[0] > last_lead) return .invalid;
        state = lead_states[s[0] - first_lead];
        i = 1;
        if (n == 1) return .{ .partial = state };
    }
    if (outOfRange(state, s[i])) return .invalid;
    while (true) {
        state = (state << 6) | (s[i] & 0x3f);
        i += 1;
        if (state >> 31 == 0) return .{ .done = .{ .code = state, .len = i } };
        if (i == n) return .{ .partial = state };
        if (s[i] & 0xc0 != 0x80) return .invalid;
    }
}

/// For `iconv`, which does not depend on the locale.
pub fn decodeUtf8(bytes: []const u8) error{ Invalid, Incomplete }!struct { code: u32, len: usize } {
    return switch (step(0, bytes.ptr, bytes.len)) {
        .done => |char| .{ .code = char.code, .len = char.len },
        .partial => error.Incomplete,
        .invalid => error.Invalid,
    };
}

/// The length, or `null` for a code that is no character.
pub fn encodeUtf8(code: u32, out: *[4]u8) ?usize {
    switch (code) {
        0...0x7f => {
            out[0] = @intCast(code);
            return 1;
        },
        0x80...0x7ff => {
            out[0] = @intCast(0xc0 | (code >> 6));
            out[1] = @intCast(0x80 | (code & 0x3f));
            return 2;
        },
        0x800...0xd7ff, 0xe000...0xffff => {
            out[0] = @intCast(0xe0 | (code >> 12));
            out[1] = @intCast(0x80 | ((code >> 6) & 0x3f));
            out[2] = @intCast(0x80 | (code & 0x3f));
            return 3;
        },
        0x10000...0x10ffff => {
            out[0] = @intCast(0xf0 | (code >> 18));
            out[1] = @intCast(0x80 | ((code >> 12) & 0x3f));
            out[2] = @intCast(0x80 | ((code >> 6) & 0x3f));
            out[3] = @intCast(0x80 | (code & 0x3f));
            return 4;
        },
        else => return null,
    }
}

fn btowc(c: c_int) callconv(.c) wint_t {
    const byte: u8 = @truncate(@as(c_uint, @bitCast(c)));
    if (byte < 0x80) return byte;
    if (c != -1 and !currentUtf8()) return @bitCast(codeUnit(byte));
    return std.math.maxInt(wint_t);
}

fn wctob(wc: wint_t) callconv(.c) c_int {
    if (wc < 0x80) return @intCast(wc);
    if (isCodeUnit(wc) and !currentUtf8()) return @as(u8, @truncate(wc));
    return -1;
}

fn mblen(s: ?[*]const u8, n: usize) callconv(.c) c_int {
    return mbtowc(null, s, n);
}

fn mbtowc(noalias wc: ?*wchar_t, noalias src: ?[*]const u8, n: usize) callconv(.c) c_int {
    const s = src orelse return 0;
    if (n != 0 and s[0] >= 0x80 and !currentUtf8()) {
        if (wc) |p| p.* = codeUnit(s[0]);
        return 1;
    }
    switch (step(0, s, n)) {
        .done => |char| {
            if (wc) |p| p.* = @bitCast(char.code);
            return if (char.code == 0) 0 else @intCast(char.len);
        },
        else => {
            _ = failInvalid();
            return -1;
        },
    }
}

fn wctomb(s: ?[*]u8, wc: wchar_t) callconv(.c) c_int {
    if (s == null) return 0;
    const len = wcrtomb(s, wc, null);
    return if (len == invalid) -1 else @intCast(len);
}

fn mbsinit(st: ?*const State) callconv(.c) c_int {
    return @intFromBool(st == null or st.?.* == 0);
}

fn mbrlen(noalias s: ?[*]const u8, n: usize, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    return mbrtowc(null, s, n, st orelse &own.state);
}

pub fn mbrtowc(noalias wc: ?*wchar_t, noalias src: ?[*]const u8, n: usize, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    const state = st orelse &own.state;
    const s = src orelse {
        if (state.* == 0) return 0;
        state.* = 0;
        return failInvalid();
    };
    if (n == 0) return incomplete;
    if (state.* == 0 and s[0] >= 0x80 and !currentUtf8()) {
        if (wc) |p| p.* = codeUnit(s[0]);
        return 1;
    }
    switch (step(state.*, s, n)) {
        .done => |char| {
            state.* = 0;
            if (wc) |p| p.* = @bitCast(char.code);
            return if (char.code == 0) 0 else char.len;
        },
        .partial => |next| {
            state.* = next;
            return incomplete;
        },
        .invalid => {
            state.* = 0;
            return failInvalid();
        },
    }
}

pub fn wcrtomb(noalias dest: ?[*]u8, wide: wchar_t, noalias st: ?*State) callconv(.c) usize {
    _ = st;
    const s = dest orelse return 1;
    const code: u32 = @bitCast(wide);
    if (code >= 0x80 and !currentUtf8()) {
        if (!isCodeUnit(code)) return failInvalid();
        s[0] = @truncate(code);
        return 1;
    }
    var bytes: [4]u8 = undefined;
    const len = encodeUtf8(code, &bytes) orelse return failInvalid();
    @memcpy(s[0..len], bytes[0..len]);
    return len;
}

fn mbrtoc16(noalias pc16: ?*u16, noalias src: ?[*]const u8, n: usize, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    const state = st orelse &own.state;
    const s = src orelse return mbrtoc16(null, "", 1, state);

    // The state within a character of UTF-8 has its highest bit set. Another one is the second
    // half of a surrogate pair, which the caller gets now.
    if (state.* != 0 and state.* >> 31 == 0) {
        if (pc16) |p| p.* = @truncate(state.*);
        state.* = 0;
        return pending;
    }

    var wide: wchar_t = undefined;
    const len = mbrtowc(&wide, s, n, state);
    if (len <= 4) {
        var code: u32 = @bitCast(wide);
        if (code >= 0x10000) {
            state.* = (code & 0x3ff) + 0xdc00;
            code = 0xd7c0 + (code >> 10);
        }
        if (pc16) |p| p.* = @truncate(code);
    }
    return len;
}

fn c16rtomb(noalias dest: ?[*]u8, c16: u16, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    const state = st orelse &own.state;
    const high = state.*;
    const s = dest orelse {
        if (high == 0) return 1;
        state.* = 0;
        return failInvalid();
    };
    if (high == 0) {
        if (c16 & 0xfc00 == 0xd800) {
            state.* = (@as(c_uint, c16) - 0xd7c0) << 10;
            return 0;
        }
        return wcrtomb(s, c16, null);
    }
    state.* = 0;
    if (c16 & 0xfc00 != 0xdc00) return failInvalid();
    return wcrtomb(s, @intCast(high + (c16 - 0xdc00)), null);
}

fn mbrtoc32(noalias pc32: ?*u32, noalias src: ?[*]const u8, n: usize, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    const state = st orelse &own.state;
    const s = src orelse return mbrtoc32(null, "", 1, state);
    var wide: wchar_t = undefined;
    const len = mbrtowc(&wide, s, n, state);
    if (len <= 4) {
        if (pc32) |p| p.* = @bitCast(wide);
    }
    return len;
}

fn c32rtomb(noalias s: ?[*]u8, c32: u32, noalias st: ?*State) callconv(.c) usize {
    return wcrtomb(s, @bitCast(c32), st);
}

pub fn mbstowcs(noalias ws: ?[*]wchar_t, noalias s: [*:0]const u8, wn: usize) callconv(.c) usize {
    var src: ?[*:0]const u8 = s;
    return mbsrtowcs(ws, &src, wn, null);
}

fn mbsrtowcs(noalias dest: ?[*]wchar_t, noalias src: *?[*:0]const u8, wn: usize, noalias st: ?*State) callconv(.c) usize {
    var s = src.*.?;
    var state: State = if (st) |p| p.* else 0;
    const utf8 = state != 0 or currentUtf8();
    var count: usize = 0;
    while (true) {
        if (dest != null and count == wn) {
            src.* = s;
            return count;
        }
        var code: u32 = undefined;
        if (state == 0 and s[0] < 0x80) {
            code = s[0];
            s += 1;
            if (code == 0) break;
        } else if (utf8) {
            if (dest != null) {
                if (st) |p| p.* = 0;
            }
            switch (step(state, s, std.math.maxInt(usize))) {
                .done => |char| {
                    code = char.code;
                    s += char.len;
                },
                // `partial` cannot be: the zero at the end is no byte that may follow.
                .partial, .invalid => {
                    if (dest != null) src.* = s;
                    return failInvalid();
                },
            }
            state = 0;
        } else {
            code = @bitCast(codeUnit(s[0]));
            s += 1;
        }
        if (dest) |ws| ws[count] = @bitCast(code);
        count += 1;
    }
    if (dest) |ws| {
        ws[count] = 0;
        src.* = null;
    }
    return count;
}

fn mbsnrtowcs(noalias dest: ?[*]wchar_t, noalias src: *?[*]const u8, len: usize, wn: usize, noalias st: ?*State) callconv(.c) usize {
    const own = struct {
        var state: State = 0;
    };
    const state = st orelse &own.state;
    var source = src.*;
    var n = len;
    var count: usize = 0;
    while (n != 0 and (dest == null or count < wn)) {
        const s = source orelse break;
        const used = mbrtowc(if (dest) |ws| &ws[count] else null, s, n, state);
        if (used == invalid) {
            count = invalid;
            break;
        }
        if (used == incomplete) {
            // The next call gets the character from its start.
            state.* = 0;
            break;
        }
        if (used == 0) {
            source = null;
            break;
        }
        source = s + used;
        n -= used;
        count += 1;
    }
    if (dest != null) src.* = source;
    return count;
}

fn wcstombs(noalias s: ?[*]u8, noalias ws: [*:0]const wchar_t, n: usize) callconv(.c) usize {
    var src: ?[*:0]const wchar_t = ws;
    return wcsrtombs(s, &src, n, null);
}

fn wcsrtombs(noalias dest: ?[*]u8, noalias src: *?[*:0]const wchar_t, n: usize, noalias st: ?*State) callconv(.c) usize {
    _ = st;
    var ws = src.*.?;
    var count: usize = 0;
    while (dest == null or count < n) : (ws += 1) {
        var bytes: [4]u8 = undefined;
        const len = wcrtomb(&bytes, ws[0], null);
        if (len == invalid) {
            if (dest != null) src.* = ws;
            return invalid;
        }
        if (ws[0] == 0) {
            if (dest) |s| {
                s[count] = 0;
                src.* = null;
            }
            return count;
        }
        if (dest) |s| {
            if (len > n - count) break;
            @memcpy(s[count..][0..len], bytes[0..len]);
        }
        count += len;
    }
    src.* = ws;
    return count;
}

fn wcsnrtombs(noalias dest: ?[*]u8, noalias src: *?[*]const wchar_t, wn: usize, n: usize, noalias st: ?*State) callconv(.c) usize {
    _ = st;
    var source = src.*;
    var count: usize = 0;
    for (0..wn) |_| {
        const ws = source orelse break;
        var bytes: [4]u8 = undefined;
        const len = wcrtomb(&bytes, ws[0], null);
        if (len == invalid) {
            count = invalid;
            break;
        }
        if (dest) |s| {
            if (len > n - count) break;
            @memcpy(s[count..][0..len], bytes[0..len]);
        }
        if (ws[0] == 0) {
            source = null;
            break;
        }
        source = ws + 1;
        count += len;
    }
    if (dest != null) src.* = source;
    return count;
}

test "UTF-8" {
    const expectEqual = std.testing.expectEqual;
    const samples = [_]struct { code: u32, bytes: []const u8 }{
        .{ .code = 0, .bytes = "\x00" },
        .{ .code = 0x7f, .bytes = "\x7f" },
        .{ .code = 0x80, .bytes = "\xc2\x80" },
        .{ .code = 0x7ff, .bytes = "\xdf\xbf" },
        .{ .code = 0x800, .bytes = "\xe0\xa0\x80" },
        .{ .code = 0xd7ff, .bytes = "\xed\x9f\xbf" },
        .{ .code = 0xe000, .bytes = "\xee\x80\x80" },
        .{ .code = 0xffff, .bytes = "\xef\xbf\xbf" },
        .{ .code = 0x10000, .bytes = "\xf0\x90\x80\x80" },
        .{ .code = 0x10ffff, .bytes = "\xf4\x8f\xbf\xbf" },
    };
    for (samples) |sample| {
        var bytes: [4]u8 = undefined;
        const len = encodeUtf8(sample.code, &bytes).?;
        try std.testing.expectEqualSlices(u8, sample.bytes, bytes[0..len]);
        const char = try decodeUtf8(sample.bytes);
        try expectEqual(sample.code, char.code);
        try expectEqual(sample.bytes.len, char.len);

        // Byte by byte, with the state in between.
        var state: u32 = 0;
        for (sample.bytes, 1..) |*byte, i| switch (step(state, @as(*const [1]u8, byte), 1)) {
            .partial => |next| {
                try std.testing.expect(next >> 31 == 1 and i < sample.bytes.len);
                state = next;
            },
            .done => |last| {
                try expectEqual(sample.bytes.len, i);
                try expectEqual(sample.code, last.code);
            },
            .invalid => return error.TestUnexpectedResult,
        };
    }
    var unused: [4]u8 = undefined;
    try std.testing.expect(encodeUtf8(0xd800, &unused) == null);
    try std.testing.expect(encodeUtf8(0x110000, &unused) == null);
    for ([_][]const u8{
        "\x80",         "\xbf",         "\xc0\x80",         "\xc1\xbf",         "\xe0\x9f\xbf", "\xed\xa0\x80",
        "\xf0\x8f\xbf\xbf", "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xe2\x82A", "\xc3A",
    }) |bytes| try std.testing.expectError(error.Invalid, decodeUtf8(bytes));
    try std.testing.expectError(error.Incomplete, decodeUtf8("\xe2\x82"));
}
