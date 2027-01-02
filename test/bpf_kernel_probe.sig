//! Programs for Linux' eBPF (`sig build-obj -target bpfel-freestanding`): maps, the kernel's
//! helpers and its functions, a call of a function in `.text`, constants and variables, inline
//! assembly. `ci/test-bpf-kernel-target.sh` compiles it and looks at the file; where there is a
//! `bpftool` and permission, the kernel's verifier reads it.

const std = @import("std");
const kern = std.os.linux.BPF.kern;

export const _license linksection("license") = "GPL".*;

const Key = extern struct { cpu: u32, kind: u32 };
export var counts: kern.Map(.{ .type = .hash, .key = Key, .value = u64, .max_entries = 1024 }) linksection(".maps") = .{};
export var next_programs: kern.Map(.{ .type = .prog_array, .key = u32, .value = u32, .max_entries = 4 }) linksection(".maps") = .{};

var calls: u64 = 0;
const steps = [_]u64{ 1, 2, 3, 5 };

noinline fn step(k: u64) callconv(.c) u64 {
    return steps[@intCast(k & 3)];
}

export fn count(ctx: *anyopaque) linksection("tracepoint/syscalls/sys_enter_execve") callconv(.c) c_int {
    calls +%= 1;
    const key: Key = .{ .cpu = kern.helpers.get_smp_processor_id(), .kind = 1 };
    if (kern.helpers.map_lookup_elem(counts.def(), &key)) |p| {
        const n: *u64 = @ptrCast(@alignCast(p));
        n.* +%= step(calls);
    } else {
        const one: u64 = 1;
        _ = kern.helpers.map_update_elem(counts.def(), &key, &one, 0);
    }
    _ = kern.helpers.tail_call(ctx, next_programs.def(), 0);
    return 0;
}

export fn copied(_: *anyopaque) linksection("tracepoint/syscalls/sys_exit_execve") callconv(.c) c_int {
    return asm ("%[r] = 7"
        : [r] "=r" (-> c_int),
    );
}
