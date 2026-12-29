//! What a program needs from its system, built without LLVM (ci/test-arm64-systems.sh).
const std = @import("std");
const expectEqual = std.testing.expectEqual;

threadlocal var set: u64 = 7;
threadlocal var aligned: [100]u8 align(64) = @splat(3);
threadlocal var zeroed: u32 = 0;
var total: std.atomic.Value(u64) = .init(0);

fn add(i: u64) void {
    set += i;
    zeroed += 1;
    aligned[99] += 1;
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
test "large stack frames" {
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
