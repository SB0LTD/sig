//! What a program needs from the linker (ci/test-macho.sh). The exit code tells which part failed.
const std = @import("std");
const builtin = @import("builtin");

// Every kind of section.
var zeroed: [100 * 1024]u8 = @splat(0);
var zeroed_aligned: [3]u8 align(1024) = @splat(0);
var data: [3]u64 = .{ 1, 2, 3 };
const constants: [5]u16 = .{ 1, 2, 3, 4, 5 };
threadlocal var thread_data: [3]u8 = .{ 1, 2, 3 };
threadlocal var thread_aligned: u64 align(64) = 5;
threadlocal var thread_zeroed: [100]u8 = @splat(0);

// Pointers: in variables, in constants, with addends, to functions, and to other libraries.
var to_middle: *const u64 = &data[1];
var to_constant: *const u16 = &constants[4];
const constant_pointers: [3]*const u16 = .{ &constants[2], &constants[0], &constants[1] };
const functions: [2]*const fn (u32) u32 = .{ &twice, &square };
const text: []const []const u8 = &.{ "one", "two", "three" };

noinline fn twice(x: u32) u32 {
    return x * 2;
}
noinline fn square(x: u32) u32 {
    return x * x;
}

var own_section: u32 linksection("__DATA,__own") = 77;
var own_segment: u32 linksection("__OWN,__own") = 78;

extern "c" fn getpid() c_int;
const libc = struct {
    var get_pid: *const fn () callconv(.c) c_int = &getpid;
};

var constructed: u32 = 0;
fn construct() callconv(.c) void {
    constructed += 1;
}
export const program_initializer: *const fn () callconv(.c) void linksection("__DATA,__mod_init_func,mod_init_funcs") = &construct;

/// Every access size, since the offset within a page is scaled by it on ARM64.
var sizes: extern struct { a: u8 = 1, b: u16 = 2, c: u32 = 3, d: u64 = 4, e: u128 align(16) = 5, f: f32 = 6, g: f64 = 7 } = .{};

fn inThread(ok: *bool) void {
    ok.* = thread_data[2] == 3 and thread_aligned == 5 and @intFromPtr(&thread_aligned) % 64 == 0 and
        std.mem.allEqual(u8, &thread_zeroed, 0);
}

/// What the system's unwinder finds, which exceptions depend on: it does not follow frame pointers.
const unwinder = struct {
    const Context = opaque {};
    extern "c" fn _Unwind_Backtrace(callback: *const fn (*Context, ?*anyopaque) callconv(.c) c_int, argument: ?*anyopaque) c_int;
    extern "c" fn _Unwind_GetIP(context: *Context) usize;

    const Found = struct { level: [depth]bool = @splat(false), main: bool = false, count: u32 = 0 };
    const depth = 3;
    const max_function_size = 0x2000;

    fn visit(context: *Context, argument: ?*anyopaque) callconv(.c) c_int {
        const found: *Found = @ptrCast(@alignCast(argument.?));
        // Not `_Unwind_GetRegionStart`: neighbors that unwind alike share one entry of `__unwind_info`.
        // The address belongs to the last of these functions that starts before it.
        const address = _Unwind_GetIP(context);
        var nearest: ?usize = null;
        for (levels, 0..) |function, i| {
            const start = @intFromPtr(function);
            if (start >= address or address - start > max_function_size) continue;
            if (nearest == null or start > @intFromPtr(levels[nearest.?])) nearest = i;
        }
        if (nearest) |i| found.level[i] = true;
        found.count += 1;
        return 0;
    }

    const levels: [depth]*const fn (*Found, u64) u64 = .{ &first, &second, &third };

    // Frames with saved registers, with a large buffer, and with a stricter alignment.
    noinline fn first(found: *Found, x: u64) u64 {
        var values: [12]u64 = undefined;
        for (&values, 0..) |*value, i| value.* = x *% (i + 3);
        const result = second(found, x + 1);
        var sum = result;
        for (values) |value| sum +%= value;
        return sum;
    }
    noinline fn second(found: *Found, x: u64) u64 {
        var buffer: [20000]u8 = undefined;
        @memset(&buffer, @truncate(x));
        std.mem.doNotOptimizeAway(&buffer);
        return third(found, x + 1) + buffer[17];
    }
    noinline fn third(found: *Found, x: u64) u64 {
        var aligned: [4]u64 align(128) = @splat(x);
        std.mem.doNotOptimizeAway(&aligned);
        _ = _Unwind_Backtrace(&visit, found);
        return aligned[3];
    }
};

noinline fn traced(buffer: []usize) std.debug.StackTrace {
    const trace = std.debug.captureCurrentStackTrace(.{}, buffer);
    std.mem.doNotOptimizeAway(&trace);
    return trace;
}

pub fn main() !u8 {
    if (!std.mem.allEqual(u8, &zeroed, 0)) return 1;
    if (!std.mem.allEqual(u8, &zeroed_aligned, 0) or @intFromPtr(&zeroed_aligned) % 1024 != 0) return 2;
    if (data[0] != 1 or data[2] != 3 or to_middle.* != 2) return 3;
    if (to_constant.* != 5) return 4;
    if (constant_pointers[0].* != 3 or constant_pointers[1].* != 1 or constant_pointers[2].* != 2) return 5;
    var index: usize = 1;
    _ = &index;
    if (functions[index](7) != 49 or functions[index - 1](7) != 14) return 6;
    if (!std.mem.eql(u8, text[index + 1], "three")) return 7;
    if (own_section != 77 or own_segment != 78) return 8;
    if (libc.get_pid() != getpid() or getpid() == 0) return 9;
    if (constructed != 1) return 10;
    if (sizes.a != 1 or sizes.b != 2 or sizes.c != 3 or sizes.d != 4 or sizes.e != 5 or sizes.f != 6 or sizes.g != 7) return 11;
    sizes = .{ .a = 7, .b = 6, .c = 5, .d = 4, .e = 3, .f = 2, .g = 1 };
    if (sizes.a != 7 or sizes.b != 6 or sizes.c != 5 or sizes.d != 4 or sizes.e != 3 or sizes.f != 2 or sizes.g != 1) return 12;

    thread_data[2] = 9;
    thread_aligned = 9;
    thread_zeroed[99] = 9;
    var ok = false;
    const thread = try std.Thread.spawn(.{}, inThread, .{&ok});
    thread.join();
    if (!ok or thread_data[2] != 9) return 13;

    var found: unwinder.Found = .{};
    const sum = unwinder.first(&found, 1);
    if (sum != 3 + 2 + (3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 + 11 + 12 + 13 + 14)) return 14;
    if (!found.level[0] or !found.level[1] or !found.level[2] or found.count < 4) return 15;

    if (builtin.mode == .debug) {
        // Our own frames come with their file and line, from the debug symbol file.
        var addresses: [16]usize = undefined;
        const trace = traced(&addresses);
        if (trace.return_addresses.len < 2) return 20;
        var buffer: [16 * 1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var terminal: std.Io.Terminal = .{ .writer = &writer, .mode = .no_color, .style = .{} };
        std.debug.writeStackTrace(&trace, &terminal) catch {};
        if (std.mem.find(u8, writer.buffered(), "program.sig:") == null) {
            std.debug.print("{s}\n", .{writer.buffered()});
            return 21;
        }
        if (std.mem.find(u8, writer.buffered(), "in main") == null) return 22;
    }
    return 0;
}
