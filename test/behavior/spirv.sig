const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

const Sampler = @SpirvType(.sampler);
const Image = @SpirvType(.{ .image = .{
    .usage = .{ .sampled = u32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .unknown,
    .arrayed = false,
    .multisampled = false,
    .access = .unknown,
} });
const SampledImage = @SpirvType(.{ .sampled_image = Image });
const StorageImage = @SpirvType(.{ .image = .{
    .usage = .{ .storage = u32 },
    .format = .unknown,
    .dim = .@"2d",
    .depth = .unknown,
    .arrayed = false,
    .multisampled = false,
    .access = .unknown,
} });
const RuntimeArray = @SpirvType(.{ .runtime_array = u32 });
const AccelerationStructure = @SpirvType(.acceleration_structure);
const RayQuery = @SpirvType(.ray_query);

const RuntimeArrayBuf = extern struct { e: RuntimeArray };

const sampler = @extern(*addrspace(.constant) const Sampler, .{
    .name = "sampler",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
});
const sampled_image = @extern(*addrspace(.constant) const SampledImage, .{
    .name = "sampled_image",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } },
});
const storage_image = @extern(*addrspace(.constant) const StorageImage, .{
    .name = "storage_image",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 2 } },
});
const runtime_array = @extern(*addrspace(.storage_buffer) const RuntimeArrayBuf, .{
    .name = "runtime_array",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 3 } },
});

test "@SpirvType" {
    if (builtin.cpu.arch.isSpirv() and builtin.sig_backend == .stage2_llvm) return error.SkipZigTest;

    _ = sampler;
    _ = sampled_image;
    _ = storage_image;
    _ = runtime_array;
}

const InnerStruct = extern struct { x: u32 };
const OuterStruct = extern struct { inner: InnerStruct, y: u32 };
const outer_pc = @extern(*addrspace(.push_constant) const OuterStruct, .{ .name = "outer_pc" });

test "@ptrCast to first field type" {
    if (builtin.cpu.arch.isSpirv() and builtin.sig_backend == .stage2_llvm) return error.SkipZigTest;

    const pc_inner: *addrspace(.push_constant) const InnerStruct = @ptrCast(outer_pc);
    _ = pc_inner;
}

test "@SpirvType equality" {
    if (builtin.cpu.arch.isSpirv() and builtin.sig_backend == .stage2_llvm) return error.SkipZigTest;

    try expect(@SpirvType(.sampler) == Sampler);
    try expect(@SpirvType(.{ .runtime_array = u32 }) == RuntimeArray);
    try expect(@SpirvType(.{ .sampled_image = Image }) == SampledImage);
    try expect(@SpirvType(.{ .image = .{
        .usage = .{ .sampled = u32 },
        .format = .unknown,
        .dim = .@"2d",
        .depth = .unknown,
        .arrayed = false,
        .multisampled = false,
        .access = .unknown,
    } }) == Image);
    try expect(@SpirvType(.{ .image = .{
        .usage = .{ .sampled = u32 },
        .format = .unknown,
        .dim = .@"3d",
        .depth = .unknown,
        .arrayed = false,
        .multisampled = false,
        .access = .unknown,
    } }) != Image);
    try expect(@SpirvType(.{ .runtime_array = u32 }) != @SpirvType(.{ .runtime_array = u8 }));
    try expect(@SpirvType(.sampler) != @SpirvType(.{ .runtime_array = u32 }));
    try expect(@SpirvType(.acceleration_structure) == AccelerationStructure);
    try expect(@SpirvType(.ray_query) == RayQuery);
    try expect(@SpirvType(.acceleration_structure) != @SpirvType(.ray_query));
    try expect(@SpirvType(.acceleration_structure) != Sampler);
    try expect(@SpirvType(.ray_query) != Sampler);
}
