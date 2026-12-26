//! Programs of one build with an optimize mode, or a target, of their own.
//! run.sh builds them and asks each program what it was compiled as.
const sig_build = @import("sig_build");

pub fn build(ctx: *sig_build.Build_Context) !void {
    // No mode of its own: the build's (-Doptimize).
    _ = try ctx.addCompileStep(.{
        .source_path = "probe.sig",
        .output_name = "app",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .imports = &.{},
        .compiler_path = "",
    });
    // The same source in a mode of its own, whatever the build's is. The
    // -Dengine option changes it, as an edit of build.sig would.
    _ = try ctx.addCompileStep(.{
        .source_path = "probe.sig",
        .output_name = "engine",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.option(sig_build.Optimize_Mode, "engine", "optimize mode of the engine") orelse .ReleaseFast,
        .imports = &.{},
        .compiler_path = "",
    });
    // A target of its own.
    const wasm = try sig_build.Target_Triple.parse("wasm32-wasi");
    _ = try ctx.addCompileStep(.{
        .source_path = "empty.sig",
        .output_name = "web",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = .ReleaseSmall,
        .target = &wasm,
        .imports = &.{},
        .compiler_path = "",
    });
}
