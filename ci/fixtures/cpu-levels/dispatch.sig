//! The dispatch pattern: one table of entry points per level, one table chosen
//! once at startup from what the machine can execute.
const builtin = @import("builtin");
const sig = @import("sig");

pub const Level = sig.cpu.Level;

pub const MaskedSum = *const fn (values: [*]const u32, len: usize, threshold: u32) callconv(.c) u64;
pub const CountAbove = *const fn (values: [*]const u32, len: usize, threshold: u32) callconv(.c) u64;

/// The entry points of one level.
pub const Kernels = struct {
    level: Level,
    masked_sum: MaskedSum,
    count_above: CountAbove,
};

/// The symbols kernel.sig exports for `level`: "<entry>_<level>".
fn kernelsOf(comptime level: Level) Kernels {
    const suffix = "_" ++ @tagName(level);
    return .{
        .level = level,
        .masked_sum = @extern(MaskedSum, .{ .name = "masked_sum" ++ suffix }),
        .count_above = @extern(CountAbove, .{ .name = "count_above" ++ suffix }),
    };
}

/// Every level build.sig built for this architecture, lowest first.
pub const built = switch (builtin.cpu.arch) {
    .x86_64 => [_]Kernels{ kernelsOf(.baseline), kernelsOf(.v2), kernelsOf(.v3), kernelsOf(.v4) },
    else => [_]Kernels{kernelsOf(.baseline)},
};

/// The highest built level that `usable` includes. The baseline is always
/// built and always usable.
pub fn select(usable: Level) *const Kernels {
    var best: *const Kernels = &built[0];
    for (&built) |*kernels| {
        if (usable.includes(kernels.level)) best = kernels;
    }
    return best;
}

/// The kernels of exactly `level`, or null when `usable` does not include it:
/// the only way this program reaches a level other than the selected one.
pub fn usableKernels(level: Level, usable: Level) ?*const Kernels {
    if (!usable.includes(level)) return null;
    for (&built) |*kernels| {
        if (kernels.level == level) return kernels;
    }
    return null;
}

/// The same results computed one value at a time, compiled for the baseline.
pub fn referenceMaskedSum(values: []const u32, threshold: u32) u64 {
    var total: u64 = 0;
    for (values) |value| {
        if (value > threshold) total +%= value;
    }
    return total;
}

pub fn referenceCountAbove(values: []const u32, threshold: u32) u64 {
    var count: u64 = 0;
    for (values) |value| {
        if (value > threshold) count += 1;
    }
    return count;
}

/// Deterministic test data (xorshift32).
pub fn fill(values: []u32, seed: u32) void {
    var state = seed;
    for (values) |*value| {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        value.* = state;
    }
}
