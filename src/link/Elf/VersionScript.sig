//! Parser and matcher for symbol version scripts (`--version-script`).
//!
//!     LIB_1.0 { global: foo; bar_*; local: *; };
//!     LIB_1.1 { global: baz; } LIB_1.0;
//!     { global: foo; local: *; };
//!
//! Patterns without wildcards win over patterns with wildcards, and a lone `*` loses to everything
//! else. Among patterns with wildcards the last version in the file wins.

/// Named versions in the order of the file. The version of `versions[i]` has the index
/// `first_version_index + i`.
versions: std.ArrayList(Version) = .empty,
exact: std.array_hash_map.String(Exact) = .empty,
/// In the order of the file.
wildcards: std.ArrayList(Wildcard) = .empty,
/// Index of a lone `*`, if there is one.
catch_all: ?u15 = null,

/// Index 0 means local, index 1 global without a version.
pub const local_index = 0;
pub const global_index = 1;
pub const first_version_index = 2;

pub const Version = struct {
    name: []const u8,
};

const Exact = struct {
    index: u15,
    /// Set once a symbol was found; what stays unset is an error with `--no-undefined-version`.
    used: bool = false,
};

const Wildcard = struct {
    pattern: []const u8,
    index: u15,
};

pub const Error = error{ InvalidVersionScript, OutOfMemory };

/// Filled in when `parse` fails with `InvalidVersionScript`.
pub const Failure = struct {
    line: usize = 0,
    message: []const u8 = "",
};

const VersionScript = @This();

pub fn deinit(vs: *VersionScript, gpa: Allocator) void {
    vs.versions.deinit(gpa);
    vs.exact.deinit(gpa);
    vs.wildcards.deinit(gpa);
    vs.* = undefined;
}

/// `source` must outlive the result.
pub fn parse(gpa: Allocator, source: []const u8, failure: *Failure) Error!VersionScript {
    var vs: VersionScript = .{};
    errdefer vs.deinit(gpa);

    var it: Tokenizer = .{ .source = source };
    var seen_anonymous = false;
    while (try it.next(failure)) |first| {
        if (seen_anonymous) return it.fail(failure, "an anonymous version must be the only one");
        const index: u15 = if (mem.eql(u8, first, "{")) index: {
            if (vs.versions.items.len > 0) return it.fail(failure, "an anonymous version must be the only one");
            seen_anonymous = true;
            break :index global_index;
        } else index: {
            if (isPunctuation(first)) return it.fail(failure, "expected a version name or '{'");
            for (vs.versions.items) |version| {
                if (mem.eql(u8, version.name, first)) return it.fail(failure, "version defined twice");
            }
            const new_index = math.cast(u15, first_version_index + vs.versions.items.len) orelse
                return it.fail(failure, "too many versions");
            try vs.versions.append(gpa, .{ .name = first });
            try it.expect("{", failure);
            break :index new_index;
        };
        try vs.parseBody(gpa, &it, index, failure);

        // Optional names of the versions that this one inherits from.
        while (true) {
            const token = (try it.next(failure)) orelse return it.fail(failure, "expected ';' after '}'");
            if (mem.eql(u8, token, ";")) break;
            if (isPunctuation(token)) return it.fail(failure, "expected ';' after '}'");
            for (vs.versions.items) |version| {
                if (mem.eql(u8, version.name, token)) break;
            } else return it.fail(failure, "inherits from an unknown version");
        }
    }
    return vs;
}

fn parseBody(vs: *VersionScript, gpa: Allocator, it: *Tokenizer, version_index: u15, failure: *Failure) Error!void {
    var is_local = false;
    while (true) {
        const token = (try it.next(failure)) orelse return it.fail(failure, "expected '}'");
        if (mem.eql(u8, token, "}")) return;
        if (mem.eql(u8, token, ";")) continue;
        if (mem.eql(u8, token, "extern"))
            return it.fail(failure, "extern blocks (patterns for demangled names) are not supported");
        if (isPunctuation(token)) return it.fail(failure, "expected a symbol pattern");
        const is_quoted = it.last_quoted;
        if (!is_quoted and (mem.eql(u8, token, "global") or mem.eql(u8, token, "local"))) {
            const start = it.*;
            if (try it.next(failure)) |colon| {
                if (mem.eql(u8, colon, ":")) {
                    is_local = token[0] == 'l';
                    continue;
                }
            }
            it.* = start;
        }

        const index: u15 = if (is_local) local_index else version_index;
        if (!is_quoted and mem.eql(u8, token, "*")) {
            // `local: *` of one version does not undo `global: *` of another.
            if (vs.catch_all == null or vs.catch_all.? == local_index) vs.catch_all = index;
        } else if (!is_quoted and mem.findAny(u8, token, "*?[") != null) {
            try vs.wildcards.append(gpa, .{ .pattern = token, .index = index });
        } else {
            const gop = try vs.exact.getOrPut(gpa, token);
            if (gop.found_existing and gop.value_ptr.index != index)
                return it.fail(failure, "symbol assigned to two versions");
            gop.value_ptr.* = .{ .index = index };
        }

        const end = (try it.next(failure)) orelse return it.fail(failure, "expected ';'");
        if (mem.eql(u8, end, "}")) return;
        if (!mem.eql(u8, end, ";")) return it.fail(failure, "expected ';'");
    }
}

/// The version index of a symbol, or null if the script does not mention it.
pub fn find(vs: *const VersionScript, name: []const u8) ?u15 {
    if (vs.exact.getPtr(name)) |entry| {
        entry.used = true;
        return entry.index;
    }
    var i = vs.wildcards.items.len;
    while (i > 0) {
        i -= 1;
        const wildcard = vs.wildcards.items[i];
        if (glob.match(wildcard.pattern, name)) return wildcard.index;
    }
    return vs.catch_all;
}

/// The index of a named version, for symbols called `name@version`.
pub fn versionIndex(vs: *const VersionScript, version_name: []const u8) ?u15 {
    for (vs.versions.items, first_version_index..) |version, index| {
        if (mem.eql(u8, version.name, version_name)) return @intCast(index);
    }
    return null;
}

fn isPunctuation(token: []const u8) bool {
    return token.len == 1 and mem.findScalar(u8, "{};:", token[0]) != null;
}

const Tokenizer = struct {
    source: []const u8,
    pos: usize = 0,
    /// The last token was between quotes, so it is a name and not a pattern.
    last_quoted: bool = false,

    fn fail(it: *const Tokenizer, failure: *Failure, message: []const u8) error{InvalidVersionScript} {
        failure.* = .{
            .line = 1 + mem.countScalar(u8, it.source[0..@min(it.pos, it.source.len)], '\n'),
            .message = message,
        };
        return error.InvalidVersionScript;
    }

    fn expect(it: *Tokenizer, expected: []const u8, failure: *Failure) Error!void {
        const token = (try it.next(failure)) orelse return it.fail(failure, "unexpected end of file");
        if (!mem.eql(u8, token, expected)) return it.fail(failure, "expected '{'");
    }

    fn next(it: *Tokenizer, failure: *Failure) Error!?[]const u8 {
        it.last_quoted = false;
        while (it.pos < it.source.len) {
            const rest = it.source[it.pos..];
            switch (rest[0]) {
                ' ', '\t', '\r', '\n' => it.pos += 1,
                '#' => it.pos += mem.findScalar(u8, rest, '\n') orelse rest.len,
                '/' => {
                    if (!mem.startsWith(u8, rest, "/*")) return it.fail(failure, "unexpected '/'");
                    const end = mem.find(u8, rest, "*/") orelse return it.fail(failure, "comment without end");
                    it.pos += end + 2;
                },
                '{', '}', ';', ':' => {
                    it.pos += 1;
                    return rest[0..1];
                },
                '"' => {
                    const len = mem.findScalar(u8, rest[1..], '"') orelse
                        return it.fail(failure, "string without end");
                    it.pos += len + 2;
                    it.last_quoted = true;
                    return rest[1..][0..len];
                },
                else => {
                    const len = mem.findAny(u8, rest, " \t\r\n{};:\"#") orelse rest.len;
                    it.pos += len;
                    return rest[0..len];
                },
            }
        }
        return null;
    }
};

const testing = std.testing;

fn testParse(source: []const u8) !VersionScript {
    var failure: Failure = .{};
    return parse(testing.allocator, source, &failure);
}

test "versions and precedence" {
    var vs = try testParse(
        \\# comment
        \\LIB_1.0 { global: foo; ba*; local: *; };
        \\/* second */
        \\LIB_1.1 { global: baz; bar_new*; } LIB_1.0;
    );
    defer vs.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), vs.versions.items.len);
    try testing.expectEqual(@as(?u15, 2), vs.find("foo"));
    try testing.expectEqual(@as(?u15, 2), vs.find("bar"));
    try testing.expectEqual(@as(?u15, 3), vs.find("bar_new1"));
    try testing.expectEqual(@as(?u15, 3), vs.find("baz"));
    try testing.expectEqual(@as(?u15, local_index), vs.find("other"));
    try testing.expectEqual(@as(?u15, 3), vs.versionIndex("LIB_1.1"));
    try testing.expectEqual(@as(?u15, null), vs.versionIndex("LIB_2"));
}

test "anonymous version" {
    var vs = try testParse("{ global: foo; \"operator*\"; local: *; };");
    defer vs.deinit(testing.allocator);
    try testing.expectEqual(@as(?u15, global_index), vs.find("foo"));
    try testing.expectEqual(@as(?u15, global_index), vs.find("operator*"));
    try testing.expectEqual(@as(?u15, local_index), vs.find("operator+"));
}

test "symbols without a label are global" {
    var vs = try testParse("V { foo; global; };");
    defer vs.deinit(testing.allocator);
    try testing.expectEqual(@as(?u15, 2), vs.find("foo"));
    try testing.expectEqual(@as(?u15, 2), vs.find("global"));
    try testing.expectEqual(@as(?u15, null), vs.find("bar"));
}

test "errors have a line and a message" {
    for ([_][]const u8{
        "V { foo; }",
        "V { foo",
        "V { extern \"C++\" { foo; }; };",
        "V { a; }; { b; };",
        "V { a; }; V { b; };",
        "V { a; } W;",
        "V { a; }; W { a; };",
        "V { a b; };",
    }) |source| {
        var failure: Failure = .{};
        try testing.expectError(error.InvalidVersionScript, parse(testing.allocator, source, &failure));
        try testing.expect(failure.line == 1);
        try testing.expect(failure.message.len > 0);
    }
}

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const glob = @import("glob.sig");
