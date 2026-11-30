//! Steps for asking `sig build` for many steps at once (run.sh).
//!
//!   step-00 .. step-39   each prints "ran <name>" when it runs
//!   options              prints the -D options, -j and --prefix the build
//!                        host received
const sig_build = @import("sig_build");

const STEP_COUNT = 40;

fn report(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const entry = &ctx.build_ctx.steps.entries[ctx.step_handle];
    sig_build.printMsg(ctx.io, "ran {s}", .{entry.name[0..entry.name_len]});
}

fn options(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const build_ctx = ctx.build_ctx;
    const marker = sig_build.getOption([]const u8, &build_ctx.options, "marker") orelse "(none)";
    const last = sig_build.getOption([]const u8, &build_ctx.options, "k29") orelse "(none)";
    sig_build.printMsg(ctx.io, "options: marker={s}, k29={s}, {d} options, {d} threads", .{
        marker,
        last,
        build_ctx.options.len,
        build_ctx.thread_count,
    });
    sig_build.printMsg(ctx.io, "install prefix: {s}", .{build_ctx.install_prefix[0..build_ctx.install_prefix_len]});
}

pub fn build(ctx: *sig_build.Build_Context) !void {
    for (0..STEP_COUNT) |index| {
        const name = [_]u8{ 's', 't', 'e', 'p', '-', @intCast('0' + index / 10), @intCast('0' + index % 10) };
        _ = try ctx.addStep(&name, "prints its name", &report);
    }
    _ = try ctx.addStep("options", "prints the options the build host received", &options);
}
