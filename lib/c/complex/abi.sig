//! How C's functions take and give back complex numbers. Sig has no `_Complex`. An `extern struct`
//! of two floats has the same bytes, and on most processors it travels the same way, but not on all.
//! This is the only place that knows the differences: `unary`, `binary` and `real` make the C
//! function of a Sig function that works with `Complex`.
//!
//! The same as a struct, arguments and results: ARM64 (two to four float registers, as any struct of
//! equal floats), ARM of 32 bits with and without float registers, RISC-V and LoongArch (the
//! psABI says "as a struct"), PowerPC 64 (ELFv2, which is all that musl has), M68k, Hexagon, Windows.
//! Different are those of `Convention`.
//!
//! PowerPC of 32 bits: Clang and `sig cc` treat a complex number as a struct (a pointer to a copy,
//! the result in memory), and so does this file. GCC has it in r3 to r6. Objects of GCC that call
//! these functions there do not work, as before.

const builtin = @import("builtin");
const std = @import("std");

pub fn Complex(comptime T: type) type {
    return extern struct {
        re: T,
        im: T,

        /// i z
        pub fn timesI(z: @This()) @This() {
            return .{ .re = -z.im, .im = z.re };
        }
        /// -i z
        pub fn overI(z: @This()) @This() {
            return .{ .re = z.im, .im = -z.re };
        }
    };
}

const Convention = enum {
    /// As `extern struct { re: T, im: T }`.
    structure,
    /// x86 of 32 bits, `float`: the result comes back in eax and edx, where that of a struct is
    /// in memory. All else there is as in a struct.
    word,
    /// x86-64 but for Windows, `long double`: the result is in st(0) and st(1), where that of a
    /// struct is in memory. Arguments are on the stack, both ways.
    x87,
    /// MIPS, o32: the result is in $f0 and $f2 (without float registers in $2 to $3 or $5), where
    /// that of a struct is in memory. Arguments are as in a struct.
    pair,
    /// MIPS, n64 and n32 with float registers, `float`: the halves are two arguments, each in a
    /// float register of its own, where a struct is one word of integers. The result is the same.
    /// (`double`: each half is a word, and a struct has them in the same registers.)
    halves,
    /// z/Architecture, `float`: the argument is the address of a copy, where a struct of 8 bytes is
    /// in a general register. Results are in memory, both ways.
    address,
};

fn convention(comptime T: type) Convention {
    const bits = @typeInfo(T).float.bits;
    const arch = builtin.cpu.arch;
    if (arch == .x86 and bits == 32) return .word;
    if (arch == .x86_64 and bits == 80 and builtin.os.tag != .windows) return .x87;
    if (arch.isMips32()) return .pair;
    if (arch.isMips64() and bits == 32 and builtin.abi.float() != .soft) return .halves;
    if (arch == .s390x and bits == 32) return .address;
    return .structure;
}

/// The C function `_Complex T f(_Complex T)`.
pub fn unary(comptime T: type, comptime f: fn (Complex(T)) Complex(T)) *const anyopaque {
    const C = Complex(T);
    return &(switch (comptime convention(T)) {
        .structure => struct {
            fn call(z: C) callconv(.c) C {
                return f(z);
            }
        },
        .word => struct {
            fn call(z: C) callconv(.c) u64 {
                return bytesOf(f(z));
            }
        },
        .x87 => X87(T, 1, f),
        .pair => struct {
            fn call(z: C) callconv(.c) Pair(T) {
                return pairOf(f(z));
            }
        },
        .halves => struct {
            fn call(re: T, im: T) callconv(.c) C {
                return f(.{ .re = re, .im = im });
            }
        },
        .address => struct {
            fn call(z: *const C) callconv(.c) C {
                return f(z.*);
            }
        },
    }).call;
}

/// The C function `_Complex T f(_Complex T, _Complex T)`.
pub fn binary(comptime T: type, comptime f: fn (Complex(T), Complex(T)) Complex(T)) *const anyopaque {
    const C = Complex(T);
    return &(switch (comptime convention(T)) {
        .structure => struct {
            fn call(a: C, b: C) callconv(.c) C {
                return f(a, b);
            }
        },
        .word => struct {
            fn call(a: C, b: C) callconv(.c) u64 {
                return bytesOf(f(a, b));
            }
        },
        .x87 => X87(T, 2, f),
        .pair => struct {
            fn call(a: C, b: C) callconv(.c) Pair(T) {
                return pairOf(f(a, b));
            }
        },
        .halves => struct {
            fn call(a_re: T, a_im: T, b_re: T, b_im: T) callconv(.c) C {
                return f(.{ .re = a_re, .im = a_im }, .{ .re = b_re, .im = b_im });
            }
        },
        .address => struct {
            fn call(a: *const C, b: *const C) callconv(.c) C {
                return f(a.*, b.*);
            }
        },
    }).call;
}

/// The C function `T f(_Complex T)`.
pub fn real(comptime T: type, comptime f: fn (Complex(T)) T) *const anyopaque {
    const C = Complex(T);
    return &(switch (comptime convention(T)) {
        .structure, .word, .x87, .pair => struct {
            fn call(z: C) callconv(.c) T {
                return f(z);
            }
        },
        .halves => struct {
            fn call(re: T, im: T) callconv(.c) T {
                return f(.{ .re = re, .im = im });
            }
        },
        .address => struct {
            fn call(z: *const C) callconv(.c) T {
                return f(z.*);
            }
        },
    }).call;
}

/// The arguments are an array above the return address. `inner` gets its address and computes into
/// the frame of `call`, which loads the imaginary part first: that ends up in st(1).
fn X87(comptime T: type, comptime count: usize, comptime f: anytype) type {
    return struct {
        fn inner(result: *Complex(T), z: [*]const Complex(T)) callconv(.c) void {
            result.* = if (count == 1) f(z[0]) else f(z[0], z[1]);
        }
        /// Also right for x32, whose addresses are the lower halves of the same registers.
        fn call() callconv(.naked) void {
            asm volatile (
                \\ subq $40, %%rsp
                \\ movq %%rsp, %%rdi
                \\ leaq 48(%%rsp), %%rsi
                \\ callq %[inner:P]
                \\ fldt 16(%%rsp)
                \\ fldt (%%rsp)
                \\ addq $40, %%rsp
                \\ retq
                :
                : [inner] "X" (&inner),
            );
        }
    };
}

fn bytesOf(z: Complex(f32)) u64 {
    const low: u64 = @as(u32, @bitCast(z.re));
    return low | (@as(u64, @as(u32, @bitCast(z.im))) << 32);
}

/// What an o32 function with a complex result says that it returns. Without float registers,
/// integers in $2 and $3 are the halves of a `float` already.
fn Pair(comptime T: type) type {
    return if (builtin.abi.float() == .soft and @typeInfo(T).float.bits == 32) u64 else T;
}

/// The result of an o32 function goes into $f0, or into $2 and $3: the real part. The imaginary part
/// is put into the next ones, $f2 or $4 and $5, which the end of a function does not use.
inline fn pairOf(z: anytype) Pair(@TypeOf(z.re)) {
    const T = @TypeOf(z.re);
    if (Pair(T) == u64) {
        const big = builtin.cpu.arch.endian() == .big;
        const first: u64 = @as(u32, @bitCast(if (big) z.im else z.re));
        return first | (@as(u64, @as(u32, @bitCast(if (big) z.re else z.im))) << 32);
    }
    if (builtin.abi.float() == .soft) {
        const words = @as(*const [2]u32, @ptrCast(&z.im)).*;
        asm volatile (""
            :
            : [a] "{$4}" (words[0]),
              [b] "{$5}" (words[1]),
        );
    } else asm volatile (""
        :
        : [im] "{$f2}" (z.im),
    );
    return z.re;
}
