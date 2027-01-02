//! The core of mingw's own scanf functions: one parser for bytes and wide characters, strings and streams.
//! It follows GNU rules: `%s`, `%c` and `%[` always give bytes, `%S`, `%ls`, `%C` and `%lc` wide characters;
//! the text is converted where the input has the other kind. `m` and `a` allocate, `%1$d` chooses an
//! argument, and `'` allows the thousands separators of the locale.

const builtin = @import("builtin");
const std = @import("std");
const strtod = @import("strtod.sig");
const digitValue = strtod.digitValue;
const lower = strtod.lower;
const setErrno = strtod.setErrno;

pub const FILE = std.c.FILE;

/// A `va_list` whose arguments are all pointers. On Windows it is an address in the argument area for every
/// processor, and a pointer takes one word there.
pub const Arguments = [*]const ?*anyopaque;

pub fn Input(comptime Char: type) type {
    return union(enum) {
        stream: *FILE,
        text: [*:0]const Char,
    };
}

pub fn scan(comptime Char: type, input: Input(Char), format: [*:0]const Char, args: Arguments) c_int {
    var scanner: Scanner(Char) = .{ .input = input, .args = args };
    return scanner.run(format);
}

const eof = -1;
const none = std.math.maxInt(usize);

const MbState = extern struct { wchar: c_ulong = 0, byte: c_ushort = 0, state: c_ushort = 0 };

extern "c" fn getc(*FILE) c_int;
extern "c" fn ungetc(c_int, *FILE) c_int;
extern "c" fn getwc(*FILE) u16;
extern "c" fn ungetwc(u16, *FILE) u16;
extern "c" fn isspace(c_int) c_int;
extern "c" fn iswspace(u16) c_int;
extern "c" fn mbrtowc(?*u16, [*]const u8, usize, *MbState) usize;
extern "c" fn wcrtomb([*]u8, u16, *MbState) usize;

const Error = error{
    /// The input ended: EOF if nothing was stored before.
    Input,
    /// The input does not match the format, or the format is over.
    Match,
    /// EOF in any case, and the memory of earlier directives is freed too.
    Memory,
    /// No memory for a longer text with `a`, which then is cut off.
    Truncated,
};

/// The caller's pointers that got new memory.
const Owned = struct {
    slots: [32]*?*anyopaque = undefined,
    count: usize = 0,
    older: ?*Node = null,

    const Node = struct { slots: [32]*?*anyopaque, older: ?*Node };

    /// Makes room for one more.
    fn reserve(o: *Owned) Error!void {
        if (o.count != o.slots.len) return;
        const node: *Node = @ptrCast(@alignCast(std.c.malloc(@sizeOf(Node)) orelse return error.Memory));
        node.* = .{ .slots = o.slots, .older = o.older };
        o.older = node;
        o.count = 0;
    }

    fn add(o: *Owned, slot: *?*anyopaque) void {
        o.slots[o.count] = slot;
        o.count += 1;
    }

    fn end(o: *Owned, frees: bool) void {
        if (frees) for (o.slots[0..o.count]) |slot| freeSlot(slot);
        o.count = 0;
        while (o.older) |node| {
            if (frees) for (node.slots) |slot| freeSlot(slot);
            o.older = node.older;
            std.c.free(node);
        }
    }
};

fn freeSlot(slot: *?*anyopaque) void {
    std.c.free(slot.*);
    slot.* = null;
}

const Size = enum { char, short, int, long, longlong };
const pointer_size: Size = if (@sizeOf(usize) == 8) .longlong else .long;

const Spec = struct {
    /// Counts from 1; 0: the next argument.
    position: usize = 0,
    suppressed: bool = false,
    grouped: bool = false,
    width: ?usize = null,
    size: Size = .int,
    /// `c`, `s` and `[` give wide characters.
    wide: bool = false,
    allocates: enum { no, gnu, posix } = .no,
    conversion: u8 = 0,
};

/// Where the characters of `c`, `s` and `[` go: to the caller's memory, to new memory, or nowhere.
fn Sink(comptime Out: type) type {
    return struct {
        memory: ?[*]Out = null,
        len: usize = 0,
        /// 0: the memory is the caller's.
        capacity: usize = 0,
        slot: ?*?*anyopaque = null,
        truncates: bool = false,

        const Self = @This();

        fn put(sink: *Self, char: Out) Error!void {
            if (sink.memory == null) return;
            if (sink.slot != null and sink.len == sink.capacity) try sink.grow();
            sink.memory.?[sink.len] = char;
            sink.len += 1;
        }

        fn grow(sink: *Self) Error!void {
            if (sink.resize(2 * sink.capacity) or sink.resize(sink.capacity + 1)) return;
            if (!sink.truncates) return error.Memory;
            sink.memory.?[sink.capacity - 1] = 0;
            return error.Truncated;
        }

        fn resize(sink: *Self, capacity: usize) bool {
            const memory = std.c.realloc(@ptrCast(sink.memory), capacity *| @sizeOf(Out)) orelse return false;
            sink.memory = @ptrCast(@alignCast(memory));
            sink.capacity = capacity;
            sink.slot.?.* = memory;
            return true;
        }
    };
}

fn Scanner(comptime Char: type) type {
    return struct {
        input: Input(Char),
        args: Arguments,
        next_argument: usize = 0,
        /// How many characters were read, for `%n`.
        taken: usize = 0,
        at_end: bool = false,
        /// White space in the format that did not take its input yet.
        spaces: bool = false,
        assigned: c_int = 0,
        owned: Owned = .{},

        const Self = @This();

        fn run(s: *Self, format: [*:0]const Char) c_int {
            var fails = false;
            s.scanFormat(format) catch |err| {
                fails = err == error.Memory or (err == error.Input and s.assigned == 0);
            };
            s.owned.end(fails);
            return if (fails) eof else s.assigned;
        }

        // Input.

        /// The next character, or -1.
        fn next(s: *Self) i32 {
            if (s.at_end) return eof;
            const char: i32 = switch (s.input) {
                .text => |*text| blk: {
                    const unit = text.*[0];
                    if (unit == 0) break :blk eof;
                    text.* += 1;
                    break :blk unit;
                },
                .stream => |stream| blk: {
                    if (Char == u8) break :blk getc(stream);
                    const unit = getwc(stream);
                    break :blk if (unit == 0xffff) eof else unit;
                },
            };
            if (char == eof) s.at_end = true else s.taken += 1;
            return char;
        }

        /// As `next`, for at most `left` characters.
        fn nextOf(s: *Self, left: *usize) i32 {
            if (left.* == 0) return eof;
            left.* -= 1;
            return s.next();
        }

        /// Undoes `next`.
        fn back(s: *Self, char: i32) void {
            if (char == eof) return;
            s.taken -= 1;
            s.at_end = false;
            switch (s.input) {
                .text => |*text| text.* -= 1,
                .stream => |stream| {
                    if (Char == u8) {
                        _ = ungetc(char, stream);
                    } else _ = ungetwc(@intCast(char), stream);
                },
            }
        }

        fn isSpace(char: i32) bool {
            if (char == eof) return false;
            return if (Char == u8) isspace(char) != 0 else iswspace(@intCast(char)) != 0;
        }

        fn skipSpaces(s: *Self) void {
            s.spaces = false;
            var char = s.next();
            while (isSpace(char)) char = s.next();
            s.back(char);
        }

        /// Whether `text` is in the input, whose character `first` was just read. If not, only that one is
        /// gone. A stream may be unable to take back more than one character; C has the same problem.
        fn matchText(s: *Self, first: i32, text: []const Char) bool {
            if (text.len == 0 or first != text[0]) return false;
            for (text[1..], 1..) |expected, i| {
                const char = s.next();
                if (char == expected) continue;
                s.back(char);
                var k = i;
                while (k > 1) {
                    k -= 1;
                    s.back(text[k]);
                }
                return false;
            }
            return true;
        }

        fn matchWord(s: *Self, left: *usize, word: []const u8) Error!void {
            for (word) |expected| {
                const char = s.nextOf(left);
                if (lower(char) == expected) continue;
                s.back(char);
                return error.Match;
            }
        }

        // The format.

        fn scanFormat(s: *Self, format: [*:0]const Char) Error!void {
            var f = format;
            while (f[0] != 0) {
                const char = f[0];
                f += 1;
                if (char == '%') {
                    const spec = try parseSpec(&f);
                    try s.convert(spec, &f);
                } else if (isSpace(char)) {
                    s.spaces = true;
                } else try s.literal(char);
            }
            if (s.spaces) s.skipSpaces();
        }

        fn literal(s: *Self, expected: Char) Error!void {
            if (s.spaces) s.skipSpaces();
            const char = s.next();
            if (char == eof) return error.Input;
            if (char == expected) return;
            s.back(char);
            return error.Match;
        }

        /// The number at `f`; saturates.
        fn parseNumber(f: *[*:0]const Char) usize {
            var number: usize = 0;
            while (f.*[0] >= '0' and f.*[0] <= '9') : (f.* += 1) number = number *| 10 +| (f.*[0] - '0');
            return number;
        }

        /// `format` is behind the percent sign, and then behind the directive; for `[`, behind the bracket.
        fn parseSpec(format: *[*:0]const Char) Error!Spec {
            var spec: Spec = .{};
            var f = format.*;
            spec.position = parseNumber(&f);
            if (f[0] == '$') {
                f += 1;
            } else {
                spec.position = 0;
                f = format.*;
            }
            while (true) : (f += 1) {
                switch (f[0]) {
                    '*' => spec.suppressed = true,
                    '\'' => spec.grouped = true,
                    'I' => {
                        spec.wide = true;
                        if (f[1] == '6' and f[2] == '4') {
                            spec.size = .longlong;
                            f += 2;
                        } else if (f[1] == '3' and f[2] == '2') {
                            spec.size = .long;
                            f += 2;
                        } else spec.size = pointer_size;
                    },
                    else => break,
                }
            }
            const width = parseNumber(&f);
            if (width != 0) spec.width = width;

            switch (f[0]) {
                'h' => {
                    spec.size = if (f[1] == 'h') .char else .short;
                    f += @as(usize, if (f[1] == 'h') 2 else 1);
                },
                'l' => {
                    spec.size = if (f[1] == 'l') .longlong else .long;
                    spec.wide = true;
                    f += @as(usize, if (f[1] == 'l') 2 else 1);
                },
                'q', 'L' => {
                    spec.size = .longlong;
                    spec.wide = true;
                    f += 1;
                },
                'j' => {
                    spec.size = .longlong;
                    f += 1;
                },
                'z', 't' => {
                    spec.size = pointer_size;
                    f += 1;
                },
                'a' => if (f[1] == 's' or f[1] == 'S' or f[1] == '[') {
                    spec.allocates = .gnu;
                    f += 1;
                },
                'm' => {
                    spec.allocates = .posix;
                    f += 1;
                    if (f[0] == 'l') {
                        spec.wide = true;
                        f += 1;
                    }
                },
                else => {},
            }
            if (f[0] == 0) return error.Match;
            spec.conversion = std.math.cast(u8, f[0]) orelse 0;
            format.* = f + 1;
            return spec;
        }

        fn convert(s: *Self, spec: Spec, f: *[*:0]const Char) Error!void {
            switch (spec.conversion) {
                '[', 'c', 'C', 'n' => if (s.spaces) s.skipSpaces(),
                else => s.skipSpaces(),
            }
            switch (spec.conversion) {
                '%' => try s.literal('%'),
                'n' => if (!spec.suppressed) try s.store(spec, s.taken),
                'c', 's' => if (spec.wide) try s.readText(u16, spec, .{}) else try s.readText(u8, spec, .{}),
                'C', 'S' => try s.readText(u16, spec, .{}),
                '[' => {
                    const set = try Set.parse(f);
                    if (spec.wide) try s.readText(u16, spec, set) else try s.readText(u8, spec, set);
                },
                'd', 'i', 'o', 'u', 'x', 'X', 'b', 'B', 'p' => try s.readInteger(spec),
                'a', 'A', 'e', 'E', 'f', 'F', 'g', 'G' => try s.readFloat(spec),
                else => return error.Match,
            }
        }

        fn argument(s: *Self, spec: Spec) Error!*anyopaque {
            if (spec.position != 0) return s.args[spec.position - 1] orelse return error.Match;
            s.next_argument += 1;
            return s.args[s.next_argument - 1] orelse return error.Match;
        }

        // Integers.

        fn store(s: *Self, spec: Spec, value: u64) Error!void {
            const to = try s.argument(spec);
            switch (spec.size) {
                .char => @as(*u8, @ptrCast(to)).* = @truncate(value),
                .short => @as(*u16, @ptrCast(@alignCast(to))).* = @truncate(value),
                .int, .long => @as(*u32, @ptrCast(@alignCast(to))).* = @truncate(value),
                .longlong => @as(*u64, @ptrCast(@alignCast(to))).* = value,
            }
        }

        fn readInteger(s: *Self, given: Spec) Error!void {
            var spec = given;
            if (spec.conversion == 'p') spec.size = pointer_size;
            var base: u8 = switch (spec.conversion) {
                'i' => 0,
                'o' => 8,
                'x', 'X', 'p' => 16,
                'b', 'B' => 2,
                else => 10,
            };
            // Here `left` does not count `char`: it is read before the width is checked.
            var left: usize = spec.width orelse none;
            var char = s.next();
            if (char == eof) return error.Input;
            const has_sign = char == '+' or char == '-';
            var negative = char == '-';
            if (has_sign) {
                left -= 1;
                char = s.next();
            }
            var found = false;
            if (left != 0 and char == '0') {
                found = true;
                left -= 1;
                char = s.next();
                if (left != 0 and lower(char) == 'x') {
                    if (base == 0) base = 16;
                    if (base == 16) {
                        left -= 1;
                        char = s.next();
                    }
                } else if (base == 0) base = 8;
            }
            if (base == 0) base = 10;

            const separator: []const Char = if (spec.grouped and base == 10) strtod.thousandsSeparator(Char) else &.{};
            var value: u64 = 0;
            var too_large = false;
            while (char != eof and left != 0) : (char = s.next()) {
                const digit = digitValue(char);
                if (digit < base) {
                    found = true;
                    const product = @mulWithOverflow(value, base);
                    const sum = @addWithOverflow(product[0], digit);
                    if (product[1] != 0 or sum[1] != 0) too_large = true;
                    value = sum[0];
                } else if (!found or !s.matchText(char, separator)) break;
                left -= 1;
            }
            if (!found and !has_sign and spec.conversion == 'p' and char == '(') {
                // What printf writes for a null pointer.
                for ("nil)") |expected| {
                    char = s.next();
                    if (lower(char) != expected) break;
                } else {
                    found = true;
                    char = eof;
                }
            }
            s.back(char);
            if (!found) return error.Match;

            // As strtol: the nearest number that fits. `short` and `char` get the low bits of a `long`.
            const all: u64 = if (spec.size == .longlong) std.math.maxInt(u64) else std.math.maxInt(u32);
            const is_signed = spec.conversion == 'd' or spec.conversion == 'i';
            const most = if (is_signed) all / 2 + @intFromBool(negative) else all;
            if (too_large or value > most) {
                setErrno(.RANGE);
                value = most;
                if (!is_signed) negative = false;
            }
            if (spec.suppressed) return;
            try s.store(spec, if (negative) 0 -% value else value);
            s.assigned += 1;
        }

        // Floating point.

        const Special = enum { number, infinity, nan };

        fn readFloat(s: *Self, spec: Spec) Error!void {
            var left: usize = spec.width orelse none;
            var char = s.nextOf(&left);
            if (char == eof) return error.Input;
            const negative = char == '-';
            if (negative or char == '+') char = s.nextOf(&left);

            var number: strtod.Number = .{};
            const special: Special = switch (lower(char)) {
                'n' => blk: {
                    try s.matchWord(&left, "an");
                    break :blk .nan;
                },
                'i' => blk: {
                    try s.matchWord(&left, "nf");
                    char = s.nextOf(&left);
                    if (lower(char) == 'i') try s.matchWord(&left, "nity") else s.back(char);
                    break :blk .infinity;
                },
                else => blk: {
                    try s.readDigits(spec, &left, char, &number);
                    break :blk .number;
                },
            };
            switch (spec.size) {
                .longlong => try s.storeFloat(spec, strtod.Long, c_longdouble, special, &number, negative),
                .long => try s.storeFloat(spec, f64, f64, special, &number, negative),
                else => try s.storeFloat(spec, f32, f32, special, &number, negative),
            }
        }

        /// A letter for the exponent without digits behind it is taken and means nothing.
        fn readDigits(s: *Self, spec: Spec, left: *usize, first: i32, number: *strtod.Number) Error!void {
            var char = first;
            if (char == '0') {
                number.add(0);
                char = s.nextOf(left);
                if (lower(char) == 'x') {
                    if (left.* == 0) {
                        s.back(char);
                        return;
                    }
                    number.is_hex = true;
                    number.found = false;
                    char = s.nextOf(left);
                }
            }
            const base: u8 = if (number.is_hex) 16 else 10;
            const point = strtod.decimalPoint(Char);
            const separator: []const Char = if (spec.grouped and !number.is_hex) strtod.thousandsSeparator(Char) else &.{};
            while (char != eof) : (char = s.nextOf(left)) {
                const digit = digitValue(char);
                if (digit < base) {
                    number.add(digit);
                } else if (number.found_point) {
                    break;
                } else if (s.matchText(char, point)) {
                    number.found_point = true;
                    left.* -|= point.len - 1;
                } else if (s.matchText(char, separator)) {
                    left.* -|= separator.len - 1;
                } else break;
            }
            if (number.found and lower(char) == @as(i32, if (number.is_hex) 'p' else 'e')) {
                char = s.nextOf(left);
                const is_negative = char == '-';
                if (is_negative or char == '+') char = s.nextOf(left);
                while (digitValue(char) < 10) : (char = s.nextOf(left)) number.addExponentDigit(digitValue(char));
                if (is_negative) number.exponent = -number.exponent;
            }
            s.back(char);
            if (!number.found) return error.Match;
        }

        fn storeFloat(
            s: *Self,
            spec: Spec,
            comptime T: type,
            comptime Stored: type,
            special: Special,
            number: *strtod.Number,
            negative: bool,
        ) Error!void {
            const value: T = switch (special) {
                .number => number.value(T, negative),
                .infinity => strtod.infinity(T, negative),
                .nan => strtod.nan(T, negative, 0),
            };
            if (number.out_of_range) setErrno(.RANGE);
            if (spec.suppressed) return;
            const to: *Stored = @ptrCast(@alignCast(try s.argument(spec)));
            to.* = @floatCast(value);
            s.assigned += 1;
        }

        // Text.

        /// What is between the brackets. The first character can be a bracket too.
        const Set = struct {
            excluded: bool = false,
            text: []const Char = &.{},

            fn parse(f: *[*:0]const Char) Error!Set {
                const excluded = f.*[0] == '^';
                const start = if (excluded) f.* + 1 else f.*;
                var n: usize = 0;
                while (start[n] != ']' or n == 0) : (n += 1) if (start[n] == 0) return error.Match;
                f.* = start + n + 1;
                return .{ .excluded = excluded, .text = start[0..n] };
            }

            fn accepts(set: Set, char: i32) bool {
                const text = set.text;
                var i: usize = 0;
                while (i < text.len) : (i += 1) {
                    if (text[i] == '-' and i != 0 and i + 1 < text.len and text[i - 1] <= text[i + 1]) {
                        if (char >= text[i - 1] and char <= text[i + 1]) return !set.excluded;
                        i += 1;
                    } else if (char == text[i]) return !set.excluded;
                }
                return set.excluded;
            }
        };

        fn open(s: *Self, comptime Out: type, spec: Spec) Error!Sink(Out) {
            if (spec.suppressed) return .{};
            const to = try s.argument(spec);
            if (spec.allocates == .no) return .{ .memory = @ptrCast(@alignCast(to)) };

            const counted = spec.conversion == 'c' or spec.conversion == 'C';
            const capacity: usize = if (counted) @min(spec.width orelse 1, 1024) else 100;
            const slot: *?*anyopaque = @ptrCast(@alignCast(to));
            slot.* = null;
            try s.owned.reserve();
            const memory = std.c.malloc(capacity * @sizeOf(Out)) orelse
                return if (spec.allocates == .posix) error.Memory else error.Match;
            slot.* = memory;
            return .{
                .memory = @ptrCast(@alignCast(memory)),
                .capacity = capacity,
                .slot = slot,
                .truncates = spec.allocates == .gnu and !counted,
            };
        }

        /// `Out` is what the caller gets: bytes or wide characters.
        fn readText(s: *Self, comptime Out: type, spec: Spec, set: Set) Error!void {
            var sink = try s.open(Out, spec);
            s.fill(Out, &sink, spec, set) catch |err| {
                const slot = sink.slot orelse return err;
                if (err != error.Truncated) {
                    freeSlot(slot);
                    return err;
                }
                s.owned.add(slot);
                s.assigned += 1;
                return error.Match;
            };
            if (sink.slot) |slot| {
                if (sink.len != sink.capacity) _ = sink.resize(sink.len);
                s.owned.add(slot);
            }
            if (!spec.suppressed) s.assigned += 1;
        }

        fn fill(s: *Self, comptime Out: type, sink: *Sink(Out), spec: Spec, set: Set) Error!void {
            const counted = spec.conversion == 'c' or spec.conversion == 'C';
            var left: usize = spec.width orelse if (counted) 1 else none;
            var char = s.next();
            if (char == eof) return error.Input;

            var state: MbState = .{};
            // Some bytes of a character were read, but not all.
            var inside = false;
            var found = false;
            while (char != eof) : (char = s.next()) {
                const accepted = counted or switch (spec.conversion) {
                    '[' => set.accepts(char),
                    else => inside or !isSpace(char),
                };
                if (!accepted) {
                    s.back(char);
                    break;
                }
                found = true;
                if (Out == Char) {
                    try sink.put(@intCast(char));
                } else if (Char == u8) {
                    const byte: [1]u8 = .{@intCast(char)};
                    var wide: u16 = 0;
                    const n = mbrtowc(&wide, &byte, 1, &state);
                    inside = n == none - 1;
                    if (n == none) {
                        setErrno(.ILSEQ);
                        return error.Match;
                    }
                    if (!inside) try sink.put(wide);
                } else {
                    var bytes: [16]u8 = undefined;
                    const n = wcrtomb(&bytes, @intCast(char), &state);
                    if (n == none) {
                        setErrno(.ILSEQ);
                        return if (counted) error.Input else error.Match;
                    }
                    for (bytes[0..n]) |byte| try sink.put(byte);
                }
                if (inside) continue;
                left -= 1;
                if (left == 0) break;
            }
            if (inside) {
                setErrno(.ILSEQ);
                return error.Match;
            }
            if (!found) return error.Match;
            if (!counted) try sink.put(0);
        }
    };
}

// ------------------------------------------------------------------------------------------ Tests

const testing = std.testing;

fn expectScan(expected: c_int, text: [*:0]const u8, format: [*:0]const u8, args: []const ?*anyopaque) !void {
    try testing.expectEqual(expected, scan(u8, .{ .text = text }, format, args.ptr));
}

const can_test = builtin.target.isMinGW() and builtin.link_libc;

test "integers" {
    if (!can_test) return error.SkipZigTest;
    var a: c_int = 0;
    var b: c_int = 0;
    var c: c_int = 0;
    const args = [_]?*anyopaque{ &a, &b, &c };
    try expectScan(3, " 12 -0x1F,077", "%d%i,%i", &args);
    try testing.expectEqual([3]c_int{ 12, -31, 63 }, [3]c_int{ a, b, c });
    try expectScan(2, "123456", "%2d%3d%n", &args);
    try testing.expectEqual([3]c_int{ 12, 345, 5 }, [3]c_int{ a, b, c });
    try expectScan(1, "7 8", "%*d %2$d", &args);
    try testing.expectEqual(8, b);
    try expectScan(1, "0xg", "%x%n", &args);
    try testing.expectEqual([2]c_int{ 0, 2 }, [2]c_int{ a, b });
    try expectScan(1, "99999999999", "%d", &args);
    try testing.expectEqual(std.math.maxInt(c_int), a);
    try expectScan(-1, "", "%d", &args);
    try expectScan(-1, "  ", "%d", &args);
    try expectScan(0, "x", "%d", &args);
    try expectScan(0, "-", "%d", &args);
    try expectScan(1, "5", "%d %d", &args);
    try expectScan(1, "5%6", "%d%%7", &args);

    var long: i64 = 0;
    try expectScan(1, "-9223372036854775808", "%I64d", &.{&long});
    try testing.expectEqual(std.math.minInt(i64), long);
    var small = [_]i8{ 1, 1, 1 };
    try expectScan(1, "-2", "%hhd", &.{&small[1]});
    try testing.expectEqual([_]i8{ 1, -2, 1 }, small);
    var pointer: usize = 1;
    try expectScan(1, "(nil)", "%p", &.{&pointer});
    try testing.expectEqual(0, pointer);
}

test "floating point" {
    if (!can_test) return error.SkipZigTest;
    var f: f32 = 0;
    var d: f64 = 0;
    var l: c_longdouble = 0;
    try expectScan(3, "1.5 -0x1p4 1e-3", "%f%lf%Lf", &.{ &f, &d, &l });
    try testing.expectEqual(1.5, f);
    try testing.expectEqual(-16, d);
    try testing.expectEqual(@as(c_longdouble, 1e-3), l);
    try expectScan(1, "-infinity", "%lf", &.{&d});
    try testing.expectEqual(-std.math.inf(f64), d);
    try expectScan(2, "1234", "%2lf%f", &.{ &d, &f });
    try testing.expectEqual(12, d);
    try testing.expectEqual(34, f);
    try expectScan(0, "infinx", "%lf", &.{&d});
    try expectScan(0, ".", "%lf", &.{&d});
    try expectScan(0, "0xg", "%lf", &.{&d});
}

test "text" {
    if (!can_test) return error.SkipZigTest;
    var word: [8]u8 = undefined;
    var wide: [8]u16 = undefined;
    try expectScan(2, "  abc def", "%3s%S", &.{ &word, &wide });
    try testing.expectEqualStrings("abc", std.mem.sliceTo(&word, 0));
    try testing.expectEqualSlices(u16, &.{ 'd', 'e', 'f' }, std.mem.sliceTo(&wide, 0));
    @memset(&word, '.');
    try expectScan(1, " xyz", "%3c", &.{&word});
    try testing.expectEqualStrings(" xy.", word[0..4]);
    try expectScan(2, "a-]b12", "%[]a-]%[^0-9]", &.{ &word, &wide });
    try testing.expectEqualStrings("a-]", std.mem.sliceTo(&word, 0));
    try expectScan(0, "9", "%[^0-9]", &.{&word});

    var memory: ?[*:0]u8 = null;
    var number: c_int = 0;
    try expectScan(1, "hello x", "%ms%d", &.{ @ptrCast(&memory), &number });
    try testing.expectEqualStrings("hello", std.mem.span(memory.?));
    std.c.free(@ptrCast(memory));
}

test "wide input" {
    if (!can_test) return error.SkipZigTest;
    var number: c_int = 0;
    var bytes: [8]u8 = undefined;
    const text = [_:0]u16{ '4', '2', ' ', 'o', 'k' };
    const format = [_:0]u16{ '%', 'd', '%', 's' };
    const args = [_]?*anyopaque{ &number, &bytes };
    try testing.expectEqual(2, scan(u16, .{ .text = &text }, &format, &args));
    try testing.expectEqual(42, number);
    try testing.expectEqualStrings("ok", std.mem.sliceTo(&bytes, 0));
}
