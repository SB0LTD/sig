//! What the code generator for AVR calls for arithmetic. Most of these have the names, arguments
//! and results that avr-gcc's documentation of its C ABI gives them; the rest of a division comes
//! in registers, not through a pointer. They use the registers any function may use, and no other.
//!
//!   __mulqi3                    r24 = r24 * r22
//!   __mulhi3                    r25:r24 = r25:r24 * r23:r22
//!   __mulsi3                    r25...r22 = r25...r22 * r21...r18
//!   __muldi3                    r25...r18 = r25...r18 * r17...r10
//!   __sig_umulh64, _smulh64     the upper half of that product
//!   __udivmodqi4, __divmodqi4   r24 = r24 / r22, r25 the rest
//!   __udivmodhi4, __divmodhi4   r23:r22 = r25:r24 / r23:r22, r25:r24 the rest
//!   __udivmodsi4, __divmodsi4   r21...r18 = r25...r22 / r21...r18, r25...r22 the rest
//!   __sig_flash_copy            r21:r20 bytes to r25:r24 from r23:r22 in the program memory

const builtin = @import("builtin");
const std = @import("std");
const print = std.fmt.comptimePrint;
const symbol = @import("../compiler_rt.sig").symbol;

const has_mul = builtin.cpu.has(.avr, .mul);
const call_name = if (builtin.cpu.has(.avr, .jmpcall)) "call" else "rcall";

comptime {
    symbol(&__mulqi3, "__mulqi3");
    symbol(&__mulhi3, "__mulhi3");
    symbol(&__mulsi3, "__mulsi3");
    symbol(&__muldi3, "__muldi3");
    symbol(&__sig_umulh64, "__sig_umulh64");
    symbol(&__sig_smulh64, "__sig_smulh64");
    symbol(&__udivmodqi4, "__udivmodqi4");
    symbol(&__divmodqi4, "__divmodqi4");
    symbol(&__udivmodhi4, "__udivmodhi4");
    symbol(&__divmodhi4, "__divmodhi4");
    symbol(&__udivmodsi4, "__udivmodsi4");
    symbol(&__divmodsi4, "__divmodsi4");
    symbol(&__sig_flash_copy, "__sig_flash_copy");
}

/// Registers of a number, the lowest byte first.
const Regs = []const u8;

/// `first a0,b0`, then `rest a1,b1` and so on.
fn both(comptime first: []const u8, comptime rest: []const u8, comptime a: Regs, comptime b: Regs) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var s: []const u8 = "";
        for (a, b, 0..) |x, y, i| s = s ++ print(" {s} r{d}, r{d}\n", .{ if (i == 0) first else rest, x, y });
        return s;
    }
}
fn each(comptime first: []const u8, comptime rest: []const u8, comptime a: Regs) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var s: []const u8 = "";
        for (a, 0..) |x, i| s = s ++ print(" {s} r{d}\n", .{ if (i == 0) first else rest, x });
        return s;
    }
}
fn reversed(comptime a: Regs) Regs {
    comptime {
        var s: Regs = &.{};
        for (a) |x| s = &[1]u8{x} ++ s;
        return s;
    }
}
/// Of registers from r16 on.
fn negate(comptime a: Regs) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var s: []const u8 = "";
        for (a[1..]) |x| s = s ++ print(" com r{d}\n", .{x});
        s = s ++ print(" neg r{d}\n", .{a[0]});
        for (a[1..]) |x| s = s ++ print(" sbci r{d}, 0xff\n", .{x});
        return s;
    }
}

fn __mulqi3() callconv(.naked) void {
    asm volatile (
        \\ mov r0, r24
        \\ clr r24
        \\1:
        \\ sbrc r22, 0
        \\ add r24, r0
        \\ lsl r0
        \\ lsr r22
        \\ brne 1b
        \\ ret
    );
}

fn __mulhi3() callconv(.naked) void {
    asm volatile (if (has_mul)
            \\ mov r20, r24
            \\ mov r21, r25
            \\ mul r20, r22
            \\ mov r24, r0
            \\ mov r25, r1
            \\ mul r20, r23
            \\ add r25, r0
            \\ mul r21, r22
            \\ add r25, r0
            \\ clr r1
            \\ ret
        else
            \\ mov r20, r24
            \\ mov r21, r25
            \\ clr r24
            \\ clr r25
            \\1:
            \\ lsr r23
            \\ ror r22
            \\ brcc 2f
            \\ add r24, r20
            \\ adc r25, r21
            \\2:
            \\ lsl r20
            \\ rol r21
            \\ mov r0, r22
            \\ or r0, r23
            \\ brne 1b
            \\ ret
    );
}

fn __mulsi3() callconv(.naked) void {
    const a: Regs = &.{ 22, 23, 24, 25 };
    const b: Regs = &.{ 18, 19, 20, 21 };
    const r: Regs = &.{ 26, 27, 30, 31 };
    asm volatile ((if (has_mul)
        \\ mul r22, r18
        \\ mov r26, r0
        \\ mov r27, r1
        \\ mul r23, r19
        \\ mov r30, r0
        \\ mov r31, r1
        \\ mul r22, r20
        \\ add r30, r0
        \\ adc r31, r1
        \\ mul r24, r18
        \\ add r30, r0
        \\ adc r31, r1
        \\ mul r22, r19
        \\ add r27, r0
        \\ adc r30, r1
        \\ clr r1
        \\ adc r31, r1
        \\ mul r23, r18
        \\ add r27, r0
        \\ adc r30, r1
        \\ clr r1
        \\ adc r31, r1
        \\ mul r22, r21
        \\ add r31, r0
        \\ mul r23, r20
        \\ add r31, r0
        \\ mul r24, r19
        \\ add r31, r0
        \\ mul r25, r18
        \\ add r31, r0
        \\ clr r1
        \\
    else
        each("clr", "clr", r) ++ "1:\n" ++
            each("lsr", "ror", reversed(b)) ++ " brcc 2f\n" ++
            both("add", "adc", r, a) ++ "2:\n" ++
            each("lsl", "rol", a) ++
            \\ mov r0, r18
            \\ or r0, r19
            \\ or r0, r20
            \\ or r0, r21
            \\ brne 1b
            \\
        ) ++ both("mov", "mov", a, r) ++ " ret");
}

/// The arguments and the result of the products of 64 bits, and the four more registers that a sum
/// takes without `mul`.
const a64: Regs = &.{ 18, 19, 20, 21, 22, 23, 24, 25 };
const b64: Regs = &.{ 10, 11, 12, 13, 14, 15, 16, 17 };
const r64: Regs = &.{ 26, 27, 30, 31, 6, 7, 8, 9 };
const more: Regs = &.{ 6, 7, 8, 9 };

/// With `mul`: byte after byte of the result, the sum of the products for it in r26, r27 and r30.
/// The bytes go to the stack until the arguments are no longer needed.
fn product(comptime from: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(2_000_000);
        var s: []const u8 = " clr r26\n clr r27\n clr r30\n clr r31\n";
        for (0..from + 8) |k| {
            for (0..8) |i| {
                if (i > k or k - i > 7) continue;
                s = s ++ print(" mul r{d}, r{d}\n add r26, r0\n adc r27, r1\n adc r30, r31\n", .{ a64[i], b64[k - i] });
            }
            if (k >= from) s = s ++ " push r26\n";
            s = s ++ " mov r26, r27\n mov r27, r30\n clr r30\n";
        }
        return s ++ " clr r1\n" ++ each("pop", "pop", reversed(a64));
    }
}
/// r0 = 64; no `ldi` for this register, and T is free.
const count64 = " clr r0\n set\n bld r0, 6\n";

fn __muldi3() callconv(.naked) void {
    // Without `mul` the bits of the second factor, the highest first, go around once.
    asm volatile ((if (has_mul)
            product(0)
        else
            each("push", "push", more) ++ each("clr", "clr", r64) ++ count64 ++ "1:\n" ++
                each("lsl", "rol", r64) ++ " bst r17, 7\n" ++
                each("lsl", "rol", b64) ++ " bld r10, 0\n brcc 2f\n" ++
                both("add", "adc", r64, a64) ++ "2:\n dec r0\n brne 1b\n" ++
                both("mov", "mov", a64, r64) ++ each("pop", "pop", reversed(more))) ++ " ret");
}

fn __sig_umulh64() callconv(.naked) void {
    // Without `mul` the lowest first; what leaves the sum at the end is the lower half.
    asm volatile ((if (has_mul)
            product(8)
        else
            each("push", "push", more) ++ each("clr", "clr", r64) ++ count64 ++ "1:\n bst r10, 0\n" ++
                each("lsr", "ror", reversed(b64)) ++ " bld r17, 7\n brcc 2f\n" ++
                both("add", "adc", r64, a64) ++ "2:\n" ++
                each("ror", "ror", reversed(r64)) ++ " dec r0\n brne 1b\n" ++
                both("mov", "mov", a64, r64) ++ each("pop", "pop", reversed(more))) ++ " ret");
}

fn __sig_smulh64() callconv(.naked) void {
    // A negative factor counts 2^64 too much as an unsigned one: the other factor leaves the upper
    // half. r26 is a mask of the sign; neither `mov`, `and` nor `pop` changes the carry.
    const code = comptime code: {
        @setEvalBranchQuota(200_000);
        var s: []const u8 = each("push", "push", reversed(a64)) ++ " " ++ call_name ++
            " __sig_umulh64\n clr r26\n sbrc r17, 7\n com r26\n";
        for (a64, 0..) |x, i| s = s ++ print(" pop r27\n mov r0, r27\n and r0, r26\n {s} r{d}, r0\n", .{ if (i == 0) "sub" else "sbc", x });
        s = s ++ " clr r26\n sbrc r27, 7\n com r26\n";
        for (a64, b64, 0..) |x, y, i| s = s ++ print(" mov r0, r{d}\n and r0, r26\n {s} r{d}, r0\n", .{ y, if (i == 0) "sub" else "sbc", x });
        break :code s ++ " ret";
    };
    asm volatile (code);
}

/// n / d: the bits of n, the highest first, move into the rest; those of the quotient follow.
fn divide(comptime n: Regs, comptime d: Regs, comptime rest: Regs) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        return each("clr", "clr", rest) ++ print(" ldi r{d}, {d}\n mov r0, r{d}\n", .{ rest[0], 8 * n.len, rest[0] }) ++
            print(" clr r{d}\n1:\n", .{rest[0]}) ++
            each("lsl", "rol", n) ++ each("rol", "rol", rest) ++
            // A bit more than the registers have: certainly not less.
            " brcs 2f\n" ++ both("cp", "cpc", rest, d) ++ " brcs 3f\n2:\n" ++
            both("sub", "sbc", rest, d) ++ print(" inc r{d}\n3:\n dec r0\n brne 1b\n", .{n[0]});
    }
}
/// The same for signed numbers with the function `name`: the quotient is negative if the signs
/// differ, and the rest has the sign of n. Those are on the stack during the call.
fn signed(comptime name: []const u8, comptime n: Regs, comptime d: Regs, comptime quotient: Regs, comptime rest: Regs) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        const n_top = n[n.len - 1];
        const d_top = d[d.len - 1];
        return print(" push r{d}\n mov r0, r{d}\n eor r0, r{d}\n push r0\n", .{ n_top, n_top, d_top }) ++
            print(" tst r{d}\n brpl 1f\n", .{n_top}) ++ negate(n) ++
            print("1:\n tst r{d}\n brpl 2f\n", .{d_top}) ++ negate(d) ++
            "2:\n " ++ call_name ++ " " ++ name ++ "\n pop r0\n tst r0\n brpl 3f\n" ++ negate(quotient) ++
            "3:\n pop r0\n tst r0\n brpl 4f\n" ++ negate(rest) ++ "4:\n ret";
    }
}

fn __udivmodqi4() callconv(.naked) void {
    asm volatile (divide(&.{24}, &.{22}, &.{25}) ++ " ret");
}
fn __divmodqi4() callconv(.naked) void {
    asm volatile (signed("__udivmodqi4", &.{24}, &.{22}, &.{24}, &.{25}));
}

fn __udivmodhi4() callconv(.naked) void {
    asm volatile (divide(&.{ 24, 25 }, &.{ 22, 23 }, &.{ 26, 27 }) ++
            both("mov", "mov", &.{ 22, 23, 24, 25 }, &.{ 24, 25, 26, 27 }) ++ " ret");
}
fn __divmodhi4() callconv(.naked) void {
    asm volatile (signed("__udivmodhi4", &.{ 24, 25 }, &.{ 22, 23 }, &.{ 22, 23 }, &.{ 24, 25 }));
}

fn __udivmodsi4() callconv(.naked) void {
    asm volatile (divide(&.{ 22, 23, 24, 25 }, &.{ 18, 19, 20, 21 }, &.{ 26, 27, 30, 31 }) ++
            both("mov", "mov", &.{ 18, 19, 20, 21, 22, 23, 24, 25 }, &.{ 22, 23, 24, 25, 26, 27, 30, 31 }) ++ " ret");
}
fn __divmodsi4() callconv(.naked) void {
    asm volatile (signed("__udivmodsi4", &.{ 22, 23, 24, 25 }, &.{ 18, 19, 20, 21 }, &.{ 18, 19, 20, 21 }, &.{ 22, 23, 24, 25 }));
}

fn __sig_flash_copy() callconv(.naked) void {
    asm volatile (
        \\ mov r26, r24
        \\ mov r27, r25
        \\ mov r30, r22
        \\ mov r31, r23
        \\1:
        \\ cp r20, r1
        \\ cpc r21, r1
        \\ breq 2f
        \\
    ++ (if (builtin.cpu.has(.avr, .lpmx)) " lpm r0, Z+\n" else " lpm\n adiw r30, 1\n") ++
        \\ st X+, r0
        \\ subi r20, 1
        \\ sbci r21, 0
        \\ rjmp 1b
        \\2:
        \\ ret
    );
}
