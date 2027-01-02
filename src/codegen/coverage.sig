//! Coverage for `-ffuzz`: which parts of the program an input has reached.
//!
//! Every point of interest in the AIR (`Air.CoveragePoint`) has a number. The code there adds one to
//! `fuzzer_pc_counters[number]`, an array of the fuzzer library. The number is decided when the
//! machine code is written, which happens for one function after the other, so that the same source
//! always gives the same numbers. `Zcu.PerThread.populateFuzzPoints` puts the addresses of all points,
//! in the same order, in `builtin.fuzz_points`, and the test runner gives them to the library. No
//! linker has to know about any of this.
//!
//! Outside `sig test` nobody hands over that list. There the counters are `builtin.coverage_counters`
//! in the section `__sancov_cntrs`, and the addresses `builtin.coverage_points` in `__sancov_pcs1`,
//! where lib/fuzzer.sig looks for those of C and C++ too.
//!
//! `-fsanitize-coverage-trace-pc-guard`: every edge between two blocks calls
//! `__sanitizer_cov_trace_pc_guard` with the address of its number in `builtin.coverage_guards`
//! (zpm's coverage.sig makes the calls, in opt.sig here). lib/std/start.sig has the function that
//! runs before `main` and says where the numbers are. A function gets its part of them when its code
//! is generated, on any thread: two builds may number their edges differently.
//!
//! The length of these arrays is only known at the end: `Zcu.PerThread.prepareCoverage` makes them
//! before anything refers to them, and `populateCoverage` gives them their size.

/// Also the length of `fuzzer_pc_counters` in lib/fuzzer.sig.
pub const max_points = 1 << 22;

pub const counters_name = "fuzzer_pc_counters";

/// ARM64 Mach-O has 24 bits with a sign for the distance from a symbol: 8 MB.
pub const max_guards = 1 << 20;

/// Those arrays, in `Zcu`.
pub const State = struct {
    guards: ?InternPool.Nav.Index = null,
    guard_count: ?InternPool.Nav.Index = null,
    counters: ?InternPool.Nav.Index = null,
    points: ?InternPool.Nav.Index = null,
    used: std.atomic.Value(u32) = .init(0),

    /// The first of `n` guards; null: there are not that many. Any thread may call this.
    pub fn reserve(s: *State, n: u32) ?u32 {
        // The last ones that do not fit are never given back: nothing is written then.
        const first = s.used.fetchAdd(n, .monotonic);
        return if (first > max_guards or n > max_guards - first) null else first;
    }
};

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
        .stage2_loongarch => @import("loongarch.sig").optimizes(target) and target.ofmt == .elf and target.ptrBitWidth() == 64,
        .stage2_x86_64, .stage2_aarch64 => switch (target.ofmt) {
            .elf, .macho => target.ptrBitWidth() == 64,
            // lib/fuzzer.sig has only been made for the others.
            else => false,
        },
        else => false,
    };
}

/// Whether the edges of a function of `mod` have guards.
pub fn guarded(zcu: *const Zcu, mod: *const Module, func: *const InternPool.Key.Func) bool {
    if (zcu.coverage.guards == null or func.analysisUnordered(&zcu.intern_pool).disable_instrumentation) return false;
    // The library may call what is in there.
    for ([_][]const u8{ "compiler_rt", "ubsan_rt", "zigc" }) |name| {
        if (zcu.root_mod.deps.get(name)) |x| if (x == mod) return false;
    }
    return true;
}

/// Whether the backend's functions all go through opt.sig, or can, and the linker knows of functions
/// that run before `main`.
pub fn supportsGuards(target: *const std.Target, backend: std.lang.CompilerBackend) bool {
    if (!Zcu.have_optimizer) return false;
    return switch (backend) {
        .stage2_x86_64, .stage2_aarch64 => target.ptrBitWidth() == 64 and (target.ofmt == .elf or target.ofmt == .macho),
        .stage2_riscv64, .stage2_arm, .stage2_x86 => target.ofmt == .elf,
        .stage2_loongarch => target.ofmt == .elf and @import("loongarch.sig").optimizes(target),
        .stage2_s390x => target.ofmt == .elf and @import("s390x.sig").optimizes(target),
        .stage2_mips => target.ofmt == .elf and @import("mips.sig").optimizes(target),
        .stage2_powerpc => target.ofmt == .elf and @import("powerpc.sig").optimizes(target),
        .stage2_sparc64 => target.ofmt == .elf and @import("sparc64.sig").optimizes(target),
        .stage2_m68k => target.ofmt == .elf and @import("m68k.sig").optimizes(target),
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

test "guards run out" {
    var s: State = .{};
    try std.testing.expectEqual(@as(?u32, 0), s.reserve(3));
    try std.testing.expectEqual(@as(?u32, 3), s.reserve(max_guards - 3));
    try std.testing.expectEqual(@as(?u32, null), s.reserve(1));
    try std.testing.expectEqual(@as(?u32, null), s.reserve(1));
}
