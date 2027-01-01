pub const abi = @import("aarch64/abi.sig");
pub const Assemble = @import("aarch64/Assemble.sig");
pub const Disassemble = @import("aarch64/Disassemble.sig");
pub const encoding = @import("aarch64/encoding.sig");
pub const Mir = @import("aarch64/Mir.sig");
pub const Select = @import("aarch64/Select.sig");

pub fn legalizeFeatures(target: *const std.Target) *const Air.Legalize.Features {
    if (Zcu.have_optimizer and onlyOptimizer(target)) return &@import("opt.sig").legalize;
    return &all_features;
}

/// Whether functions go through the optimizer in every mode: it is what knows how to work without the
/// registers for floats, and with the most significant byte first.
pub fn onlyOptimizer(target: *const std.Target) bool {
    return target.cpu.arch == .aarch64be or general_only.needed(target);
}

/// Whether a program finds its own thread-local variables at fixed offsets from the thread pointer.
/// For others see `hasTlsDescriptor`.
pub fn hasLocalExecTls(target: *const std.Target) bool {
    return switch (target.ofmt) {
        .elf => switch (target.os.tag) {
            .linux, .freebsd, .netbsd => !target_util.useEmulatedTls(target),
            else => false,
        },
        else => target.os.tag == .sb0,
    };
}

/// The offset of a thread-local variable that may be in a shared library: `tlsDescriptorCode`.
pub fn hasTlsDescriptor(zcu: *const Zcu, nav: InternPool.Nav.Index) bool {
    const target = zcu.getTarget();
    if (target.ofmt != .elf or !hasLocalExecTls(target)) return false;
    const config = &zcu.comp.config;
    return (config.pic and config.output_mode != .Exe) or zcu.intern_pool.getNav(nav).getExtern(&zcu.intern_pool) != null;
}

/// The address of a thread-local variable in the general register `d`. The function that its
/// descriptor names keeps all registers but x0, x1 and the link register, which are saved here.
/// Linkers replace the four instructions with relocations when they know the offset: these have to
/// use the registers they use.
pub fn tlsDescriptorCode(d: u5) [13]u32 {
    return .{
        0xa9be_07e0, // stp x0, x1, [sp, #-32]!
        0xf900_0bfe, // str x30, [sp, #16]
        0x9000_0000, // adrp x0, :tlsdesc:
        0xf940_0001, // ldr x1, [x0, #:tlsdesc_lo12:]
        0x9100_0000, // add x0, x0, #:tlsdesc_lo12:
        0xd63f_0020, // blr x1
        0xd53b_d041, // mrs x1, tpidr_el0
        0x8b01_0000, // add x0, x0, x1
        0xf900_0fe0, // str x0, [sp, #24]
        0xf940_0bfe, // ldr x30, [sp, #16]
        0xa940_07e0, // ldp x0, x1, [sp]
        0xf940_0fe0 | @as(u32, d), // ldr d, [sp, #24]
        0x9100_83ff, // add sp, sp, #32
    };
}
/// The instructions of `tlsDescriptorCode` with relocations: from the first to before the second.
pub const tls_descriptor_relocs = [2]usize{ 2, 6 };

const only_text = "a vector or a union of floats in a function of the C convention, together with something else that is not supported there: {s}";

/// Thread-local variables of the program itself work.
pub fn hasThreadLocal(target: *const std.Target) bool {
    return switch (target.ofmt) {
        .coff => target.os.tag == .windows,
        .macho => true,
        else => hasLocalExecTls(target),
    };
}

/// The address of this declaration is loaded from a table that the linker or the loader fills in.
pub fn isIndirect(target: *const std.Target, ip: *const InternPool, nav: InternPool.Nav.Index) bool {
    const @"extern" = ip.getNav(nav).getExtern(ip) orelse return false;
    return target.ofmt != .coff or @"extern".is_dll_import;
}

/// The optimizer takes vectors whole; `generate` splits them where it does not.
pub fn keepsVectors(zcu: *Zcu, nav: InternPool.Nav.Index) bool {
    if (!Zcu.have_optimizer) return false;
    if (zcu.comp.environ_map.get("SIG_OPTIMIZER")) |x| if (std.mem.eql(u8, x, "off")) return false;
    const mod = zcu.navFileScope(nav).mod.?;
    if (onlyOptimizer(&mod.resolved_target.result)) return false;
    return mod.sanitize_thread or zcu.coverage.guards != null or @import("opt.sig").Inliner.usable(mod);
}
pub const vector_features: *const Air.Legalize.Features = features: {
    var set = all_features;
    for ([_]Air.Legalize.Feature{
        .expand_loop_switch_br,
        .expand_vector_splat,
        .scalarize_cmp_vector,
        .scalarize_cmp_vector_optimized,
        .scalarize_select,
        .scalarize_shr,
        .scalarize_shr_exact,
        .scalarize_shl,
        .scalarize_shl_exact,
        .scalarize_bit_cast_array,
        .scalarize_bit_cast_padded_elems,
        .scalarize_add,
        .scalarize_add_optimized,
        .scalarize_add_wrap,
        .scalarize_sub,
        .scalarize_sub_optimized,
        .scalarize_sub_wrap,
        .scalarize_mul,
        .scalarize_mul_optimized,
        .scalarize_mul_wrap,
        .scalarize_div_float,
        .scalarize_div_float_optimized,
        .scalarize_max,
        .scalarize_min,
        .scalarize_bit_and,
        .scalarize_bit_or,
        .scalarize_xor,
        .scalarize_not,
        .scalarize_sqrt,
        .scalarize_abs,
        .scalarize_floor,
        .scalarize_ceil,
        .scalarize_trunc_float,
        .scalarize_neg,
        .scalarize_neg_optimized,
        .scalarize_reduce,
        .scalarize_reduce_optimized,
        .scalarize_mul_add,
        .scalarize_add_safe,
        .scalarize_sub_safe,
    }) |x| set.remove(x);
    // The optimizer knows the check and the call by themselves.
    set.insert(.expand_add_safe);
    set.insert(.expand_sub_safe);
    const final = set;
    break :features &final;
};

const checks: Air.Legalize.Features = .initMany(&.{ .expand_add_safe, .expand_sub_safe });

const all_features: Air.Legalize.Features = .initMany(&.{
    .expand_loop_switch_br,
    .expand_wide_switch_br,
    // Bit casts of arrays, and of vectors whose elements have padding, go through an integer.
    .scalarize_bit_cast_array,
    .scalarize_bit_cast_padded_elems,
    .scalarize_freeze_padded_elems,
    .expand_bit_cast_safe,
    .expand_array_splat,
    .expand_array_to_vector,
    // Integer div_ceil is not selected directly; expand it to trunc-div +
    // remainder adjustment, which the backend does lower.
    .expand_div_ceil,
    .expand_div_ceil_optimized,
    // Expand packed loads/stores to plain load/shr/truncate (and
    // load/mask/or/shl for stores). AArch64 is little-endian, matching this
    // expansion's assumption. This keeps the backend off the >64-bit packed
    // path (which otherwise pulls in unsupported non-power-of-two byte_swap
    // via std readPackedInt for f80/f128).
    .expand_packed_load,
    .expand_packed_store,
    // Bitpack initialisers become shifts and ors on the backing integer.
    .expand_packed_aggregate_init,
    // Instruction selection only reverses byte order for integers up to 64
    // bits. Expand wider scalar byte_swap (e.g. u72/u120 reached via std
    // readPackedInt for f80/f128) into byte-wise shr/trunc/int_cast/shl/or.
    .expand_byte_swap,
    // Checked multiplication is selected as `mul_with_overflow` plus a panic call:
    // the backend has no fused signed or wide `mul_safe`.
    .expand_mul_safe,
    // `@shlWithOverflow` of scalars is `shl`, `shr` and a comparison.
    .expand_shl_with_overflow,
    // There is no lazy table of enum names for this target: `@tagName` is a compare chain.
    .expand_tag_name,
    .expand_is_known_value,
    // `@memset` of elements that are not 1, 2, 4 or 8 bytes is a loop of element stores.
    .expand_memset_elem,
    // `@intCast`, `@enumFromInt` and `@intFromFloat` with a safety check are comparisons, a panic
    // and the plain conversion.
    .expand_int_cast_safe,
    .expand_int_from_float_safe,
    .expand_int_from_float_optimized_safe,

    // Vectors: every operation is a loop over the elements, which this backend reads and writes
    // with `legalize_vec_elem_val` and `legalize_vec_store_elem`. Vector values themselves move,
    // load, store and pass in registers (8 and 16 byte vectors in SIMD registers, as AAPCS64
    // short vectors) or memory; `@splat` is an `aggregate_init`.
    .expand_vector_splat,
    .reduce_one_elem_to_bit_cast,
    .splat_one_elem_to_bit_cast,
    .scalarize_add,
    .scalarize_add_safe,
    .scalarize_add_optimized,
    .scalarize_add_wrap,
    .scalarize_add_sat,
    .scalarize_sub,
    .scalarize_sub_safe,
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

pub fn generate(
    _: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    whole: *const Air,
    liveness: *const ?Air.Liveness,
) !Mir {
    var selecting = false;
    return translate(pt, func_index, whole, liveness, &selecting) catch |err| {
        if (!Zcu.have_optimizer or !selecting or err != error.AlreadyReported) return err;
        // `Select` cannot do everything. What it refuses goes the optimizer's way, whatever the mode is.
        const zcu = pt.zcu;
        const gpa = zcu.gpa;
        const nav = zcu.funcInfo(func_index).owner_nav;
        const refusal = take: {
            zcu.comp.mutex.lockUncancelable(zcu.comp.io);
            defer zcu.comp.mutex.unlock(zcu.comp.io);
            break :take (zcu.failed_codegen.fetchSwapRemove(nav) orelse return err).value;
        };
        var split: Air = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
        defer split.deinit(gpa);
        try split.legalize(pt, &checks);
        const mir = try @import("aarch64/opt.sig").generate(pt, func_index, &split, true);
        if (zcu.comp.environ_map.get("SIG_OPTIMIZER_WHY") != null) std.debug.print("{s}: {f}: {s}\n", .{
            if (mir == null) "refused" else "only optimized", zcu.intern_pool.getNav(nav).fqn.fmt(&zcu.intern_pool), refusal.msg,
        });
        if (mir) |done| {
            refusal.destroy(gpa);
            return done;
        }
        return zcu.codegenFailMsg(nav, refusal);
    };
}

/// `selecting` is set where the optimizer has nothing to do with it any more.
fn translate(pt: Zcu.PerThread, func_index: InternPool.Index, whole: *const Air, liveness: *const ?Air.Liveness, selecting: *bool) !Mir {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const func = zcu.funcInfo(func_index);
    const func_zir = func.zir_body_inst.resolveFull(ip).?;
    const file = zcu.fileByIndex(func_zir.file);
    const named_params_len = file.zir.?.getParamBody(func_zir.inst).len;
    const func_type = ip.indexToKey(func.ty).func_type;
    assert(liveness.* == null);
    {
        const mod = zcu.navFileScope(func.owner_nav).mod.?;
        if (@import("code_model.sig").refusal(&mod.resolved_target.result, mod.code_model, zcu.comp.config.pic)) |what|
            return zcu.codegenFail(func.owner_nav, "{s} is not supported", .{what});
        if (@import("shell.sig").refusal(zcu, &mod.resolved_target.result, func.ty)) |what|
            return zcu.codegenFail(func.owner_nav, "not supported: {s}", .{what});
    }
    // Why the optimizer did not translate a function that may only use general registers.
    var refused: []const u8 = "";
    var split: ?Air = null;
    defer if (split) |*x| x.deinit(gpa);
    // The code below only knows the other order of bytes. Naked functions are nothing but inline
    // assembly, where there is no difference.
    const turned = zcu.navFileScope(func.owner_nav).mod.?.resolved_target.result.cpu.arch == .aarch64be and func_type.cc != .naked;
    const air = air: {
        if (!Zcu.have_optimizer) {
            if (turned) return zcu.codegenFail(func.owner_nav, "this compiler was built without the code generation for aarch64_be", .{});
            break :air whole;
        }
        const opt = @import("aarch64/opt.sig");
        const front = @import("opt.sig");
        const jumps = front.mustJump(whole);
        // Its arguments, or those of what it calls, are where only the optimizer's way looks for them.
        const only = opt.onlyHere(zcu, func.ty, whole);
        if (onlyOptimizer(&zcu.navFileScope(func.owner_nav).mod.?.resolved_target.result)) {
            // In every mode: it is what knows how to work without the other registers.
            split = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
            try split.?.legalize(pt, &checks);
            if (try opt.generate(pt, func_index, &split.?, false)) |mir| return mir;
            if (jumps) return zcu.codegenFail(func.owner_nav, "this tail call cannot be made here: {s}", .{front.why});
            if (only) return zcu.codegenFail(func.owner_nav, only_text, .{front.why});
            if (turned) return zcu.codegenFail(func.owner_nav, "not supported for aarch64_be: {s}", .{front.why});
            refused = front.why;
            try split.?.legalize(pt, &all_features);
            break :air &split.?;
        }
        if (!keepsVectors(zcu, func.owner_nav)) {
            if (!jumps and !only) break :air whole;
            split = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
            try split.?.legalize(pt, &checks);
            if (try opt.generate(pt, func_index, &split.?, false)) |mir| return mir;
            if (!jumps) return zcu.codegenFail(func.owner_nav, only_text, .{front.why});
            return zcu.codegenFail(func.owner_nav, "this tail call cannot be made here: {s}", .{front.why});
        }
        if (try opt.generate(pt, func_index, whole, false)) |mir| return mir;
        split = .{ .instructions = (try whole.instructions.toMultiArrayList().clone(gpa)).slice(), .extra = try whole.extra.clone(gpa) };
        try split.?.legalize(pt, &all_features);
        // Nothing was a vector: it would be refused again.
        if (split.?.instructions.len != whole.instructions.len) if (try opt.generate(pt, func_index, &split.?, false)) |mir| return mir;
        if (jumps) return zcu.codegenFail(func.owner_nav, "this tail call cannot be made here: {s}", .{front.why});
        if (only) return zcu.codegenFail(func.owner_nav, only_text, .{front.why});
        if (front.unheard(zcu, zcu.navFileScope(func.owner_nav).mod.?, &func, split.?))
            return zcu.codegenFail(func.owner_nav, "-fsanitize-thread: atomic operations in a function that cannot be translated: {s}", .{front.why});
        // SIG_OPTIMIZER_WHY: for whoever looks for release code that is slow.
        if (front.Inliner.usable(zcu.navFileScope(func.owner_nav).mod.?) and zcu.comp.environ_map.get("SIG_OPTIMIZER_WHY") != null)
            std.debug.print("not optimized: {f}: {s}\n", .{ ip.getNav(func.owner_nav).fqn.fmt(ip), front.why });
        break :air &split.?;
    };

    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    encoding.current_function = ip.getNav(func.owner_nav).fqn.toSlice(ip);
    selecting.* = true;
    var isel: Select = .forTypes(pt, air, func.owner_nav, &mod.resolved_target.result);
    defer isel.deinit();
    isel.wants_marks = !mod.strip;
    const is_sysv = !isel.target.os.tag.isDarwin() and isel.target.os.tag != .windows;
    const is_sysv_var_args = is_sysv and func_type.is_var_args;
    const saves_vectors = is_sysv_var_args and !isel.only_general;
    const is_windows_var_args = isel.target.os.tag == .windows and func_type.is_var_args;

    const air_main_body = air.getMainBody();
    var param_it: Select.CallAbiIterator = .init;
    if (is_windows_var_args) {
        param_it.windows_var_args = .callee;
        param_it.ngrn = Select.CallAbiIterator.ngrn_end;
        param_it.nsrn = Select.CallAbiIterator.nsrn_end;
    }
    const air_args = for (air_main_body, 0..) |air_inst_index, body_index| {
        if (air.instructions.items(.tag)[@backingInt(air_inst_index)] != .arg) break air_main_body[0..body_index];
        const arg = air.instructions.items(.data)[@backingInt(air_inst_index)].arg;
        const param_ty = arg.ty;
        const param_vi = param_vi: {
            if (arg.zir_param_index >= named_params_len) {
                assert(func_type.is_var_args);
                if (!is_sysv) break :param_vi try param_it.nonSysvVarArg(&isel, param_ty);
            }
            break :param_vi try param_it.param(&isel, param_ty);
        };
        tracking_log.debug("${d} <- %{d}", .{ @backingInt(param_vi.?), @backingInt(air_inst_index) });
        try isel.live_values.putNoClobber(gpa, air_inst_index, param_vi.?);
    } else unreachable;

    if (is_windows_var_args) {
        param_it.ngrn = Select.CallAbiIterator.ngrn_start;
        param_it.nsrn = Select.CallAbiIterator.nsrn_start;
    }

    const saved_gra_start = if (mod.strip) param_it.ngrn else Select.CallAbiIterator.ngrn_start;
    const saved_gra_end = if (is_sysv_var_args or is_windows_var_args) Select.CallAbiIterator.ngrn_end else param_it.ngrn;
    const saved_gra_len = @backingInt(saved_gra_end) - @backingInt(saved_gra_start);

    const saved_vra_start = if (mod.strip) param_it.nsrn else Select.CallAbiIterator.nsrn_start;
    const saved_vra_end = if (saves_vectors) Select.CallAbiIterator.nsrn_end else param_it.nsrn;
    const saved_vra_len = @backingInt(saved_vra_end) - @backingInt(saved_vra_start);

    const frame_record = 2;
    const gr_top: Select.Value.Indirect = .{
        .base = .fp,
        .offset = 8 * std.mem.alignForward(u7, frame_record + saved_gra_len, 2),
    };
    const named_stack_args: Select.Value.Indirect = .{
        .base = .fp,
        .offset = if (is_windows_var_args) gr_top.offset - 8 * 8 else gr_top.offset,
    };
    // A small named argument does not fill its slot.
    const stack_var_args = named_stack_args.withOffset(std.mem.alignForward(u24, param_it.nsaa, 8));
    const vr_top: Select.Value.Indirect = .{ .base = .fp, .offset = 0 };
    isel.va_list = if (is_sysv) .{ .sysv = .{
        .__stack = stack_var_args,
        .__gr_top = gr_top,
        .__vr_top = vr_top,
        .__gr_offs = @as(i32, @backingInt(Select.CallAbiIterator.ngrn_end) - @backingInt(param_it.ngrn)) * -8,
        .__vr_offs = if (isel.only_general) 0 else @as(i32, @backingInt(Select.CallAbiIterator.nsrn_end) - @backingInt(param_it.nsrn)) * -16,
    } } else .{ .other = stack_var_args };

    // translate arg locations from caller-based to callee-based
    for (air_args) |air_inst_index| {
        assert(air.instructions.items(.tag)[@backingInt(air_inst_index)] == .arg);
        const arg_vi = isel.live_values.get(air_inst_index).?;
        const passed_vi = switch (arg_vi.parent(&isel)) {
            .unallocated, .stack_slot => arg_vi,
            .value, .constant => unreachable,
            .address => |address_vi| address_vi,
        };
        switch (passed_vi.parent(&isel)) {
            .unallocated => if (!mod.strip) {
                var part_it = passed_vi.parts(&isel);
                const first_passed_part_vi = part_it.next().?;
                const hint_ra = first_passed_part_vi.hint(&isel).?;
                // Vector registers are saved 16 bytes apart: the parts of a smaller element size
                // are not next to each other there, as they are in memory.
                if (hint_ra.isVector() and part_it.next() != null and first_passed_part_vi.size(&isel) != 16) continue;
                passed_vi.setParent(&isel, .{ .stack_slot = if (hint_ra.isVector())
                    vr_top.withOffset(@as(i8, -16) * (@backingInt(saved_vra_end) - @backingInt(hint_ra)))
                else
                    gr_top.withOffset(@as(i8, -8) * (@backingInt(saved_gra_end) - @backingInt(hint_ra))) });
            },
            .stack_slot => |stack_slot| {
                assert(stack_slot.base == .sp);
                passed_vi.changeStackSlot(&isel, named_stack_args.withOffset(stack_slot.offset));
            },
            .address, .value, .constant => unreachable,
        }
    }

    var arg_marks: std.ArrayList(@FieldType(Mir.Mark, "what")) = .empty;
    defer arg_marks.deinit(gpa);
    if (isel.wants_marks) {
        const zir = &file.zir.?;
        const comptime_args = func.comptime_args;
        var air_arg_index: usize = 0;
        var type_index: usize = 0;
        for (zir.getParamBody(func_zir.inst), 0..) |zir_param_inst, zir_param_index| {
            const zir_name = zir.getParamName(zir_param_inst) orelse break;
            const known: InternPool.Index = if (comptime_args.len > 0) comptime_args.get(ip)[zir_param_index] else .none;
            const ty: Type, const value: InternPool.Index = if (known != .none)
                .{ .fromInterned(ip.typeOf(known)), known }
            else runtime: {
                const ty: Type = .fromInterned(func_type.param_types.get(ip)[type_index]);
                type_index += 1;
                break :runtime .{ ty, if (try ty.onePossibleValue(pt)) |only| only.toIntern() else .none };
            };
            const place: Mir.Mark.Place = if (value != .none) .{ .value = value } else place: {
                assert(air.instructions.items(.data)[@backingInt(air_args[air_arg_index])].arg.zir_param_index == zir_param_index);
                const arg_vi = isel.live_values.get(air_args[air_arg_index]).?;
                air_arg_index += 1;
                // The prologue has stored it, if there is one.
                break :place if (func_type.cc == .naked) .unknown else isel.placeOf(arg_vi, false);
            };
            try arg_marks.append(gpa, .{ .variable = .{
                .arg = true,
                .name = if (zir_name == .empty) .none else try isel.markName(zir.nullTerminatedString(zir_name)),
                .type = ty.toIntern(),
                .place = place,
            } });
        }
        if (func_type.is_var_args) try arg_marks.append(gpa, .var_args);
    }

    ret: {
        var ret_it: Select.CallAbiIterator = .init;
        const ret_vi = try ret_it.ret(&isel, .fromInterned(func_type.return_type)) orelse break :ret;
        tracking_log.debug("${d} <- %main", .{@backingInt(ret_vi)});
        try isel.live_values.putNoClobber(gpa, Select.Block.main, ret_vi);
    }

    assert(!(try isel.blocks.getOrPut(gpa, Select.Block.main)).found_existing);
    try isel.analyze(air_main_body);
    try isel.finishAnalysis();
    isel.verify(false);

    isel.counts = @import("coverage.sig").enabled(mod, &func, func_type.cc, ip);
    const guarded = func_type.cc != .naked and stack_protector.needed(zcu, mod, air.*);
    if (guarded and isel.returns) try isel.checkStackGuard();
    isel.blocks.values()[0] = .{
        .live_registers = isel.live_registers,
        .target_label = @intCast(isel.instructions.items.len),
    };
    try isel.body(air_main_body);
    if (isel.live_values.fetchRemove(Select.Block.main)) |ret_vi| {
        switch (ret_vi.value.parent(&isel)) {
            .unallocated, .stack_slot => {},
            .value, .constant => unreachable,
            // The indirect-result (sret) pointer arrives in its ABI register
            // (x8) and must be spilled to its stack slot at entry, because the
            // function body reads the return buffer address back from that slot
            // (x8 is clobbered across the body). `liveIn` only wires up the
            // live-in register move; it does NOT emit the spill store, so using
            // it here left the slot uninitialized and every indirect return
            // (e.g. a `?u32`) wrote to / read from garbage. `defLiveIn` performs
            // the same live-in wiring AND stores the register into its stack
            // slot when one has been allocated, which is exactly what the sret
            // pointer needs.
            .address => |address_vi| try address_vi.defLiveIn(
                &isel,
                address_vi.hint(&isel).?,
                comptime &.initFill(.free),
            ),
        }
        ret_vi.value.deref(&isel);
    }
    isel.verify(true);
    isel.finishMarks();
    while (arg_marks.pop()) |what| try isel.marks.append(gpa, .{
        .label = @intCast(isel.instructions.items.len),
        .what = what,
    });

    // The arguments are not in these registers.
    if (isel.counts) try isel.coveragePoint(.ip0, .ip1);
    if (guarded) try isel.saveStackGuard();
    // The body is written from its end.
    if (func_type.cc == .naked and mod.branches().landing) try isel.emit(.hint(34)); // bti c
    const prologue = isel.instructions.items.len;
    // A `callconv(.naked)` function has no compiler-managed frame: it emits only
    // its own body (typically inline asm), with no register saves, no stack
    // allocation, and no epilogue/`ret`. Skipping `layout` leaves both the
    // prologue and epilogue slices empty (`prologue == epilogue`), so the body
    // is emitted verbatim. `layout`'s own epilogue is already gated on
    // `isel.returns`, which stays false for a naked noreturn body.
    const epilogue = if (func_type.cc == .naked)
        prologue
    else
        try isel.layout(param_it, is_sysv_var_args or is_windows_var_args, saves_vectors, saved_gra_len, saved_vra_len, mod);

    if (isel.uses_vectors) return zcu.codegenFail(func.owner_nav, general_only.what, .{ ip.getNav(func.owner_nav).fqn.fmt(ip), refused });

    try isel.instructions.shrinkToLen(gpa);
    try isel.literals.shrinkToLen(gpa);
    try isel.nav_relocs.shrinkToLen(gpa);
    try isel.uav_relocs.shrinkToLen(gpa);
    try isel.lazy_relocs.shrinkToLen(gpa);
    try isel.global_relocs.shrinkToLen(gpa);
    try isel.coverage.shrinkToLen(gpa);
    try isel.literal_relocs.shrinkToLen(gpa);
    try isel.owned_reloc_names.shrinkToLen(gpa);
    try isel.marks.shrinkToLen(gpa);
    try isel.mark_names.shrinkToLen(gpa);

    const instructions = isel.instructions.toOwnedSliceAssert();

    return .{
        .prologue = instructions[prologue..epilogue],
        .body = instructions[0..prologue],
        .epilogue = instructions[epilogue..],
        .literals = isel.literals.toOwnedSliceAssert(),
        .nav_relocs = isel.nav_relocs.toOwnedSliceAssert(),
        .uav_relocs = isel.uav_relocs.toOwnedSliceAssert(),
        .lazy_relocs = isel.lazy_relocs.toOwnedSliceAssert(),
        .global_relocs = isel.global_relocs.toOwnedSliceAssert(),
        .coverage = isel.coverage.toOwnedSliceAssert(),
        .literal_relocs = isel.literal_relocs.toOwnedSliceAssert(),
        .owned_reloc_names = isel.owned_reloc_names.toOwnedSliceAssert(),
        .marks = isel.marks.toOwnedSliceAssert(),
        .mark_names = isel.mark_names.toOwnedSliceAssert(),
    };
}

test {
    _ = Assemble;
    _ = @import("aarch64/far.sig");
    _ = @import("aarch64/frame.sig");
    _ = @import("aarch64/assembler.sig");
}

const Air = @import("../Air.sig");
const assert = std.safety.assert;
const general_only = @import("general_only.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");
const stack_protector = @import("stack_protector.sig");
const std = @import("std");
const target_util = @import("../target.sig");
const tracking_log = std.log.scoped(.tracking);
const Type = @import("../Type.sig");
const Zcu = @import("../Zcu.sig");
