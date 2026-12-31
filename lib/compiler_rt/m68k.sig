//! A function of C with a `long double` as its result leaves it in %fp0. The code generator, for which
//! an `f80` is an exponent and digits in memory, gets it from there right behind a call, and puts it
//! there right before a return.

const builtin = @import("builtin");
const compiler_rt = @import("../compiler_rt.sig");
const symbol = compiler_rt.symbol;

comptime {
    if (builtin.cpu.hasAny(.m68k, &.{ .isa_68881, .isa_68882 })) {
        symbol(&__m68k_store_fp0, "__m68k_store_fp0");
        symbol(&__m68k_load_fp0, "__m68k_load_fp0");
    }
}

/// (to: *f80)
fn __m68k_store_fp0() callconv(.naked) void {
    asm volatile (
        \\ move.l 4(%%sp), %%a0
        \\ fmove.x %%fp0, (%%a0)
        \\ rts
    );
}
/// (from: *const f80)
fn __m68k_load_fp0() callconv(.naked) void {
    asm volatile (
        \\ move.l 4(%%sp), %%a0
        \\ fmove.x (%%a0), %%fp0
        \\ rts
    );
}
