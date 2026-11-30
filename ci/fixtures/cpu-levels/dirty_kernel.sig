//! A kernel that breaks the rule the object step enforces: besides its
//! level-suffixed entry point it defines a global under a fixed name. Every
//! level's object would define `shared_helper`, and the linker would keep one
//! copy for all of them: possibly the one compiled for the highest level, which
//! then runs on processors that do not have it. The step must refuse the object.
const level = @import("cpu_level");

export fn shared_helper(value: u64) u64 {
    return value *% 3;
}

fn dirtySum(values: [*]const u32, len: usize) callconv(.c) u64 {
    var total: u64 = 0;
    for (values[0..len]) |value| total +%= shared_helper(value);
    return total;
}

comptime {
    @export(&dirtySum, .{ .name = "dirty_sum_" ++ level.name });
}
