//! What C compilers call for atomic operations when they do not know whether the processor has
//! the instructions of LSE: `__aarch64_<operation><bytes>_<order>`. Objects of GCC and Clang from
//! elsewhere need them; Sig's own code does not. Exclusive loads and stores work on every
//! processor, and beside LSE's instructions on the same memory.
//!
//! The callers keep values in every register but the result, x15, x16, x17 and the flags, so the
//! whole function is assembly.
const std = @import("std");
const symbol = @import("../compiler_rt.sig").symbol;

const Op = enum { cas, swp, ldadd, ldclr, ldeor, ldset };
const Order = enum { relax, acq, rel, acq_rel };

fn body(comptime op: Op, comptime bytes: u5, comptime order: Order) []const u8 {
    const acquire = if (order == .acq or order == .acq_rel) "a" else "";
    const release = if (order == .rel or order == .acq_rel) "l" else "";
    if (bytes == 16) {
        // Expected in x0 and x1, the new value in x2 and x3, the address in x4.
        return "mov x16, x0\n" ++
            "mov x17, x1\n" ++
            "0:\n" ++
            "ld" ++ acquire ++ "xp x0, x1, [x4]\n" ++
            "cmp x0, x16\n" ++
            "ccmp x1, x17, #0, eq\n" ++
            "b.ne 1f\n" ++
            "st" ++ release ++ "xp w15, x2, x3, [x4]\n" ++
            "cbnz w15, 0b\n" ++
            "1:\n" ++
            "ret\n";
    }
    const r = if (bytes == 8) "x" else "w";
    const size = switch (bytes) {
        1 => "b",
        2 => "h",
        4, 8 => "",
        else => unreachable,
    };
    const load = "ld" ++ acquire ++ "xr" ++ size ++ " " ++ r ++ "0, ";
    const store = "st" ++ release ++ "xr" ++ size ++ " ";
    if (op == .cas) {
        // Expected in x0, the new value in x1, the address in x2.
        const extend = switch (bytes) {
            1 => "uxtb",
            2 => "uxth",
            else => "mov",
        };
        return extend ++ " " ++ r ++ "16, " ++ r ++ "0\n" ++
            "0:\n" ++
            load ++ "[x2]\n" ++
            "cmp " ++ r ++ "0, " ++ r ++ "16\n" ++
            "b.ne 1f\n" ++
            store ++ "w17, " ++ r ++ "1, [x2]\n" ++
            "cbnz w17, 0b\n" ++
            "1:\n" ++
            "ret\n";
    }
    // The operand in x0, the address in x1.
    const change = switch (op) {
        .cas => unreachable,
        .swp => "mov " ++ r ++ "17, " ++ r ++ "16\n",
        .ldadd => "add " ++ r ++ "17, " ++ r ++ "0, " ++ r ++ "16\n",
        .ldclr => "bic " ++ r ++ "17, " ++ r ++ "0, " ++ r ++ "16\n",
        .ldeor => "eor " ++ r ++ "17, " ++ r ++ "0, " ++ r ++ "16\n",
        .ldset => "orr " ++ r ++ "17, " ++ r ++ "0, " ++ r ++ "16\n",
    };
    return "mov " ++ r ++ "16, " ++ r ++ "0\n" ++
        "0:\n" ++
        load ++ "[x1]\n" ++
        change ++
        store ++ "w15, " ++ r ++ "17, [x1]\n" ++
        "cbnz w15, 0b\n" ++
        "ret\n";
}

fn Function(comptime op: Op, comptime bytes: u5, comptime order: Order) type {
    return struct {
        fn call() align(16) callconv(.naked) void {
            @setRuntimeSafety(false);
            asm volatile (body(op, bytes, order));
            unreachable;
        }
    };
}

comptime {
    @setEvalBranchQuota(200_000);
    for ([_]u5{ 1, 2, 4, 8, 16 }) |bytes| for (std.enums.values(Order)) |order| for (std.enums.values(Op)) |op| {
        if (bytes == 16 and op != .cas) continue;
        symbol(&Function(op, bytes, order).call, std.fmt.comptimePrint("__aarch64_{t}{d}_{t}", .{ op, bytes, order }));
    };
}

test "names of outline atomics follow the operation, the size and the order" {
    try std.testing.expectEqualStrings(
        "uxtb w16, w0\n0:\nldaxrb w0, [x2]\ncmp w0, w16\nb.ne 1f\nstxrb w17, w1, [x2]\ncbnz w17, 0b\n1:\nret\n",
        comptime body(.cas, 1, .acq),
    );
    try std.testing.expectEqualStrings(
        "mov x16, x0\n0:\nldxr x0, [x1]\nbic x17, x0, x16\nstlxr w15, x17, [x1]\ncbnz w15, 0b\nret\n",
        comptime body(.ldclr, 8, .rel),
    );
}
