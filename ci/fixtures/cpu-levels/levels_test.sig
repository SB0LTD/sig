//! The same level objects linked into a test: `sig build cpu-levels-test`.
const std = @import("std");
const sig = @import("sig");
const dispatch = @import("dispatch.sig");

var values: [4099]u32 = undefined;

test "every level this machine can execute gives the scalar result" {
    dispatch.fill(&values, 0x2545_f491);
    const usable = sig.cpu.detect();
    var executed: usize = 0;
    // Lengths around the 16-lane block size exercise the scalar tail.
    for ([_]usize{ 0, 1, 15, 16, 17, 4096, values.len }) |len| {
        for ([_]u32{ 0, 1 << 31, 0xffff_ffff }) |threshold| {
            const sum = dispatch.referenceMaskedSum(values[0..len], threshold);
            const count = dispatch.referenceCountAbove(values[0..len], threshold);
            for (&dispatch.built) |*kernels| {
                const usable_kernels = dispatch.usableKernels(kernels.level, usable) orelse continue;
                try std.testing.expectEqual(sum, usable_kernels.masked_sum(&values, len, threshold));
                try std.testing.expectEqual(count, usable_kernels.count_above(&values, len, threshold));
                executed += 1;
            }
        }
    }
    try std.testing.expect(executed > 0);
}

test "the dispatcher selects the highest built level the machine includes, never one above" {
    for ([_]dispatch.Level{ .baseline, .v2, .v3, .v4 }) |usable| {
        const selected = dispatch.select(usable);
        try std.testing.expect(usable.includes(selected.level));
        for (&dispatch.built) |*kernels| {
            // Nothing built and usable is better than the selection.
            if (usable.includes(kernels.level)) try std.testing.expect(selected.level.includes(kernels.level));
            // A level above the machine's is never handed out.
            if (!usable.includes(kernels.level)) try std.testing.expect(dispatch.usableKernels(kernels.level, usable) == null);
        }
    }
    try std.testing.expectEqual(dispatch.Level.baseline, dispatch.select(.baseline).level);
}
