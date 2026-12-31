const builtin = @import("builtin");
const std = @import("std");

const compiler_rt = @import("../compiler_rt.sig");
const symbol = compiler_rt.symbol;

comptime {
    // This is just a conservative stub for now, to make sure that code that
    // uses function multiversioning will link correctly, albeit with the
    // slowest variant of a function.

    if (builtin.target.cpu.arch.isAarch64()) _ = aarch64;
    if (builtin.target.cpu.arch.isLoongarch()) _ = loongarch;
    if (builtin.target.cpu.arch.isRiscv()) _ = riscv;
    if (builtin.target.cpu.arch.isX86()) _ = x86;
}

const aarch64 = struct {
    comptime {
        symbol(&__aarch64_cpu_features, "__aarch64_cpu_features");
        symbol(&__init_cpu_features_resolver, "__init_cpu_features_resolver");
    }

    var __aarch64_cpu_features: extern struct {
        features: c_ulonglong,
    } = .{
        .features = 0,
    };

    const __init_cpu_features_resolver = switch (builtin.target.os.tag) {
        .fuchsia,
        .driverkit,
        .ios,
        .maccatalyst,
        .macos,
        .tvos,
        .visionos,
        .watchos,
        => struct {
            fn __init_cpu_features_resolver() callconv(.c) void {}
        },
        else => struct {
            fn __init_cpu_features_resolver(hwcap: c_ulong, arg: *const extern struct {
                _size: c_ulong,
                _hwcap: c_ulong,
                _hwcap2: c_ulong,
                _hwcap3: c_ulong,
                _hwcap4: c_ulong,
            }) callconv(.c) void {
                _ = hwcap;
                _ = arg;
            }
        },
    }.__init_cpu_features_resolver;
};

const loongarch = struct {
    comptime {
        symbol(&__loongarch_feature_bits, "__loongarch_feature_bits");
        symbol(&__init_loongarch_features_resolver, "__init_loongarch_features_resolver");
    }

    var __loongarch_feature_bits: extern struct {
        features: c_ulonglong,
    } = .{
        .features = 0,
    };

    var __riscv_cpu_model: extern struct {
        mvendorid: c_uint,
        marchid: c_ulonglong,
        mimpid: c_ulonglong,
    } = .{
        .mvendorid = 0,
        .marchid = 0,
        .mimpid = 0,
    };

    fn __init_loongarch_features_resolver() callconv(.c) void {}
};

const riscv = struct {
    comptime {
        symbol(&__riscv_feature_bits, "__riscv_feature_bits");
        symbol(&__riscv_cpu_model, "__riscv_cpu_model");
        symbol(&__init_riscv_feature_bits, "__init_riscv_feature_bits");
    }

    var __riscv_feature_bits: extern struct {
        length: c_uint,
        features: [2]c_ulonglong,
    } = .{
        .length = 2,
        .features = @splat(0),
    };

    var __riscv_cpu_model: extern struct {
        mvendorid: c_uint,
        marchid: c_ulonglong,
        mimpid: c_ulonglong,
    } = .{
        .mvendorid = 0,
        .marchid = 0,
        .mimpid = 0,
    };

    fn __init_riscv_feature_bits(args: ?*anyopaque) callconv(.c) void {
        _ = args;
    }
};

const x86 = struct {
    comptime {
        symbol(&__cpu_model, "__cpu_model");
        symbol(&__cpu_features2, "__cpu_features2");
        symbol(&__cpu_indicator_init, "__cpu_indicator_init");
    }

    var __cpu_model: extern struct {
        __cpu_vendor: c_uint,
        __cpu_type: c_uint,
        __cpu_subtype: c_uint,
        __cpu_features: [1]c_uint,
    } = .{
        .__cpu_vendor = 0,
        .__cpu_type = 0,
        .__cpu_subtype = 0,
        .__cpu_features = @splat(0),
    };

    var __cpu_features2: [4]c_uint = @splat(0);

    /// What `__builtin_cpu_supports` and `__builtin_cpu_is` look at. The numbers of the bits are those
    /// of GCC's library and of the C front end: `cpuBit` in x86_lower.sig of @zpm/opt.
    fn __cpu_indicator_init() callconv(.c) c_int {
        if (@atomicLoad(c_uint, &__cpu_model.__cpu_vendor, .acquire) != 0) return 0;
        // C cannot say `cpuid`.
        if (builtin.zig_backend == .stage2_c) return 0;

        var set: u128 = 0;
        const zero = cpuid(0, 0);
        const most = zero.a;
        if (most >= 1) {
            const l1 = cpuid(1, 0);
            const enabled: u32 = if (bit(l1.c, 27)) xgetbv() else 0;
            // The system keeps the registers of AVX, and those of AVX-512.
            const avx = enabled & 0x6 == 0x6;
            const avx512 = enabled & 0xe6 == 0xe6;
            const amx = enabled & 0x60000 == 0x60000;
            for ([_][2]u7{ .{ 15, 0 }, .{ 23, 1 }, .{ 25, 3 }, .{ 26, 4 }, .{ 8, 47 }, .{ 24, 51 } }) |x| put(&set, x[1], bit(l1.d, x[0]));
            for ([_][2]u7{ .{ 23, 2 }, .{ 0, 5 }, .{ 9, 6 }, .{ 19, 7 }, .{ 20, 8 }, .{ 25, 18 }, .{ 1, 19 }, .{ 13, 46 }, .{ 22, 58 }, .{ 27, 62 }, .{ 30, 69 }, .{ 26, 81 } }) |x| put(&set, x[1], bit(l1.c, x[0]));
            put(&set, 9, avx and bit(l1.c, 28));
            put(&set, 14, avx and bit(l1.c, 12));
            put(&set, 49, avx and bit(l1.c, 29));
            if (most >= 7) {
                const l7 = cpuid(7, 0);
                for ([_][2]u7{ .{ 3, 16 }, .{ 8, 17 }, .{ 19, 40 }, .{ 23, 43 }, .{ 24, 44 }, .{ 0, 50 }, .{ 11, 71 }, .{ 18, 70 }, .{ 29, 74 } }) |x| put(&set, x[1], bit(l7.b, x[0]));
                for ([_][2]u7{ .{ 8, 32 }, .{ 4, 64 }, .{ 5, 79 }, .{ 7, 75 }, .{ 22, 68 }, .{ 25, 42 }, .{ 27, 60 }, .{ 28, 59 } }) |x| put(&set, x[1], bit(l7.c, x[0]));
                put(&set, 72, bit(l7.d, 14));
                put(&set, 77, bit(l7.d, 16));
                put(&set, 10, avx and bit(l7.b, 5));
                put(&set, 78, avx and bit(l7.c, 9));
                put(&set, 33, avx and bit(l7.c, 10));
                if (avx512) {
                    for ([_][2]u7{ .{ 16, 15 }, .{ 31, 20 }, .{ 30, 21 }, .{ 17, 22 }, .{ 28, 23 }, .{ 27, 24 }, .{ 26, 25 }, .{ 21, 27 } }) |x| put(&set, x[1], bit(l7.b, x[0]));
                    for ([_][2]u7{ .{ 1, 26 }, .{ 14, 30 }, .{ 6, 31 }, .{ 11, 34 }, .{ 12, 35 } }) |x| put(&set, x[1], bit(l7.c, x[0]));
                    for ([_][2]u7{ .{ 2, 28 }, .{ 3, 29 }, .{ 8, 37 }, .{ 23, 94 } }) |x| put(&set, x[1], bit(l7.d, x[0]));
                }
                if (amx) for ([_][2]u7{ .{ 24, 85 }, .{ 25, 86 }, .{ 22, 87 } }) |x| put(&set, x[1], bit(l7.d, x[0]));
                if (l7.a >= 1) {
                    const more = cpuid(7, 1);
                    put(&set, 36, avx512 and bit(more.a, 5));
                    put(&set, 93, avx and bit(more.a, 4));
                }
            }
            if (most >= 13) {
                const l13 = cpuid(13, 1);
                put(&set, 82, bit(l13.a, 1));
                put(&set, 83, bit(l13.a, 0));
                put(&set, 84, bit(l13.a, 3));
            }
            const high = cpuid(0x8000_0000, 0).a;
            if (high >= 0x8000_0001 and high <= 0x8000_ffff) {
                const x1 = cpuid(0x8000_0001, 0);
                for ([_][2]u7{ .{ 0, 54 }, .{ 5, 57 }, .{ 5, 41 }, .{ 6, 11 }, .{ 8, 66 }, .{ 21, 76 }, .{ 29, 61 } }) |x| put(&set, x[1], bit(x1.c, x[0]));
                put(&set, 12, avx and bit(x1.c, 16));
                put(&set, 13, avx and bit(x1.c, 11));
                put(&set, 55, bit(x1.d, 29));
            }
            // The levels of x86-64.
            if (has(set, &.{ 55, 0, 51, 3, 4, 1, 47 })) {
                put(&set, 95, true);
                if (has(set, &.{ 46, 54, 2, 5, 6, 7, 8 })) {
                    put(&set, 96, true);
                    if (has(set, &.{ 9, 10, 16, 17, 49, 14, 57, 58 })) {
                        put(&set, 97, true);
                        if (has(set, &.{ 15, 20, 21, 22, 23 })) put(&set, 98, true);
                    }
                }
            }
        }
        __cpu_model.__cpu_features[0] = @truncate(set);
        for (&__cpu_features2, 1..) |*x, i| x.* = if (i < 4) @truncate(set >> @intCast(32 * i)) else 0;
        // "Genu", "Auth"
        const vendor: c_uint = if (zero.b == 0x756e6547) 1 else if (zero.b == 0x68747541) 2 else 3;
        @atomicStore(c_uint, &__cpu_model.__cpu_vendor, vendor, .release);
        return 0;
    }

    fn bit(x: u32, n: u7) bool {
        return (x >> @intCast(n)) & 1 != 0;
    }
    fn put(set: *u128, n: u7, on: bool) void {
        if (on) set.* |= @as(u128, 1) << n;
    }
    fn has(set: u128, list: []const u7) bool {
        for (list) |n| if ((set >> n) & 1 == 0) return false;
        return true;
    }
    const Leaf = struct { a: u32, b: u32, c: u32, d: u32 };
    fn cpuid(leaf: u32, sub: u32) Leaf {
        var a: u32 = undefined;
        var b: u32 = undefined;
        var c: u32 = undefined;
        var d: u32 = undefined;
        asm volatile ("cpuid"
            : [_] "={eax}" (a),
              [_] "={ebx}" (b),
              [_] "={ecx}" (c),
              [_] "={edx}" (d),
            : [_] "{eax}" (leaf),
              [_] "{ecx}" (sub),
        );
        return .{ .a = a, .b = b, .c = c, .d = d };
    }
    fn xgetbv() u32 {
        return asm volatile (
            \\ xor %%ecx, %%ecx
            \\ xgetbv
            : [_] "={eax}" (-> u32),
            :
            : .{ .edx = true, .ecx = true });
    }
};
