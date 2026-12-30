//! What a program needs from its system, built without LLVM (ci/test-arm64-systems.sh).
const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;

threadlocal var set: u64 = 7;
threadlocal var aligned: [100]u8 align(64) = @splat(3);
threadlocal var zeroed: u32 = 0;
threadlocal var pointer: *u32 = &pointed[1];
var pointed: [2]u32 = .{ 40, 50 };
var total: std.atomic.Value(u64) = .init(0);

fn add(i: u64) void {
    set += i;
    zeroed += 1;
    aligned[99] += 1;
    if (pointer != &pointed[1] or pointer.* != 50) set += 1000;
    pointer = &pointed[0];
    _ = total.fetchAdd(set * 1000 + zeroed * 10 + aligned[99], .seq_cst);
}

test "threads and their variables" {
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try .spawn(.{}, add, .{i});
    for (threads) |thread| thread.join();
    try expectEqual(34056, total.load(.seq_cst));
    try expectEqual(7, set);
    try expectEqual(3, aligned[99]);
    try expectEqual(0, @intFromPtr(&aligned) % 64);
    try expectEqual(&pointed[1], pointer);
}

const Wide = struct { x: u64 align(64) };
var wide: [3]Wide = .{ .{ .x = 1 }, .{ .x = 2 }, .{ .x = 3 } };
var byte: u8 = 4;
var wide_after_byte: Wide = .{ .x = 5 };
var to_first: *Wide = &wide[0];
var to_last: *Wide = &wide[2];
test "globals: alignment and pointers" {
    try expectEqual(4, byte);
    try expectEqual(0, @intFromPtr(&wide_after_byte) % 64);
    try expectEqual(0, @intFromPtr(&wide) % 64);
    try expectEqual(1, to_first.x);
    try expectEqual(3, to_last.x);
}

noinline fn deep(n: usize, x: u8) usize {
    var frame: [3 * 4096 + 100]u8 = undefined;
    @memset(&frame, x);
    std.mem.doNotOptimizeAway(&frame);
    return if (n == 0) frame[0] else frame[n] + deep(n - 1, x);
}
noinline fn far(x: u8) usize {
    var frame: [40 * 4096]u8 align(64) = undefined;
    frame[0] = x; // the far end of the frame first
    std.mem.doNotOptimizeAway(&frame);
    return frame[0] + @intFromPtr(&frame) % 64;
}
noinline fn fill(frame: []u8, x: u8) void {
    for (frame, 0..) |*b, i| b.* = x +% @as(u8, @truncate(i));
}
/// Without assembly, so that the optimizer compiles it.
noinline fn pages(comptime count: usize, x: u8) usize {
    var frame: [count * 4096 + 64]u8 = undefined;
    fill(&frame, x);
    var sum: usize = 0;
    for (0..count + 1) |i| sum += frame[i * 4096 + i];
    return sum;
}
test "large stack frames" {
    try expectEqual(2 * 5 + 1, pages(1, 5));
    try expectEqual(3 * 5 + 3, pages(2, 5));
    try expectEqual(9 * 5 + 36, pages(8, 5));
    try expectEqual(21 * 5 + 210, pages(20, 5));
    try expectEqual(9, far(9));
    try expectEqual(21 * 5, deep(20, 5));
}

test "allocation and sorting" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (0..1000) |i| try list.append(gpa, @intCast((i * i) % 997));
    std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
    try expectEqual(0, list.items[0]);
    try expectEqual(496, list.items[500]);
    try expectEqual(996, list.items[999]);
}

test "files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "written" });
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("written", try tmp.dir.readFile(io, "file", &buffer));
}

test "text" {
    var buffer: [64]u8 = undefined;
    var x: f64 = 3.14159265;
    var err: anyerror = error.Named;
    _ = .{ &x, &err };
    try std.testing.expectEqualStrings("3.141593 Named", try std.mem.print(&buffer, "{d:.6} {t}", .{ x, err }));
}

const Pair = extern struct { a: f64, b: f64 };
const Mixed = extern struct { count: i64, ratio: f64 };

/// Named arguments of every kind, then as many variable ones as `count` says, of types in turn.
fn variadic(scale: f64, count: c_int, pair: Pair, small: f32, ...) callconv(.c) f64 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    var sum: f64 = scale * 1000 + pair.a * 100 + pair.b * 10 + small;
    var i: c_int = 0;
    while (i < count) : (i += 1) sum += switch (@mod(i, 3)) {
        0 => @cVaArg(&ap, f64),
        1 => @floatFromInt(@cVaArg(&ap, c_int)),
        else => @floatFromInt(@cVaArg(&ap, *const i64).*),
    };
    return sum;
}

fn variadicMixed(first: c_int, ...) callconv(.c) i64 {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    const mixed = @cVaArg(&ap, Mixed);
    const last = @cVaArg(&ap, i64);
    return first + mixed.count * 10 + @as(i64, @trunc(mixed.ratio)) * 100 + last * 1000;
}

test "variadic functions" {
    var half: f64 = 0.5;
    var seven: c_int = 7;
    var big: i64 = 40;
    _ = .{ &half, &seven, &big };
    const pair: Pair = .{ .a = half * 4, .b = half * 6 };
    const base: f64 = 1000 * 0.5 + 200 + 30 + 1.5;
    try std.testing.expectEqual(base, variadic(half, 0, pair, 1.5));
    try std.testing.expectEqual(base + 0.5 + 7 + 40, variadic(half, 3, pair, 1.5, half, seven, &big));
    try std.testing.expectEqual(base + 3 * (0.5 + 7 + 40), variadic(half, 9, pair, 1.5, half, seven, &big, half, seven, &big, half, seven, &big));
    try std.testing.expectEqual(1 + 40 * 10 + 200 + 9000, variadicMixed(1, Mixed{ .count = big, .ratio = half * 4 }, @as(i64, 9)));
}

test "structs that start with an integer, passed to functions of C" {
    const S = struct {
        fn take(m: Mixed, x: f64) callconv(.c) f64 {
            return @as(f64, @floatFromInt(m.count)) + m.ratio * 10 + x * 100;
        }
    };
    var half: f64 = 0.5;
    _ = &half;
    const f: *const fn (Mixed, f64) callconv(.c) f64 = &S.take;
    try std.testing.expectEqual(3 + 5 + 200, f(.{ .count = 3, .ratio = half }, 2));
}

test "a variadic function of the system" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const ntdll = struct {
        extern "ntdll" fn _snprintf(buffer: [*]u8, len: usize, format: [*:0]const u8, ...) callconv(.c) c_int;
    };
    var buffer: [128]u8 = undefined;
    var seven: c_int = 7;
    _ = &seven;
    const len = ntdll._snprintf(&buffer, buffer.len, "%d %s %x %d %d %d %d %d", seven, @as([*:0]const u8, "text"), @as(c_int, 255), seven, seven, seven, seven, @as(c_int, 8));
    try std.testing.expectEqualStrings("7 text ff 7 7 7 7 8", buffer[0..@intCast(len)]);
}
