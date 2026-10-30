pub fn addCases(ctx: *LinkContext) void {
    switch (ctx.target.result.os.tag) {
        .windows => @import("link/windows.sig").addCases(ctx),
        .linux => @import("link/linux.sig").addCases(ctx),
        else => unreachable, // nothing else in the matrix yet
    }
}

const LinkContext = @import("tests.sig").LinkContext;
const std = @import("std");
