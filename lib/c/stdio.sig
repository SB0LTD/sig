//! musl's `src/stdio`, and from `src/internal` what reads numbers from streams.

comptime {
    _ = @import("stdio/impl.sig");
    _ = @import("stdio/core.sig");
    _ = @import("stdio/chars.sig");
    _ = @import("stdio/special.sig");
    _ = @import("stdio/printf.sig");
    _ = @import("stdio/scan.sig");
    _ = @import("stdio/scanf.sig");
}
