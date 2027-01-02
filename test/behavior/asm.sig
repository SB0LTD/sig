const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const is_x86_64_linux = builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux;

comptime {
    if (builtin.sig_backend != .stage2_arm and
        // The assembly is an object file of its own there, and cannot give another name to a
        // function of this one. The test below is skipped too.
        builtin.sig_backend != .stage2_x86_64 and
        !(builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) and // MSVC doesn't support inline assembly
        is_x86_64_linux)
    {
        asm (
            \\.globl this_is_my_alias;
        );
        // test multiple asm per comptime block
        asm (
            \\.type this_is_my_alias, @function;
            \\.set this_is_my_alias, derp;
        );
    } else if (builtin.cpu.arch.isSpirv()) {
        asm (
            \\%a = OpString "hello there"
        );
    }
}

test "module level assembly" {
    if (builtin.sig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.sig_backend == .stage2_x86_64) return error.SkipZigTest; // TODO

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    if (is_x86_64_linux) {
        try expect(this_is_my_alias() == 1234);
    }
}

test "discarded volatile asm register output" {
    if (builtin.sig_backend != .stage2_x86_64) return error.SkipZigTest;

    const X = extern struct { x: u64 };
    const obj = X{ .x = 1 };
    _ = asm volatile ("movq %[obj], %[ret]"
        : [ret] "={rbx}" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    _ = asm volatile ("movq %[obj], %[ret]"
        : [ret] "=r" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    const result = asm volatile ("movq %[obj], %[ret]"
        : [ret] "={rbx}" (-> u64),
        : [obj] "{rcx}" (obj),
    );
    try expectEqual(@as(u64, 1), result);
}

test "output constraint modifiers" {
    if (builtin.sig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    // This is only testing compilation.
    var a: u32 = 3;
    asm volatile (""
        : [_] "=m,r" (a),
        :
        : .{});
    asm volatile (""
        : [_] "=r,m" (a),
        :
        : .{});
}

test "alternative constraints" {
    if (builtin.sig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    // Make sure we allow commas as a separator for alternative constraints.
    var a: u32 = 3;
    asm volatile (""
        : [_] "=r,m" (a),
        : [_] "r,m" (a),
    );
}

test "sized integer/float in asm input" {
    if (builtin.sig_backend == .stage2_wasm) return error.SkipZigTest; // TODO

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    asm volatile (""
        :
        : [_] "m" (@as(usize, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i15, -3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(u3, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i3, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(u121, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(i121, 3)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(f32, 3.17)),
    );
    asm volatile (""
        :
        : [_] "m" (@as(f64, 3.17)),
    );
}

test "struct/array/union types as input values" {
    if (builtin.sig_backend == .stage2_wasm) return error.SkipZigTest; // TODO

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    asm volatile (""
        :
        : [_] "m" (@as([1]u32, undefined)),
    ); // fails
    asm volatile (""
        :
        : [_] "m" (@as(struct { x: u32, y: u8 }, undefined)),
    ); // fails
    asm volatile (""
        :
        : [_] "m" (@as(union { x: u32, y: u8 }, undefined)),
    ); // fails
}

extern fn this_is_my_alias() i32;

export fn derp() i32 {
    return 1234;
}

test "rw constraint (x86_64)" {
    if (builtin.sig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;

    var res: i32 = 5;
    asm ("addl %[b], %[a]"
        : [a] "+r" (res),
        : [b] "r" (@as(i32, 13)),
        : .{ .flags = true });
    try expect(@as(i32, 18) == res);
}

test "float equality as register input (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    var x: f32 = 2.0;
    _ = &x;
    const eq = asm ("movb %[in], %[out]"
        : [out] "=r" (-> u8),
        : [in] "r" (x == 1.0),
    );
    try expectEqual(0, eq);
}

test "asm modifiers (AArch64)" {
    if (!builtin.target.cpu.arch.isAarch64()) return error.SkipZigTest;

    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    var x: u32 = 15;
    _ = &x;
    const double = asm ("add %[ret:w], %[in:w], %[in:w]"
        : [ret] "=r" (-> u32),
        : [in] "r" (x),
    );
    try expect(2 * x == double);
}

test "bitpack output types (x86_64)" {
    if (builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_c and builtin.os.tag == .windows) return error.SkipZigTest; // MSVC doesn't support inline assembly

    const S = bitpack struct(u32) { x: u32 };
    {
        const s: S = asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (-> S),
        );
        try expect(s.x == 123);
    }
    {
        var s: S = undefined;
        asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (s),
        );
        try expect(s.x == 123);
    }

    const U = bitpack union(u32) { x: u32 };
    {
        const u: U = asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (-> U),
        );
        try expect(u.x == 123);
    }
    {
        var u: U = undefined;
        asm volatile ("mov $123, %[ret]"
            : [ret] "=r" (u),
        );
        try expect(u.x == 123);
    }
}

test "abi register aliases as clobbers (RISC-V)" {
    if (!builtin.target.cpu.arch.isRiscv()) return error.SkipZigTest;

    // Verify that ABI alias names are accepted as clobbers for RISC-V.
    asm volatile ("" ::: .{ .ra = true, .sp = true, .gp = true, .tp = true });
    asm volatile ("" ::: .{ .a0 = true, .a1 = true, .a2 = true, .a3 = true, .a4 = true, .a5 = true, .a6 = true, .a7 = true });
    asm volatile ("" ::: .{ .t0 = true, .t1 = true, .t2 = true, .t3 = true, .t4 = true, .t5 = true, .t6 = true });
    asm volatile ("" ::: .{ .s0 = true, .fp = true, .s1 = true, .s2 = true, .s3 = true, .s4 = true, .s5 = true, .s6 = true, .s7 = true, .s8 = true, .s9 = true, .s10 = true, .s11 = true });
    asm volatile ("" ::: .{ .fa0 = true, .fa1 = true, .ft0 = true, .fs0 = true });
}

test "integer constants as sse register asm inputs" {
    if (builtin.sig_backend != .stage2_x86_64) return error.SkipZigTest;

    const S = struct {
        fn check(comptime T: type, comptime value: T) !void {
            const Abi = @Int(.unsigned, 8 * @sizeOf(T));
            const Ext = @Int(@typeInfo(T).int.signedness, 8 * @sizeOf(T));
            try expectEqual(@as(Abi, @bitCast(@as(Ext, value))), asm ("movaps %[in], %[out]"
                : [out] "=x" (-> Abi),
                : [in] "x" (value),
            ));
        }
    };
    try S.check(u1, 1);
    try S.check(u8, 0);
    try S.check(u8, 0x7f);
    try S.check(u8, 0xff);
    try S.check(i8, -1);
    try S.check(i8, -2);
    try S.check(u16, 0x1234);
    try S.check(i16, -1);
    try S.check(u24, std.math.maxInt(u24));
    try S.check(i24, -1);
    try S.check(u32, 5);
    try S.check(u32, 0x80000000);
    try S.check(u32, std.math.maxInt(u32));
    try S.check(i32, -1);
    try S.check(i32, std.math.minInt(i32));
    try S.check(u48, std.math.maxInt(u48));
    try S.check(u64, 0x80000000);
    try S.check(u64, 0x123456789abcdef0);
    try S.check(u64, std.math.maxInt(u64));
    try S.check(i64, -1);
    try S.check(i64, -2);
}

test "an input that is where the output is" {
    if (builtin.sig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn same(comptime T: type, x: T) T {
            return asm (""
                : [ret] "=r" (-> T),
                : [x] "0" (x),
            );
        }
    };
    try expect(S.same(u8, 200) == 200);
    try expect(S.same(u32, 0x8765_4321) == 0x8765_4321);
    try expect(S.same(usize, 77) == 77);
}

test "values of 64 bits, in two registers of 32" {
    switch (builtin.target.cpu.arch) {
        .arm, .armeb, .thumb, .thumbeb, .x86, .mips, .mipsel, .powerpc, .powerpcle, .riscv32, .sparc, .m68k => {},
        else => return error.SkipZigTest,
    }
    if (builtin.sig_backend == .stage2_c) return error.SkipZigTest;

    var x: u64 = 0x1122_3344_5566_7788;
    _ = &x;
    // The text changes nothing: what goes in comes out, and in the same order.
    const same = asm volatile (""
        : [ret] "=r" (-> u64),
        : [in] "0" (x),
    );
    try expectEqual(x, same);
    var both = x;
    var small: u32 = 7;
    asm volatile (""
        : [both] "+r" (both),
          [small] "+r" (small),
    );
    try expectEqual(x, both);
    try expectEqual(7, small);
    std.mem.doNotOptimizeAway(x);
    std.mem.doNotOptimizeAway(@as(f64, @floatFromInt(small)));
    asm volatile (""
        :
        : [in] "rm" (x),
    );
}

test "values of 64 bits, in two registers of 32 (MIPS)" {
    if (!builtin.target.cpu.arch.isMips32()) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_c) return error.SkipZigTest;

    var x: u64 = 0x1122_3344_5566_7788;
    _ = &x;
    const first = asm ("move %[ret], %[in]"
        : [ret] "=r" (-> u32),
        : [in] "r" (x),
    );
    try expectEqual(@as(u32, if (builtin.target.cpu.arch == .mips) 0x1122_3344 else 0x5566_7788), first);
}

test "next to arithmetic of floats" {
    // Without registers for floats (`-Dtarget=aarch64-linux-muslsf`) both have to go through the optimizer.
    if (builtin.target.cpu.arch != .aarch64 or builtin.target.abi.float() != .soft) return error.SkipZigTest;
    if (builtin.sig_backend == .stage2_c) return error.SkipZigTest;

    const S = struct {
        var place: u64 = 9;

        noinline fn mix(x: f64, y: u32) f64 {
            var low: u32 = 0;
            var high: u64 = 0;
            const sum = asm volatile (
                \\  cbz %[y], 1f
                \\  mov %[low], #3
                \\1:
                \\  add %[sum], %[y], #5
                \\  mov %[high], #0x10000
                \\  add %[high], %[high], %[k]
                : [sum] "=r" (-> u32),
                  [low] "+r" (low),
                  [high] "=r" (high),
                : [y] "r" (y),
                  [k] "i" (@as(u16, 40)),
                : .{ .x0 = true, .x19 = true, .nzcv = true });
            return x * @as(f64, @floatFromInt(sum)) + @as(f64, @floatFromInt(low)) + @as(f64, @floatFromInt(high));
        }
        noinline fn place_and(x: f32) f32 {
            const at = asm (
                \\  adrp %[at], %[place]
                \\  add %[at], %[at], :lo12:%[place]
                : [at] "=r" (-> *u64),
                : [place] "S" (&place),
            );
            return x + @as(f32, @floatFromInt(at.*));
        }
    };
    try expectEqual(@as(f64, 2.5 * 7 + 3 + 0x10028), S.mix(2.5, 2));
    try expectEqual(@as(f64, 2.5 * 5 + 0 + 0x10028), S.mix(2.5, 0));
    if (builtin.target.ofmt == .elf) try expectEqual(@as(f32, 10.5), S.place_and(1.5));
}
