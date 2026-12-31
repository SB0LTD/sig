//! What `uses_library.sig` and `opens_library.sig` need, as a dynamic library, as an archive and as
//! an object file (ci/test-macho.sh).
const std = @import("std");

export fn addInts(a: i32, b: i32) i32 {
    calls += 1;
    return a + b;
}

export var calls: u32 = 0;

const numbers = [_]u32{ 10, 20, 30 };
/// Pointers in data, with different addends to one symbol.
export var pointers: [3]*const u32 = .{ &numbers[2], &numbers[0], &numbers[1] };

export threadlocal var per_thread: u32 = 17;
threadlocal var per_thread_pointer: *u32 = &calls;

export fn perThreadPointsToCalls() bool {
    return per_thread_pointer == &calls;
}

export fn setPerThread(value: u32) void {
    per_thread = value;
}

var initialized: u32 = 0;
fn initialize() callconv(.c) void {
    initialized += 1;
}
export const library_initializer: *const fn () callconv(.c) void linksection("__DATA,__mod_init_func,mod_init_funcs") = &initialize;

export fn timesInitialized() u32 {
    return initialized;
}

fn hidden() callconv(.c) u32 {
    return 99;
}
comptime {
    @export(&hidden, .{ .name = "hiddenFunction", .visibility = .hidden });
}
export fn callHidden() u32 {
    return hidden();
}

/// The linker makes it: the start of the program or library that has this code.
extern const __dso_handle: u32;
export fn imageStart() *const u32 {
    return &__dso_handle;
}

fn weak() callconv(.c) u32 {
    return 3;
}
comptime {
    @export(&weak, .{ .name = "weakFunction", .linkage = .weak });
}
