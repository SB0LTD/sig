//! CPU feature levels usable at run time.
//!
//! A portable binary is compiled for its architecture's baseline, but it can
//! carry the same kernel compiled for higher feature levels (see
//! `doc/build-cpu-levels.md`) and pick one at startup. `detect` answers the
//! question that choice depends on: which level may this process execute here?
//!
//! On x86-64 the levels are the psABI micro-architecture levels: `baseline`
//! (SSE2), `v2` (SSE4.2, POPCNT), `v3` (AVX2, FMA, BMI) and `v4` (AVX-512
//! F/BW/CD/DQ/VL). A level is reported only when the processor has every
//! feature of it (CPUID) and the operating system saves the registers it uses
//! (XGETBV): AVX needs the YMM state, AVX-512 the opmask and ZMM state. A
//! machine whose processor has AVX2 but whose kernel does not save YMM state
//! is `v2`.
//!
//! Other architectures report `baseline` today. `Level` is an ordered scale so
//! an architecture can define what its higher levels mean later.
//!
//! No libc, no allocator, no OS calls: CPUID and XGETBV only.

const builtin = @import("builtin");

/// An ordered feature level. A higher level includes every lower one.
pub const Level = enum(u8) {
    baseline = 1,
    v2 = 2,
    v3 = 3,
    v4 = 4,

    /// The level's name as used in symbol suffixes: "baseline", "v2", "v3", "v4".
    pub fn name(self: Level) []const u8 {
        return @tagName(self);
    }

    /// Whether code compiled for `required` may run at this level.
    pub fn includes(self: Level, required: Level) bool {
        return @intFromEnum(self) >= @intFromEnum(required);
    }

    /// The level with this name, or null.
    pub fn parse(text: []const u8) ?Level {
        for ([_]Level{ .baseline, .v2, .v3, .v4 }) |level| {
            const candidate = level.name();
            if (text.len != candidate.len) continue;
            var same = true;
            for (text, candidate) |a, b| {
                if (a != b) same = false;
            }
            if (same) return level;
        }
        return null;
    }
};

/// The CPUID registers and the extended-state mask an x86-64 level depends on.
pub const X86_Features = struct {
    /// CPUID leaf 1, ECX.
    leaf1_ecx: u32 = 0,
    /// CPUID leaf 1, EDX.
    leaf1_edx: u32 = 0,
    /// CPUID leaf 7 subleaf 0, EBX (0 when leaf 7 does not exist).
    leaf7_ebx: u32 = 0,
    /// CPUID leaf 0x80000001, ECX (0 when the leaf does not exist).
    ext1_ecx: u32 = 0,
    /// The register state the operating system saves for this process: XCR0
    /// when CPUID reports OSXSAVE, else 0. On Darwin the AVX-512 state bits are
    /// added when the YMM state is saved, because the kernel enables them for a
    /// thread at its first AVX-512 instruction rather than in XCR0 up front.
    xcr0: u64 = 0,
};

// CPUID leaf 1, ECX.
pub const X86_SSE3: u32 = 1 << 0;
pub const X86_SSSE3: u32 = 1 << 9;
pub const X86_FMA: u32 = 1 << 12;
pub const X86_CMPXCHG16B: u32 = 1 << 13;
pub const X86_SSE4_1: u32 = 1 << 19;
pub const X86_SSE4_2: u32 = 1 << 20;
pub const X86_MOVBE: u32 = 1 << 22;
pub const X86_POPCNT: u32 = 1 << 23;
pub const X86_OSXSAVE: u32 = 1 << 27;
pub const X86_AVX: u32 = 1 << 28;
pub const X86_F16C: u32 = 1 << 29;
// CPUID leaf 7 subleaf 0, EBX.
pub const X86_BMI1: u32 = 1 << 3;
pub const X86_AVX2: u32 = 1 << 5;
pub const X86_BMI2: u32 = 1 << 8;
pub const X86_AVX512F: u32 = 1 << 16;
pub const X86_AVX512DQ: u32 = 1 << 17;
pub const X86_AVX512CD: u32 = 1 << 28;
pub const X86_AVX512BW: u32 = 1 << 30;
pub const X86_AVX512VL: u32 = 1 << 31;
// CPUID leaf 0x80000001, ECX.
pub const X86_LAHF_SAHF: u32 = 1 << 0;
pub const X86_LZCNT: u32 = 1 << 5;
// XCR0.
pub const X86_STATE_SSE: u64 = 1 << 1;
pub const X86_STATE_YMM: u64 = 1 << 2;
pub const X86_STATE_OPMASK: u64 = 1 << 5;
pub const X86_STATE_ZMM_HI256: u64 = 1 << 6;
pub const X86_STATE_HI16_ZMM: u64 = 1 << 7;

pub const X86_V2_LEAF1_ECX: u32 = X86_SSE3 | X86_SSSE3 | X86_CMPXCHG16B | X86_SSE4_1 | X86_SSE4_2 | X86_POPCNT;
pub const X86_V2_EXT1_ECX: u32 = X86_LAHF_SAHF;
pub const X86_V3_LEAF1_ECX: u32 = X86_FMA | X86_MOVBE | X86_OSXSAVE | X86_AVX | X86_F16C;
pub const X86_V3_LEAF7_EBX: u32 = X86_BMI1 | X86_AVX2 | X86_BMI2;
pub const X86_V3_EXT1_ECX: u32 = X86_LZCNT;
pub const X86_V3_STATE: u64 = X86_STATE_SSE | X86_STATE_YMM;
pub const X86_V4_LEAF7_EBX: u32 = X86_AVX512F | X86_AVX512DQ | X86_AVX512CD | X86_AVX512BW | X86_AVX512VL;
pub const X86_V4_STATE: u64 = X86_STATE_OPMASK | X86_STATE_ZMM_HI256 | X86_STATE_HI16_ZMM;

fn has32(value: u32, mask: u32) bool {
    return value & mask == mask;
}

fn has64(value: u64, mask: u64) bool {
    return value & mask == mask;
}

/// The x86-64 level these features allow. Pure: the same input gives the same
/// answer on any machine.
pub fn x86Level(features: X86_Features) Level {
    if (!has32(features.leaf1_ecx, X86_V2_LEAF1_ECX) or !has32(features.ext1_ecx, X86_V2_EXT1_ECX)) return .baseline;
    if (!has32(features.leaf1_ecx, X86_V3_LEAF1_ECX) or
        !has32(features.leaf7_ebx, X86_V3_LEAF7_EBX) or
        !has32(features.ext1_ecx, X86_V3_EXT1_ECX) or
        !has64(features.xcr0, X86_V3_STATE)) return .v2;
    if (!has32(features.leaf7_ebx, X86_V4_LEAF7_EBX) or !has64(features.xcr0, X86_V4_STATE)) return .v3;
    return .v4;
}

const have_x86_instructions = builtin.cpu.arch == .x86_64 and builtin.zig_backend != .stage2_c;

const Cpuid = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32, subleaf: u32) Cpuid {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (eax),
          [_] "={ebx}" (ebx),
          [_] "={ecx}" (ecx),
          [_] "={edx}" (edx),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (subleaf),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn xgetbv0() u64 {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [_] "={eax}" (eax),
          [_] "={edx}" (edx),
        : [_] "{ecx}" (@as(u32, 0)),
    );
    return (@as(u64, edx) << 32) | eax;
}

/// Read this processor's features and the state the operating system saves.
/// On anything but x86-64 the result is all zero.
pub fn readX86Features() X86_Features {
    if (!have_x86_instructions) return .{};
    var features: X86_Features = .{};
    const max_leaf = cpuid(0, 0).eax;
    if (max_leaf >= 1) {
        const leaf1 = cpuid(1, 0);
        features.leaf1_ecx = leaf1.ecx;
        features.leaf1_edx = leaf1.edx;
    }
    if (max_leaf >= 7) features.leaf7_ebx = cpuid(7, 0).ebx;
    if (cpuid(0x8000_0000, 0).eax >= 0x8000_0001) features.ext1_ecx = cpuid(0x8000_0001, 0).ecx;
    // XGETBV exists only when the operating system enabled XSAVE.
    if (features.leaf1_ecx & X86_OSXSAVE != 0) {
        features.xcr0 = xgetbv0();
        if (builtin.os.tag.isDarwin() and has64(features.xcr0, X86_V3_STATE)) features.xcr0 |= X86_V4_STATE;
    }
    return features;
}

/// The highest level this process may execute on this machine.
pub fn detect() Level {
    return switch (builtin.cpu.arch) {
        .x86_64 => if (have_x86_instructions) x86Level(readX86Features()) else .baseline,
        else => .baseline,
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = @import("std").testing;

/// A processor with every feature of `level`, on an operating system that
/// saves every register it uses.
fn featuresOf(level: Level) X86_Features {
    var features: X86_Features = .{};
    if (level.includes(.v2)) {
        features.leaf1_ecx |= X86_V2_LEAF1_ECX;
        features.ext1_ecx |= X86_V2_EXT1_ECX;
    }
    if (level.includes(.v3)) {
        features.leaf1_ecx |= X86_V3_LEAF1_ECX;
        features.leaf7_ebx |= X86_V3_LEAF7_EBX;
        features.ext1_ecx |= X86_V3_EXT1_ECX;
        features.xcr0 |= X86_V3_STATE | 1;
    }
    if (level.includes(.v4)) {
        features.leaf7_ebx |= X86_V4_LEAF7_EBX;
        features.xcr0 |= X86_V4_STATE;
    }
    return features;
}

test "x86 level: complete feature sets map to their level" {
    try testing.expectEqual(Level.baseline, x86Level(.{}));
    try testing.expectEqual(Level.baseline, x86Level(featuresOf(.baseline)));
    try testing.expectEqual(Level.v2, x86Level(featuresOf(.v2)));
    try testing.expectEqual(Level.v3, x86Level(featuresOf(.v3)));
    try testing.expectEqual(Level.v4, x86Level(featuresOf(.v4)));
}

test "x86 level: one missing feature drops to the level below" {
    const v2_ecx = [_]u32{ X86_SSE3, X86_SSSE3, X86_CMPXCHG16B, X86_SSE4_1, X86_SSE4_2, X86_POPCNT };
    for (v2_ecx) |bit| {
        var features = featuresOf(.v4);
        features.leaf1_ecx &= ~bit;
        try testing.expectEqual(Level.baseline, x86Level(features));
    }
    {
        // Early AMD64 processors have no LAHF/SAHF in 64-bit mode.
        var features = featuresOf(.v4);
        features.ext1_ecx &= ~X86_LAHF_SAHF;
        try testing.expectEqual(Level.baseline, x86Level(features));
    }
    const v3_ecx = [_]u32{ X86_FMA, X86_MOVBE, X86_OSXSAVE, X86_AVX, X86_F16C };
    for (v3_ecx) |bit| {
        var features = featuresOf(.v4);
        features.leaf1_ecx &= ~bit;
        try testing.expectEqual(Level.v2, x86Level(features));
    }
    const v3_ebx = [_]u32{ X86_BMI1, X86_AVX2, X86_BMI2 };
    for (v3_ebx) |bit| {
        var features = featuresOf(.v4);
        features.leaf7_ebx &= ~bit;
        try testing.expectEqual(Level.v2, x86Level(features));
    }
    {
        var features = featuresOf(.v4);
        features.ext1_ecx &= ~X86_LZCNT;
        try testing.expectEqual(Level.v2, x86Level(features));
    }
    const v4_ebx = [_]u32{ X86_AVX512F, X86_AVX512DQ, X86_AVX512CD, X86_AVX512BW, X86_AVX512VL };
    for (v4_ebx) |bit| {
        var features = featuresOf(.v4);
        features.leaf7_ebx &= ~bit;
        try testing.expectEqual(Level.v3, x86Level(features));
    }
}

test "x86 level: AVX and AVX-512 need the operating system to save their state" {
    // AVX2 processor, kernel without XSAVE: OSXSAVE clear, XCR0 unreadable.
    var no_xsave = featuresOf(.v3);
    no_xsave.leaf1_ecx &= ~X86_OSXSAVE;
    no_xsave.xcr0 = 0;
    try testing.expectEqual(Level.v2, x86Level(no_xsave));

    // XSAVE on, but only x87 and SSE state enabled (YMM state off).
    var sse_only = featuresOf(.v4);
    sse_only.xcr0 = 1 | X86_STATE_SSE;
    try testing.expectEqual(Level.v2, x86Level(sse_only));

    // AVX-512 processor, kernel saves YMM but not opmask/ZMM state.
    var ymm_only = featuresOf(.v4);
    ymm_only.xcr0 = 1 | X86_V3_STATE;
    try testing.expectEqual(Level.v3, x86Level(ymm_only));

    // Each of the three AVX-512 state components is required.
    for ([_]u64{ X86_STATE_OPMASK, X86_STATE_ZMM_HI256, X86_STATE_HI16_ZMM }) |bit| {
        var features = featuresOf(.v4);
        features.xcr0 &= ~bit;
        try testing.expectEqual(Level.v3, x86Level(features));
    }
}

test "x86 level: features of a higher level do not skip a lower one" {
    // AVX-512 bits without AVX2 (not a real processor): still below v3.
    var features = featuresOf(.v4);
    features.leaf7_ebx &= ~X86_AVX2;
    try testing.expectEqual(Level.v2, x86Level(features));
    // Knights Landing: AVX-512 F and CD without BW, DQ and VL.
    var knl = featuresOf(.v3);
    knl.leaf7_ebx |= X86_AVX512F | X86_AVX512CD;
    knl.xcr0 |= X86_V4_STATE;
    try testing.expectEqual(Level.v3, x86Level(knl));
}

test "level names, order and parsing" {
    try testing.expectEqualStrings("baseline", Level.baseline.name());
    try testing.expectEqualStrings("v4", Level.v4.name());
    try testing.expect(Level.v3.includes(.v2));
    try testing.expect(Level.v3.includes(.v3));
    try testing.expect(!Level.v3.includes(.v4));
    try testing.expectEqual(Level.v2, Level.parse("v2").?);
    try testing.expectEqual(Level.baseline, Level.parse("baseline").?);
    try testing.expect(Level.parse("v5") == null);
    try testing.expect(Level.parse("") == null);
}

test "detect: this machine runs at least the level this test was compiled for" {
    const detected = detect();
    try testing.expectEqual(detected, detect());
    if (builtin.cpu.arch != .x86_64) {
        try testing.expectEqual(Level.baseline, detected);
        return;
    }
    try testing.expectEqual(detected, x86Level(readX86Features()));
    // The compiler's own view of the target (std's detection when the test is
    // built for the native processor) is an independent implementation: this
    // binary already runs here, so the detected level cannot be below it.
    const x86 = @import("std").Target.x86;
    const compiled: Level = if (x86.featureSetHasAll(builtin.cpu.features, .{ .avx512f, .avx512bw, .avx512cd, .avx512dq, .avx512vl }))
        .v4
    else if (x86.featureSetHasAll(builtin.cpu.features, .{ .avx2, .bmi, .bmi2, .f16c, .fma, .lzcnt, .movbe }))
        .v3
    else if (x86.featureSetHasAll(builtin.cpu.features, .{ .cx16, .popcnt, .sahf, .sse4_2, .ssse3 }))
        .v2
    else
        .baseline;
    try testing.expect(detected.includes(compiled));
}
