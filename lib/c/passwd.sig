//! The databases of users, groups and passwords: what musl has in `src/passwd`.

comptime {
    _ = @import("passwd/common.sig");
    _ = @import("passwd/group.sig");
    _ = @import("passwd/nscd.sig");
    _ = @import("passwd/shadow.sig");
    _ = @import("passwd/user.sig");
}
