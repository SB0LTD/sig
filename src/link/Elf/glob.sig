//! Shell-style patterns of linker scripts and version scripts: `*`, `?`, `[a-z]`, `[!a-z]`, `\x`.

/// Whether the whole of `name` matches `pattern`. Runs in constant memory: after a mismatch only the
/// last `*` is retried.
pub fn match(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?struct { p: usize, n: usize } = null;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = .{ .p = p, .n = n };
            continue;
        }
        if (matchOne(pattern[p..], name[n])) |len| {
            p += len;
            n += 1;
            continue;
        }
        if (star) |*s| {
            s.n += 1;
            p = s.p;
            n = s.n;
            continue;
        }
        return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Matches `c` against the first element of `pattern`, which is not a `*`. Returns the length of the
/// element.
fn matchOne(pattern: []const u8, c: u8) ?usize {
    if (pattern.len == 0) return null;
    switch (pattern[0]) {
        '?' => return 1,
        '\\' => {
            if (pattern.len == 1) return if (c == '\\') 1 else null;
            return if (pattern[1] == c) 2 else null;
        },
        '[' => {
            var i: usize = 1;
            const negated = i < pattern.len and (pattern[i] == '!' or pattern[i] == '^');
            if (negated) i += 1;
            const start = i;
            var found = false;
            while (i < pattern.len and (pattern[i] != ']' or i == start)) {
                const low = pattern[i];
                var high = low;
                if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
                    high = pattern[i + 2];
                    i += 3;
                } else i += 1;
                if (low <= c and c <= high) found = true;
            }
            // Without a closing bracket it is an ordinary character.
            if (i >= pattern.len) return if (c == '[') 1 else null;
            return if (found != negated) i + 1 else null;
        },
        else => |x| return if (x == c) 1 else null,
    }
}

test match {
    const expect = std.testing.expect;
    try expect(match("", ""));
    try expect(!match("", "a"));
    try expect(match("*", ""));
    try expect(match("*", "anything"));
    try expect(match(".text.*", ".text.foo"));
    try expect(!match(".text.*", ".text"));
    try expect(match(".text.*._start", ".text.start._start._start"));
    try expect(!match(".text.*._start", ".text.start._startx"));
    try expect(match("a?c", "abc"));
    try expect(!match("a?c", "ac"));
    try expect(match("[a-c]x", "bx"));
    try expect(!match("[a-c]x", "dx"));
    try expect(match("[!a-c]x", "dx"));
    try expect(match("[]]", "]"));
    try expect(match("[", "["));
    try expect(match("\\*", "*"));
    try expect(!match("\\*", "a"));
    try expect(match("*a*b", "xxaxxabxb"));
    try expect(!match("*a*b", "xxaxxabx"));
}

const std = @import("std");
