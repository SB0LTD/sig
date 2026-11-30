//! One kernel compiled for every CPU feature level of the target architecture,
//! all of them linked into one executable (and one test) that picks a level at
//! startup. See doc/build-cpu-levels.md.
const sig_build = @import("sig_build");

const Level = struct {
    /// Level name: the suffix of the kernel's entry points.
    name: []const u8,
    /// CPU model the level is compiled for (-mcpu).
    cpu: []const u8,
};

/// x86-64 has the four psABI levels; every other architecture builds its
/// baseline only. main.sig and levels_test.sig declare the same set.
const x86_64_levels = [_]Level{
    .{ .name = "baseline", .cpu = "x86_64" },
    .{ .name = "v2", .cpu = "x86_64_v2" },
    .{ .name = "v3", .cpu = "x86_64_v3" },
    .{ .name = "v4", .cpu = "x86_64_v4" },
};
const baseline_only = [_]Level{.{ .name = "baseline", .cpu = "baseline" }};

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

fn importEntry(name: []const u8, path: []const u8) sig_build.SigError!sig_build.Import_Entry {
    var entry: sig_build.Import_Entry = .{};
    if (name.len > entry.name.len or path.len > entry.path.len) return error.BufferTooSmall;
    @memcpy(entry.name[0..name.len], name);
    entry.name_len = name.len;
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    return entry;
}

pub fn build(ctx: *sig_build.Build_Context) !void {
    const x86_64 = same(ctx.targetArch(), "x86_64");
    const levels: []const Level = if (x86_64) &x86_64_levels else &baseline_only;

    // The executable and the test use sig.cpu (lib/sig) to detect the level.
    var sig_path_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const sig_path = try sig_build.pathJoin(&sig_path_buf, &.{ ctx.sig_lib_dir[0..ctx.sig_lib_dir_len], "sig", "sig.sig" });
    const imports = [_]sig_build.Import_Entry{try importEntry("sig", sig_path)};

    const exe = try ctx.addCompileStep(.{
        .source_path = "main.sig",
        .output_name = "cpu-levels",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .imports = &imports,
        .compiler_path = "",
    });
    const unit = try ctx.addTestStep(.{
        .name = "cpu-levels-test",
        .source_path = "levels_test.sig",
        .imports = &imports,
    });

    for (levels) |level| {
        var name_buf: [sig_build.NAME_BUF_SIZE]u8 = undefined;
        const prefix = "kernel-";
        @memcpy(name_buf[0..prefix.len], prefix);
        @memcpy(name_buf[prefix.len..][0..level.name.len], level.name);
        const object = try ctx.addObjectStep(.{
            .name = name_buf[0 .. prefix.len + level.name.len],
            .source_path = "kernel.sig",
            .cpu = level.cpu,
            .level = level.name,
            .optimize = .ReleaseFast,
        });
        try ctx.linkObject(exe, object);
        try ctx.linkObject(unit, object);
    }

    // Two deliberate mistakes, for the checks that must catch them.
    if (ctx.option([]const u8, "break", "symbols | arch: make the build fail on purpose")) |what| {
        if (same(what, "symbols")) {
            // An object that defines a global without its level suffix.
            _ = try ctx.addObjectStep(.{ .name = "kernel-dirty", .source_path = "dirty_kernel.sig", .cpu = "baseline", .level = "dirty" });
        } else if (same(what, "arch")) {
            // A level of another architecture.
            _ = try ctx.addObjectStep(.{
                .name = "kernel-foreign",
                .source_path = "kernel.sig",
                .cpu = if (x86_64) "apple_m1" else "x86_64_v3",
                .level = "foreign",
            });
        } else return error.BufferTooSmall;
    }
}
