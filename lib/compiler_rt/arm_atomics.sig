//! The functions for atomic operations of 64 bits on 32-bit ARM, with `ldrexd` and `strexd`:
//! ARMv6K, ARMv7-A and -R, and ARMv8. They need no locks, so they agree with what other compilers
//! put into the program, and with other programs that share the memory. Cortex-M has no such
//! instructions.
//!
//! The arguments are those of the procedure call standard: the pointer in r0, the value in r2 and
//! r3, the order (which counts as the strongest one) on the stack.

const builtin = @import("builtin");
const cpu = builtin.cpu;

/// Thumb needs ARMv7 for them.
pub const have = cpu.arch.isArm() and !cpu.has(.arm, .mclass) and
    cpu.has(.arm, if (cpu.arch.isThumb()) .v7 else .v6k);

/// It changes ip.
const barrier = if (cpu.has(.arm, .v7))
    "dmb ish\n"
else
    "mov ip, #0\nmcr p15, 0, ip, c7, c10, 5\n";
const big = cpu.arch.endian() == .big;

// A pair holds the word with the smaller address in its first register.
const old_lo = if (big) "r5" else "r4";
const old_hi = if (big) "r4" else "r5";
const val_lo = if (big) "r3" else "r2";
const val_hi = if (big) "r2" else "r3";
const new_lo = if (big) "r7" else "r6";
const new_hi = if (big) "r6" else "r7";

pub fn load() callconv(.naked) void {
    asm volatile ("ldrexd r0, r1, [r0]\n" ++ barrier ++ "bx lr");
}

pub fn store() callconv(.naked) void {
    asm volatile ("push {r4, r5}\n" ++ barrier ++
            \\1:
            \\ ldrexd r4, r5, [r0]
            \\ strexd ip, r2, r3, [r0]
            \\ cmp ip, #0
            \\ bne 1b
            \\
        ++ barrier ++
            \\ pop {r4, r5}
            \\ bx lr
    );
}

/// __atomic_compare_exchange_8(ptr, expected, desired, success, failure)
pub fn compareExchange() callconv(.naked) void {
    asm volatile ("push {r4, r5, r6, r7}\n" ++ barrier ++
            \\ ldrd r6, r7, [r1]
            \\1:
            \\ ldrexd r4, r5, [r0]
            \\ cmp r4, r6
            \\ it eq
            \\ cmpeq r5, r7
            \\ bne 2f
            \\ strexd ip, r2, r3, [r0]
            \\ cmp ip, #0
            \\ bne 1b
            \\
        ++ barrier ++
            \\ mov r0, #1
            \\ pop {r4, r5, r6, r7}
            \\ bx lr
            \\2:
            \\ strd r4, r5, [r1]
            \\
        ++ barrier ++
            \\ mov r0, #0
            \\ pop {r4, r5, r6, r7}
            \\ bx lr
    );
}

pub const Update = enum { exchange, add, sub, @"and", @"or", xor, nand, umax, umin };

/// The value before comes back in r0 and r1.
pub fn update(comptime how: Update) *const fn () callconv(.naked) void {
    const words = struct {
        fn both(comptime name: []const u8) []const u8 {
            return name ++ " r6, r4, r2\n" ++ name ++ " r7, r5, r3\n";
        }
        /// Takes the value instead of what is there, if the comparison says so.
        fn choose(comptime cc: []const u8) []const u8 {
            return "mov r6, r4\nmov r7, r5\n" ++
                "cmp " ++ old_lo ++ ", " ++ val_lo ++ "\n" ++
                "sbcs ip, " ++ old_hi ++ ", " ++ val_hi ++ "\n" ++
                "itt " ++ cc ++ "\nmov" ++ cc ++ " r6, r2\nmov" ++ cc ++ " r7, r3\n";
        }
    };
    const change = comptime switch (how) {
        .exchange => "mov r6, r2\nmov r7, r3\n",
        .add => "adds " ++ new_lo ++ ", " ++ old_lo ++ ", " ++ val_lo ++ "\n" ++
            "adc " ++ new_hi ++ ", " ++ old_hi ++ ", " ++ val_hi ++ "\n",
        .sub => "subs " ++ new_lo ++ ", " ++ old_lo ++ ", " ++ val_lo ++ "\n" ++
            "sbc " ++ new_hi ++ ", " ++ old_hi ++ ", " ++ val_hi ++ "\n",
        .@"and" => words.both("and"),
        .@"or" => words.both("orr"),
        .xor => words.both("eor"),
        .nand => words.both("and") ++ "mvn r6, r6\nmvn r7, r7\n",
        // Without a borrow the old one is not smaller.
        .umax => words.choose("lo"),
        .umin => words.choose("hs"),
    };
    return &struct {
        fn f() callconv(.naked) void {
            asm volatile ("push {r4, r5, r6, r7}\n" ++ barrier ++
                    "1:\nldrexd r4, r5, [r0]\n" ++ change ++
                    \\ strexd ip, r6, r7, [r0]
                    \\ cmp ip, #0
                    \\ bne 1b
                    \\
                ++ barrier ++
                    \\ mov r0, r4
                    \\ mov r1, r5
                    \\ pop {r4, r5, r6, r7}
                    \\ bx lr
            );
        }
    }.f;
}

test "atomic operations of 64 bits" {
    if (comptime !have) return error.SkipZigTest;
    const expectEqual = @import("std").testing.expectEqual;
    const Op = *const fn (*u64, u64, i32) callconv(.c) u64;
    const Load = *const fn (*u64, i32) callconv(.c) u64;
    const Store = *const fn (*u64, u64, i32) callconv(.c) void;
    const Cas = *const fn (*u64, *u64, u64, i32, i32) callconv(.c) i32;
    const a: u64 = 0x8000_0001_ffff_fff0;
    const b: u64 = 0x7fff_ffff_0000_0011;
    var x: u64 = 0;
    @as(Store, @ptrCast(&store))(&x, a, 5);
    try expectEqual(a, x);
    try expectEqual(a, @as(Load, @ptrCast(&load))(&x, 5));
    inline for (.{
        .{ Update.exchange, b },
        .{ Update.add, a +% b },
        .{ Update.sub, a -% b },
        .{ Update.@"and", a & b },
        .{ Update.@"or", a | b },
        .{ Update.xor, a ^ b },
        .{ Update.nand, ~(a & b) },
        .{ Update.umax, a },
        .{ Update.umin, b },
    }) |t| {
        x = a;
        try expectEqual(a, @as(Op, @ptrCast(update(t[0])))(&x, b, 5));
        try expectEqual(@as(u64, t[1]), x);
        // The other way around, for the comparisons.
        x = b;
        try expectEqual(b, @as(Op, @ptrCast(update(t[0])))(&x, a, 5));
        if (t[0] == .umax or t[0] == .umin) try expectEqual(@as(u64, t[1]), x);
    }
    const cas: Cas = @ptrCast(&compareExchange);
    x = a;
    var expected = b;
    try expectEqual(@as(i32, 0), cas(&x, &expected, 7, 5, 5));
    try expectEqual(a, expected);
    try expectEqual(a, x);
    try expectEqual(@as(i32, 1), cas(&x, &expected, 7, 5, 5));
    try expectEqual(@as(u64, 7), x);
}
