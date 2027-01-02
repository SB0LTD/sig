//! `<fenv.h>` of mingw-w64. Exceptions, rounding modes and the other settings have the bits that
//! Windows' `_controlfp` gives them; `x87`, `sse` and `arm` translate them to those of the processor.
//! On x86 both the x87 and SSE are set, and what either of them says is reported.
//!
//! The functions of mingw-w64 that this replaces are in the public domain.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;

const is_x86 = builtin.cpu.arch.isX86();
const is_aarch64 = builtin.cpu.arch.isAarch64();
/// The compiler's oldest processor for Windows has SSE, but the user can turn it off.
const has_sse = builtin.cpu.arch == .x86_64 or (builtin.cpu.arch == .x86 and builtin.cpu.has(.x86, .sse));

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&feclearexcept, "feclearexcept");
        symbol(&fedisableexcept, "fedisableexcept");
        symbol(&feenableexcept, "feenableexcept");
        symbol(&fegetenv, "fegetenv");
        symbol(&fegetexcept, "fegetexcept");
        symbol(&fegetexceptflag, "fegetexceptflag");
        symbol(&fegetround, "fegetround");
        symbol(&feholdexcept, "feholdexcept");
        symbol(&feraiseexcept, "feraiseexcept");
        symbol(&fesetenv, "fesetenv");
        symbol(&fesetexceptflag, "fesetexceptflag");
        symbol(&fesetround, "fesetround");
        symbol(&fetestexcept, "fetestexcept");
        symbol(&feupdateenv, "feupdateenv");

        symbol(&default_env, "__mingw_fe_dfl_env");
        if (is_x86) {
            symbol(&pc64_env, "__mingw_fe_pc64_env");
            symbol(&pc53_env, "__mingw_fe_pc53_env");
        }
    }
}

extern "c" fn _fpreset() void;

/// fenv_t. Each word holds the settings of the x87 and of SSE, see `encode`.
const Env = extern struct { control: c_ulong, status: c_ulong };

/// FE_DFL_ENV: `fesetenv` calls `_fpreset` for it.
const default_env: Env = .{ .control = 0, .status = 0 };
/// FE_PC64_ENV: the x87 with a mantissa of 64 bits.
const pc64_env: Env = .{ .control = 0x3f3f003f, .status = 0 };
/// FE_PC53_ENV: the x87 with a mantissa of 53 bits, as MSVCRT's `_fpreset` sets it.
const pc53_env: Env = .{ .control = 0x3f3f103f, .status = 0 };

/// FE_ALL_EXCEPT: inexact, underflow, overflow, division by zero, invalid.
const all_exceptions: c_int = 0x1f;
const denormal = 0x80000;
/// _MCW_EM, _MCW_RC, _MCW_PC, _MCW_IC, _MCW_DN
const exception_mask: u32 = denormal | 0x1f;
const rounding_mask: u32 = 0x300;
const precision_mask: u32 = 0x30000;
const infinity_mask: u32 = 0x40000;
const denormals_mask: u32 = 0x3000000;
/// _EM_AMBIGUOUS
const ambiguous: u32 = 0x80000000;

/// The same bits in two notations.
const Pair = [2]u32;

fn translate(comptime pairs: []const Pair, comptime from: u1, bits: u32) u32 {
    var result: u32 = 0;
    for (pairs) |pair| {
        if (bits & pair[from] == pair[from]) result |= pair[1 - from];
    }
    return result;
}

/// Exceptions: Windows' bits and those of the processor's status word.
const exceptions: []const Pair = if (is_x86)
    &.{ .{ 0x10, 0x1 }, .{ denormal, 0x2 }, .{ 0x8, 0x4 }, .{ 0x4, 0x8 }, .{ 0x2, 0x10 }, .{ 0x1, 0x20 } }
else
    &.{ .{ 0x10, 0x1 }, .{ 0x8, 0x2 }, .{ 0x4, 0x4 }, .{ 0x2, 0x8 }, .{ 0x1, 0x10 }, .{ denormal, 0x80 } };
const native_exceptions = if (is_x86) 0x3f else 0x9f;

fn fromNative(bits: u32) u32 {
    return translate(exceptions, 1, bits);
}

fn toNative(bits: u32) u32 {
    return translate(exceptions, 0, bits);
}

const x87 = struct {
    const Image = extern struct {
        control: u16,
        unused_1: u16,
        status: u16,
        unused_2: u16,
        tags: u16,
        unused_3: u16,
        /// Where the last instruction and its operand were.
        last: [4]u32,
    };

    fn status() u32 {
        var x: u16 = undefined;
        asm volatile ("fnstsw (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return fromNative(x);
    }

    fn control() u32 {
        var x: u16 = undefined;
        asm volatile ("fnstcw (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return decodeControl(x);
    }

    fn decodeControl(x: u32) u32 {
        const precision: u32 = switch (x & 0x300) {
            0 => 0x20000,
            0x200 => 0x10000,
            else => 0,
        };
        return fromNative(x) | ((x & 0xc00) >> 2) | ((x & 0x1000) << 6) | precision;
    }

    fn encodeControl(x: u32) u32 {
        const precision: u32 = switch (x & precision_mask) {
            0 => 0x300,
            0x10000 => 0x200,
            else => 0,
        };
        return toNative(x) | ((x & rounding_mask) << 2) | ((x & infinity_mask) >> 6) | precision;
    }

    /// Changes the bits `mask` of the control word, and all flags if there is a `new_status`.
    /// Returns the new control word. Loads the whole environment, because `fldcw` can raise a
    /// pending exception.
    fn change(new: u32, mask: u32, new_status: ?u32) u32 {
        const changed = mask & (exception_mask | rounding_mask | precision_mask | infinity_mask);
        if (changed == 0 and new_status == null) return control();
        var image: Image = undefined;
        // This also masks the exceptions, until the image is loaded.
        asm volatile ("fnstenv (%[at])"
            :
            : [at] "r" (&image),
            : .{ .memory = true });
        const result = (decodeControl(image.control) & ~changed) | (new & changed);
        image.control = @intCast((image.control & ~@as(u32, 0x1f3f)) | encodeControl(result));
        if (new_status) |flags| image.status = @intCast((image.status & ~@as(u32, native_exceptions)) | toNative(flags));
        asm volatile ("fldenv (%[at])"
            :
            : [at] "r" (&image),
            : .{ .memory = true });
        return result;
    }
};

const sse = struct {
    fn read() u32 {
        var x: u32 = undefined;
        asm volatile ("stmxcsr (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return x;
    }

    fn status() u32 {
        return fromNative(read());
    }

    fn control() u32 {
        return decodeControl(read());
    }

    fn decodeControl(x: u32) u32 {
        const denormals: u32 = switch (x & 0x8040) {
            0x0040 => 0x2000000,
            0x8000 => 0x3000000,
            0x8040 => 0x1000000,
            else => 0,
        };
        return fromNative(x >> 7) | ((x & 0x6000) >> 5) | denormals;
    }

    fn encodeControl(x: u32) u32 {
        const denormals: u32 = switch (x & denormals_mask) {
            0x2000000 => 0x0040,
            0x3000000 => 0x8000,
            0x1000000 => 0x8040,
            else => 0,
        };
        return (toNative(x) << 7) | ((x & rounding_mask) << 5) | denormals;
    }

    /// As `x87.change`.
    fn change(new: u32, mask: u32, new_status: ?u32) u32 {
        const changed = mask & (exception_mask | rounding_mask | denormals_mask);
        const old = read();
        const result = (decodeControl(old) & ~changed) | (new & changed);
        var x = (old & 0xffff_0000) | encodeControl(result);
        x |= if (new_status) |flags| toNative(flags) else old & native_exceptions;
        if (x != old) asm volatile ("ldmxcsr (%[at])"
            :
            : [at] "r" (&x),
            : .{ .memory = true });
        return result;
    }
};

const arm = struct {
    /// The modes and the exceptions that trap.
    fn readControl() u32 {
        if (!is_aarch64) return readStatus();
        return @truncate(asm volatile ("mrs %[x], fpcr"
            : [x] "=r" (-> u64),
        ));
    }

    /// The flags.
    fn readStatus() u32 {
        if (is_aarch64) return @truncate(asm volatile ("mrs %[x], fpsr"
            : [x] "=r" (-> u64),
        ));
        return asm volatile ("vmrs %[x], fpscr"
            : [x] "=r" (-> u32),
        );
    }

    fn writeControl(x: u32) void {
        if (!is_aarch64) return writeStatus(x);
        asm volatile ("msr fpcr, %[x]"
            :
            : [x] "r" (@as(u64, x)),
        );
    }

    fn writeStatus(x: u32) void {
        if (is_aarch64) return asm volatile ("msr fpsr, %[x]"
            :
            : [x] "r" (@as(u64, x)),
        );
        asm volatile ("vmsr fpscr, %[x]"
            :
            : [x] "r" (x),
        );
    }

    fn status() u32 {
        return fromNative(readStatus());
    }

    fn control() u32 {
        return decodeControl(readControl());
    }

    /// Up and down are the other way round than in Windows' bits.
    const rounding: []const Pair = &.{ .{ 0x200, 0x400000 }, .{ 0x100, 0x800000 } };

    /// The processor has bits for the exceptions that trap, Windows for those that do not.
    fn decodeControl(x: u32) u32 {
        return fromNative(~x >> 8) | translate(rounding, 1, x);
    }

    fn encodeControl(x: u32) u32 {
        return ((~toNative(x) & native_exceptions) << 8) | translate(rounding, 0, x);
    }

    /// As `x87.change`.
    fn change(new: u32, mask: u32, new_status: ?u32) u32 {
        const changed = mask & (exception_mask | rounding_mask);
        if (new_status) |flags| {
            const old = readStatus();
            const x = (old & ~@as(u32, native_exceptions)) | toNative(flags);
            if (x != old) writeStatus(x);
        }
        const old = readControl();
        const result = (decodeControl(old) & ~changed) | (new & changed);
        const x = (old & ~@as(u32, 0xc09f00)) | encodeControl(result);
        if (x != old) writeControl(x);
        return result;
    }
};

/// `_controlfp`: changes the bits `mask` to those of `new`, and returns all of them.
fn controlWord(new: u32, mask: u32) u32 {
    if (!is_x86) return arm.change(new, mask, null);
    const one = x87.change(new, mask, null);
    if (!has_sse) return one;
    const other = sse.change(new, mask, null);
    const differ = (one ^ other) & (exception_mask | rounding_mask) != 0;
    return one | other | (if (differ) ambiguous else 0);
}

/// `_statusfp`
fn statusWord() u32 {
    if (!is_x86) return arm.status();
    return x87.status() | (if (has_sse) sse.status() else 0);
}

/// What `encode` makes of the bits of the x87. The lower half is the same for both units.
const x87_codes: []const Pair = &.{
    .{ 0x10, 0x00100010 },     .{ denormal, 0x00200020 }, .{ 0x8, 0x00080008 },
    .{ 0x4, 0x00040004 },      .{ 0x2, 0x00020002 },      .{ 0x1, 0x00010001 },
    .{ 0x40000, 0x00004000 },  .{ 0x200, 0x00800200 },    .{ 0x100, 0x00400100 },
    .{ 0x20000, 0x00002000 },  .{ 0x10000, 0x00001000 },
};
/// The same for SSE, or ARM.
const sse_codes: []const Pair = &.{
    .{ 0x10, 0x10000010 },      .{ denormal, 0x20000020 },  .{ 0x8, 0x08000008 },
    .{ 0x4, 0x04000004 },       .{ 0x2, 0x02000002 },       .{ 0x1, 0x01000001 },
    .{ 0x200, 0x80000200 },     .{ 0x100, 0x40000100 },     .{ 0x1000000, 0x00000400 },
    .{ 0x2000000, 0x00000800 },
};

/// Puts words of the x87 and SSE in a word of a fenv_t. ARM has only the second one, which differs
/// from Windows' bits in that denormals are 0x20.
fn encode(one: u32, other: u32) u32 {
    if (is_x86) return translate(x87_codes, 0, one) | translate(sse_codes, 0, other);
    return if (other & denormal != 0) (other & ~@as(u32, denormal)) | 0x20 else other;
}

/// Null if `encode` cannot have made it.
fn decode(code: u32) ?[2]u32 {
    if (is_x86) {
        const one = translate(x87_codes, 1, code);
        const other = translate(sse_codes, 1, code);
        return if (encode(one, other) == code) .{ one, other } else null;
    }
    const word = if (code & 0x20 != 0) (code & ~@as(u32, 0x20)) | denormal else code;
    return .{ word, word };
}

fn encodeFlags(excepts: c_int) u32 {
    const bits: u32 = @bitCast(excepts & all_exceptions);
    return if (is_x86) encode(bits, bits) else encode(0, bits);
}

fn readFlags(mask: u32) u32 {
    if (!is_x86) return encode(0, arm.status() & mask);
    return encode(x87.status() & mask, if (has_sse) sse.status() & mask else 0);
}

fn fegetenv(env: *Env) callconv(.c) c_int {
    env.* = .{
        .control = if (!is_x86)
            encode(0, arm.control())
        else
            encode(x87.control(), if (has_sse) sse.control() else 0),
        .status = readFlags(~@as(u32, 0)),
    };
    return 0;
}

fn fesetenv(env: *const Env) callconv(.c) c_int {
    if (env.control == 0 and env.status == 0) {
        _fpreset();
        return 0;
    }
    const control = decode(env.control) orelse return 1;
    const status = decode(env.status) orelse return 1;
    const all = ~@as(u32, 0);
    if (is_x86) {
        _ = x87.change(control[0], all, status[0]);
        if (has_sse) _ = sse.change(control[1], all, status[1]);
    } else {
        _ = arm.change(control[1], all, status[1]);
    }
    return 0;
}

fn feholdexcept(env: *Env) callconv(.c) c_int {
    _ = fegetenv(env);
    return feclearexcept(all_exceptions);
}

fn feupdateenv(env: *const Env) callconv(.c) c_int {
    const raised = fetestexcept(all_exceptions);
    return @intFromBool(fesetenv(env) != 0 or feraiseexcept(raised) != 0);
}

fn feclearexcept(excepts: c_int) callconv(.c) c_int {
    var env: Env = undefined;
    _ = fegetenv(&env);
    env.status &= ~encodeFlags(excepts);
    return fesetenv(&env);
}

fn feraiseexcept(excepts: c_int) callconv(.c) c_int {
    var env: Env = undefined;
    _ = fegetenv(&env);
    env.status |= encodeFlags(excepts);
    _ = fesetenv(&env);
    // Here the x87 traps, if it shall.
    if (is_x86) asm volatile ("fwait");
    return 0;
}

fn fetestexcept(excepts: c_int) callconv(.c) c_int {
    return @as(c_int, @bitCast(statusWord())) & excepts;
}

fn fegetexceptflag(flags: *c_ulong, excepts: c_int) callconv(.c) c_int {
    flags.* = readFlags(@bitCast(excepts));
    return 0;
}

fn fesetexceptflag(flags: *const c_ulong, excepts: c_int) callconv(.c) c_int {
    if (excepts & all_exceptions == 0) return 0;
    const mask = encodeFlags(excepts);
    var env: Env = undefined;
    _ = fegetenv(&env);
    env.status = (env.status & ~mask) | (flags.* & mask);
    return fesetenv(&env);
}

fn fegetround() callconv(.c) c_int {
    return @intCast(controlWord(0, 0) & rounding_mask);
}

fn fesetround(mode: c_int) callconv(.c) c_int {
    const bits: u32 = @bitCast(mode);
    if (bits & ~rounding_mask != 0) return 1;
    _ = controlWord(bits, rounding_mask);
    return 0;
}

/// The exceptions that trap.
fn fegetexcept() callconv(.c) c_int {
    return @as(c_int, @bitCast(~controlWord(0, 0))) & all_exceptions;
}

fn feenableexcept(excepts: c_int) callconv(.c) c_int {
    return setTraps(excepts, 0);
}

fn fedisableexcept(excepts: c_int) callconv(.c) c_int {
    return setTraps(excepts, excepts);
}

/// Returns the exceptions that trapped before.
fn setTraps(excepts: c_int, masked: c_int) c_int {
    if (excepts & ~all_exceptions != 0) return -1;
    const old = fegetexcept();
    _ = controlWord(@bitCast(masked), @bitCast(excepts));
    return old;
}

test "fenv_t" {
    if (!is_x86) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0x3f3f003f, encode(exception_mask, exception_mask));
    try expectEqual([2]u32{ exception_mask | 0x10000, exception_mask }, decode(0x3f3f103f).?);
    try expectEqual([2]u32{ 0x200, 0x100 }, decode(encode(0x200, 0x100)).?);
    // An exception of neither unit.
    try expectEqual(null, decode(0x10));
}

test "control words" {
    if (!is_x86) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(exception_mask, x87.decodeControl(0x37f));
    try expectEqual(0x33f, x87.encodeControl(exception_mask));
    try expectEqual(exception_mask | 0x100 | 0x10000, x87.decodeControl(0x63f));
    try expectEqual(0x63f, x87.encodeControl(exception_mask | 0x100 | 0x10000));
    try expectEqual(exception_mask, sse.decodeControl(0x1f80));
    try expectEqual(0x1f80, sse.encodeControl(exception_mask));
    try expectEqual(0xffc0, sse.encodeControl(exception_mask | 0x1000000 | 0x300));
}
