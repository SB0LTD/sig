//! The scanf functions. Formats of bytes and of wide characters share the parser and the numbers.

const builtin = @import("builtin");
const std = @import("std");
const math = std.math;
const symbol = @import("../../c.sig").symbol;
const io = @import("impl.sig");
const core = @import("core.sig");
const chars = @import("chars.sig");
const scan = @import("scan.sig");
const FILE = io.FILE;
const VaList = io.VaList;
const VaParam = io.VaParam;
const wchar_t = io.wchar_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        exportBoth(&scanf, "scanf");
        exportBoth(&fscanf, "fscanf");
        exportBoth(&sscanf, "sscanf");
        exportBoth(&vscanf, "vscanf");
        exportBoth(&vfscanf, "vfscanf");
        exportBoth(&vsscanf, "vsscanf");
        exportBoth(&wscanf, "wscanf");
        exportBoth(&fwscanf, "fwscanf");
        exportBoth(&swscanf, "swscanf");
        exportBoth(&vwscanf, "vwscanf");
        exportBoth(&vfwscanf, "vfwscanf");
        exportBoth(&vswscanf, "vswscanf");
    }
}

fn exportBoth(comptime func: *const anyopaque, comptime name: []const u8) void {
    symbol(func, name);
    symbol(func, "__isoc99_" ++ name);
}

/// Input: nothing more to read, also for an invalid format and without memory. Match: the input does not
/// fit the format.
const Error = error{ Input, Match };

const Size = enum { none, l, ll, h, hh, L };

const Directive = struct {
    to: ?*anyopaque,
    /// 0: none.
    width: c_int,
    /// `m`: `to` gets the address of new memory.
    allocates: bool,
    size: Size,
    /// `C` and `S` are `c` and `s` of size `l`.
    conversion: u8,
};

extern "c" fn iswspace(io.wint_t) c_int;

fn nthPointer(ap: *VaList, n: usize) ?*anyopaque {
    var copy = @cVaCopy(ap);
    defer @cVaEnd(&copy);
    for (1..n) |_| _ = @cVaArg(&copy, ?*anyopaque);
    return @cVaArg(&copy, ?*anyopaque);
}

fn storeInteger(d: Directive, value: u64) void {
    const to = d.to orelse return;
    if (d.conversion == 'p') {
        @as(*usize, @ptrCast(@alignCast(to))).* = @truncate(value);
        return;
    }
    switch (d.size) {
        .hh => @as(*u8, @ptrCast(to)).* = @truncate(value),
        .h => @as(*c_ushort, @ptrCast(@alignCast(to))).* = @truncate(value),
        .none => @as(*c_uint, @ptrCast(@alignCast(to))).* = @truncate(value),
        .l => @as(*c_ulong, @ptrCast(@alignCast(to))).* = @truncate(value),
        .ll => @as(*c_ulonglong, @ptrCast(@alignCast(to))).* = value,
        .L => {},
    }
}

/// Reads a number and returns how many bytes it has.
fn scanNumber(f: *FILE, d: Directive) Error!u64 {
    scan.limit(f, d.width);
    const base: ?c_uint = switch (d.conversion) {
        'd', 'u' => 10,
        'i' => 0,
        'o' => 8,
        'x', 'X', 'p' => 16,
        else => null,
    };
    if (base) |b| {
        const value = scan.scanInteger(f, b, 0, math.maxInt(c_ulonglong));
        if (scan.taken(f) == 0) return error.Match;
        storeInteger(d, value);
    } else {
        const precision: c_int = switch (d.size) {
            .none => 0,
            .l => 1,
            .L => 2,
            else => return error.Match,
        };
        const value = scan.scanFloat(f, precision, 0);
        if (scan.taken(f) == 0) return error.Match;
        if (d.to) |to| switch (d.size) {
            .none => @as(*f32, @ptrCast(@alignCast(to))).* = @floatCast(value),
            .l => @as(*f64, @ptrCast(@alignCast(to))).* = @floatCast(value),
            else => @as(*c_longdouble, @ptrCast(@alignCast(to))).* = value,
        };
    }
    return @intCast(scan.taken(f));
}

/// Where the characters of `c`, `s` and `[` go: to the caller's memory, to new memory, or nowhere.
fn Text(comptime T: type) type {
    return struct {
        to: ?[*]T,
        len: usize = 0,
        /// 0: the memory is the caller's.
        capacity: usize = 0,

        const Self = @This();

        fn start(d: Directive) Error!Self {
            const to = d.to orelse return .{ .to = null };
            if (!d.allocates) return .{ .to = @ptrCast(@alignCast(to)) };
            const capacity = if (d.conversion == 'c') @as(usize, @intCast(d.width)) +| 1 else 31;
            const memory = std.c.malloc(capacity *| @sizeOf(T)) orelse return error.Input;
            return .{ .to = @ptrCast(@alignCast(memory)), .capacity = capacity };
        }

        fn add(text: *Self, char: T) Error!void {
            const to = text.to orelse return;
            to[text.len] = char;
            text.len += 1;
            // There is always room for the terminator.
            if (text.len != text.capacity) return;
            const larger = 2 * text.capacity + 1;
            const memory = std.c.realloc(@ptrCast(to), larger *| @sizeOf(T)) orelse return error.Input;
            text.to = @ptrCast(@alignCast(memory));
            text.capacity = larger;
        }

        fn drop(text: *Self) void {
            if (text.capacity != 0) std.c.free(@ptrCast(text.to));
        }

        fn finish(text: *Self, d: Directive) void {
            const to = text.to orelse return;
            if (d.conversion != 'c') to[text.len] = 0;
            if (text.capacity != 0) @as(*[*]T, @ptrCast(@alignCast(d.to.?))).* = to;
        }
    };
}

fn Scanner(comptime Char: type) type {
    return struct {
        const wide = Char != u8;
        const Self = @This();

        f: *FILE,
        /// How many characters were read, for `%n`.
        position: u64 = 0,
        matches: c_int = 0,

        /// The next character of the input, or -1.
        fn take(self: *Self) c_int {
            const f = self.f;
            if (!wide) {
                scan.limit(f, 0);
                return scan.next(f);
            }
            if (f.rpos != f.rend and f.rpos.* < 0x80) {
                const byte = f.rpos.*;
                f.rpos += 1;
                return byte;
            }
            return @bitCast(chars.getWideUnlocked(f));
        }

        fn putBack(self: *Self, char: c_int) void {
            if (wide) {
                _ = chars.ungetwc(@bitCast(char), self.f);
            } else scan.back(self.f);
        }

        fn isSpace(char: c_int) bool {
            return if (wide) iswspace(@bitCast(char)) != 0 else scan.isSpace(char);
        }

        fn skipSpaces(self: *Self) void {
            if (!wide) scan.limit(self.f, 0);
            while (true) {
                const char = if (wide) self.take() else scan.next(self.f);
                if (isSpace(char)) {
                    self.position += 1;
                    continue;
                }
                return self.putBack(char);
            }
        }

        fn code(char: Char) c_int {
            return if (wide) @bitCast(char) else char;
        }

        fn isDigit(char: Char) bool {
            return char >= '0' and char <= '9';
        }

        /// `s` is behind the percent sign, and then behind the directive; for `[`, behind that.
        fn parse(s: *[*:0]const Char, ap: *VaList) Error!Directive {
            var d: Directive = .{ .to = null, .width = 0, .allocates = false, .size = .none, .conversion = undefined };
            var p = s.*;
            if (p[0] == '*') {
                p += 1;
            } else if (isDigit(p[0]) and p[1] == '$') {
                d.to = nthPointer(ap, @intCast(@max(code(p[0]) - '0', 1)));
                p += 2;
            } else {
                d.to = @cVaArg(ap, ?*anyopaque);
            }
            while (isDigit(p[0])) : (p += 1) d.width = d.width *| 10 +| (code(p[0]) - '0');
            if (p[0] == 'm') {
                d.allocates = d.to != null;
                p += 1;
            }
            var len: usize = 1;
            switch (code(p[0])) {
                'h' => if (p[1] == 'h') {
                    d.size = .hh;
                    len = 2;
                } else {
                    d.size = .h;
                },
                'l' => if (p[1] == 'l') {
                    d.size = .ll;
                    len = 2;
                } else {
                    d.size = .l;
                },
                'j' => d.size = .ll,
                'z', 't' => d.size = .l,
                'L' => d.size = .L,
                else => len = 0,
            }
            p += len;
            d.conversion = switch (code(p[0])) {
                'd', 'i', 'o', 'u', 'x', 'X', 'a', 'e', 'f', 'g', 'A', 'E', 'F', 'G' => @intCast(code(p[0])),
                's', 'c', '[', 'p', 'n' => @intCast(code(p[0])),
                'S', 'C' => blk: {
                    d.size = .l;
                    break :blk @intCast(code(p[0]) + 32);
                },
                else => return error.Input,
            };
            s.* = p + 1;
            return d;
        }

        /// The characters of `[`, without the closing bracket. The first one can be a bracket too.
        const Set = struct {
            excluded: bool = true,
            text: []const Char = &.{},

            fn parseSet(s: *[*:0]const Char) Error!Set {
                const excluded = s.*[0] == '^';
                const start = if (excluded) s.* + 1 else s.*;
                var n: usize = 0;
                while (start[n] != ']' or n == 0) : (n += 1) if (start[n] == 0) return error.Input;
                s.* = start + n + 1;
                return .{ .excluded = excluded, .text = start[0..n] };
            }

            fn accepts(set: Set, char: c_int) bool {
                var i: usize = 0;
                const listed = while (i < set.text.len) : (i += 1) {
                    if (set.text[i] == '-' and i != 0 and i + 1 < set.text.len) {
                        if (char >= code(set.text[i - 1]) and char < code(set.text[i + 1])) break true;
                        i += 1;
                    }
                    if (char == code(set.text[i])) break true;
                } else false;
                return listed != set.excluded;
            }
        };

        fn accepts(d: Directive, set: Set, char: c_int) bool {
            return switch (d.conversion) {
                'c' => true,
                's' => !isSpace(char),
                else => set.accepts(char),
            };
        }

        /// `T` is what the caller gets: bytes or wide characters.
        fn readText(self: *Self, comptime T: type, d: Directive, set: Set) Error!void {
            var text = try Text(T).start(d);
            errdefer text.drop();
            try if (wide) self.readWide(T, d, set, &text) else self.readBytes(T, d, set, &text);
            text.finish(d);
        }

        fn readBytes(self: *Self, comptime T: type, d: Directive, set: Set, text: *Text(T)) Error!void {
            const f = self.f;
            var accepted: [256]bool = undefined;
            for (&accepted, 0..) |*entry, char| entry.* = accepts(d, set, @intCast(char));
            var state: chars.MbState = .{};

            scan.limit(f, d.width);
            while (true) {
                const char = scan.next(f);
                if (char < 0 or !accepted[@intCast(char)]) break;
                const byte: u8 = @intCast(char);
                if (T == u8) {
                    try text.add(byte);
                    continue;
                }
                var decoded: wchar_t = undefined;
                switch (chars.mbrtowc(&decoded, &byte, 1, &state)) {
                    chars.invalid => return error.Input,
                    chars.incomplete => {},
                    else => try text.add(decoded),
                }
            }
            scan.back(f);
            if (state.parts[0] != 0) return error.Input;
            const count = scan.taken(f);
            if (count == 0 or (d.conversion == 'c' and count != d.width)) return error.Match;
            self.position += @intCast(count);
        }

        fn readWide(self: *Self, comptime T: type, d: Directive, set: Set, text: *Text(T)) Error!void {
            var count: c_int = 0;
            while (d.width == 0 or count < d.width) : (count +|= 1) {
                const char = self.take();
                if (char < 0 or !accepts(d, set, char)) {
                    self.putBack(char);
                    if (d.conversion == 'c' or count == 0) return error.Match;
                    return;
                }
                if (T == u8) {
                    var bytes: [io.mb_len_max]u8 = undefined;
                    const len = chars.wctomb(&bytes, @bitCast(char));
                    if (len < 0) return error.Input;
                    for (bytes[0..@intCast(len)]) |byte| try text.add(byte);
                } else try text.add(@bitCast(char));
                self.position += 1;
            }
        }

        fn run(self: *Self, format: [*:0]const Char, ap: *VaList) Error!void {
            var s = format;
            while (s[0] != 0) {
                if (isSpace(code(s[0]))) {
                    while (isSpace(code(s[0]))) s += 1;
                    self.skipSpaces();
                    continue;
                }
                if (s[0] != '%' or s[1] == '%') {
                    if (s[0] == '%') {
                        s += 1;
                        self.skipSpaces();
                    }
                    const char = self.take();
                    if (char != code(s[0])) {
                        self.putBack(char);
                        return if (char < 0) error.Input else error.Match;
                    }
                    self.position += 1;
                    s += 1;
                    continue;
                }

                s += 1;
                var d = try parse(&s, ap);
                var set: Set = .{};
                switch (d.conversion) {
                    'n' => {
                        storeInteger(d, self.position);
                        continue;
                    },
                    '[' => set = try Set.parseSet(&s),
                    'c' => d.width = @max(d.width, 1),
                    else => self.skipSpaces(),
                }
                const first = self.take();
                if (first < 0) return error.Input;
                self.putBack(first);

                switch (d.conversion) {
                    's', 'c', '[' => if (d.size == .l)
                        try self.readText(wchar_t, d, set)
                    else
                        try self.readText(u8, d, set),
                    else => self.position += try scanNumber(self.f, d),
                }
                if (d.to != null) self.matches += 1;
            }
        }
    };
}

fn scanFormat(comptime Char: type, f: *FILE, format: [*:0]const Char, ap: *VaList) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    if (Char != u8) {
        _ = chars.fwide(f, 1);
    } else {
        if (f.rpos == null) _ = io.toRead(f);
        if (f.rpos == null) return -1;
    }
    var scanner: Scanner(Char) = .{ .f = f };
    scanner.run(format, ap) catch |e| {
        if (e == error.Input and scanner.matches == 0) return -1;
    };
    return scanner.matches;
}

// ------------------------------------------------------------------------------------ The functions

fn vfscanf(noalias f: *FILE, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return scanFormat(u8, f, format, &list);
}

fn fscanf(noalias f: *FILE, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanFormat(u8, f, format, &ap);
}

fn vscanf(noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    return vfscanf(&core.standard_input, format, ap);
}

fn scanf(noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanFormat(u8, &core.standard_input, format, &ap);
}

/// The stream's buffer is the string itself, which is measured in parts: programs scan long strings
/// from many places.
fn readString(f: *FILE, out: [*c]u8, len: usize) callconv(.c) usize {
    const text: [*]u8 = @ptrCast(f.cookie.?);
    var ready: usize = 0;
    while (ready < len + 256 and text[ready] != 0) ready += 1;
    const count = @min(len, ready);
    if (count != 0) @memcpy(out[0..count], text[0..count]);
    f.rpos = text + count;
    f.rend = text + ready;
    f.cookie = text + ready;
    return count;
}

fn scanString(text: [*:0]const u8, format: [*:0]const u8, ap: *VaList) c_int {
    const start = @constCast(text);
    var f: FILE = .{ .buf = start, .cookie = start, .read = &readString, .lock = -1 };
    return scanFormat(u8, &f, format, ap);
}

fn vsscanf(noalias text: [*:0]const u8, noalias format: [*:0]const u8, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return scanString(text, format, &list);
}

fn sscanf(noalias text: [*:0]const u8, noalias format: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanString(text, format, &ap);
}

fn vfwscanf(noalias f: *FILE, noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return scanFormat(wchar_t, f, format, &list);
}

fn fwscanf(noalias f: *FILE, noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanFormat(wchar_t, f, format, &ap);
}

fn vwscanf(noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    return vfwscanf(&core.standard_input, format, ap);
}

fn wscanf(noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanFormat(wchar_t, &core.standard_input, format, &ap);
}

/// Encodes the next part of the string into the stream's buffer.
fn readWideString(f: *FILE, out: [*c]u8, len: usize) callconv(.c) usize {
    var text: ?[*:0]const wchar_t = @ptrCast(@alignCast(f.cookie orelse return 0));
    const count = chars.wcsrtombs(f.buf, &text, f.buf_size, null);
    if (count == chars.invalid) {
        f.leaveReading();
        return 0;
    }
    f.rpos = f.buf;
    f.rend = f.buf + count;
    f.cookie = @ptrCast(@constCast(text));
    if (len == 0 or count == 0) return 0;
    out[0] = f.rpos.*;
    f.rpos += 1;
    return 1;
}

fn scanWideString(text: [*:0]const wchar_t, format: [*:0]const wchar_t, ap: *VaList) c_int {
    // Characters that are put back go in front.
    var memory: [io.unget + 256]u8 = undefined;
    var f: FILE = .{
        .buf = memory[io.unget..],
        .buf_size = memory.len - io.unget,
        .cookie = @constCast(text),
        .read = &readWideString,
        .lock = -1,
    };
    return scanFormat(wchar_t, &f, format, ap);
}

fn vswscanf(noalias text: [*:0]const wchar_t, noalias format: [*:0]const wchar_t, ap: VaParam) callconv(.c) c_int {
    var list = io.vaCopy(ap);
    return scanWideString(text, format, &list);
}

fn swscanf(noalias text: [*:0]const wchar_t, noalias format: [*:0]const wchar_t, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return scanWideString(text, format, &ap);
}

// ------------------------------------------------------------------------------------------ Tests

test "sets of characters" {
    const Set = Scanner(u8).Set;
    var s: [*:0]const u8 = "]a-c-]rest";
    const set = try Set.parseSet(&s);
    try std.testing.expectEqualStrings("rest", std.mem.span(s));
    for ("]abc-") |char| try std.testing.expect(set.accepts(char));
    for ("d[^ ") |char| try std.testing.expect(!set.accepts(char));
    s = "^\n]";
    const line = try Set.parseSet(&s);
    try std.testing.expect(line.accepts('x') and !line.accepts('\n'));
    s = "abc";
    try std.testing.expectError(error.Input, Set.parseSet(&s));
}

test sscanf {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    var i: c_int = 0;
    var n: c_int = 0;
    var d: f64 = 0;
    var word: [16]u8 = undefined;
    const text: [*:0]const u8 = "12 abc 2.5 0x10";
    try expectEqual(3, sscanf(text, "%d %15s%lf%n", &i, &word, &d, &n));
    try expectEqual(12, i);
    try expectEqual(2.5, d);
    try expectEqual(10, n);
    try std.testing.expectEqualStrings("abc", std.mem.sliceTo(&word, 0));
    try expectEqual(1, sscanf(text, "%1d", &i));
    try expectEqual(1, i);
    try expectEqual(1, sscanf(text, "%*d %*s %*f %i", &i));
    try expectEqual(16, i);
    try expectEqual(0, sscanf(text, "x%d", &i));
    try expectEqual(-1, sscanf("", "%d", &i));
    try expectEqual(2, sscanf("7 8", "%2$d %1$d", &i, &n));
    try expectEqual(8, i);
    try expectEqual(7, n);
}
