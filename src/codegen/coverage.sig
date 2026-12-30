//! Coverage for `-ffuzz` without LLVM: which parts of the program an input has reached.
//!
//! Every point of interest in the AIR (`Air.CoveragePoint`) has a number. The code there adds one to
//! `fuzzer_pc_counters[number]`, an array of the fuzzer library. The number is decided when the
//! machine code is written, which happens for one function after the other, so that the same source
//! always gives the same numbers. `Zcu.PerThread.populateFuzzPoints` puts the addresses of all points,
//! in the same order, in `builtin.fuzz_points`, and the test runner gives them to the library. No
//! linker has to know about any of this.

/// Also the length of `fuzzer_pc_counters` in lib/fuzzer.sig.
pub const max_points = 1 << 22;

pub const counters_name = "fuzzer_pc_counters";

pub const Point = struct {
    function: InternPool.Nav.Index,
    /// Of the code behind the counting, in the function.
    offset: u32,
};

pub fn enabled(mod: *const Module, func: *const InternPool.Key.Func, cc: std.lang.CallingConvention, ip: *const InternPool) bool {
    return mod.fuzz and cc != .naked and !func.analysisUnordered(ip).disable_instrumentation;
}

/// Whether the backend counts and the test runner can find the points.
pub fn supported(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    return switch (backend) {
        .stage2_riscv64 => Zcu.have_optimizer and target.ofmt == .elf and target.ptrBitWidth() == 64,
        .stage2_loongarch => @import("loongarch.sig").optimizes(target) and target.ofmt == .elf,
        .stage2_x86_64, .stage2_aarch64 => switch (target.ofmt) {
            .elf, .macho => target.ptrBitWidth() == 64,
            // lib/fuzzer.sig has only been made for the others.
            else => false,
        },
        else => false,
    };
}

/// Only the thread that links calls this.
pub fn add(zcu: *Zcu, function: InternPool.Nav.Index, offset: usize) error{ OutOfMemory, TooManyPoints }!void {
    if (zcu.fuzz_points.items.len == max_points) return error.TooManyPoints;
    try zcu.fuzz_points.append(zcu.gpa, .{ .function = function, .offset = @intCast(offset) });
}

const InternPool = @import("../InternPool.sig");
const Module = @import("../Module.sig");
const std = @import("std");
const Zcu = @import("../Zcu.sig");
