//! C, C++ and Objective-C where only general registers may be used (../codegen/general_only.sig). If
//! that is so in the whole program, a float is the integer of its bits, in registers too, and
//! compiler_rt computes with it. If only the options of one file say it, the libraries still have
//! their floats in the other registers: then code with floats is an error (driver.sig, `checkGeneral`).

const std = @import("std");
const opt = @import("sig_opt");
const Loc = opt.ir.Loc;
const Module = @import("Module.sig");
const Function = @import("Function.sig");
const general_only = @import("../codegen/general_only.sig");
const cfront = @import("cfront.sig");
const machine = @import("machine.sig");
const Error = Module.Error;

/// The registers of the processor and the options of the file, when both are known.
pub fn set(job: *cfront.Job, x: *cfront.Flags) error{OutOfMemory}!void {
    const arch = x.cpu.arch;
    if (general_only.needed(job.target)) {
        x.o.soft = true;
        x.o.general_only = true;
    }
    if (arch.isRiscv() or arch == .loongarch64 or arch == .loongarch32) return setRisc(job.target, x);
    if (!x.o.general_only) return;
    // Two operations in one step are instructions of these registers.
    x.o.contract = .none;
    if (arch == .x86_64 or arch == .x86) {
        for (arch.allFeaturesList()) |f| {
            if (general_only.isVector(@fromBackingInt(@intCast(f.index)))) x.cpu.features.removeFeature(f.index);
        }
        try x.text.appendSlice(job.arena, "#undef __MMX__\n#undef __SSE__\n#undef __SSE2__\n#undef __SSE_MATH__\n#undef __SSE2_MATH__\n");
    } else if (arch.isAarch64()) {
        for ([_]std.Target.aarch64.Feature{
            .aes, .sha2, .sha3, .sm4, .dotprod, .rdm, .i8mm, .fullfp16, .fp16fml, .complxnum, .jsconv, .fptoint, .neon, .fp_armv8,
        }) |f| x.cpu.features.removeFeature(@intCast(@backingInt(f)));
        try x.text.appendSlice(job.arena, "#undef __ARM_NEON\n#undef __ARM_FP\n#undef __ARM_NEON_FP\n#undef __ARM_FEATURE_FMA\n");
    }
}

/// These may compute with floats that they pass in general registers.
fn setRisc(target: *const std.Target, x: *cfront.Flags) void {
    const cpu = &x.cpu;
    const f, const d = if (cpu.arch.isRiscv())
        .{ cpu.has(.riscv, .f), cpu.has(.riscv, .d) }
    else
        .{ cpu.has(.loongarch, .f), cpu.has(.loongarch, .d) };
    const has: u8 = if (d) 8 else if (f) 4 else 0;
    const passed = general_only.passed(target);
    // What is in one register for floats would be in two general ones: split64.sig of zpm knows no
    // way between them.
    const narrow = cpu.arch.isRiscv32() or cpu.arch == .loongarch32;
    if (passed > has) {
        // Only for this file (`-march=`): the libraries want floats where there is no register.
        x.o.general_only = true;
    } else if (!f or (narrow and passed < 4)) {
        x.o.soft = true;
        x.o.general_only = true;
    } else x.o.soft_double = !d or (narrow and passed < 8);
    if (x.o.general_only or x.o.soft_double) x.o.contract = .none;
}

const Library = struct {
    m: *Module,

    pub fn symbol(x: Library, lib: opt.softfloat.Lib) Error!u32 {
        return x.m.library(lib.name());
    }
};

/// Turns the floats of a function into integers. After the passes of the optimizer, before anything
/// of the processor.
pub fn run(l: anytype) Error!void {
    const m = l.m;
    const f = l.f;
    if (!m.o.soft and !m.o.soft_double) {
        if (!m.o.general_only or !m.abi.isRisc() or !opt.softfloat.hasFloats(f)) return;
        m.why = "floats, which the target passes in registers that the processor of this file has not";
        return error.Unsupported;
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != opt.ir.none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .nop or (!i.ty.isVec() and !i.from.isVec())) continue;
            m.why = "a value for a vector register, and the target allows only general ones";
            return error.Unsupported;
        }
    }
    const conv: opt.softfloat.Conv = switch (m.arch) {
        .x86_64 => if (m.abi == .win64) .{
            .args = .{ Loc.gp(1), Loc.gp(2), Loc.gp(8) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x0f07,
        } else .{
            .args = .{ Loc.gp(7), Loc.gp(6), Loc.gp(2) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x0fc7,
        },
        .aarch64 => .{
            .args = .{ Loc.gp(0), Loc.gp(1), Loc.gp(2) },
            .ret = Loc.gp(0),
            .gp_clobber = 0x4007_ffff,
        },
        .x86 => .{
            .args = @splat(opt.ir.none),
            .ret = Loc.gp(0),
            .gp_clobber = 7,
            .stack = true,
        },
        .riscv64, .riscv32, .loongarch64, .loongarch32 => risc: {
            const a: u8 = machine.first(m.arch);
            const changed = machine.clobbers(m.arch, m.abi);
            const own = switch (m.abi) {
                .lp64, .ilp32 => Loc.gp(a),
                else => Loc.sse(if (m.arch.isLoong()) 0 else 10),
            };
            var pairs: [6]u32 = undefined;
            for (&pairs, a..) |*to, n| to.* = Loc.gp(@intCast(n));
            break :risc .{
                .args = pairs[0..3].*,
                .ret = Loc.gp(a),
                .gp_clobber = changed.gp,
                .sse_clobber = if (m.o.soft) 0 else changed.sse,
                .pairs = if (!m.arch.is64()) pairs else null,
                .single = if (m.o.soft) null else .{ .arg = own, .ret = own, .long = m.arch == .riscv64 },
            };
        },
        // The results are in $2, not where the first argument is.
        .mips, .mipsel => .{
            .args = .{ Loc.gp(4), Loc.gp(5), Loc.gp(6) },
            .ret = Loc.gp(2),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .pairs = .{ Loc.gp(4), Loc.gp(5), Loc.gp(6), Loc.gp(7), Loc.stack(16), Loc.stack(20) },
            .even = true,
            .room = 16,
        },
        .mips64, .mips64el => .{
            .args = .{ Loc.gp(4), Loc.gp(5), Loc.gp(6) },
            .ret = Loc.gp(2),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
        },
        .powerpc => .{
            .args = .{ Loc.gp(3), Loc.gp(4), Loc.gp(5) },
            .ret = Loc.gp(3),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .pairs = .{ Loc.gp(3), Loc.gp(4), Loc.gp(5), Loc.gp(6), Loc.gp(7), Loc.gp(8) },
            .even = true,
        },
        .powerpc64, .powerpc64le => .{
            .args = .{ Loc.gp(3), Loc.gp(4), Loc.gp(5) },
            .ret = Loc.gp(3),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .extend = true,
        },
        // As this function names them, before its window opens.
        .sparc => .{
            .args = .{ Loc.gp(8), Loc.gp(9), Loc.gp(10) },
            .ret = Loc.gp(8),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .pairs = .{ Loc.gp(8), Loc.gp(9), Loc.gp(10), Loc.gp(11), Loc.gp(12), Loc.gp(13) },
        },
        .sparc64 => .{
            .args = .{ Loc.gp(8), Loc.gp(9), Loc.gp(10) },
            .ret = Loc.gp(8),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .extend = true,
        },
        .s390x => .{
            .args = .{ Loc.gp(2), Loc.gp(3), Loc.gp(4) },
            .ret = Loc.gp(2),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .extend = true,
        },
        .m68k => .{
            .args = @splat(opt.ir.none),
            .ret = Loc.gp(0),
            .gp_clobber = machine.clobbers(m.arch, m.abi).gp,
            .stack = true,
        },
        else => return error.Unsupported,
    };
    opt.softfloat.run(f, conv, Library{ .m = m }) catch |e| {
        if (e == error.Unsupported) m.why = "an operation on floats that the library has no function for";
        return e;
    };
    // All values are integers now. What is left is an `asm` that asks for such a register.
    if (m.o.soft and opt.softfloat.hasFloats(f)) {
        m.why = "a register for floats as an operand of `asm`, and the target allows only general ones";
        return error.Unsupported;
    }
}
/// Whether the code generator may keep to the general registers, and has to: also in a function
/// without floats of a program that wants to see where the others are used (-mno-implicit-float).
pub fn isGeneral(l: anytype) bool {
    return (l.m.o.general_only or !l.m.o.implicit_float) and !opt.softfloat.hasFloats(l.f);
}

/// Whether the function has a frame pointer although nothing in it may need one. With `l.dynamic` its
/// variables are found from it.
pub fn keepsFrame(l: *const Function) bool {
    return !l.m.o.omit_frame_pointer or l.dynamic;
}
/// Whether something of the function is on the stack, so that its frame has to be described: a function
/// goes without a frame pointer only when nothing is. `saved_gp`, `saved_sse`: the caller's registers.
pub fn usesStack(l: *const Function, r: *const opt.regalloc.Result, saved_gp: u32, saved_sse: u32) Error!bool {
    return (try opt.emit.layout(l.f, r)).size != 0 or r.used_gp & saved_gp != 0 or r.used_sse & saved_sse != 0;
}
