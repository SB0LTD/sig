//! Atomic operations of 1, 2 and 4 bytes for ARM processors without instructions for them, under
//! the names that GCC and LLVM know: `__sync_lock_test_and_set_N`, `__sync_fetch_and_add_N` and
//! `__sync_val_compare_and_swap_N`. The compiler calls them, and makes the others of these.
//!
//! - ARMv6-M (Cortex-M0, M0+ and M1) has no exclusive loads and stores. Interrupts are disabled
//!   for a few instructions. That is enough when there is one processor, and the program is
//!   privileged; where it is not (two cores in one chip, say), the program has functions of these
//!   names itself: those here are weak.
//! - ARMv6 without the extension K has them for words only: the bytes around are written back as
//!   they were.

const std = @import("std");
const builtin = @import("builtin");
const cpu = builtin.cpu;
const symbol = @import("../compiler_rt.sig").symbol;

/// Nothing but interrupts gets in between here.
pub const interrupts = cpu.arch.isArm() and cpu.has(.arm, .v6m) and !cpu.has(.arm, .v8m) and !cpu.has(.arm, .v7);
/// Only words can be changed.
const words = cpu.arch.isArm() and !cpu.arch.isThumb() and !cpu.has(.arm, .mclass) and
    cpu.has(.arm, .v6) and !cpu.has(.arm, .v6k) and !cpu.has(.arm, .v7);

pub fn exportAll() void {
    if (!interrupts and !words) return;
    inline for (.{ u8, u16, u32 }) |T| {
        // Those of words are instructions.
        if (words and T == u32) continue;
        const F = if (interrupts) Short(T) else Within(T);
        const size = std.fmt.comptimePrint("{d}", .{@sizeOf(T)});
        symbol(&F.swap, "__sync_lock_test_and_set_" ++ size);
        symbol(&F.fetchAdd, "__sync_fetch_and_add_" ++ size);
        symbol(&F.compareSwap, "__sync_val_compare_and_swap_" ++ size);
    }
}

/// Interrupts wait from now on. What `restore` wants.
pub inline fn disable() u32 {
    return asm volatile (
        \\ mrs %[before], primask
        \\ cpsid i
        : [before] "=r" (-> u32),
        :
        : .{ .memory = true });
}
pub inline fn restore(before: u32) void {
    asm volatile ("msr primask, %[before]"
        :
        : [before] "r" (before),
        : .{ .memory = true });
}

/// ARMv6-M. The address is in r0, values are in r1 and r2, the one before comes back in r0.
fn Short(comptime T: type) type {
    const kind = switch (T) {
        u8 => "b",
        u16 => "h",
        else => "",
    };
    const extend = if (T == u32) "" else "uxt" ++ kind ++ " r1, r1\n";
    return struct {
        fn swap() callconv(.naked) void {
            asm volatile ("mrs r3, primask\n" ++
                    "cpsid i\n" ++
                    "ldr" ++ kind ++ " r2, [r0]\n" ++
                    "str" ++ kind ++ " r1, [r0]\n" ++
                    "msr primask, r3\n" ++
                    "mov r0, r2\n" ++
                    "bx lr");
        }
        fn fetchAdd() callconv(.naked) void {
            asm volatile ("mrs r3, primask\n" ++
                    "cpsid i\n" ++
                    "ldr" ++ kind ++ " r2, [r0]\n" ++
                    "adds r1, r1, r2\n" ++
                    "str" ++ kind ++ " r1, [r0]\n" ++
                    "msr primask, r3\n" ++
                    "mov r0, r2\n" ++
                    "bx lr");
        }
        /// (address, expected, new)
        fn compareSwap() callconv(.naked) void {
            asm volatile (extend ++
                    "mrs r3, primask\n" ++
                    "mov ip, r3\n" ++
                    "cpsid i\n" ++
                    "ldr" ++ kind ++ " r3, [r0]\n" ++
                    "cmp r3, r1\n" ++
                    "bne 1f\n" ++
                    "str" ++ kind ++ " r2, [r0]\n" ++
                    "1:\n" ++
                    "mov r2, ip\n" ++
                    "msr primask, r2\n" ++
                    "mov r0, r3\n" ++
                    "bx lr");
        }
    };
}

/// ARMv6: in the word around.
fn Within(comptime T: type) type {
    return struct {
        const Place = struct {
            word: *u32,
            shift: u5,

            fn of(p: *T) Place {
                const at = @intFromPtr(p);
                const low: u5 = @intCast(8 * (at & 3));
                return .{
                    .word = @ptrFromInt(at & ~@as(usize, 3)),
                    .shift = if (cpu.arch.endian() == .little) low else (32 - @bitSizeOf(T)) - low,
                };
            }
            fn get(p: Place, all: u32) T {
                return @truncate(all >> p.shift);
            }
            fn with(p: Place, all: u32, x: T) u32 {
                return (all & ~(@as(u32, std.math.maxInt(T)) << p.shift)) | (@as(u32, x) << p.shift);
            }
        };
        fn swap(p: *T, x: T) callconv(.c) T {
            const place: Place = .of(p);
            var all = @atomicLoad(u32, place.word, .monotonic);
            while (@cmpxchgWeak(u32, place.word, all, place.with(all, x), .seq_cst, .seq_cst)) |now| all = now;
            return place.get(all);
        }
        fn fetchAdd(p: *T, x: T) callconv(.c) T {
            const place: Place = .of(p);
            var all = @atomicLoad(u32, place.word, .monotonic);
            while (@cmpxchgWeak(u32, place.word, all, place.with(all, place.get(all) +% x), .seq_cst, .seq_cst)) |now| all = now;
            return place.get(all);
        }
        fn compareSwap(p: *T, expected: T, x: T) callconv(.c) T {
            const place: Place = .of(p);
            var all = @atomicLoad(u32, place.word, .seq_cst);
            while (place.get(all) == expected) {
                all = @cmpxchgWeak(u32, place.word, all, place.with(all, x), .seq_cst, .seq_cst) orelse return expected;
            }
            return place.get(all);
        }
    };
}

fn check(comptime F: fn (comptime T: type) type) !void {
    const expectEqual = std.testing.expectEqual;
    inline for (.{ u8, u16 }) |T| {
        const Op = *const fn (*T, T) callconv(.c) T;
        const Cas = *const fn (*T, T, T) callconv(.c) T;
        const f = F(T);
        const swap: Op = @ptrCast(&f.swap);
        const add: Op = @ptrCast(&f.fetchAdd);
        const cas: Cas = @ptrCast(&f.compareSwap);
        const max = std.math.maxInt(T);
        var all: [8 / @sizeOf(T)]T align(4) = @splat(max - 1);
        for (0..all.len) |k| {
            try expectEqual(max - 1, swap(&all[k], 7));
            try expectEqual(7, add(&all[k], max));
            try expectEqual(6, cas(&all[k], 7, 9));
            try expectEqual(6, cas(&all[k], 6, max - 2));
            // What is next to it stays.
            for (all, 0..) |x, j| try expectEqual(@as(T, if (j <= k) max - 2 else max - 1), x);
        }
    }
}
test "atomic operations inside of a word" {
    // Everywhere: it needs no more than atomic operations on words.
    try check(Within);
}
test "atomic operations with interrupts disabled" {
    if (comptime !interrupts) return error.SkipZigTest;
    try check(Short);
}
