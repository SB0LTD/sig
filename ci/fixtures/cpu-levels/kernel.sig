//! One kernel source, compiled once per CPU feature level by build.sig.
//!
//! The object step gives this module an import named "cpu_level"; its `name`
//! ("baseline", "v2", "v3", "v4") becomes the suffix of the entry points, so
//! the four objects built from this one file define four distinct sets of
//! symbols and link into one executable.
//!
//! The entry points are the level boundary. They use the C calling convention
//! and take pointers, lengths and scalars only: a vector passed by value, an
//! error union or an optional would be laid out or passed differently by a
//! caller compiled for another level. They are also coarse: one call scans a
//! whole block, so the indirect call is paid once per scan, not once per row.
const level = @import("cpu_level");

const lanes = 16;
const Values = @Vector(lanes, u32);
const Sums = @Vector(lanes, u64);

/// Sum of the values greater than `threshold` (wrapping).
fn maskedSum(values: [*]const u32, len: usize, threshold: u32) callconv(.c) u64 {
    const limit: Values = @splat(threshold);
    const zero: Values = @splat(0);
    var sums: Sums = @splat(0);
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const block: Values = values[i..][0..lanes].*;
        sums +%= @as(Sums, @select(u32, block > limit, block, zero));
    }
    var total: u64 = @reduce(.Add, sums);
    while (i < len) : (i += 1) {
        if (values[i] > threshold) total +%= values[i];
    }
    return total;
}

/// Number of values greater than `threshold`.
fn countAbove(values: [*]const u32, len: usize, threshold: u32) callconv(.c) u64 {
    const limit: Values = @splat(threshold);
    var count: u64 = 0;
    var i: usize = 0;
    while (i + lanes <= len) : (i += lanes) {
        const block: Values = values[i..][0..lanes].*;
        count += @popCount(@as(u16, @bitCast(block > limit)));
    }
    while (i < len) : (i += 1) {
        if (values[i] > threshold) count += 1;
    }
    return count;
}

comptime {
    @export(&maskedSum, .{ .name = "masked_sum_" ++ level.name });
    @export(&countAbove, .{ .name = "count_above_" ++ level.name });
}
