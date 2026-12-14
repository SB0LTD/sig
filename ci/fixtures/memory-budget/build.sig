//! Steps that show what the memory budget of `sig build` does
//! (doc/build-memory-budget.md). run.sh builds them under different budgets.
//!
//!   overlap-check   hold-a and hold-b declare 600 MiB each. Each waits a while
//!                   to see the other running; -Dexpect=serial|overlap says
//!                   which outcome the budget must produce.
//!   live-check      hog-big declares 16 MiB but its child holds 300 MiB; late
//!                   (200 MiB) becomes ready while it runs.
//!                   -Dexpect-live=held|free says whether late must wait for it.
//!   units           two test steps with nothing declared: the estimates come
//!                   from the defaults, then from what was measured.
//!   hog-fail        a step whose child holds 300 MiB and which then fails:
//!                   its peak is measured and kept all the same.
//!   hogs            four steps whose children hold 300 MiB for 3 seconds, with
//!                   nothing declared: a build to time with and without a budget.
//!   shared-hold     declares 600 MiB and runs until the file -Drelease exists
//!                   (at most 120 s), then writes the file -Dmarker. run.sh
//!                   starts it in one build ...
//!   shared-late     ... and this, declaring 600 MiB, in a second build beside
//!                   it: -Dexpect-shared=held|free says whether it must wait
//!                   for the first build's step (the marker exists at its start).
const std = @import("std");
const builtin = @import("builtin");
const sig_build = @import("sig_build");

const MIB = sig_build.memory_budget.MIB;
const GIB = sig_build.memory_budget.GIB;

var active: std.atomic.Value(u32) = .init(0);
var saw_other: [2]std.atomic.Value(bool) = .{ .init(false), .init(false) };
var hog_running: std.atomic.Value(bool) = .init(false);
var late_ran_beside_hog: std.atomic.Value(bool) = .init(false);

fn elapsedMs(ctx: *sig_build.Step_Context, start_ns: i64) i64 {
    return @divTrunc(sig_build.sig_io.Clock.awake.now(ctx.io).nanoseconds - start_ns, 1_000_000);
}

/// Run until the other holder is seen running too, at most 1.5 seconds.
fn hold(ctx: *sig_build.Step_Context, index: usize) void {
    const start = sig_build.sig_io.Clock.awake.now(ctx.io).nanoseconds;
    _ = active.fetchAdd(1, .seq_cst);
    while (elapsedMs(ctx, start) < 1500) {
        if (active.load(.seq_cst) == 2) {
            saw_other[index].store(true, .seq_cst);
            break;
        }
        std.atomic.spinLoopHint();
    }
    // Stay long enough for the other to see this one.
    while (elapsedMs(ctx, start) < 300) std.atomic.spinLoopHint();
    _ = active.fetchSub(1, .seq_cst);
}

fn holdA(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    hold(ctx, 0);
}

fn holdB(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    hold(ctx, 1);
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn overlapCheck(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const together = saw_other[0].load(.seq_cst) and saw_other[1].load(.seq_cst);
    const apart = !saw_other[0].load(.seq_cst) and !saw_other[1].load(.seq_cst);
    sig_build.printMsg(ctx.io, "overlap-check: hold-a and hold-b ran {s}", .{if (together) "together" else if (apart) "one after the other" else "inconsistently"});
    const expected = ctx.build_ctx.option([]const u8, "expect", "serial or overlap") orelse return;
    const ok = (same(expected, "serial") and apart) or (same(expected, "overlap") and together);
    if (!ok) {
        sig_build.printMsg(ctx.io, "overlap-check: expected {s}", .{expected});
        return error.QuotaExceeded;
    }
}

/// Run the hog as a child of the calling step: `mib` resident for `ms`.
fn runHog(ctx: *sig_build.Step_Context, mib: []const u8, ms: []const u8) sig_build.SigError!void {
    const build_ctx = ctx.build_ctx;
    var path_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const hog = try sig_build.pathJoin(&path_buf, &.{
        build_ctx.install_prefix[0..build_ctx.install_prefix_len],
        "bin",
        if (builtin.os.tag == .windows) "hog.exe" else "hog",
    });
    var cmd: sig_build.Command_Buffer = .{};
    try cmd.appendArg(hog);
    try cmd.appendArg(mib);
    try cmd.appendArg(ms);
    var stderr_buf: [sig_build.STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = try sig_build.runCommand(&cmd, &stderr_buf, &stderr_len, ctx.io);
    if (exit_code != 0) return error.QuotaExceeded;
}

/// 300 MiB resident for 4 seconds.
fn hogBig(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    hog_running.store(true, .seq_cst);
    defer hog_running.store(false, .seq_cst);
    try runHog(ctx, "300", "4000");
}

/// 300 MiB for 3 seconds.
fn hogStep(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    try runHog(ctx, "300", "3000");
}

/// 300 MiB for half a second, then the step fails.
fn hogFail(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    try runHog(ctx, "300", "500");
    return error.QuotaExceeded;
}

/// Two seconds without a child: time for the hog's memory to be sampled.
fn pause(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const start = sig_build.sig_io.Clock.awake.now(ctx.io).nanoseconds;
    while (elapsedMs(ctx, start) < 2000) std.atomic.spinLoopHint();
}

fn late(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    _ = ctx;
    late_ran_beside_hog.store(hog_running.load(.seq_cst), .seq_cst);
}

fn liveCheck(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const beside = late_ran_beside_hog.load(.seq_cst);
    sig_build.printMsg(ctx.io, "live-check: late started {s}", .{if (beside) "while hog-big was running" else "after hog-big finished"});
    const expected = ctx.build_ctx.option([]const u8, "expect-live", "held or free") orelse return;
    const ok = (same(expected, "held") and !beside) or (same(expected, "free") and beside);
    if (!ok) {
        sig_build.printMsg(ctx.io, "live-check: expected {s}", .{expected});
        return error.QuotaExceeded;
    }
}

fn exists(ctx: *sig_build.Step_Context, path: []const u8) bool {
    const file = sig_build.sig_io.Dir.cwd().openFile(ctx.io, path, .{}) catch return false;
    file.close(ctx.io);
    return true;
}

/// Run until the -Drelease file exists (at most 120 seconds; at once without
/// the option), then create the -Dmarker file.
fn sharedHold(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const start = sig_build.sig_io.Clock.awake.now(ctx.io).nanoseconds;
    if (ctx.build_ctx.option([]const u8, "release", "file that ends shared-hold")) |release| {
        while (!exists(ctx, release)) {
            if (elapsedMs(ctx, start) > 120_000) return error.QuotaExceeded;
            var spin: u32 = 0;
            while (spin < 1_000_000) : (spin += 1) std.atomic.spinLoopHint();
        }
    }
    const marker = ctx.build_ctx.option([]const u8, "marker", "file shared-hold creates when done") orelse return;
    const file = sig_build.sig_io.Dir.cwd().createFile(ctx.io, marker, .{}) catch return error.QuotaExceeded;
    file.close(ctx.io);
}

fn sharedLate(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    const marker = ctx.build_ctx.option([]const u8, "marker", "file shared-hold creates when done") orelse return;
    const after = exists(ctx, marker);
    sig_build.printMsg(ctx.io, "shared-late: started {s}", .{if (after) "after the other build's step finished" else "while the other build's step was running"});
    const expected = ctx.build_ctx.option([]const u8, "expect-shared", "held or free") orelse return;
    const ok = (same(expected, "held") and after) or (same(expected, "free") and !after);
    if (!ok) {
        sig_build.printMsg(ctx.io, "shared-late: expected {s}", .{expected});
        return error.QuotaExceeded;
    }
}

fn nothing(ctx: *sig_build.Step_Context) sig_build.SigError!void {
    _ = ctx;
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
    // Declared peaks: the author knows these steps.
    const hold_a = try ctx.addStep("hold-a", "declares 600 MiB", &holdA);
    const hold_b = try ctx.addStep("hold-b", "declares 600 MiB", &holdB);
    try ctx.setStepMaxRss(hold_a, 600 * MIB);
    try ctx.setStepMaxRss(hold_b, 600 * MIB);
    const overlap_check = try ctx.addStep("overlap-check", "did hold-a and hold-b run together?", &overlapCheck);
    try ctx.addDependency(overlap_check, hold_a);
    try ctx.addDependency(overlap_check, hold_b);

    // A wrong declaration, corrected while the step runs.
    var sig_path_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const sig_path = try sig_build.pathJoin(&sig_path_buf, &.{ ctx.sig_lib_dir[0..ctx.sig_lib_dir_len], "sig", "sig.sig" });
    const hog_imports = [_]sig_build.Import_Entry{try importEntry("sig", sig_path)};
    const hog = try ctx.addCompileStep(.{
        .source_path = "hog.sig",
        .output_name = "hog",
        .cache_dir = ctx.cache_dir[0..ctx.cache_dir_len],
        .optimize = ctx.optimize,
        .target = null,
        .imports = &hog_imports,
        .compiler_path = "",
    });
    const hog_big = try ctx.addStep("hog-big", "declares 16 MiB, holds 300 MiB", &hogBig);
    const pause_step = try ctx.addStep("pause", "two seconds", &pause);
    const late_step = try ctx.addStep("late", "declares 200 MiB, ready while hog-big runs", &late);
    try ctx.setStepMaxRss(hog_big, 16 * MIB);
    try ctx.setStepMaxRss(pause_step, 16 * MIB);
    try ctx.setStepMaxRss(late_step, 200 * MIB);
    try ctx.addDependency(hog_big, hog);
    try ctx.addDependency(pause_step, hog);
    try ctx.addDependency(late_step, pause_step);
    const live_check = try ctx.addStep("live-check", "did late wait for hog-big?", &liveCheck);
    try ctx.addDependency(live_check, hog_big);
    try ctx.addDependency(live_check, late_step);

    // Four equal steps that know nothing about their memory until measured.
    const hogs = try ctx.addStep("hogs", "four 300 MiB children", &nothing);
    inline for (.{ "hog-1", "hog-2", "hog-3", "hog-4" }) |name| {
        const step = try ctx.addStep(name, "holds 300 MiB for 3 seconds", &hogStep);
        try ctx.addDependency(step, hog);
        try ctx.addDependency(hogs, step);
    }

    // One step for each of two builds that run side by side.
    const shared_hold = try ctx.addStep("shared-hold", "declares 600 MiB, runs until released", &sharedHold);
    const shared_late = try ctx.addStep("shared-late", "declares 600 MiB, started in a second build", &sharedLate);
    try ctx.setStepMaxRss(shared_hold, 600 * MIB);
    try ctx.setStepMaxRss(shared_late, 600 * MIB);

    // A step that fails after its child used memory.
    const hog_fail = try ctx.addStep("hog-fail", "holds 300 MiB, then fails", &hogFail);
    try ctx.addDependency(hog_fail, hog);

    // Nothing declared: estimated from the defaults, then from measurement.
    const unit_a = try ctx.addTestStep(.{ .name = "unit-a", .source_path = "unit_a.sig", .imports = &.{} });
    const unit_b = try ctx.addTestStep(.{ .name = "unit-b", .source_path = "unit_b.sig", .imports = &.{} });
    const units = try ctx.addStep("units", "both unit tests", &nothing);
    try ctx.addDependency(units, unit_a);
    try ctx.addDependency(units, unit_b);
    // The project's own default for compiler steps without a measurement.
    if (ctx.option(u64, "project-default-gib", "default estimate of compiler steps, in GiB")) |gib| {
        ctx.setDefaultStepMaxRss(gib * GIB);
    }
}
