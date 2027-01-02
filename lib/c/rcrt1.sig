//! `rcrt1.o`: starts a static program that is position-independent.

pub const panic = @import("std").debug.no_panic;
pub const relocates_itself = true;

comptime {
    _ = @import("crt.sig");
}
