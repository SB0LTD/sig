const sig_build = @import("sig_build");

// This function does not build anything itself: it declares steps, and
// `sig build` then runs the ones you ask for, several at once.
//
//   sig build                          every step
//   sig build _NAME                    one step; the program is sig-out/bin/_NAME
//   sig build test                     the tests
//   sig build -Doptimize=ReleaseFast   Debug, ReleaseSafe, ReleaseFast, ReleaseSmall
//   sig build -Dtarget=aarch64-linux   build for another machine
//   sig build --help                   all steps and options
pub fn build(ctx: *sig_build.Build_Context) !void {
    // The allocator-free Sig library ships with the compiler.
    var path_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const sig_path = try joinPath(&path_buf, ctx.sig_lib_dir[0..ctx.sig_lib_dir_len], "/sig/sig.sig");

    // The project's own code lives in src/root.sig. Other files reach it with
    // `@import("lib")`, and it reaches the Sig library with `@import("sig")`.
    const lib = try ctx.addModule("lib", "src/root.sig");
    try ctx.addImport(lib, "sig", sig_path);

    _ = try ctx.addCompileStep(.{
        .source_path = "src/main.sig",
        .output_name = "_NAME",
        .cache_dir = "",
        .imports = &.{try import("lib", "src/root.sig")},
        .compiler_path = "",
    });

    _ = try ctx.addTestStep(.{
        .name = "test",
        .source_path = "src/root.sig",
        .imports = &.{try import("sig", sig_path)},
    });
}

fn import(name: []const u8, path: []const u8) !sig_build.Import_Entry {
    var entry: sig_build.Import_Entry = .{ .name_len = name.len, .path_len = path.len };
    if (name.len > entry.name.len or path.len > entry.path.len) return error.BufferTooSmall;
    @memcpy(entry.name[0..name.len], name);
    @memcpy(entry.path[0..path.len], path);
    return entry;
}

fn joinPath(buf: []u8, dir: []const u8, rest: []const u8) ![]const u8 {
    if (dir.len + rest.len > buf.len) return error.BufferTooSmall;
    @memcpy(buf[0..dir.len], dir);
    @memcpy(buf[dir.len..][0..rest.len], rest);
    return buf[0 .. dir.len + rest.len];
}
