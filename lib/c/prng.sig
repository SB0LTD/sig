//! random() and its state functions: the lagged Fibonacci generator of the original BSD
//! implementation, except for the seeding, which was broken in the original.

const std = @import("std");
const builtin = @import("builtin");
const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&random, "random");
        symbol(&srandom, "srandom");
        symbol(&initstate, "initstate");
        symbol(&setstate, "setstate");

        // fork() takes this lock. It has a weak null pointer of this name for programs without
        // random(), which has to lose against this one.
        @export(&lock_pointer, .{ .name = "__random_lockptr", .linkage = .strong, .visibility = .hidden });
    }
}

extern "c" fn __lock(*c_int) void;
extern "c" fn __unlock(*c_int) void;

var lock: c_int = 0;
const lock_pointer: *c_int = &lock;

/// The first word of a state is where its generator stands, see `saveState`.
var initial_state = [32]u32{
    0x00000000, 0x5851f42d, 0xc0b18ccf, 0xcbb5f646,
    0xc7033129, 0x30705b04, 0x20fd5db4, 0x9a8b7f78,
    0x502959d8, 0xab894868, 0x6c0356a7, 0x88cdb7ff,
    0xb477d43f, 0x70a3a52b, 0xa8e4baf1, 0xfd8341fc,
    0x8ae16fd9, 0x742d2f7a, 0x0d1f0796, 0x76035e09,
    0x40f7702c, 0x6fa72ca5, 0xaaa84157, 0x58a0df74,
    0xc74a0364, 0xae533cc4, 0x04185faf, 0x6de3b115,
    0x0cab8628, 0xf043bfa4, 0x398150e9, 0x37521657,
};

var state: [*]u32 = &initial_state;
/// How many words of the state after the first one are in use: 63, 31, 15, 7, or 0 for a plain
/// linear congruential generator.
var degree: u32 = 31;
var front: u32 = 3;
var back: u32 = 0;

fn saveState() [*]u32 {
    state[0] = (degree << 16) | (front << 8) | back;
    return state;
}

fn loadState(new: [*]u32) void {
    state = new;
    degree = new[0] >> 16;
    front = (new[0] >> 8) & 0xff;
    back = new[0] & 0xff;
}

fn seedState(seed: c_uint) void {
    const words = state + 1;
    if (degree == 0) {
        words[0] = seed;
        return;
    }
    front = if (degree == 31 or degree == 7) 3 else 1;
    back = 0;
    var s: u64 = seed;
    for (words[0..degree]) |*word| {
        s = 6364136223846793005 *% s +% 1;
        word.* = @truncate(s >> 32);
    }
    // Make sure that there is at least one odd number.
    words[0] |= 1;
}

fn srandom(seed: c_uint) callconv(.c) void {
    __lock(&lock);
    defer __unlock(&lock);
    seedState(seed);
}

fn initstate(seed: c_uint, buffer: [*]c_char, size: usize) callconv(.c) ?[*]c_char {
    if (size < 8) return null;
    __lock(&lock);
    defer __unlock(&lock);
    const old = saveState();
    degree = if (size < 32) 0 else if (size < 64) 7 else if (size < 128) 15 else if (size < 256) 31 else 63;
    state = @ptrCast(@alignCast(buffer));
    seedState(seed);
    _ = saveState();
    return @ptrCast(old);
}

fn setstate(buffer: [*]c_char) callconv(.c) ?[*]c_char {
    __lock(&lock);
    defer __unlock(&lock);
    const old = saveState();
    loadState(@ptrCast(@alignCast(buffer)));
    return @ptrCast(old);
}

fn random() callconv(.c) c_long {
    __lock(&lock);
    defer __unlock(&lock);
    return next();
}

fn next() u31 {
    const words = state + 1;
    if (degree == 0) {
        words[0] = (1103515245 *% words[0] +% 12345) & 0x7fffffff;
        return @intCast(words[0]);
    }
    words[front] +%= words[back];
    const result: u31 = @intCast(words[front] >> 1);
    front += 1;
    if (front == degree) front = 0;
    back += 1;
    if (back == degree) back = 0;
    return result;
}

test "the first numbers and a state switch" {
    // Without srandom(): the first sum is words[3] + words[0].
    try std.testing.expectEqual(@as(u31, @intCast((0xc7033129 +% @as(u32, 0x5851f42d)) >> 1)), next());

    const default = saveState();
    var small: [8]u32 = undefined;
    degree = 0;
    state = &small;
    seedState(1);
    _ = saveState();
    try std.testing.expectEqual(1103527590, next());
    try std.testing.expectEqual(2524885223 & 0x7fffffff, next());

    loadState(default);
    try std.testing.expectEqual(31, degree);
    try std.testing.expectEqual(4, front);
    try std.testing.expectEqual(1, back);
}
