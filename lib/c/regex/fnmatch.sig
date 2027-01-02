//! fnmatch() with what Rich Felker calls the "Sea of Stars" algorithm.
//!
//! The pattern consists of a head, which is matched first and can reject without measuring the length of
//! the string; a tail, if the pattern has at least one star; and a "sea of stars" between them, some
//! components with stars on both sides. After the head and the tail have been matched and removed from the
//! string, the components are matched one after another by a search for their first occurrence past
//! the end of the previous match.

const std = @import("std");
const builtin = @import("builtin");
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&fnmatch, "fnmatch");
    }
}

extern "c" fn mbtowc(?*std.c.wchar_t, [*]const u8, usize) c_int;
extern "c" fn towupper(std.c.wint_t) std.c.wint_t;
extern "c" fn towlower(std.c.wint_t) std.c.wint_t;
extern "c" fn wctype([*:0]const u8) c_ulong;
extern "c" fn iswctype(std.c.wint_t, c_ulong) c_int;
extern "c" fn __ctype_get_mb_cur_max() usize;

pub const PATHNAME = 0x1;
pub const NOESCAPE = 0x2;
pub const PERIOD = 0x4;
pub const LEADING_DIR = 0x8;
pub const CASEFOLD = 0x10;

pub const NOMATCH = 1;

const unlimited = std.math.maxInt(usize);

/// A character, or something special with a negative number.
const Token = struct {
    code: i32,
    /// How many bytes it takes.
    len: usize,

    const end = 0;
    const unmatchable = -2;
    const bracket = -3;
    const question = -4;
    const star = -5;
};

/// The next character of a string, 0 at its end, or -1 for an invalid one.
fn nextChar(str: [*]const u8, len: usize) Token {
    if (len == 0) return .{ .code = 0, .len = 0 };
    if (str[0] < 128) return .{ .code = str[0], .len = 1 };
    var wc: std.c.wchar_t = undefined;
    const used = mbtowc(&wc, str, len);
    if (used < 0) return .{ .code = -1, .len = 1 };
    return .{ .code = @bitCast(wc), .len = @intCast(used) };
}

/// The pattern ends after `len` bytes or at a zero.
fn nextToken(pattern: [*]const u8, len: usize, flags: c_int) Token {
    if (len == 0 or pattern[0] == 0) return .{ .code = Token.end, .len = 0 };
    if (pattern[0] == '\\' and pattern[1] != 0 and flags & NOESCAPE == 0) {
        const escaped = literalToken(pattern + 1, len);
        if (escaped.code == Token.unmatchable) return escaped;
        return .{ .code = escaped.code, .len = escaped.len + 1 };
    }
    switch (pattern[0]) {
        '[' => {
            var k: usize = 1;
            if (k < len and (pattern[k] == '^' or pattern[k] == '!')) k += 1;
            if (k < len and pattern[k] == ']') k += 1;
            while (k < len and pattern[k] != 0 and pattern[k] != ']') : (k += 1) {
                if (k + 1 < len and pattern[k] == '[' and isClassStart(pattern[k + 1])) {
                    const kind = pattern[k + 1];
                    k += 2;
                    if (k < len and pattern[k] != 0) k += 1;
                    while (k < len and pattern[k] != 0 and (pattern[k - 1] != kind or pattern[k] != ']')) k += 1;
                    if (k == len or pattern[k] == 0) break;
                }
            }
            // Without an end this is just a character.
            if (k == len or pattern[k] == 0) return .{ .code = '[', .len = 1 };
            return .{ .code = Token.bracket, .len = k + 1 };
        },
        '*' => return .{ .code = Token.star, .len = 1 },
        '?' => return .{ .code = Token.question, .len = 1 },
        else => return literalToken(pattern, len),
    }
}

fn literalToken(pattern: [*]const u8, len: usize) Token {
    const char = nextChar(pattern, len);
    return if (char.code < 0) .{ .code = Token.unmatchable, .len = 0 } else char;
}

/// `[:class:]`, `[.symbol.]` or `[=equivalence=]`
fn isClassStart(char: u8) bool {
    return char == ':' or char == '.' or char == '=';
}

/// The same character in the other case.
fn swapCase(code: i32) i32 {
    const char: std.c.wint_t = @bitCast(code);
    const upper = towupper(char);
    return @bitCast(if (upper == char) towlower(char) else upper);
}

/// Matches a complete bracket expression, which `nextToken` has checked, against a character and its
/// other case.
fn matchBracket(start: [*]const u8, code: i32, other_code: i32) bool {
    const char: u32 = @bitCast(code);
    const other: u32 = @bitCast(other_code);
    var p = start + 1;
    var found = true;
    if (p[0] == '^' or p[0] == '!') {
        found = false;
        p += 1;
    }
    if (p[0] == ']' or p[0] == '-') {
        if (char == p[0]) return found;
        p += 1;
    }
    // The last character, from where a range may start.
    var low: u32 = (p - 1)[0];
    while (p[0] != ']') : (p += 1) {
        if (p[0] == '-' and p[1] != ']') {
            var wc: std.c.wchar_t = undefined;
            const len = mbtowc(&wc, p + 1, 4);
            if (len < 0) return false;
            const high: u32 = @bitCast(wc);
            if (low <= high and (char -% low <= high - low or other -% low <= high - low)) return found;
            // An ASCII character is looked at once more, for it may begin a class or another range.
            // The C version did that for the last byte of any other too, and then failed.
            if (len > 1) {
                p += @intCast(len);
                low = high;
            }
        } else if (p[0] == '[' and isClassStart(p[1])) {
            const kind = p[1];
            const name = p + 2;
            p += 3;
            while ((p - 1)[0] != kind or p[0] != ']') p += 1;
            const len = p - 1 - name;
            if (kind == ':' and len < 16) {
                var buf: [16]u8 = undefined;
                @memcpy(buf[0..len], name[0..len]);
                buf[len] = 0;
                const class = wctype(@ptrCast(&buf));
                if (iswctype(char, class) != 0 or iswctype(other, class) != 0) return found;
            }
        } else {
            if (p[0] < 128) {
                low = p[0];
            } else {
                var wc: std.c.wchar_t = undefined;
                const len = mbtowc(&wc, p, 4);
                if (len < 0) return false;
                low = @bitCast(wc);
                p += @as(usize, @intCast(len)) - 1;
            }
            if (low == char or low == other) return found;
        }
    }
    return !found;
}

/// `pattern` is where `token` came from.
fn matchToken(pattern: [*]const u8, token: Token, char: i32, flags: c_int) bool {
    const other = if (flags & CASEFOLD != 0) swapCase(char) else char;
    return switch (token.code) {
        Token.bracket => matchBracket(pattern, char, other),
        Token.question => true,
        else => char == token.code or other == token.code,
    };
}

fn matchComponent(pattern_start: [*]const u8, pattern_max: usize, str_start: [*]const u8, str_max: usize, flags: c_int) bool {
    var pattern = pattern_start;
    var pattern_len = pattern_max;
    var str = str_start;
    var str_len = str_max;

    if (flags & PERIOD != 0 and str[0] == '.' and pattern[0] != '.') return false;

    // The head.
    while (true) {
        const token = nextToken(pattern, pattern_len, flags);
        if (token.code == Token.unmatchable) return false;
        if (token.code == Token.star) break;
        const char = nextChar(str, str_len);
        if (char.code <= 0) return token.code == Token.end;
        if (!matchToken(pattern, token, char.code, flags)) return false;
        str += char.len;
        str_len -= char.len;
        pattern += token.len;
        pattern_len -= token.len;
    }
    pattern += 1;
    pattern_len -= 1;

    // The lengths may have been unlimited until now.
    var pattern_end = pattern + strnlen(pattern, pattern_len);
    var str_end = str + strnlen(str, str_len);

    // Find the last star and count the characters that the tail after it needs.
    var tail = pattern;
    var tail_chars: usize = 0;
    var p = pattern;
    while (@intFromPtr(p) < @intFromPtr(pattern_end)) {
        const token = nextToken(p, pattern_end - p, flags);
        // From here on nothing can be unmatchable, for this has seen all of the pattern.
        if (token.code == Token.unmatchable) return false;
        p += token.len;
        if (token.code == Token.star) {
            tail_chars = 0;
            tail = p;
        } else {
            tail_chars += 1;
        }
    }
    if (str_end - str < tail_chars) return false;

    // Find as many characters at the end of the string. In invalid sequences this may go wrong, but those
    // cannot match anyway.
    var s = str_end;
    while (@intFromPtr(s) > @intFromPtr(str) and tail_chars != 0) : (tail_chars -= 1) {
        s -= 1;
        if (s[0] < 128 or __ctype_get_mb_cur_max() == 1) continue;
        while (s[0] >= 0x80 and s[0] < 0xc0 and @intFromPtr(s) > @intFromPtr(str)) s -= 1;
    }
    if (tail_chars != 0) return false;
    const str_tail = s;

    p = tail;
    while (true) {
        const token = nextToken(p, pattern_end - p, flags);
        const char = nextChar(s, str_end - s);
        if (char.code <= 0) {
            if (token.code != Token.end) return false;
            break;
        }
        if (!matchToken(p, token, char.code, flags)) return false;
        p += token.len;
        s += char.len;
    }

    // Now that the tails match, go on without them.
    str_end = str_tail;
    pattern_end = tail;

    // The components between stars. Each of them ends with its star.
    component: while (@intFromPtr(pattern) < @intFromPtr(pattern_end)) {
        p = pattern;
        s = str;
        while (true) {
            const token = nextToken(p, pattern_end - p, flags);
            if (token.code == Token.star) {
                pattern = p + token.len;
                str = s;
                continue :component;
            }
            const char = nextChar(s, str_end - s);
            if (char.code == 0) return false;
            if (!matchToken(p, token, char.code, flags)) break;
            p += token.len;
            s += char.len;
        }
        // Try again after the next character, or after all the bytes of an invalid one.
        const first = nextChar(str, str_end - str);
        if (first.code > 0) {
            str += first.len;
        } else {
            str += 1;
            while (nextChar(str, str_end - str).code < 0) str += 1;
        }
    }
    return true;
}

fn strnlen(str: [*]const u8, max: usize) usize {
    return std.c.strnlen(@ptrCast(str), max);
}

pub fn fnmatch(pattern_start: [*:0]const u8, str_start: [*:0]const u8, flags: c_int) callconv(.c) c_int {
    var pattern: [*]const u8 = pattern_start;
    var str: [*]const u8 = str_start;
    if (flags & PATHNAME != 0) {
        while (true) {
            var s = str;
            while (s[0] != 0 and s[0] != '/') s += 1;
            var p = pattern;
            const token = while (true) {
                const next = nextToken(p, unlimited, flags);
                if (next.code == Token.end or next.code == '/') break next;
                // The C version would stay here for ever.
                if (next.code == Token.unmatchable) return NOMATCH;
                p += next.len;
            };
            if (token.code != s[0] and (s[0] == 0 or flags & LEADING_DIR == 0)) return NOMATCH;
            if (!matchComponent(pattern, p - pattern, str, s - str, flags)) return NOMATCH;
            if (token.code == Token.end) return 0;
            str = s + 1;
            pattern = p + token.len;
        }
    }
    if (flags & LEADING_DIR != 0) {
        var s = str;
        while (s[0] != 0) : (s += 1) {
            if (s[0] == '/' and matchComponent(pattern, unlimited, str, s - str, flags)) return 0;
        }
    }
    return if (matchComponent(pattern, unlimited, str, unlimited, flags)) 0 else NOMATCH;
}

test fnmatch {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    const cases = [_]struct { [*:0]const u8, [*:0]const u8, c_int, bool }{
        .{ "*.c", "foo.c", 0, true },
        .{ "*.c", ".c", 0, true },
        .{ "*.c", ".c", PERIOD, false },
        .{ "a*b*c", "aXbXbc", 0, true },
        .{ "a*b*c", "aXbXb", 0, false },
        .{ "a?c", "abc", 0, true },
        .{ "[a-c]x", "bx", 0, true },
        .{ "[!a-c]x", "bx", 0, false },
        .{ "[]]", "]", 0, true },
        .{ "[[:digit:]]*", "7up", 0, true },
        .{ "[a", "[a", 0, true },
        .{ "\\*", "*", 0, true },
        .{ "\\*", "\\x", NOESCAPE, true },
        .{ "*", "a/b", 0, true },
        .{ "*", "a/b", PATHNAME, false },
        .{ "*/b", "a/b", PATHNAME, true },
        .{ "a", "a/b", LEADING_DIR, true },
        .{ "ABC", "abc", CASEFOLD, true },
        .{ "", "", 0, true },
        .{ "", "a", 0, false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[3], fnmatch(case[0], case[1], case[2]) == 0);
    }
}
