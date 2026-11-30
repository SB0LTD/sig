//! Runs the kernel at every CPU feature level this machine can execute,
//! requires identical results from all of them, and reports the level the
//! dispatcher selected.
//!
//!   cpu-levels [--cap=<level>] [--expect=<level>] [--expect-detected=<level>]
//!
//! --cap lowers the usable level (to exercise the dispatcher on a capable
//! machine); --expect fails unless the dispatcher selected that level;
//! --expect-detected fails unless the machine itself was detected at that
//! level (CI compares it with the operating system's own report).
const std = @import("std");
const builtin = @import("builtin");
const sig = @import("sig");
const dispatch = @import("dispatch.sig");

const Level = dispatch.Level;
const io: sig.io.Io = .{};

const element_count = 1 << 20;
const repetitions = 9;
var values: [element_count]u32 = undefined;

/// The table every call goes through, set once at startup.
var active: *const dispatch.Kernels = &dispatch.built[0];

fn fail(comptime format: []const u8, args: anytype) noreturn {
    sig.io.print(io, "FAIL: " ++ format ++ "\n", args);
    sig.io.print(io, "RESULT: FAIL\n", .{});
    sig.process.exit(1);
}

fn levelArg(arg: []const u8, comptime option: []const u8) ?Level {
    if (!sig.mem.startsWith(u8, arg, option)) return null;
    return Level.parse(arg[option.len..]) orelse fail("{s} needs baseline, v2, v3 or v4", .{option});
}

/// The level this executable itself was compiled for (-Dcpu).
fn compiledLevel() Level {
    if (builtin.cpu.arch != .x86_64) return .baseline;
    const x86 = std.Target.x86;
    const features = builtin.cpu.features;
    if (x86.featureSetHasAll(features, .{ .avx512f, .avx512bw, .avx512cd, .avx512dq, .avx512vl })) return .v4;
    if (x86.featureSetHasAll(features, .{ .avx2, .bmi, .bmi2, .f16c, .fma, .lzcnt, .movbe })) return .v3;
    if (x86.featureSetHasAll(features, .{ .cx16, .popcnt, .sahf, .sse4_2, .ssse3 })) return .v2;
    return .baseline;
}

const windows = struct {
    extern "kernel32" fn GetEnabledXStateFeatures() callconv(.winapi) u64;
};

/// What the operating system itself says about the register state it saves,
/// where it can be asked directly: an answer independent of XGETBV.
fn checkAgainstSystem(detected: Level) void {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64) return;
    const enabled = windows.GetEnabledXStateFeatures();
    sig.io.print(io, "system: enabled extended state 0x{x}\n", .{enabled});
    const avx_state = enabled & 0x4 != 0;
    const avx512_state = enabled & 0xe0 == 0xe0;
    if (detected.includes(.v3) and !avx_state) fail("detected {s}, but Windows does not save AVX state", .{detected.name()});
    if (detected.includes(.v4) and !avx512_state) fail("detected v4, but Windows does not save AVX-512 state", .{});
}

pub fn main(init: std.process.Init) void {
    var cap: Level = .v4;
    var expect_selected: ?Level = null;
    var expect_detected: ?Level = null;
    var argv_buf: [4096]u8 = undefined;
    var args = sig.process.Argv_Iterator.init(init.minimal.args.vector, &argv_buf);
    _ = args.next() catch null;
    while (args.next() catch null) |arg| {
        if (levelArg(arg, "--cap=")) |level| {
            cap = level;
        } else if (levelArg(arg, "--expect=")) |level| {
            expect_selected = level;
        } else if (levelArg(arg, "--expect-detected=")) |level| {
            expect_detected = level;
        } else fail("unknown argument '{s}'", .{arg});
    }

    const detected = sig.cpu.detect();
    const usable: Level = if (detected.includes(cap)) cap else detected;
    sig.io.print(io, "architecture: {s}\n", .{@tagName(builtin.cpu.arch)});
    sig.io.print(io, "compiled for: {s}\n", .{compiledLevel().name()});
    sig.io.print(io, "detected: {s}\n", .{detected.name()});
    sig.io.print(io, "usable: {s}\n", .{usable.name()});
    checkAgainstSystem(detected);
    if (!detected.includes(compiledLevel())) fail("this executable needs {s}", .{compiledLevel().name()});

    // Startup: choose the function table once.
    active = dispatch.select(usable);
    sig.io.print(io, "selected: {s}\n", .{active.level.name()});
    if (!usable.includes(active.level)) fail("the dispatcher selected {s}, above the usable level {s}", .{ active.level.name(), usable.name() });

    dispatch.fill(&values, 0x9e37_79b9);
    const threshold: u32 = 0x8000_0000;
    const expected_sum = dispatch.referenceMaskedSum(&values, threshold);
    const expected_count = dispatch.referenceCountAbove(&values, threshold);
    sig.io.print(io, "reference: sum {d}, count {d} over {d} values\n", .{ expected_sum, expected_count, values.len });

    var executed: usize = 0;
    var refused: usize = 0;
    for (&dispatch.built) |*built| {
        const kernels = dispatch.usableKernels(built.level, usable) orelse {
            // Above this machine: the entry points are in the executable but
            // must never be reached.
            refused += 1;
            sig.io.print(io, "level {s}: above the usable level, not called\n", .{built.level.name()});
            continue;
        };
        if (!usable.includes(kernels.level)) fail("level {s} was handed out above the usable level", .{kernels.level.name()});
        var best_ns: i64 = 0x7fff_ffff_ffff_ffff;
        for (0..repetitions) |_| {
            const start = sig.io.Clock.awake.now(io).nanoseconds;
            const sum = kernels.masked_sum(&values, values.len, threshold);
            const elapsed = sig.io.Clock.awake.now(io).nanoseconds - start;
            if (sum != expected_sum) fail("level {s}: sum {d}, expected {d}", .{ kernels.level.name(), sum, expected_sum });
            if (elapsed < best_ns) best_ns = elapsed;
        }
        const count = kernels.count_above(&values, values.len, threshold);
        if (count != expected_count) fail("level {s}: count {d}, expected {d}", .{ kernels.level.name(), count, expected_count });
        // An unaligned start and a length that leaves a scalar tail.
        const tail_sum = kernels.masked_sum(values[3..].ptr, 1021, 12345);
        if (tail_sum != dispatch.referenceMaskedSum(values[3..][0..1021], 12345)) fail("level {s}: wrong sum on an unaligned block", .{kernels.level.name()});
        executed += 1;
        sig.io.print(io, "level {s}: ok, masked sum over {d} values in {d} us\n", .{ kernels.level.name(), values.len, @divTrunc(best_ns, 1000) });
    }

    // The dispatched call, as an engine makes it.
    if (active.masked_sum(&values, values.len, threshold) != expected_sum) fail("the selected level gave a different sum", .{});

    sig.io.print(io, "levels: {d} built, {d} executed, {d} not usable here\n", .{ dispatch.built.len, executed, refused });
    if (executed + refused != dispatch.built.len or executed == 0) fail("levels unaccounted for", .{});
    if (expect_detected) |level| {
        if (level != detected) fail("detected {s}, expected {s}", .{ detected.name(), level.name() });
    }
    if (expect_selected) |level| {
        if (level != active.level) fail("selected {s}, expected {s}", .{ active.level.name(), level.name() });
    }
    sig.io.print(io, "RESULT: PASS\n", .{});
}
