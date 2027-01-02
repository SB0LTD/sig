//! More of a program for Solana than `sbpf_solana_entrypoint_probe.sig`: constants with addresses,
//! more than five arguments, floats, a function by its address, inline assembly, a safety check.
//! For every version of sBPF.

extern fn sol_log_(msg: [*]const u8, len: u64) callconv(.c) void;
extern fn sol_log_64_(a: u64, b: u64, c: u64, d: u64, e: u64) callconv(.c) void;

const Kind = enum(u8) { one = 1, two = 2, three = 7 };
const names = [_][]const u8{ "one", "two", "three" };

noinline fn many(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64) u64 {
    return a +% 2 *% b +% 3 *% c +% 4 *% d +% 5 *% e +% 6 *% f +% 7 *% g;
}
noinline fn half(x: f64) f64 {
    return x / 2;
}
fn double(x: u64) u64 {
    return x *% 2;
}
fn square(x: u64) u64 {
    return x *% x;
}
const functions = [_]*const fn (u64) u64{ &double, &square };

export fn entrypoint(input: [*]u8) callconv(.c) u64 {
    const n = input[0];
    const kind: Kind = @enumFromInt(@as(u8, if (n & 1 == 0) 1 else 7));
    const name = names[
        switch (kind) {
            .one => 0,
            .two => 1,
            .three => 2,
        }
    ];
    sol_log_(name.ptr, name.len);
    const copy = asm ("%[r] = %[x]"
        : [r] "=r" (-> u64),
        : [x] "r" (@as(u64, n)),
    );
    const x = functions[n & 1](copy);
    sol_log_64_(x, many(n, 1, 2, 3, 4, 5, 6), @intFromFloat(half(@floatFromInt(n))), 0, 0);
    return 0;
}
