//! BPF without LLVM: Solana's sBPF version 3. All code comes from zpm's optimizer (`sig_opt`),
//! in every build mode; there is no second way of generating it. What it cannot translate is an
//! error, never wrong code.

const std = @import("std");
const Air = @import("../Air.sig");
const Compilation = @import("../Compilation.sig");
const Zcu = @import("../Zcu.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");

pub const Mir = @import("bpf/Mir.sig");

pub fn legalizeFeatures(_: *const std.Target) *const Air.Legalize.Features {
    return comptime &.initMany(&.{
        .expand_bit_cast_safe,
        .expand_int_cast_safe,
        .expand_int_from_float_safe,
        .expand_int_from_float_optimized_safe,
        .expand_add_safe,
        .expand_sub_safe,
        .expand_mul_safe,
        .expand_shl_with_overflow,
        .expand_div_ceil,
        .expand_div_ceil_optimized,
        .expand_packed_load,
        .expand_packed_store,
        .expand_packed_agg_field_val,
        .expand_packed_aggregate_init,
        .expand_array_splat,
        .expand_array_to_vector,
        .expand_loop_switch_br,
        .expand_wide_switch_br,
        .expand_byte_swap,
        .expand_tag_name,
        .expand_memset_elem,

        // Vectors are arrays: every operation is a loop over the elements.
        .expand_vector_splat,
        .reduce_one_elem_to_bit_cast,
        .splat_one_elem_to_bit_cast,
        .scalarize_bit_cast_array,
        .scalarize_bit_cast_padded_elems,
        .scalarize_freeze_padded_elems,
        .scalarize_add,
        .scalarize_add_optimized,
        .scalarize_add_wrap,
        .scalarize_add_sat,
        .scalarize_sub,
        .scalarize_sub_optimized,
        .scalarize_sub_wrap,
        .scalarize_sub_sat,
        .scalarize_mul,
        .scalarize_mul_optimized,
        .scalarize_mul_wrap,
        .scalarize_mul_sat,
        .scalarize_div_float,
        .scalarize_div_float_optimized,
        .scalarize_div_trunc,
        .scalarize_div_trunc_optimized,
        .scalarize_div_floor,
        .scalarize_div_floor_optimized,
        .scalarize_div_exact,
        .scalarize_div_exact_optimized,
        .scalarize_rem,
        .scalarize_rem_optimized,
        .scalarize_mod,
        .scalarize_mod_optimized,
        .scalarize_max,
        .scalarize_min,
        .scalarize_add_with_overflow,
        .scalarize_sub_with_overflow,
        .scalarize_mul_with_overflow,
        .scalarize_shl_with_overflow,
        .scalarize_bit_and,
        .scalarize_bit_or,
        .scalarize_shr,
        .scalarize_shr_exact,
        .scalarize_shl,
        .scalarize_shl_exact,
        .scalarize_shl_sat,
        .scalarize_xor,
        .scalarize_not,
        .scalarize_ptr_cast,
        .scalarize_ptr_from_int,
        .scalarize_int_from_ptr,
        .scalarize_clz,
        .scalarize_ctz,
        .scalarize_popcount,
        .scalarize_byte_swap,
        .scalarize_bit_reverse,
        .scalarize_sqrt,
        .scalarize_sin,
        .scalarize_cos,
        .scalarize_tan,
        .scalarize_exp,
        .scalarize_exp2,
        .scalarize_log,
        .scalarize_log2,
        .scalarize_log10,
        .scalarize_abs,
        .scalarize_floor,
        .scalarize_ceil,
        .scalarize_round,
        .scalarize_trunc_float,
        .scalarize_neg,
        .scalarize_neg_optimized,
        .scalarize_cmp_vector,
        .scalarize_cmp_vector_optimized,
        .scalarize_fptrunc,
        .scalarize_fpext,
        .scalarize_int_cast,
        .scalarize_trunc,
        .scalarize_int_from_float,
        .scalarize_int_from_float_optimized,
        .scalarize_float_from_int,
        .scalarize_reduce,
        .scalarize_reduce_optimized,
        .scalarize_shuffle_one,
        .scalarize_shuffle_two,
        .scalarize_select,
        .scalarize_mul_add,
    });
}

/// Why there can be no code for this target at all, or null.
fn unsupported(target: *const std.Target, config: *const Compilation.Config) ?[]const u8 {
    if (!Zcu.have_optimizer) return "this compiler was built without its optimizer";
    if (target.cpu.arch != .bpfel or target.os.tag != .solana)
        return "without LLVM only programs for Solana (sbf-solana-solana) can be built; eBPF for a kernel needs -fllvm";
    if (config.output_mode == .Obj or (config.output_mode == .Lib and config.link_mode == .static))
        return "without LLVM only whole Solana programs can be built (sig build-lib -dynamic), no object files or static libraries";
    // The linker marks every program as version 3, and no older one has the same instructions.
    if (!std.mem.eql(u8, target.cpu.model.name, "sbpfv3"))
        return "without LLVM only version 3 of sBPF is supported (-mcpu=sbpfv3)";
    return null;
}

pub fn generate(
    _: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) Zcu.CodegenFailError!Mir {
    const zcu = pt.zcu;
    const nav = zcu.funcInfo(func_index).owner_nav;
    const mod = zcu.navFileScope(nav).mod.?;
    if (unsupported(&mod.resolved_target.result, &zcu.comp.config)) |x| return zcu.codegenFail(nav, "{s}", .{x});
    if (!Zcu.have_optimizer) unreachable; // said above
    const opt = @import("bpf/opt.sig");
    if (try opt.generate(pt, func_index, air, liveness.*.?)) |mir| return mir;
    const why = opt.reason();
    if (mod == zcu.root_mod) return zcu.codegenFail(nav, "not supported for BPF without LLVM: {s}", .{why});
    // The standard library and compiler_rt have functions that no program for this processor
    // calls. It is an error where one is: this one calls a function that does not exist, whose
    // name says why. The linker leaves out what is not called.
    return Mir.refused(zcu.gpa, zcu.intern_pool.getNav(nav).fqn.toSlice(&zcu.intern_pool), why);
}
