//! Native executable regressions for the wide values used by SQL/wire codecs.
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU
//! virt. Success is the runtime marker SB0-DATABASE-CODEGEN-PASS.
// ReleaseSafe uses bounded local routines to keep this regression independent
// of unrelated checked compiler-rt operations. ReleaseSmall executes the normal
// compiler-rt routines as an additional register-clobber regression.
const builtin = @import("builtin");
const std = @import("std");
pub const panic = std.debug.no_panic;
comptime {
    if (builtin.mode == .safe) {
        @export(&testMemcpy, .{ .name = "memcpy" });
        @export(&testMemset, .{ .name = "memset" });
        @export(&testMemmove, .{ .name = "memmove" });
    }
}
// std.Io.Writer moves buffered bytes with memmove.
fn testMemmove(destination: [*]u8, source: [*]const u8, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    const input: [*]const volatile u8 = @ptrCast(source);
    if (@intFromPtr(destination) <= @intFromPtr(source)) {
        var index: usize = 0;
        while (index < count) : (index += 1) out[index] = input[index];
    } else {
        var index = count;
        while (index > 0) : (index -= 1) out[index - 1] = input[index - 1];
    }
    return destination;
}
fn testMemcpy(destination: [*]u8, source: [*]const u8, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    const input: [*]const volatile u8 = @ptrCast(source);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = input[index];
    // x2 is caller-clobbered. A surrounding try must reload its error tag,
    // rather than accidentally depending on this helper leaving x2 zero.
    asm volatile ("mov x2, #0x1357" ::: .{ .x2 = true });
    return destination;
}
fn testMemset(destination: [*]u8, value: c_int, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = @truncate(@as(c_uint, @bitCast(value)));
    asm volatile ("mov x2, #0x1357" ::: .{ .x2 = true });
    return destination;
}
const Text = struct { bytes: [128]u8, len: usize };
const Cell = union(enum) { number: i64, text: Text, empty };
const Pair = struct { first: Text, second: Text };
const Floats = struct { first: f64, second: f64, third: f64 };
const FloatEnvelope = struct { floats: Floats, identity: u64 };
const RelationSource = union(enum) { table: usize, query: u16 };
const SourceMap = [4]?RelationSource;
const CatalogRecord = struct { name: []const u8, oid: u32, typmod: i32 };
const CatalogCursor = struct { bytes: []const u8 };
var optional: ?Text = null;
var reader_input: [2]u8 = undefined;
var cache_count: u64 = 0;
var cache_latch: u8 = 0;
var signed_counter: i16 = 0;
var narrow_counter: u32 = 0;
const Reader = struct {
    bytes: []const u8,
    at: usize = 0,
    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.at) return error.ProtocolViolation;
        const result = self.bytes[self.at..][0..n];
        self.at += n;
        return result;
    }
    noinline fn byte(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }
    fn string(self: *Reader) ![]const u8 {
        const begin = self.at;
        while (self.at < self.bytes.len) : (self.at += 1) {
            if (self.bytes[self.at] == 0) {
                const result = self.bytes[begin..self.at];
                self.at += 1;
                return result;
            }
        }
        return error.ProtocolViolation;
    }
    fn done(self: *const Reader) !void {
        if (self.at != self.bytes.len) return error.ProtocolViolation;
    }
};
extern var __bss_start: u8;
extern var __bss_end: u8;

fn write(bytes: []const u8) void {
    const flags: *volatile u32 = @ptrFromInt(0x09000018);
    const data: *volatile u32 = @ptrFromInt(0x09000000);
    for (bytes) |byte| {
        while (flags.* & 32 != 0) {}
        data.* = byte;
    }
}
fn park() noreturn {
    while (true) asm volatile ("wfe");
}
fn check(ok: bool) !void {
    if (!ok) return error.WrongNativeValue;
}

noinline fn make(seed: u64) !Cell {
    if (seed == 0) return error.NoValue;
    var text: Text = .{ .bytes = @splat('x'), .len = @intCast(seed) };
    text.bytes[127] = @truncate(seed);
    return .{ .text = text };
}
noinline fn readText(cell: Cell) Text {
    return switch (cell) {
        .text => |text| text,
        else => .{ .bytes = @splat(0), .len = 0 },
    };
}
noinline fn optionalPresent(pointer: *const ?Text) bool {
    return pointer.* != null;
}
noinline fn pair(seed: usize) !Pair {
    if (seed == 0) return error.NoValue;
    return .{ .first = .{ .bytes = @splat(19), .len = seed }, .second = .{ .bytes = @splat(27), .len = seed + 1 } };
}
noinline fn makeFloats(seed: f64) Floats {
    return .{ .first = seed, .second = seed + 1, .third = seed + 2 };
}
noinline fn embedFloats(seed: f64, identity: u64) FloatEnvelope {
    return .{ .floats = makeFloats(seed), .identity = identity };
}
noinline fn extractFloats(value: FloatEnvelope) Floats {
    return value.floats;
}
const FloatOuter = struct { floats: Floats };
noinline fn makeFloatOuter(seed: f64) FloatOuter {
    return .{ .floats = makeFloats(seed) };
}
noinline fn extractFloatOuter(seed: f64) Floats {
    return makeFloatOuter(seed).floats;
}
noinline fn readKind(bytes: []const u8) !u8 {
    var reader: Reader = .{ .bytes = bytes };
    const kind = try reader.byte();
    const name = try reader.string();
    try reader.done();
    try check(name.len == 0);
    if (kind == 'S') return 1;
    if (kind == 'P') return 2;
    return error.ProtocolViolation;
}

noinline fn clearSources(sources: []?RelationSource) void {
    @memset(sources, null);
}

noinline fn openCatalog(bytes: []const u8, first: usize) CatalogCursor {
    return .{ .bytes = bytes[first..] };
}

noinline fn catalogRemaining(cursor: CatalogCursor) usize {
    return cursor.bytes.len;
}

noinline fn nextCatalog(cursor: *CatalogCursor) ?CatalogRecord {
    if (cursor.bytes.len < 2) return null;
    const length = cursor.bytes[0];
    if (cursor.bytes.len - 2 < length) return null;
    const record: CatalogRecord = .{
        .name = cursor.bytes[2..][0..length],
        .oid = cursor.bytes[1],
        .typmod = -1,
    };
    cursor.bytes = cursor.bytes[2 + @as(usize, length) ..];
    return record;
}

noinline fn probeAggregateLayouts(seed: u64) !void {
    var sources: SourceMap = @splat(null);
    sources[0] = .{ .table = @intCast(seed) };
    sources[1] = .{ .query = @intCast(seed) };
    sources[2] = .{ .table = @intCast(seed + 1) };
    sources[3] = .{ .query = @intCast(seed + 2) };
    clearSources(sources[1..3]);
    clearSources(sources[0..0]);
    try check(sources[0].?.table == seed and sources[3].?.query == seed + 2);
    try check(sources[1] == null and sources[2] == null);

    const bytes = [_]u8{ 0, 2, @truncate(seed), 'i', 'd', 1, 25, 'n' };
    var cursor = openCatalog(&bytes, 1);
    try check(catalogRemaining(cursor) == 7);
    const first = nextCatalog(&cursor) orelse return error.WrongNativeValue;
    try check(first.name.len == 2 and first.name[0] == 'i' and first.name[1] == 'd' and first.oid == seed and first.typmod == -1);
    const second = nextCatalog(&cursor) orelse return error.WrongNativeValue;
    try check(second.name.len == 1 and second.name[0] == 'n' and second.oid == 25 and second.typmod == -1);
    try check(nextCatalog(&cursor) == null);
}

noinline fn takeLatch(latch: *u8) bool {
    return @cmpxchgStrong(u8, latch, 0, 1, .acquire, .monotonic) == null;
}

noinline fn counterAdd(count: *u64, value: u64) u64 {
    return @atomicRmw(u64, count, .Add, value, .monotonic);
}

noinline fn acquireWithoutUsingValue(counter: *const u32) void {
    _ = @atomicLoad(u32, counter, .acquire);
}

noinline fn exchangeSigned(counter: *i16, expected: i16, replacement: i16) ?i16 {
    return @cmpxchgStrong(i16, counter, expected, replacement, .acq_rel, .acquire);
}

noinline fn probeAtomics(seed: u64) !void {
    @atomicStore(u64, &cache_count, seed, .release);
    try check(@atomicLoad(u64, &cache_count, .acquire) == seed);
    try check(counterAdd(&cache_count, 2) == seed);
    // The increment must survive when its result is dead.
    _ = @atomicRmw(u64, &cache_count, .Add, 1, .monotonic);
    try check(@atomicLoad(u64, &cache_count, .monotonic) == seed + 3);

    @atomicStore(u8, &cache_latch, 0, .release);
    try check(takeLatch(&cache_latch));
    try check(!takeLatch(&cache_latch));
    try check(@cmpxchgWeak(u8, &cache_latch, 2, 3, .monotonic, .monotonic).? == 1);
    @atomicStore(u8, &cache_latch, 0, .release);
    try check(takeLatch(&cache_latch));

    @atomicStore(i16, &signed_counter, -7, .seq_cst);
    try check(exchangeSigned(&signed_counter, -5, -11).? == -7);
    try check(exchangeSigned(&signed_counter, -7, -13) == null);
    try check(@atomicLoad(i16, &signed_counter, .seq_cst) == -13);
    try check(@atomicRmw(i16, &signed_counter, .Add, 4, .acq_rel) == -13);
    try check(@atomicLoad(i16, &signed_counter, .acquire) == -9);

    @atomicStore(u32, &narrow_counter, 0xffffffff, .monotonic);
    acquireWithoutUsingValue(&narrow_counter);
    try check(@atomicRmw(u32, &narrow_counter, .Add, 1, .monotonic) == 0xffffffff);
    try check(@atomicLoad(u32, &narrow_counter, .monotonic) == 0);
}

// The SQL binder names its hidden columns with a comptime string. Sema keeps
// the @memcpy source as a runtime `slice_ptr` of the interned slice, and the
// native backend crashed defining that pointer as a part of the constant.
const HiddenName = struct { bytes: [63]u8 = @splat(0), len: usize = 0 };
noinline fn hiddenName(comptime text: []const u8) HiddenName {
    var name: HiddenName = .{ .len = text.len };
    @memcpy(name.bytes[0..text.len], text);
    return name;
}
fn checkHiddenName(name: *const HiddenName, comptime text: []const u8) !void {
    try check(name.len == text.len);
    for (name.bytes, 0..) |byte, index|
        try check(byte == if (index < text.len) text[index] else 0);
}
noinline fn probeComptimeNames() !void {
    try checkHiddenName(&hiddenName("\x00parent"), "\x00parent");
    try checkHiddenName(&hiddenName("\x00self"), "\x00self");
    try checkHiddenName(&hiddenName("\x00pathkey"), "\x00pathkey");
}

// Seven integer arguments leave one general register, so the slice goes to the
// stack whole (AAPCS64 C.11) and the optionals follow it in their own stack
// slots (the SQL engine's grant and sub-statement helpers). Each is split into
// register parts while it is stored at its slot's offset.
noinline fn stackArguments(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, text: []const u8, name: ?[]const u8, limit: ?usize) u64 {
    var sum = a + b + c + d + e + f + g + text.len + text[text.len - 1];
    if (name) |known| sum += 100 * known.len + known[0];
    if (limit) |known| sum += 1000 * known;
    return sum;
}

// 128-bit @max/@min compare both limbs (the sequence engine's bounds).
noinline fn wideMax(a: i128, b: i128) i128 {
    return @max(a, b);
}
noinline fn wideMin(a: i128, b: i128) i128 {
    return @min(a, b);
}
noinline fn wideUnsignedMax(a: u128, b: u128) u128 {
    return @max(a, b);
}
noinline fn wideUnsignedMin(a: u128, b: u128) u128 {
    return @min(a, b);
}

var rmw_word: u64 = 0;
var rmw_byte: u8 = 0;
noinline fn rmwOr(bit: u6) u64 {
    return @atomicRmw(u64, &rmw_word, .Or, @as(u64, 1) << bit, .monotonic);
}
noinline fn markOr(bit: u6) void {
    _ = @atomicRmw(u64, &rmw_word, .Or, @as(u64, 1) << bit, .monotonic);
}

// A struct of more than 16 fields and 256 bytes, and an array of more than 16
// one-byte elements, have no register decomposition: their runtime-initialized
// fields are stored into memory (the information_schema column rows and the
// index catalog's probe list).
const WideShape = struct {
    name: []const u8,
    position: usize,
    kind: u8,
    typmod: i32,
    domain: ?u8 = null,
    not_null: bool = false,
    default: [128]u8 = @splat(0),
    identity: u8 = 0,
    sequence: ?*const u64 = null,
    seq_index: ?usize = null,
    generated: [128]u8 = @splat(0),
    is_generated: bool = false,
    updatable: bool = true,
    catalog_collation: bool = false,
    collation_oid: u32 = 0,
    owner: u32 = 10,
    user_defined: bool = false,
};
noinline fn shapeSum(shape: WideShape) u64 {
    var sum: u64 = shape.name.len + shape.position + shape.kind + @as(u32, @bitCast(shape.typmod)) + shape.collation_oid + shape.owner;
    if (shape.domain) |domain| sum += domain;
    if (shape.seq_index) |index| sum += 3 * index;
    sum += @as(u64, @intFromBool(shape.not_null)) + @intFromBool(shape.updatable) + @intFromBool(shape.catalog_collation) + shape.identity;
    return sum + shape.default[127] + shape.generated[0];
}
noinline fn probeListSum(last: u8) u64 {
    const list = [_]u8{ 8, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, last };
    var sum: u64 = 0;
    for (list, 1..) |item, weight| sum += item * weight;
    return sum;
}

// `return scan() catch |err| ...` forwards a 64-byte `error{..}!Token` (the SQL
// tokenizer's `next`). The payload is copied into an error union whose parts
// were moved into the returned block result, so they must be defined from the
// copied bytes, not only written to memory with memcpy.
const WireToken = struct {
    kind: enum(u8) { end, word, symbol } = .end,
    symbol: u8 = 0,
    keyword: u16 = 0,
    start: usize = 0,
    end: usize = 0,
    len: usize = 0,
    integer: u64 = 0,
    form: u8 = 0,
    escape: u8 = '\\',
    prefix: usize = 0,
    suffix: usize = 0,
    truncated: bool = false,
};
const WireScanner = struct {
    source: []const u8,
    position: usize = 0,
    failed: bool = false,

    noinline fn scan(self: *WireScanner) error{Syntax}!WireToken {
        while (self.position < self.source.len and self.source[self.position] == ' ') self.position += 1;
        const start = self.position;
        if (start == self.source.len) return .{ .start = start, .end = start };
        const byte = self.source[start];
        if (byte >= 'a' and byte <= 'z') {
            while (self.position < self.source.len and self.source[self.position] >= 'a' and self.source[self.position] <= 'z') self.position += 1;
            var token: WireToken = .{ .kind = .word, .keyword = byte, .start = start, .end = self.position, .len = self.position - start };
            if (token.len > 63) token.truncated = true;
            return token;
        }
        self.position += 1;
        if (byte != '(' and byte != ')') return error.Syntax;
        return .{ .kind = .symbol, .symbol = byte, .start = start, .end = start + 1, .len = 1, .integer = start };
    }

    noinline fn next(self: *WireScanner) error{Syntax}!WireToken {
        return self.scan() catch |err| {
            self.failed = true;
            return err;
        };
    }
};
noinline fn probeForwardedTokens() !void {
    var scanner: WireScanner = .{ .source = "create table probe(id) ?" };
    const expected = [_]struct { u8, usize, usize }{ .{ 'c', 0, 6 }, .{ 't', 7, 12 }, .{ 'p', 13, 18 }, .{ '(', 18, 19 }, .{ 'i', 19, 21 }, .{ ')', 21, 22 } };
    for (expected) |want| {
        const token = try scanner.next();
        try check(token.start == want[1] and token.end == want[2] and token.len == want[2] - want[1] and token.escape == '\\' and !token.truncated);
        switch (token.kind) {
            .word => try check(token.keyword == want[0] and token.symbol == 0),
            .symbol => try check(token.symbol == want[0] and token.integer == want[1]),
            .end => return error.WrongNativeValue,
        }
    }
    try check(!scanner.failed);
    if (scanner.next()) |_| return error.WrongNativeValue else |err| try check(err == error.Syntax and scanner.failed);
    const last = try scanner.next();
    try check(last.kind == .end and last.start == scanner.source.len);
}

// A tuple literal whose one field fills it (`.{text}`) is built in memory,
// while the callee takes its two parts in registers: the SQL error messages'
// `writer.print("... \"{s}\"", .{input})` lost the input this way.
noinline fn tupleBytes(args: struct { []const u8 }) usize {
    return args[0].len * 1000 + args[0][args[0].len - 1];
}
noinline fn formatQuoted(buffer: []u8, text: []const u8) usize {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("value \"{s}\"", .{text}) catch return 0;
    return writer.end;
}
noinline fn probeTupleArguments(seed: u64) !void {
    const text = "wire"[0..@intCast(2 + seed % 3)];
    try check(tupleBytes(.{text}) == text.len * 1000 + text[text.len - 1]);
    var buffer: [32]u8 = undefined;
    const length = formatQuoted(&buffer, text);
    try check(length == text.len + 8);
    try check(std.mem.eql(u8, buffer[0..7], "value \"") and std.mem.eql(u8, buffer[7..][0..text.len], text) and buffer[length - 1] == '"');
}

noinline fn probeStackArguments(seed: u64) !void {
    const text = "wire"[0..@intCast(2 + seed % 3)];
    const name: ?[]const u8 = if (seed & 1 == 0) "abc" else null;
    const limit: ?usize = if (seed & 2 == 0) seed else null;
    var expected: u64 = 28 + text.len + text[text.len - 1];
    if (name) |known| expected += 100 * known.len + known[0];
    if (limit) |known| expected += 1000 * known;
    try check(stackArguments(1, 2, 3, 4, 5, 6, 7, text, name, limit) == expected);
}

noinline fn probeWideMinMax(seed: u64) !void {
    const low: i128 = -@as(i128, seed);
    const high: i128 = @as(i128, seed) << 64;
    try check(wideMax(low, high) == high and wideMax(high, low) == high);
    try check(wideMin(low, high) == low and wideMin(high, low) == low);
    // Equal high limbs: the low limbs decide.
    try check(wideMax(high | 3, high | 7) == high | 7 and wideMin(high | 3, high | 7) == high | 3);
    const ones: u128 = @bitCast(low);
    try check(wideUnsignedMax(ones, @bitCast(high)) == ones and wideUnsignedMin(ones, @bitCast(high)) == @as(u128, @bitCast(high)));
}

noinline fn probeAtomicRmw(seed: u64) !void {
    @atomicStore(u64, &rmw_word, seed << 8, .monotonic);
    try check(rmwOr(1) == seed << 8);
    markOr(3);
    try check(@atomicRmw(u64, &rmw_word, .And, ~@as(u64, 2), .acq_rel) == (seed << 8) | 0b1010);
    try check(@atomicRmw(u64, &rmw_word, .Xor, 0xff, .monotonic) == (seed << 8) | 0b1000);
    try check(@atomicRmw(u64, &rmw_word, .Sub, 1, .monotonic) == (seed << 8) | 0xf7);
    try check(@atomicRmw(u64, &rmw_word, .Xchg, seed, .seq_cst) == (seed << 8) | 0xf6);
    try check(@atomicLoad(u64, &rmw_word, .monotonic) == seed);
    @atomicStore(u8, &rmw_byte, 0x0f, .monotonic);
    try check(@atomicRmw(u8, &rmw_byte, .Or, 0xf0, .monotonic) == 0x0f);
    try check(@atomicRmw(u8, &rmw_byte, .Xor, 0x0f, .monotonic) == 0xff and rmw_byte == 0xf0);
}

// A registered observer is published as an optional function pointer, the way
// the SQL store installs its fact-summary writer. The native backend accepted
// only integer atomics and refused `?*const fn`, `?*T`, `*T`, bool and enums.
const Observer = *const fn (u64) u64;
var observer: ?Observer = null;
var observed_cell: ?*u64 = null;
var required_cell: *u64 = &rmw_word;
var observer_ready: bool = false;
const Phase = enum(u8) { idle, running, done };
var observer_phase: Phase = .idle;

fn observeTwice(value: u64) u64 {
    return value * 2;
}

fn observeThrice(value: u64) u64 {
    return value * 3;
}

noinline fn installObserver(candidate: Observer) ??Observer {
    return @cmpxchgStrong(?Observer, &observer, null, candidate, .acq_rel, .acquire);
}

noinline fn swapRequired(expected: *u64, replacement: *u64) ?*u64 {
    return @cmpxchgStrong(*u64, &required_cell, expected, replacement, .acq_rel, .acquire);
}

noinline fn probePointerAtomics(seed: u64) !void {
    @atomicStore(?Observer, &observer, null, .release);
    try check(@atomicLoad(?Observer, &observer, .acquire) == null);
    try check(installObserver(&observeTwice) == null);
    // The second install fails and reports the observer already there.
    const present = installObserver(&observeThrice) orelse return error.WrongNativeValue;
    try check(present.? == &observeTwice);
    const loaded = @atomicLoad(?Observer, &observer, .acquire) orelse return error.WrongNativeValue;
    try check(loaded(seed) == seed * 2);
    try check(@atomicRmw(?Observer, &observer, .Xchg, &observeThrice, .acq_rel).? == &observeTwice);
    try check(@atomicLoad(?Observer, &observer, .monotonic).?(seed) == seed * 3);
    try check(@cmpxchgWeak(?Observer, &observer, &observeTwice, null, .monotonic, .monotonic).?.? == &observeThrice);

    @atomicStore(?*u64, &observed_cell, &rmw_word, .seq_cst);
    try check(@atomicLoad(?*u64, &observed_cell, .seq_cst) == &rmw_word);
    try check(@cmpxchgStrong(?*u64, &observed_cell, &rmw_word, null, .seq_cst, .seq_cst) == null);
    try check(@atomicLoad(?*u64, &observed_cell, .acquire) == null);

    @atomicStore(*u64, &required_cell, &rmw_word, .release);
    try check(swapRequired(&rmw_word, &cache_count) == null);
    try check(swapRequired(&rmw_word, &cache_count).? == &cache_count);
    try check(@atomicLoad(*u64, &required_cell, .acquire) == &cache_count);

    @atomicStore(bool, &observer_ready, seed != 0, .release);
    try check(@atomicLoad(bool, &observer_ready, .acquire) == (seed != 0));
    try check(@atomicRmw(bool, &observer_ready, .Xchg, false, .acq_rel) == (seed != 0));
    try check(@cmpxchgStrong(bool, &observer_ready, false, true, .acq_rel, .acquire) == null);
    try check(@cmpxchgStrong(bool, &observer_ready, false, true, .acq_rel, .acquire).? == true);

    @atomicStore(Phase, &observer_phase, .running, .release);
    try check(@cmpxchgStrong(Phase, &observer_phase, .idle, .done, .acq_rel, .acquire).? == .running);
    try check(@cmpxchgStrong(Phase, &observer_phase, .running, .done, .acq_rel, .acquire) == null);
    try check(@atomicLoad(Phase, &observer_phase, .acquire) == .done);
}

noinline fn probeWideAggregates(seed: u64) !void {
    const text = "wire"[0..@intCast(2 + seed % 3)];
    const index: usize = @intCast(seed);
    try check(shapeSum(.{ .name = text, .position = index, .kind = @truncate(seed), .typmod = -1 }) ==
        text.len + 2 * seed + 0xffffffff + 10 + 1);
    try check(shapeSum(.{
        .name = text,
        .position = index + 1,
        .kind = 7,
        .typmod = 4,
        .domain = @truncate(seed),
        .not_null = seed & 1 == 0,
        .identity = 'a',
        .seq_index = index,
        .collation_oid = 100,
        .updatable = false,
        .catalog_collation = true,
    }) == text.len + (seed + 1) + 7 + 4 + 100 + 10 + (seed & 0xff) + 3 * seed + @intFromBool(seed & 1 == 0) + 1 + 'a');
    var list_expected: u64 = 0;
    for ([_]u8{ 8, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28 }, 1..) |item, weight| list_expected += item * weight;
    try check(probeListSum(@truncate(seed)) == list_expected + 28 * (seed & 0xff));
}

noinline fn probe(seed: u64) !void {
    try probeAtomics(seed);
    try probeAggregateLayouts(seed);
    try probeComptimeNames();
    try probeForwardedTokens();
    try probeTupleArguments(seed);
    try probeStackArguments(seed);
    try probeWideMinMax(seed);
    try probeAtomicRmw(seed);
    try probePointerAtomics(seed);
    try probeWideAggregates(seed);
    reader_input[0] = if (seed & 1 == 0) 'S' else 'P';
    reader_input[1] = 0;
    try check(try readKind(&reader_input) == @as(u8, if (seed & 1 == 0) 1 else 2));
    const cell = try make(seed);
    const text = readText(cell);
    try check(text.len == seed and text.bytes[0] == 'x' and text.bytes[127] == @as(u8, @truncate(seed)));
    const both = try pair(@intCast(seed));
    try check(both.first.len == seed and both.second.len == seed + 1);
    try check(both.first.bytes[127] == 19 and both.second.bytes[0] == 27);
    const float_seed: f64 = @floatFromInt(seed);
    const floats = extractFloats(embedFloats(float_seed, seed));
    try check(floats.first == float_seed and floats.second == float_seed + 1 and floats.third == float_seed + 2);
    const outer_floats = extractFloatOuter(float_seed);
    try check(outer_floats.first == float_seed and outer_floats.second == float_seed + 1 and outer_floats.third == float_seed + 2);
    try check(!optionalPresent(&optional));
    optional = text;
    try check(optionalPresent(&optional));
    try check(optional.?.bytes[127] == @as(u8, @truncate(seed)));
    optional = null;
    try check(!optionalPresent(&optional));
    const bit: u1 = @truncate(seed);
    const boolean: bool = @bitCast(bit);
    try check(boolean == (bit == 1));
    const signed: i1 = @bitCast(bit);
    const signed_boolean: bool = @bitCast(signed);
    try check(@intFromBool(signed_boolean) == @as(u8, bit));
    if (make(0)) |_| return error.MissingError else |err| try check(err == error.NoValue);
    if (pair(0)) |_| return error.MissingError else |err| try check(err == error.NoValue);
}
pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const count = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..count) |i| bytes[i] = 0;
    for ([_]u64{ 1, 2, 123, 128 }) |seed| probe(seed) catch {
        write("SB0-DATABASE-CODEGEN-FAIL\n");
        park();
    };
    write("SB0-DATABASE-CODEGEN-PASS\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
