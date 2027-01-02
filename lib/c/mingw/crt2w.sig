//! `crt2.obj` for programs with `wmain` or `wWinMain`.

pub const panic = @import("std").debug.no_panic;
pub const is_unicode = true;

comptime {
    _ = @import("crt2.sig");
}
