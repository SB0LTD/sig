//! Release builds: a function's AIR in the form of zpm's optimizer (`sig_opt`),
//! for every processor that has one. The backend gives what depends on the processor through
//! `Ctx` and writes the machine code (x86_64/opt.sig, aarch64/opt.sig).
//!
//! What cannot be translated is refused (`error.Unsupported`); such a function then goes the
//! usual way through the backend. Nothing of a refused attempt remains.

const std = @import("std");
const assert = std.safety.assert;
const opt = @import("sig_opt");
const codegen = @import("../codegen.sig");
const Air = @import("../Air.sig");
const Zcu = @import("../Zcu.sig");
const Module = @import("../Module.sig");
const Compilation = @import("../Compilation.sig");
const lto_ = @import("lto.sig");
const InternPool = @import("../InternPool.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const X86 = @import("x86_64/opt.sig");
const Arm = @import("aarch64/opt.sig");
const Riscv = @import("riscv64/opt.sig");
const Arm32 = @import("arm/opt.sig");
const X86_32 = @import("x86/opt.sig");
const Bpf = @import("bpf/opt.sig");
const coverage = @import("coverage.sig");
const shell = @import("shell.sig");
const stack_protector = @import("stack_protector.sig");
const vector_calls = @import("vector_calls.sig");
const Loong = @import("loongarch/opt.sig");
const Z = @import("s390x/opt.sig");
const Mips = @import("mips/opt.sig");
const Ppc = @import("powerpc/opt.sig");
const Sparc = @import("sparc64/opt.sig");
const M68k = @import("m68k/opt.sig");
const Avr = @import("avr/opt.sig");
const Wasm = @import("wasm/opt.sig");
const log = std.log.scoped(.opt);

const ir = opt.ir;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

pub const Error = ir.Error || std.mem.Allocator.Error;

/// Registers and places on the stack that the arguments of one call may take: each element of a large
/// vector may have its own.
const max_places = 1100;
/// Of the vector registers, see `Passed.vr`.
const max_vectors = 12;

/// What the translation has to know of the function and the processor.
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    pt: Zcu.PerThread,
    air: Air,
    liveness: Air.Liveness,
    mod: *const Module,
    target: *const std.Target,
    fn_type: Type,
    can: Can,
    arch: Arch,
    /// For inline assembly and naked functions; null: they are refused.
    registers: ?*const AsmRegisters = null,
    /// How `VaList` finds arguments that a function's type does not name; null: `@cVaArg` and the
    /// others are refused. For functions that take such arguments see `Conv.va`.
    va_list: ?VaList = null,
    /// The register (`ir.Loc.gp`), or another place its generator knows, in which the processor
    /// takes the target of an indirect tail call; null: it has no tail calls.
    tail: ?u32 = null,
    /// The function's variables stay in memory, for the debug information (`Build.vars`).
    vars: bool = false,
    /// The generator can say where the variables of optimized code are (debug_places.sig).
    follows: bool = false,
    /// The same function as `func`, where a backend cannot do all that `func` asks for: only for
    /// the names of its arguments.
    named: ?*const InternPool.Key.Func = null,
    /// Whose code this is; for the names of its arguments.
    func: ?*const InternPool.Key.Func = null,
    /// Address spaces besides `generic` that are the same memory, reached the same way.
    spaces: []const std.lang.AddressSpace = &.{},
    /// Where the address of the error return trace travels; null: programs with traces are refused.
    trace: ?Trace = null,

    /// What takes one or two instructions.
    pub const Can = bitpack struct {
        /// Vectors of 16 bytes in registers at all.
        vec: bool = true,
        /// Without `vec`: registers of 16 bytes at least for copies.
        quads: bool = false,
        /// Vectors of 32 bytes.
        wide: bool = false,
        /// Products of vectors of 32-bit integers.
        mul32: bool = false,
        /// The same value in all of many small lanes.
        small: bool = false,
        /// Comparisons of vectors that give masks, choices by them and their bits (`ir.Op.bits`),
        /// for lanes of up to 32 bits and floats.
        masks: bool = false,
        /// With `masks`: whether lanes of 64 bits are equal, and which is greater.
        eq64: bool = false,
        cmp64: bool = false,
        /// The smaller and the greater of lanes of 8, 16 and 32 bits, with and without a sign.
        ends: bool = false,
        round: bool = false,
        fma: bool = false,
        /// Bit counts, right for zero too.
        clz: bool = false,
        ctz: bool = false,
        popcnt: bool = false,
        /// Trailing zeros of a value that is not zero.
        bsf: bool = true,
        bswap: bool = true,
        sqrt: bool = true,
        /// f32 and f64 in registers of their own. Without them they are bits like the other
        /// floats, and the library computes with them.
        float: bool = true,
        /// The same for f64 alone, where the processor only has registers for f32.
        double: bool = true,
        /// Loads and stores of floats at any address. Without it those that may be at none of the
        /// multiples of 4 are done with integers.
        loose_float: bool = true,
        /// A load or store has to be at a multiple of its size: others are done in parts.
        strict: bool = false,
        /// No instruction changes memory in one step that others see, but for one that takes a
        /// lock: compiler_rt's functions do it, and store what they protect as well.
        locks: bool = false,
        /// An instruction converts between f16 and f32, and `half_double`: f64.
        half: bool = false,
        half_double: bool = false,
    };
    pub const Arch = union(enum) { x86_64: X86.Abi, aarch64: *Arm.Abi, riscv64: Riscv.Abi, x86, bpf: Bpf.Abi, arm: Arm32.Abi, loongarch64: Loong.Abi, s390x: Z.Abi, mips: Mips.Abi, ppc: Ppc.Abi, sparc64: Sparc.Abi, avr: Avr.Abi, m68k: M68k.Abi, wasm: Wasm.Abi };

    fn typeOf(cx: *const Ctx, ref: Air.Inst.Ref) Type {
        return cx.air.typeOf(ref, &cx.pt.zcu.intern_pool);
    }
    fn typeOfIndex(cx: *const Ctx, i: Air.Inst.Index) Type {
        return cx.air.typeOfIndex(i, &cx.pt.zcu.intern_pool);
    }
};

/// Where a convention puts everything.
pub const Conv = struct {
    /// null: takes no place.
    args: [Build.max_args]?Passed = @splat(null),
    ret: Ret = .{ .value = .{} },
    stack: u32 = 0,
    stack_align: u32 = 1,
    /// Variable arguments: this register tells the callee how many vector registers hold some.
    told: ?struct { loc: u32, n: u32 } = null,
    /// Bytes of the stack arguments that the function takes off itself; see `ir.Call.pop`.
    pop: u32 = 0,
    /// Of a function with variable arguments: where they are when it begins.
    va: ?VarArgs = null,
    trace: ?Trace = null,
    /// M68k: the result is an f80 in fp0, which only the library's instructions reach.
    fp0: bool = false,

    pub const Ret = union(enum) {
        value: Passed,
        /// In memory: where its address comes in, and where the callee gives it back.
        memory: struct {
            in: u32,
            out: u32 = none,
            /// Nobody passes an address: the processor moves the value from a slot of the function
            /// to one of its caller, and `in` and `out` stand for the way it goes.
            own: bool = false,
        },
    };
};
pub const Passed = struct {
    pieces: Pieces = .{},
    /// The one piece is the address of the value.
    by_ref: bool = false,
    /// Small integers fill 32 bits.
    extend: bool = false,
    /// PowerPC and z/Architecture: all of it is in this vector register, and there are no pieces. See
    /// `vector_calls.Move`.
    vr: u8 = 0,
};
/// A function with the compiler's own convention gets the address of the error return trace in
/// a register that none of its arguments uses.
pub const Trace = struct {
    /// `ir.Loc.gp`.
    loc: u32,
    /// The function that is called gives it back there. Not needed for a register that calls keep:
    /// that one stays as it is anyway.
    back: bool = false,
};
/// The parts of `std.lang.VaList`, and what `@cVaArg` does with them.
pub const VaList = struct {
    kind: Kind,
    /// An argument begins at a multiple of its alignment, or of this where that is less.
    max_align: u8 = 16,

    pub const Kind = enum {
        /// The address of the next argument. Each takes whole registers' worth of memory.
        pointer,
        /// Offsets of the next general and vector register in an area that the function has
        /// stored them in, the next argument on the stack, the area.
        x86_64_sysv,
        /// The next argument on the stack, the ends of the areas of general and of vector
        /// registers, and how far before each the next one is.
        aapcs64,
        /// How many general and floating registers are used up, the next argument on the stack, and
        /// the caller's room for registers: r2 is 16 bytes into it, f0 128. Smaller arguments
        /// stand at the end of their 8 bytes.
        s390x,
        /// PowerPC of 32 bits: how many general (of 8) and floating registers (of 8) are used up, a
        /// byte each, the next argument on the stack, and where the function stored them: r3 to r10,
        /// then f1 to f8. 64 bits are in an odd register and the next, structures anywhere.
        powerpc,
    };
};
/// What a function with variable arguments finds, filled in by the processor's `convention`.
pub const VarArgs = struct {
    /// From the frame's address (`frame`, imm 1) to the first argument on the stack.
    stack: u32,
    /// How many bytes of the arguments on the stack belong to those with a name.
    named: u32,
    gp: Bank = .{},
    sse: Bank = .{},
    home: Home = .none,
    /// The parameter (`ir.Loc`) that has their address: the caller puts them in memory of its own.
    area: u32 = none,

    pub const Bank = struct {
        /// The registers that arguments come in, in their order; those from `used` on have no name.
        regs: []const u8 = &.{},
        used: u32 = 0,
    };
    /// Where registers with variable arguments go, for `VaList.Kind.pointer`. The front end
    /// stores them for the other kinds.
    pub const Home = enum {
        /// None comes in a register.
        none,
        /// The caller left them room: they are the first of the arguments on the stack.
        stack,
        /// The processor's prologue stores all of `gp` right below the arguments on the stack:
        /// `frame` with imm 2 is where they begin (`Config.varargs` of the processor).
        prologue,
    };
};
/// How a function of the library is called; `second`: where the upper half of its result is.
pub const Library = struct { cc: std.lang.CallingConvention.Tag, first: u8 = 0, second: u8, stack: u32 };
/// What a call may change.
pub const Clobbers = struct { gp: u32, sse: u32 };
/// The registers of a processor as inline assembly names them.
pub const AsmRegisters = struct {
    /// Its place (`ir.Loc`), or null for a name that is no register code keeps values in.
    find: *const fn (name: []const u8) ?u32,
    /// Adds a register the text destroys, where it can be more than one of `find`'s, or none of
    /// them.
    lose: ?*const fn (lost: *Clobbers, name: []const u8) void = null,
    /// Those a constraint without a name may get, the preferred first.
    gp: []const u8,
    /// Registers for addresses, where they are of another kind: "a" asks for one, and memory is
    /// only reached with those.
    addresses: []const u8 = &.{},
    sse: []const u8 = &.{},
    /// Letters besides "r" for any of `gp`.
    general: []const u8 = "",
    /// Those of `gp` that have a name for 8 bits.
    bytes: u32 = 0xffff_ffff,
    /// What finds no register, or asks for memory, may lie on the stack: `Loc.stack`.
    stack: bool = false,
    /// The processor knows `reg.mem`: operands in memory.
    memory: bool = false,
    /// The processor stores what has `reg.save`: more than two outputs.
    saves: bool = false,
    /// There are no registers for floats: they are in `gp`, those of 64 bits in an even one and
    /// the next.
    soft: bool = false,
    /// Registers of 8 bits: finds as many one after the other as the value has bytes, marks them in
    /// `used` and gives back the first; "m" asks for a pointer to memory. A value goes by its first
    /// register everywhere.
    pick: ?*const fn (c: []const u8, bytes: u32, used: *Clobbers) ?u32 = null,
};
/// Inline assembly: a call whose arguments and results are in registers. The processor writes
/// its text where the call would be; no other instruction belongs to it.
pub const Assembly = struct {
    /// Of the function being generated: `Air.unwrapAsm` has the text and the names.
    inst: Air.Inst.Index,
    /// Of the outputs, then of the inputs, in order. Behind those: the second registers of
    /// integers of 64 bits, where registers have 32. They have no name in the text.
    places: []const Place,
    /// A register the text does not touch: the address `reg.save` counts from. Or none.
    save_at: u32 = none,

    pub const Place = union(enum) {
        /// `ir.Loc`, and what the register holds.
        reg: struct {
            loc: u32,
            ty: Ty,
            /// The register holds an address, and the operand is the memory there.
            mem: bool = false,
            /// An output that calls have no room for: right after the text the processor stores
            /// it this far behind `save_at`.
            save: ?u32 = null,
        },
        imm: i64,
        /// A symbol, by its number, and how far behind it.
        sym: struct { id: u32, off: i64 },
    };
};
pub const Piece = struct {
    loc: u32,
    off: u32,
    ty: Ty,
    /// Not 0: only so many bytes are the value's, and the rest of the register has to be zero. ARM64's
    /// other code generation counts on it where it takes an error or a flag out of a register.
    clean: u8 = 0,
};
pub const Pieces = struct {
    /// More of them follow each other on the stack as the last two do: use `at`.
    p: [40]Piece = undefined,
    n: usize = 0,
    /// Big-endian, and what does not fill its register lies there as in memory: at the upper end.
    left: bool = false,
    /// A vector whose elements are not as in memory there: `off` counts in the lanes then.
    lanes: vector_calls.Lanes = .{},
    /// From piece `whole` on, when there are more than `p` has room for: what does not fill a register,
    /// at the end of a structure.
    rest: [3]Piece = undefined,
    whole: usize = std.math.maxInt(usize),
    /// A vector of `bool` whose memory C has in another order.
    turned: bool = false,

    pub fn add(x: *Pieces, loc: u32, off: u64, ty: Ty) Error!void {
        const y: Piece = .{ .loc = loc, .off = @intCast(off), .ty = ty };
        if (x.n < x.p.len) {
            x.p[x.n] = y;
        } else {
            const z = x.at(x.n);
            if (@as(ir.Loc, @bitCast(loc)).kind != .stack) return no("large argument");
            if (x.whole != std.math.maxInt(usize) or z.loc != y.loc or z.off != y.off or z.ty != y.ty) {
                x.whole = @min(x.whole, x.n);
                if (x.n - x.whole >= x.rest.len) return no("large argument");
                x.rest[x.n - x.whole] = y;
            }
        }
        x.n += 1;
    }
    pub fn at(x: *const Pieces, k: usize) Piece {
        if (k < x.p.len) return x.p[k];
        if (k >= x.whole) return if (k < x.n) x.rest[k - x.whole] else .{ .loc = none, .off = 0, .ty = .void };
        const y = x.p[x.p.len - 2];
        const z = x.p[x.p.len - 1];
        const more: u32 = @intCast(k - (x.p.len - 1));
        const from: ir.Loc = @bitCast(y.loc);
        const to: ir.Loc = @bitCast(z.loc);
        // Both on the stack, or what is asked for is no piece.
        if (from.kind != .stack or to.kind != .stack or to.n < from.n or z.off < y.off) return .{ .loc = none, .off = 0, .ty = .void };
        const step: u32 = to.n - from.n;
        return .{ .loc = ir.Loc.stack(to.n + more * step), .off = z.off + more * (z.off - y.off), .ty = z.ty };
    }
    /// Bytes from the first to the last.
    pub fn end(x: *const Pieces) u32 {
        var r: u32 = 0;
        for (0..x.n) |k| {
            const y = x.at(k);
            r = @max(r, y.off + y.ty.size());
        }
        return r;
    }
};

/// What a processor without another way of generating code asks of `Air.Legalize`: vectors in
/// loops over their elements, checks and packed fields written out. `start` and `drive` need no
/// `wants` then, in any mode of optimization; `why` says what could not be translated.
pub const legalize: Air.Legalize.Features = blk: {
    var set = Air.Legalize.all_features;
    for ([_]Air.Legalize.Feature{
        .soft_f16,             .soft_f32,              .soft_f64,           .soft_f80,
        .soft_f128,            .expand_loop_switch_br, .expand_try,         .expand_try_ptr,
        .expand_is_err,        .expand_slice_elem_ptr, .expand_slice_elem_val, .expand_ptr_elem_val,
        .expand_array_to_slice, .expand_byte_swap,
    }) |x| set.remove(x);
    break :blk set;
};

/// Whether the function has a call that must be a jump. Only the optimizer makes those, so such a
/// function goes through it in every mode.
pub fn mustJump(air: *const Air) bool {
    return std.mem.findScalar(Air.Inst.Tag, air.instructions.items(.tag), .call_always_tail) != null;
}

/// Whether functions of this module are optimized at all.
pub fn wants(pt: Zcu.PerThread, mod: *const Module, func: *const InternPool.Key.Func, air: *const Air) bool {
    const comp = pt.zcu.comp;
    const airs = air.instructions.len;
    if (mustJump(air)) {
        // There are no instructions to patch in optimized code.
        if (mod.patchable_function_entry == 0) return true;
        why = "patchable function entries";
        return false;
    }
    const target = &mod.resolved_target.result;
    // There is nothing besides.
    if (target.cpu.arch == .aarch64be and mod.patchable_function_entry != 0) {
        why = "patchable function entries";
        return false;
    }
    // Without vector registers there is only an error besides, where a function needs them.
    if ((target.cpu.arch == .aarch64be or @import("general_only.sig").needed(target)) and mod.patchable_function_entry == 0) {
        const named = comp.environ_map.get("SIG_OPTIMIZER") orelse return true;
        return wanted(named, pt, func);
    }
    // The other ways of generating code announce nothing to ThreadSanitizer, and have no guards.
    const announces = mod.sanitize_thread or coverage.guarded(pt.zcu, mod, func);
    if (!announces and !Inliner.usable(mod)) return false;
    // It would take a gigabyte of memory.
    if (!announces and airs > 400_000) {
        why = "too large";
        return false;
    }
    if (comp.environ_map.get("SIG_OPTIMIZER")) |x| if (!wanted(x, pt, func)) return false;
    return true;
}

/// Passes to leave out: SIG_OPT_OFF, for whoever looks for a mistake in one (`opt.passes`).
pub fn passesOff(comp: *const Compilation) opt.passes.Off {
    const text = comp.environ_map.get("SIG_OPT_OFF") orelse return .{};
    return opt.passes.parse(text) orelse std.process.fatal("SIG_OPT_OFF names a pass that is not there: '{s}'", .{text});
}

/// Whether a function that was not translated must not go another way: ThreadSanitizer would not
/// hear of its atomic operations, and call what they protect a data race.
pub fn unheard(zcu: *const Zcu, mod: *const Module, func: *const InternPool.Key.Func, air: Air) bool {
    // Such a function runs as it should; whoever looks at the coverage has to know that it is missing.
    if (coverage.guarded(zcu, mod, func)) std.log.warn("no coverage of '{s}': {s}", .{ zcu.intern_pool.getNav(func.owner_nav).fqn.toSlice(&zcu.intern_pool), why });
    if (!mod.sanitize_thread or func.analysisUnordered(&zcu.intern_pool).disable_instrumentation) return false;
    for (air.instructions.items(.tag)) |tag| switch (tag) {
        .atomic_load,
        .atomic_store_unordered,
        .atomic_store_monotonic,
        .atomic_store_release,
        .atomic_store_seq_cst,
        .atomic_rmw,
        .cmpxchg_weak,
        .cmpxchg_strong,
        => return true,
        else => {},
    };
    return false;
}

/// Bytes of memory for each instruction there may be.
const per_inst = 276;

/// Runs `job.attempt(mem, insts)` with more memory until it is enough. Whether it worked.
pub fn drive(cx: *const Ctx, func: *const InternPool.Key.Func, job: anytype) std.mem.Allocator.Error!bool {
    const zcu = cx.pt.zcu;
    const names = zcu.intern_pool.getNav(func.owner_nav).fqn.toSlice(&zcu.intern_pool);
    var insts: u32 = @intCast(cx.air.instructions.len * 6 + 1000);
    if (zcu.inliner != null) insts += Inliner.max_growth;
    for (0..3) |_| {
        const size = @as(usize, insts) * per_inst + (1 << 16);
        const mem = try cx.gpa.alignedAlloc(u8, .@"16", size);
        defer cx.gpa.free(mem);
        job.attempt(mem, insts) catch |e| switch (e) {
            error.OutOfMemory => |x| return x,
            error.NoSpace => {
                insts *= 4;
                continue;
            },
            error.Unsupported => {
                log.debug("not optimized: {s} ({s})", .{ names, why });
                return false;
            },
        };
        log.debug("optimized: {s}", .{names});
        return true;
    }
    why = "too large";
    log.debug("not optimized: {s} (too large)", .{names});
    return false;
}

/// `drive` with the variables of unoptimized code in memory, for debuggers. A frame may have no room
/// for them all: then the function has its code without. `cx` is what `job` has too.
pub fn driveVars(cx: *Ctx, func: *const InternPool.Key.Func, job: anytype) std.mem.Allocator.Error!bool {
    cx.named = func;
    cx.vars = cx.mod.optimize_mode == .debug and !cx.mod.strip;
    if (try drive(cx, func, job)) return true;
    if (!cx.vars) return false;
    cx.vars = false;
    return drive(cx, func, job);
}

/// SIG_OPTIMIZER: `off`, or `a-b`: only functions whose name hashes into that range of 0-999.
fn wanted(x: []const u8, pt: Zcu.PerThread, func: *const InternPool.Key.Func) bool {
    if (std.mem.eql(u8, x, "off")) return false;
    const ip = &pt.zcu.intern_pool;
    const h = std.hash.Wyhash.hash(0, ip.getNav(func.owner_nav).fqn.toSlice(ip)) % 1000;
    const dash = std.mem.indexOfScalar(u8, x, '-') orelse return true;
    const lo = std.fmt.parseInt(u64, x[0..dash], 10) catch return true;
    const hi = std.fmt.parseInt(u64, x[dash + 1 ..], 10) catch return true;
    return h >= lo and h <= hi;
}

pub threadlocal var why: []const u8 = "";
threadlocal var odd_text: [100]u8 = undefined;
pub fn no(reason: []const u8) error{Unsupported} {
    why = reason;
    return error.Unsupported;
}

/// The function as the optimizer sees it first, with memory for its passes left in `s`.
pub fn start(cg: *const Ctx, s: *ir.Scratch, f: *ir.Func, insts: u32) Error!Build {
    const cc = cg.fn_type.fnCallingConvention(cg.pt.zcu);
    if (!speaks(cg, cc)) return no("calling convention");
    if (cg.pt.zcu.typeToFunc(cg.fn_type).?.is_var_args) {
        // The list is of the kind that C has here.
        const c = cg.target.cCallingConvention() orelse return no("variable arguments");
        if (cg.va_list == null or std.meta.activeTag(c) != std.meta.activeTag(cc)) return no("variable arguments");
    }
    const airs = cg.air.instructions.len;
    f.* = try .init(s, .{ .insts = insts, .blocks = insts / 4, .extra = insts, .slots = insts / 4 });
    // With and without debug information alike: it must not decide what fits.
    f.places = try s.take(ir.Place, insts);
    f.big = cg.target.cpu.arch.endian() == .big;
    f.scopes = try s.take(ir.Scope, insts / 4);
    var b: Build = .{
        .cg = cg,
        .f = f,
        .val = try s.fill(u32, airs, none),
        .target = try s.fill(Build.Target, airs, .{ .block = none, .slot = none }),
        .leaves = try s.take(V, insts),
        .masks = if (cg.can.masks) try s.fill(Build.Mask, airs, .{ .v = none, .ty = .void }) else &.{},
        .scratch = s,
        .syms = try s.take(Sym, airs + 1024),
        .switches = try s.take(Build.Case, insts / 8),
        .cc = cc,
        .call_align = 8,
        .ptr = switch (cg.target.ptrBitWidth()) {
            16 => .i16,
            32 => .i32,
            else => .i64,
        },
        .vars = if ((cg.vars or cg.follows) and cc != .naked) try s.take(Build.Var, airs + 256) else &.{},
        // With and without debug information alike, as above.
        .said = if (cg.follows and cc != .naked) try s.take(opt.variables.Said, airs + 256) else &.{},
        .follow = cg.follows and !cg.vars and !cg.mod.strip,
    };
    f.strict = cg.can.strict;
    if (cg.func orelse cg.named) |func| {
        const ip = &cg.pt.zcu.intern_pool;
        b.counts = coverage.enabled(cg.mod, func, cc, ip);
        b.watched = cg.mod.sanitize_thread and cc != .naked and !func.analysisUnordered(ip).disable_instrumentation;
    }
    // The passes have to know too.
    if (@hasField(ir.Func, "ptr")) f.ptr = b.ptr else if (b.ptr != .i64) return no("addresses of less than 64 bits");
    why = "?";
    if (b.watched) f.threads = try b.threadLibrary();
    try b.run();
    // Else `Inliner.run` does it.
    if (cg.pt.zcu.inliner == null) try b.guardEdges(s);
    return b;
}

fn speaks(cg: *const Ctx, cc: std.lang.CallingConvention.Tag) bool {
    return switch (cc) {
        .auto => true,
        .naked => cg.registers != null,
        .x86_64_sysv, .x86_64_win => cg.arch == .x86_64,
        .aarch64_aapcs, .aarch64_aapcs_darwin, .aarch64_aapcs_win => cg.arch == .aarch64,
        .riscv64_lp64 => cg.arch == .riscv64 and cg.target.ptrBitWidth() == 64,
        .riscv32_ilp32 => cg.arch == .riscv64 and cg.target.ptrBitWidth() == 32,
        .arm_aapcs, .arm_aapcs_vfp => cg.arch == .arm,
        // An ordinary function, for a microcontroller as it is and otherwise with a shell (shell.sig).
        .arm_interrupt => cg.arch == .arm,
        .riscv64_interrupt, .riscv64_preserve_most => cg.arch == .riscv64 and cg.target.ptrBitWidth() == 64,
        .riscv32_interrupt, .riscv32_preserve_most => cg.arch == .riscv64 and cg.target.ptrBitWidth() == 32,
        .aarch64_vfabi, .aarch64_preserve_most => cg.arch == .aarch64,
        .mips_interrupt => cg.arch == .mips and cg.target.cpu.arch.isMips32(),
        .m68k_interrupt => cg.arch == .m68k,
        .x86_sysv, .x86_win, .x86_mingw, .x86_stdcall, .x86_fastcall, .x86_thiscall, .x86_thiscall_mingw => cg.arch == .x86,
        .bpf_std => cg.arch == .bpf,
        .loongarch64_lp64 => cg.arch == .loongarch64 and cg.target.ptrBitWidth() == 64,
        .loongarch32_ilp32 => cg.arch == .loongarch64 and cg.target.ptrBitWidth() == 32,
        .s390x_sysv => cg.arch == .s390x,
        .mips_o32 => cg.arch == .mips and cg.target.cpu.arch.isMips32(),
        .mips64_n64 => cg.arch == .mips and cg.target.cpu.arch.isMips64(),
        .powerpc64_elf_v2 => cg.arch == .ppc and cg.arch.ppc.long and !cg.arch.ppc.elfv1,
        .powerpc64_elf => cg.arch == .ppc and cg.arch.ppc.elfv1,
        .powerpc_sysv => cg.arch == .ppc and !cg.arch.ppc.long,
        .sparc64_sysv => cg.arch == .sparc64 and cg.arch.sparc64.model == .v9,
        .sparc_sysv => cg.arch == .sparc64 and cg.arch.sparc64.model != .v9,
        .avr_gnu, .avr_signal, .avr_interrupt => cg.arch == .avr,
        .m68k_gnu, .m68k_sysv, .m68k_rtd => cg.arch == .m68k,
        .wasm_mvp => cg.arch == .wasm,
        else => false,
    };
}

/// Small functions, kept to be copied into their callers. The compiler collects every function
/// first (`defer_`), then looks at all of them (`summarize`, on many threads) and only then
/// generates code: what is inlined does not depend on which thread was faster.
pub const Inliner = struct {
    waiting: std.ArrayList(Waiting) = .empty,
    /// How often each function is called.
    calls: std.AutoHashMapUnmanaged(InternPool.Nav.Index, u32) = .empty,
    bodies: std.AutoHashMapUnmanaged(InternPool.Nav.Index, *const Kept) = .empty,
    lock: std.Io.Mutex = .init,
    /// `-flto`: C's functions, and those of this program that C can name.
    outside: lto_.Outside = .{},
    exports: std.array_hash_map.Auto(InternPool.Nav.Index, struct { name: InternPool.NullTerminatedString, kept: ?*const Kept = null }) = .empty,

    pub const Waiting = struct { func: InternPool.Index, air: Air };
    pub const Kept = struct {
        body: opt.inliner.Body,
        syms: []const Sym,
        /// Instructions left after optimization.
        cost: u32,
        call_align: u32,
        /// null: it is C's.
        mod: ?*const Module,

        /// For the backend: `run` with what it knows.
        pub const Job = struct {
            in: *Inliner,
            func: InternPool.Index,
            mem: []align(16) u8,
            insts: u32,
            pub fn run(x: Job, cx: *const Ctx) Error!void {
                return x.in.keep(cx, x.func, x.mem, x.insts);
            }
        };
    };
    /// Instructions one function may gain.
    const max_growth = 6000;
    /// A function with this many has as much memory as `drive` should take for that.
    const most_insts = 100_000;

    pub fn deinit(in: *Inliner, gpa: std.mem.Allocator) void {
        for (in.waiting.items) |*w| w.air.deinit(gpa);
        in.waiting.deinit(gpa);
        in.calls.deinit(gpa);
        var it = in.bodies.valueIterator();
        while (it.next()) |k| free(gpa, k.*);
        in.bodies.deinit(gpa);
        for (in.exports.values()) |*x| if (x.kept) |k| free(gpa, k);
        in.exports.deinit(gpa);
        in.outside.deinit(gpa);
    }
    fn free(gpa: std.mem.Allocator, k: *const Kept) void {
        gpa.free(k.body.insts);
        gpa.free(k.body.blocks);
        gpa.free(k.body.extra);
        gpa.free(k.body.slots);
        gpa.free(k.body.places);
        gpa.free(k.body.scopes);
        gpa.free(k.syms);
        gpa.destroy(k);
    }

    /// Before `summarize`: a function with one call may be larger than others and still be copied.
    /// Where its address is taken it is made for itself too, which costs only space.
    pub fn countCalls(in: *Inliner, zcu: *Zcu) std.mem.Allocator.Error!void {
        const ip = &zcu.intern_pool;
        in.calls.clearRetainingCapacity();
        for (in.waiting.items) |*w| for (w.air.instructions.items(.tag), 0..) |tag, n| {
            if (tag != .call and tag != .call_never_tail) continue;
            const known = w.air.unwrapCall(@fromBackingInt(@intCast(n))).callee.toInterned() orelse continue;
            const nav = switch (ip.indexToKey(known)) {
                .func => |x| x.owner_nav,
                .ptr => |p| if (p.byte_offset == 0 and p.base_addr == .nav) p.base_addr.nav else continue,
                else => continue,
            };
            const e = try in.calls.getOrPutValue(zcu.gpa, nav, 0);
            e.value_ptr.* += 1;
        };
    }
    fn isOnce(in: *const Inliner, nav: InternPool.Nav.Index) bool {
        return in.calls.get(nav) == 1 and !in.exports.contains(nav);
    }

    /// Keeps the function when it is one that callers may want. Runs on any thread.
    pub fn summarize(in: *Inliner, pt: Zcu.PerThread, func_index: InternPool.Index, whole: *const Air) std.mem.Allocator.Error!void {
        const zcu = pt.zcu;
        const gpa = zcu.gpa;
        const ip = &zcu.intern_pool;
        const func = zcu.funcInfo(func_index);
        const mod = zcu.navFileScope(func.owner_nav).mod.?;
        if (whole.instructions.len > @as(usize, if (in.isOnce(func.owner_nav)) 2400 else 1500) or !usable(mod)) return;
        const fn_type: Type = .fromInterned(func.ty);
        const info = zcu.typeToFunc(fn_type).?;
        // Of functions with a convention of C only C wants copies.
        if (info.cc != .auto and !in.exports.contains(func.owner_nav)) return;
        if (info.is_noinline or Type.fromInterned(info.return_type).isNoReturn(zcu)) return;
        // Legalizing changes the instructions, and code generation will do it again.
        var air: Air = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
        defer air.deinit(gpa);
        if (codegen.legalizeFeatures(pt, func.owner_nav)) |features| try air.legalize(pt, features);
        var liveness: Air.Liveness = try .analyze(zcu, air, ip);
        defer liveness.deinit(gpa);
        const target = &mod.resolved_target.result;
        const insts: u32 = @intCast(air.instructions.len * 6 + 1000);
        const mem = try gpa.alignedAlloc(u8, .@"16", @as(usize, insts) * per_inst + (1 << 16));
        defer gpa.free(mem);
        const x: Kept.Job = .{ .in = in, .func = func_index, .mem = mem, .insts = insts };
        (switch (target.cpu.arch) {
            .x86_64 => X86.summarize(pt, func_index, air, liveness, x),
            .aarch64, .aarch64be => Arm.summarize(pt, func_index, air, liveness, x),
            .riscv32, .riscv32be, .riscv64, .riscv64be => Riscv.summarize(pt, func_index, air, liveness, x),
            .arm, .armeb, .thumb, .thumbeb => Arm32.summarize(pt, func_index, air, liveness, x),
            .x86 => X86_32.summarize(pt, func_index, air, liveness, x),
            .bpfel, .bpfeb => Bpf.summarize(pt, func_index, air, liveness, x),
            .loongarch32, .loongarch64 => Loong.summarize(pt, func_index, air, liveness, x),
            .s390x => Z.summarize(pt, func_index, air, liveness, x),
            .sparc64 => Sparc.summarize(pt, func_index, air, liveness, x),
            .m68k => M68k.summarize(pt, func_index, air, liveness, x),
            .wasm32, .wasm64 => Wasm.summarize(pt, func_index, air, liveness, x),
            .powerpc, .powerpcle, .powerpc64, .powerpc64le => Ppc.summarize(pt, func_index, air, liveness, x),
            else => |arch| if (arch.isMips()) Mips.summarize(pt, func_index, air, liveness, x) else return,
        }) catch |e| switch (e) {
            error.OutOfMemory => |y| return y,
            error.NoSpace, error.Unsupported => {},
        };
    }
    /// Whether others announce or count what they do, and this one does not.
    fn silent(cg: *const Ctx, info: InternPool.Key.Func) bool {
        return (cg.mod.sanitize_thread or cg.mod.fuzz or cg.pt.zcu.coverage.guards != null) and info.analysisUnordered(&cg.pt.zcu.intern_pool).disable_instrumentation;
    }
    pub fn keep(in: *Inliner, cg: *const Ctx, func: InternPool.Index, mem: []align(16) u8, insts: u32) Error!void {
        const gpa = cg.gpa;
        const info = cg.pt.zcu.funcInfo(func);
        // Nor its code in a function that announces or counts what it does.
        if (silent(cg, info)) return no("no instrumentation");
        var named = cg.*;
        named.func = &info;
        // Only the function that the copy is in shows its variables.
        named.follows = false;
        var s: ir.Scratch = .{ .mem = mem };
        var f: ir.Func = undefined;
        const b = try start(&named, &s, &f, insts);
        // The caller announces the accesses of the copy.
        f.threads = null;
        // Its variables count in the frame they end up in.
        f.canary = null;
        const once = in.isOnce(info.owner_nav);
        if (f.n > @as(u32, if (once) 4800 else 3000)) return;
        // Its operands are part of this function's AIR.
        for (b.syms[0..b.nsym]) |x| if (x == .assembly) return no("inline assembly");
        // Between two functions nothing keeps floats away from it.
        if (b.fp0) return no("a result in fp0");
        const k = try gpa.create(Kept);
        errdefer gpa.destroy(k);
        f.copiers = b.copiers();
        const made = try opt.compact.run(&f, &s);
        const mark = s.pos;
        const small = if (made) try opt.compact.body(&f, &s) else opt.inliner.body(&f);
        const i = try gpa.dupe(ir.Inst, small.insts);
        errdefer gpa.free(i);
        const bl = try gpa.dupe(ir.Block, small.blocks);
        errdefer gpa.free(bl);
        const x = try gpa.dupe(u32, small.extra);
        errdefer gpa.free(x);
        const sl = try gpa.dupe(ir.Slot, small.slots);
        errdefer gpa.free(sl);
        const pl = try gpa.dupe(ir.Place, f.places[0..f.np]);
        errdefer gpa.free(pl);
        const sc = try gpa.dupe(ir.Scope, f.scopes[0..f.nsc]);
        errdefer gpa.free(sc);
        const sy = try gpa.dupe(Sym, b.syms[0..b.nsym]);
        errdefer gpa.free(sy);
        s.pos = mark;
        try opt.optimize(&f, &s, .{});
        const cost = opt.whole.cost(&f);
        if (cost > @as(u32, if (once) opt.whole.max_once else opt.whole.max_cost)) return no("large");
        k.* = .{ .body = .{
            .insts = i,
            .blocks = bl,
            .extra = x,
            .slots = sl,
            .func = if (cg.mod.strip) none else @backingInt(func),
            .places = pl,
            .scopes = sc,
        }, .syms = sy, .cost = cost, .call_align = b.call_align, .mod = cg.mod };
        const io = cg.pt.zcu.comp.io;
        in.lock.lockUncancelable(io);
        defer in.lock.unlock(io);
        const zcu = cg.pt.zcu;
        if (zcu.typeToFunc(.fromInterned(info.ty)).?.cc != .auto) {
            in.exports.getPtr(info.owner_nav).?.kept = k;
        } else try in.bodies.putNoClobber(gpa, info.owner_nav, k);
    }

    const Call = struct { v: V, depth: u8, again: u8 };

    pub fn run(in: *const Inliner, b: *Build, self: InternPool.Nav.Index, s: *ir.Scratch) Error!void {
        // The calls that copies bring along count, too.
        defer b.f.copiers = b.copiers();
        try in.copy(b, self, s);
        try b.guardEdges(s);
    }
    fn copy(in: *const Inliner, b: *Build, self: InternPool.Nav.Index, s: *ir.Scratch) Error!void {
        // The start of a program would take `main` in, which then counted nothing.
        if (b.cg.func) |func| if (silent(b.cg, func.*)) return;
        if (!b.f.has_call) return;
        // Code that must not call the libraries of the sanitizers would get what does.
        if ((b.cg.mod.sanitize_thread and !b.watched) or (b.cg.mod.fuzz and !b.counts)) return;
        const f = b.f;
        const mark = s.pos;
        defer s.pos = mark;
        // Places the front end says are rare.
        const rare = try s.fill(bool, f.blocks.len, false);
        for (f.blocks[0..f.nb]) |*x| {
            if (x.hint == 1) rare[x.succ[0]] = true;
            if (x.hint == 2 and x.succ[1] != none) rare[x.succ[1]] = true;
        }
        const list = try s.take(Call, 1024 + f.insts.len / 16);
        const symbols = try s.take(u32, 2048);
        var n: usize = 0;
        for (0..f.n) |v| if (f.insts[v].op == .call and n < list.len) {
            list[n] = .{ .v = @intCast(v), .depth = 0, .again = 0 };
            n += 1;
        };
        const small = b.cg.mod.optimize_mode == .small;
        const has_c = in.outside.names.count() != 0 and !b.cg.mod.sanitize_thread and !b.cg.mod.fuzz;
        const keys: lto_.Keys = if (has_c) lto_.keysOf(b.cg.mod) else undefined;
        const limit = f.n + max_growth - 200;
        var at: usize = 0;
        while (at < n) : (at += 1) {
            const c = list[at];
            const i = &f.insts[c.v];
            if (i.aux == none) continue;
            const k: *const Kept = switch (b.syms[i.aux]) {
                .nav => |x| in.bodies.get(x) orelse k: {
                    if (!has_c) continue;
                    const ip = &b.cg.pt.zcu.intern_pool;
                    const y = ip.getNav(x).getExtern(ip) orelse continue;
                    if (y.linkage != .strong or y.is_dll_import or y.lib_name != .none) continue;
                    break :k in.outside.find(y.name.toSlice(ip), &keys) orelse continue;
                },
                // C calls C.
                .name => |x| if (has_c) in.outside.find(x, &keys) orelse continue else continue,
                else => continue,
            };
            if (k.mod) |mod| if (mod != b.cg.mod and !alike(mod, b.cg.mod)) continue;
            const is_self = b.syms[i.aux] == .nav and b.syms[i.aux].nav == self;
            var most: u32 = if (small) 8 else if (rare[i.block]) 6 else 45;
            if (!small and !rare[i.block]) {
                // Known arguments make the copy smaller than the original.
                const ar = f.args(c.v);
                var j: usize = 0;
                while (j < ar.len) : (j += 2) switch (f.insts[ar[j]].op) {
                    .iconst => most += 6,
                    .sym => most += 10,
                    .slot => most += 6,
                    else => {},
                };
                most = @min(most, 110);
            }
            if (c.depth == 0 and !is_self and !rare[i.block]) switch (b.syms[i.aux]) {
                .nav => |x| if (in.isOnce(x) and opt.whole.frameOf(k.body) <= opt.whole.max_frame) {
                    most = opt.whole.max_once;
                },
                else => {},
            };
            const again = c.again + @intFromBool(is_self);
            if (again > 2 or c.depth > 8) continue;
            if (is_self and k.cost > 25) continue;
            if (k.syms.len > symbols.len) continue;
            if (k.cost > most) {
                if (most < 45 or !opt.whole.knows(f, c.v)) continue;
                if (try opt.known.cost(f, c.v, k.body, s) > most) continue;
            }
            if (!opt.inliner.possible(f, c.v, k.body)) continue;
            if (f.n + k.body.insts.len > limit) {
                if (k.cost > opt.whole.max_tiny or small) continue;
                // The passes need some, too.
                if (!opt.inliner.hasRoom(f, k.body)) {
                    if (f.insts.len >= most_insts) continue;
                    return error.NoSpace;
                }
            }
            for (k.syms, symbols[0..k.syms.len]) |x, *y| y.* = try b.number(x);
            const first = f.n;
            const was_rare = rare[i.block];
            const blocks = f.nb;
            try opt.inliner.expand(f, c.v, k.body, symbols[0..k.syms.len]);
            @memset(rare[blocks..f.nb], was_rare);
            for (f.blocks[blocks..f.nb]) |*x| {
                if (x.hint == 1) rare[x.succ[0]] = true;
                if (x.hint == 2 and x.succ[1] != none) rare[x.succ[1]] = true;
            }
            b.call_align = @max(b.call_align, k.call_align);
            for (first..first + k.body.insts.len) |v| if (f.insts[v].op == .call and n < list.len) {
                list[n] = .{ .v = @intCast(v), .depth = c.depth + 1, .again = again };
                n += 1;
            };
        }
    }

    pub fn usable(mod: *const Module) bool {
        return mod.optimize_mode != .debug and !mod.valgrind and mod.patchable_function_entry == 0;
    }
    fn alike(x: *const Module, y: *const Module) bool {
        return x.optimize_mode == y.optimize_mode and x.fuzz == y.fuzz and x.sanitize_thread == y.sanitize_thread and
            x.stack_protector == y.stack_protector and
            x.resolved_target.result.cpu.features.eql(y.resolved_target.result.cpu.features);
    }
};

pub const Sym = union(enum) {
    nav: InternPool.Nav.Index,
    uav: InternPool.Key.Ptr.BaseAddr.Uav,
    /// A function by name.
    name: []const u8,
    /// Data the compiler makes from a type.
    lazy: InternPool.Index,
    /// Code the compiler makes from a type.
    lazy_code: InternPool.Index,
    /// This thread's own copy of a variable. "Called": finding it takes registers.
    tls: InternPool.Nav.Index,
    /// "Called": the instruction that stops for a debugger.
    breakpoint,
    /// "Called": its text.
    assembly: *const Assembly,
    /// "Called", x86-64 only: `lock cmpxchg16b [rdi]`.
    cas16,
    /// "Called": adds one to the next counter of the fuzzer (coverage.sig). It changes no register
    /// that the optimizer uses. Every copy of it has a counter of its own.
    count,
    /// "Called": the register that `stack_protector.register` names gets the guard value (stack_protector.sig), and no
    /// other one changes.
    guard,
    /// "Called", x86-64 and ARM64 only: what `std.atomic.spinLoopHint` is there. It changes nothing.
    pause,
    /// "Called", x86-64 and ARM64 only: fetches what the first register for an argument of C's
    /// functions on Linux has the address of. It changes nothing.
    prefetch: opt.prefetch.How,
    /// "Called", PowerPC of 64 bits and z/Architecture only: moves a vector between its register and the
    /// memory whose address is in the first register for an argument. It changes nothing else.
    vector: vector_calls.Move,
};

/// The parts of a value: each a piece of at most a register, at its place in memory.
pub const Flat = struct {
    n: usize = 0,
    off: [max]u32 = undefined,
    ty: [max]Ty = undefined,
    /// Integers, or their upper halves, that have fewer bytes in memory than a register: how many.
    /// As values their upper bits repeat the sign or are zero. 0: all of it is in memory.
    cut: [max]u8 = @splat(0),
    /// Those of them that have a sign.
    signed: u8 = 0,
    const max = 8;

    /// What part `k` is in memory; `.void` where that is no type.
    pub fn stored(x: *const Flat, k: usize) Ty {
        return if (x.isCut(k)) Ty.int(x.cut[k]) else x.ty[k];
    }
    /// Bytes of part `k` in memory.
    fn bytes(x: *const Flat, k: usize) u32 {
        return if (x.isCut(k)) x.cut[k] else x.ty[k].size();
    }
    fn isCut(x: *const Flat, k: usize) bool {
        return x.cut[k] != 0;
    }
    /// Whether each part has a type in memory.
    fn plain(x: *const Flat) bool {
        for (0..x.n) |k| if (x.stored(k) == .void) return false;
        return true;
    }
    fn isSigned(x: *const Flat, k: usize) bool {
        return (x.signed >> @intCast(k)) & 1 != 0;
    }
    fn add(x: *Flat, off: u64, ty: Ty) bool {
        if (x.n == max) return false;
        x.off[x.n] = @intCast(off);
        x.ty[x.n] = ty;
        x.n += 1;
        return true;
    }
};

pub const Build = struct {
    /// For `why`.
    doing: Air.Inst.Tag = .arg,
    cg: *const Ctx,
    f: *ir.Func,
    cur: B = 0,
    done: bool = false,
    /// Where the source is now: `ir.Func.places`.
    loc: u32 = 0,
    /// The function inlined by the front end that it is in: `ir.Func.scopes`.
    scope: u32 = 0,
    /// Those around it without a scope: they stand where they are called.
    inlined: u32 = 0,
    val: []u32,
    target: []Target,
    leaves: []V,
    /// Of instructions that give a vector of `bool`: the same as a mask, where that is known.
    masks: []Mask = &.{},
    /// For what has to live as long as the function; it is only taken from while building.
    scratch: *ir.Scratch,
    nleaf: u32 = 0,
    syms: []Sym,
    nsym: u32 = 0,
    switches: []Case,
    nswitch: usize = 0,
    args: [max_args][]const V = undefined,
    nargs: usize = 0,
    next_arg: usize = 0,
    ret: Conv.Ret = .{ .value = .{} },
    ret_ptr: V = none,
    /// `Conv.fp0` of this function.
    fp0: bool = false,
    /// `Conv.pop` of this function.
    pop: u32 = 0,
    /// The function that is called now is one of the compiler's library.
    of_library: bool = false,
    cc: std.lang.CallingConvention,
    call_align: u32,
    /// Of a function with variable arguments, and the slot where their registers are.
    va: ?VarArgs = null,
    va_area: u32 = none,
    /// `VarArgs.area` as this function got it.
    va_given: V = none,
    /// WebAssembly: the type of the function that is called next.
    callee: u32 = none,
    /// The address of the error return trace, when this function has one.
    trace: V = none,
    /// The register it goes back in.
    trace_back: u32 = none,
    /// Bytes of this function's arguments on the stack.
    stack_in: u32 = 0,
    /// Solana's loader: the function that the next `invoke` calls, when that is known.
    known: ?InternPool.Nav.Index = null,
    /// The type of an address, and of `usize`.
    ptr: Ty,
    /// With `Ctx.vars`: the arguments and variables of the function, but not of what is inlined.
    vars: []Var = &.{},
    nvar: usize = 0,
    /// The variables stay where they are and the optimizer says where that is, which is all that
    /// happens for `vars` then.
    follow: bool = false,
    said: []opt.variables.Said = &.{},
    nsaid: usize = 0,
    /// Variables without a slot so far.
    loose_vars: u32 = 0,
    /// What `read` and `write` get may be at any address, whatever its type says.
    rough: bool = false,
    /// With `Can.strict`: at what multiple it is at least; 0: as its type says.
    near: u32 = 0,
    /// `-ffuzz`: see `point`.
    counts: bool = false,
    /// `-fsanitize-thread`: atomic operations are done by its library, which hears of all accesses.
    watched: bool = false,
    /// What a call of the function that finds the guard value changed needs as `call_align`.
    guard_align: u32 = 1,

    pub const Var = struct {
        /// Empty: it has none. Of the function's AIR or its file's ZIR.
        name: []const u8,
        arg: bool,
        ty: Type,
        at: union(enum) {
            slot: u32,
            /// The slot has its address.
            pointer: u32,
            known: Value,
        },
    };

    /// All bits of each lane of `v` that says true, and none of the others; the other way round if
    /// `not`.
    const Mask = struct { v: V, ty: Ty, not: bool = false };
    /// Of a block: where it ends and the slot of its result. Of a loop: its start.
    const Target = struct { block: B, slot: u32 };
    /// Everything from `lo` to `hi`, both included and without sign.
    const Case = struct { lo: u64, hi: u64, to: B };
    const max_args = 48;
    const Num = struct { bits: u32, signed: bool };

    // Small helpers.

    fn add(b: *Build, x: ir.Inst) Error!V {
        var i = x;
        i.loc = b.loc;
        return b.f.append(b.cur, i);
    }
    pub fn con(b: *Build, ty: Ty, x: i64) Error!V {
        return b.add(.{ .op = .iconst, .ty = ty, .imm = if (ty.isInt()) ir.signExtend(x, ty.bits()) else x });
    }
    pub fn bin(b: *Build, op: ir.Op, ty: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .a = x, .b = y });
    }
    pub fn imm(b: *Build, op: ir.Op, ty: Ty, x: V, y: i64) Error!V {
        return b.bin(op, ty, x, try b.con(ty, y));
    }
    fn un(b: *Build, op: ir.Op, ty: Ty, x: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .a = x });
    }
    fn conv(b: *Build, op: ir.Op, ty: Ty, from: Ty, x: V) Error!V {
        return b.add(.{ .op = op, .ty = ty, .from = from, .a = x });
    }
    fn cmp(b: *Build, cc: ir.Cc, ty: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = .icmp, .ty = ty, .cc = cc, .a = x, .b = y });
    }
    fn sel(b: *Build, ty: Ty, c: V, x: V, y: V) Error!V {
        return b.add(.{ .op = .select, .ty = ty, .a = c, .b = x, .c = y });
    }
    /// Any integer to another width.
    pub fn resize(b: *Build, x: V, from: Ty, signed: bool, to: Ty) Error!V {
        if (from == to) return x;
        if (from.size() > to.size()) return b.conv(.trunc, to, from, x);
        return b.conv(if (signed) .sext else .zext, to, from, x);
    }
    fn newBlock(b: *Build) Error!B {
        return b.f.newBlock();
    }
    fn goto(b: *Build, t: B) Error!void {
        _ = try b.add(.{ .op = .br });
        b.f.blocks[b.cur].succ = .{ t, none };
        b.done = true;
    }
    fn branch(b: *Build, c: V, t: B, e: B, hint: u8) Error!void {
        _ = try b.add(.{ .op = .cbr, .a = c });
        b.f.blocks[b.cur].succ = .{ t, e };
        b.f.blocks[b.cur].hint = hint;
        b.done = true;
    }
    fn enter(b: *Build, t: B) void {
        b.cur = t;
        b.done = false;
    }
    fn slotFor(b: *Build, size: u64, al: InternPool.Alignment) Error!u32 {
        if (size > 1 << 24) return no("large variable");
        const lg = @max(@as(u32, al.toLog2Units()), if (size >= 16) @as(u32, 4) else if (size >= 8) @as(u32, 3) else 0);
        if (lg > 7) return no("alignment");
        return b.f.newSlot(@intCast(@max(size, 1)), @intCast(lg));
    }
    /// The same for a value: nothing but this function sees where it is.
    fn slotOf(b: *Build, ty: Type) Error!u32 {
        return b.slotFor(b.tySize(ty), b.tyAlign(ty).min(.fromByteUnits(128)));
    }
    /// The address of new memory of its own.
    pub fn fresh(b: *Build, size: u64, al: InternPool.Alignment) Error!V {
        // The library takes large integers in pieces of 64 bits; their types may end earlier.
        const room = if (b.ptr != .i64 and size > 8) std.mem.alignForward(u64, size, 8) else size;
        if (al.toLog2Units() <= 7) return b.slotAddr(try b.slotFor(room, al));
        // More than frames promise: round up inside a larger one.
        const n: i64 = @intCast(al.toByteUnits().?);
        if (n > 1 << 16) return no("alignment");
        const p = try b.slotAddr(try b.slotFor(room + @as(u64, @intCast(n)), .@"16"));
        return b.imm(.@"and", b.ptr, try b.imm(.add, b.ptr, p, n - 1), -n);
    }
    fn slotAddr(b: *Build, s: u32) Error!V {
        return b.add(.{ .op = .slot, .ty = b.ptr, .aux = s });
    }
    pub fn tyAlign(b: *Build, ty: Type) InternPool.Alignment {
        return ty.abiAlignment(b.cg.pt.zcu);
    }
    pub fn tySize(b: *Build, ty: Type) u64 {
        return ty.abiSize(b.cg.pt.zcu);
    }
    pub fn plus(b: *Build, p: V, off: i64) Error!V {
        if (off == 0) return p;
        const d = b.f.insts[p];
        switch (d.op) {
            .slot, .sym => {
                var i = d;
                i.imm += off;
                i.prev = none;
                i.next = none;
                return b.add(i);
            },
            .add => if (b.f.constOf(d.b)) |x| return b.imm(.add, b.ptr, d.a, x + off),
            else => {},
        }
        return b.imm(.add, b.ptr, p, off);
    }
    pub fn load(b: *Build, ty: Ty, p: V, off: i64) Error!V {
        return b.add(.{ .op = .load, .ty = ty, .a = p, .imm = off });
    }
    pub fn store(b: *Build, ty: Ty, p: V, off: i64, x: V) Error!void {
        _ = try b.add(.{ .op = .store, .ty = ty, .a = p, .imm = off, .c = x });
    }
    fn symbol(b: *Build, x: Sym, off: i64) Error!V {
        return b.add(.{ .op = .sym, .ty = b.ptr, .aux = try b.number(x), .imm = off });
    }
    /// The symbols of what copies and fills memory, where they have been asked for.
    fn copiers(b: *const Build) ir.Copiers {
        var r: ir.Copiers = .{};
        for (b.syms[0..b.nsym], 0..) |x, i| if (x == .name) {
            if (std.mem.eql(u8, x.name, "memcpy")) r.copy[0] = @intCast(i);
            if (std.mem.eql(u8, x.name, "memmove")) r.copy[1] = @intCast(i);
            if (std.mem.eql(u8, x.name, "memset")) r.fill[0] = @intCast(i);
        };
        return r;
    }
    pub fn number(b: *Build, x: Sym) Error!u32 {
        for (b.syms[0..b.nsym], 0..) |y, i| {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) continue;
            if (switch (x) {
                .nav => |n| n == y.nav,
                .uav => |u| u.val == y.uav.val and u.orig_ty == y.uav.orig_ty,
                .name => |n| std.mem.eql(u8, n, y.name),
                .lazy => |n| n == y.lazy,
                .lazy_code => |n| n == y.lazy_code,
                .tls => |n| n == y.tls,
                .breakpoint, .cas16, .count, .guard, .pause => true,
                .assembly => |n| n == y.assembly,
                .prefetch => |n| n == y.prefetch,
                .vector => |n| std.meta.eql(n, y.vector),
            }) return @intCast(i);
        }
        if (b.nsym == b.syms.len) return error.NoSpace;
        b.syms[b.nsym] = x;
        b.nsym += 1;
        return b.nsym - 1;
    }

    // Types.

    pub fn num(b: *Build, ty: Type) Num {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .bool => .{ .bits = 1, .signed = false },
            .int, .@"enum", .error_set, .@"struct", .@"union" => blk: {
                switch (ty.zigTypeTag(zcu)) {
                    .@"struct", .@"union" => if (ty.containerLayout(zcu) != .@"bitpack") break :blk .{ .bits = @intCast(@min(64, 8 * ty.abiSize(zcu))), .signed = false },
                    else => {},
                }
                const i = ty.intInfo(zcu);
                break :blk .{ .bits = i.bits, .signed = i.signedness == .signed };
            },
            else => .{ .bits = 64, .signed = false },
        };
    }
    /// The parts of `ty`, or null when a value of it stays in memory.
    pub fn flat(b: *Build, ty: Type) ?Flat {
        var x: Flat = .{};
        return if (b.flatten(ty, 0, &x)) x else null;
    }
    /// An integer, or a type that is one in memory. Above 64 bits it has two parts.
    fn wholeInt(b: *Build, ty: Type, off: u64, out: *Flat) bool {
        const size = ty.abiSize(b.cg.pt.zcu);
        if (size == 16) return out.add(off + b.halfAt(0), .i64) and out.add(off + b.halfAt(1), .i64);
        if (size > 16) return false;
        // Where integers have the alignment of a register of 32 bits or less, they may end anywhere.
        var cut: u8 = 0;
        if (size > 8) {
            cut = @intCast(size - 8);
            if (!out.add(if (b.f.big) off + cut else off, .i64) or !out.add(if (b.f.big) off else off + 8, .i64)) return false;
        } else {
            const whole: u32 = @intCast(std.math.ceilPowerOfTwoAssert(u64, size));
            if (whole != size) cut = @intCast(size);
            if (!out.add(off, Ty.int(whole))) return false;
        }
        if (cut == 0) return true;
        out.cut[out.n - 1] = cut;
        if (b.num(ty).signed) out.signed |= @as(u8, 1) << @intCast(out.n - 1);
        return true;
    }
    /// Where in 16 bytes of memory the lower (0) and the upper half (1) of an integer is.
    fn halfAt(b: *Build, k: usize) u32 {
        return if ((k != 0) != b.f.big) 8 else 0;
    }
    /// The same for piece `k`, from the lowest, of an integer of `size` bytes.
    fn limbAt(b: *Build, size: u64, k: usize) i64 {
        return @intCast(if (b.f.big) size - 8 * (k + 1) else 8 * k);
    }
    fn wide(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return false;
        const size = ty.abiSize(zcu);
        return size > 8 and size <= 16 and switch (ty.zigTypeTag(zcu)) {
            .int, .@"enum" => true,
            .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
            else => false,
        };
    }
    fn flatten(b: *Build, ty: Type, off: u64, out: *Flat) bool {
        const zcu = b.cg.pt.zcu;
        const ip = &zcu.intern_pool;
        if (!ty.hasRuntimeBits(zcu)) return true;
        switch (ty.zigTypeTag(zcu)) {
            .bool, .int, .@"enum", .error_set => {
                return b.wholeInt(ty, off, out);
            },
            .float => return switch (ty.floatBits(b.cg.target)) {
                32 => out.add(off, if (b.cg.can.float) .f32 else .i32),
                64 => out.add(off, if (b.cg.can.float and b.cg.can.double) .f64 else .i64),
                // Bits that only the library computes with.
                16 => out.add(off, .i16),
                // Without a type in C it is a structure of these two, on every processor.
                80 => if (b.f.big and std.sig.target.compilerRtFloatAbi(b.cg.target, 80) == .hard) out.add(off + @as(u64, if (b.cg.arch == .m68k) 4 else 2), .i64) and out.add(off, .i16) else out.add(off, .i64) and out.add(off + 8, .i16),
                128 => out.add(off + b.halfAt(0), .i64) and out.add(off + b.halfAt(1), .i64),
                else => false,
            },
            .pointer => {
                if (!out.add(off, b.ptr)) return false;
                return !ty.isSlice(zcu) or out.add(off + b.ptr.size(), b.ptr);
            },
            .optional => {
                const child = ty.optionalChild(zcu);
                if (ty.optionalReprIsPayload(zcu)) return b.flatten(child, off, out);
                return b.flatten(child, off, out) and out.add(off + child.abiSize(zcu), .i8);
            },
            .error_union => {
                const p = ty.errorUnionPayload(zcu);
                return b.flatten(p, off + codegen.errUnionPayloadOffset(p, zcu), out) and
                    b.flatten(ty.errorUnionSet(zcu), off + codegen.errUnionErrorOffset(p, zcu), out);
            },
            .vector => {
                const t = b.vecTy(ty) orelse return false;
                return out.add(off, t);
            },
            .@"struct" => {
                if (ty.containerLayout(zcu) == .@"bitpack") {
                    return b.wholeInt(ty, off, out);
                }
                var used: u64 = 0;
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    const field = ty.fieldType(i, zcu);
                    if (!b.flatten(field, off + ty.structFieldOffset(i, zcu), out)) return false;
                    if (field.hasRuntimeBits(zcu)) used += field.abiSize(zcu);
                }
                // What is between the fields of an extern struct goes along: somebody may hash or
                // compare its bytes, and `std.mem.zeroes` promises zeros there.
                return ty.containerLayout(zcu) != .@"extern" or used == ty.abiSize(zcu);
            },
            .@"union" => {
                if (ty.containerLayout(zcu) == .@"bitpack") {
                    return b.wholeInt(ty, off, out);
                }
                const l = ty.unionGetLayout(zcu);
                if (l.payload_size != 0 or l.tag_size == 0) return false;
                return b.flatten(ty.unionTagTypeRuntime(zcu).?, off, out);
            },
            else => {
                _ = ip;
                return false;
            },
        }
    }
    /// f16, f80 and f128, and the others where the processor has none: no instruction here
    /// computes with them.
    fn oddFloat(b: *Build, ty: Type) bool {
        if (!ty.isRuntimeFloat()) return false;
        const n = ty.floatBits(b.cg.target);
        return (n != 32 and n != 64) or !b.cg.can.float or (n == 64 and !b.cg.can.double);
    }
    /// An integer that takes 64 bits on its way to a float or from one, and the registers for floats
    /// of this processor have only 32. (RISC-V does it in one step all the same.)
    fn farInt(b: *Build, n: Num) bool {
        return b.cg.arch == .loongarch64 and !b.cg.can.double and (n.bits > 32 or (n.bits == 32 and !n.signed));
    }
    /// An integer of more than 128 bits: in memory, and the library computes with it.
    fn big(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        if (!ty.hasRuntimeBits(zcu)) return false;
        return switch (ty.zigTypeTag(zcu)) {
            .int, .@"enum" => true,
            .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
            else => false,
        } and ty.intInfo(zcu).bits > 128;
    }
    fn bigNum(b: *Build, ty: Type) Error!Num {
        const n = b.num(ty);
        return if (n.bits > 4096) no("integer above 4096 bits") else n;
    }
    /// A vector whose elements lie in memory as an array's do. One of `bool` has a bit for each,
    /// but in WebAssembly a byte.
    fn likeArray(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        const child = ty.childType(zcu);
        return !b.ofBits(ty) and child.abiSize(zcu) * ty.vectorLen(zcu) <= ty.abiSize(zcu);
    }
    fn ofBits(b: *Build, ty: Type) bool {
        return b.cg.arch != .wasm and ty.childType(b.cg.pt.zcu).toIntern() == .bool_type;
    }
    fn vecTy(b: *Build, ty: Type) ?Ty {
        if (!b.cg.can.vec) return null;
        const zcu = b.cg.pt.zcu;
        const child = ty.childType(zcu);
        const e: Ty = switch (child.zigTypeTag(zcu)) {
            .int => if (child.intInfo(zcu).bits == child.abiSize(zcu) * 8) Ty.int(@intCast(@min(child.abiSize(zcu), 16))) else .void,
            .float => switch (child.floatBits(b.cg.target)) {
                32 => if (b.cg.can.float) .f32 else .void,
                64 => if (b.cg.can.float and b.cg.can.double) .f64 else .void,
                else => .void,
            },
            else => .void,
        };
        if (e == .void or !b.cg.can.vec) return null;
        // Of a shorter one the upper lanes are anything, as they are in its memory.
        const size = ty.abiSize(zcu);
        if (@as(u64, e.size()) * ty.vectorLen(zcu) > size) return null;
        if (b.f.big and @as(u64, e.size()) * ty.vectorLen(zcu) != size) return null;
        if (size == 32 and !b.cg.can.wide) return null;
        if (size != 16 and size != 32) return null;
        return Ty.vec(e, @intCast(size));
    }
    /// For a vector of less than 16 bytes: the one of 16 bytes whose lowest lanes work on it. Such a value
    /// stays in memory, which for the optimizer is a number in a register; `lanes` and `setLanes` go
    /// between the two.
    fn shortTy(b: *Build, ty: Type) ?Ty {
        const zcu = b.cg.pt.zcu;
        if (!b.cg.can.vec or b.f.big or b.ptr != .i64 or ty.zigTypeTag(zcu) != .vector) return null;
        const child = ty.childType(zcu);
        const e: Ty = switch (child.zigTypeTag(zcu)) {
            .int => if (child.intInfo(zcu).bits == child.abiSize(zcu) * 8 and child.abiSize(zcu) <= 8) Ty.int(@intCast(child.abiSize(zcu))) else return null,
            .float => switch (child.floatBits(b.cg.target)) {
                32 => if (b.cg.can.float) .f32 else return null,
                64 => if (b.cg.can.double) .f64 else return null,
                else => return null,
            },
            else => return null,
        };
        const size = ty.abiSize(zcu);
        if (size > 8 or !std.math.isPowerOfTwo(size) or size != e.size() * ty.vectorLen(zcu)) return null;
        return Ty.vec(e, 16);
    }
    fn laneTy(b: *Build, ty: Type) Error!Ty {
        return b.shortTy(ty) orelse b.one(ty);
    }
    /// A vector of 16 bytes; what is above a shorter one is anything.
    fn lanes(b: *Build, ref: Air.Inst.Ref) Error!V {
        const ty = b.cg.typeOf(ref);
        const t = b.shortTy(ty) orelse return b.get1(ref);
        const e = Ty.int(@intCast(b.tySize(ty)));
        const x = try b.resize(try b.load(e, try b.get1(ref), 0), e, false, .i64);
        return b.recast(t, .v2i64, try b.add(.{ .op = .splat, .ty = .v2i64, .from = .i64, .a = x }));
    }
    fn setLanes(b: *Build, i: Air.Inst.Index, ty: Type, x: V) Error!void {
        const t = b.shortTy(ty) orelse return b.set(i, &.{x});
        const e = Ty.int(@intCast(b.tySize(ty)));
        const y = try b.add(.{ .op = .extract, .ty = .i64, .from = .v2i64, .a = try b.recast(.v2i64, t, x) });
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        try b.store(e, p, 0, try b.resize(y, .i64, false, e));
        try b.set(i, &.{p});
    }
    /// The one part of a scalar or vector.
    pub fn one(b: *Build, ty: Type) Error!Ty {
        const x = b.flat(ty) orelse {
            const text = "no {t} on values of this type: {f}";
            return no(std.fmt.bufPrint(&odd_text, text, .{ b.doing, ty.fmt(b.cg.pt.zcu) }) catch "no operation on values of this type");
        };
        if (x.n != 1) return no("a scalar was expected");
        return x.ty[0];
    }

    // Values.

    pub fn keep(b: *Build, vs: []const V) Error![]V {
        if (b.leaves.len - b.nleaf < vs.len) return error.NoSpace;
        const r = b.leaves[b.nleaf..][0..vs.len];
        @memcpy(r, vs);
        b.nleaf += @intCast(vs.len);
        return r;
    }
    fn set(b: *Build, i: Air.Inst.Index, vs: []const V) Error!void {
        const at = b.nleaf;
        _ = try b.keep(vs);
        b.val[@backingInt(i)] = at;
    }
    fn count(b: *Build, ty: Type) usize {
        return if (b.flat(ty)) |x| x.n else 1;
    }
    /// The parts of an operand; for a value that lives in memory, its address.
    fn get(b: *Build, ref: Air.Inst.Ref) Error![]const V {
        const ty = b.cg.typeOf(ref);
        if (ref.toInterned()) |val| return b.constant(.fromInterned(val), ty);
        const at = b.val[@backingInt(ref.toIndex().?)];
        if (at == none) return no("value from an unknown place");
        return b.leaves[at..][0..b.count(ty)];
    }
    fn get1(b: *Build, ref: Air.Inst.Ref) Error!V {
        const x = try b.get(ref);
        if (x.len != 1) return no("a scalar was expected");
        return x[0];
    }
    fn isUndef(b: *Build, ref: Air.Inst.Ref) bool {
        const v = ref.toInterned() orelse return false;
        return Value.fromInterned(v).isUndef(b.cg.pt.zcu);
    }

    fn constant(b: *Build, val: Value, ty: Type) Error![]const V {
        const at = b.nleaf;
        const x = b.flat(ty) orelse {
            if (val.isUndef(b.cg.pt.zcu)) return b.keep(&.{try b.fresh(b.tySize(ty), b.tyAlign(ty))});
            return b.keep(&.{try b.symbol(.{ .uav = try b.uavOf(val, ty) }, 0)});
        };
        try b.parts(val, ty);
        if (b.nleaf - at != x.n) return no("constant");
        return b.leaves[at..b.nleaf];
    }
    fn uavOf(b: *Build, val: Value, ty: Type) Error!InternPool.Key.Ptr.BaseAddr.Uav {
        return .{ .val = val.toIntern(), .orig_ty = (try b.cg.pt.singleConstPtrType(ty)).toIntern() };
    }
    fn parts(b: *Build, val: Value, ty: Type) Error!void {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        if (!ty.hasRuntimeBits(zcu)) return;
        const x = b.flat(ty) orelse return no("constant");
        if (val.isUndef(zcu)) {
            for (x.ty[0..x.n]) |t| _ = try b.keep(&.{try b.con(t, 0)});
            return;
        }
        if (b.wide(ty)) return b.wideConst(val);
        switch (ty.zigTypeTag(zcu)) {
            .float => if (b.oddFloat(ty)) {
                const w: u128 = switch (ty.floatBits(b.cg.target)) {
                    16 => @as(u16, @bitCast(val.toFloat(f16, zcu))),
                    32 => @as(u32, @bitCast(val.toFloat(f32, zcu))),
                    64 => @as(u64, @bitCast(val.toFloat(f64, zcu))),
                    80 => @as(u80, @bitCast(val.toFloat(f80, zcu))),
                    else => @bitCast(val.toFloat(f128, zcu)),
                };
                for (x.ty[0..x.n], 0..) |t, k| _ = try b.keep(&.{try b.con(t, @bitCast(@as(u64, @truncate(w >> @intCast(64 * k)))))});
            } else {
                const r: i64 = if (x.ty[0] == .f32) @as(u32, @bitCast(val.toFloat(f32, zcu))) else @bitCast(val.toFloat(f64, zcu));
                _ = try b.keep(&.{try b.con(x.ty[0], r)});
            },
            .pointer => {
                if (ty.isSlice(zcu)) {
                    const s = ip.indexToKey(val.toIntern()).slice;
                    _ = try b.keep(&.{try b.pointer(.fromInterned(s.ptr), 0)});
                    try b.parts(.fromInterned(s.len), .usize);
                } else _ = try b.keep(&.{try b.pointer(val, 0)});
            },
            .optional => {
                const child = ty.optionalChild(zcu);
                const p = val.optionalValue(zcu);
                if (ty.optionalReprIsPayload(zcu)) {
                    if (p) |y| return b.parts(y, child);
                    for (x.ty[0..x.n]) |t| _ = try b.keep(&.{try b.con(t, 0)});
                    return;
                }
                if (p) |y| try b.parts(y, child) else for (x.ty[0 .. x.n - 1]) |t| {
                    _ = try b.keep(&.{try b.con(t, 0)});
                }
                _ = try b.keep(&.{try b.con(.i8, @intFromBool(p != null))});
            },
            .error_union => {
                const child = ty.errorUnionPayload(zcu);
                switch (ip.indexToKey(val.toIntern()).error_union.val) {
                    .err_name => |name| {
                        for (x.ty[0 .. x.n - 1]) |t| _ = try b.keep(&.{try b.con(t, 0)});
                        _ = try b.keep(&.{try b.con(x.ty[x.n - 1], ip.getErrorValueIfExists(name).?)});
                    },
                    .payload => |p| {
                        try b.parts(.fromInterned(p), child);
                        _ = try b.keep(&.{try b.con(x.ty[x.n - 1], 0)});
                    },
                }
            },
            .@"struct" => if (ty.containerLayout(zcu) != .@"bitpack") {
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (ty.structFieldIsComptime(i, zcu)) continue;
                    try b.parts(try val.fieldValue(pt, i), ty.fieldType(i, zcu));
                }
            } else try b.simple(val, x.ty[0]),
            .@"union" => if (ty.containerLayout(zcu) != .@"bitpack") {
                try b.parts(.fromInterned(ip.indexToKey(val.toIntern()).un.tag), ty.unionTagTypeRuntime(zcu).?);
            } else try b.simple(val, x.ty[0]),
            .vector => {
                // Lanes that the register has besides are anything; zero is as good.
                var bytes: [32]u8 = @splat(0);
                const n = x.ty[0].size();
                const each = x.ty[0].elem().size();
                for (0..ty.vectorLen(zcu)) |k| {
                    const e = try val.elemValue(pt, k);
                    e.writeToMemory(zcu, bytes[k * each ..][0..each]) catch return no("vector constant");
                }
                if (std.mem.allEqual(u8, bytes[0..n], 0)) {
                    _ = try b.keep(&.{try b.con(x.ty[0], 0)});
                    return;
                }
                const p = try b.symbol(.{ .uav = try b.uavOf(val, ty) }, 0);
                _ = try b.keep(&.{try b.add(.{ .op = .load, .ty = x.ty[0], .a = p, .flags = .{ .constant = true } })});
            },
            else => try b.simple(val, x.ty[0]),
        }
    }
    fn wideConst(b: *Build, val: Value) Error!void {
        var space: Value.BigIntSpace = undefined;
        const x = val.toBigInt(&space, b.cg.pt.zcu);
        const w: u128 = if (x.positive) x.toInt(u128) catch return no("constant") else @bitCast(x.toInt(i128) catch return no("constant"));
        _ = try b.keep(&.{ try b.con(.i64, @bitCast(@as(u64, @truncate(w)))), try b.con(.i64, @bitCast(@as(u64, @truncate(w >> 64)))) });
    }
    fn simple(b: *Build, val: Value, t: Ty) Error!void {
        const zcu = b.cg.pt.zcu;
        // More than an address has: `lowerValue` has no number for these.
        if (t.size() > b.ptr.size() and !t.isVec()) {
            if (val.isUndef(zcu)) {
                _ = try b.keep(&.{try b.con(t, 0)});
                return;
            }
            const x: u64 = if (t == .f64) @bitCast(val.toFloat(f64, zcu)) else if (t == .f32) @as(u32, @bitCast(val.toFloat(f32, zcu))) else try b.bitsOf(val);
            _ = try b.keep(&.{try b.con(t, @bitCast(x))});
            return;
        }
        switch (try codegen.lowerValue(b.cg.pt, val, b.cg.target)) {
            .immediate => |x| _ = try b.keep(&.{try b.con(t, @bitCast(x))}),
            .undef => _ = try b.keep(&.{try b.con(t, 0)}),
            else => return no("constant"),
        }
    }
    /// The bits of a constant of up to 8 bytes that is no float in a register for floats.
    fn bitsOf(b: *Build, val: Value) Error!u64 {
        const zcu = b.cg.pt.zcu;
        const ty = val.typeOf(zcu);
        if (!ty.isAbiInt(zcu)) {
            const size: usize = @intCast(ty.abiSize(zcu));
            if (size == 0 or size > 8) return no("constant");
            var bytes: [8]u8 = @splat(0);
            // Big-endian: the last byte is the lowest.
            val.writeToMemory(zcu, bytes[if (b.f.big) 8 - size else 0..][0..size]) catch return no("constant");
            return std.mem.readInt(u64, &bytes, b.cg.target.cpu.arch.endian());
        }
        var space: Value.BigIntSpace = undefined;
        const y = val.toBigInt(&space, zcu);
        return if (y.positive) y.toInt(u64) catch return no("constant") else @bitCast(y.toInt(i64) catch return no("constant"));
    }
    /// The number of a constant integer or enum of type `t`, with its sign.
    fn numberOf(b: *Build, val: Value, t: Ty) Error!i64 {
        if (t.size() > b.ptr.size()) return ir.signExtend(@bitCast(try b.bitsOf(val)), t.bits());
        return switch (try codegen.lowerValue(b.cg.pt, val, b.cg.target)) {
            .immediate => |x| ir.signExtend(@bitCast(x), t.bits()),
            else => no("constant number"),
        };
    }
    fn pointer(b: *Build, val: Value, off0: i64) Error!V {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        var v = val;
        var off = off0;
        while (true) {
            if (v.isUndef(zcu)) return b.con(b.ptr, 0);
            const key = ip.indexToKey(v.toIntern());
            const p = switch (key) {
                .ptr => |p| p,
                .opt => |o| {
                    if (o.val == .none) return b.con(b.ptr, 0);
                    v = .fromInterned(o.val);
                    continue;
                },
                else => return no("pointer constant"),
            };
            off += @bitCast(p.byte_offset);
            switch (p.base_addr) {
                .int => return b.con(b.ptr, off),
                .nav => |nav| {
                    const n = ip.getNav(nav);
                    const nty: Type = .fromInterned(n.resolved.?.type);
                    if (nty.isRuntimeFnOrHasRuntimeBits(zcu) or n.getExtern(ip) != null) return b.symbol(.{ .nav = nav }, off);
                    const al = zcu.navAlignment(nav);
                    return b.con(b.ptr, @as(i64, @bitCast(al.forward(0xaaaa_aaaa_aaaa_aaa0))) + off);
                },
                .uav => |uav| {
                    if (Value.fromInterned(uav.val).typeOf(zcu).isRuntimeFnOrHasRuntimeBits(zcu)) return b.symbol(.{ .uav = uav }, off);
                    const al = Type.fromInterned(uav.orig_ty).ptrAlignment(zcu);
                    return b.con(b.ptr, @as(i64, @bitCast(al.forward(0xaaaa_aaaa_aaaa_aaa0))) + off);
                },
                .eu_payload => |x| {
                    v = .fromInterned(x);
                    off += @intCast(codegen.errUnionPayloadOffset(v.typeOf(zcu).childType(zcu).errorUnionPayload(zcu), zcu));
                },
                .opt_payload => |x| v = .fromInterned(x),
                .field => |field| {
                    v = .fromInterned(field.base);
                    const t = v.typeOf(zcu).childType(zcu);
                    if (t.isSlice(zcu)) {
                        off += if (field.index == Value.slice_len_index) b.ptr.size() else 0;
                    } else off += @intCast(t.structFieldOffset(@intCast(field.index), zcu));
                },
                .arr_elem => |e| {
                    v = .fromInterned(e.base);
                    off += @intCast(v.typeOf(zcu).childType(zcu).abiSize(zcu) * e.index);
                },
                else => return no("pointer constant"),
            }
        }
    }

    /// With `Can.strict`: how much of what is `off` behind `p` one load or store can take at most.
    fn step(b: *Build, p: V, off: i64) u32 {
        // As many as the widest vector has.
        if (!b.cg.can.strict) return 32;
        const i = &b.f.insts[p];
        const known = switch (i.op) {
            .slot, .sym => i.imm,
            .add => b.f.constOf(i.b) orelse 0,
            else => 0,
        };
        const x: u64 = @bitCast(known | off);
        const n: u32 = if (x == 0) 16 else @as(u32, 1) << @intCast(@min(4, @ctz(x)));
        return if (b.near == 0) n else @min(n, b.near);
    }
    /// A load of an integer at any address, in parts of `n` bytes.
    fn loadParts(b: *Build, t: Ty, p: V, off: i64, n: u32, flags: ir.Flags) Error!V {
        const part = Ty.int(n);
        var r: V = none;
        var k: u32 = 0;
        while (k < t.size()) : (k += n) {
            const x = try b.resize(try b.add(.{ .op = .load, .ty = part, .a = p, .imm = off + k, .flags = flags }), part, false, t);
            const up = 8 * (if (b.f.big) t.size() - n - k else k);
            const y = if (up == 0) x else try b.imm(.shl, t, x, up);
            r = if (r == none) y else try b.bin(.@"or", t, r, y);
        }
        return r;
    }
    fn storeParts(b: *Build, t: Ty, p: V, off: i64, n: u32, v: V, flags: ir.Flags) Error!void {
        const part = Ty.int(n);
        var k: u32 = 0;
        while (k < t.size()) : (k += n) {
            const down = 8 * (if (b.f.big) t.size() - n - k else k);
            const x = if (down == 0) v else try b.imm(.shr, t, v, down);
            _ = try b.add(.{ .op = .store, .ty = part, .a = p, .imm = off + k, .c = try b.resize(x, t, false, part), .flags = flags });
        }
    }
    /// The integer of `n` bytes there, in a wider type.
    fn loadCut(b: *Build, t: Ty, p: V, off: i64, n: u32, signed: bool, flags: ir.Flags) Error!V {
        var r: V = none;
        var k: u32 = 0;
        while (k < n) {
            const size = b.pieceOf(p, off + k, n - k);
            const up = if (b.f.big) n - k - size else k;
            const part = Ty.int(size);
            var x = try b.add(.{ .op = .load, .ty = part, .a = p, .imm = off + k, .flags = flags });
            x = try b.resize(x, part, signed and up + size == n, t);
            if (up != 0) x = try b.imm(.shl, t, x, 8 * up);
            r = if (r == none) x else try b.bin(.@"or", t, r, x);
            k += size;
        }
        return r;
    }
    /// The lower `n` bytes of `v`.
    fn storeCut(b: *Build, t: Ty, p: V, off: i64, n: u32, v: V, flags: ir.Flags) Error!void {
        var k: u32 = 0;
        while (k < n) {
            const size = b.pieceOf(p, off + k, n - k);
            const down = if (b.f.big) n - k - size else k;
            const x = if (down == 0) v else try b.imm(.shr, t, v, 8 * down);
            _ = try b.add(.{ .op = .store, .ty = Ty.int(size), .a = p, .imm = off + k, .c = try b.resize(x, t, false, Ty.int(size)), .flags = flags });
            k += size;
        }
    }
    fn pieceOf(b: *Build, p: V, off: i64, left: u32) u32 {
        return @min(8, b.step(p, off), std.math.floorPowerOfTwo(u32, left));
    }
    /// Of an integer.
    pub fn loadAny(b: *Build, t: Ty, p: V, off: i64, flags: ir.Flags) Error!V {
        const n = b.step(p, off);
        if (n < t.size()) return b.loadParts(t, p, off, n, flags);
        return b.add(.{ .op = .load, .ty = t, .a = p, .imm = off, .flags = flags });
    }
    fn storeAny(b: *Build, t: Ty, p: V, off: i64, v: V, flags: ir.Flags) Error!void {
        const n = b.step(p, off);
        if (n < t.size()) return b.storeParts(t, p, off, n, v, flags);
        _ = try b.add(.{ .op = .store, .ty = t, .a = p, .imm = off, .c = v, .flags = flags });
    }

    /// Whether a part of type `t` has to go through memory as an integer.
    fn asBits(b: *Build, ty: Type, t: Ty, off: i64) bool {
        if (b.cg.can.loose_float or !t.isFloat()) return false;
        return b.rough or off & 3 != 0 or b.tyAlign(ty).compareStrict(.lt, .@"4");
    }
    /// The pointer promises less than a float's load needs.
    fn isRough(b: *Build, pty: Type) bool {
        return !b.cg.can.loose_float and pty.ptrAlignment(b.cg.pt.zcu).compareStrict(.lt, .@"4");
    }
    /// Says so for what follows, until `near` is 0 again.
    fn setNear(b: *Build, pty: Type) void {
        if (!b.cg.can.strict) return;
        const zcu = b.cg.pt.zcu;
        const al = pty.ptrAlignment(zcu);
        const own: InternPool.Alignment = if (pty.ptrInfo(zcu).packed_offset.host_size == 0) pty.childType(zcu).abiAlignment(zcu) else .@"16";
        if (al.compareStrict(.lt, own)) b.near = @intCast(@min(16, al.toByteUnits() orelse 1));
    }
    /// Writes a value to memory.
    fn write(b: *Build, ty: Type, p: V, off: i64, x: []const V, vol: bool) Error!void {
        if (b.flat(ty)) |fl| {
            for (x, fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |v0, o, t0, k| {
                var v = v0;
                var t = t0;
                if (fl.isCut(k)) {
                    try b.storeCut(t, p, off + o, fl.cut[k], v, .{ .@"volatile" = vol });
                    continue;
                }
                if (b.asBits(ty, t, off + o) or (t.isFloat() and b.step(p, off + o) < t.size())) {
                    t = Ty.int(t.size());
                    v = try b.conv(.bitcast, t, t0, v);
                }
                try b.storeAny(t, p, off + o, v, .{ .@"volatile" = vol });
            }
            return;
        }
        try b.move(p, off, x[0], 0, b.tySize(ty), b.multiple(ty), .{ .@"volatile" = vol });
    }
    pub fn read(b: *Build, ty: Type, p: V, off: i64, vol: bool) Error![]const V {
        const fl = b.flat(ty) orelse {
            const to = try b.fresh(b.tySize(ty), b.tyAlign(ty));
            try b.move(to, 0, p, off, b.tySize(ty), b.multiple(ty), .{ .@"volatile" = vol });
            return b.keep(&.{to});
        };
        var vs: [Flat.max]V = undefined;
        for (vs[0..fl.n], fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |*v, o, t, k| {
            if (fl.isCut(k)) {
                v.* = try b.loadCut(t, p, off + o, fl.cut[k], fl.isSigned(k), .{ .@"volatile" = vol });
                continue;
            }
            const bits = b.asBits(ty, t, off + o) or (t.isFloat() and b.step(p, off + o) < t.size());
            const it = if (bits) Ty.int(t.size()) else t;
            v.* = try b.loadAny(it, p, off + o, .{ .@"volatile" = vol });
            if (bits) v.* = try b.conv(.bitcast, t, it, v.*);
        }
        return b.keep(vs[0..fl.n]);
    }
    /// What the address of a `ty` is a multiple of at least.
    pub fn multiple(b: *Build, ty: Type) u32 {
        const n: u32 = @intCast(@min(16, b.tyAlign(ty).toByteUnits() orelse 1));
        return if (b.near == 0) n else @min(n, b.near);
    }
    /// Both are at multiples of `al`.
    pub fn copy(b: *Build, to: V, toff: i64, from: V, foff: i64, size: u64, al: u32) Error!void {
        return b.move(to, toff, from, foff, size, al, .{});
    }
    fn move(b: *Build, to: V, toff: i64, from: V, foff: i64, size: u64, al: u32, flags: ir.Flags) Error!void {
        if (size > 128) {
            _ = try b.libcall("memcpy", &.{ try b.plus(to, toff), try b.plus(from, foff), try b.con(b.ptr, @intCast(size)) });
            return;
        }
        // What one load can take.
        const most = if (b.cg.can.strict) @min(al, b.step(to, toff), b.step(from, foff)) else 16;
        // Read all, then write: the places may be the same.
        var vs: [128]V = undefined;
        var ts: [128]Ty = undefined;
        var n: usize = 0;
        var at: u64 = 0;
        while (at < size) : (n += 1) {
            const left = size - at;
            const t: Ty = if (left >= 16 and size > 32 and (b.cg.can.vec or (b.cg.can.quads and most >= 16 and !flags.@"volatile"))) .v2i64 else if (left >= 8 and most >= 8) .i64 else if (left >= 4 and most >= 4) .i32 else if (left >= 2 and most >= 2) .i16 else .i8;
            ts[n] = t;
            vs[n] = try b.add(.{ .op = .load, .ty = t, .a = from, .imm = foff + @as(i64, @intCast(at)), .flags = flags });
            at += t.size();
        }
        at = 0;
        for (vs[0..n], ts[0..n]) |v, t| {
            _ = try b.add(.{ .op = .store, .ty = t, .a = to, .imm = toff + @as(i64, @intCast(at)), .c = v, .flags = flags });
            at += t.size();
        }
    }
    /// The value somewhere in memory.
    pub fn inMemory(b: *Build, ty: Type, x: []const V) Error!V {
        if (b.flat(ty) == null) return x[0];
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        try b.write(ty, p, 0, x, false);
        return p;
    }

    // Calls and the function's own edges.

    /// The pieces of a value of type `ty` that lies on the stack.
    pub fn onStack(b: *Build, ty: Type, at: u32) Error!Pieces {
        const size = b.tySize(ty);
        var r: Pieces = .{};
        const flat_ = b.flat(ty);
        if (flat_ != null and flat_.?.plain()) {
            const fl = &flat_.?;
            for (fl.off[0..fl.n], 0..) |o, k| try r.add(ir.Loc.stack(at + o), o, fl.stored(k));
        } else {
            var o: u32 = 0;
            while (o < size) {
                const left = size - o;
                const t: Ty = if (left >= 16 and b.cg.can.vec) .v2i64 else if (left >= 8) .i64 else if (left >= 4) .i32 else if (left >= 2) .i16 else .i8;
                try r.add(ir.Loc.stack(at + o), o, t);
                o += t.size();
            }
        }
        return r;
    }
    /// `more`: the types of the variable arguments of a call.
    fn convention(b: *Build, info: InternPool.Key.FuncType, more: []const Type, call_: bool, out: *Conv) Error!void {
        out.* = .{};
        // Nothing but inline assembly, which knows where everything is.
        if (info.cc == .naked) return;
        if (info.param_types.len + more.len > out.args.len) return no("many arguments");
        switch (b.cg.arch) {
            .x86_64 => |x| try x.convention(b, info, more, call_, out),
            .aarch64 => |x| try x.convention(b, info, more, out),
            inline .riscv64, .loongarch64, .s390x, .mips, .ppc, .sparc64, .avr, .wasm => |x| try x.convention(b, info, more, out),
            .arm => |x| try x.convention(b, info, more, out),
            .x86 => try X86_32.convention(b, info, more, call_, out),
            .m68k => |x| try x.convention(b, info, more, call_, out),
            .bpf => |x| if (more.len != 0) return no("variable arguments") else try x.convention(b, info, out),
        }
        // An f80 that C has no type for is a structure, whose last bytes begin a register.
        if (b.f.big and info.cc != .auto) {
            if (b.isPair80(.fromInterned(info.return_type))) if (out.ret == .value) {
                out.ret.value.pieces.left = true;
            };
            const own = info.param_types.get(&b.cg.pt.zcu.intern_pool);
            for (own, out.args[0..own.len]) |t, *x| if (x.*) |*y| if (b.isPair80(.fromInterned(t))) {
                y.pieces.left = true;
            };
            for (more, out.args[own.len..][0..more.len]) |t, *x| if (x.*) |*y| if (b.isPair80(t)) {
                y.pieces.left = true;
            };
        }
        if (info.cc == .auto and b.cg.pt.zcu.comp.config.any_error_tracing) {
            out.trace = b.cg.trace orelse return no("error return trace");
        }
    }
    fn isPair80(b: *Build, ty: Type) bool {
        return ty.isRuntimeFloat() and ty.floatBits(b.cg.target) == 80 and std.sig.target.compilerRtFloatAbi(b.cg.target, 80) == .soft;
    }
    /// The one piece is a general register that holds the whole value.
    fn oneWord(b: *Build, ty: Type, ps: *const Pieces) bool {
        const w = ps.p[0].ty;
        return w == .i64 or (w == .i32 and b.tySize(ty) <= 4) or (w == .i16 and b.tySize(ty) <= 2);
    }
    /// Every part has its own piece, and there is an f16 that fills the register of a float: with
    /// ones above it on RISC-V and LoongArch, from the top on z/Architecture.
    fn boxed(b: *Build, fl: *const Flat, ps: *const Pieces) bool {
        if ((b.cg.arch != .riscv64 and b.cg.arch != .loongarch64 and b.cg.arch != .s390x and !(b.cg.arch == .aarch64 and b.f.big)) or fl.n != ps.n) return false;
        var some = false;
        for (ps.p[0..ps.n], fl.off[0..fl.n], fl.ty[0..fl.n]) |p, o, t| {
            if (p.off != o) return false;
            if (p.ty == .f32 and t == .i16) {
                some = true;
            } else if (p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) return false;
        }
        return some;
    }
    /// Whether piece `k` is an f16 at the lower end of its register, which is not the end that memory
    /// starts with. ARM and ARM64 with the most significant byte first.
    fn isHalf(b: *Build, ty: Type, ps: *const Pieces, k: usize) bool {
        const p = ps.at(k);
        if (!b.f.big or (b.cg.arch != .aarch64 and b.cg.arch != .arm) or p.ty != .f32 or @as(ir.Loc, @bitCast(p.loc)).kind != .sse) return false;
        const to: u64 = if (k + 1 < ps.n) ps.at(k + 1).off else b.tySize(ty);
        return to - p.off == 2;
    }
    /// A value as the pieces want it.
    fn split(b: *Build, ty: Type, x: []const V, ps: *const Pieces, room: []V, extend: bool) Error!void {
        try b.pieced(ty, x, ps, room, extend);
        for (room[0..ps.n], 0..) |*o, k| {
            const bytes = ps.at(k).clean;
            if (bytes == 0) continue;
            const is = b.f.insts[o.*].ty;
            if (is.size() <= bytes) {
                if (is.size() < 4) o.* = try b.resize(o.*, is, false, .i32);
            } else if (std.math.isPowerOfTwo(bytes)) {
                const few = Ty.int(bytes);
                o.* = try b.resize(try b.resize(o.*, is, false, few), few, false, is);
            } else o.* = try b.imm(.@"and", is, o.*, ones(8 * @as(u32, bytes)));
        }
    }
    fn pieced(b: *Build, ty: Type, x: []const V, ps: *const Pieces, room: []V, extend: bool) Error!void {
        const out = room[0..ps.n];
        if (ps.lanes.n != 0 or ps.turned) return vector_calls.split(b, ty, x, ps, out);
        if (b.flat(ty)) |fl| {
            if (b.boxed(&fl, ps)) {
                for (x, out, fl.ty[0..fl.n], ps.p[0..ps.n]) |v, *o, t, p| o.* = if (p.ty == .f32 and t == .i16)
                    try b.conv(.bitcast, .f32, .i32, if (b.cg.arch == .s390x)
                        try b.imm(.shl, .i32, try b.resize(v, .i16, false, .i32), 16)
                    else
                        try b.imm(.@"or", .i32, try b.resize(v, .i16, false, .i32), -0x1_0000))
                else
                    v;
                return;
            }
            const direct = fl.n == ps.n and for (ps.p[0..ps.n], fl.off[0..fl.n], fl.ty[0..fl.n]) |p, o, t| {
                if (p.off != o or p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) break false;
            } else true;
            if (direct) {
                for (x, out, fl.ty[0..fl.n], 0..) |v, *o, t, k| {
                    o.* = if (fl.isCut(k)) try b.resize(v, t, false, ps.p[k].ty) else v;
                    if (ps.left and !t.isSse() and t.size() < ps.p[k].ty.size()) {
                        const w = ps.p[k].ty;
                        o.* = try b.imm(.shl, w, try b.resize(v, t, false, w), w.bits() - t.bits());
                        continue;
                    }
                    // A structure of one part is no number.
                    if (extend and !ps.left and fl.n == 1 and (t == .i8 or t == .i16)) o.* = try b.resize(v, t, b.num(ty).signed, .i32);
                    // Every value has one type there, the caller's and the function's the same.
                    if (b.cg.arch == .wasm and !t.isSse() and t.size() < ps.p[k].ty.size()) {
                        o.* = try b.resize(v, t, fl.n == 1 and b.num(ty).signed, ps.p[k].ty);
                        continue;
                    }
                    // Whole registers there.
                    if (extend and fl.n == 1 and (b.cg.arch == .bpf or b.cg.arch == .s390x or ((b.cg.arch == .sparc64 or b.cg.arch == .ppc) and b.ptr == .i64)) and t.size() < 8 and !t.isSse()) o.* = try b.resize(v, t, b.num(ty).signed, .i64);
                }
                return;
            }
            if (ps.n == 1 and b.oneWord(ty, ps)) {
                const w = ps.p[0].ty;
                var r: V = none;
                for (x, fl.off[0..fl.n], fl.ty[0..fl.n], 0..) |v, o, t, k| {
                    const it = Ty.int(t.size());
                    var y = if (t.isSse()) try b.conv(.bitcast, it, t, v) else v;
                    if (fl.isCut(k) and fl.n != 1) y = try b.imm(.@"and", it, y, ones(8 * fl.bytes(k)));
                    y = try b.resize(y, it, false, w);
                    const up = if (b.f.big) (if (ps.left) w.size() else b.tySize(ty)) - o - fl.bytes(k) else o;
                    if (up != 0) y = try b.imm(.shl, w, y, @intCast(up * 8));
                    r = if (r == none) y else try b.bin(.@"or", w, r, y);
                }
                out[0] = r;
                return;
            }
        }
        const last = ps.end();
        if (ps.n != 0 and @as(ir.Loc, @bitCast(ps.p[0].loc)).kind == .stack and b.flat(ty) == null and last <= b.tySize(ty) and
            (!b.cg.can.strict or b.multiple(ty) >= ps.p[0].ty.size()))
        {
            for (out, 0..) |*o, k| {
                const p = ps.at(k);
                o.* = try b.load(p.ty, x[0], p.off);
            }
            return;
        }
        // Through memory, where whole registers can be read.
        const t = try b.fresh(std.mem.alignForward(u64, b.tySize(ty), 8), b.tyAlign(ty).max(.@"8"));
        try b.write(ty, t, 0, x, false);
        const size = b.tySize(ty);
        for (out, 0..) |*o, k| {
            const p = ps.at(k);
            // No more than there is: the store before it was not wider, and the processor would wait.
            const left = if (p.off < size) size - p.off else 0;
            if (!b.f.big and p.ty.isInt() and left < p.ty.size() and (left == 1 or left == 2 or left == 4)) {
                const few = Ty.int(@intCast(left));
                o.* = try b.resize(try b.load(few, t, p.off), few, false, p.ty);
                continue;
            }
            o.* = if (b.isHalf(ty, ps, k))
                try b.conv(.bitcast, .f32, .i32, try b.resize(try b.load(.i16, t, p.off), .i16, false, .i32))
            else
                try b.load(p.ty, t, p.off);
        }
    }
    fn join(b: *Build, ty: Type, vs: []const V, ps: *const Pieces) Error![]const V {
        if (ps.lanes.n != 0 or ps.turned) return vector_calls.join(b, ty, vs, ps);
        const fl = b.flat(ty);
        if (fl) |g| {
            if (b.boxed(&g, ps)) {
                var bits: [Flat.max]V = undefined;
                for (vs, ps.p[0..ps.n], g.ty[0..g.n], bits[0..g.n]) |v, p, t, *o| o.* = if (p.ty == t)
                    v
                else if (p.ty == .f32) f16: {
                    const w = try b.conv(.bitcast, .i32, .f32, v);
                    break :f16 try b.conv(.trunc, t, .i32, if (b.cg.arch == .s390x) try b.imm(.shr, .i32, w, 16) else w);
                }
                else
                    try b.conv(.trunc, t, p.ty, v);
                return b.keep(bits[0..g.n]);
            }
            const direct = g.n == ps.n and for (ps.p[0..ps.n], g.off[0..g.n], g.ty[0..g.n]) |p, o, t| {
                if (p.off != o or p.ty.isSse() != t.isSse() or (t.isSse() and p.ty != t)) break false;
            } else true;
            var r: [Flat.max]V = undefined;
            if (direct) {
                for (vs, ps.p[0..ps.n], g.ty[0..g.n], r[0..g.n], 0..) |v, p, t, *o, k| o.* = if (p.ty == t)
                    v
                else if (ps.left)
                    try b.conv(.trunc, t, p.ty, try b.imm(.shr, p.ty, v, p.ty.bits() - t.bits()))
                else if (g.isCut(k))
                    try b.resize(v, p.ty, g.isSigned(k), t)
                else
                    try b.conv(.trunc, t, p.ty, v);
                return b.keep(r[0..g.n]);
            }
            if (ps.n == 1 and b.oneWord(ty, ps)) {
                const w = ps.p[0].ty;
                for (g.off[0..g.n], g.ty[0..g.n], r[0..g.n], 0..) |o, t, *d, k| {
                    const it = Ty.int(t.size());
                    const up = if (b.f.big) (if (ps.left) w.size() else b.tySize(ty)) - o - g.bytes(k) else o;
                    const y = if (up != 0) try b.imm(.shr, w, vs[0], @intCast(up * 8)) else vs[0];
                    d.* = try b.resize(y, w, false, it);
                    if (g.isCut(k)) d.* = try b.wrap(d.*, it, .{ .bits = 8 * g.bytes(k), .signed = g.isSigned(k) });
                    if (t.isSse()) d.* = try b.conv(.bitcast, t, it, d.*);
                }
                return b.keep(r[0..g.n]);
            }
        }
        const t = try b.fresh(std.mem.alignForward(u64, b.tySize(ty), 8), b.tyAlign(ty).max(.@"8"));
        for (vs, 0..) |v, k| {
            const p = ps.at(k);
            if (b.isHalf(ty, ps, k))
                try b.store(.i16, t, p.off, try b.conv(.trunc, .i16, .i32, try b.conv(.bitcast, .i32, .f32, v)))
            else
                try b.store(p.ty, t, p.off, v);
        }
        if (fl == null) return b.keep(&.{t});
        return b.read(ty, t, 0, false);
    }

    pub fn emitCall(b: *Build, cc: std.lang.CallingConvention.Tag, sym: u32, reg: V, vals: []const V, locs: []const u32, stack: u32, ret: []const Piece) Error![ir.Call.max_results]V {
        const n: u32 = @intCast(vals.len);
        if (ret.len > ir.Call.max_results) return no("return place");
        const at = try b.f.newExtra(ir.Call.words + 2 * n);
        const c = b.clobbersOf(cc);
        const rty: Ty = if (ret.len == 0) .void else ret[0].ty;
        const v = try b.add(.{ .op = .call, .ty = rty, .a = reg, .aux = sym, .info = at });
        b.f.call(v).* = .{
            .gp_clobber = c.gp,
            .sse_clobber = c.sse,
            .ret = .{ if (ret.len > 0) ret[0].loc else none, if (ret.len > 1) ret[1].loc else none },
            .stack_size = stack,
            .noreturn_ = 0,
            .nargs = n,
            .more = @splat(none),
        };
        for (b.f.call(v).more[0..ret.len -| 2], 2..) |*x, k| x.* = ret[k].loc;
        for (vals, locs, 0..) |x, l, i| {
            b.f.args(v)[2 * i] = x;
            b.f.args(v)[2 * i + 1] = l;
        }
        b.f.has_call = true;
        var out: [ir.Call.max_results]V = @splat(none);
        out[0] = v;
        for (ret, 0..) |x, k| if (k != 0) {
            out[k] = try b.add(.{ .op = .callres, .ty = x.ty, .a = v, .imm = @intCast(k - 1) });
        };
        return out;
    }
    fn libraryPlaces(b: *Build, locs: []u32) Library {
        return switch (b.cg.arch) {
            .x86_64 => |x| x.library(locs),
            .aarch64 => Arm.library(locs),
            .riscv64 => Riscv.library(b.cg.target, locs),
            .arm => Arm32.library(locs),
            .x86 => X86_32.library(b.cg.target, locs),
            .m68k => M68k.library(b.cg.target, locs),
            .bpf => Bpf.library(locs),
            .loongarch64 => Loong.library(b.cg.target, locs),
            .s390x => Z.library(locs),
            .mips => |x| x.library(locs),
            .ppc => Ppc.library(b.cg.target, locs),
            .sparc64 => Sparc.library(b.cg.target, locs),
            .avr => Avr.library(locs),
            .wasm => Wasm.library(locs),
        };
    }
    fn clobbersOf(b: *Build, cc: std.lang.CallingConvention.Tag) Clobbers {
        return switch (b.cg.arch) {
            .x86_64 => X86.clobbers(cc),
            .aarch64 => Arm.clobbers(),
            inline .riscv64, .loongarch64, .s390x, .mips, .ppc, .sparc64, .avr => |x| x.clobbers(),
            // Nothing is in registers.
            .wasm => .{ .gp = 0, .sse = 0 },
            .arm => Arm32.clobbers(),
            .x86 => X86_32.clobbers(),
            .m68k => |x| x.clobbers(cc),
            .bpf => Bpf.clobbers(),
        };
    }
    fn libcall(b: *Build, name: []const u8, vals: []const V) Error!V {
        if (b.cg.arch == .wasm) for ([_][]const u8{ "memcpy", "memmove", "memset" }, [_]ir.Op{ .memcpy, .memmove, .memset }) |x, op| {
            // An instruction, or the generator calls the function itself.
            if (!std.mem.eql(u8, name, x)) continue;
            const y = if (op == .memset) try b.resize(vals[1], .i32, false, .i8) else vals[1];
            _ = try b.add(.{ .op = op, .a = vals[0], .b = y, .c = vals[2] });
            return vals[0];
        };
        return (try b.libcall2(name, vals, false))[0];
    }
    fn libcall2(b: *Build, name: []const u8, vals: []const V, two: bool) Error![2]V {
        const id = try b.number(.{ .name = name });
        b.call_align = @max(b.call_align, 16);
        var locs: [4]u32 = undefined;
        const c = b.libraryPlaces(locs[0..vals.len]);
        const ret = [2]Piece{ .{ .loc = ir.Loc.gp(c.first), .off = 0, .ty = b.ptr }, .{ .loc = ir.Loc.gp(c.second), .off = 8, .ty = b.ptr } };
        return (try b.emitCall(c.cc, id, none, vals, locs[0..vals.len], c.stack, ret[0..if (two) 2 else 1]))[0..2].*;
    }

    /// C's int.
    fn cInt(b: *Build) Ty {
        return if (b.ptr == .i16) .i16 else .i32;
    }

    fn threadLocal(b: *Build, nav: InternPool.Nav.Index) Error!V {
        const s = try b.symbol(.{ .tls = nav }, 0);
        if (b.cg.arch != .x86_64) {
            // The processor adds what it needs to the symbol.
            if (b.cg.arch == .aarch64 and (!@import("aarch64.sig").hasLocalExecTls(b.cg.target) or
                (b.cg.target.ofmt != .elf and b.cg.pt.zcu.intern_pool.getNav(nav).getExtern(&b.cg.pt.zcu.intern_pool) != null)))
                return no("thread-local variable");
            if ((b.cg.arch == .riscv64 and Riscv.threadPair(b.cg.pt.zcu)) or
                (b.cg.arch == .mips and Mips.threadPair(b.cg.pt.zcu)) or
                (b.cg.arch == .arm and Arm32.hasThreadPointer(b.cg.target) and Arm32.threadPair(b.cg.pt.zcu)))
            {
                // The symbol is the pair of module and distance that C's function wants.
                return b.libcall("__tls_get_addr", &.{s});
            }
            if (b.cg.arch == .arm and !Arm32.hasThreadPointer(b.cg.target)) return no("thread-local variable");
            if (b.cg.arch == .m68k) {
                // Two functions of C's library that give back an address, in a0.
                const both = M68k.threadLocal(b.cg.pt.zcu, nav) == .thread_pair;
                const id = try b.number(.{ .name = if (both) "__tls_get_addr" else "__m68k_read_tp" });
                var locs: [1]u32 = undefined;
                const c = M68k.library(b.cg.target, &locs);
                const n = @intFromBool(both);
                const p = (try b.emitCall(c.cc, id, none, (&[1]V{s})[0..n], locs[0..n], if (both) c.stack else 0, &.{.{ .loc = ir.Loc.gp(8), .off = 0, .ty = b.ptr }}))[0];
                return if (both) p else b.bin(.add, b.ptr, p, s);
            }
            if (b.cg.arch == .x86) {
                const how = X86_32.threadLocal(b.cg.target, b.cg.pt.zcu, nav) orelse return no("thread-local variable");
                if (how == .tls_gd) {
                    // A call of C's function, with its own registers.
                    const id = b.f.insts[s].aux;
                    b.f.remove(s);
                    b.call_align = @max(b.call_align, 16);
                    return (try b.emitCall(.x86_sysv, id, none, &.{}, &.{}, 0, &.{.{ .loc = ir.Loc.gp(0), .off = 0, .ty = b.ptr }}))[0];
                }
            }
            return s;
        }
        if (b.cg.arch == .bpf) return no("thread-local variable");
        // The linker finds the variable with rax and rdi, or by a call of the system's convention.
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        const real = b.cg.target.ofmt == .elf and b.cg.pt.zcu.comp.config.pic;
        if (real or b.cg.target.ofmt == .macho) b.call_align = @max(b.call_align, 16);
        const r = try b.emitCall(.x86_64_sysv, id, none, &.{}, &.{}, 0, &.{.{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i64 }});
        if (!real) {
            b.f.call(r[0]).gp_clobber = (1 << 0) | (1 << 7);
            b.f.call(r[0]).sse_clobber = 0;
        }
        return r[0];
    }
    fn tagName(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref) Error!void {
        const ty = b.cg.typeOf(ref);
        if (b.wide(ty) or b.big(ty)) return b.wideTagName(i, ref);
        const t = try b.one(ty);
        if (b.cg.arch == .wasm) {
            // The function gives the number of the name in a table of slices.
            const w: Ty = if (t.size() > 4) .i64 else .i32;
            const v = try b.resize(try b.get1(ref), t, b.num(ty).signed, w);
            const names = try b.symbol(.{ .lazy_code = ty.toIntern() }, 0);
            const n = (try b.emitCall(.auto, b.f.insts[names].aux, none, &.{v}, &.{ir.Loc.gp(0)}, 0, &.{.{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i32 }}))[0];
            return b.set(i, &try b.sliceAt(names, try b.resize(n, .i32, false, b.ptr)));
        }
        const x = try b.resize(try b.get1(ref), t, b.num(ty).signed, .i64);
        const s = try b.symbol(.{ .lazy_code = ty.toIntern() }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        b.call_align = @max(b.call_align, 16);
        if (b.cg.arch == .x86) {
            const at = X86_32.name_places;
            return b.set(i, &try b.emitCall(.auto, id, none, &.{x}, &.{at.in}, at.stack, &.{
                .{ .loc = at.ptr, .off = 0, .ty = b.ptr },
                .{ .loc = at.len, .off = b.ptr.size(), .ty = b.ptr },
            }));
        }
        if (b.cg.arch == .arm) {
            const at = Arm32.name_places;
            return b.set(i, &try b.emitCall(.auto, id, none, &.{x}, &.{at.in}, 0, &.{
                .{ .loc = at.ptr, .off = 0, .ty = b.ptr },
                .{ .loc = at.len, .off = b.ptr.size(), .ty = b.ptr },
            }));
        }
        var locs: [1]u32 = undefined;
        const out = switch (b.cg.arch) {
            .x86_64 => X86.nameRegs(&locs),
            .riscv64 => Riscv.nameRegs(&locs),
            .loongarch64 => Loong.nameRegs(&locs),
            .s390x => Z.nameRegs(&locs),
            .mips => Mips.nameRegs(&locs),
            .ppc => Ppc.nameRegs(&locs),
            .sparc64 => Sparc.nameRegs(&locs),
            .avr => Avr.nameRegs(&locs),
            .m68k => M68k.nameRegs(&locs),
            else => return no("tag name"),
        };
        const r = try b.emitCall(.auto, id, none, &.{x}, &locs, 0, &.{
            .{ .loc = out[0], .off = 0, .ty = b.ptr },
            .{ .loc = out[1], .off = b.ptr.size(), .ty = b.ptr },
        });
        try b.set(i, &r);
    }
    /// The name of a value of more than 64 bits, which is one of the enum: compared one by one.
    fn wideTagName(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref) Error!void {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const ty = b.cg.typeOf(ref);
        const x = try b.get(ref);
        const first = b.nleaf;
        var r: [2]V = .{ none, none };
        for (0..ty.enumFieldCount(zcu)) |k| {
            const name = ty.enumFieldName(k, zcu);
            const len = name.length(ip);
            const text_ty = try pt.arrayType(.{ .len = len, .sentinel = .zero_u8, .child = .u8_type });
            const text = try pt.intern(.{ .aggregate = .{
                .ty = text_ty.toIntern(),
                .storage = .{ .bytes = name.toString() },
            } });
            const at = try b.symbol(.{ .uav = try b.uavOf(.fromInterned(text), text_ty) }, 0);
            const size = try b.con(b.ptr, len);
            if (k == 0) {
                r = .{ at, size };
                continue;
            }
            const same = try b.wideTest(.eq, ty, x, try b.constant(try pt.enumValueFieldIndex(ty, @intCast(k)), ty));
            b.nleaf = first;
            r = .{ try b.sel(b.ptr, same, at, r[0]), try b.sel(b.ptr, same, size, r[1]) };
        }
        if (r[0] == none) r = .{ try b.con(b.ptr, 0), try b.con(b.ptr, 0) };
        try b.set(i, &r);
    }
    /// Slice number `n` of a table.
    fn sliceAt(b: *Build, slices: V, n: V) Error![2]V {
        const size = b.ptr.size();
        const at = try b.bin(.add, b.ptr, slices, try b.imm(.shl, b.ptr, n, @ctz(2 * size)));
        return .{ try b.load(b.ptr, at, 0), try b.load(b.ptr, at, size) };
    }
    /// Whether an enum's value is one of those with a name.
    fn named(b: *Build, ref: Air.Inst.Ref) Error!V {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        const n = ty.enumFieldCount(zcu);
        if (n == 0) return b.con(.i8, 0);
        if (b.wide(ty) or b.big(ty)) {
            const v = try b.get(ref);
            const first = b.nleaf;
            var any: V = none;
            for (0..n) |k| {
                const same = try b.wideTest(.eq, ty, v, try b.constant(try b.cg.pt.enumValueFieldIndex(ty, @intCast(k)), ty));
                b.nleaf = first;
                any = if (any == none) same else try b.bin(.@"or", .i8, any, same);
            }
            return any;
        }
        const t = try b.one(ty);
        var few: [256]i64 = undefined;
        const xs = if (n <= few.len) few[0..n] else try b.scratch.take(i64, n);
        for (xs, 0..) |*x, k| x.* = try b.numberOf(try b.cg.pt.enumValueFieldIndex(ty, @intCast(k)), t);
        if (!b.num(ty).signed) for (xs) |*x| {
            x.* = ir.zeroExtend(x.*, t.bits());
        };
        std.mem.sortUnstable(i64, xs[0..n], {}, std.sort.asc(i64));
        const span = @as(u64, @bitCast(xs[n - 1] -% xs[0]));
        if (span >= 64 and span != n - 1) return b.among(t, try b.get1(ref), xs);
        const x = try b.imm(.sub, .i64, try b.resize(try b.get1(ref), t, b.num(ty).signed, .i64), xs[0]);
        if (span == n - 1) return b.cmp(.ule, .i64, x, try b.con(.i64, @bitCast(span)));
        var mask: u64 = 0;
        for (xs[0..n]) |y| mask |= @as(u64, 1) << @intCast(y -% xs[0]);
        const bit = try b.imm(.@"and", .i64, try b.bin(.shr, .i64, try b.con(.i64, @bitCast(mask)), try b.imm(.@"and", .i64, x, 63)), 1);
        return b.bin(.@"and", .i8, try b.cmp(.ule, .i64, x, try b.con(.i64, @bitCast(span))), try b.resize(bit, .i64, false, .i8));
    }

    /// Whether `x` is one of the constants.
    fn among(b: *Build, t: Ty, x: V, xs: []const i64) Error!V {
        if (xs.len == 0) return b.con(.i8, 0);
        const s = try b.f.newSlot(1, 0);
        const yes = try b.newBlock();
        const nope = try b.newBlock();
        const end = try b.newBlock();
        const cs = try b.scratch.take(Case, xs.len);
        for (cs, xs) |*c, y| {
            const n: u64 = @bitCast(ir.zeroExtend(y, t.bits()));
            c.* = .{ .lo = n, .hi = n, .to = yes };
        }
        try b.tree(t, x, runs(cs), nope);
        for ([_]B{ yes, nope }, [_]i64{ 1, 0 }) |at, r| {
            b.enter(at);
            try b.store(.i8, try b.slotAddr(s), 0, try b.con(.i8, r));
            try b.goto(end);
        }
        b.enter(end);
        return b.load(.i8, try b.slotAddr(s), 0);
    }
    fn errorIn(b: *Build, set_ty: Type, ref: Air.Inst.Ref) Error!V {
        const zcu = b.cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const names = set_ty.errorSetNames(zcu).get(ip);
        const xs = try b.scratch.take(i64, names.len);
        for (xs, names) |*x, name| x.* = ip.getErrorValueIfExists(name).?;
        return b.among(try b.one(b.cg.typeOf(ref)), try b.get1(ref), xs);
    }

    fn call(b: *Build, at: Air.Inst.Index, kind: enum { normal, alone, tail }) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const c = cg.air.unwrapCall(at);
        const callee_ty = cg.typeOf(c.callee);
        const fn_ty = if (callee_ty.zigTypeTag(zcu) == .pointer) callee_ty.childType(zcu) else callee_ty;
        var info = zcu.typeToFunc(fn_ty).?;
        // Such a function changes less than C lets it; its caller need not know.
        if (info.cc == .x86_64_preserve_most) info.cc = shell.inside(cg.target, info.cc);
        if (!speaks(cg, info.cc)) return no("calling convention");
        if (c.args.len > max_args) return no("many arguments");
        var types: [max_args]Type = undefined;
        var vals: [max_args][]const V = undefined;
        for (c.args, types[0..c.args.len], vals[0..c.args.len]) |a, *t, *x| {
            t.* = cg.typeOf(a);
            x.* = if (t.hasRuntimeBits(zcu)) try b.get(a) else &.{};
        }
        var target: V = none;
        var sym: u32 = none;
        var ours = false;
        known: {
            if (c.callee.toInterned()) |known| {
                const key = ip.indexToKey(known);
                const nav = switch (switch (key) {
                    else => key,
                    .ptr => |ptr| if (ptr.byte_offset == 0) switch (ptr.base_addr) {
                        .nav => |nav| ip.indexToKey(zcu.navValue(nav).toIntern()),
                        else => key,
                    } else key,
                }) {
                    .func => |x| of: {
                        ours = true;
                        break :of x.owner_nav;
                    },
                    .@"extern" => |x| x.owner_nav,
                    else => break :known,
                };
                if (cg.arch == .bpf) b.known = nav; // `Bpf.system`
                // Called as something it is not: only the table of functions takes that, and
                // compares the types when the program runs.
                if (cg.arch == .wasm and ip.getNav(nav).resolved.?.type != fn_ty.toIntern()) break :known;
                const s = try b.symbol(.{ .nav = nav }, 0);
                sym = b.f.insts[s].aux;
                b.f.remove(s);
            }
        }
        if (sym == none) target = try b.get1(c.callee);
        if (cg.arch == .wasm) b.callee = @backingInt(fn_ty.toIntern());
        if (kind == .tail) b.known = null;
        if (kind == .tail) return b.jumpTo(info, sym, target, types[0..c.args.len], vals[0..c.args.len]);
        if (try b.invoke(info, sym, target, types[0..c.args.len], vals[0..c.args.len], kind == .alone)) |r| return b.set(at, r);
        // A check that it did not return stands behind the call of a function that is not ours.
        if (!ours and cg.mod.optimize_mode == .safe) return b.set(at, &.{});
        _ = try b.add(.{ .op = .unreach });
        b.done = true;
    }

    /// Ends the function with a jump to another one, in place of a call and a return.
    fn jumpTo(b: *Build, info: InternPool.Key.FuncType, sym: u32, target: V, types: []const Type, args: []const []const V) Error!void {
        const zcu = b.cg.pt.zcu;
        const last = b.cg.tail orelse return no("a call that must be a tail call");
        if (info.is_var_args or b.va != null) return no("a tail call with variable arguments");
        if (std.meta.activeTag(info.cc) != std.meta.activeTag(zcu.typeToFunc(b.cg.fn_type).?.cc)) return no("a tail call of another convention");
        var cv: Conv = undefined;
        try b.convention(info, &.{}, true, &cv);
        // 32-bit x86: a call's address may stand behind the arguments; a jump's does not.
        const room: u32 = if (b.cg.arch == .x86) 4 else 0;
        if (cv.stack > b.stack_in + room) return no("a tail call with more arguments on the stack than its caller got");
        var out: [max_places]V = undefined;
        var locs: [max_places]u32 = undefined;
        var n: usize = 0;
        // What a register of its own brings back is there already.
        if (cv.ret == .memory and !cv.ret.memory.own) {
            if (b.ret_ptr == none) return no("the result of a tail call");
            out[0] = b.ret_ptr;
            locs[0] = cv.ret.memory.in;
            n = 1;
        }
        for (types, args, 0..) |ty, x, k| {
            if (!ty.hasRuntimeBits(zcu)) continue;
            const m = &(cv.args[k] orelse return no("argument place"));
            const ps = &m.pieces;
            if (n + ps.n + 2 > out.len) return no("many arguments");
            if (m.vr != 0) return no("a vector as an argument of a tail call");
            if (m.by_ref) {
                // This function's memory is gone by then; what it got itself is still there.
                if (b.flat(ty) != null or b.f.insts[x[0]].op != .param) return no("an argument of a tail call in its caller's memory");
                out[n] = x[0];
            } else try b.split(ty, x, ps, out[n..], m.extend);
            for (locs[n..][0..ps.n], 0..) |*l, j| l.* = ps.at(j).loc;
            n += ps.n;
        }
        // In a register that calls keep it is there already.
        if (cv.trace) |x| if (x.back and b.trace != none) {
            out[n] = b.trace;
            locs[n] = x.loc;
            n += 1;
        };
        if (sym == none) {
            out[n] = target;
            locs[n] = last;
            n += 1;
        }
        const at = try b.f.newExtra(@intCast(1 + 2 * n));
        b.f.extra[at] = @intCast(n);
        for (out[0..n], locs[0..n], 0..) |v, l, i| {
            b.f.extra[at + 1 + 2 * i] = v;
            b.f.extra[at + 2 + 2 * i] = l;
        }
        _ = try b.add(.{ .op = .ret, .aux = at, .info = if (sym == none) b.callee else sym, .imm = if (sym == none) 2 else 1 });
        b.done = true;
    }

    /// Calls a function of type `info`, whose arguments are `vals` in the form of `get`. The
    /// result in the same form, or null when it does not return.
    fn invoke(b: *Build, info: InternPool.Key.FuncType, sym: u32, target: V, types: []const Type, args: []const []const V, alone: bool) Error!?[]const V {
        const zcu = b.cg.pt.zcu;
        const named_args = info.param_types.len;
        var cv: Conv = undefined;
        try b.convention(info, if (info.is_var_args) types[named_args..] else &.{}, true, &cv);
        var vals: [max_places]V = undefined;
        var locs: [max_places]u32 = undefined;
        var n: usize = 0;
        // What has to be in vector registers, and in which.
        var vectors: [max_vectors]struct { at: V, n: u8 } = undefined;
        var nv: usize = 0;
        const ret_ty: Type = .fromInterned(info.return_type);
        var ret_mem: V = none;
        if (cv.ret == .memory) {
            ret_mem = try b.fresh(b.tySize(ret_ty), b.tyAlign(ret_ty));
            vals[0] = ret_mem;
            locs[0] = cv.ret.memory.in;
            n = 1;
        }
        for (types, args, 0..) |ty, x, k| {
            if (!ty.hasRuntimeBits(zcu)) continue;
            const m = &(cv.args[k] orelse return no("argument place"));
            const ps = &m.pieces;
            if (n + ps.n > vals.len) return no("many arguments");
            if (m.vr != 0) {
                if (nv == vectors.len) return no("many arguments");
                vectors[nv] = .{ .at = try vector_calls.image(b, ty, x, &m.pieces, 16), .n = m.vr };
                nv += 1;
                continue;
            }
            if (m.by_ref and ps.turned) {
                vals[n] = try vector_calls.turn(b, ty, try b.inMemory(ty, x), false);
            } else if (m.by_ref) {
                if (info.cc != .auto and b.flat(ty) == null) {
                    // Another language's function may write to it.
                    vals[n] = try b.fresh(b.tySize(ty), b.tyAlign(ty));
                    try b.copy(vals[n], 0, x[0], 0, b.tySize(ty), b.multiple(ty));
                } else vals[n] = try b.inMemory(ty, x);
            } else try b.split(ty, x, ps, vals[n..], m.extend);
            for (locs[n..][0..ps.n], 0..) |*l, j| l.* = ps.at(j).loc;
            n += ps.n;
        }
        if (b.known) |nav| {
            b.known = null;
            try Bpf.system(b, nav, info, &cv, vals[0..n]);
        }
        if (cv.va) |x| if (x.area != none) {
            const at = if (cv.stack == 0) try b.con(b.ptr, 0) else try b.fresh(cv.stack, .@"16");
            var k: usize = 0;
            for (0..n) |j| {
                const l: ir.Loc = @bitCast(locs[j]);
                if (l.kind == .stack) {
                    try b.store(b.f.typeOf(vals[j]), at, l.n, vals[j]);
                    continue;
                }
                vals[k] = vals[j];
                locs[k] = locs[j];
                k += 1;
            }
            if (k == vals.len) return no("many arguments");
            vals[k] = at;
            locs[k] = x.area;
            n = k + 1;
            cv.stack = 0;
        };
        if (cv.told) |x| {
            if (n == vals.len) return no("many arguments");
            vals[n] = try b.con(.i64, x.n);
            locs[n] = x.loc;
            n += 1;
        }
        const trace: ?Trace = if (b.trace != none) cv.trace else null;
        if (trace) |x| {
            if (n == vals.len) return no("many arguments");
            vals[n] = b.trace;
            locs[n] = x.loc;
            n += 1;
        }
        b.call_align = @max(b.call_align, cv.stack_align);
        const rp: Pieces = if (ret_mem != none) .{} else cv.ret.value.pieces;
        if (rp.n > @as(u32, switch (b.cg.arch) {
            .bpf, .avr, .wasm => 2,
            else => ir.Call.max_results,
        })) return no("return place");
        // Behind everything that may be a call itself.
        for (vectors[0..nv]) |x| try vector_calls.move(b, .{ .n = x.n, .store = false }, x.at);
        const r = try b.emitCall(info.cc, sym, target, vals[0..n], locs[0..n], cv.stack, rp.p[0..rp.n]);
        if (cv.pop != 0) b.f.call(r[0]).pop = cv.pop;
        if (sym == none and b.callee != none) b.f.call(r[0]).gp_clobber = b.callee;
        if (trace) |x| b.f.call(r[0]).gp_clobber |= @as(u32, 1) << @intCast(@as(ir.Loc, @bitCast(x.loc)).n);
        // Tells the inliner to leave it.
        if (alone or ret_ty.isNoReturn(zcu)) b.f.call(r[0]).noreturn_ = 1;
        if (ret_ty.isNoReturn(zcu)) return null;
        if (cv.ret == .value and cv.ret.value.vr != 0) {
            const to = try b.fresh(16, .@"16");
            try vector_calls.move(b, .{ .n = cv.ret.value.vr, .store = true }, to);
            return try vector_calls.value(b, ret_ty, to, &rp);
        }
        if (cv.fp0) {
            // Before anything else uses floats.
            const to = try b.fresh(b.tySize(ret_ty), b.tyAlign(ret_ty));
            try b.moveFp0("__m68k_store_fp0", to);
            return try b.read(ret_ty, to, 0, false);
        }
        if (ret_mem != none) {
            if (info.cc != .auto and vector_calls.turns(b, ret_ty)) ret_mem = try vector_calls.turn(b, ret_ty, ret_mem, true);
            if (b.flat(ret_ty) == null) return try b.keep(&.{ret_mem});
            return try b.read(ret_ty, ret_mem, 0, false);
        }
        if (!ret_ty.hasRuntimeBits(zcu)) return @as([]const V, &.{});
        return try b.join(ret_ty, r[0..rp.n], &rp);
    }
    /// See compiler_rt/m68k.sig.
    fn moveFp0(b: *Build, name: []const u8, at: V) Error!void {
        const cc = b.cg.target.cCallingConvention() orelse return no("calling convention of the library");
        _ = try b.emitCall(cc, try b.number(.{ .name = name }), none, &.{at}, &.{ir.Loc.stack(0)}, 4, &.{});
    }
    /// A function of the library by its types, called as the system's C functions are.
    fn library(b: *Build, name: []const u8, cc: std.lang.CallingConvention, ret: Type, types: []const Type, args: []const []const V) Error![]const V {
        const pt = b.cg.pt;
        if (!speaks(b.cg, cc)) return no("calling convention of the library");
        var ps: [8]InternPool.Index = undefined;
        for (types, ps[0..types.len]) |t, *p| p.* = t.toIntern();
        const ty = try pt.funcType(.{ .param_types = ps[0..types.len], .return_type = ret.toIntern(), .cc = cc });
        const s = try b.symbol(.{ .name = name }, 0);
        const id = b.f.insts[s].aux;
        b.f.remove(s);
        b.of_library = true;
        defer b.of_library = false;
        return (try b.invoke(pt.zcu.typeToFunc(ty).?, id, none, types, args, false)).?;
    }
    /// One of the functions `Air.Legalize` knows.
    fn runtime(b: *Build, func: Air.CompilerRtFunc, types: []const Type, args: []const []const V) Error![]const V {
        const target = b.cg.target;
        var ts: [4]Type = undefined;
        var one_: [4][1]V = undefined;
        var xs: [4][]const V = undefined;
        for (types, args, ts[0..types.len], one_[0..types.len], xs[0..types.len]) |ty, x, *t, *o, *y| {
            t.* = b.plainBits(ty);
            y.* = x;
            if (t.toIntern() != ty.toIntern() and b.cg.can.float and x.len == 1 and !b.oddFloat(ty)) {
                const from = try b.one(ty);
                o[0] = try b.conv(.bitcast, Ty.int(from.size()), from, x[0]);
                y.* = o;
            }
        }
        if (b.cg.arch == .avr and @backingInt(func) >= @backingInt(Air.CompilerRtFunc.__eqhf2) and @backingInt(func) <= @backingInt(Air.CompilerRtFunc.__getf2)) {
            // A comparison gives back 8 bits there, as avr-gcc's library does.
            const r = try b.library(func.name(target), func.@"callconv"(target), .i8, ts[0..types.len], xs[0..types.len]);
            return b.keep(&.{try b.resize(r[0], .i8, true, .i32)});
        }
        const ret = func.returnType();
        const plain = b.plainBits(ret);
        const r = try b.library(libraryName(func, target), func.@"callconv"(target), plain, ts[0..types.len], xs[0..types.len]);
        if (plain.toIntern() == ret.toIntern() or b.oddFloat(ret)) return r;
        const to = try b.one(ret);
        return b.keep(&.{try b.conv(.bitcast, to, Ty.int(to.size()), r[0])});
    }
    /// On PowerPC, `tf` is the older pair of f64: the functions for f128 have `kf` in its place.
    fn libraryName(func: Air.CompilerRtFunc, target: *const std.Target) []const u8 {
        if (!target.cpu.arch.isPowerpc()) return func.name(target);
        @setEvalBranchQuota(100_000);
        switch (func) {
            inline else => |f| {
                const n = @tagName(f);
                const at = comptime if (std.mem.startsWith(u8, n, "__")) std.mem.indexOf(u8, n, "tf") else null;
                return comptime if (at) |k| n[0..k] ++ "kf" ++ n[k + 2 ..] else n;
            },
        }
    }
    /// The type the library's functions have for a float that C has no type for.
    fn plainBits(b: *Build, ty: Type) Type {
        if (!ty.isRuntimeFloat()) return ty;
        const n = ty.floatBits(b.cg.target);
        const soft = std.sig.target.compilerRtFloatAbi(b.cg.target, n) == .soft;
        // ARM64 Windows and macOS: a structure of two integers. An integer goes the same way there.
        if (n == 128 and soft and b.cg.arch == .aarch64) return .u128;
        // The same on x86 of 32 bits, where a float would lie at a multiple of 16 on the stack.
        if (n == 128 and soft and b.cg.arch == .x86) return .u128;
        if (n == 80 or n == 128 or !soft) return ty;
        return switch (n) {
            16 => .u16,
            32 => .u32,
            else => .u64,
        };
    }
    const Limb = union(enum) { p: V, u32: V, u64: V, size: V, n: u32 };
    /// One of compiler_rt's functions for integers in memory: addresses and small numbers.
    fn limbs(b: *Build, name: []const u8, ret: Type, args: []const Limb) Error![]const V {
        var types: [8]Type = undefined;
        var vals: [8][1]V = undefined;
        var list: [8][]const V = undefined;
        for (args, types[0..args.len], vals[0..args.len], list[0..args.len]) |a, *t, *v, *l| {
            t.* = switch (a) {
                .p => .ptr_usize,
                .size => .usize,
                .u32, .n => .u32,
                .u64 => .u64,
            };
            v[0] = switch (a) {
                .p, .u32, .u64, .size => |x| x,
                .n => |x| try b.con(.i32, @as(i32, @bitCast(x))),
            };
            l.* = v;
        }
        const cc = b.cg.target.cCallingConvention() orelse return no("calling convention of the library");
        return b.library(name, cc, ret, types[0..args.len], list[0..args.len]);
    }

    fn finish(b: *Build, ty: Type, x: []const V, from: V) Error!void {
        const zcu = b.cg.pt.zcu;
        var out: [40]V = undefined;
        var ps: Pieces = .{};
        if (ty.hasRuntimeBits(zcu) and !b.fp0) switch (b.ret) {
            .memory => |m| {
                if (from == none) try b.write(ty, b.ret_ptr, 0, x, false);
                if (b.cc != .auto and vector_calls.turns(b, ty))
                    try b.copy(b.ret_ptr, 0, try vector_calls.turn(b, ty, b.ret_ptr, false), 0, b.tySize(ty), b.multiple(ty));
                out[0] = b.ret_ptr;
                if (m.out != none) try ps.add(m.out, 0, b.ptr);
            },
            .value => |*m| {
                ps = m.pieces;
                const y = if (from == none) x else try b.read(ty, from, 0, false);
                if (m.vr != 0) {
                    try vector_calls.move(b, .{ .n = m.vr, .store = false }, try vector_calls.image(b, ty, y, &ps, 16));
                } else try b.split(ty, y, &ps, &out, m.extend);
            },
        };
        if (b.fp0) {
            // Nothing between this and the return uses floats.
            const at = try b.fresh(b.tySize(ty), b.tyAlign(ty));
            try b.write(ty, at, 0, if (from == none) x else try b.read(ty, from, 0, false), false);
            try b.moveFp0("__m68k_load_fp0", at);
        }
        if (b.trace_back != none and b.trace != none) {
            if (ps.n == out.len) return no("return place");
            out[ps.n] = b.trace;
            try ps.add(b.trace_back, 0, b.ptr);
        }
        const at = try b.f.newExtra(@intCast(1 + 2 * ps.n));
        b.f.extra[at] = @intCast(ps.n);
        for (out[0..ps.n], ps.p[0..ps.n], 0..) |v, p, i| {
            b.f.extra[at + 1 + 2 * i] = v;
            b.f.extra[at + 2 + 2 * i] = p.loc;
        }
        _ = try b.add(.{ .op = .ret, .aux = at });
        b.done = true;
    }

    // Guards, counters and announcements.

    /// `-fstack-protector`: tells the optimizer where the value is that goes between the variables and
    /// the return address (`opt.protect`, which decides whether there is something to protect).
    fn setGuard(b: *Build) Error!void {
        const target = b.cg.target;
        const c = &(try b.scratch.take(ir.Canary, 1))[0];
        const failure = stack_protector.failure(target);
        const cc = target.cCallingConvention() orelse return no("calling convention of the library");
        if (!speaks(b.cg, cc)) return no("calling convention of the library");
        const pt = b.cg.pt;
        const params: []const InternPool.Index = switch (failure.argument) {
            .none => &.{},
            .value, .text => &.{.usize_type},
        };
        const ty = try pt.funcType(.{ .param_types = params, .return_type = .noreturn_type, .cc = cc });
        var cv: Conv = undefined;
        b.of_library = true;
        defer b.of_library = false;
        try b.convention(pt.zcu.typeToFunc(ty).?, &.{}, true, &cv);
        b.guard_align = cv.stack_align;
        const kept = b.clobbersOf(cc);
        const place = stack_protector.guard(target);
        c.* = .{
            .which = .strong,
            .from = if (stack_protector.register(target)) |r|
                .{ .code = .{ .sym = try b.number(.guard), .ret = ir.Loc.gp(r), .gp_clobber = @as(u32, 1) << @intCast(r) } }
            else
                .{ .variable = try b.number(.{ .name = place.symbol }) },
            .mixed = stack_protector.mixed(target),
            .fail = .{
                .sym = try b.number(.{ .name = failure.name }),
                .argument = switch (failure.argument) {
                    .none => .none,
                    .value => .value,
                    .text => .text,
                },
                .loc = if (failure.argument == .none) none else (cv.args[0] orelse return no("argument place")).pieces.p[0].loc,
                .stack = cv.stack,
                .pop = cv.pop,
                .gp_clobber = kept.gp,
                .sse_clobber = kept.sse,
            },
        };
        if (stack_protector.fastFailure(target)) |name| {
            c.fail.sym = try b.number(.{ .name = name });
            c.fail.loc = ir.Loc.gp(1);
            c.fail.stack = 0;
            c.fail.pop = 0;
        }
        b.f.canary = c;
    }
    /// `call_align`, for a function that has been optimized.
    pub fn callAlign(b: *const Build) u32 {
        return if (b.f.canary != null) @max(b.call_align, b.guard_align) else b.call_align;
    }
    /// What of a variable of this type a program may run over the end of.
    fn mark(b: *Build, p: V, ty: Type) void {
        const x = b.f.insts[p];
        if (b.f.canary == null or x.op != .slot) return;
        b.f.slots[x.aux].holds = switch (stack_protector.holds(ty, b.cg.mod.stack_protector, b.cg.pt.zcu)) {
            .value => .value,
            .array => .array,
            .buffer => .buffer,
        };
    }

    /// `-ffuzz`: counts that this place has been reached.
    fn point(b: *Build) Error!void {
        if (!b.counts) return;
        const v = (try b.emitCall(.auto, try b.number(.count), none, &.{}, &.{}, 0, &.{}))[0];
        b.f.call(v).gp_clobber = 0;
        b.f.call(v).sse_clobber = 0;
    }

    /// `-fsanitize-coverage-trace-pc-guard`: every edge between two blocks calls the library. Behind the
    /// inliner: each copy of a function has edges of its own.
    fn guardEdges(b: *Build, s: *ir.Scratch) Error!void {
        const zcu = b.cg.pt.zcu;
        const guards = zcu.coverage.guards orelse return;
        const func = b.cg.func orelse b.cg.named orelse return;
        if (b.cc == .naked or !coverage.guarded(zcu, b.cg.mod, func)) return;
        // What `opt.coverage` asks of a front end that writes text; the array is not made here.
        const Module_ = struct {
            b: *Build,
            guards: InternPool.Nav.Index,
            sym: u32 = none,
            const M = @This();
            pub fn localLabel(_: *M, _: []const u8) Error![]const u8 {
                return "";
            }
            pub fn symNamed(m: *M, _: []const u8, _: bool) Error!u32 {
                m.sym = try m.b.number(.{ .nav = m.guards });
                return m.sym;
            }
            pub fn library(m: *M, name: []const u8) Error!u32 {
                return m.b.number(.{ .name = name });
            }
            pub fn print(_: *M, comptime _: []const u8, _: anytype) Error!void {}
            pub fn kept(_: *M) void {}
            pub fn blob(_: *M, _: []const u8) Error!u32 {
                return no("text as an instruction");
            }
        };
        const L = struct { m: *Module_, f: *ir.Func };
        var m: Module_ = .{ .b = b, .guards = guards };
        var locs: [2]u32 = undefined;
        const c = b.libraryPlaces(&locs);
        const k = b.clobbersOf(c.cc);
        b.call_align = @max(b.call_align, 16);
        const before = b.f.n;
        const n = try opt.coverage.run(L{ .m = &m, .f = b.f }, s, .{ .guards = true }, .{ .macho = false }, &.{
            .args = locs,
            .gp_clobber = k.gp,
            .sse_clobber = k.sse,
            .stack = c.stack,
        });
        if (n == 0) return;
        const first = zcu.coverage.reserve(n) orelse return no("too many places to count");
        for (b.f.insts[before..b.f.n]) |*i| {
            if (i.op == .sym and i.aux == m.sym) i.imm += 4 * @as(i64, first);
        }
    }

    /// The functions of ThreadSanitizer's library that `opt.sanitize` calls.
    fn threadLibrary(b: *Build) Error!*const ir.Threads {
        const t = &(try b.scratch.take(ir.Threads, 1))[0];
        var locs: [2]u32 = undefined;
        const c = b.libraryPlaces(&locs);
        const k = b.clobbersOf(c.cc);
        b.call_align = @max(b.call_align, 16);
        t.* = .{
            .read = undefined,
            .write = undefined,
            .read_range = try b.number(.{ .name = "__tsan_read_range" }),
            .write_range = try b.number(.{ .name = "__tsan_write_range" }),
            .entry = try b.number(.{ .name = "__tsan_func_entry" }),
            .exit = try b.number(.{ .name = "__tsan_func_exit" }),
            .args = locs,
            .gp_clobber = k.gp,
            .sse_clobber = k.sse,
            .stack = c.stack,
        };
        const reads = [_][]const u8{ "__tsan_read1", "__tsan_unaligned_read2", "__tsan_unaligned_read4", "__tsan_unaligned_read8", "__tsan_unaligned_read16" };
        const writes = [_][]const u8{ "__tsan_write1", "__tsan_unaligned_write2", "__tsan_unaligned_write4", "__tsan_unaligned_write8", "__tsan_unaligned_write16" };
        for (reads, &t.read) |name, *x| x.* = try b.number(.{ .name = name });
        for (writes, &t.write) |name, *x| x.* = try b.number(.{ .name = name });
        return t;
    }
    const Watched = enum { load, store, exchange, fetch_add, fetch_and, fetch_or, fetch_xor, fetch_nand, compare_exchange_val };
    /// An atomic operation of `size` bytes at `p`, done by that library.
    fn atomWatched(b: *Build, what: Watched, size: u32, p: V, vals: []const []const V, orders: []const std.lang.AtomicOrder) Error![]const V {
        const ty: Type = switch (size) {
            1 => .u8,
            2 => .u16,
            4 => .u32,
            8 => .u64,
            16 => .u128,
            else => return no("the size of an atomic operation"),
        };
        const name: []const u8 = switch (what) {
            inline else => |w| switch (size) {
                1 => "__tsan_atomic8_" ++ @tagName(w),
                2 => "__tsan_atomic16_" ++ @tagName(w),
                4 => "__tsan_atomic32_" ++ @tagName(w),
                8 => "__tsan_atomic64_" ++ @tagName(w),
                else => "__tsan_atomic128_" ++ @tagName(w),
            },
        };
        var types: [5]Type = undefined;
        var args: [5][]const V = undefined;
        types[0] = .ptr_usize;
        args[0] = try b.keep(&.{p});
        for (vals, 1..) |x, k| {
            types[k] = ty;
            args[k] = x;
        }
        for (orders, 1 + vals.len..) |x, k| {
            types[k] = .i32;
            // The numbers of C.
            args[k] = try b.keep(&.{try b.con(.i32, switch (x) {
                .unordered, .monotonic => 0,
                .acquire => 2,
                .release => 3,
                .acq_rel => 4,
                .seq_cst => 5,
            })});
        }
        const n = 1 + vals.len + orders.len;
        const cc = b.cg.target.cCallingConvention() orelse return no("calling convention of the library");
        return b.library(name, cc, if (what == .store) .void else ty, types[0..n], args[0..n]);
    }
    /// What an exchange that fails may promise, which is never that others see a store.
    fn failing(order: std.lang.AtomicOrder) std.lang.AtomicOrder {
        return switch (order) {
            .unordered, .monotonic, .release => .monotonic,
            .acquire, .acq_rel => .acquire,
            .seq_cst => .seq_cst,
        };
    }

    fn run(b: *Build) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        b.cur = try b.newBlock();
        const info = zcu.typeToFunc(cg.fn_type).?;
        var cv: Conv = undefined;
        try b.convention(info, &.{}, false, &cv);
        b.ret = cv.ret;
        b.fp0 = cv.fp0;
        b.pop = cv.pop;
        b.stack_in = cv.stack;
        if (cv.ret == .memory and cv.ret.memory.own) {
            const ret_ty: Type = .fromInterned(info.return_type);
            b.ret_ptr = try b.slotAddr(try b.slotOf(ret_ty));
        } else if (cv.ret == .memory) b.ret_ptr = try b.add(.{ .op = .param, .ty = b.ptr, .aux = cv.ret.memory.in });
        if (cv.trace) |x| {
            b.trace = try b.add(.{ .op = .param, .ty = b.ptr, .aux = x.loc });
            if (x.back) b.trace_back = x.loc;
        }
        // All parameters now, as they arrive: their registers are free afterwards.
        const types = info.param_types.get(&zcu.intern_pool);
        var params: [max_places]V = undefined;
        var n: usize = 0;
        for (cv.args[0..types.len]) |*m| if (m.*) |*x| {
            if (x.vr != 0) continue;
            const ps = &x.pieces;
            if (n + ps.n > params.len) return no("many parameters");
            for (params[n..][0..ps.n], 0..) |*v, k| {
                const p = ps.at(k);
                v.* = try b.add(.{ .op = .param, .ty = p.ty, .aux = p.loc });
            }
            n += ps.n;
        };
        // Those in vector registers, before anything is called.
        var vectors: [max_vectors]V = undefined;
        var nv: usize = 0;
        for (cv.args[0..types.len]) |*m| if (m.*) |*x| if (x.vr != 0) {
            if (nv == vectors.len) return no("many parameters");
            vectors[nv] = try b.fresh(16, .@"16");
            try vector_calls.move(b, .{ .n = x.vr, .store = true }, vectors[nv]);
            nv += 1;
        };
        if (info.is_var_args) try b.keepVarArgs(cv.va orelse return no("variable arguments"));
        if (b.cc != .naked and cg.mod.stack_protector != 0) try b.setGuard();
        n = 0;
        nv = 0;
        for (cv.args[0..types.len], types) |*m, pty| if (m.*) |*x| {
            const ty: Type = .fromInterned(pty);
            if (x.vr != 0) {
                b.args[b.nargs] = try vector_calls.value(b, ty, vectors[nv], &x.pieces);
                b.nargs += 1;
                nv += 1;
                continue;
            }
            const vs = params[n..][0..x.pieces.n];
            n += vs.len;
            b.args[b.nargs] = if (!x.by_ref)
                try b.join(ty, vs, &x.pieces)
            else if (x.pieces.turned) try b.keep(&.{try vector_calls.turn(b, ty, vs[0], true)}) else if (b.flat(ty) == null) try b.keep(vs) else try b.read(ty, vs[0], 0, false);
            b.nargs += 1;
        };
        if (b.follow or (b.vars.len != 0 and b.cg.vars)) try b.nameArguments(info);
        try b.point();
        try b.body(cg.air.getMainBody());
        if (!b.done) _ = try b.add(.{ .op = .unreach });
        // Blocks that nothing ended (no way leads there).
        for (0..b.f.nb) |i| {
            const t = b.f.blocks[i].last;
            if (t != none and b.f.insts[t].op.isTerm()) continue;
            b.cur = @intCast(i);
            _ = try b.add(.{ .op = .unreach });
        }
        if (b.follow) b.finishVars();
    }

    // Debug information.

    fn nameArguments(b: *Build, info: InternPool.Key.FuncType) Error!void {
        const zcu = b.cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const func = b.cg.func orelse b.cg.named orelse return;
        const at = func.zir_body_inst.resolveFull(ip) orelse return;
        const zir = zcu.fileByIndex(at.file).zir orelse return;
        const fixed: []const InternPool.Index = if (func.comptime_args.len != 0) func.comptime_args.get(ip) else &.{};
        var typed: usize = 0;
        var given: usize = 0;
        for (zir.getParamBody(at.inst), 0..) |p, k| {
            const name = switch (zir.getParamName(p) orelse break) {
                .empty => "",
                else => |x| zir.nullTerminatedString(x),
            };
            if (k < fixed.len and fixed[k] != .none) {
                try b.addVar(.{ .name = name, .arg = true, .ty = .fromInterned(ip.typeOf(fixed[k])), .at = .{ .known = .fromInterned(fixed[k]) } });
                continue;
            }
            const ty: Type = .fromInterned(info.param_types.get(ip)[typed]);
            typed += 1;
            if (try ty.onePossibleValue(b.cg.pt)) |x| {
                try b.addVar(.{ .name = name, .arg = true, .ty = ty, .at = .{ .known = x } });
                continue;
            }
            if (!ty.hasRuntimeBits(zcu)) continue;
            if (given == b.nargs) {
                if (b.follow) return;
                return no("argument place");
            }
            if (b.follow) b.followValue(name, true, ty, b.args[given]) else try b.nameValue(name, true, ty, b.args[given]);
            given += 1;
        }
    }

    // The same for optimized code. Nothing here may add an instruction or fail: the code is the same
    // with debug information and without.

    /// The value `x` has a name from here on.
    fn followValue(b: *Build, name: []const u8, arg: bool, ty: Type, x: []const V) void {
        const fl = b.flat(ty) orelse {
            // It is in memory, and this is its address.
            if (x.len == 1) b.followPointer(name, arg, ty, x[0]);
            return;
        };
        if (x.len != fl.n) return;
        const before = b.nsaid;
        for (x, fl.off[0..fl.n], 0..) |v, off, k| if (!b.say(off, fl.bytes(k), v)) {
            b.nsaid = before;
            return;
        };
        b.addLoose(name, arg, ty, false);
    }
    /// The variable is at the address `p`.
    fn followPointer(b: *Build, name: []const u8, arg: bool, ty: Type, p: V) void {
        const d = &b.f.insts[p];
        if (d.op == .slot and d.imm == 0) {
            b.f.slots[d.aux].name = 1;
            b.addVar(.{ .name = name, .arg = arg, .ty = ty, .at = .{ .slot = d.aux } }) catch {};
            return;
        }
        if (b.say(0, b.ptr.size(), p)) b.addLoose(name, arg, ty, true);
    }
    fn addLoose(b: *Build, name: []const u8, arg: bool, ty: Type, behind: bool) void {
        const n = opt.variables.no_memory + b.loose_vars;
        b.loose_vars += 1;
        b.addVar(.{ .name = name, .arg = arg, .ty = ty, .at = if (behind) .{ .pointer = n } else .{ .slot = n } }) catch {};
    }
    fn say(b: *Build, off: u32, size: u32, v: V) bool {
        if (b.nsaid == b.said.len) return false;
        const last = b.f.blocks[b.cur].last;
        b.said[b.nsaid] = .{
            .slot = opt.variables.no_memory + b.loose_vars,
            .off = off,
            .size = size,
            // At the start of a block: `finishVars` knows its first instruction.
            .at = if (last == none) b.cur else last,
            .behind = last != none,
            .value = v,
        };
        b.nsaid += 1;
        return true;
    }
    fn finishVars(b: *Build) void {
        for (b.said[0..b.nsaid]) |*x| {
            if (!x.behind) x.at = b.f.blocks[x.at].first;
        }
        b.f.vars.said = b.said[0..b.nsaid];
        b.f.vars.wanted = true;
    }
    /// A copy that stays, whatever happens to the value.
    fn nameValue(b: *Build, name: []const u8, arg: bool, ty: Type, x: []const V) Error!void {
        const slot = try b.slotOf(ty);
        b.f.slots[slot].keep = true;
        try b.write(ty, try b.slotAddr(slot), 0, x, false);
        try b.addVar(.{ .name = name, .arg = arg, .ty = ty, .at = .{ .slot = slot } });
    }
    fn nameVar(b: *Build, tag: Air.Inst.Tag, operand: Air.Inst.Ref, text: Air.NullTerminatedString) Error!void {
        if (b.follow) return b.followVar(tag, operand, text);
        if (b.vars.len == 0 or !b.cg.vars or b.inlined != 0) return;
        const zcu = b.cg.pt.zcu;
        const name: []const u8 = text.toSlice(b.cg.air);
        const arg = tag == .dbg_arg_inline;
        // A variable has a name; only an argument may lack one.
        if (name.len == 0 and !arg) return;
        const oty = b.cg.typeOf(operand);
        if (tag != .dbg_var_ptr) {
            if (operand.toInterned()) |x| return b.addVar(.{ .name = name, .arg = arg, .ty = oty, .at = .{ .known = .fromInterned(x) } });
            if (!oty.hasRuntimeBits(zcu)) return;
            return b.nameValue(name, arg, oty, try b.get(operand));
        }
        const ty = oty.childType(zcu);
        if (!ty.hasRuntimeBits(zcu)) return;
        const p = try b.get1(operand);
        const d = &b.f.insts[p];
        if (d.op == .slot and d.imm == 0) {
            b.f.slots[d.aux].keep = true;
            return b.addVar(.{ .name = name, .arg = false, .ty = ty, .at = .{ .slot = d.aux } });
        }
        const slot = try b.slotFor(b.ptr.size(), .fromByteUnits(b.ptr.size()));
        b.f.slots[slot].keep = true;
        try b.store(b.ptr, try b.slotAddr(slot), 0, p);
        try b.addVar(.{ .name = name, .arg = false, .ty = ty, .at = .{ .pointer = slot } });
    }
    fn followVar(b: *Build, tag: Air.Inst.Tag, operand: Air.Inst.Ref, text: Air.NullTerminatedString) void {
        // Copies of other functions have no places of their own.
        if (b.inlined != 0 or b.scope != 0) return;
        const zcu = b.cg.pt.zcu;
        const name: []const u8 = text.toSlice(b.cg.air);
        const arg = tag == .dbg_arg_inline;
        if (name.len == 0 and !arg) return;
        const oty = b.cg.typeOf(operand);
        const ty = if (tag == .dbg_var_ptr) oty.childType(zcu) else oty;
        if (operand.toInterned()) |x| {
            if (tag != .dbg_var_ptr) b.addVar(.{ .name = name, .arg = arg, .ty = ty, .at = .{ .known = .fromInterned(x) } }) catch {};
            return;
        }
        if (!ty.hasRuntimeBits(zcu)) return;
        const at = b.val[@backingInt(operand.toIndex().?)];
        if (at == none) return;
        const x = b.leaves[at..][0..b.count(oty)];
        if (tag != .dbg_var_ptr) return b.followValue(name, arg, ty, x);
        if (x.len == 1) b.followPointer(name, arg, ty, x[0]);
    }
    fn addVar(b: *Build, x: Var) Error!void {
        if (b.nvar == b.vars.len) return error.NoSpace;
        b.vars[b.nvar] = x;
        b.nvar += 1;
    }

    // Variable arguments.

    /// Stores the registers that may hold some, before anything else needs them.
    fn keepVarArgs(b: *Build, va: VarArgs) Error!void {
        b.va = va;
        if (va.area != none) {
            b.va_given = try b.add(.{ .op = .param, .ty = b.ptr, .aux = va.area });
            return;
        }
        const kind = b.cg.va_list.?.kind;
        if (kind == .s390x or (kind == .pointer and va.home != .stack)) return;
        const w: i64 = b.ptr.size();
        // Parameters stand together at the start.
        var gp: [8]V = undefined;
        var sse: [8]V = undefined;
        if (va.gp.regs.len > gp.len or va.sse.regs.len > sse.len) return no("variable arguments");
        for (va.gp.regs[va.gp.used..], gp[va.gp.used..va.gp.regs.len]) |g, *v| v.* = try b.add(.{ .op = .param, .ty = b.ptr, .aux = ir.Loc.gp(g) });
        if (kind == .pointer) {
            const at = try b.frame(1);
            for (gp[va.gp.used..va.gp.regs.len], va.gp.used..) |v, k| try b.store(b.ptr, at, va.stack + w * @as(i64, @intCast(k)), v);
            return;
        }
        if (kind == .powerpc) {
            // The caller says in a bit of the conditions whether there are floats. Storing what is
            // none does no harm, and nobody reads it.
            for (va.sse.regs[va.sse.used..], sse[va.sse.used..va.sse.regs.len]) |g, *v| v.* = try b.add(.{ .op = .param, .ty = .f64, .aux = ir.Loc.sse(g) });
            b.va_area = try b.f.newSlot(@intCast(4 * va.gp.regs.len + 8 * va.sse.regs.len), 3);
            const at = try b.slotAddr(b.va_area);
            for (gp[va.gp.used..va.gp.regs.len], va.gp.used..) |v, k| try b.store(.i32, at, @intCast(4 * k), v);
            for (sse[va.sse.used..va.sse.regs.len], va.sse.used..) |v, k| try b.store(.f64, at, @intCast(4 * va.gp.regs.len + 8 * k), v);
            return;
        }
        for (va.sse.regs[va.sse.used..], sse[va.sse.used..va.sse.regs.len]) |g, *v| v.* = try b.add(.{ .op = .param, .ty = .v2i64, .aux = ir.Loc.sse(g) });
        // x86-64: the caller says how many vector registers it used at most.
        const told = if (kind == .x86_64_sysv and va.sse.used < va.sse.regs.len) try b.add(.{ .op = .param, .ty = .i8, .aux = ir.Loc.gp(0) }) else none;
        const first: i64 = @intCast(8 * va.gp.regs.len);
        b.va_area = try b.f.newSlot(@intCast(first + 16 * @as(i64, @intCast(va.sse.regs.len))), 4);
        const at = try b.slotAddr(b.va_area);
        for (gp[va.gp.used..va.gp.regs.len], va.gp.used..) |v, k| try b.store(b.ptr, at, @intCast(8 * k), v);
        var end: B = none;
        if (told != none) {
            const some = try b.newBlock();
            end = try b.newBlock();
            try b.branch(try b.cmp(.ne, .i8, told, try b.con(.i8, 0)), some, end, 0);
            b.enter(some);
        }
        for (sse[va.sse.used..va.sse.regs.len], va.sse.used..) |v, k| try b.store(.v2i64, at, first + @as(i64, @intCast(16 * k)), v);
        if (end != none) {
            try b.goto(end);
            b.enter(end);
        }
    }
    fn frame(b: *Build, what: i64) Error!V {
        return b.add(.{ .op = .frame, .ty = b.ptr, .imm = what });
    }
    fn vaStart(b: *Build, i: Air.Inst.Index, ty: Type) Error!void {
        const va = b.va orelse return no("variable arguments");
        const kind = b.cg.va_list.?.kind;
        const fl = b.flat(ty) orelse return no("list of variable arguments");
        if (fl.n != @as(usize, switch (kind) {
            .pointer => 1,
            .x86_64_sysv, .s390x => 4,
            .aapcs64, .powerpc => 5,
        })) return no("list of variable arguments");
        if (b.va_given != none) return b.set(i, &.{b.va_given});
        const w = b.ptr.size();
        if (kind == .pointer and va.home == .prologue) {
            const from = if (va.gp.used < va.gp.regs.len) w * va.gp.used else w * @as(u32, @intCast(va.gp.regs.len)) + va.named;
            return b.set(i, &.{try b.plus(try b.frame(2), from)});
        }
        const stack = try b.plus(try b.frame(1), va.stack + va.named);
        if (kind == .pointer) return b.set(i, &.{stack});
        if (kind == .s390x) return b.set(i, &.{ try b.con(.i64, va.gp.used), try b.con(.i64, va.sse.used), stack, try b.frame(2) });
        const gp: i64 = @intCast(8 * va.gp.regs.len);
        const sse: i64 = @intCast(16 * va.sse.regs.len);
        const at = try b.slotAddr(b.va_area);
        if (kind == .powerpc) return b.set(i, &.{
            try b.con(.i8, va.gp.used),
            try b.con(.i8, va.sse.used),
            try b.con(.i16, 0),
            stack,
            at,
        });
        if (kind == .x86_64_sysv) return b.set(i, &.{
            try b.con(.i32, 8 * va.gp.used),
            try b.con(.i32, gp + 16 * va.sse.used),
            stack,
            at,
        });
        try b.set(i, &.{
            stack,
            try b.plus(at, gp),
            try b.plus(at, gp + sse),
            try b.con(.i32, 8 * @as(i64, va.gp.used) - gp),
            try b.con(.i32, 16 * @as(i64, va.sse.used) - sse),
        });
    }
    /// The next `size` bytes of the arguments on the stack; their address is in memory at `off`.
    fn nextOnStack(b: *Build, list: V, off: i64, size: u64, al: u64) Error!V {
        // AVR's stack knows no alignment.
        const w: u32 = switch (b.cg.arch) {
            .avr => 1,
            .wasm => 4,
            else => b.ptr.size(),
        };
        const n: i64 = @intCast(@min(al, b.cg.va_list.?.max_align));
        var p = try b.load(b.ptr, list, off);
        if (n > w) p = try b.imm(.@"and", b.ptr, try b.imm(.add, b.ptr, p, n - 1), -n);
        try b.store(b.ptr, list, off, try b.plus(p, @intCast(std.mem.alignForward(u64, size, w))));
        return p;
    }
    /// The next argument of a list, which is `at` in memory.
    fn vaArg(b: *Build, i: Air.Inst.Index, at: V, ty: Type) Error!void {
        const pt = b.cg.pt;
        const zcu = pt.zcu;
        const kind = (b.cg.va_list orelse return no("variable arguments")).kind;
        if (!ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
        // C passes a smaller float as a `double`.
        const short = b.cg.target.cTypeBitSize(.double) == 32;
        const narrow = ty.isRuntimeFloat() and ty.floatBits(b.cg.target) < @as(u16, if (short) 32 else 64);
        const pty: Type = if (!narrow) ty else if (short) .f32 else .f64;
        const cc = b.cg.target.cCallingConvention() orelse return no("variable arguments");
        if (!speaks(b.cg, cc)) return no("calling convention");
        // Where it would be if it were the only one.
        const alone = try pt.funcType(.{ .param_types = &.{}, .return_type = .void_type, .cc = cc, .is_var_args = true });
        var cv: Conv = undefined;
        try b.convention(zcu.typeToFunc(alone).?, &.{pty}, true, &cv);
        const m = &(cv.args[0] orelse return no("argument place"));
        const w = b.ptr.size();
        if (!vector_calls.inRow(b, pty, m)) return no("a vector of this type as a variable argument");
        const size = if (m.by_ref) w else b.tySize(pty);
        const al = if (m.by_ref) w else b.tyAlign(pty).toByteUnits().?;
        const ps = m.pieces.p[0..m.pieces.n];
        var gp: u32 = 0;
        var sse: u32 = 0;
        var stack = false;
        for (ps) |p| switch (@as(ir.Loc, @bitCast(p.loc)).kind) {
            .gp => gp += 1,
            .sse => {
                sse += 1;
                if (p.ty.size() > 16) return no("variable argument in a wide register");
            },
            .stack => stack = true,
        };
        var p: V = undefined;
        if (kind == .pointer) {
            p = try b.nextOnStack(at, 0, size, al);
        } else if (kind == .s390x) {
            const float = sse != 0;
            const s = try b.f.newSlot(8, 3);
            const in = try b.newBlock();
            const over = try b.newBlock();
            const end = try b.newBlock();
            const used = try b.load(.i64, at, if (float) 8 else 0);
            try b.branch(try b.cmp(.ult, .i64, used, try b.con(.i64, if (float) 4 else 5)), in, over, 2);
            b.enter(in);
            try b.store(.i64, at, if (float) 8 else 0, try b.imm(.add, .i64, used, 1));
            const there = try b.bin(.add, .i64, try b.load(.i64, at, 24), try b.imm(.shl, .i64, used, 3));
            // A small float stands at the front of its register.
            try b.store(.i64, try b.slotAddr(s), 0, try b.plus(there, if (float) 128 else @intCast(16 + 8 - size)));
            try b.goto(end);
            b.enter(over);
            const next = try b.load(.i64, at, 16);
            try b.store(.i64, at, 16, try b.imm(.add, .i64, next, 8));
            try b.store(.i64, try b.slotAddr(s), 0, try b.plus(next, @intCast(8 - size)));
            try b.goto(end);
            b.enter(end);
            p = try b.load(.i64, try b.slotAddr(s), 0);
        } else if (kind == .powerpc) {
            // An f64 in a register for it, two general registers, or one.
            const float = sse != 0;
            const twin = !float and size == 8;
            const s = try b.f.newSlot(4, 2);
            const in = try b.newBlock();
            const over = try b.newBlock();
            const end = try b.newBlock();
            const which: i64 = @intFromBool(float);
            var used = try b.resize(try b.load(.i8, at, which), .i8, false, .i32);
            if (twin) {
                used = try b.imm(.@"and", .i32, try b.imm(.add, .i32, used, 1), -2);
                // Once two did not fit, the last one is not used either.
                try b.store(.i8, at, which, try b.resize(used, .i32, false, .i8));
            }
            try b.branch(try b.cmp(.ult, .i32, used, try b.con(.i32, 8)), in, over, 2);
            b.enter(in);
            try b.store(.i8, at, which, try b.resize(try b.imm(.add, .i32, used, if (twin) 2 else 1), .i32, false, .i8));
            const there = try b.bin(.add, .i32, try b.load(.i32, at, 8), try b.imm(.shl, .i32, used, if (float) 3 else 2));
            try b.store(.i32, try b.slotAddr(s), 0, if (float) try b.plus(there, 4 * 8) else there);
            try b.goto(end);
            b.enter(over);
            try b.store(.i32, try b.slotAddr(s), 0, try b.nextOnStack(at, 4, size, al));
            try b.goto(end);
            b.enter(end);
            p = try b.load(.i32, try b.slotAddr(s), 0);
        } else if (stack) {
            p = try b.nextOnStack(at, if (kind == .aapcs64) 0 else 8, size, al);
        } else {
            const s = try b.f.newSlot(8, 3);
            const in = try b.newBlock();
            const over = try b.newBlock();
            const end = try b.newBlock();
            // Where the registers of either kind are.
            var g: V = none;
            var h: V = none;
            if (kind == .x86_64_sysv) {
                const go = if (gp != 0) try b.load(.i32, at, 0) else none;
                const ho = if (sse != 0) try b.load(.i32, at, 4) else none;
                var fits: V = none;
                if (gp != 0) fits = try b.cmp(.ule, .i32, go, try b.con(.i32, 6 * 8 - 8 * @as(i64, gp)));
                if (sse != 0) {
                    const too = try b.cmp(.ule, .i32, ho, try b.con(.i32, 6 * 8 + 8 * 16 - 16 * @as(i64, sse)));
                    fits = if (fits == none) too else try b.bin(.@"and", .i8, fits, too);
                }
                try b.branch(fits, in, over, 2);
                b.enter(in);
                const area = try b.load(b.ptr, at, 16);
                if (gp != 0) {
                    g = try b.bin(.add, b.ptr, area, try b.resize(go, .i32, false, b.ptr));
                    try b.store(.i32, at, 0, try b.imm(.add, .i32, go, 8 * gp));
                }
                if (sse != 0) {
                    h = try b.bin(.add, b.ptr, area, try b.resize(ho, .i32, false, b.ptr));
                    try b.store(.i32, at, 4, try b.imm(.add, .i32, ho, 16 * sse));
                }
            } else {
                if (gp != 0 and sse != 0) return no("variable argument");
                const off: i64 = if (sse != 0) 28 else 24;
                var o = try b.load(.i32, at, off);
                const try_ = try b.newBlock();
                const zero = try b.con(.i32, 0);
                try b.branch(try b.cmp(.slt, .i32, o, zero), try_, over, 2);
                b.enter(try_);
                if (gp != 0 and !m.by_ref and al == 16) o = try b.imm(.@"and", .i32, try b.imm(.add, .i32, o, 15), -16);
                // Once none is left, none ever is: the list says so from here on.
                const next = try b.imm(.add, .i32, o, if (sse != 0) 16 * sse else 8 * gp);
                try b.store(.i32, at, off, next);
                try b.branch(try b.cmp(.sle, .i32, next, zero), in, over, 2);
                b.enter(in);
                const q = try b.bin(.add, b.ptr, try b.load(b.ptr, at, if (sse != 0) 16 else 8), try b.resize(o, .i32, true, b.ptr));
                if (sse != 0) h = q else g = q;
            }
            // The number in a register for floats is at the end of its 16 bytes then.
            const turned = b.f.big and kind == .aapcs64;
            const whole = if (sse == 0) g else if (gp == 0 and sse == 1) (if (turned) try b.plus(h, @intCast(16 - size)) else h) else blk: {
                // Its pieces are not next to each other there.
                const t = try b.fresh(std.mem.alignForward(u64, size, 8), b.tyAlign(pty).max(.@"8"));
                var gn: i64 = 0;
                var hn: i64 = 0;
                for (ps, 0..) |x, k| {
                    const reg = @as(ir.Loc, @bitCast(x.loc)).kind == .gp;
                    const as: Ty = if (b.isHalf(pty, &m.pieces, k)) .i16 else x.ty;
                    const v = if (reg) try b.load(as, g, gn) else try b.load(as, h, if (turned) hn + 16 - @as(i64, as.size()) else hn);
                    if (reg) gn += 8 else hn += 16;
                    try b.store(as, t, x.off, v);
                }
                break :blk t;
            };
            try b.store(b.ptr, try b.slotAddr(s), 0, whole);
            try b.goto(end);
            b.enter(over);
            try b.store(b.ptr, try b.slotAddr(s), 0, try b.nextOnStack(at, if (kind == .aapcs64) 0 else 8, size, al));
            try b.goto(end);
            b.enter(end);
            p = try b.load(b.ptr, try b.slotAddr(s), 0);
        }
        if (m.by_ref) p = try b.load(b.ptr, p, 0);
        // Big-endian: a number fills its place, so it is at the end; others may be at the start.
        // On s390x the address above is that of the end.
        const end: i64 = if (b.f.big and kind != .s390x and !m.by_ref and size < w and !m.pieces.left) @intCast(w - size) else 0;
        // It may be where a value of its type is nowhere else.
        const loose_ = kind == .pointer and b.cg.can.strict and !m.by_ref and al > b.cg.va_list.?.max_align;
        if (loose_) b.near = b.cg.va_list.?.max_align;
        defer if (loose_) {
            b.near = 0;
        };
        const x = try b.read(pty, p, end, false);
        if (!narrow) return b.set(i, x);
        if (b.oddFloat(ty) or b.oddFloat(pty)) return b.set(i, try b.floatResize(ty, pty, x));
        try b.set(i, &.{try b.conv(.fptrunc, try b.one(ty), .f64, x[0])});
    }

    fn body(b: *Build, insts: []const Air.Inst.Index) Error!void {
        var skip: usize = 0;
        for (insts, 0..) |i, n| {
            if (b.done) return;
            if (n < skip) continue;
            if (try b.refOf(insts[n..])) |k| {
                skip = n + k;
                continue;
            }
            if (try b.passedOn(insts[n..])) continue;
            if (b.cg.liveness.isUnused(i) and !b.cg.air.mustLower(i, &b.cg.pt.zcu.intern_pool)) {
                // Parameters are counted.
                if (b.cg.air.instructions.items(.tag)[@backingInt(i)] != .arg) continue;
            }
            const data = b.cg.air.instructions.items(.data)[@backingInt(i)];
            switch (b.cg.air.instructions.items(.tag)[@backingInt(i)]) {
                .block => {
                    const x = b.cg.air.unwrapBlock(i);
                    try b.block(i, x.ty, x.body);
                },
                .dbg_inline_block => try b.inlinedBlock(i),
                .loop => try b.loop(i),
                .switch_br => try b.switchOn(i, try b.get(data.pl_op.operand), b.cg.typeOf(data.pl_op.operand)),
                .loop_switch_br => try b.loopSwitch(i),
                .cond_br => try b.condBr(i),
                .@"try", .try_cold => try b.tryBr(i),
                .try_ptr, .try_ptr_cold => try b.tryPtr(i),
                else => try b.inst(i),
            }
        }
        if (!b.done) {
            _ = try b.add(.{ .op = .unreach });
            b.done = true;
        }
    }

    /// `&x` of a value that lies in memory: it gets a place, is stored there, and only a pointer to
    /// constant memory is left. Nobody changes the one or the other, so they are the same. Returns
    /// how many instructions that was.
    fn refOf(b: *Build, insts: []const Air.Inst.Index) Error!?usize {
        const tags = b.cg.air.instructions.items(.tag);
        const data = b.cg.air.instructions.items(.data);
        if (insts.len < 3 or tags[@backingInt(insts[0])] != .alloc) return null;
        const store_ = insts[1];
        const cast_ = insts[2];
        if (tags[@backingInt(store_)] != .store and tags[@backingInt(store_)] != .store_safe) return null;
        if (tags[@backingInt(cast_)] != .ptr_cast) return null;
        const place = insts[0].toRef();
        const x = data[@backingInt(store_)].bin_op;
        const c = data[@backingInt(cast_)].ty_op;
        if (x.lhs != place or x.rhs == place or c.operand != place or b.isUndef(x.rhs)) return null;
        var tombs = b.cg.liveness.iterateBigTomb(cast_);
        if (!tombs.feed()) return null;
        const zcu = b.cg.pt.zcu;
        const to = c.ty;
        if (to.zigTypeTag(zcu) != .pointer or !to.isConstPtr(zcu)) return null;
        const ty = b.cg.typeOf(x.rhs);
        if (!ty.hasRuntimeBits(zcu) or b.flat(ty) != null) return null;
        const own = data[@backingInt(insts[0])].ty;
        if (own.childType(zcu).toIntern() != ty.toIntern() or own.ptrAlignment(zcu).compare(.gt, b.tyAlign(ty))) return null;
        if (to.ptrInfo(zcu).flags.address_space != own.ptrInfo(zcu).flags.address_space) return null;
        // Instructions are where the value is their own.
        if (x.rhs.toIndex() == null) return null;
        const v = try b.get1(x.rhs);
        try b.set(insts[0], &.{v});
        try b.set(store_, &.{});
        if (!b.cg.liveness.isUnused(cast_)) try b.set(cast_, &.{v});
        return 3;
    }
    /// A large value that is only read for a call soon after, before anything can have changed it: the
    /// call takes its parts from where they are.
    fn passedOn(b: *Build, insts: []const Air.Inst.Index) Error!bool {
        const tags = b.cg.air.instructions.items(.tag);
        const i = insts[0];
        // Others may pass where it is.
        if (b.cg.arch != .x86_64 or tags[@backingInt(i)] != .load) return false;
        const data = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const zcu = b.cg.pt.zcu;
        const pty = b.cg.typeOf(data.operand);
        if (!data.ty.hasRuntimeBits(zcu) or b.flat(data.ty) != null or b.cg.liveness.isUnused(i)) return false;
        const info = pty.ptrInfo(zcu);
        if (info.flags.is_volatile or info.packed_offset.host_size != 0 or info.flags.vector_index != .none) return false;
        if (b.tyAlign(data.ty).compare(.gt, .@"16") or pty.ptrAlignment(zcu).compare(.lt, b.tyAlign(data.ty))) return false;
        const ok = for (insts[1..], 0..) |j, n| {
            if (n == 24) break false;
            switch (tags[@backingInt(j)]) {
                .dbg_stmt,
                .dbg_empty_stmt,
                .struct_field_ptr_index_0,
                .struct_field_ptr_index_1,
                .struct_field_ptr_index_2,
                .struct_field_ptr_index_3,
                .ptr_add,
                .ptr_cast,
                .load,
                => {},
                .call, .call_never_tail => {
                    const c = b.cg.air.unwrapCall(j);
                    const callee = b.cg.typeOf(c.callee);
                    const fn_ty = if (callee.zigTypeTag(zcu) == .pointer) callee.childType(zcu) else callee;
                    if (zcu.typeToFunc(fn_ty).?.cc != .auto) break false;
                    var tombs = b.cg.liveness.iterateBigTomb(j);
                    _ = tombs.feed();
                    var last = false;
                    for (c.args) |a| {
                        const dies = tombs.feed();
                        if (a == i.toRef() and dies) last = true;
                    }
                    break last;
                },
                else => break false,
            }
        } else false;
        if (!ok) return false;
        const off = try b.within(pty);
        if (off != 0) return false;
        try b.set(i, &.{try b.get1(data.operand)});
        return true;
    }

    fn block(b: *Build, i: Air.Inst.Index, ty: Type, insts: []const Air.Inst.Index) Error!void {
        const zcu = b.cg.pt.zcu;
        const end = try b.newBlock();
        const value = ty.hasRuntimeBits(zcu);
        const s = if (value) try b.slotOf(ty) else none;
        b.target[@backingInt(i)] = .{ .block = end, .slot = s };
        try b.body(insts);
        b.enter(end);
        if (!value) return b.set(i, &.{});
        const p = try b.slotAddr(s);
        // The slot is this value's own: no copy.
        if (b.flat(ty) == null) return b.set(i, &.{p});
        try b.set(i, try b.read(ty, p, 0, false));
    }

    /// Reduces to the type's width after an operation that may have left it.
    fn wrap(b: *Build, x: V, t: Ty, n: Num) Error!V {
        if (n.bits == t.bits()) return x;
        if (!n.signed) return b.imm(.@"and", t, x, ones(n.bits));
        const sh: i64 = t.bits() - n.bits;
        return b.imm(.sar, t, try b.imm(.shl, t, x, sh), sh);
    }

    /// Bitpacks are built on top of whatever was there: their unused bits mean nothing.
    fn loose(b: *Build, ty: Type) bool {
        const zcu = b.cg.pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => ty.containerLayout(zcu) == .@"bitpack",
            .optional => b.loose(ty.optionalChild(zcu)),
            else => false,
        };
    }

    fn ones(n: u32) i64 {
        return @bitCast(if (n >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(n)) - 1);
    }

    fn isFloat(b: *Build, ty: Type) bool {
        return ty.scalarType(b.cg.pt.zcu).isRuntimeFloat();
    }

    const Over = struct { r: V, o: V };
    /// a op b and whether it left the type.
    fn overflow(b: *Build, op: ir.Op, ty: Type, x: V, y: V) Error!Over {
        const t = try b.one(ty);
        if (t.isVec()) return no("vector overflow");
        const n = b.num(ty);
        if (t != .i64 and (op == .mul or n.bits != t.bits())) {
            // No more than it takes where registers have 8 bits.
            const wt: Ty = if (b.ptr != .i16) .i64 else if (op == .mul) Ty.int(2 * t.size()) else t;
            const wx = try b.resize(x, t, n.signed, wt);
            const wy = try b.resize(y, t, n.signed, wt);
            const w = try b.bin(op, wt, wx, wy);
            const r = try b.wrap(try b.resize(w, wt, false, t), t, n);
            return .{ .r = r, .o = try b.cmp(.ne, wt, try b.resize(r, t, n.signed, wt), w) };
        }
        if (n.bits != t.bits() and op != .mul) {
            const w = try b.bin(op, t, x, y);
            const r = try b.wrap(w, t, n);
            return .{ .r = r, .o = try b.cmp(.ne, t, r, w) };
        }
        const r = try b.bin(op, t, x, y);
        if (op == .mul) {
            const hi = try b.bin(if (n.signed) .mulhs else .mulhu, t, x, y);
            const want = if (n.signed) try b.imm(.sar, t, r, 63) else try b.con(t, 0);
            const o = try b.cmp(.ne, t, hi, want);
            if (n.bits == t.bits()) return .{ .r = r, .o = o };
            const w = try b.wrap(r, t, n);
            return .{ .r = w, .o = try b.bin(.@"or", .i8, o, try b.cmp(.ne, t, w, r)) };
        }
        if (!n.signed) return .{ .r = r, .o = if (op == .add) try b.cmp(.ult, t, r, x) else try b.cmp(.ult, t, x, y) };
        const p = try b.bin(.xor, t, x, if (op == .add) r else y);
        const q = try b.bin(.xor, t, if (op == .add) y else x, r);
        return .{ .r = r, .o = try b.cmp(.slt, t, try b.bin(.@"and", t, p, q), try b.con(t, 0)) };
    }

    fn vectorOp(t: Ty, op: ir.Op) bool {
        return switch (op) {
            .add, .sub, .@"and", .@"or", .xor => true,
            .mul => t.elem() == .i16 or t.elem() == .i32,
            else => t.isFloat(),
        };
    }

    fn arith(b: *Build, i: Air.Inst.Index, op: ir.Op, fop: ir.Op, fast: bool, may_wrap: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const r = try b.wideOp(op, try b.pair(d.lhs), try b.pair(d.rhs));
            return b.set(i, &if (may_wrap) try b.wrapWide(r, b.num(ty)) else r);
        }
        if (b.oddFloat(ty)) return b.set(i, try b.floatOp(switch (fop) {
            .fadd => .__addhf3,
            .fsub => .__subhf3,
            .fmul => .__mulhf3,
            .fdiv => .__divhf3,
            else => return no("float operation"),
        }, ty, &.{ try b.get(d.lhs), try b.get(d.rhs) }));
        if (b.big(ty)) return b.bigArith(i, op, ty, try b.get1(d.lhs), try b.get1(d.rhs));
        if (b.boolLanes(ty)) return b.joinLanes(i, op, false, d.lhs, d.rhs);
        const t = try b.laneTy(ty);
        const x = try b.lanes(d.lhs);
        const y = try b.lanes(d.rhs);
        if (t.isFloat()) {
            return b.setLanes(i, ty, try b.add(.{ .op = fop, .ty = t, .a = x, .b = y, .flags = .{ .fast = fast } }));
        }
        if (t.isVec() and (!vectorOp(t, op) or (op == .mul and t.elem() == .i32 and !b.cg.can.mul32))) return no("vector operation");
        const r = try b.bin(op, t, x, y);
        try b.setLanes(i, ty, if (may_wrap and !t.isVec()) try b.wrap(r, t, b.num(ty)) else r);
    }

    fn shift(b: *Build, i: Air.Inst.Index, left: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const n = b.num(ty);
            const r = try b.wideShift(if (left) .shl else if (n.signed) .sar else .shr, try b.pair(d.lhs), try b.amount(d.rhs));
            return b.set(i, &if (left) try b.wrapWide(r, n) else r);
        }
        if (b.big(ty)) {
            const n = try b.bigNum(ty);
            return b.set(i, &.{try b.bigShift(if (left) .shl else if (n.signed) .sar else .shr, ty, n, try b.get1(d.lhs), try b.amount(d.rhs))});
        }
        const t = try b.laneTy(ty);
        if (t.isVec()) {
            const signed = b.num(ty.childType(b.cg.pt.zcu)).signed;
            return b.setLanes(i, ty, try b.shiftLanes(if (left) .shl else if (signed) .sar else .shr, t, try b.lanes(d.lhs), d.rhs));
        }
        const st = try b.one(b.cg.typeOf(d.rhs));
        if (st.isVec()) return no("vector shift");
        const n = b.num(ty);
        const y = try b.resize(try b.get1(d.rhs), st, false, t);
        const r = try b.bin(if (left) .shl else if (n.signed) .sar else .shr, t, try b.get1(d.lhs), y);
        try b.set(i, &.{if (left) try b.wrap(r, t, n) else r});
    }

    // Vectors lane by lane. A vector of `bool` lies in memory like every other value without a type
    // here, and besides may be known as a mask: that is what comparisons give, and choices take.

    fn boolLanes(b: *Build, ty: Type) bool {
        return ty.zigTypeTag(b.cg.pt.zcu) == .vector and b.ofBits(ty);
    }
    fn maskOf(b: *Build, ref: Air.Inst.Ref) ?Mask {
        if (b.masks.len == 0) return null;
        const m = b.masks[@backingInt(ref.toIndex() orelse return null)];
        return if (m.v == none) null else m;
    }
    /// The number that has the bits of a vector of `bool`.
    fn bitsTy(b: *Build, ty: Type) Error!Ty {
        const t = switch (b.tySize(ty)) {
            1, 2, 4, 8 => |n| Ty.int(@intCast(n)),
            else => return no("a large vector of bool"),
        };
        return if (t.size() > b.ptr.size()) no("a large vector of bool") else t;
    }
    /// Instruction `i` gives mask `m`. Its bits go to memory too, which costs nothing when nobody
    /// reads them there.
    fn setMask(b: *Build, i: Air.Inst.Index, ty: Type, m: Mask) Error!void {
        const t = try b.bitsTy(ty);
        // The mask of a short vector has more lanes than that.
        const n = ty.vectorLen(b.cg.pt.zcu);
        if (n > t.bits() or n > m.ty.lanes()) return no("vector comparison");
        var x = try b.conv(.bits, .i32, m.ty, m.v);
        if (n != m.ty.lanes()) x = try b.imm(.@"and", .i32, x, ones(n));
        if (m.not) x = try b.imm(.xor, .i32, x, ones(n));
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        try b.store(t, p, 0, try b.resize(x, .i32, false, t));
        try b.set(i, &.{p});
        b.masks[@backingInt(i)] = m;
    }
    /// `x` in every lane of `t`.
    fn spread(b: *Build, t: Ty, x: V) Error!V {
        const e = t.elem();
        if (e.size() >= 4 or b.cg.can.small) return b.add(.{ .op = .splat, .ty = t, .from = e, .a = x });
        // Several of them side by side are a number of 32 bits.
        const w = try b.imm(.mul, .i32, try b.resize(x, e, false, .i32), if (e == .i8) 0x01010101 else 0x00010001);
        const wide_ = Ty.vec(.i32, t.size());
        return b.conv(.bitcast, t, wide_, try b.add(.{ .op = .splat, .ty = wide_, .from = .i32, .a = w }));
    }
    fn spreadCon(b: *Build, t: Ty, x: i64) Error!V {
        return b.spread(t, try b.con(t.elem(), x));
    }
    /// `t` with integers as lanes.
    fn asInts(t: Ty) Ty {
        return Ty.vec(Ty.int(t.elem().size()), t.size());
    }
    fn recast(b: *Build, t: Ty, from: Ty, x: V) Error!V {
        return if (t == from) x else b.conv(.bitcast, t, from, x);
    }
    fn ask(b: *Build, cc: ir.Cc, t: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = .mask, .ty = t, .cc = cc, .a = x, .b = y });
    }
    /// Where `x op y` holds.
    fn askLanes(b: *Build, op: std.math.CompareOperator, t: Ty, signed: bool, x: V, y: V) Error!Mask {
        if (!b.cg.can.masks) return no("vector comparison");
        if (t.isFloat()) return switch (op) {
            .eq => .{ .v = try b.ask(.eq, t, x, y), .ty = t },
            .neq => .{ .v = try b.ask(.eq, t, x, y), .ty = t, .not = true },
            .lt => .{ .v = try b.ask(.ult, t, x, y), .ty = t },
            .lte => .{ .v = try b.ask(.ule, t, x, y), .ty = t },
            .gt => .{ .v = try b.ask(.ult, t, y, x), .ty = t },
            .gte => .{ .v = try b.ask(.ule, t, y, x), .ty = t },
        };
        const e = t.elem();
        if (op == .eq or op == .neq) {
            if (e == .i64 and !b.cg.can.eq64) return no("vector comparison");
            return .{ .v = try b.ask(.eq, t, x, y), .ty = t, .not = op == .neq };
        }
        if (e == .i64 and !b.cg.can.cmp64) return no("vector comparison");
        const swap = op == .lt or op == .gte;
        var p = if (swap) y else x;
        var q = if (swap) x else y;
        const not = op == .lte or op == .gte;
        // Now it is p > q, or not.
        if (!signed) {
            if (e == .i8 or (e != .i64 and b.cg.can.ends)) {
                // p <= q: q is the greater one.
                return .{ .v = try b.ask(.eq, t, try b.bin(.umax, t, p, q), q), .ty = t, .not = !not };
            }
            const top = try b.spreadCon(t, @bitCast(@as(u64, 1) << @intCast(e.bits() - 1)));
            p = try b.bin(.xor, t, p, top);
            q = try b.bin(.xor, t, q, top);
        }
        return .{ .v = try b.ask(.sgt, t, p, q), .ty = t, .not = not };
    }
    fn choose(b: *Build, m: Mask, t: Ty, x: V, y: V) Error!V {
        return b.add(.{ .op = .blend, .ty = t, .a = m.v, .b = if (m.not) y else x, .c = if (m.not) x else y });
    }
    fn compareLanes(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_pl;
        const e = b.cg.air.extraData(Air.VectorCmp, d.payload).data;
        const op = e.compareOperator();
        const ty = b.cg.typeOf(e.lhs);
        if (b.boolLanes(ty)) {
            if (op != .eq and op != .neq) return no("vector comparison");
            return b.joinLanes(i, .xor, op == .eq, e.lhs, e.rhs);
        }
        const t = try b.laneTy(ty);
        if (!t.isVec()) return no("vector comparison");
        const signed = !t.isFloat() and b.num(ty.childType(b.cg.pt.zcu)).signed;
        try b.setMask(i, d.ty, try b.askLanes(op, t, signed, try b.lanes(e.lhs), try b.lanes(e.rhs)));
    }
    /// `op`, which is one of bits, on vectors of `bool`; `not`: and then the opposite.
    fn joinLanes(b: *Build, i: Air.Inst.Index, op: ir.Op, not: bool, lhs: Air.Inst.Ref, rhs: Air.Inst.Ref) Error!void {
        const ty = b.cg.typeOf(lhs);
        if (op != .@"and" and op != .@"or" and op != .xor) return no("vector of bool");
        if (b.maskOf(lhs)) |p| if (b.maskOf(rhs)) |q| if (p.ty.size() == q.ty.size() and p.ty.lanes() == q.ty.lanes()) {
            const t = asInts(p.ty);
            var x = try b.recast(t, p.ty, p.v);
            const y = try b.recast(t, q.ty, q.v);
            // Without the "not"s: of an exclusive or they cancel or stay, and De Morgan for the others.
            if (op == .xor) return b.setMask(i, ty, .{ .v = try b.bin(.xor, t, x, y), .ty = t, .not = (p.not != q.not) != not });
            var z = y;
            if (p.not != q.not) {
                const u = Ty.vec(.i32, t.size());
                const all = try b.recast(t, u, try b.ask(.eq, u, try b.recast(u, t, x), try b.recast(u, t, x)));
                if (p.not) x = try b.bin(.xor, t, x, all) else z = try b.bin(.xor, t, y, all);
            }
            const both = p.not and q.not;
            const o: ir.Op = if (!both) op else if (op == .@"and") .@"or" else .@"and";
            return b.setMask(i, ty, .{ .v = try b.bin(o, t, x, z), .ty = t, .not = both != not });
        };
        const t = try b.bitsTy(ty);
        var x = try b.bin(op, t, try b.load(t, try b.get1(lhs), 0), try b.load(t, try b.get1(rhs), 0));
        if (not) x = try b.imm(.xor, t, x, ones(@intCast(ty.vectorLen(b.cg.pt.zcu))));
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        try b.store(t, p, 0, x);
        try b.set(i, &.{p});
    }
    fn notLanes(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref) Error!void {
        const ty = b.cg.typeOf(ref);
        if (b.maskOf(ref)) |m| return b.setMask(i, ty, .{ .v = m.v, .ty = m.ty, .not = !m.not });
        const t = try b.bitsTy(ty);
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        try b.store(t, p, 0, try b.imm(.xor, t, try b.load(t, try b.get1(ref), 0), ones(@intCast(ty.vectorLen(b.cg.pt.zcu)))));
        try b.set(i, &.{p});
    }
    /// Whether any lane says true, or all of them, or an odd number.
    fn reduceBools(b: *Build, ref: Air.Inst.Ref, how: std.lang.ReduceOp) Error!V {
        const ty = b.cg.typeOf(ref);
        const n: u32 = @intCast(ty.vectorLen(b.cg.pt.zcu));
        if (how != .And and how != .Or and how != .Xor) return no("reduction");
        if (how != .Xor) if (b.maskOf(ref)) |m| {
            // All say "not": none says "yes".
            const every = (how == .And) != m.not;
            const near = b.cg.arch == .aarch64;
            const t: Ty = if (near) .i64 else .i32;
            var x = try b.add(.{ .op = .bits, .ty = t, .from = m.ty, .a = m.v, .imm = @intFromBool(near) });
            const all = ones(if (near) n * (64 / m.ty.lanes()) else n);
            if (n != m.ty.lanes()) x = try b.imm(.@"and", t, x, all);
            return b.cmp(if (every != m.not) .eq else .ne, t, x, try b.con(t, if (!every) 0 else all));
        };
        const t = try b.bitsTy(ty);
        var x = try b.load(t, try b.get1(ref), 0);
        if (n < t.bits()) x = try b.imm(.@"and", t, x, ones(n));
        if (how == .Or) return b.cmp(.ne, t, x, try b.con(t, 0));
        if (how == .And) return b.cmp(.eq, t, x, try b.con(t, ones(n)));
        const w: Ty = if (t.size() < 4) .i32 else t;
        x = try b.resize(x, t, false, w);
        var k = w.bits() / 2;
        while (k != 0) : (k /= 2) x = try b.bin(.xor, w, x, try b.imm(.shr, w, x, k));
        return b.resize(try b.imm(.@"and", w, x, 1), w, false, .i8);
    }
    /// The greater of each pair of lanes, or the smaller.
    fn endsOfLanes(b: *Build, max: bool, t: Ty, signed: bool, x: V, y: V) Error!V {
        if (!b.cg.can.masks) return no("vector minimum");
        if (t.isFloat()) {
            // The machine's gives y when either is NaN; the other operand is wanted.
            const r = try b.bin(if (max) .fmax else .fmin, t, x, y);
            return b.choose(.{ .v = try b.ask(.eq, t, y, y), .ty = t }, t, r, x);
        }
        const e = t.elem();
        if (e != .i64 and (b.cg.can.ends or (e == .i8 and !signed) or (e == .i16 and signed)))
            return b.bin(if (max) (if (signed) .smax else .umax) else if (signed) .smin else .umin, t, x, y);
        return b.choose(try b.askLanes(if (max) .gt else .lt, t, signed, x, y), t, x, y);
    }
    /// The number that every lane of `ref` is shifted by.
    fn sameAmount(b: *Build, ref: Air.Inst.Ref) Error!?u32 {
        const pt = b.cg.pt;
        const ty = b.cg.typeOf(ref);
        if (ty.zigTypeTag(pt.zcu) != .vector) return if (b.f.constOf(try b.get1(ref))) |k| @intCast(k) else null;
        const val: Value = .fromInterned(ref.toInterned() orelse return null);
        if (val.isUndef(pt.zcu)) return null;
        var r: ?u32 = null;
        for (0..ty.vectorLen(pt.zcu)) |k| {
            const x = try val.elemValue(pt, k);
            if (x.isUndef(pt.zcu)) continue;
            const y: u32 = @intCast(x.toUnsignedInt(pt.zcu));
            if (r != null and r.? != y) return null;
            r = y;
        }
        return r;
    }
    fn shiftLanes(b: *Build, op: ir.Op, t: Ty, x: V, by: Air.Inst.Ref) Error!V {
        const k = try b.sameAmount(by) orelse return no("vector shift");
        const e = t.elem();
        if (!b.cg.can.masks or k >= e.bits()) return no("vector shift");
        if (k == 0) return x;
        const arm = b.cg.arch == .aarch64;
        if (arm or (e != .i8 and !(e == .i64 and op == .sar))) return b.add(.{ .op = op, .ty = t, .a = x, .imm = k });
        if (e == .i64) return no("vector shift");
        // Bytes two by two, without what comes from the neighbour.
        const w = Ty.vec(.i16, t.size());
        const moved = try b.recast(t, w, try b.add(.{ .op = if (op == .shl) .shl else .shr, .ty = w, .a = try b.recast(w, t, x), .imm = k }));
        const r = try b.bin(.@"and", t, moved, try b.spreadCon(t, if (op == .shl) @as(i64, 0xff) << @intCast(k) else @as(i64, 0xff) >> @intCast(k)));
        if (op != .sar) return r;
        const sign = try b.spreadCon(t, @as(i64, 0x80) >> @intCast(k));
        return b.bin(.sub, t, try b.bin(.xor, t, r, sign), sign);
    }
    fn flipLanes(b: *Build, t: Ty, x: V) Error!V {
        if (!b.cg.can.masks) return no("vector not");
        const u = Ty.vec(.i32, t.size());
        return b.bin(.xor, t, x, try b.recast(t, u, try b.ask(.eq, u, try b.recast(u, t, x), try b.recast(u, t, x))));
    }
    /// -x, or without its sign.
    fn signLanes(b: *Build, t: Ty, x: V, away: bool) Error!V {
        if (!b.cg.can.masks) return no("the sign of a vector");
        if (!t.isFloat()) {
            const y = try b.bin(.sub, t, try b.con(t, 0), x);
            return if (away) b.endsOfLanes(true, t, true, x, y) else y;
        }
        const w = asInts(t);
        const top: u64 = @as(u64, 1) << @intCast(t.elem().bits() - 1);
        const by = try b.spreadCon(w, @bitCast(if (away) top - 1 else top));
        return b.recast(t, w, try b.bin(if (away) .@"and" else .xor, w, try b.recast(w, t, x), by));
    }
    /// All lanes of `x` in one.
    /// Lane by lane, through memory: by a mask of bits there.
    fn selectEach(b: *Build, i: Air.Inst.Index, on: Air.Inst.Ref, lhs: Air.Inst.Ref, rhs: Air.Inst.Ref) Error!void {
        const ty = b.cg.typeOf(lhs);
        const zcu = b.cg.pt.zcu;
        const n: u32 = @intCast(ty.vectorLen(zcu));
        const e = Ty.int(@intCast(@min(16, ty.childType(zcu).abiSize(zcu))));
        if (!b.boolLanes(b.cg.typeOf(on)) or !b.likeArray(ty) or e == .void or e.size() > b.ptr.size() or n > 64) return no("vector select");
        const bt = try b.bitsTy(b.cg.typeOf(on));
        const mask = try b.load(bt, try b.get1(on), 0);
        const x = try b.inMemory(ty, try b.get(lhs));
        const y = try b.inMemory(ty, try b.get(rhs));
        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        for (0..n) |k| {
            const off: i64 = @intCast(k * e.size());
            const c = try b.cmp(.ne, bt, try b.imm(.@"and", bt, mask, @bitCast(@as(u64, 1) << @intCast(k))), try b.con(bt, 0));
            try b.store(e, p, off, try b.sel(e, c, try b.load(e, x, off), try b.load(e, y, off)));
        }
        const t = b.vecTy(ty) orelse return b.set(i, &.{p});
        try b.set(i, &.{try b.load(t, p, 0)});
    }
    /// The same for a vector of less than 16 bytes at `p`.
    fn reduceShort(b: *Build, ty: Type, e: Ty, p: V, how: std.lang.ReduceOp) Error!V {
        const signed = !e.isFloat() and b.num(ty.childType(b.cg.pt.zcu)).signed;
        var r: V = none;
        for (0..ty.vectorLen(b.cg.pt.zcu)) |k| {
            const y = try b.load(e, p, @intCast(k * e.size()));
            r = if (r == none) y else switch (how) {
                .Add => try b.bin(if (e.isFloat()) .fadd else .add, e, r, y),
                .Mul => try b.bin(if (e.isFloat()) .fmul else .mul, e, r, y),
                .And => try b.bin(.@"and", e, r, y),
                .Or => try b.bin(.@"or", e, r, y),
                .Xor => try b.bin(.xor, e, r, y),
                .Min, .Max => try b.larger(how == .Max, e, signed, r, y),
            };
        }
        return r;
    }
    fn reduceLanes(b: *Build, ty: Type, t: Ty, x: V, how: std.lang.ReduceOp) Error!V {
        const e = t.elem();
        const signed = !t.isFloat() and b.num(ty.childType(b.cg.pt.zcu)).signed;
        const op: ir.Op = switch (how) {
            .Add => if (t.isFloat()) .fadd else .add,
            .Mul => if (t.isFloat()) .fmul else .mul,
            .And => .@"and",
            .Or => .@"or",
            .Xor => .xor,
            .Min, .Max => .nop,
        };
        var r: V = none;
        const n = ty.vectorLen(b.cg.pt.zcu);
        if (n == t.lanes() and e.size() < 4 and (how == .And or how == .Or or how == .Xor) and b.ptr == .i64) {
            const w = Ty.vec(.i64, t.size());
            const y = try b.recast(w, t, x);
            for (0..w.lanes()) |k| {
                const z = try b.add(.{ .op = .extract, .ty = .i64, .from = w, .a = y, .imm = @intCast(k) });
                r = if (r == none) z else try b.bin(op, .i64, r, z);
            }
            var k: u32 = 32;
            while (k >= e.bits()) : (k /= 2) r = try b.bin(op, .i64, r, try b.imm(.shr, .i64, r, k));
            return b.resize(r, .i64, false, e);
        }
        const p = if (e.size() < 4) try b.inMemory(ty, &.{x}) else none;
        for (0..n) |k| {
            const y = if (p != none)
                try b.load(e, p, @intCast(k * e.size()))
            else
                try b.add(.{ .op = .extract, .ty = e, .from = t, .a = x, .imm = @intCast(k) });
            r = if (r == none) y else if (op == .nop) try b.larger(how == .Max, e, signed, r, y) else try b.bin(op, e, r, y);
        }
        return r;
    }

    fn compare(b: *Build, i: Air.Inst.Index, op: std.math.CompareOperator) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.oddFloat(ty)) return b.set(i, &.{try b.floatCompare(op, ty, try b.get(d.lhs), try b.get(d.rhs))});
        if (b.big(ty)) {
            // Whether they are the same can be said of any size.
            const n = if ((op == .eq or op == .neq) and !b.loose(ty)) b.num(ty) else try b.bigNum(ty);
            return b.set(i, &.{try b.bigCompare(op, n, try b.get1(d.lhs), try b.get1(d.rhs))});
        }
        const fl = b.flat(ty) orelse {
            if (ty.zigTypeTag(b.cg.pt.zcu) != .optional) return no("comparison");
            const c = ty.optionalChild(b.cg.pt.zcu);
            if (!b.big(c)) return no("comparison");
            // Both empty, or both full with equal contents.
            const off: i64 = @intCast(b.tySize(c));
            const p = try b.get1(d.lhs);
            const q = try b.get1(d.rhs);
            const full = try b.load(.i8, p, off);
            const same = try b.cmp(.eq, .i8, full, try b.load(.i8, q, off));
            const inside = try b.bigCompare(.eq, try b.bigNum(c), p, q);
            const r = try b.bin(.@"and", .i8, same, try b.bin(.@"or", .i8, try b.cmp(.eq, .i8, full, try b.con(.i8, 0)), inside));
            return b.set(i, &.{if (op == .eq) r else try b.imm(.xor, .i8, r, 1)});
        };
        if (fl.n == 0) return b.set(i, &.{try b.con(.i8, @intFromBool(op == .eq or op == .gte or op == .lte))});
        if (b.wide(ty)) {
            return b.set(i, &.{try b.wideTest(op, ty, try b.get(d.lhs), try b.get(d.rhs))});
        }
        const zcu = b.cg.pt.zcu;
        if (ty.zigTypeTag(zcu) == .optional and !ty.optionalReprIsPayload(zcu)) {
            // Equal: both empty, or both full with equal contents.
            const c = ty.optionalChild(zcu);
            const p = try b.get(d.lhs);
            const q = try b.get(d.rhs);
            const last = fl.n - 1;
            const same = try b.cmp(.eq, .i8, p[last], q[last]);
            const inside = if (last == 0) none else if (b.wide(c)) blk: {
                const n = b.num(c);
                break :blk try b.wideEq(.eq, try b.wrapWide(p[0..2].*, n), try b.wrapWide(q[0..2].*, n));
            } else if (b.oddFloat(c)) try b.floatCompare(.eq, c, p[0..last], q[0..last]) else blk: {
                const t = fl.ty[0];
                if (last != 1) return no("comparison");
                if (t.isFloat()) break :blk try b.add(.{ .op = .fcmp, .ty = t, .cc = .eq, .a = p[0], .b = q[0] });
                // A float that is computed with elsewhere is no integer to compare.
                if (!t.isInt() or c.isRuntimeFloat()) return no("comparison");
                const n = b.num(c);
                break :blk try b.cmp(.eq, t, try b.wrap(p[0], t, n), try b.wrap(q[0], t, n));
            };
            var r = same;
            if (inside != none) r = try b.bin(.@"and", .i8, same, try b.bin(.@"or", .i8, try b.cmp(.eq, .i8, p[last], try b.con(.i8, 0)), inside));
            return b.set(i, &.{if (op == .eq) r else try b.imm(.xor, .i8, r, 1)});
        }
        if (fl.n != 1 or fl.ty[0].isVec()) return no("comparison");
        const t = fl.ty[0];
        var x = try b.get1(d.lhs);
        var y = try b.get1(d.rhs);
        if (b.loose(ty)) {
            x = try b.wrap(x, t, b.num(ty));
            y = try b.wrap(y, t, b.num(ty));
        }
        const signed = !t.isFloat() and b.num(ty).signed;
        const cc: ir.Cc = switch (op) {
            .eq => .eq,
            .neq => .ne,
            .lt => if (signed) .slt else .ult,
            .lte => if (signed) .sle else .ule,
            .gt => if (signed) .sgt else .ugt,
            .gte => if (signed) .sge else .uge,
        };
        try b.set(i, &.{try b.add(.{ .op = if (t.isFloat()) .fcmp else .icmp, .ty = t, .cc = cc, .a = x, .b = y })});
    }

    // Integers of two registers, the low one first.

    fn pair(b: *Build, ref: Air.Inst.Ref) Error![2]V {
        return (try b.get(ref))[0..2].*;
    }
    fn wrapWide(b: *Build, x: [2]V, n: Num) Error![2]V {
        return .{ x[0], try b.wrap(x[1], .i64, .{ .bits = n.bits - 64, .signed = n.signed }) };
    }
    fn selWide(b: *Build, c: V, x: [2]V, y: [2]V) Error![2]V {
        return .{ try b.sel(.i64, c, x[0], y[0]), try b.sel(.i64, c, x[1], y[1]) };
    }
    fn wideOp(b: *Build, op: ir.Op, x: [2]V, y: [2]V) Error![2]V {
        const lo = try b.bin(op, .i64, x[0], y[0]);
        const c = switch (op) {
            .@"and", .@"or", .xor => return .{ lo, try b.bin(op, .i64, x[1], y[1]) },
            .add => try b.cmp(.ult, .i64, lo, x[0]),
            .sub => try b.cmp(.ult, .i64, x[0], y[0]),
            .mul => {
                const cross = try b.bin(.add, .i64, try b.bin(.mul, .i64, x[0], y[1]), try b.bin(.mul, .i64, x[1], y[0]));
                return .{ lo, try b.bin(.add, .i64, try b.bin(.mulhu, .i64, x[0], y[0]), cross) };
            },
            else => return no("wide operation"),
        };
        return .{ lo, try b.bin(op, .i64, try b.bin(op, .i64, x[1], y[1]), try b.resize(c, .i8, false, .i64)) };
    }
    fn negWide(b: *Build, x: [2]V) Error![2]V {
        return b.wideOp(.sub, .{ try b.con(.i64, 0), try b.con(.i64, 0) }, x);
    }
    fn negative(b: *Build, x: [2]V) Error!V {
        return b.cmp(.slt, .i64, x[1], try b.con(.i64, 0));
    }
    fn wideEq(b: *Build, cc: ir.Cc, x: [2]V, y: [2]V) Error!V {
        const d = try b.bin(.@"or", .i64, try b.bin(.xor, .i64, x[0], y[0]), try b.bin(.xor, .i64, x[1], y[1]));
        return b.cmp(cc, .i64, d, try b.con(.i64, 0));
    }
    fn wideLess(b: *Build, signed: bool, x: [2]V, y: [2]V) Error!V {
        const same = try b.cmp(.eq, .i64, x[1], y[1]);
        return b.sel(.i8, same, try b.cmp(.ult, .i64, x[0], y[0]), try b.cmp(if (signed) .slt else .ult, .i64, x[1], y[1]));
    }
    /// How far to shift a wide integer, as 64 bits.
    fn amount(b: *Build, ref: Air.Inst.Ref) Error!V {
        return b.resize(try b.get1(ref), try b.one(b.cg.typeOf(ref)), false, .i64);
    }
    fn wideShift(b: *Build, op: ir.Op, x: [2]V, n: V) Error![2]V {
        const left = op == .shl;
        const near = x[if (left) 0 else 1]; // gives bits to the other
        const far = x[if (left) 1 else 0];
        const k = try b.imm(.@"and", .i64, n, 63);
        const back = try b.imm(.xor, .i64, k, 63);
        const other: ir.Op = if (left) .shr else .shl;
        const carried = try b.bin(other, .i64, try b.imm(other, .i64, near, 1), back);
        const moved = try b.bin(.@"or", .i64, try b.bin(if (left) .shl else .shr, .i64, far, k), carried);
        const stay = try b.bin(op, .i64, near, k);
        const fill = if (op == .sar) try b.imm(.sar, .i64, near, 63) else try b.con(.i64, 0);
        const long = try b.cmp(.ne, .i64, try b.imm(.@"and", .i64, n, 64), try b.con(.i64, 0));
        const f = try b.sel(.i64, long, stay, moved);
        const e = try b.sel(.i64, long, fill, stay);
        return if (left) .{ e, f } else .{ f, e };
    }
    const WideOver = struct { r: [2]V, o: V };
    fn wideOverflow(b: *Build, op: ir.Op, ty: Type, x: [2]V, y: [2]V) Error!WideOver {
        const n = b.num(ty);
        const zero = try b.con(.i64, 0);
        if (op == .mul) {
            const nx = try b.negative(x);
            const ny = try b.negative(y);
            const p = if (n.signed) try b.selWide(nx, try b.negWide(x), x) else x;
            const q = if (n.signed) try b.selWide(ny, try b.negWide(y), y) else y;
            const lo = try b.bin(.mul, .i64, p[0], q[0]);
            const cross = try b.bin(.add, .i64, try b.bin(.mul, .i64, p[0], q[1]), try b.bin(.mul, .i64, p[1], q[0]));
            const hi = try b.bin(.add, .i64, try b.bin(.mulhu, .i64, p[0], q[0]), cross);
            // Something above bit 127: both high halves, either cross product's top, or a carry.
            var o = try b.bin(.@"and", .i8, try b.cmp(.ne, .i64, p[1], zero), try b.cmp(.ne, .i64, q[1], zero));
            o = try b.bin(.@"or", .i8, o, try b.cmp(.ne, .i64, try b.bin(.@"or", .i64, try b.bin(.mulhu, .i64, p[0], q[1]), try b.bin(.mulhu, .i64, p[1], q[0])), zero));
            o = try b.bin(.@"or", .i8, o, try b.cmp(.ult, .i64, hi, cross));
            var r: [2]V = .{ lo, hi };
            if (n.signed) {
                const neg = try b.bin(.xor, .i8, nx, ny);
                r = try b.selWide(neg, try b.negWide(r), r);
                const wrong = try b.bin(.xor, .i8, neg, try b.negative(r));
                o = try b.bin(.@"or", .i8, o, try b.bin(.@"and", .i8, wrong, try b.wideEq(.ne, r, .{ zero, zero })));
            }
            if (n.bits == 128) return .{ .r = r, .o = o };
            const w = try b.wrapWide(r, n);
            return .{ .r = w, .o = try b.bin(.@"or", .i8, o, try b.wideEq(.ne, w, r)) };
        }
        const r = try b.wideOp(op, x, y);
        if (n.bits != 128) {
            const w = try b.wrapWide(r, n);
            return .{ .r = w, .o = try b.wideEq(.ne, w, r) };
        }
        if (!n.signed) return .{ .r = r, .o = if (op == .add) try b.wideLess(false, r, x) else try b.wideLess(false, x, y) };
        const p = try b.bin(.xor, .i64, x[1], if (op == .add) r[1] else y[1]);
        const q = try b.bin(.xor, .i64, if (op == .add) y[1] else x[1], r[1]);
        return .{ .r = r, .o = try b.cmp(.slt, .i64, try b.bin(.@"and", .i64, p, q), zero) };
    }
    fn wideDivide(b: *Build, name: []const u8, x: [2]V, y: [2]V) Error![2]V {
        const cc = b.cg.target.cCallingConvention() orelse return no("calling convention of the library");
        const ty: Type = if (name[2] == 'u') .u128 else .i128;
        return (try b.library(name, cc, ty, &.{ ty, ty }, &.{ &x, &y }))[0..2].*;
    }

    // Integers of more than 128 bits, by their addresses.

    /// The common operations that take few instructions for a whole number of 64-bit pieces.
    fn bigArith(b: *Build, i: Air.Inst.Index, op: ir.Op, ty: Type, x: V, y: V) Error!void {
        const n = try b.bigNum(ty);
        if (n.bits % 64 == 0 and n.bits <= (if (op == .mul) @as(u32, 256) else 512)) {
            const k = n.bits / 64;
            var p: [8]V = undefined;
            var q: [8]V = undefined;
            var r: [8]V = undefined;
            for (p[0..k], q[0..k], 0..) |*u, *v, j| {
                u.* = try b.load(.i64, x, b.limbAt(b.tySize(ty), j));
                v.* = try b.load(.i64, y, b.limbAt(b.tySize(ty), j));
            }
            switch (op) {
                .@"and", .@"or", .xor => for (p[0..k], q[0..k], r[0..k]) |u, v, *w| {
                    w.* = try b.bin(op, .i64, u, v);
                },
                .add, .sub => {
                    var c: V = none;
                    for (p[0..k], q[0..k], r[0..k]) |u, v, *w| {
                        w.* = try b.bin(op, .i64, u, v);
                        var o = if (op == .add) try b.cmp(.ult, .i64, w.*, u) else try b.cmp(.ult, .i64, u, v);
                        if (c != none) {
                            const in = try b.resize(c, .i8, false, .i64);
                            const w2 = try b.bin(op, .i64, w.*, in);
                            const o2 = if (op == .add) try b.cmp(.ult, .i64, w2, w.*) else try b.cmp(.ult, .i64, w.*, in);
                            o = try b.bin(.@"or", .i8, o, o2);
                            w.* = w2;
                        }
                        c = o;
                    }
                },
                .mul => {
                    for (r[0..k]) |*w| w.* = try b.con(.i64, 0);
                    for (0..k) |j| {
                        var c = try b.con(.i64, 0);
                        for (0..k - j) |m| {
                            const lo = try b.bin(.mul, .i64, p[j], q[m]);
                            const s1 = try b.bin(.add, .i64, r[j + m], lo);
                            const s2 = try b.bin(.add, .i64, s1, c);
                            if (j + m + 1 < k) {
                                const c1 = try b.resize(try b.cmp(.ult, .i64, s1, lo), .i8, false, .i64);
                                const c2 = try b.resize(try b.cmp(.ult, .i64, s2, c), .i8, false, .i64);
                                c = try b.bin(.add, .i64, try b.bin(.mulhu, .i64, p[j], q[m]), try b.bin(.add, .i64, c1, c2));
                            }
                            r[j + m] = s2;
                        }
                    }
                },
                else => return no("wide operation"),
            }
            const to = try b.fresh(b.tySize(ty), b.tyAlign(ty));
            for (r[0..k], 0..) |w, j| try b.store(.i64, to, b.limbAt(b.tySize(ty), j), w);
            return b.set(i, &.{to});
        }
        try b.set(i, &.{try b.bigBin(switch (op) {
            .add => "__addei4",
            .sub => "__subei4",
            .mul => "__mulei4",
            .@"and" => "__andei4",
            .@"or" => "__orei4",
            .xor => "__xorei4",
            else => return no("wide operation"),
        }, ty, n, x, y)});
    }
    /// What the library leaves alone: the memory of the integer at `r` above its last piece of 64
    /// bits. Others read all of it, so it repeats the sign or is zero.
    fn filled(b: *Build, ty: Type, n: Num, r: V) Error!V {
        const k = (n.bits + 63) / 64;
        const all: u32 = @intCast(b.tySize(ty) / 8);
        if (k >= all) return r;
        const x = if (n.signed) try b.imm(.sar, .i64, try b.load(.i64, r, b.limbAt(b.tySize(ty), k - 1)), 63) else try b.con(.i64, 0);
        for (k..all) |j| try b.store(.i64, r, b.limbAt(b.tySize(ty), j), x);
        return r;
    }
    fn bigBin(b: *Build, name: []const u8, ty: Type, n: Num, x: V, y: V) Error!V {
        const r = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        _ = try b.limbs(name, .void, &.{ .{ .p = r }, .{ .p = x }, .{ .p = y }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) } });
        return b.filled(ty, n, r);
    }
    fn bigUn(b: *Build, name: []const u8, ty: Type, n: Num, x: V) Error!V {
        const r = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        _ = try b.limbs(name, .void, &.{ .{ .p = r }, .{ .p = x }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) } });
        return b.filled(ty, n, r);
    }
    fn bigShift(b: *Build, op: ir.Op, ty: Type, n: Num, x: V, by: V) Error!V {
        const r = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        _ = try b.limbs(if (op == .shl) "__shlei4" else if (op == .sar) "__ashrei4" else "__lshrei4", .void, &.{
            .{ .p = r }, .{ .p = x }, .{ .u32 = try b.resize(by, .i64, false, .i32) }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) },
        });
        return b.filled(ty, n, r);
    }
    fn bigCompare(b: *Build, op: std.math.CompareOperator, n: Num, x: V, y: V) Error!V {
        // Behind what the ABI size may add there.
        if ((op == .eq or op == .neq) and n.bits % 64 == 0 and n.bits <= 512 and (!b.f.big or n.bits % 128 == 0)) {
            var d: V = none;
            for (0..n.bits / 64) |j| {
                const w = try b.bin(.xor, .i64, try b.load(.i64, x, @intCast(8 * j)), try b.load(.i64, y, @intCast(8 * j)));
                d = if (d == none) w else try b.bin(.@"or", .i64, d, w);
            }
            return b.cmp(if (op == .eq) .eq else .ne, .i64, d, try b.con(.i64, 0));
        }
        if (n.bits > 4096) {
            const size = (n.bits + 7) / 8;
            // Big-endian: the integer is at the end of its place.
            const at: i64 = if (b.f.big) @as(i64, std.sig.target.intByteSize(b.cg.target, @intCast(n.bits))) - size else 0;
            const int = b.cInt();
            const r = try b.limbs("memcmp", if (int == .i16) .i16 else .i32, &.{ .{ .p = try b.plus(x, at) }, .{ .p = try b.plus(y, at) }, .{ .size = try b.con(b.ptr, size) } });
            return b.cmp(if (op == .eq) .eq else .ne, int, r[0], try b.con(int, 0));
        }
        const r = try b.limbs("__cmpei4", .u32, &.{ .{ .p = x }, .{ .p = y }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) }, .{ .n = @backingInt(op) } });
        return b.cmp(.ne, .i32, r[0], try b.con(.i32, 0));
    }
    /// Another integer as one of more than 128 bits.
    fn bigFrom(b: *Build, to: Type, from: Type, x: []const V) Error!V {
        const n = try b.bigNum(to);
        const r = try b.fresh(b.tySize(to), b.tyAlign(to));
        const head = [_]Limb{ .{ .p = r }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) } };
        if (b.big(from)) {
            const m = try b.bigNum(from);
            _ = try b.limbs("__resizeei4", .void, &(head ++ [_]Limb{ .{ .p = x[0] }, .{ .n = m.bits }, .{ .n = @intFromBool(m.signed) } }));
            return b.filled(to, n, r);
        }
        const zero = try b.con(.i64, 0);
        var lo = zero;
        var hi = zero;
        var m: Num = .{ .bits = 64, .signed = false };
        if (b.wide(from)) {
            m = b.num(from);
            lo = x[0];
            hi = x[1];
        } else if (x.len != 0) {
            const t = try b.one(from);
            if (!t.isInt()) return no("vector cast");
            m = .{ .bits = 64, .signed = b.num(from).signed };
            lo = try b.resize(x[0], t, m.signed, .i64);
        }
        _ = try b.limbs("__resize128ei4", .void, &(head ++ [_]Limb{ .{ .u64 = lo }, .{ .u64 = hi }, .{ .n = m.bits }, .{ .n = @intFromBool(m.signed) } }));
        return b.filled(to, n, r);
    }
    fn bigSwap(b: *Build, ty: Type, x: V) Error!V {
        const n = try b.bigNum(ty);
        const k = (n.bits + 63) / 64;
        const r = try b.fresh(b.tySize(ty), b.tyAlign(ty));
        const size = b.tySize(ty);
        for (0..k) |j| try b.store(.i64, r, b.limbAt(size, k - 1 - j), try b.swapBytes(.i64, try b.load(.i64, x, b.limbAt(size, j))));
        if (n.bits == 64 * k) return r;
        // What was above the integer is below it now.
        const by = try b.con(.i64, 64 * k - n.bits);
        return b.bigShift(if (n.signed) .sar else .shr, ty, .{ .bits = 64 * k, .signed = n.signed }, r, by);
    }

    // Floats the processor cannot compute with, and what it cannot compute of the others.

    /// The place of a type among the functions of one operation.
    fn floatIndex(b: *Build, ty: Type) u32 {
        return switch (ty.floatBits(b.cg.target)) {
            16 => 0,
            32 => 1,
            64 => 2,
            80 => 3,
            else => 4,
        };
    }
    /// `base`: the f16 function of the operation. Every operand has type `ty`, and so has the result.
    fn floatOp(b: *Build, base: Air.CompilerRtFunc, ty: Type, args: []const []const V) Error![]const V {
        if (!ty.isRuntimeFloat()) return no("vector operation");
        if (b.halves(ty)) half: {
            // What an f32 rounds after one step of these is the same once it is an f16.
            var x: [2]V = undefined;
            const how: union(enum) { two: ir.Op, root, round: i64 } = switch (base) {
                .__addhf3 => .{ .two = .fadd },
                .__subhf3 => .{ .two = .fsub },
                .__mulhf3 => .{ .two = .fmul },
                .__divhf3 => .{ .two = .fdiv },
                .__sqrth => if (b.cg.can.sqrt) .root else break :half,
                .__floorh => if (b.cg.can.round) .{ .round = 1 } else break :half,
                .__ceilh => if (b.cg.can.round) .{ .round = 2 } else break :half,
                .__trunch => if (b.cg.can.round) .{ .round = 3 } else break :half,
                else => break :half,
            };
            for (x[0..args.len], args) |*to, from| to.* = try b.conv(.fpext, .f32, .i16, from[0]);
            const r = switch (how) {
                .two => |op| try b.bin(op, .f32, x[0], x[1]),
                .root => try b.un(.fsqrt, .f32, x[0]),
                .round => |mode| try b.add(.{ .op = .fround, .ty = .f32, .a = x[0], .imm = mode }),
            };
            return b.keep(&.{try b.conv(.fptrunc, .i16, .f32, r)});
        }
        const types: [3]Type = @splat(ty);
        return b.runtime(rtAt(base, b.floatIndex(ty)), types[0..args.len], args);
    }
    /// An f16 that instructions make an f32 and back.
    fn halves(b: *Build, ty: Type) bool {
        return b.cg.can.half and ty.floatBits(b.cg.target) == 16;
    }
    fn rtAt(base: Air.CompilerRtFunc, k: u32) Air.CompilerRtFunc {
        return @fromBackingInt(@intCast(@backingInt(base) + k));
    }
    fn floatCompare(b: *Build, op: std.math.CompareOperator, ty: Type, x: []const V, y: []const V) Error!V {
        const target = b.cg.target;
        if (b.halves(ty)) return b.add(.{ .op = .fcmp, .ty = .f32, .cc = switch (op) {
            .eq => .eq,
            .neq => .ne,
            .lt => .ult,
            .lte => .ule,
            .gt => .ugt,
            .gte => .uge,
        }, .a = try b.conv(.fpext, .f32, .i16, x[0]), .b = try b.conv(.fpext, .f32, .i16, y[0]) });
        const k = b.floatIndex(ty);
        const zero = try b.con(.i32, 0);
        const eabi = target.cpu.arch.isArm() and target.os.tag != .windows and target.os.tag != .uefi;
        if (eabi and (k == 1 or k == 2)) {
            const r = try b.runtime(rtAt(switch (op) {
                .eq, .neq => .__aeabi_fcmpeq,
                .lt => .__aeabi_fcmplt,
                .lte => .__aeabi_fcmple,
                .gt => .__aeabi_fcmpgt,
                .gte => .__aeabi_fcmpge,
            }, k - 1), &.{ ty, ty }, &.{ x, y });
            return b.cmp(if (op == .neq) .eq else .ne, .i32, r[0], zero);
        }
        const base: Air.CompilerRtFunc, const cc: ir.Cc = switch (op) {
            .eq => .{ .__eqhf2, .eq },
            .neq => .{ .__nehf2, .ne },
            .lt => .{ .__lthf2, .slt },
            .lte => .{ .__lehf2, .sle },
            .gt => .{ .__gthf2, .sgt },
            .gte => .{ .__gehf2, .sge },
        };
        const r = try b.runtime(rtAt(base, k), &.{ ty, ty }, &.{ x, y });
        return b.cmp(cc, .i32, r[0], zero);
    }
    /// The part of a float in bits that has its sign, the last, with other bits there.
    fn onSign(b: *Build, ty: Type, x: []const V, op: ir.Op) Error![]const V {
        const t = b.flat(ty).?.ty[x.len - 1];
        const sign: i64 = @bitCast(@as(u64, 1) << @intCast(t.bits() - 1));
        const r = try b.keep(x);
        r[x.len - 1] = try b.imm(op, t, x[x.len - 1], if (op == .@"and") ~sign else sign);
        return r;
    }
    fn floatResize(b: *Build, to: Type, from: Type, x: []const V) Error![]const V {
        const target = b.cg.target;
        const m = from.floatBits(target);
        const n = to.floatBits(target);
        if (m == n) return x;
        if (b.cg.can.half and (m == 16 or n == 16) and m <= 64 and n <= 64) {
            const other: Ty = if (@max(m, n) == 64) .f64 else .f32;
            if (other == .f32 or b.cg.can.half_double) return b.keep(&.{if (m == 16) try b.conv(.fpext, other, .i16, x[0]) else try b.conv(.fptrunc, .i16, other, x[0])});
            // The other way it would be rounded twice.
            if (m == 16 and b.cg.can.double) return b.keep(&.{try b.conv(.fpext, .f64, .f32, try b.conv(.fpext, .f32, .i16, x[0]))});
        }
        const func: Air.CompilerRtFunc = switch (m) {
            16 => switch (n) {
                32 => .__extendhfsf2,
                64 => .__extendhfdf2,
                80 => .__extendhfxf2,
                else => .__extendhftf2,
            },
            32 => switch (n) {
                16 => .__truncsfhf2,
                64 => .__extendsfdf2,
                80 => .__extendsfxf2,
                else => .__extendsftf2,
            },
            64 => switch (n) {
                16 => .__truncdfhf2,
                32 => .__truncdfsf2,
                80 => .__extenddfxf2,
                else => .__extenddftf2,
            },
            80 => switch (n) {
                16 => .__truncxfhf2,
                32 => .__truncxfsf2,
                64 => .__truncxfdf2,
                else => .__extendxftf2,
            },
            else => switch (n) {
                16 => .__trunctfhf2,
                32 => .__trunctfsf2,
                64 => .__trunctfdf2,
                else => .__trunctfxf2,
            },
        };
        return b.runtime(func, &.{from}, &.{x});
    }
    /// The step of the library's conversions for an integer: of 32, 64 or 128 bits, or null in memory.
    fn conversion(b: *Build, bits: u32) ?struct { off: u32, bits: u32 } {
        const target = b.cg.target;
        if (bits <= 32) return .{ .off = 0, .bits = 32 };
        if (bits <= 64) return .{ .off = 5, .bits = 64 };
        if (bits <= 128 and !(target.cpu.arch == .x86_64 and target.os.tag == .windows)) return .{ .off = 10, .bits = 128 };
        return null;
    }
    fn libInt(b: *Build, to: Type, from: Type, x: []const V) Error![]const V {
        const n = b.num(to);
        const base = rtAt(if (n.signed) .__fixhfsi else .__fixunshfsi, b.floatIndex(from));
        if (b.conversion(n.bits)) |c| {
            const r = try b.runtime(rtAt(base, c.off), &.{from}, &.{x});
            if (c.bits == 128) return b.keep(&try b.wrapWide(r[0..2].*, n));
            return b.keep(&.{try b.resize(r[0], Ty.int(@intCast(c.bits / 8)), false, try b.one(to))});
        }
        const func = rtAt(base, 15);
        const p = try b.fresh(b.tySize(to), b.tyAlign(to));
        _ = try b.runtime(func, &.{ .ptr_usize, .usize, from }, &.{ &.{p}, &.{try b.con(b.ptr, n.bits)}, x });
        if (b.flat(to) == null) return b.keep(&.{p});
        const r = try b.read(to, p, 0, false);
        return b.keep(&try b.wrapWide(r[0..2].*, n));
    }
    fn libFloat(b: *Build, to: Type, from: Type, x: []const V) Error![]const V {
        const n = b.num(from);
        const base = rtAt(if (n.signed) .__floatsihf else .__floatunsihf, b.floatIndex(to));
        if (b.conversion(n.bits)) |c| {
            const ty: Type = switch (c.bits) {
                32 => if (n.signed) .i32 else .u32,
                64 => if (n.signed) .i64 else .u64,
                else => if (n.signed) .i128 else .u128,
            };
            const y = if (c.bits == 128) x else &[1]V{try b.resize(x[0], try b.one(from), n.signed, Ty.int(@intCast(c.bits / 8)))};
            const func = rtAt(base, c.off);
            // On 32-bit x86 these two take the integer where an f128 goes: aligned on the stack.
            if (b.cg.target.cpu.arch == .x86 and (func == .__floattitf or func == .__floatuntitf))
                return b.runtime(func, &.{.f128}, &.{try b.read(.f128, try b.inMemory(ty, y), 0, false)});
            return b.runtime(func, &.{ty}, &.{y});
        }
        return b.runtime(rtAt(base, 15), &.{ .ptr_usize, .usize }, &.{ &.{try b.inMemory(from, x)}, &.{try b.con(b.ptr, n.bits)} });
    }
    /// A function of one number.
    fn floatFn(b: *Build, i: Air.Inst.Index, base: Air.CompilerRtFunc, ref: Air.Inst.Ref) Error!void {
        try b.set(i, try b.floatOp(base, b.cg.typeOf(ref), &.{try b.get(ref)}));
    }

    // Vectors of `bool`: a bit for each.

    fn bitAt(b: *Build, ty: Type, p: V, index: Air.Inst.Ref) Error!struct { p: V, k: V } {
        const lane = try b.get1(index);
        // As `generateSymbol` writes them: big-endian the first one last.
        const x = if (b.f.big) try b.bin(.sub, b.ptr, try b.con(b.ptr, ty.vectorLen(b.cg.pt.zcu) - 1), lane) else lane;
        return .{
            .p = try b.bin(.add, b.ptr, p, try b.imm(.shr, b.ptr, x, 3)),
            .k = try b.resize(try b.imm(.@"and", b.ptr, x, 7), b.ptr, false, .i32),
        };
    }
    fn readBit(b: *Build, ty: Type, p: V, index: Air.Inst.Ref) Error!V {
        const w = try b.bitAt(ty, p, index);
        const x = try b.resize(try b.load(.i8, w.p, 0), .i8, false, .i32);
        return b.resize(try b.imm(.@"and", .i32, try b.bin(.shr, .i32, x, w.k), 1), .i32, false, .i8);
    }
    fn writeBit(b: *Build, ty: Type, p: V, index: Air.Inst.Ref, x: V) Error!void {
        const w = try b.bitAt(ty, p, index);
        const old = try b.resize(try b.load(.i8, w.p, 0), .i8, false, .i32);
        const others = try b.bin(.@"and", .i32, old, try b.un(.not, .i32, try b.bin(.shl, .i32, try b.con(.i32, 1), w.k)));
        const new = try b.bin(.@"or", .i32, others, try b.bin(.shl, .i32, try b.resize(x, .i8, false, .i32), w.k));
        try b.store(.i8, w.p, 0, try b.resize(new, .i32, false, .i8));
    }

    /// Which bit a pointer to an element of a vector of `bool` means; the pointer itself is
    /// the vector's.
    fn bitOf(b: *Build, pty: Type) Error!?u32 {
        const info = pty.ptrInfo(b.cg.pt.zcu);
        if (info.flags.vector_index == .none or info.child != .bool_type or b.cg.arch == .wasm) return null;
        if (!b.isPlain(info.flags.address_space)) return no("packed pointer");
        const k = @backingInt(info.flags.vector_index);
        // As in `bitAt`.
        return if (b.f.big) info.packed_offset.host_size - 1 - k else k;
    }
    fn loadBit(b: *Build, p: V, k: u32, vol: bool) Error!V {
        const x = try b.add(.{ .op = .load, .ty = .i8, .a = p, .imm = k / 8, .flags = .{ .@"volatile" = vol } });
        return b.resize(try b.imm(.@"and", .i32, try b.imm(.shr, .i32, try b.resize(x, .i8, false, .i32), k % 8), 1), .i32, false, .i8);
    }
    fn storeBit(b: *Build, p: V, k: u32, x: V, vol: bool) Error!void {
        const old = try b.add(.{ .op = .load, .ty = .i8, .a = p, .imm = k / 8, .flags = .{ .@"volatile" = vol } });
        const others = try b.imm(.@"and", .i32, try b.resize(old, .i8, false, .i32), 0xff & ~(@as(i64, 1) << @intCast(k % 8)));
        const new = try b.bin(.@"or", .i32, others, try b.imm(.shl, .i32, try b.resize(x, .i8, false, .i32), k % 8));
        _ = try b.add(.{ .op = .store, .ty = .i8, .a = p, .imm = k / 8, .c = try b.resize(new, .i32, false, .i8), .flags = .{ .@"volatile" = vol } });
    }

    fn prefetch(b: *Build, x: @FieldType(Air.Inst.Data, "prefetch")) Error!void {
        const how: opt.prefetch.How = .{
            .write = x.rw == .write,
            .instruction = x.cache == .instruction,
            .locality = x.locality,
        };
        const loc = ir.Loc.gp(switch (b.cg.arch) {
            .x86_64 => 7,
            .aarch64 => 0,
            // Sema has made inline assembly where the processor has an instruction.
            else => return,
        });
        // Those that cannot be asked for.
        if (how.instruction and (how.write or b.cg.arch == .x86_64)) return;
        const v = (try b.emitCall(.auto, try b.number(.{ .prefetch = how }), none, &.{try b.slicePtr(x.ptr)}, &.{loc}, 0, &.{}))[0];
        b.f.call(v).gp_clobber = 0;
        b.f.call(v).sse_clobber = 0;
    }

    // Inline assembly.

    fn assembly(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const ip = &zcu.intern_pool;
        const x = cg.air.unwrapAsm(i);
        const total = x.outputs.len + x.inputs.len;
        if (cg.arch == .wasm) return b.assemblyOfLocals(i);
        const regs = cg.registers orelse {
            // Loops that wait for an atomic variable are full of this one.
            const hint = switch (b.cg.arch) {
                .x86_64 => "pause",
                .aarch64 => "isb",
                else => return no("inline assembly"),
            };
            if (total != 0 or !std.mem.eql(u8, x.source, hint)) return no("inline assembly");
            const v = (try b.emitCall(.auto, try b.number(.pause), none, &.{}, &.{}, 0, &.{}))[0];
            b.f.call(v).gp_clobber = 0;
            b.f.call(v).sse_clobber = 0;
            return;
        };
        if (total > 32) return no("operands of inline assembly");
        const places = try b.scratch.take(Assembly.Place, 2 * total);
        var np: usize = total;
        // Outputs in two registers.
        var paired: u32 = 0;
        // Registers with a name first: the others must not get them.
        var used: Clobbers = .{ .gp = 0, .sse = 0 };
        var lost: Clobbers = .{ .gp = 0, .sse = 0 };
        const val: Value = .fromInterned(x.clobbers);
        const names = val.typeOf(zcu);
        var space: Value.BigIntSpace = undefined;
        const set_ = val.toBigInt(&space, zcu);
        for (0..names.structFieldCount(zcu)) |k| {
            const limb = @bitSizeOf(std.math.big.Limb);
            if (k / limb >= set_.limbs.len or (set_.limbs[k / limb] >> @intCast(k % limb)) & 1 == 0) continue;
            const name = names.structFieldName(k, zcu).toSlice(ip).?;
            if (regs.lose) |lose| lose(&lost, name) else markReg(&lost, regs.find(name) orelse continue);
        }
        used = lost;
        for (0..2) |inputs| {
            var it = if (inputs == 1) x.iterateInputs() else x.iterateOutputs();
            while (it.next()) |o| {
                if (inBraces(o.constraint)) |name| {
                    const loc = regs.find(name) orelse return no("register of inline assembly");
                    const oty = if (inputs == 1) cg.typeOf(o.operand) else if (o.operand == .none) cg.typeOfIndex(i) else cg.typeOf(o.operand).childType(zcu);
                    try markAll(regs, &used, loc, @intCast(@min(8, b.tySize(oty))));
                    const t = try b.one(oty);
                    if (b.inTwo(t)) markReg(&used, try besides(regs, loc));
                    if (regs.soft and t == .f64) markReg(&used, try nextReg(loc));
                }
            }
        }
        // Two outputs are results, as calls have them; the processor stores the others.
        var ret: [2]Piece = undefined;
        var ret_op: [2]Air.Inst.Ref = undefined;
        var n: usize = 0;
        var room: usize = 2;
        var it = x.iterateOutputs();
        while (it.next()) |o| if (o.operand == .none) {
            room = 1;
        };
        const Saved = struct { op: Air.Inst.Ref, ty: Ty, off: u32 };
        var saved: [32]Saved = undefined;
        var ns: u32 = 0;
        // Of the inputs, and of outputs that are also read.
        var vals: [66]V = undefined;
        var locs: [66]u32 = undefined;
        var m: usize = 0;
        it = x.iterateOutputs();
        while (it.next()) |o| {
            const c = std.mem.trimStart(u8, o.constraint, "=+&");
            if (o.constraint.len == 0 or (o.constraint[0] != '=' and o.constraint[0] != '+')) return no("constraint of inline assembly");
            if (std.mem.eql(u8, c, "m")) {
                if (!regs.memory or o.operand == .none) return no("memory operand of inline assembly");
                const loc = if (regs.pick) |pick| pick("m", b.ptr.size(), &used) orelse return no("registers for inline assembly") else try pickReg(regs, addressLetter(regs), &used);
                try b.plainPointer(cg.typeOf(o.operand));
                places[o.index] = .{ .reg = .{ .loc = loc, .ty = b.ptr, .mem = true } };
                vals[m] = try b.get1(o.operand);
                locs[m] = loc;
                try markAll(regs, &lost, loc, b.ptr.size());
                m += 1;
                continue;
            }
            const ty = if (o.operand == .none) cg.typeOfIndex(i) else cg.typeOf(o.operand).childType(zcu);
            const t = try b.one(ty);
            if (b.inTwo(t)) {
                // The first register has what comes first in memory, and there the processor puts both.
                if (!regs.saves) return no("a value of 64 bits in inline assembly");
                const first = if (inBraces(o.constraint)) |name| regs.find(name).? else try pickPair(regs, c, &used);
                const two = [2]u32{ first, try besides(regs, first) };
                if (o.operand != .none) try b.plainPointer(cg.typeOf(o.operand)) else if (o.constraint[0] == '+') return no("constraint of inline assembly");
                for (two, 0..) |loc, k| {
                    const place = if (k == 0) &places[o.index] else &places[np];
                    place.* = .{ .reg = .{ .loc = loc, .ty = .i32, .save = ns * 32 + 4 * @as(u32, @intCast(k)) } };
                    markReg(&lost, loc);
                    if (o.constraint[0] != '+') continue;
                    vals[m] = try b.load(.i32, try b.get1(o.operand), @intCast(4 * k));
                    locs[m] = loc;
                    m += 1;
                }
                np += 1;
                paired |= @as(u32, 1) << @intCast(o.index);
                saved[ns] = .{ .op = o.operand, .ty = t, .off = ns * 32 };
                ns += 1;
                continue;
            }
            const loc = if (inBraces(o.constraint)) |name| regs.find(name).? else if (regs.pick) |pick| pick(c, t.size(), &used) orelse return no("registers for inline assembly") else if (regs.soft and t == .f64) try pickPair(regs, c, &used) else try pickReg(regs, if (t == .i8 and (std.mem.eql(u8, c, "r") or std.mem.eql(u8, c, "rm"))) "q" else c, &used);
            if (isSseLoc(loc) != (t.isSse() and !regs.soft)) return no("register of inline assembly");
            places[o.index] = .{ .reg = .{ .loc = loc, .ty = t } };
            try markAll(regs, &lost, loc, t.size());
            if (regs.soft and t == .f64) markReg(&lost, try nextReg(loc));
            if (o.constraint[0] == '+') {
                if (o.operand == .none) return no("constraint of inline assembly");
                vals[m] = try b.load(t, try b.get1(o.operand), 0);
                locs[m] = loc;
                m += 1;
            }
            if (o.operand == .none or n < room) {
                if (o.operand != .none) try b.plainPointer(cg.typeOf(o.operand));
                ret[n] = .{ .loc = loc, .off = 0, .ty = t };
                ret_op[n] = o.operand;
                n += 1;
                if (o.operand == .none) room = 2;
                continue;
            }
            if (!regs.saves) return no("more than two outputs of inline assembly");
            try b.plainPointer(cg.typeOf(o.operand));
            saved[ns] = .{ .op = o.operand, .ty = t, .off = ns * 32 };
            places[o.index].reg.save = ns * 32;
            ns += 1;
        }
        var stack: u32 = 0;
        it = x.iterateInputs();
        while (it.next()) |o| {
            const place = &places[x.outputs.len + o.index];
            const c = o.constraint;
            // One register's worth may lie on the stack instead of taking a register for its address.
            const own = regs.stack and if (b.flat(cg.typeOf(o.operand))) |x_| x_.n == 1 and x_.ty[0] != .i64 else false;
            if (std.mem.eql(u8, c, "m") and !own) {
                if (!regs.memory) return no("memory operand of inline assembly");
                const loc = if (regs.pick) |pick| pick("m", b.ptr.size(), &used) orelse return no("registers for inline assembly") else try pickReg(regs, addressLetter(regs), &used);
                place.* = .{ .reg = .{ .loc = loc, .ty = b.ptr, .mem = true } };
                vals[m] = try b.inMemory(cg.typeOf(o.operand), try b.get(o.operand));
                locs[m] = loc;
                try markAll(regs, &lost, loc, b.ptr.size());
                m += 1;
                continue;
            }
            const v = try b.get1(o.operand);
            const t = b.f.typeOf(v);
            const known = b.f.insts[v];
            if (inBraces(c) == null and c.len != 0) switch (c[0]) {
                // The letters of processors for their constants too; the assembler knows which ones fit.
                'i', 'n', 's', 'S', 'X', 'I', 'J', 'K', 'L', 'M', 'N', 'O' => {
                    if (known.op == .iconst) {
                        place.* = .{ .imm = known.imm };
                        continue;
                    }
                    if (known.op == .sym) {
                        place.* = .{ .sym = .{ .id = known.aux, .off = known.imm } };
                        continue;
                    }
                    if (c[0] != 'X') return no("constant operand of inline assembly");
                },
                else => {},
            };
            if (b.inTwo(t)) {
                const first = if (inBraces(c)) |name|
                    regs.find(name).?
                else if (std.fmt.parseInt(u5, c, 10) catch null) |k| blk: {
                    if ((paired >> k) & 1 == 0) return no("constraint of inline assembly");
                    break :blk places[k].reg.loc;
                } else pickPair(regs, c, &used) catch |e| {
                    if (!orMemory(c) or !regs.memory) return e;
                    // Any place will do.
                    const loc = try pickReg(regs, addressLetter(regs), &used);
                    place.* = .{ .reg = .{ .loc = loc, .ty = b.ptr, .mem = true } };
                    vals[m] = try b.inMemory(cg.typeOf(o.operand), try b.get(o.operand));
                    locs[m] = loc;
                    markReg(&lost, loc);
                    m += 1;
                    continue;
                };
                const two = [2]u32{ first, try besides(regs, first) };
                for (two, 0..) |loc, k| {
                    const upper = (k == 1) != b.f.big;
                    vals[m] = try b.resize(if (upper) try b.imm(.shr, .i64, v, 32) else v, .i64, false, .i32);
                    locs[m] = loc;
                    markReg(&lost, loc);
                    m += 1;
                }
                place.* = .{ .reg = .{ .loc = two[0], .ty = .i32 } };
                places[np] = .{ .reg = .{ .loc = two[1], .ty = .i32 } };
                np += 1;
                continue;
            }
            const loc = if (inBraces(c)) |name|
                regs.find(name).?
            else if (std.fmt.parseInt(usize, c, 10) catch null) |k| blk: {
                if (k >= x.outputs.len or (k < 32 and (paired >> @intCast(k)) & 1 != 0)) return no("constraint of inline assembly");
                if (places[k].reg.mem) return no("constraint of inline assembly");
                break :blk places[k].reg.loc;
            } else if (regs.stack and (std.mem.eql(u8, c, "m") or std.mem.eql(u8, c, "rm") or std.mem.eql(u8, c, "g"))) blk: {
                // A register, unless memory is asked for or none is left.
                if (c[0] != 'm') if (pickReg(regs, if (t == .i8) "q" else if (t.isSse()) "x" else "r", &used) catch null) |free| break :blk free;
                stack = std.mem.alignForward(u32, stack, @min(t.size(), 16));
                defer stack += std.mem.alignForward(u32, t.size(), 4);
                break :blk ir.Loc.stack(stack);
            } else if (regs.pick) |pick| pick(c, t.size(), &used) orelse return no("registers for inline assembly") else if (regs.soft and t == .f64) try pickPair(regs, c, &used) else try pickReg(regs, if (t.isSse() and !regs.soft and orMemory(c)) "f" else if (std.mem.eql(u8, c, "X") or std.mem.eql(u8, c, "r")) (if (t == .i8) "q" else "r") else c, &used);
            const on_stack = @as(ir.Loc, @bitCast(loc)).kind == .stack;
            if (!on_stack and isSseLoc(loc) != (t.isSse() and !regs.soft)) return no("register of inline assembly");
            place.* = .{ .reg = .{ .loc = loc, .ty = t } };
            vals[m] = v;
            locs[m] = loc;
            // The function's prologue saves what a call changes: this writes the register too.
            if (!on_stack) try markAll(regs, &lost, loc, t.size());
            if (regs.soft and t == .f64) markReg(&lost, try nextReg(loc));
            m += 1;
        }
        const a = &(try b.scratch.take(Assembly, 1))[0];
        a.* = .{ .inst = i, .places = places[0..np] };
        var room_at: V = none;
        if (ns != 0) {
            room_at = try b.slotAddr(try b.slotFor(ns * 32, .@"16"));
            a.save_at = try pickReg(regs, addressLetter(regs), &used);
            vals[m] = room_at;
            locs[m] = a.save_at;
            markReg(&lost, a.save_at);
            m += 1;
        }
        const id = try b.number(.{ .assembly = a });
        const r = try b.emitCall(.auto, id, none, vals[0..m], locs[0..m], stack, ret[0..n]);
        const c = b.f.call(r[0]);
        c.gp_clobber = lost.gp;
        c.sse_clobber = lost.sse;
        try b.set(i, &.{});
        for (r[0..n], ret_op[0..n], ret[0..n]) |v, op, p| {
            if (op == .none) try b.set(i, &.{v}) else try b.store(p.ty, try b.get1(op), 0, v);
        }
        for (saved[0..ns]) |s| {
            const v = try b.load(s.ty, room_at, s.off);
            if (s.op == .none) try b.set(i, &.{v}) else try b.store(s.ty, try b.get1(s.op), 0, v);
        }
    }
    /// WebAssembly has no registers: what the text names are variables. They are arguments and
    /// the result of the "call", in order.
    fn assemblyOfLocals(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const x = cg.air.unwrapAsm(i);
        if (x.outputs.len > 1 or x.inputs.len > 32) return no("operands of inline assembly");
        const places = try b.scratch.take(Assembly.Place, x.outputs.len + x.inputs.len);
        var ret: [1]Piece = undefined;
        var it = x.iterateOutputs();
        while (it.next()) |o| {
            if (o.operand != .none or !std.mem.eql(u8, o.constraint, "=r")) return no("constraint of inline assembly");
            ret[0] = .{ .loc = ir.Loc.gp(0), .off = 0, .ty = try b.one(cg.typeOfIndex(i)) };
            places[o.index] = .{ .reg = .{ .loc = ret[0].loc, .ty = ret[0].ty } };
        }
        var vals: [32]V = undefined;
        var locs: [32]u32 = undefined;
        it = x.iterateInputs();
        while (it.next()) |o| {
            if (!std.mem.eql(u8, o.constraint, "r")) return no("constraint of inline assembly");
            var v = try b.get1(o.operand);
            const t = b.f.typeOf(v);
            if (t == .i8 or t == .i16) v = try b.resize(v, t, b.num(cg.typeOf(o.operand)).signed, .i32);
            vals[o.index] = v;
            locs[o.index] = ir.Loc.gp(o.index);
            places[x.outputs.len + o.index] = .{ .reg = .{ .loc = locs[o.index], .ty = b.f.typeOf(v) } };
        }
        const a = &(try b.scratch.take(Assembly, 1))[0];
        a.* = .{ .inst = i, .places = places };
        const r = try b.emitCall(.auto, try b.number(.{ .assembly = a }), none, vals[0..x.inputs.len], locs[0..x.inputs.len], 0, ret[0..x.outputs.len]);
        try b.set(i, if (x.outputs.len == 0) &.{} else &.{r[0]});
    }
    fn isSseLoc(loc: u32) bool {
        return @as(ir.Loc, @bitCast(loc)).kind == .sse;
    }
    fn markReg(x: *Clobbers, loc: u32) void {
        const l: ir.Loc = @bitCast(loc);
        const m = @as(u32, 1) << @intCast(l.n);
        if (l.kind == .sse) x.sse |= m else x.gp |= m;
    }
    /// `loc` for a value of so many bytes.
    fn markAll(regs: *const AsmRegisters, x: *Clobbers, loc: u32, bytes: u32) Error!void {
        if (regs.pick == null) return markReg(x, loc);
        const l: ir.Loc = @bitCast(loc);
        if (l.n + bytes > 32) return no("register of inline assembly");
        for (0..bytes) |k| markReg(x, ir.Loc.gp(@intCast(l.n + k)));
    }
    /// The register a constraint names.
    fn inBraces(c0: []const u8) ?[]const u8 {
        const c = std.mem.trimStart(u8, c0, "=+&");
        if (c.len < 3 or c[0] != '{' or c[c.len - 1] != '}') return null;
        return c[1 .. c.len - 1];
    }
    /// "rm" and the like: any place will do, so a float takes a register for floats.
    fn orMemory(c: []const u8) bool {
        for ([_][]const u8{ "rm", "mr", "r,m", "m,r", "g" }) |x| if (std.mem.eql(u8, c, x)) return true;
        return false;
    }
    /// Whether a value takes two registers of 32 bits. Addresses of 32 bits alone do not say it.
    fn inTwo(b: *const Build, t: Ty) bool {
        return t == .i64 and b.ptr == .i32 and b.cg.arch != .x86_64 and b.cg.arch != .aarch64;
    }
    /// The register behind one that has the first half of a value.
    fn besides(regs: *const AsmRegisters, loc: u32) Error!u32 {
        const l: ir.Loc = @bitCast(loc);
        if (l.kind == .gp and l.n < 31) {
            const next: u8 = @intCast(l.n + 1);
            if (std.mem.findScalar(u8, regs.gp, next) != null) return ir.Loc.gp(next);
        }
        return no("two registers of inline assembly from there on");
    }
    /// Two general registers for a value of 64 bits; the lower one is the result.
    fn pickPair(regs: *const AsmRegisters, c: []const u8, used: *Clobbers) Error!u32 {
        const letter = c.len == 1 and std.mem.findScalar(u8, regs.general, c[0]) != null;
        if (!letter and !orMemory(c) and !std.mem.eql(u8, c, "r") and !std.mem.eql(u8, c, "X")) return no("constraint of inline assembly");
        for (regs.gp) |k| {
            if (k % 2 != 0 or std.mem.indexOfScalar(u8, regs.gp, k + 1) == null) continue;
            const m = @as(u32, 3) << @intCast(k);
            if (used.gp & m != 0) continue;
            used.gp |= m;
            return ir.Loc.gp(k);
        }
        return no("registers for inline assembly");
    }
    fn nextReg(loc: u32) Error!u32 {
        const l: ir.Loc = @bitCast(loc);
        if (l.kind != .gp or l.n % 2 != 0) return no("register of inline assembly");
        return ir.Loc.gp(l.n + 1);
    }
    /// For a register that holds an address.
    fn addressLetter(regs: *const AsmRegisters) []const u8 {
        return if (regs.addresses.len != 0) "a" else "r";
    }
    fn pickReg(regs: *const AsmRegisters, c: []const u8, used: *Clobbers) Error!u32 {
        for ([_][]const u8{ "rm", "mr", "r,m", "m,r" }) |either_| if (std.mem.eql(u8, c, either_)) return pickReg(regs, "r", used);
        if (c.len != 1) return no("constraint of inline assembly");
        const address = c[0] == 'a' and regs.addresses.len != 0;
        const float = if (address) false else switch (c[0]) {
            'r', 'q', 'g' => false,
            'f', 'w', 'x' => true,
            else => |letter| if (std.mem.findScalar(u8, regs.general, letter) != null) false else return no("constraint of inline assembly"),
        };
        for (if (address) regs.addresses else if (float) regs.sse else regs.gp) |k| {
            const m = @as(u32, 1) << @intCast(k);
            if ((if (float) used.sse else used.gp) & m != 0) continue;
            if (c[0] == 'q' and regs.bytes & m == 0) continue;
            const loc = if (float) ir.Loc.sse(k) else ir.Loc.gp(k);
            markReg(used, loc);
            return loc;
        }
        return no("registers for inline assembly");
    }

    // What other threads see.

    fn fence(b: *Build, hard: bool) Error!void {
        _ = try b.add(.{ .op = .fence, .imm = @intFromBool(hard) });
    }
    /// The integer that stands for `ty` in one step of memory.
    fn atom(b: *Build, ty: Type) Error!Ty {
        const t = try b.one(ty);
        if (t.isVec()) return no("wide atomic");
        return Ty.int(t.size());
    }
    fn rebit(b: *Build, x: V, from: Ty, to: Ty) Error!V {
        return if (from == to) x else b.conv(.bitcast, to, from, x);
    }
    /// Whether it takes 16 bytes, which no operation of the IR changes at once.
    fn atomWide(b: *Build, ty: Type) Error!bool {
        if (!b.wide(ty)) return false;
        if (b.cg.arch != .x86_64 and b.cg.arch != .wasm and b.ptr != .i64) return no("wide atomic");
        return true;
    }
    /// compiler_rt's functions for 16 bytes, on processors without an instruction in use here:
    /// the older backends call the same, so both see one lock.
    fn atomLibrary(b: *Build, name: []const u8, ret: Type, types: []const Type, args: []const []const V) Error![]const V {
        const cc = b.cg.target.cCallingConvention() orelse return no("calling convention of the library");
        return b.library(name, cc, ret, types, args);
    }
    /// The instruction `x`, which others see as one step, or what the library has for it.
    fn step1(b: *Build, x: ir.Inst) Error!V {
        const n = x.ty.size();
        // Larger ones go to the library anyway: `ir.Halves`.
        if (!b.cg.can.locks or n > b.ptr.size()) return b.add(x);
        const ty: Type = switch (n) {
            1 => .u8,
            2 => .u16,
            else => .u32,
        };
        const p = [1]V{x.a};
        const v = [1]V{x.c};
        const order = [1]V{try b.con(.i32, strongest)};
        switch (x.op) {
            .store => {
                _ = try b.atomLibrary(sized("__atomic_store_", n), .void, &.{ .ptr_usize, ty, .i32 }, &.{ &p, &v, &order });
                return none;
            },
            .swap => return (try b.atomLibrary(sized("__atomic_exchange_", n), ty, &.{ .ptr_usize, ty, .i32 }, &.{ &p, &v, &order }))[0],
            .fetchadd => return (try b.atomLibrary(sized("__atomic_fetch_add_", n), ty, &.{ .ptr_usize, ty, .i32 }, &.{ &p, &v, &order }))[0],
            .cas => {
                const at = [1]V{try b.slotAddr(try b.slotFor(n, .@"8"))};
                try b.store(x.ty, at[0], 0, x.c);
                const new = [1]V{x.b};
                _ = try b.atomLibrary(sized("__atomic_compare_exchange_", n), .i32, &.{ .ptr_usize, .ptr_usize, ty, .i32, .i32 }, &.{ &p, &at, &new, &order, &order });
                // What was expected, or what was there instead.
                return b.load(x.ty, at[0], 0);
            },
            else => return no("atomic operation"),
        }
    }
    fn sized(comptime what: []const u8, n: u32) []const u8 {
        return switch (n) {
            1 => what ++ "1",
            2 => what ++ "2",
            else => what ++ "4",
        };
    }
    /// The number the library has for `seq_cst`.
    const strongest = 5;
    /// What was at `p`; it is `new` now if that was `want`.
    fn cas16(b: *Build, p: V, want: [2]V, new: [2]V, orders: [2]std.lang.AtomicOrder) Error![2]V {
        if (b.watched) return (try b.atomWatched(.compare_exchange_val, 16, p, &.{ &want, &new }, &orders))[0..2].*;
        if (b.cg.arch == .x86_64) {
            // rdi; rdx:rax; rcx:rbx.
            const r = try b.emitCall(.auto, try b.number(.cas16), none, &.{ p, want[0], want[1], new[0], new[1] }, &.{
                ir.Loc.gp(7), ir.Loc.gp(0), ir.Loc.gp(2), ir.Loc.gp(3), ir.Loc.gp(1),
            }, 0, &.{ .{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i64 }, .{ .loc = ir.Loc.gp(2), .off = 8, .ty = .i64 } });
            const c = b.f.call(r[0]);
            // rbx is written, too, so that the function saves it.
            c.gp_clobber = (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 7);
            c.sse_clobber = 0;
            return r[0..2].*;
        }
        const at = try b.slotAddr(try b.slotFor(16, .@"16"));
        for (want, 0..) |w, k| try b.store(.i64, at, b.halfAt(k), w);
        const order = try b.con(.i32, strongest);
        _ = try b.atomLibrary("__atomic_compare_exchange_16", .i32, &.{ .ptr_usize, .ptr_usize, .u128, .i32, .i32 }, &.{ &.{p}, &.{at}, &new, &.{order}, &.{order} });
        return .{ try b.load(.i64, at, b.halfAt(0)), try b.load(.i64, at, b.halfAt(1)) };
    }
    fn load16(b: *Build, p: V, order: std.lang.AtomicOrder) Error![2]V {
        if (b.watched) return (try b.atomWatched(.load, 16, p, &.{}, &.{order}))[0..2].*;
        if (b.cg.arch == .x86_64) {
            const zero: [2]V = @splat(try b.con(.i64, 0));
            return b.cas16(p, zero, zero, .{ order, order });
        }
        return (try b.atomLibrary("__atomic_load_16", .u128, &.{ .ptr_usize, .i32 }, &.{ &.{p}, &.{try b.con(.i32, strongest)} }))[0..2].*;
    }
    /// Replaces the 16 bytes at `p` by what `op` makes of them and `x`; what was there.
    fn rmw16(b: *Build, op: std.lang.AtomicRmwOp, p: V, x: [2]V, n: Num, order: std.lang.AtomicOrder) Error![2]V {
        const at = try b.slotAddr(try b.slotFor(16, .@"16"));
        if (b.watched) {
            for (try b.load16(p, .monotonic), 0..) |w, k| try b.store(.i64, at, b.halfAt(k), w);
        } else {
            // Two loads that may not belong together: the first exchange fails then.
            for (0..2) |k| try b.store(.i64, at, @intCast(8 * k), try b.add(.{ .op = .load, .ty = .i64, .a = p, .imm = @intCast(8 * k), .flags = .{ .@"volatile" = true } }));
        }
        const head = try b.newBlock();
        const end = try b.newBlock();
        try b.goto(head);
        b.enter(head);
        const old: [2]V = .{ try b.load(.i64, at, b.halfAt(0)), try b.load(.i64, at, b.halfAt(1)) };
        const new: [2]V = switch (op) {
            .Xchg => x,
            .And => try b.wideOp(.@"and", old, x),
            .Or => try b.wideOp(.@"or", old, x),
            .Xor => try b.wideOp(.xor, old, x),
            .Nand => blk: {
                const both = try b.wideOp(.@"and", old, x);
                break :blk try b.wrapWide(.{ try b.un(.not, .i64, both[0]), try b.un(.not, .i64, both[1]) }, n);
            },
            .Add => try b.wrapWide(try b.wideOp(.add, old, x), n),
            .Sub => try b.wrapWide(try b.wideOp(.sub, old, x), n),
            .Max => try b.selWide(try b.wideLess(n.signed, old, x), x, old),
            .Min => try b.selWide(try b.wideLess(n.signed, old, x), old, x),
        };
        const was = try b.cas16(p, old, new, .{ order, failing(order) });
        for (was, 0..) |w, k| try b.store(.i64, at, b.halfAt(k), w);
        try b.branch(try b.wideEq(.eq, was, old), end, head, 2);
        b.enter(end);
        return .{ try b.load(.i64, at, b.halfAt(0)), try b.load(.i64, at, b.halfAt(1)) };
    }
    fn atomicStore(b: *Build, i: Air.Inst.Index, order: std.lang.AtomicOrder) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const zcu = b.cg.pt.zcu;
        try b.set(i, &.{});
        const ty = b.cg.typeOf(d.rhs);
        try b.plainPointer(b.cg.typeOf(d.lhs));
        if (!ty.hasRuntimeBits(zcu)) return;
        if (try b.atomWide(ty)) {
            const to = try b.get1(d.lhs);
            const v = try b.pair(d.rhs);
            if (b.watched) {
                _ = try b.atomWatched(.store, 16, to, &.{&v}, &.{order});
            } else if (b.cg.arch == .x86_64) {
                _ = try b.rmw16(.Xchg, to, v, b.num(ty), order);
            } else _ = try b.atomLibrary("__atomic_store_16", .void, &.{ .ptr_usize, .u128, .i32 }, &.{ &.{to}, &v, &.{try b.con(.i32, strongest)} });
            return;
        }
        const t = try b.atom(ty);
        const p = try b.get1(d.lhs);
        const x = try b.rebit(try b.get1(d.rhs), try b.one(ty), t);
        if (b.watched) {
            _ = try b.atomWatched(.store, t.size(), p, &.{&.{x}}, &.{order});
            return;
        }
        if (order == .seq_cst and (b.cg.arch == .x86_64 or b.cg.arch == .x86)) {
            _ = try b.add(.{ .op = .swap, .ty = t, .a = p, .c = x, .flags = .{ .ordered = true } });
            return;
        }
        const ordered = order == .release or order == .seq_cst or b.inHalves(t);
        if (ordered) try b.fence(false);
        _ = try b.step1(.{ .op = .store, .ty = t, .a = p, .c = x, .flags = .{ .@"volatile" = true, .ordered = ordered } });
    }
    /// Two loads or stores, unless it is said that nobody may see one without the other.
    fn inHalves(b: *Build, t: Ty) bool {
        return t.size() > (if (b.cg.arch == .avr) @as(u32, 1) else b.ptr.size());
    }
    fn strict(order: std.lang.AtomicOrder) bool {
        return order != .unordered and order != .monotonic;
    }
    fn atomicRmw(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].pl_op;
        const e = b.cg.air.extraData(Air.AtomicRmw, d.payload).data;
        const ty = b.cg.typeOf(e.operand);
        try b.plainPointer(b.cg.typeOf(d.operand));
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (try b.atomWide(ty)) return b.set(i, &try b.rmw16(e.op(), try b.get1(d.operand), try b.pair(e.operand), b.num(ty), e.ordering()));
        const vt = try b.one(ty);
        const t = try b.atom(ty);
        const p = try b.get1(d.operand);
        const x = try b.get1(e.operand);
        const op = e.op();
        const flags: ir.Flags = .{ .ordered = strict(e.ordering()) };
        if (b.watched) {
            const n = b.num(ty);
            const whole = !vt.isFloat() and !b.oddFloat(ty);
            const what: ?Watched = switch (op) {
                .Xchg => .exchange,
                .And => if (whole) .fetch_and else null,
                .Or => if (whole) .fetch_or else null,
                .Xor => if (whole) .fetch_xor else null,
                .Nand => if (whole and n.bits == t.bits()) .fetch_nand else null,
                .Add, .Sub => if (whole and n.bits == t.bits()) .fetch_add else null,
                .Max, .Min => null,
            };
            if (what) |w| {
                const y = if (op == .Sub) try b.un(.neg, t, x) else try b.rebit(x, vt, t);
                const was = (try b.atomWatched(w, t.size(), p, &.{&.{y}}, &.{e.ordering()}))[0];
                return b.set(i, &.{try b.rebit(was, t, vt)});
            }
        }
        if (op == .Xchg) return b.set(i, &.{try b.rebit(try b.step1(.{ .op = .swap, .ty = t, .a = p, .c = try b.rebit(x, vt, t), .flags = flags }), t, vt)});
        const n = b.num(ty);
        const lib = b.oddFloat(ty);
        if (!vt.isFloat() and !lib and n.bits == t.bits() and (op == .Add or op == .Sub)) {
            const y = if (op == .Add) x else try b.un(.neg, t, x);
            return b.set(i, &.{try b.step1(.{ .op = .fetchadd, .ty = t, .a = p, .c = y, .flags = flags })});
        }
        // Again until nobody was in between.
        const s = try b.slotFor(t.size(), .@"8");
        try b.store(t, try b.slotAddr(s), 0, if (b.watched)
            (try b.atomWatched(.load, t.size(), p, &.{}, &.{.monotonic}))[0]
        else
            try b.add(.{ .op = .load, .ty = t, .a = p, .flags = .{ .@"volatile" = true, .ordered = b.inHalves(t) } }));
        const head = try b.newBlock();
        const end = try b.newBlock();
        try b.goto(head);
        b.enter(head);
        const old = try b.load(t, try b.slotAddr(s), 0);
        const o = try b.rebit(old, t, vt);
        const new = switch (op) {
            .And => try b.bin(.@"and", t, o, x),
            .Or => try b.bin(.@"or", t, o, x),
            .Xor => try b.bin(.xor, t, o, x),
            .Nand => try b.wrap(try b.un(.not, t, try b.bin(.@"and", t, o, x)), t, n),
            .Add, .Sub => if (lib)
                (try b.floatOp(if (op == .Add) .__addhf3 else .__subhf3, ty, &.{ &.{o}, &.{x} }))[0]
            else if (vt.isFloat())
                try b.bin(if (op == .Add) .fadd else .fsub, vt, o, x)
            else
                try b.wrap(try b.bin(if (op == .Add) .add else .sub, t, o, x), t, n),
            .Max, .Min => if (lib) (try b.floatOp(if (op == .Max) .__fmaxh else .__fminh, ty, &.{ &.{o}, &.{x} }))[0] else try b.larger(op == .Max, vt, n.signed, o, x),
            .Xchg => unreachable,
        };
        const next = try b.rebit(new, vt, t);
        const was = if (b.watched)
            (try b.atomWatched(.compare_exchange_val, t.size(), p, &.{ &.{old}, &.{next} }, &.{ e.ordering(), failing(e.ordering()) }))[0]
        else
            try b.step1(.{ .op = .cas, .ty = t, .a = p, .b = next, .c = old, .flags = flags });
        try b.store(t, try b.slotAddr(s), 0, was);
        try b.branch(try b.cmp(.eq, t, was, old), end, head, 2);
        b.enter(end);
        try b.set(i, &.{try b.rebit(try b.load(t, try b.slotAddr(s), 0), t, vt)});
    }
    fn compareSwap(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_pl;
        const e = b.cg.air.extraData(Air.Cmpxchg, d.payload).data;
        const ty = b.cg.typeOf(e.expected_value);
        try b.plainPointer(b.cg.typeOf(e.ptr));
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return no("empty atomic");
        if (try b.atomWide(ty)) {
            const want = try b.pair(e.expected_value);
            const was = try b.cas16(try b.get1(e.ptr), want, try b.pair(e.new_value), .{ e.successOrder(), e.failureOrder() });
            return b.set(i, &.{ was[0], was[1], try b.wideEq(.ne, was, want) });
        }
        const vt = try b.one(ty);
        const t = try b.atom(ty);
        const want = try b.rebit(try b.get1(e.expected_value), vt, t);
        const new = try b.rebit(try b.get1(e.new_value), vt, t);
        const was = if (b.watched)
            (try b.atomWatched(.compare_exchange_val, t.size(), try b.get1(e.ptr), &.{ &.{want}, &.{new} }, &.{ e.successOrder(), e.failureOrder() }))[0]
        else
            try b.step1(.{ .op = .cas, .ty = t, .a = try b.get1(e.ptr), .b = new, .c = want, .flags = .{ .ordered = strict(e.successOrder()) or strict(e.failureOrder()) } });
        const failed = try b.cmp(.ne, t, was, want);
        if (d.ty.optionalReprIsPayload(b.cg.pt.zcu)) return b.set(i, &.{try b.sel(t, failed, was, try b.con(t, 0))});
        try b.set(i, &.{ try b.rebit(was, t, vt), failed });
    }

    fn divide(b: *Build, i: Air.Inst.Index, kind: enum { div, floor, rem, mod }) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            if (!b.num(ty).signed) return b.set(i, &try b.wideDivide(if (kind == .div or kind == .floor) "__udivti3" else "__umodti3", p, q));
            if (kind == .div) return b.set(i, &try b.wideDivide("__divti3", p, q));
            const r = try b.wideDivide("__modti3", p, q);
            if (kind == .rem) return b.set(i, &r);
            const none2: [2]V = .{ try b.con(.i64, 0), try b.con(.i64, 0) };
            const adjust = try b.bin(.@"and", .i8, try b.wideEq(.ne, r, none2), try b.cmp(.slt, .i64, try b.bin(.xor, .i64, r[1], q[1]), none2[0]));
            if (kind == .mod) return b.set(i, &try b.wideOp(.add, r, try b.selWide(adjust, q, none2)));
            const w = try b.wideDivide("__divti3", p, q);
            return b.set(i, &try b.wideOp(.sub, w, .{ try b.resize(adjust, .i8, false, .i64), none2[0] }));
        }
        if (b.oddFloat(ty)) {
            const p = try b.get(d.lhs);
            const q = try b.get(d.rhs);
            if (kind == .div or kind == .floor) {
                const w = try b.floatOp(.__divhf3, ty, &.{ p, q });
                return b.set(i, try b.floatOp(if (kind == .div) .__trunch else .__floorh, ty, &.{w}));
            }
            const r = try b.floatOp(.__fmodh, ty, &.{ p, q });
            if (kind == .rem) return b.set(i, r);
            // The divisor's sign on the remainder: negative when they differ.
            const last = r.len - 1;
            const st = b.flat(ty).?.ty[last];
            const sign = try b.imm(.@"and", st, q[last], @bitCast(@as(u64, 1) << @intCast(st.bits() - 1)));
            const turned = try b.keep(r);
            turned[last] = try b.bin(.xor, st, r[last], sign);
            const zero = try b.con(st, 0);
            const nil: [2]V = .{ if (last == 0) zero else try b.con(.i64, 0), zero };
            const adjust = try b.floatCompare(.lt, ty, turned, nil[0..r.len]);
            return b.set(i, try b.either(b.flat(ty).?, adjust, try b.floatOp(.__addhf3, ty, &.{ r, q }), r));
        }
        if (b.big(ty)) return b.set(i, &.{try b.bigBin(switch (kind) {
            .div => "__divtruncei4",
            .floor => "__divfloorei4",
            .rem => "__remei4",
            .mod => "__floormodei4",
        }, ty, try b.bigNum(ty), try b.get1(d.lhs), try b.get1(d.rhs))});
        const t = try b.one(ty);
        const x = try b.get1(d.lhs);
        const y = try b.get1(d.rhs);
        if (t.isFloat()) {
            if (kind == .rem or kind == .mod) {
                const r = (try b.floatOp(.__fmodh, ty, &.{ &.{x}, &.{y} }))[0];
                if (kind == .rem) return b.set(i, &.{r});
                const it = Ty.int(t.size());
                const differ = try b.bin(.xor, it, try b.conv(.bitcast, it, t, r), try b.conv(.bitcast, it, t, y));
                const some = try b.add(.{ .op = .fcmp, .ty = t, .cc = .ne, .a = r, .b = try b.con(t, 0) });
                const adjust = try b.bin(.@"and", .i8, some, try b.cmp(.slt, it, differ, try b.con(it, 0)));
                return b.set(i, &.{try b.sel(t, adjust, try b.bin(.fadd, t, r, y), r)});
            }
            return b.set(i, &.{try b.round(ty, t, try b.bin(.fdiv, t, x, y), if (kind == .div) 3 else 1)});
        }
        if (t.isVec()) return no("vector division");
        const n = b.num(ty);
        if (!n.signed) return b.set(i, &.{try b.bin(if (kind == .div or kind == .floor) .udiv else .urem, t, x, y)});
        if (kind == .div) return b.set(i, &.{try b.bin(.sdiv, t, x, y)});
        const r = try b.bin(.srem, t, x, y);
        if (kind == .rem) return b.set(i, &.{r});
        const zero = try b.con(t, 0);
        const adjust = try b.bin(.@"and", .i8, try b.cmp(.ne, t, r, zero), try b.cmp(.slt, t, try b.bin(.xor, t, r, y), zero));
        if (kind == .mod) return b.set(i, &.{try b.bin(.add, t, r, try b.sel(t, adjust, y, zero))});
        const q = try b.bin(.sdiv, t, x, y);
        try b.set(i, &.{try b.bin(.sub, t, q, try b.resize(adjust, .i8, false, t))});
    }

    /// The parts of one value or the other.
    fn either(b: *Build, fl: Flat, c: V, x: []const V, y: []const V) Error![]const V {
        var r: [Flat.max]V = undefined;
        for (r[0..fl.n], fl.ty[0..fl.n], x, y) |*z, t, p, q| z.* = try b.sel(t, c, p, q);
        return b.keep(r[0..fl.n]);
    }

    fn round(b: *Build, ty: Type, t: Ty, x: V, mode: i64) Error!V {
        if (!b.cg.can.round) {
            const base: Air.CompilerRtFunc = if (mode == 1) .__floorh else if (mode == 2) .__ceilh else .__trunch;
            return (try b.floatOp(base, ty, &.{&.{x}}))[0];
        }
        return b.add(.{ .op = .fround, .ty = t, .a = x, .imm = mode });
    }

    fn minMax(b: *Build, i: Air.Inst.Index, max: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            const less = try b.wideLess(b.num(ty).signed, p, q);
            return b.set(i, &if (max) try b.selWide(less, q, p) else try b.selWide(less, p, q));
        }
        if (b.oddFloat(ty)) return b.set(i, try b.floatOp(if (max) .__fmaxh else .__fminh, ty, &.{ try b.get(d.lhs), try b.get(d.rhs) }));
        if (b.big(ty)) return b.set(i, &.{try b.bigBin(if (max) "__maxei4" else "__minei4", ty, try b.bigNum(ty), try b.get1(d.lhs), try b.get1(d.rhs))});
        const t = try b.laneTy(ty);
        if (t.isVec()) return b.setLanes(i, ty, try b.endsOfLanes(max, t, !t.isFloat() and b.num(ty.childType(b.cg.pt.zcu)).signed, try b.lanes(d.lhs), try b.lanes(d.rhs)));
        try b.set(i, &.{try b.larger(max, t, b.num(ty).signed, try b.get1(d.lhs), try b.get1(d.rhs))});
    }
    /// The larger of two numbers, or the smaller.
    fn larger(b: *Build, max: bool, t: Ty, s: bool, x: V, y: V) Error!V {
        if (t.isFloat()) {
            // The machine's gives y when either is NaN; the other operand is wanted.
            const r = try b.bin(if (max) .fmax else .fmin, t, x, y);
            const nan = try b.add(.{ .op = .fcmp, .ty = t, .cc = .ne, .a = y, .b = y });
            return b.sel(t, nan, x, r);
        }
        const cc: ir.Cc = if (max) (if (s) .sgt else .ugt) else if (s) .slt else .ult;
        return b.sel(t, try b.cmp(cc, t, x, y), x, y);
    }

    fn saturate(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        if (b.wide(ty)) {
            const p = try b.pair(d.lhs);
            const q = try b.pair(d.rhs);
            const r = try b.wideOverflow(op, ty, p, q);
            const n = b.num(ty);
            const lim: [2]V = if (!n.signed) blk: {
                const all: i64 = if (op == .sub) 0 else -1;
                break :blk .{ try b.con(.i64, all), try b.con(.i64, if (op == .sub) 0 else ones(n.bits - 64)) };
            } else blk: {
                const sign = try b.imm(.sar, .i64, if (op == .mul) try b.bin(.xor, .i64, p[1], q[1]) else p[1], 63);
                break :blk .{ try b.imm(.xor, .i64, sign, -1), try b.imm(.xor, .i64, sign, ones(n.bits - 65)) };
            };
            return b.set(i, &try b.selWide(r.o, lim, r.r));
        }
        if (b.big(ty)) return b.set(i, &.{try b.bigBin(switch (op) {
            .add => "__addsatei4",
            .sub => "__subsatei4",
            else => "__mulsatei4",
        }, ty, try b.bigNum(ty), try b.get1(d.lhs), try b.get1(d.rhs))});
        const t = try b.one(ty);
        const x = try b.get1(d.lhs);
        const y = try b.get1(d.rhs);
        if (t.isVec()) return no("vector saturation");
        const r = try b.overflow(op, ty, x, y);
        const n = b.num(ty);
        const lim = if (!n.signed)
            try b.con(t, if (op == .sub) 0 else if (n.bits == 64) -1 else ones(n.bits))
        else blk: {
            // Towards the sign of the true result.
            const sign = if (op == .mul) try b.bin(.xor, t, x, y) else x;
            const top = try b.con(t, @bitCast((@as(u64, 1) << @intCast(n.bits - 1)) - 1));
            break :blk try b.bin(.xor, t, try b.imm(.sar, t, sign, t.bits() - 1), top);
        };
        try b.set(i, &.{try b.sel(t, r.o, lim, r.r)});
    }

    /// A shift amount of more than 64 bits as one of 64: more than any width is as good as the most.
    fn amountOf(b: *Build, ref: Air.Inst.Ref) Error!V {
        const ty = b.cg.typeOf(ref);
        const x = try b.get(ref);
        var lo = x[0];
        var more: V = undefined;
        if (b.big(ty)) {
            const size = b.tySize(ty);
            if (b.f.big and size % 8 != 0) return no("shift amount");
            lo = try b.load(.i64, x[0], b.limbAt(size, 0));
            more = try b.load(.i64, x[0], b.limbAt(size, 1));
            var at: u32 = 16;
            while (at < size) : (at += 8) {
                // Its memory may end in the middle.
                const y = if (at + 8 <= size) try b.load(.i64, x[0], b.limbAt(size, at / 8)) else try b.loadCut(.i64, x[0], at, @intCast(size - at), false, .{});
                more = try b.bin(.@"or", .i64, more, y);
            }
        } else more = x[1];
        return b.sel(.i64, try b.cmp(.ne, .i64, more, try b.con(.i64, 0)), try b.con(.i64, 1 << 32), lo);
    }
    fn shiftSaturate(b: *Build, i: Air.Inst.Index) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const ty = b.cg.typeOf(d.lhs);
        const by = b.cg.typeOf(d.rhs);
        const long = b.wide(by) or b.big(by);
        if (b.wide(ty) or b.big(ty)) {
            const n = try b.bigNum(ty);
            const m = b.num(by);
            if (m.signed) return no("signed shift");
            const k = if (long) try b.amountOf(d.rhs) else try b.amount(d.rhs);
            const r = try b.fresh(b.tySize(ty), b.tyAlign(ty));
            _ = try b.limbs("__shlsatei4", .void, &.{
                .{ .p = r }, .{ .p = try b.inMemory(ty, try b.get(d.lhs)) }, .{ .u64 = k }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) },
            });
            return b.set(i, if (b.wide(ty)) try b.read(ty, r, 0, false) else &.{try b.filled(ty, n, r)});
        }
        const t = try b.one(ty);
        const st: Ty = if (long) .i64 else try b.one(by);
        if (t.isVec()) return no("vector saturation");
        const n = b.num(ty);
        if (b.num(by).signed) return no("signed shift");
        const x = try b.get1(d.lhs);
        const full = if (long) try b.amountOf(d.rhs) else try b.get1(d.rhs);
        // The amount may be anything here: from the width on, only zero stays.
        const far = try b.cmp(.uge, st, full, try b.con(st, n.bits));
        const y = try b.imm(.@"and", t, try b.resize(full, st, false, t), t.bits() - 1);
        const w = try b.wrap(try b.bin(.shl, t, x, y), t, n);
        const zero = try b.con(t, 0);
        const lost = try b.cmp(.ne, t, try b.bin(if (n.signed) .sar else .shr, t, w, y), x);
        const over = try b.bin(.@"or", .i8, lost, try b.bin(.@"and", .i8, far, try b.cmp(.ne, t, x, zero)));
        const top = try b.con(t, if (n.signed) @bitCast((@as(u64, 1) << @intCast(n.bits - 1)) - 1) else ones(n.bits));
        const lim = if (n.signed) try b.bin(.xor, t, try b.imm(.sar, t, x, t.bits() - 1), top) else top;
        try b.set(i, &.{try b.sel(t, over, lim, w)});
    }

    // Counts of a 64-bit value, all of them right for zero.

    fn ones64(b: *Build, x: V) Error!V {
        if (b.cg.can.popcnt) return b.un(.popcnt, .i64, x);
        // Pairs, then fours, then bytes; the product adds the bytes at the top.
        const c1: i64 = 0x5555555555555555;
        const c2: i64 = 0x3333333333333333;
        const c4: i64 = 0x0f0f0f0f0f0f0f0f;
        const p = try b.bin(.sub, .i64, x, try b.imm(.@"and", .i64, try b.imm(.shr, .i64, x, 1), c1));
        const q = try b.bin(.add, .i64, try b.imm(.@"and", .i64, p, c2), try b.imm(.@"and", .i64, try b.imm(.shr, .i64, p, 2), c2));
        const r = try b.imm(.@"and", .i64, try b.bin(.add, .i64, q, try b.imm(.shr, .i64, q, 4)), c4);
        return b.imm(.shr, .i64, try b.imm(.mul, .i64, r, 0x0101010101010101), 56);
    }
    fn lead64(b: *Build, x0: V) Error!V {
        if (b.cg.can.clz) return b.un(.clz, .i64, x0);
        // Every bit below the highest set: what is left over is above it.
        var x = x0;
        for ([_]i64{ 1, 2, 4, 8, 16, 32 }) |k| x = try b.bin(.@"or", .i64, x, try b.imm(.shr, .i64, x, k));
        return b.ones64(try b.un(.not, .i64, x));
    }
    fn trail64(b: *Build, x: V, not_zero: bool) Error!V {
        if (b.cg.can.ctz or (not_zero and b.cg.can.bsf)) return b.un(.ctz, .i64, x);
        if (!b.cg.can.bsf) return b.ones64(try b.bin(.@"and", .i64, try b.un(.not, .i64, x), try b.imm(.sub, .i64, x, 1)));
        return b.sel(.i64, try b.cmp(.eq, .i64, x, try b.con(.i64, 0)), try b.con(.i64, 64), try b.un(.ctz, .i64, x));
    }
    fn swapBytes(b: *Build, t: Ty, x0: V) Error!V {
        if (b.cg.can.bswap) return b.un(.bswap, t, x0);
        var x = x0;
        const masks = [_]u64{ 0x00ff00ff00ff00ff, 0x0000ffff0000ffff };
        for (masks, [_]i64{ 8, 16 }) |m, k| {
            const hi = try b.imm(.@"and", t, try b.imm(.shr, t, x, k), @bitCast(m));
            const lo = try b.imm(.shl, t, try b.imm(.@"and", t, x, @bitCast(m)), k);
            x = try b.bin(.@"or", t, hi, lo);
        }
        if (t == .i32) return x;
        return b.bin(.@"or", t, try b.imm(.shl, t, x, 32), try b.imm(.shr, t, x, 32));
    }

    fn countBits(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const ty = b.cg.typeOf(d.operand);
        if (b.wide(ty)) return b.countWide(i, op);
        if (b.big(ty)) {
            const r = try b.limbs(if (op == .clz) "__clzei4" else if (op == .ctz) "__ctzei4" else "__popcountei4", .u32, &.{ .{ .p = try b.get1(d.operand) }, .{ .n = (try b.bigNum(ty)).bits } });
            return b.set(i, &.{try b.resize(r[0], .i32, false, try b.one(d.ty))});
        }
        const t = try b.one(ty);
        if (t.isVec()) return no("vector bit count");
        const rt = try b.one(d.ty);
        const n = b.num(ty);
        // As an unsigned 64-bit number.
        var x = try b.resize(try b.get1(d.operand), t, false, .i64);
        if (n.signed and n.bits < 64) x = try b.imm(.@"and", .i64, x, ones(n.bits));
        const r = switch (op) {
            .clz => if (n.bits == 64) try b.lead64(x) else try b.imm(.sub, .i64, try b.lead64(x), 64 - @as(i64, n.bits)),
            .ctz => if (n.bits < 64)
                try b.trail64(try b.imm(.@"or", .i64, x, @bitCast(@as(u64, 1) << @intCast(n.bits))), true)
            else
                try b.trail64(x, false),
            else => try b.ones64(x),
        };
        try b.set(i, &.{try b.resize(r, .i64, false, rt)});
    }

    fn countWide(b: *Build, i: Air.Inst.Index, op: ir.Op) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const n = b.num(b.cg.typeOf(d.operand));
        const x = try b.pair(d.operand);
        const zero = try b.con(.i64, 0);
        const hi = if (n.signed) try b.wrap(x[1], .i64, .{ .bits = n.bits - 64, .signed = false }) else x[1];
        const r = switch (op) {
            .clz => blk: {
                const low = try b.imm(.add, .i64, try b.lead64(x[0]), 64);
                const all = try b.sel(.i64, try b.cmp(.eq, .i64, hi, zero), low, try b.lead64(hi));
                break :blk try b.imm(.sub, .i64, all, 128 - @as(i64, n.bits));
            },
            .ctz => blk: {
                const top = if (n.bits < 128) try b.imm(.@"or", .i64, hi, @bitCast(@as(u64, 1) << @intCast(n.bits - 64))) else hi;
                const high = try b.imm(.add, .i64, try b.trail64(top, n.bits < 128), 64);
                break :blk try b.sel(.i64, try b.cmp(.eq, .i64, x[0], zero), high, try b.trail64(x[0], false));
            },
            else => try b.bin(.add, .i64, try b.ones64(x[0]), try b.ones64(hi)),
        };
        try b.set(i, &.{try b.resize(r, .i64, false, try b.one(d.ty))});
    }
    /// The bits of a 64-bit value from the other end.
    fn reverse(b: *Build, x0: V) Error!V {
        var x = try b.swapBytes(.i64, x0);
        for ([_]u6{ 4, 2, 1 }, [_]u64{ 0x0f0f0f0f0f0f0f0f, 0x3333333333333333, 0x5555555555555555 }) |k, m| {
            const hi = try b.imm(.@"and", .i64, try b.imm(.shr, .i64, x, k), @bitCast(m));
            const lo = try b.imm(.shl, .i64, try b.imm(.@"and", .i64, x, @bitCast(m)), k);
            x = try b.bin(.@"or", .i64, hi, lo);
        }
        return x;
    }

    fn intCast(b: *Build, i: Air.Inst.Index, narrow: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].ty_op;
        const from = b.cg.typeOf(d.operand);
        if (!d.ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.big(d.ty)) return b.set(i, &.{try b.bigFrom(d.ty, from, if (from.hasRuntimeBits(b.cg.pt.zcu)) try b.get(d.operand) else &.{})});
        if (b.wide(d.ty) and b.big(from)) {
            const p = try b.get1(d.operand);
            return b.set(i, &try b.wrapWide(.{ try b.load(.i64, p, b.limbAt(b.tySize(from), 0)), try b.load(.i64, p, b.limbAt(b.tySize(from), 1)) }, b.num(d.ty)));
        }
        if (b.wide(d.ty)) {
            const zero = try b.con(.i64, 0);
            if (!from.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{ zero, zero });
            if (b.wide(from)) {
                const x = try b.pair(d.operand);
                return b.set(i, &if (narrow) try b.wrapWide(x, b.num(d.ty)) else x);
            }
            const ft = try b.one(from);
            if (ft.isVec()) return no("vector cast");
            const signed = b.num(from).signed;
            const lo = try b.resize(try b.get1(d.operand), ft, signed, .i64);
            return b.set(i, &.{ lo, if (signed) try b.imm(.sar, .i64, lo, 63) else zero });
        }
        const t = try b.one(d.ty);
        if (!from.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{try b.con(t, 0)});
        if (b.wide(from)) {
            const r = try b.resize((try b.pair(d.operand))[0], .i64, false, t);
            return b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(d.ty)) else r});
        }
        if (b.flat(from) == null) return b.lowPart(i, from, d.operand, narrow, d.ty);
        const ft = try b.one(from);
        if (t.isVec() or ft.isVec()) return no("vector cast");
        const r = try b.resize(try b.get1(d.operand), ft, b.num(from).signed, t);
        try b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(d.ty)) else r});
    }
    /// An integer above 128 bits lives in memory; taking its low part is all that is known about it.
    fn lowPart(b: *Build, i: Air.Inst.Index, from: Type, ref: Air.Inst.Ref, narrow: bool, to: Type) Error!void {
        if (!b.big(from)) return no("vector cast");
        const t = try b.one(to);
        const r = try b.load(t, (try b.get(ref))[0], if (b.f.big) @intCast(b.tySize(from) - t.size()) else 0);
        try b.set(i, &.{if (narrow) try b.wrap(r, t, b.num(to)) else r});
    }

    /// The same bits as another type.
    fn cast(b: *Build, i: Air.Inst.Index, to: Type, ref: Air.Inst.Ref) Error!void {
        const from = b.cg.typeOf(ref);
        const x = try b.get(ref);
        const zcu = b.cg.pt.zcu;
        if (!to.hasRuntimeBits(zcu)) return b.set(i, &.{});
        const a = b.flat(from);
        const c = b.flat(to);
        if (a != null and c != null and a.?.n == c.?.n and std.mem.eql(u8, &a.?.cut, &c.?.cut)) same: {
            var r: [Flat.max]V = undefined;
            for (x, a.?.ty[0..x.len], c.?.ty[0..x.len], a.?.off[0..x.len], c.?.off[0..x.len], r[0..x.len]) |v, f1, t, o1, o2, *y| {
                if (f1.size() != t.size() or o1 != o2) break :same;
                y.* = if (f1 == t) v else try b.conv(.bitcast, t, f1, v);
            }
            if (x.len == 1 and c.?.ty[0].isInt()) {
                const m = b.num(to);
                const n = b.num(from);
                if (m.bits != c.?.ty[0].bits() and (m.signed != n.signed or m.bits != n.bits or b.loose(from))) r[0] = try b.wrap(r[0], c.?.ty[0], m);
            }
            if (b.wide(to)) {
                const m = b.num(to);
                const n = b.num(from);
                if (m.bits != 128 and (!b.wide(from) or m.signed != n.signed or m.bits != n.bits or b.loose(from))) r[0..2].* = try b.wrapWide(r[0..2].*, m);
            }
            return b.set(i, r[0..x.len]);
        }
        if (from.zigTypeTag(zcu) == .error_union and to.zigTypeTag(zcu) == .error_union) return b.set(i, x);
        // The parts of an f80 lie elsewhere than those of a big-endian integer of 80 bits.
        if (b.f.big) for ([_]Type{ from, to }, [_]Type{ to, from }, 0..) |t, other, k| {
            if (!t.isRuntimeFloat() or t.floatBits(b.cg.target) != 80) continue;
            if (!b.wide(other)) return no("bit cast");
            if (k == 1) return b.set(i, &.{ x[0], try b.conv(.trunc, .i16, .i64, x[1]) });
            return b.set(i, &try b.wrapWide(.{ x[0], try b.conv(.zext, .i64, .i16, x[1]) }, b.num(to)));
        };
        // The same bits in memory, the first of them in the same place.
        for ([_]Type{ from, to }) |t| switch (t.zigTypeTag(zcu)) {
            .int, .@"enum", .bool, .float, .pointer => {},
            .vector => {
                const c1 = t.childType(zcu);
                if (b.ofBits(t)) {
                    // The first lane is the lowest bit of a number, wherever the vector keeps it.
                    if (b.f.big and !(b.ofBits(from) and b.ofBits(to))) return no("bit cast");
                } else if (c1.bitSize(zcu) != c1.abiSize(zcu) * 8) return no("bit cast");
            },
            .array => {
                const c1 = t.childType(zcu);
                if (c1.bitSize(zcu) != c1.abiSize(zcu) * 8) return no("bit cast");
            },
            .@"struct", .@"union" => if (t.containerLayout(zcu) != .@"bitpack" and from.abiSize(zcu) != to.abiSize(zcu)) return no("bit cast"),
            else => return no("bit cast"),
        };
        const p = try b.fresh(@max(from.abiSize(zcu), to.abiSize(zcu)), b.tyAlign(from).max(b.tyAlign(to)));
        try b.write(from, p, 0, x, false);
        if (b.big(to)) {
            const n = try b.bigNum(to);
            if (n.bits % 64 != 0) _ = try b.limbs("__resizeei4", .void, &.{ .{ .p = p }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) }, .{ .p = p }, .{ .n = n.bits }, .{ .n = @intFromBool(n.signed) } });
            _ = try b.filled(to, n, p);
        }
        if (c == null) return b.set(i, &.{p});
        const r = try b.read(to, p, 0, false);
        if (b.wide(to)) return b.set(i, &try b.wrapWide(r[0..2].*, b.num(to)));
        switch (to.zigTypeTag(zcu)) {
            .int, .@"enum", .bool => try b.set(i, &.{try b.wrap(r[0], c.?.ty[0], b.num(to))}),
            .@"struct", .@"union" => try b.set(i, if (to.containerLayout(zcu) == .@"bitpack") &.{try b.wrap(r[0], c.?.ty[0], b.num(to))} else r),
            else => try b.set(i, r),
        }
    }

    /// base + index * size: what a load or store can hold of it.
    const Place = struct { a: V, i: V = none, s: u8 = 0, o: i64 = 0 };
    fn element(b: *Build, p: V, index: Air.Inst.Ref, size: u64) Error!Place {
        const x = try b.get1(index);
        if (b.f.constOf(x)) |k| return .{ .a = p, .o = k *% @as(i64, @intCast(size)) };
        if (size == 1 or size == 2 or size == 4 or size == 8) return .{ .a = p, .i = x, .s = @intCast(@ctz(size)) };
        return .{ .a = p, .i = try b.imm(.mul, b.ptr, x, @intCast(size)) };
    }
    fn addrOf(b: *Build, p: Place) Error!V {
        if (p.i == none) return b.plus(p.a, p.o);
        const x = if (p.s == 0) p.i else try b.imm(.shl, b.ptr, p.i, p.s);
        return b.plus(try b.bin(.add, b.ptr, p.a, x), p.o);
    }
    fn readElement(b: *Build, i: Air.Inst.Index, ty: Type, p: Place, vol: bool) Error!void {
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.flat(ty)) |fl| if (fl.n == 1 and !fl.isCut(0) and !b.asBits(ty, fl.ty[0], p.o + fl.off[0]) and b.step(p.a, p.o + fl.off[0]) >= fl.ty[0].size()) {
            return b.set(i, &.{try b.add(.{ .op = .load, .ty = fl.ty[0], .a = p.a, .b = p.i, .scale = p.s, .imm = p.o + fl.off[0], .flags = .{ .@"volatile" = vol } })});
        };
        try b.set(i, try b.read(ty, try b.addrOf(p), 0, vol));
    }

    /// AVR: which 64 KB of the program memory such a pointer points into, or null.
    fn flashOf(b: *Build, pty: Type) ?u8 {
        if (b.cg.arch != .avr) return null;
        return switch (pty.ptrInfo(b.cg.pt.zcu).flags.address_space) {
            .flash => 0,
            .flash1 => 1,
            .flash2 => 2,
            .flash3 => 3,
            .flash4 => 4,
            .flash5 => 5,
            else => null,
        };
    }
    /// The processor writes these "functions" (avr/opt.sig): the address is in Z, and the result ends
    /// in r25 or is r24.
    pub const flash_names = names: {
        var t: [6][4][]const u8 = undefined;
        for (0..6) |k| {
            for (0..4) |lg| t[k][lg] = "\x00flash" ++ [2]u8{ @intCast('0' + k), @intCast('0' + (1 << lg)) };
        }
        break :names t;
    };
    fn loadFlash(b: *Build, space: u8, t: Ty, p: V) Error!V {
        const lg = @ctz(t.size());
        const id = try b.number(.{ .name = flash_names[space][lg] });
        const at: u8 = ([4]u8{ 24, 24, 22, 18 })[lg];
        const r = (try b.emitCall(.auto, id, none, &.{p}, &.{ir.Loc.gp(30)}, 0, &.{.{ .loc = ir.Loc.gp(at), .off = 0, .ty = t }}))[0];
        const own = ((@as(u32, 1) << @intCast(t.size())) - 1) << @intCast(at);
        // Z moves on, and r0 passes bytes.
        b.f.call(r).gp_clobber = 0xc000_0001 | own;
        b.f.call(r).sse_clobber = 0;
        return r;
    }
    fn readFlash(b: *Build, ty: Type, space: u8, p: V, vol: bool) Error![]const V {
        const size = b.tySize(ty);
        const fl = b.flat(ty);
        if (fl) |x| if (x.n == 1 and !x.isCut(0)) return b.keep(&.{try b.loadFlash(space, x.ty[0], p)});
        const to = try b.fresh(size, b.tyAlign(ty));
        try b.copyFlash(space, to, p, size);
        if (fl == null) return b.keep(&.{to});
        return b.read(ty, to, 0, vol);
    }
    fn copyFlash(b: *Build, space: u8, to: V, from: V, size: u64) Error!void {
        if (size > 16 and space == 0) {
            _ = try b.libcall("__sig_flash_copy", &.{ to, from, try b.con(b.ptr, @intCast(size)) });
            return;
        }
        if (size > 256) return no("a copy from this part of the program memory");
        var at: u32 = 0;
        while (at < size) {
            const t = Ty.int(@intCast(@min(4, std.math.floorPowerOfTwo(u64, size - at))));
            try b.store(t, to, at, try b.loadFlash(space, t, try b.plus(from, at)));
            at += t.size();
        }
    }

    /// How far behind the pointer its value lies: one to a vector's element points at the
    /// vector, and its type knows which element.
    fn within(b: *Build, ty: Type) Error!i32 {
        const zcu = b.cg.pt.zcu;
        const info = ty.ptrInfo(zcu);
        const k = switch (info.flags.vector_index) {
            .none => {
                try b.plainPointer(ty);
                return 0;
            },
            else => |x| @backingInt(x),
        };
        if (!b.isPlain(info.flags.address_space)) return no("address space");
        const child: Type = .fromInterned(info.child);
        if (!b.likeArray(try b.cg.pt.vectorType(.{ .len = info.packed_offset.host_size, .child = info.child }))) return no("packed pointer");
        return @intCast(k * child.abiSize(zcu));
    }
    fn isPlain(b: *Build, space: std.lang.AddressSpace) bool {
        return space == .generic or std.mem.findScalar(std.lang.AddressSpace, b.cg.spaces, space) != null;
    }
    fn plainPointer(b: *Build, ty: Type) Error!void {
        const info = ty.ptrInfo(b.cg.pt.zcu);
        if (info.packed_offset.host_size != 0 or info.flags.vector_index != .none) return no("packed pointer");
        if (!b.isPlain(info.flags.address_space)) return no("address space");
    }

    fn fieldPtr(b: *Build, i: Air.Inst.Index, to: Type, ref: Air.Inst.Ref, index: u32) Error!void {
        const from = b.cg.typeOf(ref);
        const off = codegen.fieldOffset(from, to, index, b.cg.pt.zcu);
        try b.set(i, &.{try b.plus(try b.get1(ref), @intCast(off))});
    }

    fn slicePtr(b: *Build, ref: Air.Inst.Ref) Error!V {
        return (try b.get(ref))[0];
    }
    /// How many bytes a memcpy or memset destination has, constant or not.
    fn byteLen(b: *Build, ref: Air.Inst.Ref, size: u64) Error!V {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        if (ty.isSlice(zcu)) {
            const n = (try b.get(ref))[1];
            return if (size == 1) n else b.imm(.mul, b.ptr, n, @intCast(size));
        }
        const c = ty.childType(zcu);
        if (c.zigTypeTag(zcu) != .array) return no("length");
        return b.con(b.ptr, @intCast(c.arrayLen(zcu) * size));
    }

    fn setMemory(b: *Build, i: Air.Inst.Index, safe: bool) Error!void {
        const d = b.cg.air.instructions.items(.data)[@backingInt(i)].bin_op;
        const zcu = b.cg.pt.zcu;
        try b.set(i, &.{});
        const ety = b.cg.typeOf(d.rhs);
        if (!ety.hasRuntimeBits(zcu)) return;
        const size = ety.abiSize(zcu);
        const p = try b.slicePtr(d.lhs);
        const n = try b.byteLen(d.lhs, size);
        b.setNear(if (b.cg.typeOf(d.lhs).isSlice(zcu)) b.cg.typeOf(d.lhs).slicePtrFieldType(zcu) else b.cg.typeOf(d.lhs));
        defer b.near = 0;
        if (b.isUndef(d.rhs)) {
            if (!safe) return;
            _ = try b.libcall("memset", &.{ p, try b.con(b.cInt(), 0xaa), n });
            return;
        }
        const fl = b.flat(ety) orelse return b.repeat(ety, p, n, try b.get(d.rhs));
        const x = try b.get(d.rhs);
        // Every byte the same?
        var byte: ?u8 = null;
        for (x, fl.ty[0..fl.n]) |v, t| {
            const di = b.f.insts[v];
            if (di.op != .iconst or t.isVec()) break;
            const c: u64 = @bitCast(di.imm);
            const q: u8 = @truncate(c);
            if (byte != null and byte.? != q) break;
            byte = q;
            for (1..t.size()) |k| if (@as(u8, @truncate(c >> @intCast(8 * k))) != q) break;
            if (for (1..t.size()) |k| {
                if (@as(u8, @truncate(c >> @intCast(8 * k))) != q) break true;
            } else false) break;
        } else {
            const c = b.f.constOf(n);
            if (c != null and c.? <= 128) {
                const w = try b.con(.i64, @bitCast(@as(u64, byte.?) *% 0x0101010101010101));
                const most = if (b.cg.can.strict) @min(b.step(p, 0), b.multiple(ety)) else 16;
                var at: i64 = 0;
                while (at < c.?) {
                    const left = c.? - at;
                    const t: Ty = if (left >= 8 and most >= 8) .i64 else if (left >= 4 and most >= 4) .i32 else if (left >= 2 and most >= 2) .i16 else .i8;
                    try b.store(t, p, at, if (t == .i64) w else try b.con(t, b.f.insts[w].imm));
                    at += t.size();
                }
                return;
            }
            _ = try b.libcall("memset", &.{ p, try b.con(b.cInt(), byte.?), n });
            return;
        }
        if (size == 1) {
            const w = try b.resize(if (fl.ty[0] == .i8) x[0] else return no("memset"), .i8, false, b.cInt());
            _ = try b.libcall("memset", &.{ p, w, n });
            return;
        }
        try b.repeat(ety, p, n, x);
    }
    /// One element after the other, in `n` bytes.
    fn repeat(b: *Build, ety: Type, p: V, n: V, x: []const V) Error!void {
        const s = try b.f.newSlot(8, 3);
        const head = try b.newBlock();
        const in = try b.newBlock();
        const end = try b.newBlock();
        try b.store(b.ptr, try b.slotAddr(s), 0, p);
        const stop = try b.bin(.add, b.ptr, p, n);
        try b.goto(head);
        b.enter(head);
        const at = try b.load(b.ptr, try b.slotAddr(s), 0);
        try b.branch(try b.cmp(.ne, b.ptr, at, stop), in, end, 2);
        b.enter(in);
        try b.write(ety, at, 0, x, false);
        try b.store(b.ptr, try b.slotAddr(s), 0, try b.imm(.add, b.ptr, at, @intCast(b.tySize(ety))));
        try b.goto(head);
        b.enter(end);
    }

    // Switches.

    fn caseLess(_: void, x: Case, y: Case) bool {
        return x.lo < y.lo;
    }
    /// Sorted, and neighbours that go to the same place joined.
    fn runs(cs: []Case) []Case {
        std.mem.sortUnstable(Case, cs, {}, caseLess);
        var n: usize = 0;
        for (cs) |c| {
            if (n > 0 and cs[n - 1].to == c.to and cs[n - 1].hi +% 1 == c.lo) {
                cs[n - 1].hi = c.hi;
                continue;
            }
            cs[n] = c;
            n += 1;
        }
        return cs[0..n];
    }
    fn addCase(b: *Build, t: Ty, lo: i64, hi: i64, to: B) Error!void {
        if (b.switches.len - b.nswitch < 2) return error.NoSpace;
        const x: u64 = @bitCast(ir.zeroExtend(lo, t.bits()));
        const y: u64 = @bitCast(ir.zeroExtend(hi, t.bits()));
        if (x <= y) {
            b.switches[b.nswitch] = .{ .lo = x, .hi = y, .to = to };
            b.nswitch += 1;
            return;
        }
        // From below zero to above: without sign that is both ends.
        b.switches[b.nswitch] = .{ .lo = 0, .hi = y, .to = to };
        b.switches[b.nswitch + 1] = .{ .lo = x, .hi = @bitCast(ir.zeroExtend(-1, t.bits())), .to = to };
        b.nswitch += 2;
    }
    /// Branches on `x`; `cs` are what `runs` gives.
    fn tree(b: *Build, t: Ty, x: V, cs: []const Case, other: B) Error!void {
        if (cs.len > 2 and try b.inSet(t, x, cs, other)) return;
        if (cs.len <= 3) {
            for (cs) |c| {
                const on = try b.newBlock();
                const c_ = if (c.lo == c.hi)
                    try b.cmp(.eq, t, x, try b.con(t, @bitCast(c.lo)))
                else
                    try b.cmp(.ule, t, try b.minus(t, x, c.lo), try b.con(t, @bitCast(c.hi - c.lo)));
                try b.branch(c_, c.to, on, 0);
                b.enter(on);
            }
            return b.goto(other);
        }
        if (cs.len > 4 and try b.table(t, x, cs, other)) return;
        const mid = cs.len / 2;
        const lo = try b.newBlock();
        const hi = try b.newBlock();
        try b.branch(try b.cmp(.ult, t, x, try b.con(t, @bitCast(cs[mid].lo))), lo, hi, 0);
        b.enter(lo);
        try b.tree(t, x, cs[0..mid], other);
        b.enter(hi);
        try b.tree(t, x, cs[mid..], other);
    }
    fn minus(b: *Build, t: Ty, x: V, n: u64) Error!V {
        return if (n == 0) x else b.imm(.sub, t, x, @bitCast(n));
    }
    /// One place for all of `cs`, close together: a bit for each value.
    fn inSet(b: *Build, t: Ty, x: V, cs: []const Case, other: B) Error!bool {
        const lo = cs[0].lo;
        const span = cs[cs.len - 1].hi - lo;
        if (span >= b.ptr.bits() or t.size() > b.ptr.size()) return false;
        var set_: u64 = 0;
        for (cs) |c| {
            if (c.to != cs[0].to) return false;
            // Never all 64: then there would be one run.
            set_ |= ((@as(u64, 1) << @intCast(c.hi - c.lo + 1)) - 1) << @intCast(c.lo - lo);
        }
        const at = try b.minus(t, x, lo);
        const near = try b.newBlock();
        try b.branch(try b.cmp(.ule, t, at, try b.con(t, @bitCast(span))), near, other, 0);
        b.enter(near);
        const bits = try b.bin(.shr, b.ptr, try b.con(b.ptr, @bitCast(set_)), try b.resize(at, t, false, b.ptr));
        try b.branch(try b.cmp(.ne, b.ptr, try b.imm(.@"and", b.ptr, bits, 1), try b.con(b.ptr, 0)), cs[0].to, other, 0);
        return true;
    }
    /// `cs` as one jump, if they are close enough together.
    fn table(b: *Build, t: Ty, x: V, cs: []const Case, other: B) Error!bool {
        const lo = cs[0].lo;
        const span = cs[cs.len - 1].hi - lo;
        if (span >= 1024 or t.size() > b.ptr.size()) return false;
        var n: u64 = 0;
        for (cs) |c| n += c.hi - c.lo + 1;
        if (span + 1 > 8 * n) return false;
        const count_: u32 = @intCast(span + 1);
        const at = try b.f.newExtra(2 + @as(u32, @intCast(cs.len)) + 1 + count_);
        const ex = b.f.extra[at..];
        // The successors, each once.
        ex[2] = other;
        var ns: u32 = 1;
        for (cs) |c| {
            if (std.mem.indexOfScalar(u32, ex[2..][0..ns], c.to) != null) continue;
            ex[2 + ns] = c.to;
            ns += 1;
        }
        ex[0] = ns;
        ex[1] = count_;
        const list = ex[2 + ns ..][0..count_];
        @memset(list, 0);
        for (cs) |c| {
            const k: u32 = @intCast(std.mem.indexOfScalar(u32, ex[2..][0..ns], c.to).?);
            @memset(list[@intCast(c.lo - lo)..@intCast(c.hi - lo + 1)], k);
        }
        // Compared first: the index has to be right in all of its bits.
        const index = try b.resize(try b.minus(t, x, lo), t, false, b.ptr);
        _ = try b.add(.{ .op = .table, .ty = b.ptr, .a = index, .aux = at });
        b.done = true;
        return true;
    }
    fn constItem(b: *Build, ref: Air.Inst.Ref, t: Ty) Error!i64 {
        return b.numberOf(.fromInterned(ref.toInterned() orelse return no("switch item")), t);
    }
    fn switchOn(b: *Build, i: Air.Inst.Index, x: []const V, ty: Type) Error!void {
        const sw = b.cg.air.unwrapSwitch(i);
        const first = b.nswitch;
        defer b.nswitch = first;
        const base = b.f.nb;
        for (0..sw.cases_len) |_| _ = try b.newBlock();
        const other = try b.newBlock();
        var it = sw.iterateCases();
        if (b.wide(ty) or b.big(ty)) {
            while (it.next()) |c| {
                const to: B = @intCast(base + c.idx);
                for (c.items) |item| try b.onCase(try b.wideTest(.eq, ty, x, try b.get(item)), to);
                for (c.ranges) |r| {
                    const above = try b.wideTest(.gte, ty, x, try b.get(r[0]));
                    const below = try b.wideTest(.lte, ty, x, try b.get(r[1]));
                    try b.onCase(try b.bin(.@"and", .i8, above, below), to);
                }
            }
            try b.goto(other);
        } else {
            const t = try b.one(ty);
            if (!t.isInt() or x.len != 1) return no("switch");
            while (it.next()) |c| {
                const to: B = @intCast(base + c.idx);
                for (c.items) |item| {
                    const n = try b.constItem(item, t);
                    try b.addCase(t, n, n, to);
                }
                for (c.ranges) |r| try b.addCase(t, try b.constItem(r[0], t), try b.constItem(r[1], t), to);
            }
            const v = if (b.loose(ty)) try b.wrap(x[0], t, b.num(ty)) else x[0];
            try b.tree(t, v, runs(b.switches[first..b.nswitch]), other);
        }
        it = sw.iterateCases();
        while (it.next()) |c| {
            b.enter(@intCast(base + c.idx));
            try b.body(c.body);
        }
        b.enter(other);
        try b.body(it.elseBody());
        b.done = true;
    }
    fn onCase(b: *Build, c: V, to: B) Error!void {
        const on = try b.newBlock();
        try b.branch(c, to, on, 0);
        b.enter(on);
    }
    /// A comparison of integers above 64 bits.
    fn wideTest(b: *Build, op: std.math.CompareOperator, ty: Type, x: []const V, y: []const V) Error!V {
        if (b.big(ty)) return b.bigCompare(op, try b.bigNum(ty), x[0], y[0]);
        const n = b.num(ty);
        var p = x[0..2].*;
        var q = y[0..2].*;
        if (b.loose(ty)) {
            p = try b.wrapWide(p, n);
            q = try b.wrapWide(q, n);
        }
        return switch (op) {
            .eq => b.wideEq(.eq, p, q),
            .neq => b.wideEq(.ne, p, q),
            .lt => b.wideLess(n.signed, p, q),
            .gt => b.wideLess(n.signed, q, p),
            .lte => b.imm(.xor, .i8, try b.wideLess(n.signed, q, p), 1),
            .gte => b.imm(.xor, .i8, try b.wideLess(n.signed, p, q), 1),
        };
    }

    fn errPart(b: *Build, ref: Air.Inst.Ref) Error!struct { v: V, t: Ty } {
        const zcu = b.cg.pt.zcu;
        const ty = b.cg.typeOf(ref);
        const x = try b.get(ref);
        const et = try b.one(ty.errorUnionSet(zcu));
        if (b.flat(ty) != null) return .{ .v = x[x.len - 1], .t = et };
        return .{ .v = try b.load(et, x[0], @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu))), .t = et };
    }
    /// The part of a value that begins at part `from`, or the memory at `off`.
    fn sub(b: *Build, i: Air.Inst.Index, whole: Type, x: []const V, ty: Type, from: usize, off: u64) Error!void {
        if (!ty.hasRuntimeBits(b.cg.pt.zcu)) return b.set(i, &.{});
        if (b.flat(whole) != null) {
            const n = b.flat(ty).?.n;
            var r: [Flat.max]V = undefined;
            @memcpy(r[0..n], x[from..][0..n]);
            return b.set(i, r[0..n]);
        }
        if (b.flat(ty) == null) return b.set(i, &.{try b.plus(x[0], @intCast(off))});
        try b.set(i, try b.read(ty, x[0], @intCast(off), false));
    }
    fn isNull(b: *Build, i: Air.Inst.Index, ref: Air.Inst.Ref, ptr: bool, cc: ir.Cc) Error!void {
        const zcu = b.cg.pt.zcu;
        const ty = if (ptr) b.cg.typeOf(ref).childType(zcu) else b.cg.typeOf(ref);
        const x = try b.get(ref);
        const child = ty.optionalChild(zcu);
        const repr = ty.optionalReprIsPayload(zcu);
        const t: Ty = if (!repr) .i8 else (b.flat(ty) orelse return no("optional")).ty[0];
        const off: u64 = if (repr) 0 else child.abiSize(zcu);
        const v = if (ptr or b.flat(ty) == null) try b.load(t, x[0], @intCast(off)) else if (repr) x[0] else x[x.len - 1];
        try b.set(i, &.{try b.cmp(cc, t, v, try b.con(t, 0))});
    }

    fn inlinedBlock(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const x = cg.air.unwrapDbgBlock(i);
        const loc = b.loc;
        const scope = b.scope;
        const inner = if (cg.mod.strip or b.inlined > 0) null else b.f.newScope(.{ .parent = scope, .loc = loc, .func = @backingInt(x.func) });
        if (inner) |to| b.scope = to else b.inlined += 1;
        defer {
            if (inner == null) b.inlined -= 1;
            b.scope = scope;
            b.loc = loc;
        }
        try b.block(i, x.ty, x.body);
    }

    fn loop(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const x = cg.air.unwrapBlock(i);
        const head = try b.newBlock();
        b.target[@backingInt(i)] = .{ .block = head, .slot = none };
        try b.goto(head);
        b.enter(head);
        try b.body(x.body);
    }

    fn loopSwitch(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const data = cg.air.instructions.items(.data)[@backingInt(i)];
        const ty = cg.typeOf(data.pl_op.operand);
        const s = try b.slotOf(ty);
        const head = try b.newBlock();
        b.target[@backingInt(i)] = .{ .block = head, .slot = s };
        try b.write(ty, try b.slotAddr(s), 0, try b.get(data.pl_op.operand), false);
        try b.goto(head);
        b.enter(head);
        try b.switchOn(i, try b.read(ty, try b.slotAddr(s), 0, false), ty);
    }

    fn condBr(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const x = cg.air.unwrapCondBr(i);
        const t = try b.newBlock();
        const e = try b.newBlock();
        const h = x.branch_hints;
        const rare = h.true == .unlikely or h.true == .cold or h.false == .likely;
        const usual = h.true == .likely or h.false == .unlikely or h.false == .cold;
        try b.branch(try b.get1(x.condition), t, e, if (rare) 1 else if (usual) 2 else 0);
        b.enter(t);
        if (h.then_cov == .poi) try b.point();
        try b.body(x.then_body);
        b.enter(e);
        if (h.else_cov == .poi) try b.point();
        try b.body(x.else_body);
        b.done = true;
    }

    fn tryBr(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const x = cg.air.unwrapTry(i);
        const e = try b.errPart(x.error_union);
        const bad = try b.newBlock();
        const ok = try b.newBlock();
        try b.branch(try b.cmp(.ne, e.t, e.v, try b.con(e.t, 0)), bad, ok, 1);
        b.enter(bad);
        try b.point();
        try b.body(x.else_body);
        b.enter(ok);
        const ty = cg.typeOf(x.error_union);
        const p = ty.errorUnionPayload(zcu);
        try b.sub(i, ty, try b.get(x.error_union), p, 0, codegen.errUnionPayloadOffset(p, zcu));
    }

    fn tryPtr(b: *Build, i: Air.Inst.Index) Error!void {
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const x = cg.air.unwrapTryPtr(i);
        const ty = cg.typeOf(x.error_union_ptr).childType(zcu);
        const p = ty.errorUnionPayload(zcu);
        const et = try b.one(ty.errorUnionSet(zcu));
        const at = try b.get1(x.error_union_ptr);
        const e = try b.load(et, at, @intCast(codegen.errUnionErrorOffset(p, zcu)));
        const bad = try b.newBlock();
        const ok = try b.newBlock();
        try b.branch(try b.cmp(.ne, et, e, try b.con(et, 0)), bad, ok, 1);
        b.enter(bad);
        try b.point();
        try b.body(x.else_body);
        b.enter(ok);
        try b.set(i, &.{try b.plus(at, @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
    }

    /// An instruction without bodies. Apart from `body`: the values this keeps on the stack are many,
    /// and not needed once for every level of nested blocks.
    noinline fn inst(b: *Build, i: Air.Inst.Index) Error!void {
        b.doing = b.cg.air.instructions.items(.tag)[@backingInt(i)];
        const cg = b.cg;
        const zcu = cg.pt.zcu;
        const tag = cg.air.instructions.items(.tag)[@backingInt(i)];
        const data = cg.air.instructions.items(.data)[@backingInt(i)];
        switch (tag) {
            .arg => {
                if (b.next_arg == b.nargs) {
                    // Nothing says where they are in a naked function: only its assembly knows.
                    if (zcu.typeToFunc(cg.fn_type).?.cc != .naked) return no("argument place");
                    try b.set(i, &.{});
                    return;
                }
                try b.set(i, b.args[b.next_arg]);
                b.next_arg += 1;
            },
            .add => try b.arith(i, .add, .fadd, false, false),
            .add_optimized => try b.arith(i, .add, .fadd, true, false),
            .add_wrap => try b.arith(i, .add, .fadd, false, true),
            .sub => try b.arith(i, .sub, .fsub, false, false),
            .sub_optimized => try b.arith(i, .sub, .fsub, true, false),
            .sub_wrap => try b.arith(i, .sub, .fsub, false, true),
            .mul => try b.arith(i, .mul, .fmul, false, false),
            .mul_optimized => try b.arith(i, .mul, .fmul, true, false),
            .mul_wrap => try b.arith(i, .mul, .fmul, false, true),
            .div_float => try b.arith(i, .sdiv, .fdiv, false, false),
            .div_float_optimized => try b.arith(i, .sdiv, .fdiv, true, false),
            .bit_and => try b.arith(i, .@"and", .nop, false, false),
            .bit_or => try b.arith(i, .@"or", .nop, false, false),
            .xor => try b.arith(i, .xor, .nop, false, false),
            .div_trunc, .div_trunc_optimized => try b.divide(i, .div),
            .div_exact, .div_exact_optimized => if (b.isFloat(cg.typeOf(data.bin_op.lhs))) try b.arith(i, .sdiv, .fdiv, tag == .div_exact_optimized, false) else try b.divide(i, .div),
            .div_floor, .div_floor_optimized => try b.divide(i, .floor),
            .rem, .rem_optimized => try b.divide(i, .rem),
            .mod, .mod_optimized => try b.divide(i, .mod),
            .min => try b.minMax(i, false),
            .max => try b.minMax(i, true),
            .add_sat => try b.saturate(i, .add),
            .sub_sat => try b.saturate(i, .sub),
            .mul_sat => try b.saturate(i, .mul),
            .shl_sat => try b.shiftSaturate(i),
            .shl, .shl_exact => try b.shift(i, true),
            .shr, .shr_exact => try b.shift(i, false),
            .add_with_overflow, .sub_with_overflow, .mul_with_overflow, .shl_with_overflow => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const ty = cg.typeOf(e.lhs);
                if (b.wide(ty)) {
                    const p = try b.pair(e.lhs);
                    if (tag == .shl_with_overflow) {
                        const n = b.num(ty);
                        const k = try b.amount(e.rhs);
                        const r = try b.wrapWide(try b.wideShift(.shl, p, k), n);
                        return b.set(i, &.{ r[0], r[1], try b.wideEq(.ne, try b.wideShift(if (n.signed) .sar else .shr, r, k), p) });
                    }
                    const r = try b.wideOverflow(switch (tag) {
                        .add_with_overflow => .add,
                        .sub_with_overflow => .sub,
                        else => .mul,
                    }, ty, p, try b.pair(e.rhs));
                    return b.set(i, &.{ r.r[0], r.r[1], r.o });
                }
                if (b.big(ty)) {
                    const n = try b.bigNum(ty);
                    const to = data.ty_pl.ty;
                    const r = try b.fresh(b.tySize(to), b.tyAlign(to));
                    const p = try b.get1(e.lhs);
                    const o = if (tag == .shl_with_overflow) blk: {
                        const k = try b.amount(e.rhs);
                        const w = try b.bigShift(.shl, ty, n, p, k);
                        try b.copy(r, @intCast(to.structFieldOffset(0, zcu)), w, 0, b.tySize(ty), b.multiple(ty));
                        break :blk try b.bigCompare(.neq, n, try b.bigShift(if (n.signed) .sar else .shr, ty, n, w, k), p);
                    } else blk: {
                        const flag = try b.fresh(4, .@"4");
                        _ = try b.limbs(switch (tag) {
                            .add_with_overflow => if (n.signed) "__addoei4" else "__uaddoei4",
                            .sub_with_overflow => if (n.signed) "__suboei4" else "__usuboei4",
                            else => if (n.signed) "__muloei4" else "__umuloei4",
                        }, .void, &.{ .{ .p = try b.plus(r, @intCast(to.structFieldOffset(0, zcu))) }, .{ .p = p }, .{ .p = try b.get1(e.rhs) }, .{ .n = n.bits }, .{ .p = flag } });
                        _ = try b.filled(ty, n, try b.plus(r, @intCast(to.structFieldOffset(0, zcu))));
                        break :blk try b.cmp(.ne, .i32, try b.load(.i32, flag, 0), try b.con(.i32, 0));
                    };
                    try b.store(.i8, r, @intCast(to.structFieldOffset(1, zcu)), o);
                    return b.set(i, &.{r});
                }
                const x = try b.get1(e.lhs);
                var r: Over = undefined;
                if (tag == .shl_with_overflow) {
                    const t = try b.one(ty);
                    if (t.isVec()) return no("vector shift");
                    const n = b.num(ty);
                    const y = try b.resize(try b.get1(e.rhs), try b.one(cg.typeOf(e.rhs)), false, t);
                    r.r = try b.wrap(try b.bin(.shl, t, x, y), t, n);
                    r.o = try b.cmp(.ne, t, try b.bin(if (n.signed) .sar else .shr, t, r.r, y), x);
                } else r = try b.overflow(switch (tag) {
                    .add_with_overflow => .add,
                    .sub_with_overflow => .sub,
                    else => .mul,
                }, ty, x, try b.get1(e.rhs));
                // Fields in index order, as `flatten` names them.
                try b.set(i, &.{ r.r, r.o });
            },
            .ptr_add, .ptr_sub => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const pty = cg.typeOf(e.lhs);
                const size = pty.indexableElem(zcu).abiSize(zcu);
                const p = try b.slicePtr(e.lhs);
                var x = try b.element(p, e.rhs, size);
                if (tag == .ptr_sub) {
                    if (x.i == none) x.o = -x.o else {
                        const y = if (x.s == 0) x.i else try b.imm(.shl, b.ptr, x.i, x.s);
                        return b.set(i, &.{try b.bin(.sub, b.ptr, p, y)});
                    }
                }
                try b.set(i, &.{try b.addrOf(x)});
            },
            .alloc, .ret_ptr => {
                if (tag == .ret_ptr and b.ret_ptr != none) return b.set(i, &.{b.ret_ptr});
                const c = data.ty.childType(zcu);
                const p = try b.fresh(c.abiSize(zcu), data.ty.ptrAlignment(zcu));
                b.mark(p, c);
                try b.set(i, &.{p});
            },
            .not => {
                const ty = cg.typeOf(data.ty_op.operand);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    return b.set(i, &try b.wrapWide(.{ try b.un(.not, .i64, x[0]), try b.un(.not, .i64, x[1]) }, b.num(ty)));
                }
                if (b.big(ty)) return b.set(i, &.{try b.bigUn("__notei4", ty, try b.bigNum(ty), try b.get1(data.ty_op.operand))});
                if (b.boolLanes(ty)) return b.notLanes(i, data.ty_op.operand);
                const t = try b.laneTy(ty);
                if (t.isVec()) return b.setLanes(i, ty, try b.flipLanes(t, try b.lanes(data.ty_op.operand)));
                const x = try b.get1(data.ty_op.operand);
                if (ty.zigTypeTag(zcu) == .bool) return b.set(i, &.{try b.imm(.xor, .i8, x, 1)});
                try b.set(i, &.{try b.wrap(try b.un(.not, t, x), t, b.num(ty))});
            },
            .bit_cast, .ptr_cast, .ptr_from_int, .int_from_ptr, .error_cast, .error_from_int, .int_from_error => try b.cast(i, data.ty_op.ty, data.ty_op.operand),
            .freeze => {
                // Any value will do, but it must be one of the type.
                const ty = cg.typeOf(data.un_op);
                const x = try b.get(data.un_op);
                if (ty.zigTypeTag(zcu) == .vector) {
                    const e = ty.childType(zcu);
                    const size = e.abiSize(zcu);
                    if (e.toIntern() == .bool_type or !e.isAbiInt(zcu) or e.intInfo(zcu).bits == size * 8) return b.set(i, x);
                    if (!b.likeArray(ty)) return no("freeze of a vector");
                    // One by one in memory.
                    const t = try b.fresh(b.tySize(ty), b.tyAlign(ty));
                    try b.write(ty, t, 0, x, false);
                    for (0..ty.vectorLen(zcu)) |k| {
                        const at: i64 = @intCast(k * size);
                        const y = try b.read(e, t, at, false);
                        if (b.wide(e)) {
                            try b.write(e, t, at, &try b.wrapWide(y[0..2].*, b.num(e)), false);
                        } else if (b.flat(e)) |fe| {
                            try b.write(e, t, at, &.{try b.wrap(y[0], fe.ty[0], b.num(e))}, false);
                        } else return no("freeze of a vector");
                    }
                    return b.set(i, if (b.flat(ty) == null) &.{t} else try b.read(ty, t, 0, false));
                }
                const fl = b.flat(ty) orelse return b.set(i, x);
                if (b.wide(ty)) return b.set(i, &try b.wrapWide(x[0..2].*, b.num(ty)));
                if (fl.n == 1 and fl.ty[0].isInt()) return b.set(i, &.{try b.wrap(x[0], fl.ty[0], b.num(ty))});
                try b.set(i, x);
            },
            .union_from_enum => {
                const to = data.ty_op.ty;
                if (b.flat(to) == null) return no("union");
                try b.cast(i, to, data.ty_op.operand);
            },
            .repeat => try b.goto(b.target[@backingInt(data.repeat.loop_inst)].block),
            .br => {
                const t = b.target[@backingInt(data.br.block_inst)];
                if (t.slot != none) {
                    if (!b.isUndef(data.br.operand)) {
                        const x = try b.get(data.br.operand);
                        try b.write(cg.typeOf(data.br.operand), try b.slotAddr(t.slot), 0, x, false);
                    }
                }
                try b.goto(t.block);
            },
            .switch_dispatch => {
                const t = b.target[@backingInt(data.br.block_inst)];
                try b.write(cg.typeOf(data.br.operand), try b.slotAddr(t.slot), 0, try b.get(data.br.operand), false);
                try b.goto(t.block);
            },
            .trap => {
                _ = try b.add(.{ .op = .trap });
                b.done = true;
            },
            .breakpoint => {
                try b.set(i, &.{});
                // It has no instruction for this that a program goes on after.
                if (cg.arch == .wasm) return;
                const r = try b.emitCall(.auto, try b.number(.breakpoint), none, &.{}, &.{}, 0, &.{});
                b.f.call(r[0]).gp_clobber = 0;
                b.f.call(r[0]).sse_clobber = 0;
            },
            .assembly => try b.assembly(i),
            .legalize_compiler_rt_call => {
                const x = cg.air.unwrapCompilerRtCall(i);
                if (x.args.len > 4) return no("many arguments");
                var types: [4]Type = undefined;
                var vals: [4][]const V = undefined;
                for (x.args, types[0..x.args.len], vals[0..x.args.len]) |a, *t, *v| {
                    t.* = cg.typeOf(a);
                    v.* = try b.get(a);
                }
                try b.set(i, try b.runtime(x.func, types[0..x.args.len], vals[0..x.args.len]));
            },
            .unreach => {
                _ = try b.add(.{ .op = .unreach });
                b.done = true;
            },
            .call, .call_never_tail => try b.call(i, .normal),
            .call_never_inline => try b.call(i, .alone),
            .clz => try b.countBits(i, .clz),
            .ctz => try b.countBits(i, .ctz),
            .popcount => try b.countBits(i, .popcnt),
            .byte_swap => {
                const ty = cg.typeOf(data.ty_op.operand);
                const n = b.num(ty);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    const w: [2]V = .{ try b.swapBytes(.i64, x[1]), try b.swapBytes(.i64, x[0]) };
                    if (n.bits == 128) return b.set(i, &w);
                    return b.set(i, &try b.wideShift(if (n.signed) .sar else .shr, w, try b.con(.i64, 128 - @as(i64, n.bits))));
                }
                if (b.big(ty)) return b.set(i, &.{try b.bigSwap(ty, try b.get1(data.ty_op.operand))});
                const t = try b.one(ty);
                if (t.isVec()) return no("byte swap");
                const x = try b.get1(data.ty_op.operand);
                if (n.bits != t.bits()) {
                    const w = try b.swapBytes(.i64, try b.resize(x, t, false, .i64));
                    return b.set(i, &.{try b.resize(try b.imm(if (n.signed) .sar else .shr, .i64, w, 64 - @as(i64, n.bits)), .i64, false, t)});
                }
                if (t == .i8) return b.set(i, &.{x});
                if (t != .i16) return b.set(i, &.{try b.swapBytes(t, x)});
                const w = try b.swapBytes(.i32, try b.resize(x, .i16, false, .i32));
                try b.set(i, &.{try b.resize(try b.imm(.shr, .i32, w, 16), .i32, false, .i16)});
            },
            .bit_reverse => {
                const ty = cg.typeOf(data.ty_op.operand);
                const n = b.num(ty);
                const down: ir.Op = if (n.signed) .sar else .shr;
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    const w: [2]V = .{ try b.reverse(x[1]), try b.reverse(x[0]) };
                    return b.set(i, &try b.wideShift(down, w, try b.con(.i64, 128 - @as(i64, n.bits))));
                }
                if (b.big(ty)) return b.set(i, &.{try b.bigUn("__bitreverseei4", ty, try b.bigNum(ty), try b.get1(data.ty_op.operand))});
                const t = try b.one(ty);
                if (t.isVec()) return no("bit reversal");
                const w = try b.reverse(try b.resize(try b.get1(data.ty_op.operand), t, false, .i64));
                try b.set(i, &.{try b.resize(try b.imm(down, .i64, w, 64 - @as(i64, n.bits)), .i64, false, t)});
            },
            .tag_name => try b.tagName(i, data.un_op),
            .is_named_enum_value => try b.set(i, &.{try b.named(data.un_op)}),
            .error_set_has_value => try b.set(i, &.{try b.errorIn(data.ty_op.ty, data.ty_op.operand)}),
            .cmp_lte_errors_len => {
                // How many errors there are stands in front of their names.
                const t = try b.one(cg.typeOf(data.un_op));
                if (cg.arch == .wasm) {
                    // "Called", the table gives how many there are with the one that is none.
                    const id = try b.number(.{ .lazy = .anyerror_type });
                    const all = (try b.emitCall(.auto, id, none, &.{}, &.{}, 0, &.{.{ .loc = ir.Loc.gp(0), .off = 0, .ty = .i32 }}))[0];
                    return b.set(i, &.{try b.cmp(.ult, .i32, try b.resize(try b.get1(data.un_op), t, false, .i32), all)});
                }
                const n = try b.load(.i32, try b.symbol(.{ .lazy = .anyerror_type }, 0), 0);
                try b.set(i, &.{try b.cmp(.ule, .i32, try b.resize(try b.get1(data.un_op), t, false, .i32), n)});
            },
            .legalize_vec_elem_val => {
                const ty = cg.typeOf(data.bin_op.lhs);
                if (b.ofBits(ty)) return b.set(i, &.{try b.readBit(ty, try b.inMemory(ty, try b.get(data.bin_op.lhs)), data.bin_op.rhs)});
                if (!b.likeArray(ty)) return no("vector element");
                const ety = ty.childType(zcu);
                try b.readElement(i, ety, try b.element(try b.inMemory(ty, try b.get(data.bin_op.lhs)), data.bin_op.rhs, ety.abiSize(zcu)), false);
            },
            .legalize_vec_store_elem => {
                try b.set(i, &.{});
                const pty = cg.typeOf(data.pl_op.operand);
                const ty = pty.childType(zcu);
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                if (b.isUndef(e.rhs)) return;
                if (b.ofBits(ty) and !pty.isVolatilePtr(zcu)) return b.writeBit(ty, try b.get1(data.pl_op.operand), e.lhs, try b.get1(e.rhs));
                if (!b.likeArray(ty) or pty.isVolatilePtr(zcu)) return no("vector element");
                const ety = ty.childType(zcu);
                const p = try b.addrOf(try b.element(try b.get1(data.pl_op.operand), e.lhs, ety.abiSize(zcu)));
                try b.write(ety, p, 0, try b.get(e.rhs), false);
            },
            .ret_addr => {
                const x = try b.add(.{ .op = .frame, .ty = b.ptr, .imm = 0 });
                if (cg.mod.branches().sign == .none) return b.set(i, &.{x});
                // ARM64: the signature is above the address, whose bit 55 says what belongs there.
                const high = try b.imm(.sar, b.ptr, try b.imm(.shl, b.ptr, x, 8), 63);
                try b.set(i, &.{try b.bin(
                    .@"or",
                    b.ptr,
                    try b.imm(.shl, b.ptr, high, 48),
                    try b.imm(.shr, b.ptr, try b.imm(.shl, b.ptr, x, 16), 16),
                )});
            },
            .frame_addr => try b.set(i, &.{try b.add(.{ .op = .frame, .ty = b.ptr, .imm = 1 })}),
            .error_name => {
                // Where each name begins, by number; each ends with a zero byte.
                const t = try b.one(cg.typeOf(data.un_op));
                const p = try b.symbol(.{ .lazy = .anyerror_type }, 0);
                const at = try b.resize(try b.get1(data.un_op), t, false, b.ptr);
                if (cg.arch == .wasm) return b.set(i, &try b.sliceAt(p, at));
                const from = try b.resize(try b.add(.{ .op = .load, .ty = .i32, .a = p, .b = at, .scale = 2, .imm = 0 }), .i32, false, b.ptr);
                const to = try b.resize(try b.add(.{ .op = .load, .ty = .i32, .a = p, .b = at, .scale = 2, .imm = 4 }), .i32, false, b.ptr);
                try b.set(i, &.{ try b.bin(.add, b.ptr, p, from), try b.imm(.sub, b.ptr, try b.bin(.sub, b.ptr, to, from), 1) });
            },
            .atomic_load => {
                const pty = cg.typeOf(data.atomic_load.ptr);
                try b.plainPointer(pty);
                const ty = pty.childType(zcu);
                if (!ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                if (try b.atomWide(ty)) return b.set(i, &try b.load16(try b.get1(data.atomic_load.ptr), data.atomic_load.order));
                const t = try b.atom(ty);
                if (b.watched) {
                    const w = (try b.atomWatched(.load, t.size(), try b.get1(data.atomic_load.ptr), &.{}, &.{data.atomic_load.order}))[0];
                    return b.set(i, &.{try b.rebit(w, t, try b.one(ty))});
                }
                const ordered = switch (data.atomic_load.order) {
                    .unordered, .monotonic => b.inHalves(t),
                    else => true,
                };
                const x = try b.add(.{ .op = .load, .ty = t, .a = try b.get1(data.atomic_load.ptr), .flags = .{ .@"volatile" = true, .ordered = ordered } });
                if (ordered) try b.fence(false);
                try b.set(i, &.{try b.rebit(x, t, try b.one(ty))});
            },
            .atomic_store_unordered => try b.atomicStore(i, .unordered),
            .atomic_store_monotonic => try b.atomicStore(i, .monotonic),
            .atomic_store_release => try b.atomicStore(i, .release),
            .atomic_store_seq_cst => try b.atomicStore(i, .seq_cst),
            .atomic_rmw => try b.atomicRmw(i),
            .cmpxchg_weak, .cmpxchg_strong => try b.compareSwap(i),
            .round => try b.floatFn(i, .__roundh, data.un_op),
            .sin => try b.floatFn(i, .__sinh, data.un_op),
            .cos => try b.floatFn(i, .__cosh, data.un_op),
            .tan => try b.floatFn(i, .__tanh, data.un_op),
            .exp => try b.floatFn(i, .__exph, data.un_op),
            .exp2 => try b.floatFn(i, .__exp2h, data.un_op),
            .log => try b.floatFn(i, .__logh, data.un_op),
            .log2 => try b.floatFn(i, .__log2h, data.un_op),
            .log10 => try b.floatFn(i, .__log10h, data.un_op),
            .sqrt => {
                const ty = cg.typeOf(data.un_op);
                if (b.oddFloat(ty) or (!cg.can.sqrt and ty.isRuntimeFloat())) return b.floatFn(i, .__sqrth, data.un_op);
                const t = try b.one(ty);
                try b.set(i, &.{try b.un(.fsqrt, t, try b.get1(data.un_op))});
            },
            .floor, .ceil, .trunc_float => {
                const ty = cg.typeOf(data.un_op);
                if (b.oddFloat(ty)) return b.floatFn(i, if (tag == .floor) .__floorh else if (tag == .ceil) .__ceilh else .__trunch, data.un_op);
                const t = try b.one(ty);
                try b.set(i, &.{try b.round(ty, t, try b.get1(data.un_op), if (tag == .floor) 1 else if (tag == .ceil) 2 else 3)});
            },
            .neg, .neg_optimized => {
                const ty = cg.typeOf(data.un_op);
                if (b.oddFloat(ty)) return b.set(i, try b.onSign(ty, try b.get(data.un_op), .xor));
                const t = try b.laneTy(ty);
                if (t.isVec()) return b.setLanes(i, ty, try b.signLanes(t, try b.lanes(data.un_op), false));
                try b.set(i, &.{try b.un(.fneg, t, try b.get1(data.un_op))});
            },
            .abs => {
                const ty = cg.typeOf(data.ty_op.operand);
                if (b.wide(ty)) {
                    const x = try b.pair(data.ty_op.operand);
                    return b.set(i, &try b.selWide(try b.negative(x), try b.negWide(x), x));
                }
                if (b.oddFloat(ty)) return b.set(i, try b.onSign(ty, try b.get(data.ty_op.operand), .@"and"));
                if (b.big(ty)) return b.set(i, &.{try b.bigUn("__absei4", ty, try b.bigNum(ty), try b.get1(data.ty_op.operand))});
                const t = try b.laneTy(ty);
                if (t.isVec()) return b.setLanes(i, ty, try b.signLanes(t, try b.lanes(data.ty_op.operand), true));
                const x = try b.get1(data.ty_op.operand);
                if (t.isFloat()) return b.set(i, &.{try b.un(.fabs, t, x)});
                const neg = try b.un(.neg, t, x);
                try b.set(i, &.{try b.sel(t, try b.cmp(.slt, t, x, try b.con(t, 0)), neg, x)});
            },
            .cmp_vector, .cmp_vector_optimized => try b.compareLanes(i),
            .cmp_lt, .cmp_lt_optimized => try b.compare(i, .lt),
            .cmp_lte, .cmp_lte_optimized => try b.compare(i, .lte),
            .cmp_eq, .cmp_eq_optimized => try b.compare(i, .eq),
            .cmp_gte, .cmp_gte_optimized => try b.compare(i, .gte),
            .cmp_gt, .cmp_gt_optimized => try b.compare(i, .gt),
            .cmp_neq, .cmp_neq_optimized => try b.compare(i, .neq),
            .dbg_stmt => if (b.inlined == 0) {
                const at: ir.Place = .{ .line = data.dbg_stmt.line, .column = data.dbg_stmt.column, .scope = b.scope };
                if (b.loc == 0 or !std.meta.eql(b.f.places[b.loc - 1], at)) b.loc = b.f.newPlace(at) orelse b.loc;
            },
            .dbg_empty_stmt => {},
            .prefetch => try b.prefetch(data.prefetch),
            .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => try b.nameVar(tag, data.pl_op.operand, @fromBackingInt(@intCast(data.pl_op.payload))),
            .is_null => try b.isNull(i, data.un_op, false, .eq),
            .is_non_null => try b.isNull(i, data.un_op, false, .ne),
            .is_null_ptr => try b.isNull(i, data.un_op, true, .eq),
            .is_non_null_ptr => try b.isNull(i, data.un_op, true, .ne),
            .is_err, .is_non_err => {
                const e = try b.errPart(data.un_op);
                try b.set(i, &.{try b.cmp(if (tag == .is_err) .ne else .eq, e.t, e.v, try b.con(e.t, 0))});
            },
            .is_err_ptr, .is_non_err_ptr => {
                const ty = cg.typeOf(data.un_op).childType(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                const e = try b.load(et, try b.get1(data.un_op), @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu)));
                try b.set(i, &.{try b.cmp(if (tag == .is_err_ptr) .ne else .eq, et, e, try b.con(et, 0))});
            },
            .load => {
                const pty = cg.typeOf(data.ty_op.operand);
                if (b.flashOf(pty)) |space| if (data.ty_op.ty.hasRuntimeBits(zcu)) {
                    const info = pty.ptrInfo(zcu);
                    if (info.packed_offset.host_size != 0 or info.flags.vector_index != .none) return no("packed pointer");
                    return b.set(i, try b.readFlash(data.ty_op.ty, space, try b.get1(data.ty_op.operand), pty.isVolatilePtr(zcu)));
                };
                if (try b.bitOf(pty)) |k| return b.set(i, &.{try b.loadBit(try b.get1(data.ty_op.operand), k, pty.isVolatilePtr(zcu))});
                const off = try b.within(pty);
                if (!data.ty_op.ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                b.rough = b.isRough(pty);
                b.setNear(pty);
                defer {
                    b.rough = false;
                    b.near = 0;
                }
                try b.set(i, try b.read(data.ty_op.ty, try b.get1(data.ty_op.operand), off, pty.isVolatilePtr(zcu)));
            },
            .store, .store_safe => {
                try b.set(i, &.{});
                const pty = cg.typeOf(data.bin_op.lhs);
                if (try b.bitOf(pty)) |k| {
                    if (!b.isUndef(data.bin_op.rhs)) try b.storeBit(try b.get1(data.bin_op.lhs), k, try b.get1(data.bin_op.rhs), pty.isVolatilePtr(zcu));
                    return;
                }
                const off = try b.within(pty);
                const ty = cg.typeOf(data.bin_op.rhs);
                if (!ty.hasRuntimeBits(zcu)) return;
                const p = try b.plus(try b.get1(data.bin_op.lhs), off);
                if (b.isUndef(data.bin_op.rhs)) {
                    if (tag == .store_safe) _ = try b.libcall("memset", &.{ p, try b.con(b.cInt(), 0xaa), try b.con(b.ptr, @intCast(ty.abiSize(zcu))) });
                    return;
                }
                const x = try b.get(data.bin_op.rhs);
                b.rough = b.isRough(pty);
                b.setNear(pty);
                defer {
                    b.rough = false;
                    b.near = 0;
                }
                try b.write(ty, p, 0, x, pty.isVolatilePtr(zcu));
            },
            .ret => try b.finish(cg.typeOf(data.un_op), try b.get(data.un_op), none),
            .ret_safe => {
                const ty = cg.typeOf(data.un_op);
                if (!b.isUndef(data.un_op) or !ty.hasRuntimeBits(zcu)) return b.finish(ty, try b.get(data.un_op), none);
                // Seen as such by whoever reads it.
                const p = if (b.ret_ptr != none) b.ret_ptr else try b.fresh(ty.abiSize(zcu), b.tyAlign(ty));
                _ = try b.libcall("memset", &.{ p, try b.con(b.cInt(), 0xaa), try b.con(b.ptr, @intCast(ty.abiSize(zcu))) });
                try b.finish(ty, &.{}, p);
            },
            .ret_load => try b.finish(cg.typeOf(data.un_op).childType(zcu), &.{}, try b.get1(data.un_op)),
            .fptrunc, .fpext => {
                const from = cg.typeOf(data.ty_op.operand);
                const to = data.ty_op.ty;
                if (!to.isRuntimeFloat()) return no("vector conversion");
                if (b.oddFloat(from) or b.oddFloat(to)) return b.set(i, try b.floatResize(to, from, try b.get(data.ty_op.operand)));
                const t = try b.one(to);
                const ft = try b.one(from);
                if (ft == t) return b.set(i, try b.get(data.ty_op.operand));
                try b.set(i, &.{try b.conv(if (tag == .fptrunc) .fptrunc else .fpext, t, ft, try b.get1(data.ty_op.operand))});
            },
            .int_cast => try b.intCast(i, false),
            .trunc => try b.intCast(i, true),
            .optional_payload => {
                const ty = cg.typeOf(data.ty_op.operand);
                try b.sub(i, ty, try b.get(data.ty_op.operand), ty.optionalChild(zcu), 0, 0);
            },
            .optional_payload_ptr => try b.set(i, &.{try b.get1(data.ty_op.operand)}),
            .optional_payload_ptr_set => {
                const p = try b.get1(data.ty_op.operand);
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                if (!ty.optionalReprIsPayload(zcu)) try b.store(.i8, p, @intCast(ty.optionalChild(zcu).abiSize(zcu)), try b.con(.i8, 1));
                try b.set(i, &.{p});
            },
            .wrap_optional => {
                const to = data.ty_op.ty;
                const from = cg.typeOf(data.ty_op.operand);
                const x = try b.get(data.ty_op.operand);
                const fl = b.flat(to) orelse {
                    const p = try b.fresh(to.abiSize(zcu), b.tyAlign(to));
                    try b.write(from, p, 0, x, false);
                    if (!to.optionalReprIsPayload(zcu)) try b.store(.i8, p, @intCast(from.abiSize(zcu)), try b.con(.i8, 1));
                    return b.set(i, &.{p});
                };
                var r: [Flat.max]V = undefined;
                @memcpy(r[0..x.len], x);
                if (fl.n > x.len) r[x.len] = try b.con(.i8, 1);
                try b.set(i, r[0..fl.n]);
            },
            .unwrap_errunion_payload => {
                const ty = cg.typeOf(data.ty_op.operand);
                const p = ty.errorUnionPayload(zcu);
                try b.sub(i, ty, try b.get(data.ty_op.operand), p, 0, codegen.errUnionPayloadOffset(p, zcu));
            },
            .unwrap_errunion_err => try b.set(i, &.{(try b.errPart(data.ty_op.operand)).v}),
            .unwrap_errunion_payload_ptr => {
                const p = cg.typeOf(data.ty_op.operand).childType(zcu).errorUnionPayload(zcu);
                try b.set(i, &.{try b.plus(try b.get1(data.ty_op.operand), @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
            },
            .unwrap_errunion_err_ptr => {
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                try b.set(i, &.{try b.load(et, try b.get1(data.ty_op.operand), @intCast(codegen.errUnionErrorOffset(ty.errorUnionPayload(zcu), zcu)))});
            },
            .errunion_payload_ptr_set => {
                const ty = cg.typeOf(data.ty_op.operand).childType(zcu);
                const p = ty.errorUnionPayload(zcu);
                const et = try b.one(ty.errorUnionSet(zcu));
                const at = try b.get1(data.ty_op.operand);
                try b.store(et, at, @intCast(codegen.errUnionErrorOffset(p, zcu)), try b.con(et, 0));
                try b.set(i, &.{try b.plus(at, @intCast(codegen.errUnionPayloadOffset(p, zcu)))});
            },
            .wrap_errunion_payload, .wrap_errunion_err => {
                const to = data.ty_op.ty;
                const p = to.errorUnionPayload(zcu);
                const et = try b.one(to.errorUnionSet(zcu));
                const x = try b.get(data.ty_op.operand);
                const good = tag == .wrap_errunion_payload;
                const e = if (good) try b.con(et, 0) else x[0];
                const fl = b.flat(to) orelse {
                    const m = try b.fresh(to.abiSize(zcu), b.tyAlign(to));
                    if (good) try b.write(p, m, @intCast(codegen.errUnionPayloadOffset(p, zcu)), x, false);
                    try b.store(et, m, @intCast(codegen.errUnionErrorOffset(p, zcu)), e);
                    return b.set(i, &.{m});
                };
                var r: [Flat.max]V = undefined;
                for (r[0 .. fl.n - 1], fl.ty[0 .. fl.n - 1], 0..) |*y, t, k| y.* = if (good) x[k] else try b.con(t, 0);
                r[fl.n - 1] = e;
                try b.set(i, r[0..fl.n]);
            },
            .struct_field_ptr => {
                const e = cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                try b.fieldPtr(i, data.ty_pl.ty, e.struct_operand, e.field_index);
            },
            .struct_field_ptr_index_0 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 0),
            .struct_field_ptr_index_1 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 1),
            .struct_field_ptr_index_2 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 2),
            .struct_field_ptr_index_3 => try b.fieldPtr(i, data.ty_op.ty, data.ty_op.operand, 3),
            .agg_field_val => {
                const e = cg.air.extraData(Air.StructField, data.ty_pl.payload).data;
                const ty = cg.typeOf(e.struct_operand);
                const fty = data.ty_pl.ty;
                if (ty.containerLayout(zcu) == .@"bitpack") return no("packed field");
                if (!fty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                var at: usize = 0;
                if (ty.zigTypeTag(zcu) == .@"struct" and b.flat(ty) != null) {
                    for (0..e.field_index) |k| if (!ty.structFieldIsComptime(k, zcu)) {
                        at += b.flat(ty.fieldType(k, zcu)).?.n;
                    };
                }
                try b.sub(i, ty, try b.get(e.struct_operand), fty, at, ty.structFieldOffset(e.field_index, zcu));
            },
            .set_union_tag => {
                try b.set(i, &.{});
                const ty = cg.typeOf(data.bin_op.lhs).childType(zcu);
                const l = ty.unionGetLayout(zcu);
                if (l.tag_size == 0) return;
                const tty = cg.typeOf(data.bin_op.rhs);
                try b.write(tty, try b.get1(data.bin_op.lhs), @intCast(l.tagOffset()), try b.get(data.bin_op.rhs), false);
            },
            .get_union_tag => {
                const ty = cg.typeOf(data.ty_op.operand);
                const l = ty.unionGetLayout(zcu);
                if (l.tag_size == 0) return b.set(i, &.{});
                try b.sub(i, ty, try b.get(data.ty_op.operand), data.ty_op.ty, 0, l.tagOffset());
            },
            .slice => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const p = try b.get1(e.lhs);
                try b.set(i, &.{ p, try b.get1(e.rhs) });
            },
            .slice_len => try b.set(i, &.{(try b.get(data.ty_op.operand))[1]}),
            .slice_ptr => try b.set(i, &.{(try b.get(data.ty_op.operand))[0]}),
            .ptr_slice_len_ptr => try b.set(i, &.{try b.plus(try b.get1(data.ty_op.operand), b.ptr.size())}),
            .ptr_slice_ptr_ptr => try b.set(i, &.{try b.get1(data.ty_op.operand)}),
            .slice_elem_val, .ptr_elem_val => {
                const pty = cg.typeOf(data.bin_op.lhs);
                const ety = pty.indexableElem(zcu);
                if (!ety.hasRuntimeBits(zcu)) return b.set(i, &.{});
                if (b.flashOf(if (pty.isSlice(zcu)) pty.slicePtrFieldType(zcu) else pty)) |space| {
                    const at = try b.addrOf(try b.element(try b.slicePtr(data.bin_op.lhs), data.bin_op.rhs, ety.abiSize(zcu)));
                    return b.set(i, try b.readFlash(ety, space, at, pty.isVolatilePtr(zcu)));
                }
                b.rough = b.isRough(pty);
                const one_ = if (pty.isSlice(zcu)) pty.slicePtrFieldType(zcu) else pty;
                if (one_.childType(zcu).toIntern() == ety.toIntern()) b.setNear(one_) else if (cg.can.strict) {
                    // A pointer to an array.
                    const al = one_.ptrAlignment(zcu);
                    if (al.compareStrict(.lt, ety.abiAlignment(zcu))) b.near = @intCast(al.toByteUnits() orelse 1);
                }
                defer {
                    b.rough = false;
                    b.near = 0;
                }
                try b.readElement(i, ety, try b.element(try b.slicePtr(data.bin_op.lhs), data.bin_op.rhs, ety.abiSize(zcu)), pty.isVolatilePtr(zcu));
            },
            .slice_elem_ptr, .ptr_elem_ptr => {
                const e = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
                const pty = cg.typeOf(e.lhs);
                // Its type says which element: the pointer stays the vector's.
                if (data.ty_pl.ty.ptrInfo(zcu).flags.vector_index != .none) return b.set(i, &.{try b.slicePtr(e.lhs)});
                const ety = pty.indexableElem(zcu);
                try b.set(i, &.{try b.addrOf(try b.element(try b.slicePtr(e.lhs), e.rhs, ety.abiSize(zcu)))});
            },
            .array_elem_val => {
                const ty = cg.typeOf(data.bin_op.lhs);
                const ety = ty.childType(zcu);
                if (!ety.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const x = try b.get(data.bin_op.lhs);
                if (ty.zigTypeTag(zcu) == .vector) {
                    if (b.ofBits(ty)) return b.set(i, &.{try b.readBit(ty, try b.inMemory(ty, x), data.bin_op.rhs)});
                    if (!b.likeArray(ty)) return no("vector element");
                    if (b.vecTy(ty)) |t| if (t.elem().size() >= 4) if (b.f.constOf(try b.get1(data.bin_op.rhs))) |k| return b.set(i, &.{try b.add(.{ .op = .extract, .ty = t.elem(), .from = t, .a = x[0], .imm = k })});
                }
                try b.readElement(i, ety, try b.element(try b.inMemory(ty, x), data.bin_op.rhs, ety.abiSize(zcu)), false);
            },
            .array_to_slice => {
                const p = try b.get1(data.ty_op.operand);
                const n = cg.typeOf(data.ty_op.operand).childType(zcu).arrayLen(zcu);
                try b.set(i, &.{ p, try b.con(b.ptr, @intCast(n)) });
            },
            .int_from_float, .int_from_float_optimized => {
                const to = data.ty_op.ty;
                const own = cg.typeOf(data.ty_op.operand);
                if (!own.isRuntimeFloat()) return no("vector conversion");
                if (!to.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const from: Type = if (b.halves(own)) .f32 else own;
                const float = try b.floatResize(from, own, try b.get(data.ty_op.operand));
                if (b.oddFloat(from) or b.wide(to) or b.big(to) or b.farInt(b.num(to))) return b.set(i, try b.libInt(to, from, float));
                const t = try b.one(to);
                const ft = try b.one(from);
                const n = b.num(to);
                const x = float[0];
                if (n.bits == 64 and !n.signed) {
                    // Above 2^63: less that, and the bit put back.
                    const two63 = try b.con(ft, if (ft == .f32) 0x5f000000 else 0x43e0000000000000);
                    const high = try b.add(.{ .op = .fcmp, .ty = ft, .cc = .uge, .a = x, .b = two63 });
                    const lo = try b.conv(.fptosi, .i64, ft, x);
                    const hi = try b.conv(.fptosi, .i64, ft, try b.bin(.fsub, ft, x, two63));
                    return b.set(i, &.{try b.sel(.i64, high, try b.imm(.xor, .i64, hi, std.math.minInt(i64)), lo)});
                }
                const w: Ty = if (n.bits > 32 or (n.bits == 32 and !n.signed)) .i64 else .i32;
                try b.set(i, &.{try b.resize(try b.conv(.fptosi, w, ft, x), w, true, t)});
            },
            .float_from_int => {
                const from = cg.typeOf(data.ty_op.operand);
                const own = data.ty_op.ty;
                if (!own.isRuntimeFloat()) return no("vector conversion");
                // An integer that an f32 rounds is more than an f16 holds.
                const to: Type = if (b.halves(own)) .f32 else own;
                if (!from.hasRuntimeBits(zcu)) {
                    const fl = b.flat(to).?;
                    var r: [Flat.max]V = undefined;
                    for (r[0..fl.n], fl.ty[0..fl.n]) |*v, t| v.* = try b.con(t, 0);
                    return b.set(i, try b.floatResize(own, to, r[0..fl.n]));
                }
                if (b.oddFloat(to) or b.wide(from) or b.big(from) or b.farInt(b.num(from))) return b.set(i, try b.floatResize(own, to, try b.libFloat(to, from, try b.get(data.ty_op.operand))));
                const t = try b.one(to);
                const ft = try b.one(from);
                const n = b.num(from);
                const x = try b.get1(data.ty_op.operand);
                if (n.bits == 64 and !n.signed) {
                    const half = try b.bin(.@"or", .i64, try b.imm(.shr, .i64, x, 1), try b.imm(.@"and", .i64, x, 1));
                    const h = try b.conv(.sitofp, t, .i64, half);
                    const lo = try b.conv(.sitofp, t, .i64, x);
                    return b.set(i, try b.floatResize(own, to, &.{try b.sel(t, try b.cmp(.slt, .i64, x, try b.con(.i64, 0)), try b.bin(.fadd, t, h, h), lo)}));
                }
                const w: Ty = if (n.bits > 32 or (n.bits == 32 and !n.signed)) .i64 else .i32;
                try b.set(i, try b.floatResize(own, to, &.{try b.conv(.sitofp, t, w, try b.resize(x, ft, n.signed, w))}));
            },
            .reduce, .reduce_optimized => {
                const ty = cg.typeOf(data.reduce.operand);
                if (b.boolLanes(ty)) return b.set(i, &.{try b.reduceBools(data.reduce.operand, data.reduce.operation)});
                if (b.shortTy(ty)) |t| return b.set(i, &.{try b.reduceShort(ty, t.elem(), try b.get1(data.reduce.operand), data.reduce.operation)});
                const t = try b.one(ty);
                if (!t.isVec()) return no("reduction");
                try b.set(i, &.{try b.reduceLanes(ty, t, try b.get1(data.reduce.operand), data.reduce.operation)});
            },
            .splat => {
                const t = try b.laneTy(data.ty_op.ty);
                if (!t.isVec()) return no("splat");
                try b.setLanes(i, data.ty_op.ty, try b.spread(t, try b.get1(data.ty_op.operand)));
            },
            .select => {
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                const c = cg.typeOf(data.pl_op.operand);
                if (c.zigTypeTag(zcu) != .bool) {
                    // Each lane its own.
                    const m = b.maskOf(data.pl_op.operand) orelse return b.selectEach(i, data.pl_op.operand, e.lhs, e.rhs);
                    const ty = cg.typeOf(e.lhs);
                    const t = b.shortTy(ty) orelse b.vecTy(ty) orelse return b.selectEach(i, data.pl_op.operand, e.lhs, e.rhs);
                    if (t.size() != m.ty.size() or t.lanes() != m.ty.lanes()) return b.selectEach(i, data.pl_op.operand, e.lhs, e.rhs);
                    return b.setLanes(i, cg.typeOf(e.lhs), try b.choose(m, t, try b.lanes(e.lhs), try b.lanes(e.rhs)));
                }
                const on = try b.get1(data.pl_op.operand);
                const x = try b.get(e.lhs);
                const y = try b.get(e.rhs);
                const fl = b.flat(cg.typeOf(e.lhs)) orelse return b.set(i, &.{try b.sel(b.ptr, on, x[0], y[0])});
                for (fl.ty[0..fl.n]) |t| if (t.isVec()) return no("vector select");
                try b.set(i, try b.either(fl, on, x, y));
            },
            .memset => try b.setMemory(i, false),
            .memset_safe => try b.setMemory(i, true),
            .memcpy, .memmove => {
                try b.set(i, &.{});
                const size = cg.typeOf(data.bin_op.rhs).indexableElem(zcu).abiSize(zcu);
                if (size == 0) return;
                const to = try b.slicePtr(data.bin_op.lhs);
                const from = try b.slicePtr(data.bin_op.rhs);
                const lref = if (cg.typeOf(data.bin_op.lhs).isSlice(zcu) or cg.typeOf(data.bin_op.lhs).ptrSize(zcu) == .one) data.bin_op.lhs else data.bin_op.rhs;
                const n = try b.byteLen(lref, size);
                for ([_]Air.Inst.Ref{ data.bin_op.lhs, data.bin_op.rhs }, 0..) |x, side| {
                    const pty = cg.typeOf(x);
                    const space = b.flashOf(if (pty.isSlice(zcu)) pty.slicePtrFieldType(zcu) else pty) orelse continue;
                    if (side == 0) return no("a store to the program memory");
                    if (b.f.constOf(n)) |k| return b.copyFlash(space, to, from, @intCast(k));
                    if (space != 0) return no("a copy from this part of the program memory");
                    _ = try b.libcall("__sig_flash_copy", &.{ to, from, n });
                    return;
                }
                if (b.f.constOf(n)) |k| if (k <= 128) {
                    var al: InternPool.Alignment = .@"16";
                    for ([_]Air.Inst.Ref{ data.bin_op.lhs, data.bin_op.rhs }) |x| {
                        const pty = cg.typeOf(x);
                        const one_ = if (pty.isSlice(zcu)) pty.slicePtrFieldType(zcu) else pty;
                        al = al.min(one_.ptrAlignment(zcu));
                    }
                    return b.copy(to, 0, from, 0, @intCast(k), @intCast(al.toByteUnits() orelse 1));
                };
                _ = try b.libcall(if (tag == .memcpy) "memcpy" else "memmove", &.{ to, from, n });
            },
            .aggregate_init => {
                const ty = data.ty_pl.ty;
                if (!ty.hasRuntimeBits(zcu)) return b.set(i, &.{});
                const n: usize = @intCast(ty.arrayLen(zcu));
                const elems: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..n]);
                if (ty.zigTypeTag(zcu) == .@"struct" and ty.containerLayout(zcu) != .@"bitpack") {
                    if (b.flat(ty) != null) {
                        var r: [Flat.max]V = undefined;
                        var k: usize = 0;
                        for (elems, 0..) |e, j| {
                            if (ty.structFieldIsComptime(j, zcu)) continue;
                            if (!cg.typeOf(e).hasRuntimeBits(zcu)) continue;
                            const x = try b.get(e);
                            @memcpy(r[k..][0..x.len], x);
                            k += x.len;
                        }
                        return b.set(i, r[0..k]);
                    }
                    const p = try b.fresh(ty.abiSize(zcu), b.tyAlign(ty));
                    for (elems, 0..) |e, j| {
                        if (ty.structFieldIsComptime(j, zcu) or b.isUndef(e)) continue;
                        const ety = cg.typeOf(e);
                        if (!ety.hasRuntimeBits(zcu)) continue;
                        try b.write(ety, p, @intCast(ty.structFieldOffset(j, zcu)), try b.get(e), false);
                    }
                    return b.set(i, &.{p});
                }
                switch (ty.zigTypeTag(zcu)) {
                    .array => {},
                    .vector => if (b.ofBits(ty)) {
                        const p = try b.fresh(b.tySize(ty), b.tyAlign(ty));
                        var at: usize = 0;
                        while (at < n) : (at += 8) {
                            var w = try b.con(.i32, 0);
                            for (at..@min(n, at + 8), 0..) |lane, k| {
                                const e = elems[if (b.f.big) n - 1 - lane else lane];
                                if (b.isUndef(e)) continue;
                                const x = try b.resize(try b.get1(e), .i8, false, .i32);
                                w = try b.bin(.@"or", .i32, w, try b.imm(.shl, .i32, x, @intCast(k)));
                            }
                            try b.store(.i8, p, @intCast(at / 8), try b.resize(w, .i32, false, .i8));
                        }
                        return b.set(i, &.{p});
                    } else if (!b.likeArray(ty)) return no("vector"),
                    else => return no("packed value"),
                }
                const ety = ty.childType(zcu);
                const size = ety.abiSize(zcu);
                const p = try b.fresh(ty.abiSize(zcu), b.tyAlign(ty));
                for (elems, 0..) |e, j| if (!b.isUndef(e)) try b.write(ety, p, @intCast(j * size), try b.get(e), false);
                if (ty.zigTypeTag(zcu) == .vector) return b.set(i, try b.read(ty, p, 0, false));
                if (ty.sentinel(zcu)) |x| try b.write(ety, p, @intCast(n * size), try b.constant(x, ety), false);
                try b.set(i, &.{p});
            },
            .union_init => {
                const e = cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data;
                const ty = data.ty_pl.ty;
                if (ty.containerLayout(zcu) == .@"bitpack") return no("packed union");
                const l = ty.unionGetLayout(zcu);
                const tag_ty = ty.unionTagTypeRuntime(zcu);
                const t = if (l.tag_size > 0) try b.constant(try cg.pt.enumValueFieldIndex(tag_ty.?, e.field_index), tag_ty.?) else &.{};
                if (b.flat(ty) != null) return b.set(i, t);
                const p = try b.fresh(ty.abiSize(zcu), b.tyAlign(ty));
                if (l.tag_size > 0) try b.write(tag_ty.?, p, @intCast(l.tagOffset()), t, false);
                const x = cg.typeOf(e.init);
                if (x.hasRuntimeBits(zcu) and !b.isUndef(e.init)) try b.write(x, p, @intCast(l.payloadOffset()), try b.get(e.init), false);
                try b.set(i, &.{p});
            },
            .mul_add => {
                const e = cg.air.extraData(Air.Bin, data.pl_op.payload).data;
                const ty = cg.typeOf(e.lhs);
                if (b.oddFloat(ty) or !cg.can.fma) return b.set(i, try b.floatOp(.__fmah, ty, &.{ try b.get(e.lhs), try b.get(e.rhs), try b.get(data.pl_op.operand) }));
                const t = try b.one(ty);
                try b.set(i, &.{try b.add(.{ .op = .fma, .ty = t, .a = try b.get1(e.lhs), .b = try b.get1(e.rhs), .c = try b.get1(data.pl_op.operand) })});
            },
            .field_parent_ptr => {
                const e = cg.air.extraData(Air.FieldParentPtr, data.ty_pl.payload).data;
                const off = codegen.fieldOffset(data.ty_pl.ty, cg.typeOf(e.field_ptr), e.field_index, zcu);
                try b.set(i, &.{try b.plus(try b.get1(e.field_ptr), -@as(i64, @intCast(off)))});
            },
            .runtime_nav_ptr => {
                const nav = zcu.intern_pool.getNav(data.ty_nav.nav);
                if (nav.resolved.?.@"threadlocal" and (if (cg.arch == .wasm) Wasm.hasThreads(cg) else zcu.comp.config.any_non_single_threaded)) return b.set(i, &.{try b.threadLocal(data.ty_nav.nav)});
                try b.set(i, &.{try b.symbol(.{ .nav = data.ty_nav.nav }, 0)});
            },
            .err_return_trace => {
                if (b.trace == none) return no("error return trace");
                try b.set(i, &.{b.trace});
            },
            .set_err_return_trace => {
                // At the start of a function that gets none.
                try b.set(i, &.{});
                b.trace = try b.get1(data.un_op);
            },
            .save_err_return_trace_index => try b.set(i, &.{if (b.trace == none)
                try b.con(b.ptr, 0)
            else
                try b.load(b.ptr, b.trace, @intCast(data.ty_pl.ty.structFieldOffset(data.ty_pl.payload, zcu)))}),
            .c_va_start => try b.vaStart(i, data.ty),
            .c_va_arg => try b.vaArg(i, try b.get1(data.ty_op.operand), data.ty_op.ty),
            .c_va_copy => try b.set(i, try b.read(data.ty_op.ty, try b.get1(data.ty_op.operand), 0, false)),
            .c_va_end => try b.set(i, &.{}),
            .call_always_tail => try b.call(i, .tail),
            .addrspace_cast => {
                for ([_]Type{ data.ty_op.ty, cg.typeOf(data.ty_op.operand) }) |ty| if (!b.isPlain(ty.scalarType(zcu).ptrAddressSpace(zcu))) return no("address space");
                try b.set(i, try b.get(data.ty_op.operand));
            },
            // `body` has them.
            .block, .dbg_inline_block, .loop, .switch_br, .loop_switch_br, .cond_br, .@"try", .try_cold, .try_ptr, .try_ptr_cold => unreachable,
            else => return no(@tagName(tag)),
        }
    }
};
