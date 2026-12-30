//! A dynamic library for WebAssembly; load.mjs loads it.
const std = @import("std");

extern var outside: i32;
extern fn twice(x: i32) i32;

export var counter: i32 = 5;
export const to_counter: *i32 = &counter;
const functions = [_]*const fn (i32) callconv(.c) i32{ &half, &twice };
var picked: *const fn (i32) callconv(.c) i32 = &half;

fn half(x: i32) callconv(.c) i32 {
    return @divTrunc(x, 2);
}

const Color = enum(u8) { red, green, blue };
var color: Color = .green;

/// Data, addresses in data, data of another module.
export fn sum() i32 {
    to_counter.* += 1;
    return counter + outside;
}
export fn call(which: u32, x: i32) i32 {
    return functions[which % 2](x);
}
export fn callPicked(x: i32) i32 {
    return @as(*volatile @TypeOf(picked), &picked).*(x);
}
export fn callBack(f: *const fn (i32) callconv(.c) i32, x: i32) i32 {
    return f(x) + 1;
}
/// The length of the name, and its bytes in `into`.
export fn name(into: [*]u8, index: u8) usize {
    @as(*volatile Color, &color).* = @fromBackingInt(@intCast(index));
    const text = @tagName(@as(*volatile Color, &color).*);
    @memcpy(into[0..text.len], text);
    return text.len;
}
