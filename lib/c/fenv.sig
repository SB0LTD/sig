//! `<fenv.h>`: the exceptions and the rounding mode of the floating-point unit. `unit` is what is
//! known about the processor: its flags, its rounding modes, and how to get at them.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&feclearexcept, "feclearexcept");
        symbol(&feraiseexcept, "feraiseexcept");
        symbol(&fetestexcept, "fetestexcept");
        symbol(&fegetexceptflag, "fegetexceptflag");
        symbol(&fesetexceptflag, "fesetexceptflag");
        symbol(&fegetround, "fegetround");
        symbol(&fesetround, "fesetround");
        symbol(&fegetenv, "fegetenv");
        symbol(&fesetenv, "fesetenv");
        symbol(&feholdexcept, "feholdexcept");
        symbol(&feupdateenv, "feupdateenv");
        symbol(&__flt_rounds, "__flt_rounds");
    }
}

const arch = builtin.cpu.arch;
const soft = builtin.abi.float() == .soft;

/// Each has:
/// - `all`: FE_ALL_EXCEPT
/// - `Flags`, `Env`: fexcept_t, fenv_t
/// - `modes`: FE_TONEAREST, FE_TOWARDZERO, FE_UPWARD, FE_DOWNWARD, or only the first one
/// - `flags`, `clear`, `raise`: of masks without other bits than `all`
/// - `round`, `setRound`
/// - `get`, `set`: of the whole environment; null is FE_DFL_ENV
const unit = switch (arch) {
    .x86, .x86_64 => x86,
    .aarch64, .aarch64be => if (builtin.cpu.has(.aarch64, .fp_armv8)) aarch64 else None(aarch64),
    .arm, .armeb, .thumb, .thumbeb => if (soft) None(struct {
        const Flags = c_ulong;
        const Env = extern struct { cw: c_ulong };
        const modes = [_]c_int{0};
    }) else Single(arm),
    .riscv32, .riscv32be, .riscv64, .riscv64be => if (builtin.cpu.has(.riscv, .f)) riscv else None(riscv),
    // These have constants for the modes also without floats.
    .loongarch32, .loongarch64 => if (soft) None(Single(loongarch)) else Single(loongarch),
    .powerpc, .powerpcle, .powerpc64, .powerpc64le => if (!soft)
        powerpc
    else if (arch.isPowerpc64())
        None(powerpc)
    else
        None(struct {
            const Flags = c_uint;
            const Env = f64;
            const modes = [_]c_int{0};
        }),
    .s390x => Single(s390x),
    .m68k => if (builtin.cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 })) m68k else None(struct {
        const Flags = c_uint;
        const Env = m68k.Env;
        const modes = [_]c_int{0};
    }),
    .hexagon => Single(hexagon),
    else => if (!arch.isMips()) None(struct {
        const Flags = c_ulong;
        const Env = extern struct { cw: c_ulong };
        const modes = [_]c_int{0};
    }) else if (soft) None(struct {
        const Flags = c_ushort;
        const Env = extern struct { cw: c_uint };
        const modes = [_]c_int{0};
    }) else Single(mips),
};
const Env = unit.Env;
const Flags = unit.Flags;

// The functions.

fn feclearexcept(mask: c_int) callconv(.c) c_int {
    if (arch == .m68k and unit.all != 0 and @as(c_uint, @bitCast(mask)) & ~@as(c_uint, unit.all) != 0) return -1;
    unit.clear(only(mask));
    return 0;
}
fn feraiseexcept(mask: c_int) callconv(.c) c_int {
    if (arch == .m68k and unit.all != 0 and @as(c_uint, @bitCast(mask)) & ~@as(c_uint, unit.all) != 0) return -1;
    unit.raise(only(mask));
    return 0;
}
fn fetestexcept(mask: c_int) callconv(.c) c_int {
    return @intCast(unit.flags() & only(mask));
}
fn only(mask: c_int) u32 {
    return @as(u32, @bitCast(mask)) & unit.all;
}

fn fegetexceptflag(to: *Flags, mask: c_int) callconv(.c) c_int {
    to.* = @intCast(fetestexcept(mask));
    return 0;
}
fn fesetexceptflag(from: *const Flags, mask: c_int) callconv(.c) c_int {
    const wanted: u32 = @truncate(@as(u64, from.*));
    unit.clear(~wanted & only(mask));
    unit.raise(wanted & only(mask));
    return 0;
}

fn fegetround() callconv(.c) c_int {
    return @intCast(unit.round());
}
fn fesetround(mode: c_int) callconv(.c) c_int {
    for (unit.modes) |known| {
        if (mode == known) {
            unit.setRound(@intCast(mode));
            return 0;
        }
    }
    return -1;
}
/// FLT_ROUNDS
fn __flt_rounds() callconv(.c) c_int {
    const mode = fegetround();
    // To nearest, towards zero, upwards, downwards.
    const answers = [_]c_int{ 1, 0, 2, 3 };
    for (unit.modes, answers[0..unit.modes.len]) |known, answer| {
        if (mode == known) return answer;
    }
    return -1;
}

fn fegetenv(to: *Env) callconv(.c) c_int {
    unit.get(to);
    return 0;
}
fn fesetenv(from: *const Env) callconv(.c) c_int {
    unit.set(if (@intFromPtr(from) == std.math.maxInt(usize)) null else from);
    return 0;
}
fn feholdexcept(to: *Env) callconv(.c) c_int {
    unit.get(to);
    unit.clear(unit.all);
    return 0;
}
fn feupdateenv(from: *const Env) callconv(.c) c_int {
    const before = unit.flags() & unit.all;
    _ = fesetenv(from);
    unit.raise(before);
    return 0;
}

// The processors.

/// No floating-point unit: nothing is ever raised, and the only mode is to nearest. `Like` says what
/// the types are, and which modes `fesetround` accepts.
fn None(comptime Like: type) type {
    return struct {
        const all: u32 = 0;
        const Flags = Like.Flags;
        const Env = Like.Env;
        const modes = Like.modes;

        fn flags() u32 {
            return 0;
        }
        fn clear(_: u32) void {}
        fn raise(_: u32) void {}
        fn round() u32 {
            return modes[0];
        }
        fn setRound(_: u32) void {}
        fn get(_: *Like.Env) void {}
        fn set(_: ?*const Like.Env) void {}
    };
}

/// One register for all, which `read` and `write`.
fn Single(comptime Register: type) type {
    return struct {
        const all: u32 = Register.all;
        const Flags = Register.Flags;
        const Env = extern struct { cw: if (@hasDecl(Register, "Word")) Register.Word else c_uint };
        const modes = Register.modes;
        const shift = if (@hasDecl(Register, "shift")) Register.shift else 0;
        /// The bits of the mode where they are.
        const mode_bits: u32 = (modes[1] | modes[2] | modes[3]) << shift;
        /// What `set` may change.
        const may_change: u32 = if (@hasDecl(Register, "may_change")) Register.may_change else 0xffff_ffff;

        fn flags() u32 {
            return Register.read();
        }
        fn clear(mask: u32) void {
            Register.write(Register.read() & ~mask);
        }
        fn raise(mask: u32) void {
            Register.write(Register.read() | mask);
        }
        fn round() u32 {
            return (Register.read() & mode_bits) >> shift;
        }
        fn setRound(mode: u32) void {
            Register.write((Register.read() & ~mode_bits) | (mode << shift));
        }
        fn get(to: *@This().Env) void {
            to.cw = Register.read();
        }
        fn set(from: ?*const @This().Env) void {
            const new: u32 = if (from) |e| @truncate(e.cw) else 0;
            Register.write(if (may_change == 0xffff_ffff) new else (Register.read() & ~may_change) | (new & may_change));
        }
    };
}

/// Floats in the registers of the x87 and in those of SSE, which have their own flags and modes.
const x86 = struct {
    const all: u32 = 0x3f;
    const Flags = c_ushort;
    const Env = if (arch == .x86_64)
        extern struct { x87: X87 = .{}, mxcsr: u32 = 0x1f80 }
    else
        extern struct { x87: X87 = .{} };
    const X87 = extern struct {
        control: u16 = 0x37f,
        unused_1: u16 = 0,
        status: u16 = 0,
        unused_2: u16 = 0,
        tags: u16 = 0xffff,
        unused_3: u16 = 0,
        /// Where the last instruction and its operand were.
        last: [4]u32 = @splat(0),
    };
    const modes = [_]c_int{ 0, 0xc00, 0x800, 0x400 };

    const __hwcap = @extern(*const usize, .{ .name = "__hwcap", .visibility = .hidden });

    fn hasSse() bool {
        // Bit 25 of cpuid.
        return arch == .x86_64 or builtin.cpu.has(.x86, .sse) or __hwcap.* & (1 << 25) != 0;
    }
    fn mxcsr() u32 {
        var x: u32 = undefined;
        asm volatile ("stmxcsr (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return x;
    }
    fn setMxcsr(x: u32) void {
        asm volatile ("ldmxcsr (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
    }
    fn status() u32 {
        var x: u16 = undefined;
        asm volatile ("fnstsw (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return x;
    }
    fn control() u16 {
        var x: u16 = undefined;
        asm volatile ("fnstcw (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return x;
    }
    fn setControl(x: u16) void {
        asm volatile ("fldcw (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
    }
    /// All of the x87 but its numbers. This also masks its exceptions.
    fn store(to: *X87) void {
        asm volatile ("fnstenv (%[at])"
            :
            : [at] "r" (to),
            : .{ .memory = true });
    }
    fn load(from: *const X87) void {
        asm volatile ("fldenv (%[at])"
            :
            : [at] "r" (from),
            : .{ .memory = true });
    }
    /// The flags of the x87, which has no instruction for some of them only.
    fn setStatus(low: u8) void {
        var e: X87 = undefined;
        store(&e);
        e.status = (e.status & 0xff00) | low;
        load(&e);
    }

    fn flags() u32 {
        return status() | (if (hasSse()) mxcsr() else 0);
    }
    fn clear(mask: u32) void {
        const old = status();
        if (hasSse()) {
            // Those of the x87 that stay move to mxcsr: changing them in the x87 is slow.
            if (old & mask != 0) asm volatile ("fnclex");
            const both = mxcsr() | (old & all);
            if (both & mask != 0) setMxcsr(both & ~mask);
        } else if (old & mask != 0) {
            const rest = old & ~mask;
            if (rest & all == 0) asm volatile ("fnclex") else setStatus(@truncate(rest));
        }
    }
    fn raise(mask: u32) void {
        if (arch == .x86_64) return setMxcsr(mxcsr() | mask);
        var e: X87 = undefined;
        store(&e);
        e.status |= @intCast(mask);
        load(&e);
    }
    fn round() u32 {
        return (if (arch == .x86_64) mxcsr() >> 3 else control()) & 0xc00;
    }
    fn setRound(mode: u32) void {
        setControl((control() & ~@as(u16, 0xc00)) | @as(u16, @intCast(mode)));
        if (hasSse()) setMxcsr((mxcsr() & ~@as(u32, 0x6000)) | (mode << 3));
    }
    fn get(to: *x86.Env) void {
        store(&to.x87);
        if (arch == .x86_64) {
            to.mxcsr = mxcsr();
        } else if (hasSse()) {
            to.x87.status |= @intCast(mxcsr() & all);
        }
    }
    fn set(from: ?*const x86.Env) void {
        const default: x86.Env = .{};
        const e = from orelse &default;
        load(&e.x87);
        if (arch == .x86_64) {
            setMxcsr(e.mxcsr);
        } else if (hasSse()) {
            // The mode of the x87, no flags, all exceptions masked.
            setMxcsr((@as(u32, e.x87.control & 0xc00) << 3) | 0x1f80);
        }
    }
};

const aarch64 = struct {
    const all: u32 = 0x1f;
    const Flags = c_uint;
    const Env = extern struct { control: c_uint, status: c_uint };
    const modes = [_]c_int{ 0, 0xc00000, 0x400000, 0x800000 };

    fn control() u64 {
        return asm volatile ("mrs %[x], fpcr"
            : [x] "=r" (-> u64),
        );
    }
    fn setControl(x: u64) void {
        asm volatile ("msr fpcr, %[x]"
            :
            : [x] "r" (x),
        );
    }
    fn status() u64 {
        return asm volatile ("mrs %[x], fpsr"
            : [x] "=r" (-> u64),
        );
    }
    fn setStatus(x: u64) void {
        asm volatile ("msr fpsr, %[x]"
            :
            : [x] "r" (x),
        );
    }

    fn flags() u32 {
        return @truncate(status());
    }
    fn clear(mask: u32) void {
        setStatus(status() & ~@as(u64, mask));
    }
    fn raise(mask: u32) void {
        setStatus(status() | mask);
    }
    fn round() u32 {
        return @truncate(control() & 0xc00000);
    }
    fn setRound(mode: u32) void {
        setControl((control() & ~@as(u64, 0xc00000)) | mode);
    }
    fn get(to: *aarch64.Env) void {
        to.* = .{ .control = @truncate(control()), .status = @truncate(status()) };
    }
    fn set(from: ?*const aarch64.Env) void {
        setControl(if (from) |e| e.control else 0);
        setStatus(if (from) |e| e.status else 0);
    }
};

const arm = struct {
    const all = 0x1f;
    const Flags = c_ulong;
    const Word = c_ulong;
    const modes = [_]c_int{ 0, 0xc00000, 0x400000, 0x800000 };

    fn read() u32 {
        return asm volatile ("vmrs %[x], fpscr"
            : [x] "=r" (-> u32),
        );
    }
    fn write(x: u32) void {
        asm volatile ("vmsr fpscr, %[x]"
            :
            : [x] "r" (x),
        );
    }
};

const riscv = struct {
    const all: u32 = 0x1f;
    const Flags = c_uint;
    const Env = c_uint;
    const modes = [_]c_int{ 0, 1, 3, 2 };

    fn flags() u32 {
        return @truncate(asm volatile ("frflags %[x]"
            : [x] "=r" (-> usize),
        ));
    }
    fn clear(mask: u32) void {
        asm volatile ("csrc fflags, %[x]"
            :
            : [x] "r" (@as(usize, mask)),
        );
    }
    fn raise(mask: u32) void {
        asm volatile ("csrs fflags, %[x]"
            :
            : [x] "r" (@as(usize, mask)),
        );
    }
    fn round() u32 {
        return @truncate(asm volatile ("frrm %[x]"
            : [x] "=r" (-> usize),
        ));
    }
    fn setRound(mode: u32) void {
        asm volatile ("fsrm %[x]"
            :
            : [x] "r" (@as(usize, mode)),
        );
    }
    fn get(to: *riscv.Env) void {
        to.* = @truncate(asm volatile ("frcsr %[x]"
            : [x] "=r" (-> usize),
        ));
    }
    fn set(from: ?*const riscv.Env) void {
        asm volatile ("fscsr %[x]"
            :
            : [x] "r" (@as(usize, if (from) |e| e.* else 0)),
        );
    }
};

const loongarch = struct {
    const all = 0x1f0000;
    const Flags = c_uint;
    const modes = [_]c_int{ 0, 0x100, 0x200, 0x300 };

    fn read() u32 {
        return asm volatile ("movfcsr2gr %[x], $fcsr0"
            : [x] "=r" (-> u32),
        );
    }
    fn write(x: u32) void {
        asm volatile ("movgr2fcsr $fcsr0, %[x]"
            :
            : [x] "r" (x),
        );
    }
};

const mips = struct {
    const all = 0x7c;
    const Flags = c_ushort;
    const modes = [_]c_int{ 0, 1, 2, 3 };

    fn read() u32 {
        return asm volatile ("cfc1 %[x], $31"
            : [x] "=r" (-> u32),
        );
    }
    fn write(x: u32) void {
        asm volatile ("ctc1 %[x], $31"
            :
            : [x] "r" (x),
        );
    }
};

/// The register is the lower half of a double.
const powerpc = struct {
    const all: u32 = 0x3e000000;
    const Flags = c_uint;
    const Env = f64;
    const modes = [_]c_int{ 0, 1, 2, 3 };
    const invalid = 0x20000000;
    /// What FE_INVALID is the sum of: it cannot be cleared itself.
    const all_invalid = 0x01f80700;
    /// Nor be set; this one is for programs.
    const invalid_software = 0x400;

    fn read() u64 {
        var x: u64 = undefined;
        asm volatile (
            \\ mffs 0
            \\ stfd 0, 0(%[at])
            :
            : [at] "b" (&x),
            : .{ .memory = true, .f0 = true });
        return x;
    }
    fn write(x: u64) void {
        asm volatile (
            \\ lfd 0, 0(%[at])
            \\ mtfsf 255, 0
            :
            : [at] "b" (&x),
            : .{ .memory = true, .f0 = true });
    }

    fn flags() u32 {
        return @truncate(read());
    }
    fn clear(mask: u32) void {
        write(read() & ~@as(u64, if (mask & invalid != 0) mask | all_invalid else mask));
    }
    fn raise(mask: u32) void {
        write(read() | (if (mask & invalid != 0) mask | invalid_software else mask));
    }
    fn round() u32 {
        return @truncate(read() & 3);
    }
    fn setRound(mode: u32) void {
        write((read() & ~@as(u64, 3)) | mode);
    }
    fn get(to: *f64) void {
        to.* = @bitCast(read());
    }
    fn set(from: ?*const f64) void {
        write(if (from) |e| @bitCast(e.*) else 0);
    }
};

const s390x = struct {
    const all = 0xf80000;
    const Flags = c_uint;
    const modes = [_]c_int{ 0, 1, 2, 3 };

    fn read() u32 {
        return asm volatile ("efpc %[x]"
            : [x] "=r" (-> u32),
        );
    }
    fn write(x: u32) void {
        asm volatile ("sfpc %[x]"
            :
            : [x] "r" (x),
        );
    }
};

const m68k = struct {
    const all: u32 = 0xf8;
    const Flags = c_uint;
    const Env = extern struct { control: c_uint, status: c_uint, instruction: c_uint };
    const modes = [_]c_int{ 0, 16, 48, 32 };

    fn read(comptime register: []const u8) u32 {
        return asm volatile ("fmove.l %%" ++ register ++ ", %[x]"
            : [x] "=d" (-> u32),
        );
    }
    fn write(comptime register: []const u8, x: u32) void {
        asm volatile ("fmove.l %[x], %%" ++ register
            :
            : [x] "d" (x),
        );
    }

    fn flags() u32 {
        return read("fpsr");
    }
    fn clear(mask: u32) void {
        write("fpsr", read("fpsr") & ~mask);
    }
    fn raise(mask: u32) void {
        write("fpsr", read("fpsr") | mask);
    }
    fn round() u32 {
        return read("fpcr") & 48;
    }
    fn setRound(mode: u32) void {
        write("fpcr", (read("fpcr") & ~@as(u32, 48)) | mode);
    }
    fn get(to: *m68k.Env) void {
        to.* = .{ .control = read("fpcr"), .status = read("fpsr"), .instruction = read("fpiar") };
    }
    fn set(from: ?*const m68k.Env) void {
        const e: m68k.Env = if (from) |x| x.* else .{ .control = 0, .status = 0, .instruction = 0 };
        write("fpcr", e.control);
        write("fpsr", e.status);
        write("fpiar", e.instruction);
    }
};

const hexagon = struct {
    const all = 0x3e;
    const Flags = c_ulong;
    const Word = c_ulong;
    const modes = [_]c_int{ 0, 1, 3, 2 };
    const shift = 22;
    /// The mode, which exceptions trap, and the flags.
    const may_change = 0x3fc0003f;

    fn read() u32 {
        return asm volatile ("%[x] = usr"
            : [x] "=r" (-> u32),
        );
    }
    fn write(x: u32) void {
        asm volatile ("usr = %[x]"
            :
            : [x] "r" (x),
        );
    }
};

// On x86 of 32 bits `__hwcap` is musl's.
const can_test = arch != .x86 and unit.all != 0;
const expect = std.testing.expect;

test "flags are raised, kept and cleared" {
    if (comptime !can_test) return error.SkipZigTest;
    var outside: Env = undefined;
    try expect(feholdexcept(&outside) == 0);
    defer _ = fesetenv(&outside);

    const all: c_int = @intCast(unit.all);
    const one = all & -all;
    try expect(fetestexcept(all) == 0);
    try expect(feraiseexcept(one) == 0);
    try expect(fetestexcept(all) == one);

    var kept: Flags = undefined;
    try expect(fegetexceptflag(&kept, all) == 0);
    try expect(feclearexcept(all) == 0);
    try expect(fetestexcept(all) == 0);
    try expect(fesetexceptflag(&kept, all) == 0);
    try expect(fetestexcept(all) == one);

    // What was raised stays raised in the environment that comes back.
    try expect(feupdateenv(&outside) == 0);
    try expect(fetestexcept(one) == one);
}

test "rounding modes" {
    if (comptime !can_test) return error.SkipZigTest;
    const before = fegetround();
    defer _ = fesetround(before);
    for (unit.modes, [_]c_int{ 1, 0, 2, 3 }) |mode, answer| {
        try expect(fesetround(mode) == 0);
        try expect(fegetround() == mode);
        try expect(__flt_rounds() == answer);
    }
    try expect(fesetround(0x7fff) == -1);
}
