const sig_build = @import("sig_build");

pub fn build(ctx: *sig_build.Build_Context) !void {
    const E = enum { one, two, three };
    if (ctx.option(bool, "bool_true", "t") != true) return error.Unexpected;
    if (ctx.option(bool, "bool_false", "f") != false) return error.Unexpected;
    if (ctx.option(u32, "int", "i") != 1234) return error.Unexpected;
    if (ctx.option(E, "e", "e") != .two) return error.Unexpected;
    const string = ctx.option([]const u8, "string", "s") orelse return error.Unexpected;
    if (!eql(string, "hello")) return error.Unexpected;
    if (ctx.option(u32, "missing", "m") != null) return error.Unexpected;

    _ = try ctx.addTestStep(.{ .name = "test", .source_path = "src/main.sig", .imports = &.{} });
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
