const builtin = @import("builtin");

const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const errno = @import("../../c.sig").errno;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&unameLinux, "uname");
    }
}

fn unameLinux(uts: *std.os.linux.utsname) callconv(.c) c_int {
    return errno(std.os.linux.uname(uts));
}
