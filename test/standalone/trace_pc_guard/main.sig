const std = @import("std");

extern fn part(x: u32) u32;

var calls_of_init: u32 = 0;
var numbered: u32 = 0;
var without_number: u32 = 0;
var trail: u32 = 0;
var reached: u32 = 0;

export fn __sanitizer_cov_trace_pc_guard_init(start: [*]u32, stop: [*]u32) void {
    @disableInstrumentation();
    calls_of_init += 1;
    var p = start;
    while (@intFromPtr(p) < @intFromPtr(stop)) : (p += 1) {
        numbered += 1;
        p[0] = numbered;
    }
}
export fn __sanitizer_cov_trace_pc_guard(guard: *u32) void {
    @disableInstrumentation();
    // The start of a program without libc comes before the lists get their numbers.
    if (guard.* == 0 and calls_of_init == 2) without_number += 1;
    trail = trail *% 31 +% guard.*;
    reached +%= 1;
}

noinline fn choose(x: u32) u32 {
    return if (x > 10) x * 7 else x ^ 5;
}

fn trailOf(f: *const fn (u32) callconv(.c) u32, x: u32) u32 {
    @disableInstrumentation();
    trail = 0;
    _ = f(x);
    return trail;
}
fn chosen(x: u32) callconv(.c) u32 {
    @disableInstrumentation();
    return choose(x);
}
fn parted(x: u32) callconv(.c) u32 {
    @disableInstrumentation();
    return part(x);
}

pub fn main() !void {
    var ten: u32 = 10;
    _ = &ten;
    // One list from this file and one from the object.
    if (calls_of_init != 2) return error.Lists;
    if (reached == 0 or without_number != 0) return error.Numbers;
    // Each side of a branch has numbers of its own, always the same ones.
    for ([_]*const fn (u32) callconv(.c) u32{ &chosen, &parted }) |f| {
        const small = trailOf(f, ten);
        const large = trailOf(f, ten + 1);
        if (small == large or small == 0 or large == 0) return error.Sides;
        if (small != trailOf(f, 0) or large != trailOf(f, ten + 90)) return error.Sides;
    }
}
