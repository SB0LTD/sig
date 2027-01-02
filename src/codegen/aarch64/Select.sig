pt: Zcu.PerThread,
target: *const std.Target,
air: Air,
nav_index: InternPool.Nav.Index,
/// Vector and floating-point registers are not to be touched: see `general_only`.
only_general: bool,
/// An instruction with such a register was selected nevertheless; the code is of no use then.
uses_vectors: bool,
/// These are the instructions of the program itself.
in_assembly: bool,

// Blocks
def_order: std.array_hash_map.Auto(Air.Inst.Index, void),
blocks: std.array_hash_map.Auto(Air.Inst.Index, Block),
loops: std.array_hash_map.Auto(Air.Inst.Index, Loop),
active_loops: std.ArrayList(Loop.Index),
loop_live: struct {
    set: std.array_hash_map.Auto(struct { Loop.Index, Air.Inst.Index }, void),
    list: std.ArrayList(Air.Inst.Index),
},
dom_start: u32,
dom_len: u32,
dom: std.ArrayList(DomInt),

// Wip Mir
saved_registers: std.enums.EnumSet(Register.Alias),
instructions: std.ArrayList(codegen.aarch64.encoding.Instruction),
literals: std.ArrayList(u32),
nav_relocs: std.ArrayList(codegen.aarch64.Mir.Reloc.Nav),
uav_relocs: std.ArrayList(codegen.aarch64.Mir.Reloc.Uav),
lazy_relocs: std.ArrayList(codegen.aarch64.Mir.Reloc.Lazy),
global_relocs: std.ArrayList(codegen.aarch64.Mir.Reloc.Global),
literal_relocs: std.ArrayList(codegen.aarch64.Mir.Reloc.Literal),
/// Heap-owned global-reloc name strings (from inline-asm symbol branches and
/// symbol-address materializations, duplicated to outlive the transient asm
/// source buffer). Transferred to the `Mir` and freed by `Mir.deinit`; all
/// other `global_relocs` names are static string literals and are not owned.
owned_reloc_names: std.ArrayList([*:0]const u8),
/// Only filled when `wants_marks`: when the linker writes debug information.
marks: std.ArrayList(codegen.aarch64.Mir.Mark),
wants_marks: bool,
/// The names of variables in `marks`.
mark_names: std.ArrayList(u8),
/// Where `alloc` instructions have their memory, from the stack pointer. Only when `wants_marks`.
alloc_offsets: std.AutoHashMapUnmanaged(Air.Inst.Index, u24),

// Stack Frame
returns: bool,
va_list: union(enum) {
    other: Value.Indirect,
    sysv: struct {
        __stack: Value.Indirect,
        __gr_top: Value.Indirect,
        __vr_top: Value.Indirect,
        __gr_offs: i32,
        __vr_offs: i32,
    },
},
stack_size: u24,
/// The instructions that compute where the stack protector keeps its value; `layout` knows it.
stack_guard_labels: [2]u32,
stack_guard_labels_len: usize,
/// Whether to count for `-ffuzz`, and where that is done: see `Mir.coverage`.
counts: bool,
coverage: std.ArrayList(u32),
/// The stack slot of the value that `defAddr` is loading from memory right now. If a part of it must
/// leave its register meanwhile, that part is read again from this slot and not from a new one.
returned_slot: ?struct { vi: Value.Index, slot: Value.Indirect },
stack_align: InternPool.Alignment,

// Value Tracking
live_registers: LiveRegisters,
live_values: std.AutoHashMapUnmanaged(Air.Inst.Index, Value.Index),
values: std.ArrayList(Value),

pub const LiveRegisters = std.enums.EnumArray(Register.Alias, Value.Index);

pub const Block = struct {
    live_registers: LiveRegisters,
    target_label: u32,

    pub const main: Air.Inst.Index = @fromBackingInt(@intCast(
        std.math.maxInt(@typeInfo(Air.Inst.Index).@"enum".tag_type),
    ));

    fn branch(target_block: *const Block, isel: *Select) !void {
        if (isel.instructions.items.len > target_block.target_label) {
            try isel.emit(.b(@intCast((isel.instructions.items.len + 1 - target_block.target_label) << 2)));
        }
        try isel.merge(&target_block.live_registers, .{});
    }
};

pub const Loop = struct {
    def_order: u32,
    dom: u32,
    depth: u32,
    live: u32,
    live_registers: LiveRegisters,
    repeat_list: u32,

    pub const invalid: Air.Inst.Index = @fromBackingInt(@intCast(
        std.math.maxInt(@typeInfo(Air.Inst.Index).@"enum".tag_type),
    ));

    pub const Index = enum(u32) {
        _,

        fn inst(li: Loop.Index, isel: *Select) Air.Inst.Index {
            return isel.loops.keys()[@backingInt(li)];
        }

        fn get(li: Loop.Index, isel: *Select) *Loop {
            return &isel.loops.values()[@backingInt(li)];
        }
    };

    pub const empty_list: u32 = std.math.maxInt(u32);

    fn branch(target_loop: *Loop, isel: *Select) !void {
        try isel.instructions.ensureUnusedCapacity(isel.pt.zcu.gpa, 1);
        const repeat_list_tail = target_loop.repeat_list;
        target_loop.repeat_list = @intCast(isel.instructions.items.len);
        isel.instructions.appendAssumeCapacity(@bitCast(repeat_list_tail));
        try isel.merge(&target_loop.live_registers, .{});
    }
};

/// In a program with error return traces this register holds the address of the current one, from
/// function to function: calls keep it, and nothing else is ever put there. A function that begins
/// a trace saves it like any register it changes.
pub const trace_ra: Register.Alias = .r28;

fn hasTraces(isel: *const Select) bool {
    return isel.pt.zcu.comp.config.any_error_tracing;
}

/// Nothing selected yet; what types say about arguments can be asked.
pub fn forTypes(pt: Zcu.PerThread, air: *const Air, nav: InternPool.Nav.Index, target: *const std.Target) Select {
    return .{
        .pt = pt,
        .target = target,
        .air = air.*,
        .nav_index = nav,
        .only_general = general_only.needed(target),
        .uses_vectors = false,
        .in_assembly = false,

        .def_order = .empty,
        .blocks = .empty,
        .loops = .empty,
        .active_loops = .empty,
        .loop_live = .{
            .set = .empty,
            .list = .empty,
        },
        .dom_start = 0,
        .dom_len = 0,
        .dom = .empty,

        .saved_registers = .empty,
        .instructions = .empty,
        .literals = .empty,
        .nav_relocs = .empty,
        .uav_relocs = .empty,
        .lazy_relocs = .empty,
        .global_relocs = .empty,
        .literal_relocs = .empty,
        .owned_reloc_names = .empty,
        .marks = .empty,
        .wants_marks = false,
        .mark_names = .empty,
        .alloc_offsets = .empty,

        .returns = false,
        .va_list = undefined,
        .stack_size = 0,
        .stack_guard_labels = undefined,
        .stack_guard_labels_len = 0,
        .counts = false,
        .coverage = .empty,
        .returned_slot = null,
        .stack_align = .@"16",

        .live_registers = comptime .initFill(.free),
        .live_values = .empty,
        .values = .empty,
    };
}

pub fn deinit(isel: *Select) void {
    const gpa = isel.pt.zcu.gpa;

    isel.def_order.deinit(gpa);
    isel.blocks.deinit(gpa);
    isel.loops.deinit(gpa);
    isel.active_loops.deinit(gpa);
    isel.loop_live.set.deinit(gpa);
    isel.loop_live.list.deinit(gpa);
    isel.dom.deinit(gpa);

    isel.instructions.deinit(gpa);
    isel.literals.deinit(gpa);
    isel.nav_relocs.deinit(gpa);
    isel.uav_relocs.deinit(gpa);
    isel.lazy_relocs.deinit(gpa);
    isel.global_relocs.deinit(gpa);
    isel.coverage.deinit(gpa);
    isel.literal_relocs.deinit(gpa);
    isel.owned_reloc_names.deinit(gpa);
    isel.marks.deinit(gpa);
    isel.mark_names.deinit(gpa);
    isel.alloc_offsets.deinit(gpa);

    isel.live_values.deinit(gpa);
    isel.values.deinit(gpa);

    isel.* = undefined;
}

pub fn analyze(isel: *Select, air_body: []const Air.Inst.Index) !void {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const gpa = zcu.gpa;
    const air_tags = isel.air.instructions.items(.tag);
    const air_data = isel.air.instructions.items(.data);
    var air_body_index: usize = 0;
    var air_inst_index = air_body[air_body_index];
    const initial_def_order_len = isel.def_order.count();
    air_tag: switch (air_tags[@backingInt(air_inst_index)]) {
        // Vector operations are scalarized: elements are read with `legalize_vec_elem_val` (with the
        // binary operations below) and written with `legalize_vec_store_elem`.
        .legalize_vec_store_elem => {
            const pl_op = air_data[@backingInt(air_inst_index)].pl_op;
            const bin = isel.air.extraData(Air.Bin, pl_op.payload).data;

            try isel.analyzeUse(pl_op.operand);
            try isel.analyzeUse(bin.lhs);
            try isel.analyzeUse(bin.rhs);

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        // No soft float legalizations are enabled.
        .legalize_compiler_rt_call => unreachable,

        .arg,
        .ret_addr,
        .frame_addr,
        .err_return_trace,
        .save_err_return_trace_index,
        .runtime_nav_ptr,
        .c_va_start,
        => {
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .add,
        .add_safe,
        .add_optimized,
        .add_wrap,
        .add_sat,
        .sub,
        .sub_safe,
        .sub_optimized,
        .sub_wrap,
        .sub_sat,
        .mul,
        .mul_safe,
        .mul_optimized,
        .mul_wrap,
        .mul_sat,
        .div_float,
        .div_float_optimized,
        .div_trunc,
        .div_trunc_optimized,
        .div_floor,
        .div_floor_optimized,
        .div_ceil,
        .div_ceil_optimized,
        .div_exact,
        .div_exact_optimized,
        .rem,
        .rem_optimized,
        .mod,
        .mod_optimized,
        .max,
        .min,
        .bit_and,
        .bit_or,
        .shr,
        .shr_exact,
        .shl,
        .shl_exact,
        .shl_sat,
        .xor,
        .cmp_lt,
        .cmp_lt_optimized,
        .cmp_lte,
        .cmp_lte_optimized,
        .cmp_eq,
        .cmp_eq_optimized,
        .cmp_gte,
        .cmp_gte_optimized,
        .cmp_gt,
        .cmp_gt_optimized,
        .cmp_neq,
        .cmp_neq_optimized,
        .array_elem_val,
        .slice_elem_val,
        .ptr_elem_val,
        .legalize_vec_elem_val,
        => {
            const bin_op = air_data[@backingInt(air_inst_index)].bin_op;

            try isel.analyzeUse(bin_op.lhs);
            try isel.analyzeUse(bin_op.rhs);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .ptr_add,
        .ptr_sub,
        .add_with_overflow,
        .sub_with_overflow,
        .mul_with_overflow,
        .shl_with_overflow,
        .slice,
        .slice_elem_ptr,
        .ptr_elem_ptr,
        => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;

            try isel.analyzeUse(bin_op.lhs);
            try isel.analyzeUse(bin_op.rhs);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .alloc => {
            const ty = air_data[@backingInt(air_inst_index)].ty;

            isel.stack_align = isel.stack_align.maxStrict(ty.ptrAlignment(zcu));
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .inferred_alloc,
        .inferred_alloc_comptime,
        .wasm_memory_size,
        .wasm_memory_grow,
        .work_item_id,
        .work_group_size,
        .work_group_id,
        .spirv_runtime_array_len,
        .array_to_vector,
        => unreachable,
        .ret_ptr => {
            const ty = air_data[@backingInt(air_inst_index)].ty;

            if (isel.live_values.get(Block.main)) |ret_vi| switch (ret_vi.parent(isel)) {
                .unallocated, .stack_slot => isel.stack_align = isel.stack_align.maxStrict(ty.ptrAlignment(zcu)),
                .value, .constant => unreachable,
                .address => |address_vi| try isel.live_values.putNoClobber(gpa, air_inst_index, address_vi.ref(isel)),
            };
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .assembly => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const unwrapped_asm = isel.air.unwrapAsm(air_inst_index);

            for (unwrapped_asm.outputs) |operand| if (operand != .none) try isel.analyzeUse(operand);
            for (unwrapped_asm.inputs) |operand| try isel.analyzeUse(operand);
            if (ty_pl.ty.ip_index != .void_type) try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .not,
        .clz,
        .ctz,
        .popcount,
        .byte_swap,
        .bit_reverse,
        .abs,
        .load,
        .fptrunc,
        .fpext,
        .int_cast,
        .int_cast_safe,
        .trunc,
        .optional_payload,
        .optional_payload_ptr,
        .optional_payload_ptr_set,
        .wrap_optional,
        .unwrap_errunion_payload,
        .unwrap_errunion_err,
        .unwrap_errunion_payload_ptr,
        .unwrap_errunion_err_ptr,
        .errunion_payload_ptr_set,
        .wrap_errunion_payload,
        .wrap_errunion_err,
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        .get_union_tag,
        .ptr_slice_len_ptr,
        .ptr_slice_ptr_ptr,
        .array_to_slice,
        .int_from_float,
        .int_from_float_optimized,
        .int_from_float_safe,
        .int_from_float_optimized_safe,
        .float_from_int,
        .splat,
        .error_set_has_value,
        .addrspace_cast,
        .c_va_arg,
        .c_va_copy,
        => {
            const ty_op = air_data[@backingInt(air_inst_index)].ty_op;

            try isel.analyzeUse(ty_op.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .bit_cast,
        .ptr_cast,
        .ptr_from_int,
        .int_from_ptr,
        .error_cast,
        .error_from_int,
        .int_from_error,
        .union_from_enum,
        => {
            const ty_op = air_data[@backingInt(air_inst_index)].ty_op;
            maybe_noop: {
                if (ty_op.ty.ip_index != isel.air.typeOf(ty_op.operand, ip).toIntern()) break :maybe_noop;
                if (true) break :maybe_noop;
                if (ty_op.operand.toIndex()) |src_air_inst_index| {
                    if (isel.hints.get(src_air_inst_index)) |hint_vpsi| {
                        try isel.hints.putNoClobber(gpa, air_inst_index, hint_vpsi);
                    }
                }
            }
            try isel.analyzeUse(ty_op.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .bit_cast_safe => unreachable, // legalized
        inline .block, .dbg_inline_block => |air_tag| {
            const air_body_block = switch (air_tag) {
                else => comptime unreachable,
                .block => isel.air.unwrapBlock(air_inst_index),
                .dbg_inline_block => isel.air.unwrapDbgBlock(air_inst_index),
            };

            const result_ty = air_body_block.ty.toIntern();

            if (result_ty == .noreturn_type) {
                try isel.analyze(air_body_block.body);

                air_body_index += 1;
                break :air_tag;
            }

            assert(!(try isel.blocks.getOrPut(gpa, air_inst_index)).found_existing);
            try isel.analyze(air_body_block.body);
            const block_entry = isel.blocks.pop().?;
            assert(block_entry.key == air_inst_index);

            if (result_ty != .void_type) try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .loop => {
            const air_body_block = isel.air.unwrapBlock(air_inst_index);

            const initial_dom_start = isel.dom_start;
            const initial_dom_len = isel.dom_len;
            isel.dom_start = @intCast(isel.dom.items.len);
            isel.dom_len = @intCast(isel.blocks.count());
            try isel.active_loops.append(gpa, @fromBackingInt(@intCast(isel.loops.count())));
            try isel.loops.putNoClobber(gpa, air_inst_index, .{
                .def_order = @intCast(isel.def_order.count()),
                .dom = isel.dom_start,
                .depth = isel.dom_len,
                .live = 0,
                .live_registers = undefined,
                .repeat_list = undefined,
            });
            try isel.dom.appendNTimes(gpa, 0, @divCeil(isel.dom_len, @bitSizeOf(DomInt)));
            try isel.analyze(air_body_block.body);
            for (
                isel.dom.items[initial_dom_start..].ptr,
                isel.dom.items[isel.dom_start..][0..@divCeil(initial_dom_len, @bitSizeOf(DomInt))],
            ) |*initial_dom, loop_dom| initial_dom.* |= loop_dom;
            isel.dom_start = initial_dom_start;
            isel.dom_len = initial_dom_len;
            assert(isel.active_loops.pop().?.inst(isel) == air_inst_index);

            air_body_index += 1;
        },
        .repeat, .trap, .unreach => air_body_index += 1,
        .br => {
            const br = air_data[@backingInt(air_inst_index)].br;
            const block_index = isel.blocks.getIndex(br.block_inst).?;
            if (block_index < isel.dom_len) isel.dom.items[isel.dom_start + block_index / @bitSizeOf(DomInt)] |= @as(DomInt, 1) << @truncate(block_index);
            try isel.analyzeUse(br.operand);

            air_body_index += 1;
        },
        .breakpoint, .dbg_stmt, .dbg_empty_stmt, .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline, .c_va_end => {
            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .call,
        .call_always_tail,
        .call_never_tail,
        .call_never_inline,
        => {
            const air_call = isel.air.unwrapCall(air_inst_index);
            const args = air_call.args;
            isel.saved_registers.insert(.lr);
            const callee_ty = isel.air.typeOf(air_call.callee, ip);
            const func_info = switch (ip.indexToKey(callee_ty.toIntern())) {
                else => unreachable,
                .func_type => |func_type| func_type,
                .ptr_type => |ptr_type| ip.indexToKey(ptr_type.child).func_type,
            };

            try isel.analyzeUse(air_call.callee);
            var param_it: CallAbiIterator = .init;
            if (func_info.is_var_args and isel.target.os.tag == .windows) param_it.windows_var_args = .caller;
            for (args, 0..) |arg, arg_index| {
                const restore_values_len = isel.values.items.len;
                defer isel.values.shrinkRetainingCapacity(restore_values_len);
                const param_vi = param_vi: {
                    const param_ty = isel.air.typeOf(arg, ip);
                    if (arg_index >= func_info.param_types.len) {
                        assert(func_info.is_var_args);
                        switch (isel.va_list) {
                            .other => break :param_vi try param_it.nonSysvVarArg(isel, param_ty),
                            .sysv => {},
                        }
                    }
                    break :param_vi try param_it.param(isel, param_ty);
                } orelse continue;
                defer param_vi.deref(isel);
                const passed_vi = switch (param_vi.parent(isel)) {
                    .unallocated, .stack_slot => param_vi,
                    .value, .constant => unreachable,
                    .address => |address_vi| address_vi,
                };
                switch (passed_vi.parent(isel)) {
                    .unallocated => {},
                    .stack_slot => |stack_slot| {
                        assert(stack_slot.base == .sp);
                        isel.stack_size = @max(
                            isel.stack_size,
                            stack_slot.offset + @as(u24, @intCast(passed_vi.size(isel))),
                        );
                    },
                    .value, .constant, .address => unreachable,
                }

                try isel.analyzeUse(arg);
            }

            var ret_it: CallAbiIterator = .init;
            if (try ret_it.ret(isel, isel.air.typeOfIndex(air_inst_index, ip))) |ret_vi| {
                tracking_log.debug("${d} <- %{d}", .{ @backingInt(ret_vi), @backingInt(air_inst_index) });
                switch (ret_vi.parent(isel)) {
                    .unallocated, .stack_slot => {},
                    .value, .constant => unreachable,
                    .address => |address_vi| {
                        defer address_vi.deref(isel);
                        const ret_value = ret_vi.get(isel);
                        ret_value.flags.parent_tag = .unallocated;
                        ret_value.parent_payload = .{ .unallocated = {} };
                    },
                }
                try isel.live_values.putNoClobber(gpa, air_inst_index, ret_vi);

                try isel.def_order.putNoClobber(gpa, air_inst_index, {});
            }

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .sqrt,
        .sin,
        .cos,
        .tan,
        .exp,
        .exp2,
        .log,
        .log2,
        .log10,
        .floor,
        .ceil,
        .round,
        .trunc_float,
        .neg,
        .neg_optimized,
        .is_null,
        .is_non_null,
        .is_null_ptr,
        .is_non_null_ptr,
        .is_err,
        .is_non_err,
        .is_err_ptr,
        .is_non_err_ptr,
        .is_named_enum_value,
        .tag_name,
        .error_name,
        .cmp_lte_errors_len,
        .freeze,
        => {
            const un_op = air_data[@backingInt(air_inst_index)].un_op;

            try isel.analyzeUse(un_op);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .cmp_vector, .cmp_vector_optimized => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const extra = isel.air.extraData(Air.VectorCmp, ty_pl.payload).data;

            try isel.analyzeUse(extra.lhs);
            try isel.analyzeUse(extra.rhs);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .cond_br => {
            const cond_br = isel.air.unwrapCondBr(air_inst_index);

            try isel.analyzeUse(cond_br.condition);

            try isel.analyze(cond_br.then_body);
            try isel.analyze(cond_br.else_body);

            air_body_index += 1;
        },
        .switch_br => {
            const switch_br = isel.air.unwrapSwitch(air_inst_index);

            try isel.analyzeUse(switch_br.operand);

            var cases_it = switch_br.iterateCases();
            while (cases_it.next()) |case| try isel.analyze(case.body);
            if (switch_br.else_body_len > 0) try isel.analyze(cases_it.elseBody());

            air_body_index += 1;
        },
        .loop_switch_br => {
            const switch_br = isel.air.unwrapSwitch(air_inst_index);

            const initial_dom_start = isel.dom_start;
            const initial_dom_len = isel.dom_len;
            isel.dom_start = @intCast(isel.dom.items.len);
            isel.dom_len = @intCast(isel.blocks.count());
            try isel.active_loops.append(gpa, @fromBackingInt(@intCast(isel.loops.count())));
            try isel.loops.putNoClobber(gpa, air_inst_index, .{
                .def_order = @intCast(isel.def_order.count()),
                .dom = isel.dom_start,
                .depth = isel.dom_len,
                .live = 0,
                .live_registers = undefined,
                .repeat_list = undefined,
            });
            try isel.dom.appendNTimes(gpa, 0, @divCeil(isel.dom_len, @bitSizeOf(DomInt)));

            var cases_it = switch_br.iterateCases();
            while (cases_it.next()) |case| try isel.analyze(case.body);
            if (switch_br.else_body_len > 0) try isel.analyze(cases_it.elseBody());

            for (
                isel.dom.items[initial_dom_start..].ptr,
                isel.dom.items[isel.dom_start..][0..@divCeil(initial_dom_len, @bitSizeOf(DomInt))],
            ) |*initial_dom, loop_dom| initial_dom.* |= loop_dom;
            isel.dom_start = initial_dom_start;
            isel.dom_len = initial_dom_len;
            assert(isel.active_loops.pop().?.inst(isel) == air_inst_index);

            air_body_index += 1;
        },
        .switch_dispatch => {
            const br = air_data[@backingInt(air_inst_index)].br;

            try isel.analyzeUse(br.operand);

            air_body_index += 1;
        },
        .@"try", .try_cold => {
            const unwrapped_try = isel.air.unwrapTry(air_inst_index);

            try isel.analyzeUse(unwrapped_try.error_union);
            try isel.analyze(unwrapped_try.else_body);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .try_ptr, .try_ptr_cold => {
            const unwrapped_try = isel.air.unwrapTryPtr(air_inst_index);

            try isel.analyzeUse(unwrapped_try.error_union_ptr);
            try isel.analyze(unwrapped_try.else_body);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .ret, .ret_safe, .ret_load => {
            const un_op = air_data[@backingInt(air_inst_index)].un_op;
            isel.returns = true;

            const block_index = 0;
            assert(isel.blocks.keys()[block_index] == Block.main);
            if (isel.dom_len > 0) isel.dom.items[isel.dom_start] |= 1 << block_index;

            try isel.analyzeUse(un_op);

            air_body_index += 1;
        },
        .store,
        .store_safe,
        .set_union_tag,
        .memset,
        .memset_safe,
        .memcpy,
        .memmove,
        .atomic_store_unordered,
        .atomic_store_monotonic,
        .atomic_store_release,
        .atomic_store_seq_cst,
        => {
            const bin_op = air_data[@backingInt(air_inst_index)].bin_op;

            try isel.analyzeUse(bin_op.lhs);
            try isel.analyzeUse(bin_op.rhs);

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .struct_field_ptr, .agg_field_val => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const extra = isel.air.extraData(Air.StructField, ty_pl.payload).data;

            try isel.analyzeUse(extra.struct_operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .slice_len => {
            const ty_op = air_data[@backingInt(air_inst_index)].ty_op;

            try isel.analyzeUse(ty_op.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            // The length shares the operand's part only when the operand is an instruction (see `.slice_ptr`).
            if (ty_op.operand.toIndex() != null) {
                const slice_vi = try isel.use(ty_op.operand);
                var len_part_it = slice_vi.field(isel.air.typeOf(ty_op.operand, ip), 8, 8);
                if (try len_part_it.only(isel)) |len_part_vi|
                    try isel.live_values.putNoClobber(gpa, air_inst_index, len_part_vi.ref(isel));
            }

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .slice_ptr => {
            const ty_op = air_data[@backingInt(air_inst_index)].ty_op;

            try isel.analyzeUse(ty_op.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            // The pointer becomes a part of the operand's value, so the copy that defines it in `body`
            // copies the part onto itself. That holds only for an instruction operand, which has one live
            // value. An interned slice (a comptime `[]const u8` that Sema left behind a runtime
            // `slice_ptr`) gets a fresh constant value at every `use`: aliasing a part of this one would
            // make `body` define a part of a constant, which `defReg` cannot do. Its pointer is an ordinary
            // value that the copy loads from the constant.
            if (ty_op.operand.toIndex() != null) {
                const slice_vi = try isel.use(ty_op.operand);
                var ptr_part_it = slice_vi.field(isel.air.typeOf(ty_op.operand, ip), 0, 8);
                if (try ptr_part_it.only(isel)) |ptr_part_vi|
                    try isel.live_values.putNoClobber(gpa, air_inst_index, ptr_part_vi.ref(isel));
            }

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .reduce, .reduce_optimized => {
            const reduce = air_data[@backingInt(air_inst_index)].reduce;

            try isel.analyzeUse(reduce.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .shuffle_one => {
            const extra = isel.air.unwrapShuffleOne(zcu, air_inst_index);

            try isel.analyzeUse(extra.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .shuffle_two => {
            const extra = isel.air.unwrapShuffleTwo(zcu, air_inst_index);

            try isel.analyzeUse(extra.operand_a);
            try isel.analyzeUse(extra.operand_b);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .select, .mul_add => {
            const pl_op = air_data[@backingInt(air_inst_index)].pl_op;
            const bin_op = isel.air.extraData(Air.Bin, pl_op.payload).data;

            try isel.analyzeUse(pl_op.operand);
            try isel.analyzeUse(bin_op.lhs);
            try isel.analyzeUse(bin_op.rhs);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .cmpxchg_weak, .cmpxchg_strong => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const extra = isel.air.extraData(Air.Cmpxchg, ty_pl.payload).data;

            try isel.analyzeUse(extra.ptr);
            try isel.analyzeUse(extra.expected_value);
            try isel.analyzeUse(extra.new_value);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .atomic_load => {
            const atomic_load = air_data[@backingInt(air_inst_index)].atomic_load;

            try isel.analyzeUse(atomic_load.ptr);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .atomic_rmw => {
            const pl_op = air_data[@backingInt(air_inst_index)].pl_op;
            const extra = isel.air.extraData(Air.AtomicRmw, pl_op.payload).data;

            try isel.analyzeUse(pl_op.operand);
            try isel.analyzeUse(extra.operand);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .aggregate_init => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const elements: []const Air.Inst.Ref = @ptrCast(isel.air.extra.items[ty_pl.payload..][0..@intCast(ty_pl.ty.arrayLen(zcu))]);

            for (elements) |element| try isel.analyzeUse(element);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .union_init => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const extra = isel.air.extraData(Air.UnionInit, ty_pl.payload).data;

            try isel.analyzeUse(extra.init);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .prefetch => {
            const prefetch = air_data[@backingInt(air_inst_index)].prefetch;

            try isel.analyzeUse(prefetch.ptr);

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .field_parent_ptr => {
            const ty_pl = air_data[@backingInt(air_inst_index)].ty_pl;
            const extra = isel.air.extraData(Air.FieldParentPtr, ty_pl.payload).data;

            try isel.analyzeUse(extra.field_ptr);
            try isel.def_order.putNoClobber(gpa, air_inst_index, {});

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
        .set_err_return_trace => {
            const un_op = air_data[@backingInt(air_inst_index)].un_op;

            try isel.analyzeUse(un_op);

            air_body_index += 1;
            air_inst_index = air_body[air_body_index];
            continue :air_tag air_tags[@backingInt(air_inst_index)];
        },
    }
    assert(air_body_index == air_body.len);
    isel.def_order.shrinkRetainingCapacity(initial_def_order_len);
}

fn analyzeUse(isel: *Select, air_ref: Air.Inst.Ref) !void {
    const air_inst_index = air_ref.toIndex() orelse return;
    const def_order_index = isel.def_order.getIndex(air_inst_index).?;

    // Loop liveness
    var active_loop_index = isel.active_loops.items.len;
    while (active_loop_index > 0) {
        const prev_active_loop_index = active_loop_index - 1;
        const active_loop = isel.active_loops.items[prev_active_loop_index];
        if (def_order_index >= active_loop.get(isel).def_order) break;
        active_loop_index = prev_active_loop_index;
    }
    if (active_loop_index < isel.active_loops.items.len) {
        const active_loop = isel.active_loops.items[active_loop_index];
        const loop_live_gop =
            try isel.loop_live.set.getOrPut(isel.pt.zcu.gpa, .{ active_loop, air_inst_index });
        if (!loop_live_gop.found_existing) active_loop.get(isel).live += 1;
    }
}

pub fn finishAnalysis(isel: *Select) !void {
    const gpa = isel.pt.zcu.gpa;

    // Loop Liveness
    if (isel.loops.count() > 0) {
        try isel.loops.ensureUnusedCapacity(gpa, 1);

        const loop_live_len: u32 = @intCast(isel.loop_live.set.count());
        if (loop_live_len > 0) {
            try isel.loop_live.list.resize(gpa, loop_live_len);

            const loops = isel.loops.values();
            for (loops[1..], loops[0 .. loops.len - 1]) |*loop, prev_loop| loop.live += prev_loop.live;
            assert(loops[loops.len - 1].live == loop_live_len);

            for (isel.loop_live.set.keys()) |entry| {
                const loop, const inst = entry;
                const loop_live = &loop.get(isel).live;
                loop_live.* -= 1;
                isel.loop_live.list.items[loop_live.*] = inst;
            }
            assert(loops[0].live == 0);
        }

        const invalid_gop = isel.loops.getOrPutAssumeCapacity(Loop.invalid);
        assert(!invalid_gop.found_existing);
        invalid_gop.value_ptr.live = loop_live_len;
    }
}

/// The instructions of a body, from the last to the first.
const Walk = struct {
    isel: *Select,
    tag_items: []const Air.Inst.Tag,
    data_items: []const Air.Inst.Data,
    body: []const Air.Inst.Index,
    body_index: u32,
    inst_index: Air.Inst.Index,

    fn tag(it: *@This(), inst_index: Air.Inst.Index) Air.Inst.Tag {
        return it.tag_items[@backingInt(inst_index)];
    }

    fn data(it: *@This(), inst_index: Air.Inst.Index) Air.Inst.Data {
        return it.data_items[@backingInt(inst_index)];
    }

    /// The next instruction, unless it has bodies of its own: those are for `body`.
    fn next(it: *@This()) ?Air.Inst.Tag {
        const inst_index = it.peek() orelse {
            @branchHint(.unlikely);
            return null;
        };
        if (hasBody(it.tag(inst_index))) return null;
        return it.tag(it.take());
    }

    fn peek(it: *@This()) ?Air.Inst.Index {
        return if (it.body_index == 0) null else it.body[it.body_index - 1];
    }

    fn take(it: *@This()) Air.Inst.Index {
        it.body_index -= 1;
        it.inst_index = it.body[it.body_index];
        wip_mir_log.debug("{f}", .{it.fmtAir(it.inst_index)});
        return it.inst_index;
    }

    fn hasBody(air_tag: Air.Inst.Tag) bool {
        return switch (air_tag) {
            .block, .loop, .cond_br, .switch_br, .@"try", .try_cold, .try_ptr, .try_ptr_cold, .dbg_inline_block => true,
            else => false,
        };
    }

    fn fmtAir(it: @This(), inst: Air.Inst.Index) struct {
        isel: *Select,
        inst: Air.Inst.Index,
        pub fn format(fmt_air: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            fmt_air.isel.air.writeInst(writer, fmt_air.inst, fmt_air.isel.pt.zcu, null);
        }
    } {
        return .{ .isel = it.isel, .inst = inst };
    }
};

pub fn body(isel: *Select, air_body: []const Air.Inst.Index) codegen.Error!void {
    {
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| switch (live_reg_entry.value.*) {
            _ => {
                const ra = &live_reg_entry.value.get(isel).location_payload.small.register;
                assert(ra.* == live_reg_entry.key);
                ra.* = .zr;
                live_reg_entry.value.* = .free;
            },
            .allocating => live_reg_entry.value.* = .free,
            .free => {},
        };
    }

    var air: Walk = .{
        .isel = isel,
        .tag_items = isel.air.instructions.items(.tag),
        .data_items = isel.air.instructions.items(.data),
        .body = air_body,
        .body_index = @intCast(air_body.len),
        .inst_index = undefined,
    };
    while (air.peek()) |air_inst_index| {
        switch (air.tag(air_inst_index)) {
            .block => try isel.emitBlock(air.take()),
            .loop => try isel.emitLoop(air.take()),
            .cond_br => try isel.emitCondBr(air.take()),
            .switch_br => try isel.emitSwitch(air.take()),
            .@"try", .try_cold => try isel.emitTry(air.take()),
            .try_ptr, .try_ptr_cold => try isel.emitTryPtr(air.take()),
            .dbg_inline_block => try isel.emitInlined(air.take()),
            else => try isel.straight(&air),
        }
    }
}

/// The instructions up to one with bodies. Apart from `body`: the values this keeps on the stack are
/// many, and not needed once for every level of nested blocks.
noinline fn straight(isel: *Select, air: *Walk) codegen.Error!void {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const gpa = zcu.gpa;
    air_tag: switch (air.next().?) {
        else => |air_tag| return isel.fail("unimplemented {t}", .{air_tag}),

        // From the `scalarize_*` legalizations: vector elements at run-time indices.
        .legalize_vec_elem_val => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_vi| unused: {
                defer elem_vi.value.deref(isel);
                const bin_op = air.data(air.inst_index).bin_op;
                try isel.vecElemVal(.legalize_vec_elem_val, elem_vi.value, isel.air.typeOf(bin_op.lhs, ip), .{ .value = bin_op.lhs }, bin_op.rhs) orelse break :unused;
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .legalize_vec_store_elem => {
            const pl_op = air.data(air.inst_index).pl_op;
            const bin = isel.air.extraData(Air.Bin, pl_op.payload).data;
            try isel.vecStoreElem(isel.air.typeOf(pl_op.operand, ip).childType(zcu), pl_op.operand, bin.lhs, bin.rhs);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },

        .arg => {
            const arg_vi = isel.live_values.fetchRemove(air.inst_index).?.value;
            defer arg_vi.deref(isel);
            switch (arg_vi.parent(isel)) {
                .unallocated, .stack_slot => if (arg_vi.hint(isel)) |arg_ra| {
                    try arg_vi.defLiveIn(isel, arg_ra, comptime &.initFill(.free));
                } else {
                    var arg_part_it = arg_vi.parts(isel);
                    while (arg_part_it.next()) |arg_part| {
                        // A parameter passed on the stack (C.11, C.13) has no register hints: its
                        // parts already live in the caller's argument area.
                        const arg_part_ra = arg_part.hint(isel) orelse {
                            assert(arg_vi.parent(isel) == .stack_slot);
                            continue;
                        };
                        try arg_part.defLiveIn(isel, arg_part_ra, comptime &.initFill(.free));
                    }
                },
                .value, .constant => unreachable,
                // The pointer to an indirectly passed parameter is itself on the stack
                // when it was past the last general register (C.11, C.13).
                .address => |address_vi| if (address_vi.hint(isel)) |address_ra|
                    try address_vi.defLiveIn(isel, address_ra, comptime &.initFill(.free))
                else
                    assert(address_vi.parent(isel) == .stack_slot),
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .add, .add_safe, .add_optimized, .add_wrap, .sub, .sub_safe, .sub_optimized, .sub_wrap => |air_tag| {
            const live = isel.live_values.fetchRemove(air.inst_index);
            // The check is there also when nothing uses the result.
            if (live != null or air_tag == .add_safe or air_tag == .sub_safe) unused: {
                const res_vi: struct { value: Value.Index } = .{ .value = if (live) |x| x.value else dead: {
                    try isel.values.ensureUnusedCapacity(gpa, 1);
                    const dead = isel.initValue(isel.air.typeOfIndex(air.inst_index, ip));
                    _ = dead.ref(isel);
                    break :dead dead;
                } };
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isRuntimeFloat()) {
                    if (try isel.wideIntBits(air_tag, ty)) |_| {
                        try isel.wideAddOrSub(res_vi.value, air_tag, ty, bin_op.lhs, bin_op.rhs);
                        break :unused;
                    }
                    try res_vi.value.addOrSubtract(isel, ty, try isel.use(bin_op.lhs), switch (air_tag) {
                        else => unreachable,
                        .add, .add_safe, .add_wrap => .add,
                        .sub, .sub_safe, .sub_wrap => .sub,
                    }, try isel.use(bin_op.rhs), .{
                        .overflow = switch (air_tag) {
                            else => unreachable,
                            .add, .sub => .@"unreachable",
                            .add_safe, .sub_safe => .{ .panic = .integer_overflow },
                            .add_wrap, .sub_wrap => .wrap,
                        },
                    });
                } else switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt) continue :bits 32 else switch (air_tag) {
                                else => unreachable,
                                .add, .add_optimized => .fadd(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                                .sub, .sub_optimized => .fsub(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                            },
                            32 => switch (air_tag) {
                                else => unreachable,
                                .add, .add_optimized => .fadd(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                                .sub, .sub_optimized => .fsub(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                            },
                            64 => switch (air_tag) {
                                else => unreachable,
                                .add, .add_optimized => .fadd(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                                .sub, .sub_optimized => .fsub(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                            },
                        });
                        if (need_fcvt) {
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (air_tag) {
                                else => unreachable,
                                .add, .add_optimized => switch (bits) {
                                    else => unreachable,
                                    16 => "__addhf3",
                                    32 => "__addsf3",
                                    64 => "__adddf3",
                                    80 => "__addxf3",
                                    128 => "__addtf3",
                                },
                                .sub, .sub_optimized => switch (bits) {
                                    else => unreachable,
                                    16 => "__subhf3",
                                    32 => "__subsf3",
                                    64 => "__subdf3",
                                    80 => "__subxf3",
                                    128 => "__subtf3",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 2, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .add_sat, .sub_sat => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.helperIntBits(air_tag, ty, 64)) |_| {
                    try isel.wideBinary(res_vi.value, ty, switch (air_tag) {
                        else => unreachable,
                        .add_sat => "__addsatei4",
                        .sub_sat => "__subsatei4",
                    }, bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                switch (int_info.bits) {
                    0 => unreachable,
                    32, 64 => |bits| switch (int_info.signedness) {
                        .signed => {
                            // Signed saturating add/sub.
                            //   adds/subs unsat, a, b          ; V := signed overflow
                            //   asr       sat,   a, #(bits-1)   ; sat := all-ones if a<0 else 0
                            //   eor       sat,   sat, #INT_MIN   ; sat := INT_MAX (a>=0) / INT_MIN (a<0)
                            //   csel      res,   sat, unsat, vs  ; overflow -> saturate
                            // For sub, the saturation direction is governed by the
                            // sign of the minuend `a`, same as add.
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const unsat_res_ra = try isel.allocIntReg();
                            defer isel.freeReg(unsat_res_ra);
                            const sat_ra = try isel.allocIntReg();
                            defer isel.freeReg(sat_ra);
                            switch (bits) {
                                else => unreachable,
                                32 => {
                                    try isel.emit(.csel(res_ra.w(), sat_ra.w(), unsat_res_ra.w(), .vs));
                                    // sat(sign-broadcast) ^ INT_MAX  ->  INT_MAX (a>=0) / INT_MIN (a<0).
                                    // INT_MAX for 32-bit is the bitmask of 31 low ones (imms = bits-1-1).
                                    try isel.emit(.eor(sat_ra.w(), sat_ra.w(), .{ .immediate = .{
                                        .N = .word,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1 - 1),
                                    } }));
                                    // asr sat, a, #31  (sbfm immr=31, imms=31 broadcasts the sign bit)
                                    try isel.emit(.sbfm(sat_ra.w(), lhs_mat.ra.w(), .{
                                        .N = .word,
                                        .immr = @intCast(bits - 1),
                                        .imms = @intCast(bits - 1),
                                    }));
                                    try isel.emit(switch (air_tag) {
                                        else => unreachable,
                                        .add_sat => .adds(unsat_res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }),
                                        .sub_sat => .subs(unsat_res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }),
                                    });
                                },
                                64 => {
                                    try isel.emit(.csel(res_ra.x(), sat_ra.x(), unsat_res_ra.x(), .vs));
                                    try isel.emit(.eor(sat_ra.x(), sat_ra.x(), .{ .immediate = .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1 - 1),
                                    } }));
                                    // asr sat, a, #63  (sbfm immr=63, imms=63)
                                    try isel.emit(.sbfm(sat_ra.x(), lhs_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = @intCast(bits - 1),
                                        .imms = @intCast(bits - 1),
                                    }));
                                    try isel.emit(switch (air_tag) {
                                        else => unreachable,
                                        .add_sat => .adds(unsat_res_ra.x(), lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }),
                                        .sub_sat => .subs(unsat_res_ra.x(), lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }),
                                    });
                                },
                            }
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        .unsigned => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const unsat_res_ra = try isel.allocIntReg();
                            defer isel.freeReg(unsat_res_ra);
                            switch (air_tag) {
                                else => unreachable,
                                .add_sat => switch (bits) {
                                    else => unreachable,
                                    32 => {
                                        try isel.emit(.csinv(res_ra.w(), unsat_res_ra.w(), .wzr, .invert(.cs)));
                                        try isel.emit(.adds(unsat_res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                                    },
                                    64 => {
                                        try isel.emit(.csinv(res_ra.x(), unsat_res_ra.x(), .xzr, .invert(.cs)));
                                        try isel.emit(.adds(unsat_res_ra.x(), lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }));
                                    },
                                },
                                .sub_sat => switch (bits) {
                                    else => unreachable,
                                    32 => {
                                        try isel.emit(.csel(res_ra.w(), unsat_res_ra.w(), .wzr, .invert(.cc)));
                                        try isel.emit(.subs(unsat_res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                                    },
                                    64 => {
                                        try isel.emit(.csel(res_ra.x(), unsat_res_ra.x(), .xzr, .invert(.cc)));
                                        try isel.emit(.subs(unsat_res_ra.x(), lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }));
                                    },
                                },
                            }
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                    },
                    1...31, 33...63 => {
                        // Widths below the register size: the operands are kept zero- or sign-extended, so the
                        // exact sum or difference fits the register and is clamped to the type's range.
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        try isel.narrowSat(air_tag, int_info, res_ra, lhs_mat.ra, rhs_mat.ra);
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .shl_sat => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.helperIntBits(air_tag, ty, 64)) |_| {
                    const amount_ty = isel.air.typeOf(bin_op.rhs, ip);
                    if (!amount_ty.isAbiInt(zcu) or amount_ty.intInfo(zcu).bits > wide_int_max_bits)
                        return isel.fail("bad {t} amount {f}", .{ air_tag, isel.fmtType(amount_ty) });
                    try isel.wideShift(res_vi.value, ty, "__shlsatei4", bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                switch (int_info.bits) {
                    0 => unreachable,
                    // The shift amount of a 1 bit integer has no bits.
                    1 => return isel.fail("unimplemented {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    2...64 => {
                        const amount_ty = isel.air.typeOf(bin_op.rhs, ip);
                        const amount_bits = if (amount_ty.isAbiInt(zcu)) amount_ty.intInfo(zcu).bits else std.math.maxInt(u16);
                        if (amount_bits > wide_int_max_bits)
                            return isel.fail("bad {t} amount {f}", .{ air_tag, isel.fmtType(amount_ty) });
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        if (amount_bits > 64) {
                            const amount_ra = try isel.allocIntReg();
                            defer isel.freeReg(amount_ra);
                            try isel.narrowShlSat(int_info, res_ra, lhs_mat.ra, amount_ra, 64);
                            try isel.clampedAmount(amount_ra, bin_op.rhs);
                        } else {
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.narrowShlSat(int_info, res_ra, lhs_mat.ra, rhs_mat.ra, @intCast(amount_bits));
                            try rhs_mat.finish(isel);
                        }
                        try lhs_mat.finish(isel);
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .mul, .mul_optimized, .mul_wrap => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isRuntimeFloat()) {
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    const int_info = ty.intInfo(zcu);
                    switch (int_info.bits) {
                        0 => unreachable,
                        1 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            switch (int_info.signedness) {
                                .signed => switch (air_tag) {
                                    else => unreachable,
                                    .mul => break :unused try isel.emit(.orr(res_ra.w(), .wzr, .{ .register = .wzr })),
                                    .mul_wrap => {},
                                },
                                .unsigned => {},
                            }
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.@"and"(res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        2...32 => |bits| {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            switch (air_tag) {
                                else => unreachable,
                                .mul => {},
                                .mul_wrap => switch (bits) {
                                    else => unreachable,
                                    1...31 => try isel.emit(switch (int_info.signedness) {
                                        .signed => .sbfm(res_ra.w(), res_ra.w(), .{
                                            .N = .word,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                        .unsigned => .ubfm(res_ra.w(), res_ra.w(), .{
                                            .N = .word,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                    }),
                                    32 => {},
                                },
                            }
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.madd(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w(), .wzr));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        33...64 => |bits| {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            switch (air_tag) {
                                else => unreachable,
                                .mul => {},
                                .mul_wrap => switch (bits) {
                                    else => unreachable,
                                    33...63 => try isel.emit(switch (int_info.signedness) {
                                        .signed => .sbfm(res_ra.x(), res_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                        .unsigned => .ubfm(res_ra.x(), res_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                    }),
                                    64 => {},
                                },
                            }
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.madd(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        65...128 => |bits| {
                            var res_hi64_it = res_vi.value.field(ty, 8, 8);
                            const res_hi64_vi = try res_hi64_it.only(isel);
                            const res_hi64_ra = try res_hi64_vi.?.defReg(isel);
                            // The low half is defined next: without the lock a part that is spilled to the
                            // stack gets the same scratch register as the high half.
                            const res_hi64_lock: RegLock = if (res_hi64_ra) |ra| isel.lockReg(ra) else .empty;
                            defer res_hi64_lock.unlock(isel);
                            var res_lo64_it = res_vi.value.field(ty, 0, 8);
                            const res_lo64_vi = try res_lo64_it.only(isel);
                            const res_lo64_ra = try res_lo64_vi.?.defReg(isel);
                            if (res_hi64_ra == null and res_lo64_ra == null) break :unused;
                            if (res_hi64_ra) |res_ra| switch (air_tag) {
                                else => unreachable,
                                .mul => {},
                                .mul_wrap => switch (bits) {
                                    else => unreachable,
                                    // The high part holds bits 64 and up: extend from bit `bits - 64 - 1` of it.
                                    65...127 => try isel.emit(switch (int_info.signedness) {
                                        .signed => .sbfm(res_ra.x(), res_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = 0,
                                            .imms = @intCast(bits - 64 - 1),
                                        }),
                                        .unsigned => .ubfm(res_ra.x(), res_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = 0,
                                            .imms = @intCast(bits - 64 - 1),
                                        }),
                                    }),
                                    128 => {},
                                },
                            };
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_lo64_mat, const rhs_lo64_mat = lo64_mat: {
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                const rhs_lo64_mat = try rhs_lo64_vi.?.matReg(isel);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                const lhs_lo64_mat = try lhs_lo64_vi.?.matReg(isel);
                                break :lo64_mat .{ lhs_lo64_mat, rhs_lo64_mat };
                            };
                            if (res_lo64_ra) |res_ra| try isel.emit(.madd(res_ra.x(), lhs_lo64_mat.ra.x(), rhs_lo64_mat.ra.x(), .xzr));
                            if (res_hi64_ra) |res_ra| {
                                var rhs_hi64_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi64_vi = try rhs_hi64_it.only(isel);
                                const rhs_hi64_mat = try rhs_hi64_vi.?.matReg(isel);
                                var lhs_hi64_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi64_vi = try lhs_hi64_it.only(isel);
                                const lhs_hi64_mat = try lhs_hi64_vi.?.matReg(isel);
                                const acc_ra = try isel.allocIntReg();
                                defer isel.freeReg(acc_ra);
                                try isel.emit(.madd(res_ra.x(), lhs_hi64_mat.ra.x(), rhs_lo64_mat.ra.x(), acc_ra.x()));
                                try isel.emit(.madd(acc_ra.x(), lhs_lo64_mat.ra.x(), rhs_hi64_mat.ra.x(), acc_ra.x()));
                                try isel.emit(.umulh(acc_ra.x(), lhs_lo64_mat.ra.x(), rhs_lo64_mat.ra.x()));
                                try rhs_hi64_mat.finish(isel);
                                try lhs_hi64_mat.finish(isel);
                            }
                            try rhs_lo64_mat.finish(isel);
                            try lhs_lo64_mat.finish(isel);
                        },
                        129...wide_int_helper_max_bits => try isel.wideBinary(res_vi.value, ty, "__mulei4", bin_op.lhs, bin_op.rhs),
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    }
                } else switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt)
                                continue :bits 32
                            else
                                .fmul(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                            32 => .fmul(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                            64 => .fmul(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                        });
                        if (need_fcvt) {
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (bits) {
                                else => unreachable,
                                16 => "__mulhf3",
                                32 => "__mulsf3",
                                64 => "__muldf3",
                                80 => "__mulxf3",
                                128 => "__multf3",
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 2, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .mul_safe => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                switch (int_info.signedness) {
                    .signed => switch (int_info.bits) {
                        0 => unreachable,
                        1 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.orr(res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(.integer_overflow);
                            try isel.emit(.@"b."(
                                .invert(.ne),
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                            try isel.emit(.ands(.wzr, lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    },
                    .unsigned => switch (int_info.bits) {
                        0 => unreachable,
                        1 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.@"and"(res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        2...16 => |bits| {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(.integer_overflow);
                            try isel.emit(.@"b."(
                                .eq,
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                            try isel.emit(.ands(.wzr, res_ra.w(), .{ .immediate = .{
                                .N = .word,
                                .immr = @intCast(32 - bits),
                                .imms = @intCast(32 - bits - 1),
                            } }));
                            try isel.emit(.madd(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w(), .wzr));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        17...32 => |bits| {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(.integer_overflow);
                            try isel.emit(.@"b."(
                                .eq,
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                            try isel.emit(.ands(.xzr, res_ra.x(), .{ .immediate = .{
                                .N = .doubleword,
                                .immr = @intCast(64 - bits),
                                .imms = @intCast(64 - bits - 1),
                            } }));
                            try isel.emit(.umaddl(res_ra.x(), lhs_mat.ra.w(), rhs_mat.ra.w(), .xzr));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        33...63 => |bits| {
                            const lo64_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const hi64_ra = hi64_ra: {
                                const lo64_lock = isel.tryLockReg(lo64_ra);
                                defer lo64_lock.unlock(isel);
                                break :hi64_ra try isel.allocIntReg();
                            };
                            defer isel.freeReg(hi64_ra);
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(.integer_overflow);
                            try isel.emit(.cbz(
                                hi64_ra.x(),
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                            try isel.emit(.orr(hi64_ra.x(), hi64_ra.x(), .{ .shifted_register = .{
                                .register = lo64_ra.x(),
                                .shift = .{ .lsr = @intCast(bits) },
                            } }));
                            try isel.emit(.madd(lo64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                            try isel.emit(.umulh(hi64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        64 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            try isel.emit(.madd(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                            const hi64_ra = try isel.allocIntReg();
                            defer isel.freeReg(hi64_ra);
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(.integer_overflow);
                            try isel.emit(.cbz(
                                hi64_ra.x(),
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                            try isel.emit(.umulh(hi64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()));
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        65...128 => return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .mul_sat => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.helperIntBits(air_tag, ty, 64)) |_| {
                    try isel.wideBinary(res_vi.value, ty, "__mulsatei4", bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                switch (int_info.bits) {
                    0 => unreachable,
                    1 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        switch (int_info.signedness) {
                            .signed => try isel.emit(.orr(res_ra.w(), .wzr, .{ .register = .wzr })),
                            .unsigned => {
                                const lhs_vi = try isel.use(bin_op.lhs);
                                const rhs_vi = try isel.use(bin_op.rhs);
                                const lhs_mat = try lhs_vi.matReg(isel);
                                const rhs_mat = try rhs_vi.matReg(isel);
                                try isel.emit(.@"and"(res_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                                try rhs_mat.finish(isel);
                                try lhs_mat.finish(isel);
                            },
                        }
                    },
                    2...32 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const saturated_ra = switch (int_info.signedness) {
                            .signed => try isel.allocIntReg(),
                            .unsigned => switch (bits) {
                                else => unreachable,
                                2...31 => try isel.allocIntReg(),
                                32 => .zr,
                            },
                        };
                        defer if (saturated_ra != .zr) isel.freeReg(saturated_ra);
                        const unwrapped_ra = try isel.allocIntReg();
                        defer isel.freeReg(unwrapped_ra);
                        try isel.emit(switch (saturated_ra) {
                            else => .csel(res_ra.w(), unwrapped_ra.w(), saturated_ra.w(), .eq),
                            .zr => .csinv(res_ra.w(), unwrapped_ra.w(), saturated_ra.w(), .eq),
                        });
                        switch (bits) {
                            else => unreachable,
                            2...7, 9...15, 17...31 => switch (int_info.signedness) {
                                .signed => {
                                    const wrapped_ra = try isel.allocIntReg();
                                    defer isel.freeReg(wrapped_ra);
                                    switch (bits) {
                                        else => unreachable,
                                        1...7, 9...15 => {
                                            try isel.emit(.subs(.wzr, unwrapped_ra.w(), .{ .register = wrapped_ra.w() }));
                                            try isel.emit(.sbfm(wrapped_ra.w(), unwrapped_ra.w(), .{
                                                .N = .word,
                                                .immr = 0,
                                                .imms = @intCast(bits - 1),
                                            }));
                                        },
                                        17...31 => {
                                            try isel.emit(.subs(.xzr, unwrapped_ra.x(), .{ .register = wrapped_ra.x() }));
                                            try isel.emit(.sbfm(wrapped_ra.x(), unwrapped_ra.x(), .{
                                                .N = .doubleword,
                                                .immr = 0,
                                                .imms = @intCast(bits - 1),
                                            }));
                                        },
                                    }
                                },
                                .unsigned => switch (bits) {
                                    else => unreachable,
                                    1...7, 9...15 => try isel.emit(.ands(.wzr, unwrapped_ra.w(), .{ .immediate = .{
                                        .N = .word,
                                        .immr = @intCast(32 - bits),
                                        .imms = @intCast(32 - bits - 1),
                                    } })),
                                    17...31 => try isel.emit(.ands(.xzr, unwrapped_ra.x(), .{ .immediate = .{
                                        .N = .doubleword,
                                        .immr = @intCast(64 - bits),
                                        .imms = @intCast(64 - bits - 1),
                                    } })),
                                },
                            },
                            8 => try isel.emit(.subs(.wzr, unwrapped_ra.w(), .{ .extended_register = .{
                                .register = unwrapped_ra.w(),
                                .extend = switch (int_info.signedness) {
                                    .signed => .{ .sxtb = 0 },
                                    .unsigned => .{ .uxtb = 0 },
                                },
                            } })),
                            16 => try isel.emit(.subs(.wzr, unwrapped_ra.w(), .{ .extended_register = .{
                                .register = unwrapped_ra.w(),
                                .extend = switch (int_info.signedness) {
                                    .signed => .{ .sxth = 0 },
                                    .unsigned => .{ .uxth = 0 },
                                },
                            } })),
                            32 => try isel.emit(.subs(.xzr, unwrapped_ra.x(), .{ .extended_register = .{
                                .register = unwrapped_ra.w(),
                                .extend = switch (int_info.signedness) {
                                    .signed => .{ .sxtw = 0 },
                                    .unsigned => .{ .uxtw = 0 },
                                },
                            } })),
                        }
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        switch (int_info.signedness) {
                            .signed => {
                                try isel.emit(.eor(saturated_ra.w(), saturated_ra.w(), .{ .immediate = .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1 - 1),
                                } }));
                                try isel.emit(.sbfm(saturated_ra.w(), saturated_ra.w(), .{
                                    .N = .word,
                                    .immr = @intCast(bits - 1),
                                    .imms = @intCast(bits - 1 + 1 - 1),
                                }));
                                try isel.emit(.eor(saturated_ra.w(), lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                            },
                            .unsigned => switch (bits) {
                                else => unreachable,
                                2...31 => try isel.movImmediate(saturated_ra.w(), @as(u32, std.math.maxInt(u32)) >> @intCast(32 - bits)),
                                32 => {},
                            },
                        }
                        switch (bits) {
                            else => unreachable,
                            2...16 => try isel.emit(.madd(unwrapped_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w(), .wzr)),
                            17...32 => switch (int_info.signedness) {
                                .signed => try isel.emit(.smaddl(unwrapped_ra.x(), lhs_mat.ra.w(), rhs_mat.ra.w(), .xzr)),
                                .unsigned => try isel.emit(.umaddl(unwrapped_ra.x(), lhs_mat.ra.w(), rhs_mat.ra.w(), .xzr)),
                            },
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    33...64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const saturated_ra = switch (int_info.signedness) {
                            .signed => try isel.allocIntReg(),
                            .unsigned => switch (bits) {
                                else => unreachable,
                                33...63 => try isel.allocIntReg(),
                                64 => .zr,
                            },
                        };
                        defer if (saturated_ra != .zr) isel.freeReg(saturated_ra);
                        const unwrapped_lo64_ra = try isel.allocIntReg();
                        defer isel.freeReg(unwrapped_lo64_ra);
                        const unwrapped_hi64_ra = try isel.allocIntReg();
                        defer isel.freeReg(unwrapped_hi64_ra);
                        try isel.emit(switch (saturated_ra) {
                            else => .csel(res_ra.x(), unwrapped_lo64_ra.x(), saturated_ra.x(), .eq),
                            .zr => .csinv(res_ra.x(), unwrapped_lo64_ra.x(), saturated_ra.x(), .eq),
                        });
                        switch (int_info.signedness) {
                            .signed => switch (bits) {
                                else => unreachable,
                                32...63 => {
                                    const wrapped_lo64_ra = try isel.allocIntReg();
                                    defer isel.freeReg(wrapped_lo64_ra);
                                    try isel.emit(.ccmp(
                                        unwrapped_lo64_ra.x(),
                                        .{ .register = wrapped_lo64_ra.x() },
                                        .{ .n = false, .z = false, .c = false, .v = false },
                                        .eq,
                                    ));
                                    try isel.emit(.subs(.xzr, unwrapped_hi64_ra.x(), .{ .shifted_register = .{
                                        .register = unwrapped_lo64_ra.x(),
                                        .shift = .{ .asr = 63 },
                                    } }));
                                    try isel.emit(.sbfm(wrapped_lo64_ra.x(), unwrapped_lo64_ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1),
                                    }));
                                },
                                64 => try isel.emit(.subs(.xzr, unwrapped_hi64_ra.x(), .{ .shifted_register = .{
                                    .register = unwrapped_lo64_ra.x(),
                                    .shift = .{ .asr = @intCast(bits - 1) },
                                } })),
                            },
                            .unsigned => switch (bits) {
                                else => unreachable,
                                32...63 => {
                                    const overflow_ra = try isel.allocIntReg();
                                    defer isel.freeReg(overflow_ra);
                                    try isel.emit(.subs(.xzr, overflow_ra.x(), .{ .immediate = 0 }));
                                    try isel.emit(.orr(overflow_ra.x(), unwrapped_hi64_ra.x(), .{ .shifted_register = .{
                                        .register = unwrapped_lo64_ra.x(),
                                        .shift = .{ .lsr = @intCast(bits) },
                                    } }));
                                },
                                64 => try isel.emit(.subs(.xzr, unwrapped_hi64_ra.x(), .{ .immediate = 0 })),
                            },
                        }
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        switch (int_info.signedness) {
                            .signed => {
                                try isel.emit(.eor(saturated_ra.x(), saturated_ra.x(), .{ .immediate = .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1 - 1),
                                } }));
                                try isel.emit(.sbfm(saturated_ra.x(), saturated_ra.x(), .{
                                    .N = .doubleword,
                                    .immr = @intCast(bits - 1),
                                    .imms = @intCast(bits - 1 + 1 - 1),
                                }));
                                try isel.emit(.eor(saturated_ra.x(), lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }));
                                try isel.emit(.madd(unwrapped_lo64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                                try isel.emit(.smulh(unwrapped_hi64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()));
                            },
                            .unsigned => {
                                switch (bits) {
                                    else => unreachable,
                                    32...63 => try isel.movImmediate(saturated_ra.x(), @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits)),
                                    64 => {},
                                }
                                try isel.emit(.madd(unwrapped_lo64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                                try isel.emit(.umulh(unwrapped_hi64_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()));
                            },
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .div_float, .div_float_optimized => {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt)
                                continue :bits 32
                            else
                                .fdiv(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                            32 => .fdiv(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                            64 => .fdiv(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                        });
                        if (need_fcvt) {
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (bits) {
                                else => unreachable,
                                16 => "__divhf3",
                                32 => "__divsf3",
                                64 => "__divdf3",
                                80 => "__divxf3",
                                128 => "__divtf3",
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 2, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .div_trunc, .div_trunc_optimized, .div_floor, .div_floor_optimized, .div_exact, .div_exact_optimized => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isRuntimeFloat()) {
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    const int_info = ty.intInfo(zcu);
                    switch (int_info.bits) {
                        0 => unreachable,
                        1...64 => |bits| {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const lhs_mat = try lhs_vi.matReg(isel);
                            const rhs_mat = try rhs_vi.matReg(isel);
                            const div_ra = div_ra: switch (air_tag) {
                                else => unreachable,
                                .div_trunc, .div_exact => res_ra,
                                .div_floor => switch (int_info.signedness) {
                                    .signed => {
                                        const div_ra = try isel.allocIntReg();
                                        errdefer isel.freeReg(div_ra);
                                        const rem_ra = try isel.allocIntReg();
                                        defer isel.freeReg(rem_ra);
                                        switch (bits) {
                                            else => unreachable,
                                            1...32 => {
                                                try isel.emit(.csel(res_ra.w(), div_ra.w(), rem_ra.w(), .pl));
                                                try isel.emit(.sub(rem_ra.w(), div_ra.w(), .{ .immediate = 1 }));
                                                try isel.emit(.ccmp(
                                                    rem_ra.w(),
                                                    .{ .immediate = 0 },
                                                    .{ .n = false, .z = false, .c = false, .v = false },
                                                    .ne,
                                                ));
                                                try isel.emit(.eor(rem_ra.w(), rem_ra.w(), .{ .register = rhs_mat.ra.w() }));
                                                try isel.emit(.subs(.wzr, rem_ra.w(), .{ .immediate = 0 }));
                                                try isel.emit(.msub(rem_ra.w(), div_ra.w(), rhs_mat.ra.w(), lhs_mat.ra.w()));
                                            },
                                            33...64 => {
                                                try isel.emit(.csel(res_ra.x(), div_ra.x(), rem_ra.x(), .pl));
                                                try isel.emit(.sub(rem_ra.x(), div_ra.x(), .{ .immediate = 1 }));
                                                try isel.emit(.ccmp(
                                                    rem_ra.x(),
                                                    .{ .immediate = 0 },
                                                    .{ .n = false, .z = false, .c = false, .v = false },
                                                    .ne,
                                                ));
                                                try isel.emit(.eor(rem_ra.x(), rem_ra.x(), .{ .register = rhs_mat.ra.x() }));
                                                try isel.emit(.subs(.xzr, rem_ra.x(), .{ .immediate = 0 }));
                                                try isel.emit(.msub(rem_ra.x(), div_ra.x(), rhs_mat.ra.x(), lhs_mat.ra.x()));
                                            },
                                        }
                                        break :div_ra div_ra;
                                    },
                                    .unsigned => res_ra,
                                },
                            };
                            defer if (div_ra != res_ra) isel.freeReg(div_ra);
                            try isel.emit(switch (bits) {
                                else => unreachable,
                                1...32 => switch (int_info.signedness) {
                                    .signed => .sdiv(div_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                    .unsigned => .udiv(div_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                },
                                33...64 => switch (int_info.signedness) {
                                    .signed => .sdiv(div_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                    .unsigned => .udiv(div_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                },
                            });
                            try rhs_mat.finish(isel);
                            try lhs_mat.finish(isel);
                        },
                        65...128 => {
                            switch (air_tag) {
                                else => unreachable,
                                .div_trunc, .div_exact => {},
                                .div_floor => switch (int_info.signedness) {
                                    .signed => {
                                        try isel.wideBinary(res_vi.value, ty, "__divfloorei4", bin_op.lhs, bin_op.rhs);
                                        break :unused;
                                    },
                                    .unsigned => {},
                                },
                            }

                            try call.prepareReturn(isel);
                            var res_hi64_it = res_vi.value.field(ty, 8, 8);
                            const res_hi64_vi = try res_hi64_it.only(isel);
                            try call.returnLiveIn(isel, res_hi64_vi.?, .r1);
                            var res_lo64_it = res_vi.value.field(ty, 0, 8);
                            const res_lo64_vi = try res_lo64_it.only(isel);
                            try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            try call.finishReturn(isel);

                            try call.prepareCallee(isel);
                            try isel.global_relocs.append(gpa, .{
                                .name = switch (int_info.signedness) {
                                    .signed => "__divti3",
                                    .unsigned => "__udivti3",
                                },
                                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                            });
                            try isel.emit(.bl(0));
                            try call.finishCallee(isel);

                            try call.prepareParams(isel);
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            var rhs_hi64_it = rhs_vi.field(ty, 8, 8);
                            const rhs_hi64_vi = try rhs_hi64_it.only(isel);
                            try call.paramLiveOut(isel, rhs_hi64_vi.?, .r3);
                            var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                            const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                            try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                            var lhs_hi64_it = lhs_vi.field(ty, 8, 8);
                            const lhs_hi64_vi = try lhs_hi64_it.only(isel);
                            try call.paramLiveOut(isel, lhs_hi64_vi.?, .r1);
                            var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                            const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                            try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            try call.finishParams(isel);
                        },
                        129...wide_int_helper_max_bits => try isel.wideBinary(res_vi.value, ty, switch (air_tag) {
                            else => unreachable,
                            .div_trunc, .div_exact => "__divtruncei4",
                            .div_floor => "__divfloorei4",
                        }, bin_op.lhs, bin_op.rhs),
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    }
                } else switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt) continue :bits 32 else {
                                switch (air_tag) {
                                    else => unreachable,
                                    .div_trunc, .div_trunc_optimized => try isel.emit(.frintz(res_ra.h(), res_ra.h())),
                                    .div_floor, .div_floor_optimized => try isel.emit(.frintm(res_ra.h(), res_ra.h())),
                                    .div_exact, .div_exact_optimized => {},
                                }
                                try isel.emit(.fdiv(res_ra.h(), lhs_ra.h(), rhs_ra.h()));
                            },
                            32 => {
                                switch (air_tag) {
                                    else => unreachable,
                                    .div_trunc, .div_trunc_optimized => try isel.emit(.frintz(res_ra.s(), res_ra.s())),
                                    .div_floor, .div_floor_optimized => try isel.emit(.frintm(res_ra.s(), res_ra.s())),
                                    .div_exact, .div_exact_optimized => {},
                                }
                                try isel.emit(.fdiv(res_ra.s(), lhs_ra.s(), rhs_ra.s()));
                            },
                            64 => {
                                switch (air_tag) {
                                    else => unreachable,
                                    .div_trunc, .div_trunc_optimized => try isel.emit(.frintz(res_ra.d(), res_ra.d())),
                                    .div_floor, .div_floor_optimized => try isel.emit(.frintm(res_ra.d(), res_ra.d())),
                                    .div_exact, .div_exact_optimized => {},
                                }
                                try isel.emit(.fdiv(res_ra.d(), lhs_ra.d(), rhs_ra.d()));
                            },
                        }
                        if (need_fcvt) {
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        switch (air_tag) {
                            else => unreachable,
                            .div_trunc, .div_trunc_optimized => {
                                try call.softFloatReturn(isel, bits);
                                try isel.global_relocs.append(gpa, .{
                                    .name = switch (bits) {
                                        else => unreachable,
                                        16 => "__trunch",
                                        32 => "truncf",
                                        64 => "trunc",
                                        80 => "__truncx",
                                        128 => "truncf128",
                                    },
                                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                                });
                                try isel.emit(.bl(0));
                                try call.softFloatParams(isel, bits, 1, .r0);
                            },
                            .div_floor, .div_floor_optimized => {
                                try call.softFloatReturn(isel, bits);
                                try isel.global_relocs.append(gpa, .{
                                    .name = switch (bits) {
                                        else => unreachable,
                                        16 => "__floorh",
                                        32 => "floorf",
                                        64 => "floor",
                                        80 => "__floorx",
                                        128 => "floorf128",
                                    },
                                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                                });
                                try isel.emit(.bl(0));
                                try call.softFloatParams(isel, bits, 1, .r0);
                            },
                            .div_exact, .div_exact_optimized => {},
                        }
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (bits) {
                                else => unreachable,
                                16 => "__divhf3",
                                32 => "__divsf3",
                                64 => "__divdf3",
                                80 => "__divxf3",
                                128 => "__divtf3",
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 2, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .rem, .rem_optimized, .mod, .mod_optimized => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isRuntimeFloat()) {
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    const int_info = ty.intInfo(zcu);
                    if (int_info.bits > 64) {
                        if (int_info.bits > wide_int_helper_max_bits) return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) });
                        try isel.wideBinary(res_vi.value, ty, switch (air_tag) {
                            else => unreachable,
                            .rem => "__remei4",
                            .mod => "__floormodei4",
                        }, bin_op.lhs, bin_op.rhs);
                        break :unused;
                    }

                    const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                    const lhs_vi = try isel.use(bin_op.lhs);
                    const rhs_vi = try isel.use(bin_op.rhs);
                    const lhs_mat = try lhs_vi.matReg(isel);
                    const rhs_mat = try rhs_vi.matReg(isel);
                    const div_ra = try isel.allocIntReg();
                    defer isel.freeReg(div_ra);
                    const rem_ra = rem_ra: switch (air_tag) {
                        else => unreachable,
                        .rem => res_ra,
                        .mod => switch (int_info.signedness) {
                            .signed => {
                                const rem_ra = try isel.allocIntReg();
                                errdefer isel.freeReg(rem_ra);
                                switch (int_info.bits) {
                                    else => unreachable,
                                    1...32 => {
                                        try isel.emit(.csel(res_ra.w(), rem_ra.w(), div_ra.w(), .pl));
                                        try isel.emit(.add(div_ra.w(), rem_ra.w(), .{ .register = rhs_mat.ra.w() }));
                                        try isel.emit(.ccmp(
                                            div_ra.w(),
                                            .{ .immediate = 0 },
                                            .{ .n = false, .z = false, .c = false, .v = false },
                                            .ne,
                                        ));
                                        try isel.emit(.eor(div_ra.w(), rem_ra.w(), .{ .register = rhs_mat.ra.w() }));
                                        try isel.emit(.subs(.wzr, rem_ra.w(), .{ .immediate = 0 }));
                                    },
                                    33...64 => {
                                        try isel.emit(.csel(res_ra.x(), rem_ra.x(), div_ra.x(), .pl));
                                        try isel.emit(.add(div_ra.x(), rem_ra.x(), .{ .register = rhs_mat.ra.x() }));
                                        try isel.emit(.ccmp(
                                            div_ra.x(),
                                            .{ .immediate = 0 },
                                            .{ .n = false, .z = false, .c = false, .v = false },
                                            .ne,
                                        ));
                                        try isel.emit(.eor(div_ra.x(), rem_ra.x(), .{ .register = rhs_mat.ra.x() }));
                                        try isel.emit(.subs(.xzr, rem_ra.x(), .{ .immediate = 0 }));
                                    },
                                }
                                break :rem_ra rem_ra;
                            },
                            .unsigned => res_ra,
                        },
                    };
                    defer if (rem_ra != res_ra) isel.freeReg(rem_ra);
                    switch (int_info.bits) {
                        else => unreachable,
                        1...32 => {
                            try isel.emit(.msub(rem_ra.w(), div_ra.w(), rhs_mat.ra.w(), lhs_mat.ra.w()));
                            try isel.emit(switch (int_info.signedness) {
                                .signed => .sdiv(div_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                .unsigned => .udiv(div_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                            });
                        },
                        33...64 => {
                            try isel.emit(.msub(rem_ra.x(), div_ra.x(), rhs_mat.ra.x(), lhs_mat.ra.x()));
                            try isel.emit(switch (int_info.signedness) {
                                .signed => .sdiv(div_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                .unsigned => .udiv(div_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                            });
                        },
                    }
                    try rhs_mat.finish(isel);
                    try lhs_mat.finish(isel);
                } else {
                    const bits = ty.floatBits(isel.target);
                    switch (air_tag) {
                        else => unreachable,
                        .rem, .rem_optimized => {
                            if (!res_vi.value.isUsed(isel)) break :unused;
                            try call.prepareReturn(isel);
                            switch (bits) {
                                else => unreachable,
                                16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                                80 => {
                                    var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                    const res_hi16_vi = try res_hi16_it.only(isel);
                                    try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                    var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                    const res_lo64_vi = try res_lo64_it.only(isel);
                                    try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                                },
                            }
                            try call.finishReturn(isel);
                        },
                        .mod, .mod_optimized => switch (bits) {
                            else => unreachable,
                            16, 32, 64 => {
                                const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                                try call.prepareReturn(isel);
                                // The code below writes the result register before its last use of `rhs`
                                // and before values that live across the call come back.
                                const res_lock = isel.lockRegIfFree(res_ra);
                                defer res_lock.unlock(isel);
                                // Values that live across the call come back after what follows here, which
                                // uses registers of its own.
                                try call.finishReturn(isel);
                                const rem_ra: Register.Alias = .v0;
                                const temp1_ra: Register.Alias = .v1;
                                const temp2_ra: Register.Alias = switch (res_ra) {
                                    rem_ra, temp1_ra => .v2,
                                    else => res_ra,
                                };
                                const need_fcvt = switch (bits) {
                                    else => unreachable,
                                    16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                                    32, 64 => false,
                                };
                                if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                                try isel.emit(switch (res_ra) {
                                    rem_ra => .bif(res_ra.@"8b"(), temp2_ra.@"8b"(), temp1_ra.@"8b"()),
                                    temp1_ra => .bsl(res_ra.@"8b"(), rem_ra.@"8b"(), temp2_ra.@"8b"()),
                                    else => .bit(res_ra.@"8b"(), rem_ra.@"8b"(), temp1_ra.@"8b"()),
                                });
                                const rhs_vi = try isel.use(bin_op.rhs);
                                const rhs_mat = try rhs_vi.matReg(isel);
                                // Without `fullfp16` all of it is done in `f32`.
                                const rhs_ra: Register.Alias = if (!need_fcvt)
                                    rhs_mat.ra
                                else if (temp2_ra == Register.Alias.v3) .v2 else .v3;
                                const op_bits = if (need_fcvt) 32 else bits;
                                try isel.emit(switch (op_bits) {
                                    else => unreachable,
                                    16 => .fadd(temp2_ra.h(), rem_ra.h(), rhs_ra.h()),
                                    32 => .fadd(temp2_ra.s(), rem_ra.s(), rhs_ra.s()),
                                    64 => .fadd(temp2_ra.d(), rem_ra.d(), rhs_ra.d()),
                                });
                                try isel.emit(.orr(temp1_ra.@"8b"(), temp1_ra.@"8b"(), .{
                                    .register = temp2_ra.@"8b"(),
                                }));
                                try isel.emit(switch (op_bits) {
                                    else => unreachable,
                                    16 => .cmge(temp1_ra.@"4h"(), temp1_ra.@"4h"(), .zero),
                                    32 => .cmge(temp1_ra.@"2s"(), temp1_ra.@"2s"(), .zero),
                                    64 => .cmge(temp1_ra.d(), temp1_ra.d(), .zero),
                                });
                                try isel.emit(switch (op_bits) {
                                    else => unreachable,
                                    16 => .fcmeq(temp2_ra.h(), rem_ra.h(), .zero),
                                    32 => .fcmeq(temp2_ra.s(), rem_ra.s(), .zero),
                                    64 => .fcmeq(temp2_ra.d(), rem_ra.d(), .zero),
                                });
                                try isel.emit(.eor(temp1_ra.@"8b"(), rem_ra.@"8b"(), .{
                                    .register = rhs_ra.@"8b"(),
                                }));
                                if (need_fcvt) {
                                    try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                                    try isel.emit(.fcvt(rem_ra.s(), rem_ra.h()));
                                }
                                try rhs_mat.finish(isel);
                                try call.finishReturn(isel);
                            },
                            80, 128 => {
                                if (!res_vi.value.isUsed(isel)) break :unused;
                                try call.prepareReturn(isel);
                                switch (bits) {
                                    else => unreachable,
                                    16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                                    80 => {
                                        var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                        const res_hi16_vi = try res_hi16_it.only(isel);
                                        try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                        var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                        const res_lo64_vi = try res_lo64_it.only(isel);
                                        try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                                    },
                                }
                                try call.finishReturn(isel);
                                const skip_label = isel.instructions.items.len;
                                try call.softFloatReturn(isel, bits);
                                try isel.global_relocs.append(gpa, .{
                                    .name = switch (bits) {
                                        else => unreachable,
                                        16 => "__addhf3",
                                        32 => "__addsf3",
                                        64 => "__adddf3",
                                        80 => "__addxf3",
                                        128 => "__addtf3",
                                    },
                                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                                });
                                try isel.emit(.bl(0));
                                try call.softFloatParams(isel, bits, 2, .r0);
                                const rhs_vi = try isel.use(bin_op.rhs);
                                switch (bits) {
                                    else => unreachable,
                                    80 => {
                                        const lhs_lo64_ra: Register.Alias = .r0;
                                        const lhs_hi16_ra: Register.Alias = .r1;
                                        const rhs_lo64_ra: Register.Alias = .r2;
                                        const rhs_hi16_ra: Register.Alias = .r3;
                                        const temp_ra: Register.Alias = .r4;
                                        try isel.emit(.cbz(
                                            temp_ra.x(),
                                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                        ));
                                        try isel.emit(.orr(temp_ra.x(), lhs_lo64_ra.x(), .{ .shifted_register = .{
                                            .register = lhs_hi16_ra.x(),
                                            .shift = .{ .lsl = 64 - 15 },
                                        } }));
                                        try isel.emit(.tbz(
                                            temp_ra.w(),
                                            15,
                                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                        ));
                                        try isel.emit(.eor(temp_ra.w(), lhs_hi16_ra.w(), .{
                                            .register = rhs_hi16_ra.w(),
                                        }));
                                        // Executes first: the code above reads the divisor.
                                        var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                        const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                        try call.paramLiveOut(isel, rhs_hi16_vi.?, rhs_hi16_ra);
                                        var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                        const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                        try call.paramLiveOut(isel, rhs_lo64_vi.?, rhs_lo64_ra);
                                    },
                                    128 => {
                                        const lhs_ra: Register.Alias = .v0;
                                        const rhs_ra: Register.Alias = .v1;
                                        const temp1_ra: Register.Alias = .r0;
                                        const temp2_ra: Register.Alias = .r1;
                                        // The divisor is added when the remainder is not zero and has the
                                        // other sign:
                                        //   fmov temp1, rem.d[1] ; fmov temp2, rhs.d[1] ; eor temp2, temp1, temp2
                                        //   tbz temp2, #63, skip ; fmov temp2, rem.d[0]
                                        //   orr temp1, temp2, temp1, lsl #1 ; cbz temp1, skip
                                        try isel.emit(.cbz(
                                            temp1_ra.x(),
                                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                        ));
                                        try isel.emit(.orr(temp1_ra.x(), temp2_ra.x(), .{ .shifted_register = .{
                                            .register = temp1_ra.x(),
                                            .shift = .{ .lsl = 1 },
                                        } }));
                                        try isel.emit(.fmov(temp2_ra.x(), .{ .register = lhs_ra.d() }));
                                        try isel.emit(.tbz(
                                            temp2_ra.x(),
                                            63,
                                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                        ));
                                        try isel.emit(.eor(temp2_ra.x(), temp1_ra.x(), .{
                                            .register = temp2_ra.x(),
                                        }));
                                        try isel.emit(.fmov(temp2_ra.x(), .{
                                            .register = rhs_ra.@"d[]"(1),
                                        }));
                                        try isel.emit(.fmov(temp1_ra.x(), .{
                                            .register = lhs_ra.@"d[]"(1),
                                        }));
                                        // Executes first: the code above reads the divisor.
                                        try call.paramLiveOut(isel, rhs_vi, rhs_ra);
                                    },
                                }
                                try call.finishReturn(isel);
                            },
                        },
                    }

                    try call.prepareCallee(isel);
                    try call.softFloatReturn(isel, bits);
                    try isel.global_relocs.append(gpa, .{
                        .name = switch (bits) {
                            else => unreachable,
                            16 => "__fmodh",
                            32 => "fmodf",
                            64 => "fmod",
                            80 => "__fmodx",
                            128 => "fmodf128",
                        },
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    });
                    try isel.emit(.bl(0));
                    try call.softFloatParams(isel, bits, 2, .r0);
                    try call.finishCallee(isel);

                    try call.prepareParams(isel);
                    const lhs_vi = try isel.use(bin_op.lhs);
                    const rhs_vi = try isel.use(bin_op.rhs);
                    switch (bits) {
                        else => unreachable,
                        16, 32, 64, 128 => {
                            try call.paramLiveOut(isel, rhs_vi, .v1);
                            try call.paramLiveOut(isel, lhs_vi, .v0);
                        },
                        80 => {
                            var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                            const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                            try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                            var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                            const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                            try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                            var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                            const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                            try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                            var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                            const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                            try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                        },
                    }
                    try call.finishParams(isel);
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ptr_add, .ptr_sub => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);
                const res_ra = try res_vi.value.defReg(isel) orelse break :unused;

                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                const elem_size = ty_pl.ty.childType(zcu).abiSize(zcu);

                const base_vi = try isel.use(bin_op.lhs);
                var base_part_it = base_vi.field(ty_pl.ty, 0, 8);
                const base_part_vi = try base_part_it.only(isel);
                const base_part_mat = try base_part_vi.?.matReg(isel);
                const index_vi = try isel.use(bin_op.rhs);
                try isel.elemPtr(res_ra, base_part_mat.ra, switch (air_tag) {
                    else => unreachable,
                    .ptr_add => .add,
                    .ptr_sub => .sub,
                }, elem_size, index_vi);
                try base_part_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .max, .min => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isRuntimeFloat()) {
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    const int_info = ty.intInfo(zcu);
                    if (try isel.wideIntBits(air_tag, ty)) |_| {
                        try isel.wideBinary(res_vi.value, ty, switch (air_tag) {
                            else => unreachable,
                            .max => "__maxei4",
                            .min => "__minei4",
                        }, bin_op.lhs, bin_op.rhs);
                        break :unused;
                    }
                    const cond: codegen.aarch64.encoding.ConditionCode = switch (air_tag) {
                        else => unreachable,
                        .max => switch (int_info.signedness) {
                            .signed => .ge,
                            .unsigned => .hs,
                        },
                        .min => switch (int_info.signedness) {
                            .signed => .lt,
                            .unsigned => .lo,
                        },
                    };
                    if (int_info.bits > 64) {
                        // Compare the two limbs like `cmp` (subs low, sbcs high: the flags of the 128-bit
                        // difference), then select each limb of the same operand:
                        //   subs xzr, lhs_lo, rhs_lo ; sbcs xzr, lhs_hi, rhs_hi
                        //   csel res_lo, lhs_lo, rhs_lo, cond ; csel res_hi, lhs_hi, rhs_hi, cond
                        // Emitted backward, each result limb is defined right before its `csel` is emitted
                        // (as `addOrSubtract` does), so a temporary register that `defReg` hands out for one
                        // limb is not reused for the other. The high operand limbs stay materialized until
                        // the compare, so `res_lo` cannot take their registers before `csel res_hi` reads
                        // them.
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        var res_hi_it = res_vi.value.field(ty, 8, 8);
                        const res_hi_ra = try (try res_hi_it.only(isel)).?.defReg(isel);
                        var lhs_hi_it = lhs_vi.field(ty, 8, 8);
                        const lhs_hi_mat = try (try lhs_hi_it.only(isel)).?.matReg(isel);
                        var rhs_hi_it = rhs_vi.field(ty, 8, 8);
                        const rhs_hi_mat = try (try rhs_hi_it.only(isel)).?.matReg(isel);
                        if (res_hi_ra) |ra| try isel.emit(.csel(ra.x(), lhs_hi_mat.ra.x(), rhs_hi_mat.ra.x(), cond));
                        var res_lo_it = res_vi.value.field(ty, 0, 8);
                        const res_lo_ra = try (try res_lo_it.only(isel)).?.defReg(isel);
                        var lhs_lo_it = lhs_vi.field(ty, 0, 8);
                        const lhs_lo_mat = try (try lhs_lo_it.only(isel)).?.matReg(isel);
                        var rhs_lo_it = rhs_vi.field(ty, 0, 8);
                        const rhs_lo_mat = try (try rhs_lo_it.only(isel)).?.matReg(isel);
                        if (res_lo_ra) |ra| try isel.emit(.csel(ra.x(), lhs_lo_mat.ra.x(), rhs_lo_mat.ra.x(), cond));
                        try isel.emit(.sbcs(.xzr, lhs_hi_mat.ra.x(), rhs_hi_mat.ra.x()));
                        try isel.emit(.subs(.xzr, lhs_lo_mat.ra.x(), .{ .register = rhs_lo_mat.ra.x() }));
                        try rhs_lo_mat.finish(isel);
                        try lhs_lo_mat.finish(isel);
                        try rhs_hi_mat.finish(isel);
                        try lhs_hi_mat.finish(isel);
                        break :unused;
                    }

                    const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                    const lhs_vi = try isel.use(bin_op.lhs);
                    const rhs_vi = try isel.use(bin_op.rhs);
                    const lhs_mat = try lhs_vi.matReg(isel);
                    const rhs_mat = try rhs_vi.matReg(isel);
                    switch (int_info.bits) {
                        else => unreachable,
                        1...32 => {
                            try isel.emit(.csel(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w(), cond));
                            try isel.emit(.subs(.wzr, lhs_mat.ra.w(), .{ .register = rhs_mat.ra.w() }));
                        },
                        33...64 => {
                            try isel.emit(.csel(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), cond));
                            try isel.emit(.subs(.xzr, lhs_mat.ra.x(), .{ .register = rhs_mat.ra.x() }));
                        },
                    }
                    try rhs_mat.finish(isel);
                    try lhs_mat.finish(isel);
                } else switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt) continue :bits 32 else switch (air_tag) {
                                else => unreachable,
                                .max => .fmaxnm(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                                .min => .fminnm(res_ra.h(), lhs_ra.h(), rhs_ra.h()),
                            },
                            32 => switch (air_tag) {
                                else => unreachable,
                                .max => .fmaxnm(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                                .min => .fminnm(res_ra.s(), lhs_ra.s(), rhs_ra.s()),
                            },
                            64 => switch (air_tag) {
                                else => unreachable,
                                .max => .fmaxnm(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                                .min => .fminnm(res_ra.d(), lhs_ra.d(), rhs_ra.d()),
                            },
                        });
                        if (need_fcvt) {
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (air_tag) {
                                else => unreachable,
                                .max => switch (bits) {
                                    else => unreachable,
                                    16 => "__fmaxh",
                                    32 => "fmaxf",
                                    64 => "fmax",
                                    80 => "__fmaxx",
                                    128 => "fmaxf128",
                                },
                                .min => switch (bits) {
                                    else => unreachable,
                                    16 => "__fminh",
                                    32 => "fminf",
                                    64 => "fmin",
                                    80 => "__fminx",
                                    128 => "fminf128",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 2, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .add_with_overflow, .sub_with_overflow => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideOverflow(res_vi.value, air_tag, ty_pl.ty, ty, bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                const lhs_vi = try isel.use(bin_op.lhs);
                const rhs_vi = try isel.use(bin_op.rhs);
                const ty_size = lhs_vi.size(isel);
                var overflow_it = res_vi.value.field(ty_pl.ty, ty_size, 1);
                const overflow_vi = try overflow_it.only(isel);
                var wrapped_it = res_vi.value.field(ty_pl.ty, 0, ty_size);
                const wrapped_vi = try wrapped_it.only(isel);
                try wrapped_vi.?.addOrSubtract(isel, ty, lhs_vi, switch (air_tag) {
                    else => unreachable,
                    .add_with_overflow => .add,
                    .sub_with_overflow => .sub,
                }, rhs_vi, .{
                    .overflow = if (try overflow_vi.?.defReg(isel)) |overflow_ra| .{ .ra = overflow_ra } else .wrap,
                });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .mul_with_overflow => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                const signed = int_info.signedness == .signed;
                const ty_size = ty.abiSize(zcu);
                var overflow_it = res_vi.value.field(ty_pl.ty, ty_size, 1);
                const overflow_vi = try overflow_it.only(isel);
                var wrapped_it = res_vi.value.field(ty_pl.ty, 0, ty_size);
                const wrapped_vi = try wrapped_it.only(isel);
                switch (int_info.bits) {
                    0 => unreachable,
                    // Every result is written after all operands are read and the result registers stay
                    // locked, so no result or temporary register aliases an operand register.
                    1...64 => |bits| {
                        const wrapped_ra = try wrapped_vi.?.defReg(isel);
                        const wrapped_lock: RegLock = if (wrapped_ra) |ra| isel.lockReg(ra) else .empty;
                        defer wrapped_lock.unlock(isel);
                        const overflow_ra = try overflow_vi.?.defReg(isel);
                        const overflow_lock: RegLock = if (overflow_ra) |ra| isel.lockReg(ra) else .empty;
                        defer overflow_lock.unlock(isel);
                        if (wrapped_ra == null and overflow_ra == null) break :unused;
                        switch (bits) {
                            else => unreachable,
                            1...32 => {
                                // The operands are extended to 32 bits, so the 64-bit product is exact.
                                const prod_ra = try isel.allocIntReg();
                                defer isel.freeReg(prod_ra);
                                const ext_ra: Register.Alias = if (overflow_ra != null) try isel.allocIntReg() else .zr;
                                defer if (ext_ra != .zr) isel.freeReg(ext_ra);
                                if (overflow_ra) |ra| {
                                    // Overflow iff the product differs from its extension from `bits`.
                                    try isel.emit(.csinc(ra.w(), .wzr, .wzr, .eq));
                                    switch (int_info.signedness) {
                                        .signed => {
                                            try isel.emit(.subs(.xzr, prod_ra.x(), .{ .register = ext_ra.x() }));
                                            try isel.emit(.sbfm(ext_ra.x(), prod_ra.x(), .{
                                                .N = .doubleword,
                                                .immr = 0,
                                                .imms = @intCast(bits - 1),
                                            }));
                                        },
                                        .unsigned => {
                                            try isel.emit(.subs(.xzr, ext_ra.x(), .{ .immediate = 0 }));
                                            try isel.emit(.ubfm(ext_ra.x(), prod_ra.x(), .{
                                                .N = .doubleword,
                                                .immr = @intCast(bits),
                                                .imms = 63,
                                            }));
                                        },
                                    }
                                }
                                if (wrapped_ra) |ra| try isel.emit(switch (bits) {
                                    else => switch (int_info.signedness) {
                                        .signed => .sbfm(ra.w(), prod_ra.w(), .{
                                            .N = .word,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                        .unsigned => .ubfm(ra.w(), prod_ra.w(), .{
                                            .N = .word,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                    },
                                    32 => .orr(ra.w(), .wzr, .{ .register = prod_ra.w() }),
                                });
                                const lhs_vi = try isel.use(bin_op.lhs);
                                const rhs_vi = try isel.use(bin_op.rhs);
                                const lhs_mat = try lhs_vi.matReg(isel);
                                const rhs_mat = try rhs_vi.matReg(isel);
                                try isel.emit(switch (int_info.signedness) {
                                    .signed => .smaddl(prod_ra.x(), lhs_mat.ra.w(), rhs_mat.ra.w(), .xzr),
                                    .unsigned => .umaddl(prod_ra.x(), lhs_mat.ra.w(), rhs_mat.ra.w(), .xzr),
                                });
                                try rhs_mat.finish(isel);
                                try lhs_mat.finish(isel);
                            },
                            33...64 => {
                                // `lo` is the low half of the 128-bit product, `hi` the high half.
                                const lo_ra = try isel.allocIntReg();
                                defer isel.freeReg(lo_ra);
                                const hi_ra: Register.Alias = if (overflow_ra != null) try isel.allocIntReg() else .zr;
                                defer if (hi_ra != .zr) isel.freeReg(hi_ra);
                                // The sign extension of the low `bits` bits of `lo` (signed, below 64 bits).
                                const ext_ra: Register.Alias = if (signed and bits < 64 and (overflow_ra != null or wrapped_ra != null))
                                    try isel.allocIntReg()
                                else
                                    .zr;
                                defer if (ext_ra != .zr) isel.freeReg(ext_ra);
                                if (overflow_ra) |ra| {
                                    try isel.emit(.csinc(ra.w(), .wzr, .wzr, .eq));
                                    switch (int_info.signedness) {
                                        .signed => {
                                            // The product fits iff `hi` is the sign of `lo` and, below 64 bits,
                                            // `lo` equals its own extension from `bits`.
                                            if (bits < 64) try isel.emit(.ccmp(
                                                lo_ra.x(),
                                                .{ .register = ext_ra.x() },
                                                .{ .n = false, .z = false, .c = false, .v = false },
                                                .eq,
                                            ));
                                            try isel.emit(.subs(.xzr, hi_ra.x(), .{ .shifted_register = .{
                                                .register = lo_ra.x(),
                                                .shift = .{ .asr = 63 },
                                            } }));
                                        },
                                        .unsigned => {
                                            try isel.emit(.subs(.xzr, hi_ra.x(), .{ .immediate = 0 }));
                                            if (bits < 64) try isel.emit(.orr(hi_ra.x(), hi_ra.x(), .{ .shifted_register = .{
                                                .register = lo_ra.x(),
                                                .shift = .{ .lsr = @intCast(bits) },
                                            } }));
                                        },
                                    }
                                }
                                // Emission is in reverse execution order: the wrapped value is read from `ext`
                                // (or `lo`), so it is emitted before `ext` is computed.
                                if (wrapped_ra) |ra| try isel.emit(switch (bits) {
                                    else => switch (int_info.signedness) {
                                        .signed => .orr(ra.x(), .xzr, .{ .register = ext_ra.x() }),
                                        .unsigned => .ubfm(ra.x(), lo_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = 0,
                                            .imms = @intCast(bits - 1),
                                        }),
                                    },
                                    64 => .orr(ra.x(), .xzr, .{ .register = lo_ra.x() }),
                                });
                                if (ext_ra != .zr) try isel.emit(.sbfm(ext_ra.x(), lo_ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1),
                                }));
                                const lhs_vi = try isel.use(bin_op.lhs);
                                const rhs_vi = try isel.use(bin_op.rhs);
                                const lhs_mat = try lhs_vi.matReg(isel);
                                const rhs_mat = try rhs_vi.matReg(isel);
                                if (overflow_ra != null) try isel.emit(switch (int_info.signedness) {
                                    .signed => .smulh(hi_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                    .unsigned => .umulh(hi_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                });
                                try isel.emit(.madd(lo_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x(), .xzr));
                                try rhs_mat.finish(isel);
                                try lhs_mat.finish(isel);
                            },
                        }
                    },
                    // The product is formed by compiler_rt on the operands extended to 128 bits: it returns
                    // the low 128 bits wrapped to `bits` and extended, and writes the overflow flag (0 or 1)
                    // through the pointer in x5.
                    65...128 => |bits| {
                        const flag_offset = InternPool.Alignment.@"4".forward(isel.stack_size);
                        isel.stack_size = @intCast(flag_offset + 4);
                        const overflow_ra = try overflow_vi.?.defReg(isel);
                        if (overflow_ra) |ra| try isel.loadReg(ra, 4, .unsigned, .sp, flag_offset);

                        try call.prepareReturn(isel);
                        var res_hi64_it = wrapped_vi.?.field(ty, 8, 8);
                        const res_hi64_vi = try res_hi64_it.only(isel);
                        try call.returnLiveIn(isel, res_hi64_vi.?, .r1);
                        var res_lo64_it = wrapped_vi.?.field(ty, 0, 8);
                        const res_lo64_vi = try res_lo64_it.only(isel);
                        try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (int_info.signedness) {
                                .signed => "__mulobi128",
                                .unsigned => "__umulobi128",
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        try call.paramReg(isel, .sp, flag_offset, .r5);
                        try isel.movImmediate(.x4, bits);
                        var rhs_hi64_it = rhs_vi.field(ty, 8, 8);
                        const rhs_hi64_vi = try rhs_hi64_it.only(isel);
                        try call.paramLiveOut(isel, rhs_hi64_vi.?, .r3);
                        var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                        const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                        try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                        var lhs_hi64_it = lhs_vi.field(ty, 8, 8);
                        const lhs_hi64_vi = try lhs_hi64_it.only(isel);
                        try call.paramLiveOut(isel, lhs_hi64_vi.?, .r1);
                        var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                        const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                        try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                        try call.finishParams(isel);
                    },
                    129...wide_int_helper_max_bits => try isel.wideOverflow(res_vi.value, air_tag, ty_pl.ty, ty, bin_op.lhs, bin_op.rhs),
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .alloc, .ret_ptr => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |ptr_vi| unused: {
                defer ptr_vi.value.deref(isel);
                switch (air_tag) {
                    else => unreachable,
                    .alloc => {},
                    .ret_ptr => if (isel.live_values.get(Block.main)) |ret_vi| switch (ret_vi.parent(isel)) {
                        .unallocated, .stack_slot => {},
                        .value, .constant => unreachable,
                        .address => break :unused,
                    },
                }
                const ptr_ra = try ptr_vi.value.defReg(isel) orelse break :unused;

                const ty = air.data(air.inst_index).ty;
                const slot_size = ty.childType(zcu).abiSize(zcu);
                const slot_align = ty.ptrAlignment(zcu);
                const slot_offset = slot_align.forward(isel.stack_size);
                isel.stack_size = @intCast(slot_offset + slot_size);
                if (isel.wants_marks) try isel.alloc_offsets.put(gpa, air.inst_index, @intCast(slot_offset));
                try isel.addOffset(.add, ptr_ra, .sp, slot_offset);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .inferred_alloc, .inferred_alloc_comptime => unreachable,
        .assembly => {
            const ty_pl = air.data(air.inst_index).ty_pl;
            const unwrapped_asm = isel.air.unwrapAsm(air.inst_index);
            const inputs = unwrapped_asm.inputs;
            // Assembly that changes the register of the error return trace gets it back from memory.
            const trace_slot: ?u24 = if (isel.hasTraces() and isel.asmChanges(unwrapped_asm.clobbers, trace_ra)) slot: {
                const offset = std.mem.alignForward(u24, isel.stack_size, 8);
                isel.stack_size = offset + 8;
                try isel.loadReg(trace_ra, 8, .unsigned, .sp, offset);
                break :slot offset;
            } else null;

            var as: codegen.aarch64.Assemble = .{
                .source = undefined,
                .operands = .empty,
            };
            defer {
                // Free heap-owned `.symbol` operand names (duplicated for the
                // `"S"` constraint) before releasing the map's own storage.
                var op_it = as.operands.valueIterator();
                while (op_it.next()) |op| switch (op.*) {
                    .symbol => |s| gpa.free(s),
                    else => {},
                };
                as.operands.deinit(gpa);
            }

            // The symbols among the operands that are not extern, by the address of their name in `as`:
            // a declaration of this program is linked by itself, since its name may not be exported.
            var symbol_navs: std.AutoHashMapUnmanaged([*]const u8, InternPool.Nav.Index) = .empty;
            defer symbol_navs.deinit(gpa);

            var pointer_outputs: [16]struct { ptr: Air.Inst.Ref, ra: Register.Alias, size: u64 } = undefined;
            var pointer_outputs_len: usize = 0;
            // Every output register stays reserved until the asm is emitted: the asm writes it, so no
            // value that lives across the asm may be given it while the inputs and clobbers are placed.
            var reserved_outputs: [32]Register.Alias = undefined;
            var reserved_outputs_len: usize = 0;
            // The register of every output in source order, for the inputs that name an output by its
            // number (`"0"`), and whether an input already does.
            const output_ras = try gpa.alloc(Register.Alias, unwrapped_asm.outputs.len);
            defer gpa.free(output_ras);
            const output_tied = try gpa.alloc(bool, unwrapped_asm.outputs.len);
            defer gpa.free(output_tied);
            @memset(output_tied, false);
            var output_index: usize = 0;
            var it = unwrapped_asm.iterateOutputs();
            while (it.next()) |output| : (output_index += 1) {
                const constraint = output.constraint;
                const name = output.name;

                switch (output.operand) {
                    // An output bound to a variable (`[x] "={x0}" (x)` or `"=r" (x)`): the asm
                    // leaves the value in a register, which is stored through the variable's
                    // pointer below, once every output register is reserved.
                    else => |output_ptr| {
                        const output_ra: Register.Alias = if (std.mem.startsWith(u8, constraint, "={") and
                            std.mem.endsWith(u8, constraint, "}"))
                            (Register.parse(constraint["={".len .. constraint.len - "}".len]) orelse
                                return isel.fail("invalid constraint: '{s}'", .{constraint})).alias
                        else if (std.mem.eql(u8, constraint, "=r"))
                            try isel.allocIntReg()
                        else
                            return isel.fail("invalid constraint: '{s}'", .{constraint});
                        if (output_ra.isVector()) return isel.fail("invalid constraint: '{s}'", .{constraint});
                        output_ras[output_index] = output_ra;
                        const live_vi = isel.live_registers.getPtr(output_ra);
                        switch (live_vi.*) {
                            _ => {
                                if (!try isel.fill(output_ra))
                                    return isel.fail("unable to clobber: '{s}'", .{constraint});
                                assert(live_vi.* == .free);
                                live_vi.* = .allocating;
                            },
                            .allocating => {},
                            .free => live_vi.* = .allocating,
                        }
                        const output_ty = isel.air.typeOf(output_ptr, ip).childType(zcu);
                        const output_size = output_ty.abiSize(zcu);
                        if (output_size == 0 or output_size > 8)
                            return isel.fail("too big output type: '{f}'", .{isel.fmtType(output_ty)});
                        if (pointer_outputs_len == pointer_outputs.len)
                            return isel.fail("too many variable outputs in one asm block", .{});
                        pointer_outputs[pointer_outputs_len] = .{ .ptr = output_ptr, .ra = output_ra, .size = output_size };
                        pointer_outputs_len += 1;
                        if (!std.mem.eql(u8, name, "_")) {
                            const operand_gop = try as.operands.getOrPut(gpa, name);
                            if (operand_gop.found_existing) return isel.fail("duplicate output name: '{s}'", .{name});
                            operand_gop.value_ptr.* = .{ .register = switch (output_size) {
                                0 => unreachable,
                                1...4 => output_ra.w(),
                                else => output_ra.x(),
                            } };
                        }
                    },
                    .none => if (std.mem.startsWith(u8, constraint, "={") and std.mem.endsWith(u8, constraint, "}")) {
                        const output_reg = Register.parse(constraint["={".len .. constraint.len - "}".len]) orelse
                            return isel.fail("invalid constraint: '{s}'", .{constraint});
                        const output_ra = output_reg.alias;
                        output_ras[output_index] = output_ra;
                        if (isel.live_values.fetchRemove(air.inst_index)) |output_vi| {
                            defer output_vi.value.deref(isel);
                            try output_vi.value.defLiveIn(isel, output_reg.alias, comptime &.initFill(.free));
                            isel.freeReg(output_ra);
                        }
                        try isel.reserveAsmOutput(output_ra, &reserved_outputs, &reserved_outputs_len);
                        if (!std.mem.eql(u8, name, "_")) {
                            const operand_gop = try as.operands.getOrPut(gpa, name);
                            if (operand_gop.found_existing) return isel.fail("duplicate output name: '{s}'", .{name});
                            operand_gop.value_ptr.* = .{ .register = switch (ty_pl.ty.abiSize(zcu)) {
                                0 => unreachable,
                                1...4 => output_ra.w(),
                                5...8 => output_ra.x(),
                                else => return isel.fail("too big output type: '{f}'", .{isel.fmtType(ty_pl.ty)}),
                            } };
                        }
                    } else if (std.mem.eql(u8, constraint, "=r")) {
                        const output_ra = if (isel.live_values.fetchRemove(air.inst_index)) |output_vi| output_ra: {
                            defer output_vi.value.deref(isel);
                            break :output_ra try output_vi.value.defReg(isel) orelse try isel.allocIntReg();
                        } else try isel.allocIntReg();
                        output_ras[output_index] = output_ra;
                        if (isel.live_registers.get(output_ra) == .allocating) isel.freeReg(output_ra);
                        try isel.reserveAsmOutput(output_ra, &reserved_outputs, &reserved_outputs_len);
                        if (!std.mem.eql(u8, name, "_")) {
                            const operand_gop = try as.operands.getOrPut(gpa, name);
                            if (operand_gop.found_existing) return isel.fail("duplicate output name: '{s}'", .{name});
                            operand_gop.value_ptr.* = .{ .register = switch (ty_pl.ty.abiSize(zcu)) {
                                0 => unreachable,
                                1...4 => output_ra.w(),
                                5...8 => output_ra.x(),
                                else => return isel.fail("too big output type: '{f}'", .{isel.fmtType(ty_pl.ty)}),
                            } };
                        }
                    } else return isel.fail("invalid constraint: '{s}'", .{constraint}),
                }
            }

            // Store variable outputs: Select emits backward, so these stores (and the
            // pointers they need, which cannot take an output register while all of
            // them are reserved) run after the asm. Then the output registers are free
            // again before the asm, where it defines them.
            for (pointer_outputs[0..pointer_outputs_len]) |pointer_output| {
                const ptr_mat = try (try isel.use(pointer_output.ptr)).matReg(isel);
                try isel.storeReg(pointer_output.ra, pointer_output.size, ptr_mat.ra, 0);
                try ptr_mat.finish(isel);
            }
            for (pointer_outputs[0..pointer_outputs_len]) |pointer_output| {
                if (reserved_outputs_len == reserved_outputs.len) return isel.fail("too many asm outputs", .{});
                reserved_outputs[reserved_outputs_len] = pointer_output.ra;
                reserved_outputs_len += 1;
            }

            const input_mats = try gpa.alloc(Value.Materialize, inputs.len);
            var index: u32 = 0;
            defer gpa.free(input_mats);
            it = unwrapped_asm.iterateInputs();
            while (it.next()) |input| : (index += 1) {
                const constraint = input.constraint;
                const name = input.name;

                if (std.mem.startsWith(u8, constraint, "{") and std.mem.endsWith(u8, constraint, "}")) {
                    const input_reg = Register.parse(constraint["{".len .. constraint.len - "}".len]) orelse
                        return isel.fail("invalid constraint: '{s}'", .{constraint});
                    input_mats[index] = .{ .vi = try isel.use(input.operand), .ra = input_reg.alias };
                    if (!std.mem.eql(u8, name, "_")) {
                        const operand_gop = try as.operands.getOrPut(gpa, name);
                        if (operand_gop.found_existing) return isel.fail("duplicate input name: '{s}'", .{name});
                        const input_ty = isel.air.typeOf(input.operand, ip);
                        operand_gop.value_ptr.* = .{ .register = switch (input_ty.abiSize(zcu)) {
                            0 => unreachable,
                            1...4 => input_reg.alias.w(),
                            5...8 => input_reg.alias.x(),
                            else => return isel.fail("too big input type: '{f}'", .{
                                isel.fmtType(isel.air.typeOf(input.operand, ip)),
                            }),
                        } };
                    }
                } else if (tiedOutput(constraint)) |tied_index| {
                    // The input starts out in the register of the output with this number, which stays
                    // reserved until the input is moved into it.
                    if (tied_index >= output_ras.len)
                        return isel.fail("constraint out of bounds: '{s}'", .{constraint});
                    if (output_tied[tied_index])
                        return isel.fail("two asm inputs share the register of output '{s}'", .{constraint});
                    output_tied[tied_index] = true;
                    const input_ra = output_ras[tied_index];
                    const input_vi = try isel.use(input.operand);
                    const input_size = input_vi.size(isel);
                    if (input_size == 0 or input_size > 8 or input_ra.isVector())
                        return isel.fail("invalid input type for constraint '{s}': '{f}'", .{
                            constraint, isel.fmtType(isel.air.typeOf(input.operand, ip)),
                        });
                    input_mats[index] = .{ .vi = input_vi, .ra = input_ra };
                    if (!std.mem.eql(u8, name, "_")) {
                        const operand_gop = try as.operands.getOrPut(gpa, name);
                        if (operand_gop.found_existing) return isel.fail("duplicate input name: '{s}'", .{name});
                        operand_gop.value_ptr.* = .{ .register = if (input_size > 4) input_ra.x() else input_ra.w() };
                    }
                } else if (std.mem.eql(u8, constraint, "S") or
                    (std.mem.eql(u8, constraint, "X") and isel.asmSymbolNav(input.operand) != null))
                {
                    // "S" is an absolute symbolic-address constraint: the operand
                    // is the compile-time address of a symbol (e.g. `&func`).
                    // Register it as a symbolic operand so `%[name]` substitutes
                    // the bare symbol name into the instruction text — e.g.
                    // `bl %[main]` -> `bl <name>` (a relocated branch) and
                    // `adrp x0, %[main]` -> `adrp x0, <name>` (a page relocation).
                    // The referenced value must be a comptime-known pointer to a
                    // nav; otherwise there is no symbol to name.
                    // "X" takes any operand, so also a symbol.
                    const nav = isel.asmSymbolNav(input.operand) orelse
                        return isel.fail("'S' asm operand is not the address of a symbol", .{});
                    const sym_name: []const u8 = try gpa.dupe(u8, ip.getNav(nav).name.toSlice(ip));
                    // No register is materialized for a symbolic operand; the
                    // finalize pass skips "S", so this slot is never read.
                    input_mats[index] = undefined;
                    if (!std.mem.eql(u8, name, "_")) {
                        const operand_gop = try as.operands.getOrPut(gpa, name);
                        if (operand_gop.found_existing) return isel.fail("duplicate input name: '{s}'", .{name});
                        operand_gop.value_ptr.* = .{ .symbol = sym_name };
                        // An extern symbol is known by its name only.
                        if (ip.getNav(nav).getExtern(ip) == null)
                            try symbol_navs.put(gpa, sym_name.ptr, nav);
                    } else gpa.free(sym_name);
                } else if (std.mem.eql(u8, constraint, "i")) {
                    const val_ip = input.operand.toInternedAllowNone() orelse
                        return isel.fail("'i' asm operand is not comptime-known", .{});
                    const input_ty = isel.air.typeOf(input.operand, ip);
                    if (!input_ty.isAbiInt(zcu) or input_ty.intInfo(zcu).bits > 64)
                        return isel.fail("invalid input type for constraint 'i': '{f}'", .{isel.fmtType(input_ty)});
                    const val: Constant = .fromInterned(val_ip);
                    input_mats[index] = undefined;
                    if (!std.mem.eql(u8, name, "_")) {
                        const operand_gop = try as.operands.getOrPut(gpa, name);
                        if (operand_gop.found_existing) return isel.fail("duplicate input name: '{s}'", .{name});
                        operand_gop.value_ptr.* = .{ .immediate = switch (input_ty.intInfo(zcu).signedness) {
                            .signed => val.toSignedInt(zcu),
                            .unsigned => val.toUnsignedInt(zcu),
                        } };
                    }
                } else if (std.mem.eql(u8, constraint, "r") or std.mem.eql(u8, constraint, "X")) {
                    const input_vi = try isel.use(input.operand);
                    input_mats[index] = try input_vi.matReg(isel);
                    if (!std.mem.eql(u8, name, "_")) {
                        const operand_gop = try as.operands.getOrPut(gpa, name);
                        if (operand_gop.found_existing) return isel.fail("duplicate input name: '{s}'", .{name});
                        operand_gop.value_ptr.* = .{ .register = switch (input_vi.size(isel)) {
                            0 => unreachable,
                            1...4 => input_mats[index].ra.w(),
                            5...8 => input_mats[index].ra.x(),
                            else => return isel.fail("too big input type: '{f}'", .{
                                isel.fmtType(isel.air.typeOf(input.operand, ip)),
                            }),
                        } };
                    }
                } else if (std.mem.eql(u8, name, "_")) {
                    input_mats[index].vi = try isel.use(input.operand);
                } else return isel.fail("invalid constraint: '{s}'", .{constraint});
            }

            const clobbers_val: Constant = .fromInterned(unwrapped_asm.clobbers);
            const clobbers_ty = clobbers_val.typeOf(zcu);
            var clobbers_bigint_buf: Constant.BigIntSpace = undefined;
            const clobbers_bigint = clobbers_val.toBigInt(&clobbers_bigint_buf, zcu);
            for (0..clobbers_ty.structFieldCount(zcu)) |field_index| {
                assert(clobbers_ty.fieldType(field_index, zcu).toIntern() == .bool_type);
                const limb_bits = @bitSizeOf(std.math.big.Limb);
                if (field_index / limb_bits >= clobbers_bigint.limbs.len) continue; // field is false
                switch (@as(u1, @truncate(clobbers_bigint.limbs[field_index / limb_bits] >> @intCast(field_index % limb_bits)))) {
                    0 => continue, // field is false
                    1 => {}, // field is true
                }
                const clobber_name = clobbers_ty.structFieldName(field_index, zcu).toSlice(ip).?;
                if (std.mem.eql(u8, clobber_name, "memory")) continue;
                if (std.mem.eql(u8, clobber_name, "nzcv")) continue;
                const clobber_reg = Register.parse(clobber_name) orelse
                    return isel.fail("unable to parse clobber: '{s}'", .{clobber_name});
                const live_vi = isel.live_registers.getPtr(clobber_reg.alias);
                switch (live_vi.*) {
                    _ => {},
                    .allocating => return isel.fail("clobbered twice: '{s}'", .{clobber_name}),
                    .free => live_vi.* = .allocating,
                }
            }
            for (0..clobbers_ty.structFieldCount(zcu)) |field_index| {
                const limb_bits = @bitSizeOf(std.math.big.Limb);
                if (field_index / limb_bits >= clobbers_bigint.limbs.len) continue; // field is false
                switch (@as(u1, @truncate(clobbers_bigint.limbs[field_index / limb_bits] >> @intCast(field_index % limb_bits)))) {
                    0 => continue, // field is false
                    1 => {}, // field is true
                }
                const clobber_name = clobbers_ty.structFieldName(field_index, zcu).toSlice(ip).?;
                if (std.mem.eql(u8, clobber_name, "memory")) continue;
                if (std.mem.eql(u8, clobber_name, "nzcv")) continue;
                const clobber_ra = Register.parse(clobber_name).?.alias;
                const live_vi = isel.live_registers.getPtr(clobber_ra);
                switch (live_vi.*) {
                    _ => {
                        if (!try isel.fill(clobber_ra))
                            return isel.fail("unable to clobber: '{s}'", .{clobber_name});
                        assert(live_vi.* == .free);
                        live_vi.* = .allocating;
                    },
                    .allocating => {},
                    .free => unreachable,
                }
            }

            // A pinned input register holds the input when the asm starts and, as far as
            // the code after the asm knows, still holds it afterwards. A different value
            // that the code after the asm expects in that register (an sret pointer in x8
            // under a `{x8}` opcode, say) must therefore be moved out of it across the asm.
            var pinned_inputs: [32]Register.Alias = undefined;
            var pinned_inputs_len: usize = 0;
            it = unwrapped_asm.iterateInputs();
            while (it.next()) |input| {
                const constraint = input.constraint;
                if (!std.mem.startsWith(u8, constraint, "{") or !std.mem.endsWith(u8, constraint, "}")) continue;
                const input_ra = Register.parse(constraint["{".len .. constraint.len - "}".len]).?.alias;
                const live_vi = isel.live_registers.getPtr(input_ra);
                switch (live_vi.*) {
                    _ => {
                        if (!try isel.fill(input_ra))
                            return isel.fail("unable to reserve input register: '{s}'", .{constraint});
                        assert(live_vi.* == .free);
                    },
                    .allocating => continue,
                    .free => {},
                }
                if (pinned_inputs_len == pinned_inputs.len) return isel.fail("too many pinned asm inputs", .{});
                live_vi.* = .allocating;
                pinned_inputs[pinned_inputs_len] = input_ra;
                pinned_inputs_len += 1;
            }

            as.source = unwrapped_asm.source;
            isel.in_assembly = true;
            const asm_start = isel.instructions.items.len;
            // GNU local-label state for this asm block. `label_pos[n]` is the
            // append-space instruction index where label `n` is defined (i.e.
            // the index of the next instruction emitted after the label), or
            // `null` if undefined. Append-space is forward/source order, so a
            // branch at index `b` to a label at index `t` has PC-relative byte
            // displacement `(t - b) << 2` (forward positive, backward negative)
            // — the natural on-disk offset, since the later `std.mem.reverse`
            // only reorders storage, not the encoded immediates.
            var label_pos: [10]?u32 = @splat(null);
            // Named local labels (`.Lfoo:`) mapped to their append-space
            // instruction index, analogous to `label_pos` for numeric labels.
            // A symbol branch/ref whose target is present here is resolved
            // locally (PC-relative) instead of via an external relocation, so
            // a hand-written asm block can define and jump to its own labels.
            // Names are borrowed from the (persistent for this block) asm source.
            var named_labels: std.StringHashMapUnmanaged(u32) = .empty;
            defer named_labels.deinit(gpa);
            const PendingBranch = struct {
                slot: u32,
                branch: codegen.aarch64.Assemble.LabelBranch,
            };
            var pending: [256]PendingBranch = undefined;
            var pending_len: usize = 0;
            // `adr <reg>, <n>f`/`<n>b` — address of a numeric local label,
            // resolved to a real ±1MB PC-relative `adr` after all labels known.
            const PendingAdrLabel = struct {
                slot: u32,
                adr: codegen.aarch64.Assemble.AdrLabel,
            };
            var pending_adr: [256]PendingAdrLabel = undefined;
            var pending_adr_len: usize = 0;
            const PendingSymbolBranch = struct {
                slot: u32,
                branch: codegen.aarch64.Assemble.SymbolBranch,
            };
            var pending_symbols: [256]PendingSymbolBranch = undefined;
            var pending_symbols_len: usize = 0;
            const PendingSymbolRef = struct {
                slot: u32,
                ref: codegen.aarch64.Assemble.SymbolRef,
            };
            var pending_refs: [256]PendingSymbolRef = undefined;
            var pending_refs_len: usize = 0;
            while (true) {
                const line_source = as.source;
                const line: codegen.aarch64.Assemble.Line = line: {
                    if (as.nextLine()) |found| {
                        // Data is ignored there.
                        const is_data = found == .directive and found.directive.kind == .other and
                            zpm_assembler.isData(std.mem.span(line_source));
                        if (!is_data) break :line found;
                    } else |err| switch (err) {
                        error.InvalidSyntax => {},
                    }
                    // zpm's assembler knows every instruction.
                    as.source = line_source;
                    var message: zpm_assembler.Message = .{};
                    const instructions = zpm_assembler.next(gpa, &as, isel.target, &message) catch |err| switch (err) {
                        error.OutOfMemory => |e| return e,
                        error.Refused => {
                            const rest = std.mem.trimStart(u8, std.mem.span(line_source), &std.ascii.whitespace);
                            return isel.fail("inline assembly: {s}: '{s}'", .{
                                message.text(),
                                std.mem.trim(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len], &std.ascii.whitespace),
                            });
                        },
                    };
                    defer gpa.free(instructions);
                    for (instructions) |instruction| try isel.emit(instruction);
                    continue;
                };
                switch (line) {
                    .end => break,
                    .instruction => |instruction| try isel.emit(instruction),
                    .label_def => |n| label_pos[n] = @intCast(isel.instructions.items.len - asm_start),
                    .branch => |b| {
                        if (pending_len >= pending.len)
                            return isel.fail("too many label branches in one asm block", .{});
                        pending[pending_len] = .{ .slot = @intCast(isel.instructions.items.len - asm_start), .branch = b };
                        pending_len += 1;
                        // Placeholder; patched below once all labels are known.
                        try isel.emit(.nop());
                    },
                    .symbol_branch => |sb| {
                        if (pending_symbols_len >= pending_symbols.len)
                            return isel.fail("too many symbol branches in one asm block", .{});
                        pending_symbols[pending_symbols_len] = .{
                            .slot = @intCast(isel.instructions.items.len - asm_start),
                            .branch = sb,
                        };
                        pending_symbols_len += 1;
                        // Emit the branch opcode now; the relocation target is added
                        // after the block is reversed into final program order.
                        try isel.emit(if (sb.link) .bl(0) else .b(0));
                    },
                    .symbol_ref => |sr| {
                        if (pending_refs_len >= pending_refs.len)
                            return isel.fail("too many symbol references in one asm block", .{});
                        pending_refs[pending_refs_len] = .{
                            .slot = @intCast(isel.instructions.items.len - asm_start),
                            .ref = sr,
                        };
                        pending_refs_len += 1;
                        // Emit the address-materialization placeholder now; the
                        // relocation (adrp -> page-hi21, add -> abs-lo12) is added
                        // after the block is reversed into final program order.
                        // If the target turns out to be a *local* named label, this
                        // placeholder is overwritten with a real `adr` below.
                        try isel.emit(switch (sr.part) {
                            .page => if (sr.is_adr) .adr(sr.reg, 0) else .adrp(sr.reg, 0),
                            .lo12 => .add(sr.reg, sr.from.?, .{ .immediate = 0 }),
                        });
                    },
                    .adr_label => |al| {
                        if (pending_adr_len >= pending_adr.len)
                            return isel.fail("too many local-label adr in one asm block", .{});
                        pending_adr[pending_adr_len] = .{
                            .slot = @intCast(isel.instructions.items.len - asm_start),
                            .adr = al,
                        };
                        pending_adr_len += 1;
                        // Placeholder; patched to a real `adr` once labels are known.
                        try isel.emit(.adr(al.reg, 0));
                    },
                    // A named label definition `.Lfoo:` inside a function-body asm
                    // block is a *local* branch/adr target — record its position.
                    .named_label_def => |name| {
                        const gop = try named_labels.getOrPut(gpa, name);
                        if (gop.found_existing)
                            return isel.fail("duplicate asm label '{s}'", .{name});
                        gop.value_ptr.* = @intCast(isel.instructions.items.len - asm_start);
                    },
                    .directive => |dir| switch (dir.kind) {
                        // `.balign N` / `.p2align N` / `.align N`: pad with `nop`
                        // words until the block's local byte offset (index << 2)
                        // is N-byte aligned. Every emitted word is 4 bytes and the
                        // block is 4-byte aligned, so `.balign 4`/`.p2align 2` are
                        // no-ops; only larger alignments emit padding.
                        .balign, .p2align => {
                            const bytes: u64 = if (dir.kind == .balign)
                                dir.arg
                            else if (dir.arg >= 63) 0 else @as(u64, 1) << @intCast(dir.arg);
                            if (bytes > 4) {
                                while (((isel.instructions.items.len - asm_start) << 2) % bytes != 0)
                                    try isel.emit(.nop());
                            }
                        },
                        // `.ascii "..."` / `.asciz`/`.string`: emit the decoded
                        // string bytes as consecutive little-endian 4-byte data
                        // words (zero-padded to a multiple of 4). Emitting in
                        // source order via `isel.emit` lands the bytes in source
                        // order on disk: the block-level `std.mem.reverse` below
                        // and the function-level backward write cancel out. Each
                        // word packs its first character in the low byte, so on a
                        // little-endian target the first char is at the lowest
                        // address.
                        .ascii => {
                            var word: u32 = 0;
                            var nbytes: u3 = 0;
                            var i: usize = 0;
                            const s = dir.data;
                            while (i < s.len) {
                                var c: u8 = s[i];
                                if (c == '\\' and i + 1 < s.len) {
                                    i += 1;
                                    c = switch (s[i]) {
                                        'n' => '\n',
                                        't' => '\t',
                                        'r' => '\r',
                                        '0' => 0,
                                        '\\' => '\\',
                                        '"' => '"',
                                        '\'' => '\'',
                                        else => s[i],
                                    };
                                }
                                word |= @as(u32, c) << (@as(u5, nbytes) * 8);
                                nbytes += 1;
                                i += 1;
                                if (nbytes == 4) {
                                    try isel.emit(@bitCast(word));
                                    word = 0;
                                    nbytes = 0;
                                }
                            }
                            // NUL terminator for `.asciz`/`.string`.
                            if (dir.arg != 0) {
                                // A zero byte; only advances the packer.
                                nbytes += 1;
                                if (nbytes == 4) {
                                    try isel.emit(@bitCast(word));
                                    word = 0;
                                    nbytes = 0;
                                }
                            }
                            // Flush any partial word (zero-padded high bytes).
                            if (nbytes != 0) try isel.emit(@bitCast(word));
                        },
                        // Declaration/section directives (`.global`, `.type`,
                        // `.size`, `.section`, ...) have no effect on the emitted
                        // bytes of a function-body asm block; ignore them.
                        .global, .other => {},
                    },
                }
            }
            isel.in_assembly = false;
            // Resolve local-label branches in append (forward/source) space.
            // A branch targets either a numeric local label (`p.branch.label`)
            // or a named local label (`p.branch.name`); both resolve to an
            // append-space instruction index in the same PC-relative way.
            for (pending[0..pending_len]) |p| {
                const target = if (p.branch.name) |nm|
                    (named_labels.get(nm) orelse
                        return isel.fail("reference to undefined asm label '{s}'", .{nm}))
                else
                    (label_pos[p.branch.label] orelse
                        return isel.fail("reference to undefined asm label '{d}'", .{p.branch.label}));
                const disp_bytes: i64 = (@as(i64, target) - @as(i64, p.slot)) << 2;
                const slot = &isel.instructions.items[asm_start + p.slot];
                slot.* = switch (p.branch.kind) {
                    .b => .b(@intCast(disp_bytes)),
                    .bl => .bl(@intCast(disp_bytes)),
                    .b_cond => .@"b."(p.branch.cond, @intCast(disp_bytes)),
                    .cbz => .cbz(p.branch.reg, @intCast(disp_bytes)),
                    .cbnz => .cbnz(p.branch.reg, @intCast(disp_bytes)),
                    .tbz => .tbz(p.branch.reg, p.branch.bit, @intCast(disp_bytes)),
                    .tbnz => .tbnz(p.branch.reg, p.branch.bit, @intCast(disp_bytes)),
                };
            }
            // Resolve `adr <reg>, <n>f`/`<n>b` to a real ±1MB PC-relative `adr`.
            for (pending_adr[0..pending_adr_len]) |p| {
                const target = label_pos[p.adr.label] orelse
                    return isel.fail("reference to undefined asm label '{d}'", .{p.adr.label});
                const disp_bytes: i64 = (@as(i64, target) - @as(i64, p.slot)) << 2;
                if (disp_bytes < -(1 << 20) or disp_bytes >= (1 << 20))
                    return isel.fail("asm adr target out of ±1MB range", .{});
                isel.instructions.items[asm_start + p.slot] = .adr(p.adr.reg, @intCast(disp_bytes));
            }
            // Resolve symbol branches/refs whose target is a *local* named label
            // to a PC-relative form, in append space (before the reverse), just
            // like numeric labels. Branches/refs to names that are NOT local
            // labels stay as external relocations, applied after the reverse.
            // Track which entries were resolved locally so they are skipped by
            // the relocation loops below.
            var sym_branch_local: [256]bool = @splat(false);
            var sym_ref_local: [256]bool = @splat(false);
            for (pending_symbols[0..pending_symbols_len], 0..) |p, i| {
                const target = named_labels.get(p.branch.name) orelse continue;
                sym_branch_local[i] = true;
                const disp_bytes: i64 = (@as(i64, target) - @as(i64, p.slot)) << 2;
                isel.instructions.items[asm_start + p.slot] = if (p.branch.link)
                    .bl(@intCast(disp_bytes))
                else
                    .b(@intCast(disp_bytes));
            }
            for (pending_refs[0..pending_refs_len], 0..) |p, i| {
                const target = named_labels.get(p.ref.name) orelse continue;
                sym_ref_local[i] = true;
                const disp_bytes: i64 = (@as(i64, target) - @as(i64, p.slot)) << 2;
                // A local named-label `adr` becomes a real ±1MB PC-relative adr.
                // A local named-label referenced via `adrp`/`add :lo12:` has no
                // meaningful local page/offset form in a single block, so require
                // the `adr` form for local targets.
                if (p.ref.part != .page or !p.ref.is_adr)
                    return isel.fail("local asm label '{s}' needs `adr` (not adrp/:lo12:)", .{p.ref.name});
                if (disp_bytes < -(1 << 20) or disp_bytes >= (1 << 20))
                    return isel.fail("asm adr target out of ±1MB range", .{});
                isel.instructions.items[asm_start + p.slot] = .adr(p.ref.reg, @intCast(disp_bytes));
            }
            const asm_len = isel.instructions.items.len - asm_start;
            std.mem.reverse(codegen.aarch64.encoding.Instruction, isel.instructions.items[asm_start..]);

            // Emit relocations for `b`/`bl <symbol>` branches to *external*
            // symbols. `slot` is the pre-reverse append index within the block;
            // after reversal the instruction lands at
            // `asm_start + (asm_len - 1 - slot)`. Global relocations are keyed by
            // symbol name (duplicated so it outlives the transient asm source
            // buffer). Local named-label branches were already resolved above.
            for (pending_symbols[0..pending_symbols_len], 0..) |p, i| {
                if (sym_branch_local[i]) continue;
                const final_index = asm_start + (asm_len - 1 - p.slot);
                if (symbol_navs.get(p.branch.name.ptr)) |nav| {
                    try isel.nav_relocs.append(gpa, .{
                        .nav = nav,
                        .reloc = .{ .label = @intCast(final_index) },
                    });
                    continue;
                }
                const name = try gpa.dupeSentinel(u8, p.branch.name, 0);
                try isel.owned_reloc_names.append(gpa, name.ptr);
                try isel.global_relocs.append(gpa, .{
                    .name = name.ptr,
                    .reloc = .{ .label = @intCast(final_index) },
                });
            }

            // Emit relocations for `adrp <sym>` / `add ..., :lo12:<sym>` address
            // materializations against *external* symbols. The relocation kind is
            // inferred at emit time from the instruction at the label (adrp ->
            // page-hi21, add -> abs-lo12). Local named-label refs were resolved above.
            for (pending_refs[0..pending_refs_len], 0..) |p, i| {
                if (sym_ref_local[i]) continue;
                if (p.ref.is_adr and isel.target.ofmt == .macho)
                    return isel.fail("Mach-O files cannot say `adr {s}`: use adrp and add", .{p.ref.name});
                const final_index = asm_start + (asm_len - 1 - p.slot);
                if (symbol_navs.get(p.ref.name.ptr)) |nav| {
                    try isel.nav_relocs.append(gpa, .{
                        .nav = nav,
                        .reloc = .{ .label = @intCast(final_index) },
                    });
                    continue;
                }
                const name = try gpa.dupeSentinel(u8, p.ref.name, 0);
                try isel.owned_reloc_names.append(gpa, name.ptr);
                try isel.global_relocs.append(gpa, .{
                    .name = name.ptr,
                    .reloc = .{ .label = @intCast(final_index) },
                });
            }

            for (reserved_outputs[0..reserved_outputs_len]) |output_ra| {
                const tied = for (output_ras, output_tied) |tied_ra, is_tied| {
                    if (is_tied and tied_ra == output_ra) break true;
                } else false;
                if (!tied) isel.freeReg(output_ra);
            }
            for (pinned_inputs[0..pinned_inputs_len]) |input_ra| isel.freeReg(input_ra);
            it = unwrapped_asm.iterateInputs();
            index = 0;
            while (it.next()) |input| : (index += 1) {
                const constraint = input.constraint;
                const name = input.name;

                if (std.mem.startsWith(u8, constraint, "{") and std.mem.endsWith(u8, constraint, "}")) {
                    if (isel.live_registers.get(input_mats[index].ra) == .allocating)
                        return isel.fail("asm input register '{s}' is also clobbered or used by another input; make it an output instead", .{constraint});
                    try input_mats[index].vi.liveOut(isel, input_mats[index].ra);
                } else if (std.mem.eql(u8, constraint, "S") or
                    (std.mem.eql(u8, constraint, "X") and isel.asmSymbolNav(input.operand) != null))
                {
                    // Symbolic-address operand: no register was materialized;
                    // the name is substituted textually and relocated.
                } else if (std.mem.eql(u8, constraint, "i")) {
                    // Substituted as text.
                } else if (std.mem.eql(u8, constraint, "r") or std.mem.eql(u8, constraint, "X") or
                    tiedOutput(constraint) != null)
                {
                    try input_mats[index].finish(isel);
                } else if (std.mem.eql(u8, name, "_")) {
                    try input_mats[index].vi.mat(isel);
                } else unreachable;
            }

            for (0..clobbers_ty.structFieldCount(zcu)) |field_index| {
                const limb_bits = @bitSizeOf(std.math.big.Limb);
                if (field_index / limb_bits >= clobbers_bigint.limbs.len) continue; // field is false
                switch (@as(u1, @truncate(clobbers_bigint.limbs[field_index / limb_bits] >> @intCast(field_index % limb_bits)))) {
                    0 => continue, // field is false
                    1 => {}, // field is true
                }
                const clobber_name = clobbers_ty.structFieldName(field_index, zcu).toSlice(ip).?;
                if (std.mem.eql(u8, clobber_name, "memory")) continue;
                if (std.mem.eql(u8, clobber_name, "cc")) continue;
                isel.freeReg(Register.parse(clobber_name).?.alias);
            }

            if (trace_slot) |offset| try isel.storeReg(trace_ra, 8, .sp, offset);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .bit_and, .bit_or, .xor => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideBinary(res_vi.value, ty, switch (air_tag) {
                        else => unreachable,
                        .bit_and => "__andei4",
                        .bit_or => "__orei4",
                        .xor => "__xorei4",
                    }, bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                const int_info: std.lang.Type.Int = if (ty.toIntern() == .bool_type)
                    .{ .signedness = .unsigned, .bits = 1 }
                else if (ty.isAbiInt(zcu))
                    ty.intInfo(zcu)
                else
                    return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                if (int_info.bits > 128) return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) });

                const lhs_vi = try isel.use(bin_op.lhs);
                const rhs_vi = try isel.use(bin_op.rhs);
                var offset = res_vi.value.size(isel);
                while (offset > 0) {
                    const size = @min(offset, 8);
                    offset -= size;
                    var res_part_it = res_vi.value.field(ty, offset, size);
                    const res_part_vi = try res_part_it.only(isel);
                    const res_part_ra = try res_part_vi.?.defReg(isel) orelse continue;
                    var lhs_part_it = lhs_vi.field(ty, offset, size);
                    const lhs_part_vi = try lhs_part_it.only(isel);
                    const lhs_part_mat = try lhs_part_vi.?.matReg(isel);
                    var rhs_part_it = rhs_vi.field(ty, offset, size);
                    const rhs_part_vi = try rhs_part_it.only(isel);
                    const rhs_part_mat = try rhs_part_vi.?.matReg(isel);
                    try isel.emit(switch (air_tag) {
                        else => unreachable,
                        .bit_and => switch (size) {
                            else => unreachable,
                            1, 2, 4 => .@"and"(res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                            8 => .@"and"(res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                        },
                        .bit_or => switch (size) {
                            else => unreachable,
                            1, 2, 4 => .orr(res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                            8 => .orr(res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                        },
                        .xor => switch (size) {
                            else => unreachable,
                            1, 2, 4 => .eor(res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                            8 => .eor(res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                        },
                    });
                    try rhs_part_mat.finish(isel);
                    try lhs_part_mat.finish(isel);
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .shr, .shr_exact, .shl, .shl_exact => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                switch (int_info.bits) {
                    0 => unreachable,
                    1...64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        switch (air_tag) {
                            else => unreachable,
                            .shr, .shr_exact, .shl_exact => {},
                            .shl => switch (bits) {
                                else => unreachable,
                                1...31 => try isel.emit(switch (int_info.signedness) {
                                    .signed => .sbfm(res_ra.w(), res_ra.w(), .{
                                        .N = .word,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1),
                                    }),
                                    .unsigned => .ubfm(res_ra.w(), res_ra.w(), .{
                                        .N = .word,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1),
                                    }),
                                }),
                                32 => {},
                                33...63 => try isel.emit(switch (int_info.signedness) {
                                    .signed => .sbfm(res_ra.x(), res_ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1),
                                    }),
                                    .unsigned => .ubfm(res_ra.x(), res_ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 1),
                                    }),
                                }),
                                64 => {},
                            },
                        }

                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        try isel.emit(switch (air_tag) {
                            else => unreachable,
                            .shr, .shr_exact => switch (bits) {
                                else => unreachable,
                                1...32 => switch (int_info.signedness) {
                                    .signed => .asrv(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                    .unsigned => .lsrv(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                },
                                33...64 => switch (int_info.signedness) {
                                    .signed => .asrv(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                    .unsigned => .lsrv(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                                },
                            },
                            .shl, .shl_exact => switch (bits) {
                                else => unreachable,
                                1...32 => .lslv(res_ra.w(), lhs_mat.ra.w(), rhs_mat.ra.w()),
                                33...64 => .lslv(res_ra.x(), lhs_mat.ra.x(), rhs_mat.ra.x()),
                            },
                        });
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    65...128 => |bits| {
                        var res_hi64_it = res_vi.value.field(ty, 8, 8);
                        const res_hi64_vi = try res_hi64_it.only(isel);
                        const res_hi64_ra = try res_hi64_vi.?.defReg(isel);
                        var res_lo64_it = res_vi.value.field(ty, 0, 8);
                        const res_lo64_vi = try res_lo64_it.only(isel);
                        const res_lo64_ra = res_lo64_ra: {
                            // A half that only has a stack slot gets a register that is free again already:
                            // the other half must not get the same one.
                            const res_hi64_lock: RegLock = if (res_hi64_ra) |ra| isel.tryLockReg(ra) else .empty;
                            defer res_hi64_lock.unlock(isel);
                            break :res_lo64_ra try res_lo64_vi.?.defReg(isel);
                        };
                        if (res_hi64_ra == null and res_lo64_ra == null) break :unused;
                        if (res_hi64_ra) |res_ra| switch (air_tag) {
                            else => unreachable,
                            .shr, .shr_exact, .shl_exact => {},
                            .shl => switch (bits) {
                                else => unreachable,
                                65...127 => try isel.emit(switch (int_info.signedness) {
                                    .signed => .sbfm(res_ra.x(), res_ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 64 - 1),
                                    }),
                                    .unsigned => .ubfm(res_ra.x(), res_ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(bits - 64 - 1),
                                    }),
                                }),
                                128 => {},
                            },
                        };

                        const lhs_vi = try isel.use(bin_op.lhs);
                        const lhs_hi64_mat = lhs_hi64_mat: {
                            const res_lock: RegLock = switch (air_tag) {
                                else => unreachable,
                                .shr, .shr_exact => switch (int_info.signedness) {
                                    .signed => if (res_lo64_ra) |res_ra| isel.lockReg(res_ra) else .empty,
                                    .unsigned => .empty,
                                },
                                .shl, .shl_exact => .empty,
                            };
                            defer res_lock.unlock(isel);
                            var lhs_hi64_it = lhs_vi.field(ty, 8, 8);
                            const lhs_hi64_vi = try lhs_hi64_it.only(isel);
                            break :lhs_hi64_mat try lhs_hi64_vi.?.matReg(isel);
                        };
                        var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                        const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                        const lhs_lo64_mat = try lhs_lo64_vi.?.matReg(isel);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const lo64_ra = lo64_ra: {
                            const res_lock: RegLock = switch (air_tag) {
                                else => unreachable,
                                .shr, .shr_exact => switch (int_info.signedness) {
                                    .signed => if (res_lo64_ra) |res_ra| isel.tryLockReg(res_ra) else .empty,
                                    .unsigned => .empty,
                                },
                                .shl, .shl_exact => if (res_hi64_ra) |res_ra| isel.tryLockReg(res_ra) else .empty,
                            };
                            defer res_lock.unlock(isel);
                            break :lo64_ra try isel.allocIntReg();
                        };
                        defer isel.freeReg(lo64_ra);
                        const hi64_ra = hi64_ra: {
                            const res_lock: RegLock = switch (air_tag) {
                                else => unreachable,
                                .shr, .shr_exact => if (res_lo64_ra) |res_ra| isel.tryLockReg(res_ra) else .empty,
                                .shl, .shl_exact => .empty,
                            };
                            defer res_lock.unlock(isel);
                            break :hi64_ra try isel.allocIntReg();
                        };
                        defer isel.freeReg(hi64_ra);
                        switch (air_tag) {
                            else => unreachable,
                            .shr, .shr_exact => {
                                if (res_hi64_ra) |res_ra| switch (int_info.signedness) {
                                    .signed => {
                                        try isel.emit(.csel(res_ra.x(), hi64_ra.x(), lo64_ra.x(), .eq));
                                        try isel.emit(.sbfm(lo64_ra.x(), lhs_hi64_mat.ra.x(), .{
                                            .N = .doubleword,
                                            .immr = @intCast(bits - 64 - 1),
                                            .imms = @intCast(bits - 64 - 1),
                                        }));
                                    },
                                    .unsigned => try isel.emit(.csel(res_ra.x(), hi64_ra.x(), .xzr, .eq)),
                                };
                                if (res_lo64_ra) |res_ra| try isel.emit(.csel(res_ra.x(), lo64_ra.x(), hi64_ra.x(), .eq));
                                switch (int_info.signedness) {
                                    .signed => try isel.emit(.asrv(hi64_ra.x(), lhs_hi64_mat.ra.x(), rhs_mat.ra.x())),
                                    .unsigned => try isel.emit(.lsrv(hi64_ra.x(), lhs_hi64_mat.ra.x(), rhs_mat.ra.x())),
                                }
                            },
                            .shl, .shl_exact => {
                                if (res_lo64_ra) |res_ra| try isel.emit(.csel(res_ra.x(), lo64_ra.x(), .xzr, .eq));
                                if (res_hi64_ra) |res_ra| try isel.emit(.csel(res_ra.x(), hi64_ra.x(), lo64_ra.x(), .eq));
                                try isel.emit(.lslv(lo64_ra.x(), lhs_lo64_mat.ra.x(), rhs_mat.ra.x()));
                            },
                        }
                        try isel.emit(.ands(.wzr, rhs_mat.ra.w(), .{ .immediate = .{ .N = .word, .immr = 32 - 6, .imms = 0 } }));
                        switch (air_tag) {
                            else => unreachable,
                            .shr, .shr_exact => if (res_lo64_ra) |_| {
                                try isel.emit(.orr(
                                    lo64_ra.x(),
                                    lo64_ra.x(),
                                    .{ .shifted_register = .{ .register = hi64_ra.x(), .shift = .{ .lsl = 1 } } },
                                ));
                                try isel.emit(.lslv(hi64_ra.x(), lhs_hi64_mat.ra.x(), hi64_ra.x()));
                                try isel.emit(.lsrv(lo64_ra.x(), lhs_lo64_mat.ra.x(), rhs_mat.ra.x()));
                                try isel.emit(.orn(hi64_ra.w(), .wzr, .{ .register = rhs_mat.ra.w() }));
                            },
                            .shl, .shl_exact => if (res_hi64_ra) |_| {
                                try isel.emit(.orr(
                                    hi64_ra.x(),
                                    hi64_ra.x(),
                                    .{ .shifted_register = .{ .register = lo64_ra.x(), .shift = .{ .lsr = 1 } } },
                                ));
                                try isel.emit(.lsrv(lo64_ra.x(), lhs_lo64_mat.ra.x(), lo64_ra.x()));
                                try isel.emit(.lslv(hi64_ra.x(), lhs_hi64_mat.ra.x(), rhs_mat.ra.x()));
                                try isel.emit(.orn(lo64_ra.w(), .wzr, .{ .register = rhs_mat.ra.w() }));
                            },
                        }
                        try rhs_mat.finish(isel);
                        try lhs_lo64_mat.finish(isel);
                        try lhs_hi64_mat.finish(isel);
                        break :unused;
                    },
                    129...wide_int_helper_max_bits => {
                        try isel.wideShift(res_vi.value, ty, switch (air_tag) {
                            else => unreachable,
                            .shl, .shl_exact => "__shlei4",
                            .shr, .shr_exact => switch (int_info.signedness) {
                                .signed => "__ashrei4",
                                .unsigned => "__lshrei4",
                            },
                        }, bin_op.lhs, bin_op.rhs);
                        break :unused;
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .not => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = ty_op.ty;
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideUnary(res_vi.value, ty, "__notei4", ty_op.operand);
                    break :unused;
                }
                const int_info: std.lang.Type.Int = int_info: {
                    if (ty_op.ty.ip_index == .bool_type) break :int_info .{ .signedness = .unsigned, .bits = 1 };
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    break :int_info ty.intInfo(zcu);
                };
                if (int_info.bits > 128) return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) });

                const src_vi = try isel.use(ty_op.operand);
                var offset = res_vi.value.size(isel);
                while (offset > 0) {
                    const size = @min(offset, 8);
                    offset -= size;
                    var res_part_it = res_vi.value.field(ty, offset, size);
                    const res_part_vi = try res_part_it.only(isel);
                    const res_part_ra = try res_part_vi.?.defReg(isel) orelse continue;
                    var src_part_it = src_vi.field(ty, offset, size);
                    const src_part_vi = try src_part_it.only(isel);
                    const src_part_mat = try src_part_vi.?.matReg(isel);
                    try isel.emit(switch (int_info.signedness) {
                        .signed => switch (size) {
                            else => unreachable,
                            1, 2, 4 => .orn(res_part_ra.w(), .wzr, .{ .register = src_part_mat.ra.w() }),
                            8 => .orn(res_part_ra.x(), .xzr, .{ .register = src_part_mat.ra.x() }),
                        },
                        .unsigned => switch (@min(int_info.bits - 8 * offset, 64)) {
                            else => unreachable,
                            1...31 => |bits| .eor(res_part_ra.w(), src_part_mat.ra.w(), .{ .immediate = .{
                                .N = .word,
                                .immr = 0,
                                .imms = @intCast(bits - 1),
                            } }),
                            32 => .orn(res_part_ra.w(), .wzr, .{ .register = src_part_mat.ra.w() }),
                            33...63 => |bits| .eor(res_part_ra.x(), src_part_mat.ra.x(), .{ .immediate = .{
                                .N = .doubleword,
                                .immr = 0,
                                .imms = @intCast(bits - 1),
                            } }),
                            64 => .orn(res_part_ra.x(), .xzr, .{ .register = src_part_mat.ra.x() }),
                        },
                    });
                    try src_part_mat.finish(isel);
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .bit_cast,
        .bit_cast_safe, // TODO safety check
        .ptr_cast,
        .ptr_from_int,
        .int_from_ptr,
        .error_cast,
        .error_from_int,
        .int_from_error,
        .union_from_enum,
        => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const dst_tag = dst_ty.zigTypeTag(zcu);
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                const src_tag = src_ty.zigTypeTag(zcu);
                if (dst_tag == .vector or src_tag == .vector) {
                    try isel.vecBitCast(air_tag, dst_vi.value, dst_ty, ty_op.operand, src_ty);
                    break :unused;
                }
                if (dst_ty.isAbiInt(zcu) and (src_tag == .bool or src_ty.isAbiInt(zcu))) {
                    const dst_int_info = dst_ty.intInfo(zcu);
                    const src_int_info: std.lang.Type.Int = if (src_tag == .bool) .{ .signedness = undefined, .bits = 1 } else src_ty.intInfo(zcu);
                    assert(dst_int_info.bits == src_int_info.bits);
                    if (dst_tag != .@"struct" and src_tag != .@"struct" and src_tag != .bool and dst_int_info.signedness == src_int_info.signedness) {
                        try dst_vi.value.move(isel, ty_op.operand);
                    } else switch (dst_int_info.bits) {
                        0 => unreachable,
                        1...31 => |dst_bits| {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(switch (dst_int_info.signedness) {
                                .signed => .sbfm(dst_ra.w(), src_mat.ra.w(), .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(dst_bits - 1),
                                }),
                                .unsigned => .ubfm(dst_ra.w(), src_mat.ra.w(), .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(dst_bits - 1),
                                }),
                            });
                            try src_mat.finish(isel);
                        },
                        32 => try dst_vi.value.move(isel, ty_op.operand),
                        33...63 => |dst_bits| {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(switch (dst_int_info.signedness) {
                                .signed => .sbfm(dst_ra.x(), src_mat.ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(dst_bits - 1),
                                }),
                                .unsigned => .ubfm(dst_ra.x(), src_mat.ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(dst_bits - 1),
                                }),
                            });
                            try src_mat.finish(isel);
                        },
                        64 => try dst_vi.value.move(isel, ty_op.operand),
                        65...127 => |dst_bits| {
                            const src_vi = try isel.use(ty_op.operand);
                            var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                            const dst_hi64_vi = try dst_hi64_it.only(isel);
                            if (try dst_hi64_vi.?.defReg(isel)) |dst_hi64_ra| {
                                var src_hi64_it = src_vi.field(src_ty, 8, 8);
                                const src_hi64_vi = try src_hi64_it.only(isel);
                                const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                                try isel.emit(switch (dst_int_info.signedness) {
                                    .signed => .sbfm(dst_hi64_ra.x(), src_hi64_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(dst_bits - 64 - 1),
                                    }),
                                    .unsigned => .ubfm(dst_hi64_ra.x(), src_hi64_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(dst_bits - 64 - 1),
                                    }),
                                });
                                try src_hi64_mat.finish(isel);
                            }
                            var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                            const dst_lo64_vi = try dst_lo64_it.only(isel);
                            if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| {
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try src_lo64_vi.?.liveOut(isel, dst_lo64_ra);
                            }
                        },
                        128 => try dst_vi.value.move(isel, ty_op.operand),
                        // Same bits, other signedness: the top limb is extended differently.
                        129...wide_int_helper_max_bits => try isel.wideResize(dst_vi.value, dst_ty, ty_op.operand, src_ty),
                        else => return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) }),
                    }
                } else if (dst_tag == .@"union" and dst_ty.abiSize(zcu) == src_ty.abiSize(zcu)) {
                    // A union whose fields have no bits is its tag.
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_tag == .bool and src_ty.isAbiInt(zcu) and src_ty.intInfo(zcu).bits == 1) {
                    // Canonicalize the single bit, including sign-extended i1.
                    // Bool is intentionally not isAbiInt.
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                    const src_vi = try isel.use(ty_op.operand);
                    const src_mat = try src_vi.matReg(isel);
                    try isel.emit(.ubfm(dst_ra.w(), src_mat.ra.w(), .{ .N = .word, .immr = 0, .imms = 0 }));
                    try src_mat.finish(isel);
                } else if ((dst_ty.isPtrAtRuntime(zcu) or dst_ty.isAbiInt(zcu)) and (src_ty.isPtrAtRuntime(zcu) or src_ty.isAbiInt(zcu))) {
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_ty.isSliceAtRuntime(zcu) and src_ty.isSliceAtRuntime(zcu)) {
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_tag == .error_union and src_tag == .error_union) {
                    assert(dst_ty.errorUnionSet(zcu).hasRuntimeBits(zcu) ==
                        src_ty.errorUnionSet(zcu).hasRuntimeBits(zcu));
                    if (dst_ty.errorUnionPayload(zcu).toIntern() == src_ty.errorUnionPayload(zcu).toIntern()) {
                        try dst_vi.value.move(isel, ty_op.operand);
                    } else return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                } else if (dst_tag == .float and src_tag == .float) {
                    assert(dst_ty.floatBits(isel.target) == src_ty.floatBits(isel.target));
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_ty.isAbiInt(zcu) and src_tag == .float) {
                    const dst_int_info = dst_ty.intInfo(zcu);
                    assert(dst_int_info.bits == src_ty.floatBits(isel.target));
                    switch (dst_int_info.bits) {
                        else => unreachable,
                        16 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            switch (dst_int_info.signedness) {
                                .signed => try isel.emit(.smov(dst_ra.w(), src_mat.ra.@"h[]"(0))),
                                .unsigned => try isel.emit(if (isel.target.cpu.has(.aarch64, .fullfp16))
                                    .fmov(dst_ra.w(), .{ .register = src_mat.ra.h() })
                                else
                                    .umov(dst_ra.w(), src_mat.ra.@"h[]"(0))),
                            }
                            try src_mat.finish(isel);
                        },
                        32 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.fmov(dst_ra.w(), .{ .register = src_mat.ra.s() }));
                            try src_mat.finish(isel);
                        },
                        64 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.fmov(dst_ra.x(), .{ .register = src_mat.ra.d() }));
                            try src_mat.finish(isel);
                        },
                        80 => {
                            const src_vi = try isel.use(ty_op.operand);
                            var dst_hi16_it = dst_vi.value.field(dst_ty, 8, 8);
                            const dst_hi16_vi = try dst_hi16_it.only(isel);
                            if (try dst_hi16_vi.?.defReg(isel)) |dst_hi16_ra| {
                                var src_hi16_it = src_vi.field(src_ty, 8, 8);
                                const src_hi16_vi = try src_hi16_it.only(isel);
                                const src_hi16_mat = try src_hi16_vi.?.matReg(isel);
                                // Nobody says what the other 48 bits of an f80 are.
                                try isel.emit(switch (dst_int_info.signedness) {
                                    .signed => .sbfm(dst_hi16_ra.x(), src_hi16_mat.ra.x(), .{ .N = .doubleword, .immr = 0, .imms = 16 - 1 }),
                                    .unsigned => .ubfm(dst_hi16_ra.x(), src_hi16_mat.ra.x(), .{ .N = .doubleword, .immr = 0, .imms = 16 - 1 }),
                                });
                                try src_hi16_mat.finish(isel);
                            }
                            var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                            const dst_lo64_vi = try dst_lo64_it.only(isel);
                            if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| {
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try src_lo64_vi.?.liveOut(isel, dst_lo64_ra);
                            }
                        },
                        128 => {
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                            const dst_hi64_vi = try dst_hi64_it.only(isel);
                            if (try dst_hi64_vi.?.defReg(isel)) |dst_hi64_ra| try isel.emit(.fmov(dst_hi64_ra.x(), .{ .register = src_mat.ra.@"d[]"(1) }));
                            var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                            const dst_lo64_vi = try dst_lo64_it.only(isel);
                            if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| try isel.emit(.fmov(dst_lo64_ra.x(), .{ .register = src_mat.ra.d() }));
                            try src_mat.finish(isel);
                        },
                    }
                } else if (dst_tag == .float and src_ty.isAbiInt(zcu)) {
                    const src_int_info = src_ty.intInfo(zcu);
                    assert(dst_ty.floatBits(isel.target) == src_int_info.bits);
                    switch (src_int_info.bits) {
                        else => unreachable,
                        16 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.fmov(
                                if (isel.target.cpu.has(.aarch64, .fullfp16)) dst_ra.h() else dst_ra.s(),
                                .{ .register = src_mat.ra.w() },
                            ));
                            try src_mat.finish(isel);
                        },
                        32 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.fmov(dst_ra.s(), .{ .register = src_mat.ra.w() }));
                            try src_mat.finish(isel);
                        },
                        64 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.fmov(dst_ra.d(), .{ .register = src_mat.ra.x() }));
                            try src_mat.finish(isel);
                        },
                        80 => switch (src_int_info.signedness) {
                            .signed => {
                                const src_vi = try isel.use(ty_op.operand);
                                var dst_hi16_it = dst_vi.value.field(dst_ty, 8, 8);
                                const dst_hi16_vi = try dst_hi16_it.only(isel);
                                if (try dst_hi16_vi.?.defReg(isel)) |dst_hi16_ra| {
                                    var src_hi16_it = src_vi.field(src_ty, 8, 8);
                                    const src_hi16_vi = try src_hi16_it.only(isel);
                                    const src_hi16_mat = try src_hi16_vi.?.matReg(isel);
                                    try isel.emit(.ubfm(dst_hi16_ra.x(), src_hi16_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = 16 - 1,
                                    }));
                                    try src_hi16_mat.finish(isel);
                                }
                                var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                                const dst_lo64_vi = try dst_lo64_it.only(isel);
                                if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| {
                                    var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                    const src_lo64_vi = try src_lo64_it.only(isel);
                                    try src_lo64_vi.?.liveOut(isel, dst_lo64_ra);
                                }
                            },
                            else => try dst_vi.value.move(isel, ty_op.operand),
                        },
                        128 => {
                            const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            var src_hi64_it = src_vi.field(src_ty, 8, 8);
                            const src_hi64_vi = try src_hi64_it.only(isel);
                            const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                            try isel.emit(.fmov(dst_ra.@"d[]"(1), .{ .register = src_hi64_mat.ra.x() }));
                            try src_hi64_mat.finish(isel);
                            var src_lo64_it = src_vi.field(src_ty, 0, 8);
                            const src_lo64_vi = try src_lo64_it.only(isel);
                            const src_lo64_mat = try src_lo64_vi.?.matReg(isel);
                            try isel.emit(.fmov(dst_ra.d(), .{ .register = src_lo64_mat.ra.x() }));
                            try src_lo64_mat.finish(isel);
                        },
                    }
                } else if (dst_ty.isAbiInt(zcu) and src_tag == .array and src_ty.childType(zcu).isAbiInt(zcu)) {
                    const dst_int_info = dst_ty.intInfo(zcu);
                    const src_child_int_info = src_ty.childType(zcu).intInfo(zcu);
                    const src_len = src_ty.arrayLenIncludingSentinel(zcu);
                    assert(dst_int_info.bits == src_child_int_info.bits * src_len);
                    const src_child_size = src_ty.childType(zcu).abiSize(zcu);
                    if (8 * src_child_size == src_child_int_info.bits) {
                        try dst_vi.value.defAddr(isel, dst_ty, .{ .wrap = dst_int_info }) orelse break :unused;

                        try call.prepareReturn(isel);
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = "memcpy",
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        try isel.movImmediate(.x2, src_child_size * src_len);
                        try call.paramAddress(isel, src_vi, .r1);
                        try call.paramAddress(isel, dst_vi.value, .r0);
                        try call.finishParams(isel);
                    } else return isel.fail("bad  {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                } else if (dst_tag == .array and dst_ty.childType(zcu).isAbiInt(zcu) and src_ty.isAbiInt(zcu)) {
                    const dst_child_int_info = dst_ty.childType(zcu).intInfo(zcu);
                    const src_int_info = src_ty.intInfo(zcu);
                    const dst_len = dst_ty.arrayLenIncludingSentinel(zcu);
                    assert(dst_child_int_info.bits * dst_len == src_int_info.bits);
                    const dst_child_size = dst_ty.childType(zcu).abiSize(zcu);
                    if (8 * dst_child_size == dst_child_int_info.bits) {
                        try dst_vi.value.defAddr(isel, dst_ty, .{}) orelse break :unused;

                        try call.prepareReturn(isel);
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = "memcpy",
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        try isel.movImmediate(.x2, dst_child_size * dst_len);
                        try call.paramAddress(isel, src_vi, .r1);
                        try call.paramAddress(isel, dst_vi.value, .r0);
                        try call.finishParams(isel);
                    } else return isel.fail("bad  {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                } else return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .repeat => {
            const repeat = air.data(air.inst_index).repeat;
            try isel.loops.getPtr(repeat.loop_inst).?.branch(isel);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .br => {
            const br = air.data(air.inst_index).br;
            try isel.blocks.getPtr(br.block_inst).?.branch(isel);
            if (isel.live_values.get(br.block_inst)) |dst_vi| try dst_vi.move(isel, br.operand);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .trap => {
            try isel.emit(.brk(0x1));
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .breakpoint => {
            try isel.emit(.brk(0xf000));
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ret_addr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |addr_vi| unused: {
                defer addr_vi.value.deref(isel);
                const addr_ra = try addr_vi.value.defReg(isel) orelse break :unused;
                if (zcu.navFileScope(isel.nav_index).mod.?.branches().sign != .none) {
                    // The signature is above the address, whose bit 55 says what belongs there.
                    try isel.emit(.bfm(addr_ra.x(), .ip0, .{ .N = .doubleword, .immr = 0, .imms = 47 }));
                    try isel.emit(.sbfm(addr_ra.x(), .ip0, .{ .N = .doubleword, .immr = 55, .imms = 55 }));
                    try isel.emit(.ldr(.ip0, .{ .unsigned_offset = .{ .base = .fp, .offset = 8 } }));
                } else try isel.emit(.ldr(addr_ra.x(), .{ .unsigned_offset = .{ .base = .fp, .offset = 8 } }));
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .err_return_trace => {
            if (isel.live_values.fetchRemove(air.inst_index)) |trace_vi| unused: {
                defer trace_vi.value.deref(isel);
                const res_ra = try trace_vi.value.defReg(isel) orelse break :unused;
                try isel.emit(.orr(res_ra.x(), .xzr, .{ .register = trace_ra.x() }));
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .set_err_return_trace => {
            isel.saved_registers.insert(trace_ra);
            const trace_vi = try isel.use(air.data(air.inst_index).un_op);
            const trace_mat = try trace_vi.matReg(isel);
            try isel.emit(.orr(trace_ra.x(), .xzr, .{ .register = trace_mat.ra.x() }));
            try trace_mat.finish(isel);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .save_err_return_trace_index => {
            if (isel.live_values.fetchRemove(air.inst_index)) |index_vi| unused: {
                defer index_vi.value.deref(isel);
                const index_ra = try index_vi.value.defReg(isel) orelse break :unused;
                const ty_pl = air.data(air.inst_index).ty_pl;
                try isel.loadReg(index_ra, 8, .unsigned, trace_ra, @intCast(ty_pl.ty.structFieldOffset(ty_pl.payload, zcu)));
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .frame_addr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |addr_vi| unused: {
                defer addr_vi.value.deref(isel);
                const addr_ra = try addr_vi.value.defReg(isel) orelse break :unused;
                try isel.emit(.orr(addr_ra.x(), .xzr, .{ .register = .fp }));
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        // This backend never inlines and never emits tail calls, so the call modifiers
        // that forbid either are ordinary calls.
        .call, .call_never_tail, .call_never_inline => {
            const air_call = isel.air.unwrapCall(air.inst_index);
            const args = air_call.args;
            const callee_ty = isel.air.typeOf(air_call.callee, ip);
            const func_info = switch (ip.indexToKey(callee_ty.toIntern())) {
                else => unreachable,
                .func_type => |func_type| func_type,
                .ptr_type => |ptr_type| ip.indexToKey(ptr_type.child).func_type,
            };

            try call.prepareReturn(isel);
            const maybe_def_ret_vi = isel.live_values.fetchRemove(air.inst_index);
            var maybe_ret_addr_vi: ?Value.Index = null;
            if (maybe_def_ret_vi) |def_ret_vi| {
                defer def_ret_vi.value.deref(isel);

                var ret_it: CallAbiIterator = .init;
                const ret_vi = try ret_it.ret(isel, isel.air.typeOfIndex(air.inst_index, ip));
                defer ret_vi.?.deref(isel);
                switch (ret_vi.?.parent(isel)) {
                    .unallocated, .stack_slot => if (ret_vi.?.hint(isel)) |ret_ra| {
                        try call.returnLiveIn(isel, def_ret_vi.value, ret_ra);
                    } else {
                        var def_ret_part_it = def_ret_vi.value.parts(isel);
                        var ret_part_it = ret_vi.?.parts(isel);
                        while (def_ret_part_it.next()) |ret_part_vi| {
                            try call.returnLiveIn(isel, ret_part_vi, ret_part_it.next().?.hint(isel).?);
                        }
                    },
                    .value, .constant => unreachable,
                    .address => |address_vi| {
                        maybe_ret_addr_vi = address_vi;
                        _ = try def_ret_vi.value.defAddr(isel, isel.air.typeOfIndex(air.inst_index, ip), .{
                            .expected_live_registers = &call.caller_saved_regs,
                        });
                    },
                }
            }
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            const ct_callee: ?InternPool.Index = if (air_call.callee.toInterned()) |callee| switch (ip.indexToKey(callee)) {
                // A number as the address.
                .ptr => |ptr| if (ptr.base_addr == .nav) callee else null,
                else => callee,
            } else null;
            if (ct_callee) |known_callee| {
                try isel.nav_relocs.append(gpa, switch (ip.indexToKey(known_callee)) {
                    else => unreachable,
                    inline .@"extern", .func => |func| .{
                        .nav = func.owner_nav,
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    },
                    .ptr => |ptr| .{
                        .nav = ptr.base_addr.nav,
                        .reloc = .{
                            .label = @intCast(isel.instructions.items.len),
                            .addend = ptr.byte_offset,
                        },
                    },
                });
                try isel.emit(.bl(0));
            } else {
                const callee_vi = try isel.use(air_call.callee);
                const callee_mat = try callee_vi.matReg(isel);
                try isel.emit(.blr(callee_mat.ra.x()));
                try callee_mat.finish(isel);
            }
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            if (maybe_ret_addr_vi) |ret_addr_vi| try call.paramAddress(
                isel,
                maybe_def_ret_vi.?.value,
                ret_addr_vi.hint(isel).?,
            );
            var param_it: CallAbiIterator = .init;
            if (func_info.is_var_args and isel.target.os.tag == .windows) param_it.windows_var_args = .caller;
            for (args, 0..) |arg, arg_index| {
                const param_ty = isel.air.typeOf(arg, ip);
                const param_vi = param_vi: {
                    if (arg_index >= func_info.param_types.len) {
                        assert(func_info.is_var_args);
                        switch (isel.va_list) {
                            .other => break :param_vi try param_it.nonSysvVarArg(isel, param_ty),
                            .sysv => {},
                        }
                    }
                    break :param_vi try param_it.param(isel, param_ty);
                } orelse continue;
                defer param_vi.deref(isel);
                const arg_vi = try isel.use(arg);
                switch (param_vi.parent(isel)) {
                    .unallocated => if (param_vi.hint(isel)) |param_ra| {
                        try call.paramLiveOut(isel, arg_vi, param_ra);
                    } else {
                        var param_part_it = param_vi.parts(isel);
                        var arg_part_it = arg_vi.parts(isel);
                        if (arg_part_it.only()) |_| {
                            try isel.values.ensureUnusedCapacity(gpa, param_part_it.remaining);
                            arg_vi.setParts(isel, param_part_it.remaining);
                            while (param_part_it.next()) |param_part_vi| _ = arg_vi.addPart(
                                isel,
                                param_part_vi.get(isel).offset_from_parent,
                                param_part_vi.size(isel),
                            );
                            param_part_it = param_vi.parts(isel);
                            arg_part_it = arg_vi.parts(isel);
                        }
                        // An argument built field by field has parts that need not line up with the ABI
                        // parts of its parameter (a 12-byte struct of small fields is passed in two
                        // registers whatever its fields are). Pairing mismatched parts by index would pass
                        // the wrong bytes.
                        const parts_match = parts_match: {
                            var param_check_it = param_part_it;
                            var arg_check_it = arg_part_it;
                            if (param_check_it.remaining != arg_check_it.remaining) break :parts_match false;
                            while (param_check_it.next()) |param_part_vi| {
                                const arg_part_vi = arg_check_it.next().?;
                                if (param_part_vi.get(isel).offset_from_parent != arg_part_vi.get(isel).offset_from_parent or
                                    param_part_vi.size(isel) != arg_part_vi.size(isel)) break :parts_match false;
                            }
                            break :parts_match true;
                        };
                        while (param_part_it.next()) |param_part_vi| {
                            const param_ra = param_part_vi.hint(isel).?;
                            if (parts_match) {
                                try call.paramLiveOut(isel, arg_part_it.next().?, param_ra);
                                continue;
                            }
                            // Take the register's bytes from the argument's part when one covers exactly
                            // that region, otherwise from the argument's memory image.
                            const param_part_offset, const param_part_size = param_part_vi.position(isel);
                            var arg_field_it = arg_vi.field(param_ty, param_part_offset, param_part_size);
                            const arg_field_vi = try arg_field_it.onlyOrNull(isel);
                            if (arg_field_vi) |field_vi| if (field_vi.coversRegion(isel, arg_vi, param_part_offset, param_part_size)) {
                                try call.paramLiveOut(isel, field_vi, param_ra);
                                continue;
                            };
                            try call.paramRegion(isel, arg_vi, param_part_offset, param_part_size, param_part_vi.signedness(isel), param_ra);
                        }
                    },
                    .stack_slot => |stack_slot| try arg_vi.store(isel, param_ty, stack_slot.base, .{
                        .offset = @intCast(stack_slot.offset),
                    }),
                    .value, .constant => unreachable,
                    .address => |address_vi| if (address_vi.hint(isel)) |address_ra|
                        try call.paramAddress(isel, arg_vi, address_ra)
                    else switch (address_vi.parent(isel)) {
                        // The pointer to an indirectly passed argument goes on the stack
                        // when no general register is left (C.11, C.13).
                        .stack_slot => |stack_slot| {
                            const address_ra = try isel.allocIntReg();
                            defer isel.freeReg(address_ra);
                            try isel.storeReg(address_ra, 8, stack_slot.base, stack_slot.offset);
                            try arg_vi.address(isel, 0, address_ra);
                        },
                        else => unreachable,
                    },
                }
            }
            try call.finishParams(isel);

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .clz => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = isel.air.typeOf(ty_op.operand, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideCount(res_vi.value, ty, "__clzei4", ty_op.operand);
                    break :unused;
                }
                switch (int_info.bits) {
                    0 => unreachable,
                    1...64 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.clzLimb(res_ra, int_info, src_mat.ra);
                        try src_mat.finish(isel);
                    },
                    65...128 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        var src_hi64_it = src_vi.field(ty, 8, 8);
                        const src_hi64_vi = try src_hi64_it.only(isel);
                        const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                        var src_lo64_it = src_vi.field(ty, 0, 8);
                        const src_lo64_vi = try src_lo64_it.only(isel);
                        const src_lo64_mat = try src_lo64_vi.?.matReg(isel);
                        const lo64_ra = try isel.allocIntReg();
                        defer isel.freeReg(lo64_ra);
                        const hi64_ra = try isel.allocIntReg();
                        defer isel.freeReg(hi64_ra);
                        try isel.emit(.csel(res_ra.w(), lo64_ra.w(), hi64_ra.w(), .eq));
                        try isel.emit(.add(lo64_ra.w(), lo64_ra.w(), .{ .immediate = @intCast(bits - 64) }));
                        try isel.emit(.subs(.xzr, src_hi64_mat.ra.x(), .{ .immediate = 0 }));
                        try isel.clzLimb(hi64_ra, .{ .signedness = int_info.signedness, .bits = bits - 64 }, src_hi64_mat.ra);
                        try isel.clzLimb(lo64_ra, .{ .signedness = .unsigned, .bits = 64 }, src_lo64_mat.ra);
                        try src_hi64_mat.finish(isel);
                        try src_lo64_mat.finish(isel);
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ctz => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = isel.air.typeOf(ty_op.operand, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideCount(res_vi.value, ty, "__ctzei4", ty_op.operand);
                    break :unused;
                }
                switch (int_info.bits) {
                    0 => unreachable,
                    1...64 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.ctzLimb(res_ra, int_info, src_mat.ra);
                        try src_mat.finish(isel);
                    },
                    65...128 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        var src_hi64_it = src_vi.field(ty, 8, 8);
                        const src_hi64_vi = try src_hi64_it.only(isel);
                        const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                        var src_lo64_it = src_vi.field(ty, 0, 8);
                        const src_lo64_vi = try src_lo64_it.only(isel);
                        const src_lo64_mat = try src_lo64_vi.?.matReg(isel);
                        const lo64_ra = try isel.allocIntReg();
                        defer isel.freeReg(lo64_ra);
                        const hi64_ra = try isel.allocIntReg();
                        defer isel.freeReg(hi64_ra);
                        try isel.emit(.csel(res_ra.w(), lo64_ra.w(), hi64_ra.w(), .ne));
                        try isel.emit(.add(hi64_ra.w(), hi64_ra.w(), .{ .immediate = 64 }));
                        try isel.emit(.subs(.xzr, src_lo64_mat.ra.x(), .{ .immediate = 0 }));
                        // The low limb is a full 64 bits; the high limb holds the top `bits - 64` bits, so
                        // its count stops there (zero counts as `bits`, not 128).
                        try isel.ctzLimb(hi64_ra, .{ .signedness = int_info.signedness, .bits = bits - 64 }, src_hi64_mat.ra);
                        try isel.ctzLimb(lo64_ra, .{ .signedness = .unsigned, .bits = 64 }, src_lo64_mat.ra);
                        try src_hi64_mat.finish(isel);
                        try src_lo64_mat.finish(isel);
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .popcount => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = isel.air.typeOf(ty_op.operand, ip);
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.helperIntBits(air_tag, ty, 64)) |_| {
                    try isel.wideCount(res_vi.value, ty, "__popcountei4", ty_op.operand);
                    break :unused;
                }

                const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                const src_vi = try isel.use(ty_op.operand);
                const src_mat = try src_vi.matReg(isel);
                const vec_ra = try isel.allocVecReg();
                defer isel.freeReg(vec_ra);
                try isel.emit(.umov(res_ra.w(), vec_ra.@"b[]"(0)));
                switch (int_info.bits) {
                    else => unreachable,
                    1...8 => {},
                    9...16 => try isel.emit(.addp(vec_ra.@"8b"(), vec_ra.@"8b"(), .{ .vector = vec_ra.@"8b"() })),
                    17...64 => try isel.emit(.addv(vec_ra.b(), vec_ra.@"8b"())),
                }
                try isel.emit(.cnt(vec_ra.@"8b"(), vec_ra.@"8b"()));
                switch (int_info.bits) {
                    else => unreachable,
                    1...31 => |bits| switch (int_info.signedness) {
                        .signed => {
                            try isel.emit(.fmov(vec_ra.s(), .{ .register = res_ra.w() }));
                            try isel.emit(.ubfm(res_ra.w(), src_mat.ra.w(), .{
                                .N = .word,
                                .immr = 0,
                                .imms = @intCast(bits - 1),
                            }));
                        },
                        .unsigned => try isel.emit(.fmov(vec_ra.s(), .{ .register = src_mat.ra.w() })),
                    },
                    32 => try isel.emit(.fmov(vec_ra.s(), .{ .register = src_mat.ra.w() })),
                    33...63 => |bits| switch (int_info.signedness) {
                        .signed => {
                            try isel.emit(.fmov(vec_ra.d(), .{ .register = res_ra.x() }));
                            try isel.emit(.ubfm(res_ra.x(), src_mat.ra.x(), .{
                                .N = .doubleword,
                                .immr = 0,
                                .imms = @intCast(bits - 1),
                            }));
                        },
                        .unsigned => try isel.emit(.fmov(vec_ra.d(), .{ .register = src_mat.ra.x() })),
                    },
                    64 => try isel.emit(.fmov(vec_ra.d(), .{ .register = src_mat.ra.x() })),
                }
                try src_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .byte_swap => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = ty_op.ty;
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (int_info.bits > 64) return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) });

                if (int_info.bits == 8) break :unused try res_vi.value.move(isel, ty_op.operand);
                const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                const src_vi = try isel.use(ty_op.operand);
                const src_mat = try src_vi.matReg(isel);
                switch (int_info.bits) {
                    else => unreachable,
                    16 => switch (int_info.signedness) {
                        .signed => {
                            try isel.emit(.sbfm(res_ra.w(), res_ra.w(), .{
                                .N = .word,
                                .immr = 32 - 16,
                                .imms = 32 - 1,
                            }));
                            try isel.emit(.rev(res_ra.w(), src_mat.ra.w()));
                        },
                        .unsigned => try isel.emit(.rev16(res_ra.w(), src_mat.ra.w())),
                    },
                    24 => {
                        switch (int_info.signedness) {
                            .signed => try isel.emit(.sbfm(res_ra.w(), res_ra.w(), .{
                                .N = .word,
                                .immr = 32 - 24,
                                .imms = 32 - 1,
                            })),
                            .unsigned => try isel.emit(.ubfm(res_ra.w(), res_ra.w(), .{
                                .N = .word,
                                .immr = 32 - 24,
                                .imms = 32 - 1,
                            })),
                        }
                        try isel.emit(.rev(res_ra.w(), src_mat.ra.w()));
                    },
                    32 => try isel.emit(.rev(res_ra.w(), src_mat.ra.w())),
                    40, 48, 56 => |bits| {
                        switch (int_info.signedness) {
                            .signed => try isel.emit(.sbfm(res_ra.x(), res_ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(64 - bits),
                                .imms = 64 - 1,
                            })),
                            .unsigned => try isel.emit(.ubfm(res_ra.x(), res_ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(64 - bits),
                                .imms = 64 - 1,
                            })),
                        }
                        try isel.emit(.rev(res_ra.x(), src_mat.ra.x()));
                    },
                    64 => try isel.emit(.rev(res_ra.x(), src_mat.ra.x())),
                }
                try src_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .bit_reverse => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = ty_op.ty;
                if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                const int_info = ty.intInfo(zcu);
                if (try isel.helperIntBits(air_tag, ty, 64)) |_| {
                    try isel.wideUnary(res_vi.value, ty, "__bitreverseei4", ty_op.operand);
                    break :unused;
                }

                const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                const src_vi = try isel.use(ty_op.operand);
                const src_mat = try src_vi.matReg(isel);
                switch (int_info.bits) {
                    else => unreachable,
                    1...31 => |bits| {
                        switch (int_info.signedness) {
                            .signed => try isel.emit(.sbfm(res_ra.w(), res_ra.w(), .{
                                .N = .word,
                                .immr = @intCast(32 - bits),
                                .imms = 32 - 1,
                            })),
                            .unsigned => try isel.emit(.ubfm(res_ra.w(), res_ra.w(), .{
                                .N = .word,
                                .immr = @intCast(32 - bits),
                                .imms = 32 - 1,
                            })),
                        }
                        try isel.emit(.rbit(res_ra.w(), src_mat.ra.w()));
                    },
                    32 => try isel.emit(.rbit(res_ra.w(), src_mat.ra.w())),
                    33...63 => |bits| {
                        switch (int_info.signedness) {
                            .signed => try isel.emit(.sbfm(res_ra.x(), res_ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(64 - bits),
                                .imms = 64 - 1,
                            })),
                            .unsigned => try isel.emit(.ubfm(res_ra.x(), res_ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(64 - bits),
                                .imms = 64 - 1,
                            })),
                        }
                        try isel.emit(.rbit(res_ra.x(), src_mat.ra.x()));
                    },
                    64 => try isel.emit(.rbit(res_ra.x(), src_mat.ra.x())),
                }
                try src_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .sqrt, .floor, .ceil, .round, .trunc_float => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const un_op = air.data(air.inst_index).un_op;
                const ty = isel.air.typeOf(un_op, ip);
                switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const src_vi = try isel.use(un_op);
                        const src_mat = try src_vi.matReg(isel);
                        const src_ra = if (need_fcvt) try isel.allocVecReg() else src_mat.ra;
                        defer if (need_fcvt) isel.freeReg(src_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt) continue :bits 32 else switch (air_tag) {
                                else => unreachable,
                                .sqrt => .fsqrt(res_ra.h(), src_ra.h()),
                                .floor => .frintm(res_ra.h(), src_ra.h()),
                                .ceil => .frintp(res_ra.h(), src_ra.h()),
                                .round => .frinta(res_ra.h(), src_ra.h()),
                                .trunc_float => .frintz(res_ra.h(), src_ra.h()),
                            },
                            32 => switch (air_tag) {
                                else => unreachable,
                                .sqrt => .fsqrt(res_ra.s(), src_ra.s()),
                                .floor => .frintm(res_ra.s(), src_ra.s()),
                                .ceil => .frintp(res_ra.s(), src_ra.s()),
                                .round => .frinta(res_ra.s(), src_ra.s()),
                                .trunc_float => .frintz(res_ra.s(), src_ra.s()),
                            },
                            64 => switch (air_tag) {
                                else => unreachable,
                                .sqrt => .fsqrt(res_ra.d(), src_ra.d()),
                                .floor => .frintm(res_ra.d(), src_ra.d()),
                                .ceil => .frintp(res_ra.d(), src_ra.d()),
                                .round => .frinta(res_ra.d(), src_ra.d()),
                                .trunc_float => .frintz(res_ra.d(), src_ra.d()),
                            },
                        });
                        if (need_fcvt) try isel.emit(.fcvt(src_ra.s(), src_mat.ra.h()));
                        try src_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (air_tag) {
                                else => unreachable,
                                .sqrt => switch (bits) {
                                    else => unreachable,
                                    16 => "__sqrth",
                                    32 => "sqrtf",
                                    64 => "sqrt",
                                    80 => "__sqrtx",
                                    128 => "sqrtf128",
                                },
                                .floor => switch (bits) {
                                    else => unreachable,
                                    16 => "__floorh",
                                    32 => "floorf",
                                    64 => "floor",
                                    80 => "__floorx",
                                    128 => "floorf128",
                                },
                                .ceil => switch (bits) {
                                    else => unreachable,
                                    16 => "__ceilh",
                                    32 => "ceilf",
                                    64 => "ceil",
                                    80 => "__ceilx",
                                    128 => "ceilf128",
                                },
                                .round => switch (bits) {
                                    else => unreachable,
                                    16 => "__roundh",
                                    32 => "roundf",
                                    64 => "round",
                                    80 => "__roundx",
                                    128 => "roundf128",
                                },
                                .trunc_float => switch (bits) {
                                    else => unreachable,
                                    16 => "__trunch",
                                    32 => "truncf",
                                    64 => "trunc",
                                    80 => "__truncx",
                                    128 => "truncf128",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 1, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(un_op);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.paramLiveOut(isel, src_vi, .v0),
                            80 => {
                                var src_hi16_it = src_vi.field(ty, 8, 8);
                                const src_hi16_vi = try src_hi16_it.only(isel);
                                try call.paramLiveOut(isel, src_hi16_vi.?, .r1);
                                var src_lo64_it = src_vi.field(ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try call.paramLiveOut(isel, src_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .sin, .cos, .tan, .exp, .exp2, .log, .log2, .log10 => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| {
                defer res_vi.value.deref(isel);

                const un_op = air.data(air.inst_index).un_op;
                const ty = isel.air.typeOf(un_op, ip);
                const bits = ty.floatBits(isel.target);
                try call.prepareReturn(isel);
                switch (bits) {
                    else => unreachable,
                    16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                    80 => {
                        var res_hi16_it = res_vi.value.field(ty, 8, 8);
                        const res_hi16_vi = try res_hi16_it.only(isel);
                        try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                        var res_lo64_it = res_vi.value.field(ty, 0, 8);
                        const res_lo64_vi = try res_lo64_it.only(isel);
                        try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                    },
                }
                try call.finishReturn(isel);

                try call.prepareCallee(isel);
                try call.softFloatReturn(isel, bits);
                try isel.global_relocs.append(gpa, .{
                    .name = switch (air_tag) {
                        else => unreachable,
                        .sin => switch (bits) {
                            else => unreachable,
                            16 => "__sinh",
                            32 => "sinf",
                            64 => "sin",
                            80 => "__sinx",
                            128 => "sinf128",
                        },
                        .cos => switch (bits) {
                            else => unreachable,
                            16 => "__cosh",
                            32 => "cosf",
                            64 => "cos",
                            80 => "__cosx",
                            128 => "cosf128",
                        },
                        .tan => switch (bits) {
                            else => unreachable,
                            16 => "__tanh",
                            32 => "tanf",
                            64 => "tan",
                            80 => "__tanx",
                            128 => "tanf128",
                        },
                        .exp => switch (bits) {
                            else => unreachable,
                            16 => "__exph",
                            32 => "expf",
                            64 => "exp",
                            80 => "__expx",
                            128 => "expf128",
                        },
                        .exp2 => switch (bits) {
                            else => unreachable,
                            16 => "__exp2h",
                            32 => "exp2f",
                            64 => "exp2",
                            80 => "__exp2x",
                            128 => "exp2f128",
                        },
                        .log => switch (bits) {
                            else => unreachable,
                            16 => "__logh",
                            32 => "logf",
                            64 => "log",
                            80 => "__logx",
                            128 => "logf128",
                        },
                        .log2 => switch (bits) {
                            else => unreachable,
                            16 => "__log2h",
                            32 => "log2f",
                            64 => "log2",
                            80 => "__log2x",
                            128 => "log2f128",
                        },
                        .log10 => switch (bits) {
                            else => unreachable,
                            16 => "__log10h",
                            32 => "log10f",
                            64 => "log10",
                            80 => "__log10x",
                            128 => "log10f128",
                        },
                    },
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.bl(0));
                try call.softFloatParams(isel, bits, 1, .r0);
                try call.finishCallee(isel);

                try call.prepareParams(isel);
                const src_vi = try isel.use(un_op);
                switch (bits) {
                    else => unreachable,
                    16, 32, 64, 128 => try call.paramLiveOut(isel, src_vi, .v0),
                    80 => {
                        var src_hi16_it = src_vi.field(ty, 8, 8);
                        const src_hi16_vi = try src_hi16_it.only(isel);
                        try call.paramLiveOut(isel, src_hi16_vi.?, .r1);
                        var src_lo64_it = src_vi.field(ty, 0, 8);
                        const src_lo64_vi = try src_lo64_it.only(isel);
                        try call.paramLiveOut(isel, src_lo64_vi.?, .r0);
                    },
                }
                try call.finishParams(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .abs => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const ty = ty_op.ty;
                if (!ty.isRuntimeFloat()) {
                    if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ air_tag, isel.fmtType(ty) });
                    if (try isel.wideIntBits(air_tag, ty)) |_| {
                        const src_ty = isel.air.typeOf(ty_op.operand, ip);
                        try res_vi.value.defAddr(isel, ty, .{}) orelse break :unused;
                        try isel.beginWideCall("__absei4", null);
                        try isel.wideArgs(res_vi.value, &.{
                            .result,
                            .{ .address = ty_op.operand },
                            .{ .imm = ty.intInfo(zcu).bits },
                            .{ .imm = isel.wideSigned(src_ty) },
                        });
                        break :unused;
                    }
                    switch (ty.intInfo(zcu).bits) {
                        0 => unreachable,
                        1...32 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.csneg(res_ra.w(), src_mat.ra.w(), src_mat.ra.w(), .pl));
                            try isel.emit(.subs(.wzr, src_mat.ra.w(), .{ .immediate = 0 }));
                            try src_mat.finish(isel);
                        },
                        33...64 => {
                            const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                            const src_vi = try isel.use(ty_op.operand);
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.csneg(res_ra.x(), src_mat.ra.x(), src_mat.ra.x(), .pl));
                            try isel.emit(.subs(.xzr, src_mat.ra.x(), .{ .immediate = 0 }));
                            try src_mat.finish(isel);
                        },
                        65...128 => {
                            var res_hi64_it = res_vi.value.field(ty, 8, 8);
                            const res_hi64_vi = try res_hi64_it.only(isel);
                            const res_hi64_ra = try res_hi64_vi.?.defReg(isel);
                            var res_lo64_it = res_vi.value.field(ty, 0, 8);
                            const res_lo64_vi = try res_lo64_it.only(isel);
                            const res_lo64_ra = res_lo64_ra: {
                                // A half that only has a stack slot gets a register that is free again already:
                                // the other half must not get the same one.
                                const res_hi64_lock: RegLock = if (res_hi64_ra) |ra| isel.tryLockReg(ra) else .empty;
                                defer res_hi64_lock.unlock(isel);
                                break :res_lo64_ra try res_lo64_vi.?.defReg(isel);
                            };
                            if (res_hi64_ra == null and res_lo64_ra == null) break :unused;
                            const src_ty = isel.air.typeOf(ty_op.operand, ip);
                            const src_vi = try isel.use(ty_op.operand);
                            var src_hi64_it = src_vi.field(src_ty, 8, 8);
                            const src_hi64_vi = try src_hi64_it.only(isel);
                            const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                            var src_lo64_it = src_vi.field(src_ty, 0, 8);
                            const src_lo64_vi = try src_lo64_it.only(isel);
                            const src_lo64_mat = try src_lo64_vi.?.matReg(isel);
                            const lo64_ra = try isel.allocIntReg();
                            defer isel.freeReg(lo64_ra);
                            const hi64_ra, const mask_ra = alloc_ras: {
                                const res_lo64_lock: RegLock = if (res_lo64_ra) |res_ra| isel.tryLockReg(res_ra) else .empty;
                                defer res_lo64_lock.unlock(isel);
                                break :alloc_ras .{ try isel.allocIntReg(), try isel.allocIntReg() };
                            };
                            defer {
                                isel.freeReg(hi64_ra);
                                isel.freeReg(mask_ra);
                            }
                            if (res_hi64_ra) |res_ra| try isel.emit(.sbc(res_ra.x(), hi64_ra.x(), mask_ra.x()));
                            try isel.emit(.subs(
                                if (res_lo64_ra) |res_ra| res_ra.x() else .xzr,
                                lo64_ra.x(),
                                .{ .register = mask_ra.x() },
                            ));
                            if (res_hi64_ra) |_| try isel.emit(.eor(hi64_ra.x(), src_hi64_mat.ra.x(), .{ .register = mask_ra.x() }));
                            try isel.emit(.eor(lo64_ra.x(), src_lo64_mat.ra.x(), .{ .register = mask_ra.x() }));
                            try isel.emit(.sbfm(mask_ra.x(), src_hi64_mat.ra.x(), .{
                                .N = .doubleword,
                                .immr = 64 - 1,
                                .imms = 64 - 1,
                            }));
                            try src_lo64_mat.finish(isel);
                            try src_hi64_mat.finish(isel);
                        },
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(ty) }),
                    }
                } else switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        if (isel.target.cpu.has(.aarch64, .fullfp16)) {
                            try isel.emit(.fabs(res_ra.h(), src_mat.ra.h()));
                        } else {
                            // With a constant it only changes its own register.
                            try isel.emit(.bic(res_ra.@"4h"(), res_ra.@"4h"(), .{ .shifted_immediate = .{
                                .immediate = 0b10000000,
                                .lsl = 8,
                            } }));
                            if (res_ra != src_mat.ra) try isel.emit(.orr(res_ra.@"8b"(), src_mat.ra.@"8b"(), .{ .register = src_mat.ra.@"8b"() }));
                        }
                        try src_mat.finish(isel);
                    },
                    32 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(.fabs(res_ra.s(), src_mat.ra.s()));
                        try src_mat.finish(isel);
                    },
                    64 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(.fabs(res_ra.d(), src_mat.ra.d()));
                        try src_mat.finish(isel);
                    },
                    80 => {
                        const src_vi = try isel.use(ty_op.operand);
                        var res_hi16_it = res_vi.value.field(ty, 8, 8);
                        const res_hi16_vi = try res_hi16_it.only(isel);
                        if (try res_hi16_vi.?.defReg(isel)) |res_hi16_ra| {
                            var src_hi16_it = src_vi.field(ty, 8, 8);
                            const src_hi16_vi = try src_hi16_it.only(isel);
                            const src_hi16_mat = try src_hi16_vi.?.matReg(isel);
                            try isel.emit(.@"and"(res_hi16_ra.w(), src_hi16_mat.ra.w(), .{ .immediate = .{
                                .N = .word,
                                .immr = 0,
                                .imms = 15 - 1,
                            } }));
                            try src_hi16_mat.finish(isel);
                        }
                        var res_lo64_it = res_vi.value.field(ty, 0, 8);
                        const res_lo64_vi = try res_lo64_it.only(isel);
                        if (try res_lo64_vi.?.defReg(isel)) |res_lo64_ra| {
                            var src_lo64_it = src_vi.field(ty, 0, 8);
                            const src_lo64_vi = try src_lo64_it.only(isel);
                            try src_lo64_vi.?.liveOut(isel, res_lo64_ra);
                        }
                    },
                    128 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        const neg_zero_ra = try isel.allocVecReg();
                        defer isel.freeReg(neg_zero_ra);
                        try isel.emit(.bic(res_ra.@"16b"(), src_mat.ra.@"16b"(), .{ .register = neg_zero_ra.@"16b"() }));
                        try isel.literals.appendNTimes(gpa, 0, -%isel.literals.items.len % 4);
                        try isel.literal_relocs.append(gpa, .{
                            .label = @intCast(isel.instructions.items.len),
                        });
                        try isel.emit(.ldr(neg_zero_ra.q(), .{
                            .literal = @intCast((isel.instructions.items.len + 1 + isel.literals.items.len) << 2),
                        }));
                        try isel.emitLiteral(&(@as([15]u8, @splat(0)) ++ .{0x80}));
                        try src_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .neg, .neg_optimized => {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const un_op = air.data(air.inst_index).un_op;
                const ty = isel.air.typeOf(un_op, ip);
                switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(un_op);
                        const src_mat = try src_vi.matReg(isel);
                        if (isel.target.cpu.has(.aarch64, .fullfp16)) {
                            try isel.emit(.fneg(res_ra.h(), src_mat.ra.h()));
                        } else {
                            const neg_zero_ra = try isel.allocVecReg();
                            defer isel.freeReg(neg_zero_ra);
                            try isel.emit(.eor(res_ra.@"8b"(), src_mat.ra.@"8b"(), .{ .register = neg_zero_ra.@"8b"() }));
                            try isel.emit(.movi(neg_zero_ra.@"4h"(), 0b10000000, .{ .lsl = 8 }));
                        }
                        try src_mat.finish(isel);
                    },
                    32 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(un_op);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(.fneg(res_ra.s(), src_mat.ra.s()));
                        try src_mat.finish(isel);
                    },
                    64 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(un_op);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(.fneg(res_ra.d(), src_mat.ra.d()));
                        try src_mat.finish(isel);
                    },
                    80 => {
                        const src_vi = try isel.use(un_op);
                        var res_hi16_it = res_vi.value.field(ty, 8, 8);
                        const res_hi16_vi = try res_hi16_it.only(isel);
                        if (try res_hi16_vi.?.defReg(isel)) |res_hi16_ra| {
                            var src_hi16_it = src_vi.field(ty, 8, 8);
                            const src_hi16_vi = try src_hi16_it.only(isel);
                            const src_hi16_mat = try src_hi16_vi.?.matReg(isel);
                            try isel.emit(.eor(res_hi16_ra.w(), src_hi16_mat.ra.w(), .{ .immediate = .{
                                .N = .word,
                                .immr = 32 - 15,
                                .imms = 1 - 1,
                            } }));
                            try src_hi16_mat.finish(isel);
                        }
                        var res_lo64_it = res_vi.value.field(ty, 0, 8);
                        const res_lo64_vi = try res_lo64_it.only(isel);
                        if (try res_lo64_vi.?.defReg(isel)) |res_lo64_ra| {
                            var src_lo64_it = src_vi.field(ty, 0, 8);
                            const src_lo64_vi = try src_lo64_it.only(isel);
                            try src_lo64_vi.?.liveOut(isel, res_lo64_ra);
                        }
                    },
                    128 => {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(un_op);
                        const src_mat = try src_vi.matReg(isel);
                        const neg_zero_ra = try isel.allocVecReg();
                        defer isel.freeReg(neg_zero_ra);
                        try isel.emit(.eor(res_ra.@"16b"(), src_mat.ra.@"16b"(), .{ .register = neg_zero_ra.@"16b"() }));
                        try isel.literals.appendNTimes(gpa, 0, -%isel.literals.items.len % 4);
                        try isel.literal_relocs.append(gpa, .{
                            .label = @intCast(isel.instructions.items.len),
                        });
                        try isel.emit(.ldr(neg_zero_ra.q(), .{
                            .literal = @intCast((isel.instructions.items.len + 1 + isel.literals.items.len) << 2),
                        }));
                        try isel.emitLiteral(&(@as([15]u8, @splat(0)) ++ .{0x80}));
                        try src_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .cmp_lt, .cmp_lte, .cmp_eq, .cmp_gte, .cmp_gt, .cmp_neq => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ty = isel.air.typeOf(bin_op.lhs, ip);
                switch (ip.indexToKey(ty.toIntern())) {
                    else => {},
                    .opt_type => |payload_ty| switch (air_tag) {
                        else => unreachable,
                        .cmp_eq, .cmp_neq => if (!ty.optionalReprIsPayload(zcu) and
                            ZigType.abiSize(.fromInterned(payload_ty), zcu) <= 8)
                        {
                            const lhs_vi = try isel.use(bin_op.lhs);
                            const rhs_vi = try isel.use(bin_op.rhs);
                            const payload_size = ZigType.abiSize(.fromInterned(payload_ty), zcu);
                            if (payload_size == 0) {
                                // Only the has-value flags exist.
                                var lhs_flag_it = lhs_vi.field(ty, 0, 1);
                                const lhs_flag_vi = try lhs_flag_it.only(isel);
                                var rhs_flag_it = rhs_vi.field(ty, 0, 1);
                                const rhs_flag_vi = try rhs_flag_it.only(isel);
                                _ = try isel.cmp(
                                    try res_vi.value.defReg(isel) orelse break :unused,
                                    .bool,
                                    lhs_flag_vi.?,
                                    air_tag.toCmpOp().?,
                                    rhs_flag_vi.?,
                                );
                                break :unused;
                            }
                            var lhs_payload_part_it = lhs_vi.field(ty, 0, payload_size);
                            const lhs_payload_part_vi = try lhs_payload_part_it.only(isel);
                            var rhs_payload_part_it = rhs_vi.field(ty, 0, payload_size);
                            const rhs_payload_part_vi = try rhs_payload_part_it.only(isel);
                            const cmp_info = try isel.cmp(
                                try res_vi.value.defReg(isel) orelse break :unused,
                                .fromInterned(payload_ty),
                                lhs_payload_part_vi.?,
                                air_tag.toCmpOp().?,
                                rhs_payload_part_vi.?,
                            );
                            try isel.emit(.@"b."(
                                .vc,
                                @intCast((isel.instructions.items.len + 1 - cmp_info.cset_label) << 2),
                            ));
                            var lhs_has_value_part_it = lhs_vi.field(ty, payload_size, 1);
                            const lhs_has_value_part_vi = try lhs_has_value_part_it.only(isel);
                            const lhs_has_value_part_mat = try lhs_has_value_part_vi.?.matReg(isel);
                            var rhs_has_value_part_it = rhs_vi.field(ty, payload_size, 1);
                            const rhs_has_value_part_vi = try rhs_has_value_part_it.only(isel);
                            const rhs_has_value_part_mat = try rhs_has_value_part_vi.?.matReg(isel);
                            try isel.emit(.ccmp(
                                lhs_has_value_part_mat.ra.w(),
                                .{ .register = rhs_has_value_part_mat.ra.w() },
                                .{ .n = false, .z = false, .c = false, .v = true },
                                .eq,
                            ));
                            try isel.emit(.ands(
                                .wzr,
                                lhs_has_value_part_mat.ra.w(),
                                .{ .register = rhs_has_value_part_mat.ra.w() },
                            ));
                            try rhs_has_value_part_mat.finish(isel);
                            try lhs_has_value_part_mat.finish(isel);
                            break :unused;
                        },
                    },
                }
                if (try isel.wideIntBits(air_tag, ty)) |_| {
                    try isel.wideCompare(res_vi.value, ty, air_tag.toCmpOp().?, bin_op.lhs, bin_op.rhs);
                    break :unused;
                }
                _ = try isel.cmp(
                    try res_vi.value.defReg(isel) orelse break :unused,
                    ty,
                    try isel.use(bin_op.lhs),
                    air_tag.toCmpOp().?,
                    try isel.use(bin_op.rhs),
                );
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .dbg_stmt => {
            if (isel.wants_marks) {
                const dbg_stmt = air.data(air.inst_index).dbg_stmt;
                try isel.mark(.{ .stmt = .{ .line = dbg_stmt.line, .column = dbg_stmt.column } });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .dbg_empty_stmt => {
            try isel.emit(.nop());
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => |air_tag| {
            if (isel.wants_marks) try isel.markVariable(air.inst_index, air_tag);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .is_null, .is_non_null => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |is_vi| unused: {
                defer is_vi.value.deref(isel);
                const is_ra = try is_vi.value.defReg(isel) orelse break :unused;

                const un_op = air.data(air.inst_index).un_op;
                const opt_ty = isel.air.typeOf(un_op, ip);
                const payload_ty = opt_ty.optionalChild(zcu);
                const payload_size = payload_ty.abiSize(zcu);
                const has_value_offset, const has_value_size = if (!opt_ty.optionalReprIsPayload(zcu))
                    .{ payload_size, 1 }
                else if (payload_ty.isSlice(zcu))
                    .{ 0, 8 }
                else
                    .{ 0, payload_size };

                try isel.emit(.csinc(is_ra.w(), .wzr, .wzr, .invert(switch (air_tag) {
                    else => unreachable,
                    .is_null => .eq,
                    .is_non_null => .ne,
                })));
                const opt_vi = try isel.use(un_op);
                // A large non-payload optional (payload > 8 bytes) is memory-resident and
                // has no register decomposition, so load the 1-byte has-value flag through
                // the optional's address. Smaller optionals keep a register decomposition
                // (`[0, payload][payload, 1]`) whose flag part is read directly below.
                if (!opt_ty.optionalReprIsPayload(zcu) and payload_size > 8) {
                    const flag_ra = try isel.allocIntReg();
                    defer isel.freeReg(flag_ra);
                    const opt_addr_ra = try isel.allocIntReg();
                    defer isel.freeReg(opt_addr_ra);
                    try isel.emit(.subs(.wzr, flag_ra.w(), .{ .immediate = 0 }));
                    try isel.loadReg(flag_ra, 1, .unsigned, opt_addr_ra, @intCast(has_value_offset));
                    try opt_vi.address(isel, 0, opt_addr_ra);
                    break :unused;
                }
                var has_value_part_it = opt_vi.field(opt_ty, has_value_offset, has_value_size);
                const has_value_part_vi = try has_value_part_it.only(isel);
                const has_value_part_mat = try has_value_part_vi.?.matReg(isel);
                try isel.emit(switch (has_value_size) {
                    else => unreachable,
                    1...4 => .subs(.wzr, has_value_part_mat.ra.w(), .{ .immediate = 0 }),
                    5...8 => .subs(.xzr, has_value_part_mat.ra.x(), .{ .immediate = 0 }),
                });
                try has_value_part_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .is_null_ptr, .is_non_null_ptr => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |is_vi| unused: {
                defer is_vi.value.deref(isel);
                const is_ra = try is_vi.value.defReg(isel) orelse break :unused;
                const operand = air.data(air.inst_index).un_op;
                const ptr_ty = isel.air.typeOf(operand, ip);
                const opt_ty = ptr_ty.childType(zcu);
                const payload_ty = opt_ty.optionalChild(zcu);
                const payload_size = payload_ty.abiSize(zcu);
                const flag_offset: u64 = if (opt_ty.optionalReprIsPayload(zcu)) 0 else payload_size;
                const flag_size: u64 = if (!opt_ty.optionalReprIsPayload(zcu)) 1 else if (payload_ty.isSlice(zcu)) 8 else payload_size;
                const ptr_vi = try isel.use(operand);
                const ptr_mat = try ptr_vi.matReg(isel);
                const flag_ra = try isel.allocIntReg();
                defer isel.freeReg(flag_ra);
                try isel.emit(.csinc(is_ra.w(), .wzr, .wzr, .invert(if (air_tag == .is_null_ptr) .eq else .ne)));
                try isel.emit(if (flag_size <= 4)
                    .subs(.wzr, flag_ra.w(), .{ .immediate = 0 })
                else
                    .subs(.xzr, flag_ra.x(), .{ .immediate = 0 }));
                try isel.loadReg(flag_ra, flag_size, .unsigned, ptr_mat.ra, flag_offset);
                try ptr_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .is_err_ptr, .is_non_err_ptr => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |is_vi| unused: {
                defer is_vi.value.deref(isel);
                const is_ra = try is_vi.value.defReg(isel) orelse break :unused;
                const operand = air.data(air.inst_index).un_op;
                const error_union_ty = isel.air.typeOf(operand, ip).childType(zcu);
                const ptr_vi = try isel.use(operand);
                const ptr_mat = try ptr_vi.matReg(isel);
                const error_ra = try isel.allocIntReg();
                defer isel.freeReg(error_ra);
                try isel.emit(.csinc(is_ra.w(), .wzr, .wzr, .invert(if (air_tag == .is_err_ptr) .ne else .eq)));
                try isel.emit(.subs(.wzr, error_ra.w(), .{ .immediate = 0 }));
                try isel.loadReg(
                    error_ra,
                    error_union_ty.errorUnionSet(zcu).abiSize(zcu),
                    .unsigned,
                    ptr_mat.ra,
                    @intCast(codegen.errUnionErrorOffset(error_union_ty.errorUnionPayload(zcu), zcu)),
                );
                try ptr_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .freeze => {
            // The bits as they are now; what matters is that every reader gets the same.
            const un_op = air.data(air.inst_index).un_op;
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty = isel.air.typeOf(un_op, ip);
                const info: std.lang.Type.Int = if (ty.toIntern() == .bool_type)
                    .{ .signedness = .unsigned, .bits = 1 }
                else if (ty.isAbiInt(zcu))
                    ty.intInfo(zcu)
                else
                    .{ .signedness = .unsigned, .bits = 0 };
                const bits = info.bits;
                if (bits == 0 or bits > 64 or bits == 8 * ty.abiSize(zcu)) {
                    try dst_vi.value.move(isel, un_op);
                    break :unused;
                }
                // One of the type's values: nothing stray above its bits.
                const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                const src_vi = try isel.use(un_op);
                const src_mat = try src_vi.matReg(isel);
                const mask: codegen.aarch64.encoding.Instruction.DataProcessingImmediate.Bitmask = .{
                    .N = if (bits <= 32) .word else .doubleword,
                    .immr = 0,
                    .imms = @intCast(bits - 1),
                };
                const dst_reg = if (bits <= 32) dst_ra.w() else dst_ra.x();
                const src_reg = if (bits <= 32) src_mat.ra.w() else src_mat.ra.x();
                try isel.emit(switch (info.signedness) {
                    .signed => .sbfm(dst_reg, src_reg, mask),
                    .unsigned => .ubfm(dst_reg, src_reg, mask),
                });
                try src_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .is_err, .is_non_err => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |is_vi| unused: {
                defer is_vi.value.deref(isel);
                const is_ra = try is_vi.value.defReg(isel) orelse break :unused;

                const un_op = air.data(air.inst_index).un_op;
                const error_union_ty = isel.air.typeOf(un_op, ip);
                const error_union_info = ip.indexToKey(error_union_ty.toIntern()).error_union_type;
                const error_set_ty: ZigType = .fromInterned(error_union_info.error_set_type);
                const payload_ty: ZigType = .fromInterned(error_union_info.payload_type);
                const error_set_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                const error_set_size = error_set_ty.abiSize(zcu);

                try isel.emit(.csinc(is_ra.w(), .wzr, .wzr, .invert(switch (air_tag) {
                    else => unreachable,
                    .is_err => .ne,
                    .is_non_err => .eq,
                })));
                const error_union_vi = try isel.use(un_op);
                var error_set_part_it = error_union_vi.field(error_union_ty, error_set_offset, error_set_size);
                const error_set_part_vi = try error_set_part_it.only(isel);
                const error_set_part_mat = try error_set_part_vi.?.matReg(isel);
                try isel.emit(.ands(.wzr, error_set_part_mat.ra.w(), .{ .immediate = .{
                    .N = .word,
                    .immr = 0,
                    .imms = @intCast(8 * error_set_size - 1),
                } }));
                try error_set_part_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .load => {
            const ty_op = air.data(air.inst_index).ty_op;
            const ptr_ty = isel.air.typeOf(ty_op.operand, ip);
            const ptr_info = ptr_ty.ptrInfo(zcu);
            if (ptr_info.flags.vector_index != .none) {
                // A pointer to a vector element (`&v[1]`, `v[i] = x` with a comptime index) points at
                // the vector; the element index is part of its type.
                if (ptr_info.flags.is_volatile) _ = try isel.use(air.inst_index.toRef());
                if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                    defer dst_vi.value.deref(isel);
                    const vec_ty = try isel.pt.vectorType(.{ .len = ptr_info.packed_offset.host_size, .child = ptr_info.child });
                    const index_ref: Air.Inst.Ref = .fromValue(try isel.pt.intValue(.usize, @backingInt(ptr_info.flags.vector_index)));
                    try isel.vecElemVal(.load, dst_vi.value, vec_ty, .{ .pointer = ty_op.operand }, index_ref) orelse break :unused;
                }
                break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
            }
            // Packed load: read the whole host container, then extract the
            // field bits [bit_offset, +field_bits) via UBFM/SBFM. Handled here
            // for host containers <= 8 bytes and fields <= 64 bits.
            const packed_ok = ptr_info.packed_offset.host_size > 0 and
                ptr_info.packed_offset.host_size <= 8 and
                ty_op.ty.bitSize(zcu) >= 1 and ty_op.ty.bitSize(zcu) <= 64 and
                ptr_info.packed_offset.bit_offset + ty_op.ty.bitSize(zcu) <=
                    @as(u64, ptr_info.packed_offset.host_size) * 8 and
                ip.zigTypeTag(ptr_info.child) != .@"union";
            if (ptr_info.packed_offset.host_size > 0 and !packed_ok)
                return isel.fail("packed load", .{});
            // A volatile load must be emitted even when its result is unused, so
            // force a use of the load itself first. Doing this *before* the
            // `fetchRemove` below ensures the ref this adds is consumed by the same
            // definition handler; doing it afterwards would re-insert the value into
            // `live_values` with a ref that is never balanced (leaked value).
            if (ptr_info.flags.is_volatile) _ = try isel.use(air.inst_index.toRef());
            if (packed_ok) {
                if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused_packed: {
                    defer dst_vi.value.deref(isel);
                    const host_size: u64 = ptr_info.packed_offset.host_size;
                    const field_bits = ty_op.ty.bitSize(zcu);
                    const bit_off: u64 = ptr_info.packed_offset.bit_offset;
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused_packed;
                    const ptr_vi = try isel.use(ty_op.operand);
                    const ptr_mat = try ptr_vi.matReg(isel);
                    const signed = ty_op.ty.isAbiInt(zcu) and ty_op.ty.intInfo(zcu).signedness == .signed;
                    const lsb: u6 = @intCast(bit_off);
                    const imms: u6 = @intCast(bit_off + field_bits - 1);
                    // Emit is prepend-order: the extract runs after the load.
                    if (host_size > 4) {
                        try isel.emit(if (signed)
                            .sbfm(dst_ra.x(), dst_ra.x(), .{ .N = .doubleword, .immr = lsb, .imms = imms })
                        else
                            .ubfm(dst_ra.x(), dst_ra.x(), .{ .N = .doubleword, .immr = lsb, .imms = imms }));
                    } else {
                        try isel.emit(if (signed)
                            .sbfm(dst_ra.w(), dst_ra.w(), .{ .N = .word, .immr = lsb, .imms = imms })
                        else
                            .ubfm(dst_ra.w(), dst_ra.w(), .{ .N = .word, .immr = lsb, .imms = imms }));
                    }
                    try isel.loadReg(dst_ra, host_size, .unsigned, ptr_mat.ra, 0);
                    try ptr_mat.finish(isel);
                }
                if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
            } else if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const size = dst_vi.value.size(isel);
                const loaded_ty = ZigType.fromInterned(ptr_info.child);
                // Non-payload optionals have no register decomposition, so load them
                // wholesale via `memcpy` like unions and oversized aggregates.
                if (isel.loadsViaRegisters(loaded_ty, size)) {
                    const ptr_vi = try isel.use(ty_op.operand);
                    const ptr_mat = try ptr_vi.matReg(isel);
                    _ = try dst_vi.value.load(isel, ty_op.ty, ptr_mat.ra, .{
                        .@"volatile" = ptr_info.flags.is_volatile,
                        // A store to one field of a bitpack container keeps the bits above the container
                        // as they were, and those are stray when it started out undefined.
                        .wrap = switch (loaded_ty.zigTypeTag(zcu)) {
                            .@"struct", .@"union" => if (loaded_ty.isAbiInt(zcu)) loaded_ty.intInfo(zcu) else null,
                            else => null,
                        },
                    });
                    try ptr_mat.finish(isel);
                } else {
                    try dst_vi.value.defAddr(isel, .fromInterned(ptr_info.child), .{}) orelse break :unused;

                    try call.prepareReturn(isel);
                    try call.finishReturn(isel);

                    try call.prepareCallee(isel);
                    try isel.global_relocs.append(gpa, .{
                        .name = "memcpy",
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    });
                    try isel.emit(.bl(0));
                    try call.finishCallee(isel);

                    try call.prepareParams(isel);
                    const ptr_vi = try isel.use(ty_op.operand);
                    try isel.movImmediate(.x2, size);
                    try call.paramLiveOut(isel, ptr_vi, .r1);
                    try call.paramAddress(isel, dst_vi.value, .r0);
                    try call.finishParams(isel);
                }
            }

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ret, .ret_safe => {
            assert(isel.blocks.keys()[0] == Block.main);
            try isel.blocks.values()[0].branch(isel);
            if (isel.live_values.get(Block.main)) |ret_vi| {
                const un_op = air.data(air.inst_index).un_op;
                const src_vi = try isel.use(un_op);
                switch (ret_vi.parent(isel)) {
                    .unallocated, .stack_slot => if (ret_vi.hint(isel)) |ret_ra| {
                        try src_vi.liveOut(isel, ret_ra);
                    } else {
                        var ret_part_it = ret_vi.parts(isel);
                        var src_part_it = src_vi.parts(isel);
                        if (src_part_it.only()) |_| {
                            try isel.values.ensureUnusedCapacity(gpa, ret_part_it.remaining);
                            src_vi.setParts(isel, ret_part_it.remaining);
                            while (ret_part_it.next()) |ret_part_vi| {
                                const src_part_vi = src_vi.addPart(
                                    isel,
                                    ret_part_vi.get(isel).offset_from_parent,
                                    ret_part_vi.size(isel),
                                );
                                switch (ret_part_vi.signedness(isel)) {
                                    .signed => src_part_vi.setSignedness(isel, .signed),
                                    .unsigned => {},
                                }
                                if (ret_part_vi.isVector(isel)) src_part_vi.setIsVector(isel);
                            }
                            ret_part_it = ret_vi.parts(isel);
                            src_part_it = src_vi.parts(isel);
                        }
                        // The parts of the operand must line up with the ABI parts of the return value:
                        // they are paired by index below.
                        const parts_match = parts_match: {
                            var ret_check_it = ret_part_it;
                            var src_check_it = src_part_it;
                            if (ret_check_it.remaining != src_check_it.remaining) break :parts_match false;
                            while (ret_check_it.next()) |ret_part_vi| {
                                const src_part_vi = src_check_it.next().?;
                                if (ret_part_vi.get(isel).offset_from_parent != src_part_vi.get(isel).offset_from_parent or
                                    ret_part_vi.size(isel) != src_part_vi.size(isel)) break :parts_match false;
                            }
                            break :parts_match true;
                        };
                        if (parts_match) {
                            while (ret_part_it.next()) |ret_part_vi| {
                                const src_part_vi = src_part_it.next().?;
                                try src_part_vi.liveOut(isel, ret_part_vi.hint(isel).?);
                            }
                        } else {
                            // The operand was split before this `ret` was reached, and not into the return
                            // registers: a use that follows an early `return value` in the source is selected
                            // first and splits the value by its type (`error{..}!?S` into payload, flag and
                            // error, where x1 returns the flag and the error together). Take each register's
                            // bytes from the operand's part when one covers exactly that region, otherwise
                            // from the operand's memory image, as a call does for its arguments.
                            //
                            // Loading a region needs a scratch register for its address, and the code of a
                            // later return register runs before the code of an earlier one: keep every
                            // return register reserved until all of them are defined.
                            const ret_ty = isel.air.typeOf(un_op, ip);
                            var reserve_it = ret_part_it;
                            while (reserve_it.next()) |ret_part_vi| {
                                const ret_ra = ret_part_vi.hint(isel).?;
                                assert(try isel.fill(ret_ra));
                                _ = isel.lockReg(ret_ra);
                            }
                            var region_it = ret_part_it;
                            while (region_it.next()) |ret_part_vi| {
                                const ret_ra = ret_part_vi.hint(isel).?;
                                const ret_part_offset, const ret_part_size = ret_part_vi.position(isel);
                                var src_field_it = src_vi.field(ret_ty, ret_part_offset, ret_part_size);
                                const src_field_vi = try src_field_it.onlyOrNull(isel);
                                isel.freeReg(ret_ra);
                                if (src_field_vi != null and src_field_vi.?.coversRegion(isel, src_vi, ret_part_offset, ret_part_size))
                                    try src_field_vi.?.liveOut(isel, ret_ra)
                                else
                                    try src_vi.liveOutRegion(isel, ret_part_offset, ret_part_size, ret_part_vi.signedness(isel), ret_ra);
                                const ret_live_vi = isel.live_registers.getPtr(ret_ra);
                                if (ret_live_vi.* == .free) ret_live_vi.* = .allocating;
                            }
                            while (ret_part_it.next()) |ret_part_vi| {
                                const ret_live_vi = isel.live_registers.getPtr(ret_part_vi.hint(isel).?);
                                if (ret_live_vi.* == .allocating) ret_live_vi.* = .free;
                            }
                        }
                    },
                    .value, .constant => unreachable,
                    .address => |address_vi| {
                        const ret_size = src_vi.size(isel);
                        const ret_ty = isel.air.typeOf(un_op, ip);
                        // A non-payload optional has no register decomposition, so it is
                        // returned into the caller's sret buffer via `memcpy` like a large
                        // aggregate rather than register stores.
                        const ret_needs_memcpy = ret_size > Value.max_parts or
                            (ret_ty.zigTypeTag(zcu) == .optional and !ret_ty.optionalReprIsPayload(zcu));
                        if (ret_needs_memcpy) {
                            // A large indirect (sret) return is copied into the caller's
                            // result buffer with `memcpy` rather than register stores.
                            try call.prepareReturn(isel);
                            try call.finishReturn(isel);
                            try call.prepareCallee(isel);
                            try isel.global_relocs.append(gpa, .{
                                .name = "memcpy",
                                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                            });
                            try isel.emit(.bl(0));
                            try call.finishCallee(isel);
                            try call.prepareParams(isel);
                            try isel.movImmediate(.x2, ret_size);
                            try call.paramAddress(isel, src_vi, .r1);
                            try call.paramLiveOut(isel, address_vi, .r0);
                            try call.finishParams(isel);
                        } else {
                            const ptr_mat = try address_vi.matReg(isel);
                            try src_vi.store(isel, isel.air.typeOf(un_op, ip), ptr_mat.ra, .{});
                            try ptr_mat.finish(isel);
                        }
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ret_load => {
            const un_op = air.data(air.inst_index).un_op;
            const ptr_ty = isel.air.typeOf(un_op, ip);
            const ptr_info = ptr_ty.ptrInfo(zcu);
            if (ptr_info.packed_offset.host_size > 0) return isel.fail("packed load", .{});

            assert(isel.blocks.keys()[0] == Block.main);
            try isel.blocks.values()[0].branch(isel);
            if (isel.live_values.get(Block.main)) |ret_vi| switch (ret_vi.parent(isel)) {
                .unallocated, .stack_slot => {
                    var ret_part_it: Value.PartIterator = if (ret_vi.hint(isel)) |_| .initOne(ret_vi) else ret_vi.parts(isel);
                    while (ret_part_it.next()) |ret_part_vi| try ret_part_vi.liveOut(isel, ret_part_vi.hint(isel).?);
                    const ptr_vi = try isel.use(un_op);
                    const ptr_mat = try ptr_vi.matReg(isel);
                    _ = try ret_vi.load(isel, .fromInterned(ptr_info.child), ptr_mat.ra, .{});
                    try ptr_mat.finish(isel);
                },
                .value, .constant => unreachable,
                .address => {},
            };
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .store, .store_safe, .atomic_store_unordered => |air_tag| {
            const bin_op = air.data(air.inst_index).bin_op;
            const ptr_ty = isel.air.typeOf(bin_op.lhs, ip);
            const ptr_info = ptr_ty.ptrInfo(zcu);
            if (ptr_info.flags.vector_index != .none) {
                const vec_ty = try isel.pt.vectorType(.{ .len = ptr_info.packed_offset.host_size, .child = ptr_info.child });
                const index_ref: Air.Inst.Ref = .fromValue(try isel.pt.intValue(.usize, @backingInt(ptr_info.flags.vector_index)));
                try isel.vecStoreElem(vec_ty, bin_op.lhs, index_ref, bin_op.rhs);
                break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
            }
            if (ptr_info.packed_offset.host_size > 0) return isel.fail("packed store", .{});
            if (bin_op.rhs.toInterned()) |rhs_val| if (ip.isUndef(rhs_val)) {
                const undef_size = isel.air.typeOf(bin_op.rhs, ip).abiSize(zcu);
                if (air_tag == .store_safe and undef_size != 0) {
                    // Undefined memory reads as 0xaa in the safe modes.
                    try call.prepareReturn(isel);
                    try call.finishReturn(isel);

                    try call.prepareCallee(isel);
                    try isel.global_relocs.append(gpa, .{
                        .name = "memset",
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    });
                    try isel.emit(.bl(0));
                    try call.finishCallee(isel);

                    try call.prepareParams(isel);
                    const undef_ptr_vi = try isel.use(bin_op.lhs);
                    try isel.movImmediate(.x2, undef_size);
                    try isel.movImmediate(.w1, 0xaa);
                    try call.paramLiveOut(isel, undef_ptr_vi, .r0);
                    try call.finishParams(isel);
                }
                break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
            };

            const src_vi = try isel.use(bin_op.rhs);
            const size = src_vi.size(isel);
            const stored_ty = ZigType.fromInterned(ptr_info.child);
            // Non-payload optionals have no register decomposition (their payload words,
            // mid-value flag byte, and trailing padding cannot all be register-sized), so
            // they are stored wholesale via `memcpy` like unions and oversized aggregates.
            const stored_via_registers = stored_ty.zigTypeTag(zcu) != .@"union" and
                !(stored_ty.zigTypeTag(zcu) == .optional and !stored_ty.optionalReprIsPayload(zcu));
            if (stored_via_registers) switch (size) {
                0 => unreachable,
                1...Value.max_parts => {
                    const ptr_vi = try isel.use(bin_op.lhs);
                    const ptr_mat = try ptr_vi.matReg(isel);
                    try src_vi.store(isel, isel.air.typeOf(bin_op.rhs, ip), ptr_mat.ra, .{
                        .@"volatile" = ptr_info.flags.is_volatile,
                    });
                    try ptr_mat.finish(isel);

                    break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
                },
                else => {},
            };
            try call.prepareReturn(isel);
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            try isel.global_relocs.append(gpa, .{
                .name = "memcpy",
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            const ptr_vi = try isel.use(bin_op.lhs);
            try isel.movImmediate(.x2, size);
            try call.paramAddress(isel, src_vi, .r1);
            try call.paramLiveOut(isel, ptr_vi, .r0);
            try call.finishParams(isel);

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .unreach => if (air.next()) |next_air_tag| continue :air_tag next_air_tag,
        .fptrunc, .fpext => {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const dst_bits = dst_ty.floatBits(isel.target);
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                const src_bits = src_ty.floatBits(isel.target);
                assert(dst_bits != src_bits);
                switch (@max(dst_bits, src_bits)) {
                    else => unreachable,
                    16, 32, 64 => {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(.fcvt(switch (dst_bits) {
                            else => unreachable,
                            16 => dst_ra.h(),
                            32 => dst_ra.s(),
                            64 => dst_ra.d(),
                        }, switch (src_bits) {
                            else => unreachable,
                            16 => src_mat.ra.h(),
                            32 => src_mat.ra.s(),
                            64 => src_mat.ra.d(),
                        }));
                        try src_mat.finish(isel);
                    },
                    80, 128 => {
                        try call.prepareReturn(isel);
                        switch (dst_bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, dst_vi.value, .v0),
                            80 => {
                                var dst_hi16_it = dst_vi.value.field(dst_ty, 8, 8);
                                const dst_hi16_vi = try dst_hi16_it.only(isel);
                                try call.returnLiveIn(isel, dst_hi16_vi.?, .r1);
                                var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                                const dst_lo64_vi = try dst_lo64_it.only(isel);
                                try call.returnLiveIn(isel, dst_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, dst_bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (dst_bits) {
                                else => unreachable,
                                16 => switch (src_bits) {
                                    else => unreachable,
                                    32 => "__truncsfhf2",
                                    64 => "__truncdfhf2",
                                    80 => "__truncxfhf2",
                                    128 => "__trunctfhf2",
                                },
                                32 => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__extendhfsf2",
                                    64 => "__truncdfsf2",
                                    80 => "__truncxfsf2",
                                    128 => "__trunctfsf2",
                                },
                                64 => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__extendhfdf2",
                                    32 => "__extendsfdf2",
                                    80 => "__truncxfdf2",
                                    128 => "__trunctfdf2",
                                },
                                80 => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__extendhfxf2",
                                    32 => "__extendsfxf2",
                                    64 => "__extenddfxf2",
                                    128 => "__trunctfxf2",
                                },
                                128 => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__extendhftf2",
                                    32 => "__extendsftf2",
                                    64 => "__extenddftf2",
                                    80 => "__extendxftf2",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, src_bits, 1, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        switch (src_bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.paramLiveOut(isel, src_vi, .v0),
                            80 => {
                                var src_hi16_it = src_vi.field(src_ty, 8, 8);
                                const src_hi16_vi = try src_hi16_it.only(isel);
                                try call.paramLiveOut(isel, src_hi16_vi.?, .r1);
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try call.paramLiveOut(isel, src_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .int_cast => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const dst_int_info = dst_ty.intInfo(zcu);
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                const src_int_info = src_ty.intInfo(zcu);
                const can_be_negative = dst_int_info.signedness == .signed and
                    src_int_info.signedness == .signed;
                if (dst_int_info.bits > wide_int_max_bits or src_int_info.bits > wide_int_max_bits) {
                    // No part model on one side: the value is resized in memory.
                    if (@max(dst_int_info.bits, src_int_info.bits) > wide_int_helper_max_bits)
                        return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                    try isel.wideResize(dst_vi.value, dst_ty, ty_op.operand, src_ty);
                    break :unused;
                }
                if ((dst_int_info.bits <= 8 and src_int_info.bits <= 8) or
                    (dst_int_info.bits > 8 and dst_int_info.bits <= 16 and
                        src_int_info.bits > 8 and src_int_info.bits <= 16) or
                    (dst_int_info.bits > 16 and dst_int_info.bits <= 32 and
                        src_int_info.bits > 16 and src_int_info.bits <= 32) or
                    (dst_int_info.bits > 32 and dst_int_info.bits <= 64 and
                        src_int_info.bits > 32 and src_int_info.bits <= 64) or
                    (dst_int_info.bits > 64 and src_int_info.bits > 64 and
                        (if (dst_int_info.bits > 128 or src_int_info.bits > 128)
                            @divCeil(dst_int_info.bits, 64) == @divCeil(src_int_info.bits, 64)
                        else
                            (dst_int_info.bits - 1) / 128 == (src_int_info.bits - 1) / 128)))
                {
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_int_info.bits <= 32 and src_int_info.bits <= 64) {
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                    const src_vi = try isel.use(ty_op.operand);
                    const src_mat = try src_vi.matReg(isel);
                    try isel.emit(.orr(dst_ra.w(), .wzr, .{ .register = src_mat.ra.w() }));
                    try src_mat.finish(isel);
                } else if (dst_int_info.bits <= 64 and src_int_info.bits <= 32) {
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                    const src_vi = try isel.use(ty_op.operand);
                    const src_mat = try src_vi.matReg(isel);
                    try isel.emit(if (can_be_negative) .sbfm(dst_ra.x(), src_mat.ra.x(), .{
                        .N = .doubleword,
                        .immr = 0,
                        .imms = @intCast(src_int_info.bits - 1),
                    }) else .orr(dst_ra.w(), .wzr, .{ .register = src_mat.ra.w() }));
                    try src_mat.finish(isel);
                } else if (dst_int_info.bits <= 32 and src_int_info.bits <= wide_int_max_bits) {
                    assert(src_int_info.bits > 64);
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                    const src_vi = try isel.use(ty_op.operand);

                    var src_lo64_it = src_vi.field(src_ty, 0, 8);
                    const src_lo64_vi = try src_lo64_it.only(isel);
                    const src_lo64_mat = try src_lo64_vi.?.matReg(isel);
                    try isel.emit(.orr(dst_ra.w(), .wzr, .{ .register = src_lo64_mat.ra.w() }));
                    try src_lo64_mat.finish(isel);
                } else if (dst_int_info.bits <= 64 and src_int_info.bits <= wide_int_max_bits) {
                    assert(dst_int_info.bits > 32 and src_int_info.bits > 64);
                    const src_vi = try isel.use(ty_op.operand);

                    var src_lo64_it = src_vi.field(src_ty, 0, 8);
                    const src_lo64_vi = try src_lo64_it.only(isel);
                    try dst_vi.value.copy(isel, dst_ty, src_lo64_vi.?);
                } else if (dst_int_info.bits <= 128 and src_int_info.bits <= 64) {
                    assert(dst_int_info.bits > 64);
                    const src_vi = try isel.use(ty_op.operand);

                    var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                    const dst_lo64_vi = try dst_lo64_it.only(isel);
                    if (src_int_info.bits <= 32) unused_lo64: {
                        const dst_lo64_ra = try dst_lo64_vi.?.defReg(isel) orelse break :unused_lo64;
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(if (can_be_negative) .sbfm(dst_lo64_ra.x(), src_mat.ra.x(), .{
                            .N = .doubleword,
                            .immr = 0,
                            .imms = @intCast(src_int_info.bits - 1),
                        }) else .orr(dst_lo64_ra.w(), .wzr, .{ .register = src_mat.ra.w() }));
                        try src_mat.finish(isel);
                    } else try dst_lo64_vi.?.copy(isel, src_ty, src_vi);

                    var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                    const dst_hi64_vi = try dst_hi64_it.only(isel);
                    const dst_hi64_ra = try dst_hi64_vi.?.defReg(isel);
                    if (dst_hi64_ra) |dst_ra| switch (can_be_negative) {
                        false => try isel.emit(.orr(dst_ra.x(), .xzr, .{ .register = .xzr })),
                        true => {
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(.sbfm(dst_ra.x(), src_mat.ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(src_int_info.bits - 1),
                                .imms = @intCast(src_int_info.bits - 1),
                            }));
                            try src_mat.finish(isel);
                        },
                    };
                } else if (dst_int_info.bits <= 128 and src_int_info.bits <= wide_int_max_bits) {
                    // Only the two low limbs of a wider source are needed: its value fits the destination.
                    assert(dst_int_info.bits > 64 and src_int_info.bits > 128);
                    const src_vi = try isel.use(ty_op.operand);
                    var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                    const dst_hi64_vi = try dst_hi64_it.only(isel);
                    if (try dst_hi64_vi.?.defReg(isel)) |dst_hi64_ra| {
                        var src_hi64_it = src_vi.field(src_ty, 8, 8);
                        const src_hi64_vi = try src_hi64_it.only(isel);
                        try src_hi64_vi.?.liveOut(isel, dst_hi64_ra);
                    }
                    var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                    const dst_lo64_vi = try dst_lo64_it.only(isel);
                    if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| {
                        var src_lo64_it = src_vi.field(src_ty, 0, 8);
                        const src_lo64_vi = try src_lo64_it.only(isel);
                        try src_lo64_vi.?.liveOut(isel, dst_lo64_ra);
                    }
                } else if (dst_int_info.bits <= wide_int_max_bits) {
                    try isel.wideResize(dst_vi.value, dst_ty, ty_op.operand, src_ty);
                } else return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .int_cast_safe => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const dst_int_info = dst_ty.intInfo(zcu);
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                const src_int_info = src_ty.intInfo(zcu);
                const can_be_negative = dst_int_info.signedness == .signed and
                    src_int_info.signedness == .signed;
                const panic_id: Zcu.SimplePanicId = panic_id: switch (dst_ty.zigTypeTag(zcu)) {
                    else => unreachable,
                    .int => .integer_out_of_bounds,
                    .@"enum" => {
                        if (!dst_ty.isNonexhaustiveEnum(zcu)) {
                            return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                        }
                        break :panic_id .invalid_enum_value;
                    },
                };
                if (dst_ty.toIntern() == src_ty.toIntern()) {
                    try dst_vi.value.move(isel, ty_op.operand);
                } else if (dst_int_info.bits <= 64 and src_int_info.bits <= 64) {
                    const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                    const src_vi = try isel.use(ty_op.operand);
                    const dst_active_bits = dst_int_info.bits - @intFromBool(dst_int_info.signedness == .signed);
                    const src_active_bits = src_int_info.bits - @intFromBool(src_int_info.signedness == .signed);
                    if ((dst_int_info.signedness != .unsigned or src_int_info.signedness != .signed) and dst_active_bits >= src_active_bits) {
                        const src_mat = try src_vi.matReg(isel);
                        try isel.emit(if (can_be_negative and dst_active_bits > 32 and src_active_bits <= 32)
                            .sbfm(dst_ra.x(), src_mat.ra.x(), .{
                                .N = .doubleword,
                                .immr = 0,
                                .imms = @intCast(src_int_info.bits - 1),
                            })
                        else switch (src_int_info.bits) {
                            else => unreachable,
                            1...32 => .orr(dst_ra.w(), .wzr, .{ .register = src_mat.ra.w() }),
                            33...64 => .orr(dst_ra.x(), .xzr, .{ .register = src_mat.ra.x() }),
                        });
                        try src_mat.finish(isel);
                    } else {
                        const skip_label = isel.instructions.items.len;
                        try isel.emitPanic(panic_id);
                        try isel.emit(.@"b."(
                            .eq,
                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                        ));
                        if (can_be_negative) {
                            const src_mat = src_mat: {
                                const dst_lock = isel.lockReg(dst_ra);
                                defer dst_lock.unlock(isel);
                                break :src_mat try src_vi.matReg(isel);
                            };
                            try isel.emit(switch (src_int_info.bits) {
                                else => unreachable,
                                1...32 => .subs(.wzr, dst_ra.w(), .{ .register = src_mat.ra.w() }),
                                33...64 => .subs(.xzr, dst_ra.x(), .{ .register = src_mat.ra.x() }),
                            });
                            try isel.emit(switch (@max(dst_int_info.bits, src_int_info.bits)) {
                                else => unreachable,
                                1...32 => .sbfm(dst_ra.w(), src_mat.ra.w(), .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(dst_int_info.bits - 1),
                                }),
                                33...64 => .sbfm(dst_ra.x(), src_mat.ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(dst_int_info.bits - 1),
                                }),
                            });
                            try src_mat.finish(isel);
                        } else {
                            const src_mat = try src_vi.matReg(isel);
                            try isel.emit(switch (@min(dst_int_info.bits, src_int_info.bits)) {
                                else => unreachable,
                                1...32 => .orr(dst_ra.w(), .wzr, .{ .register = src_mat.ra.w() }),
                                33...64 => .orr(dst_ra.x(), .xzr, .{ .register = src_mat.ra.x() }),
                            });
                            const active_bits = @min(dst_active_bits, src_active_bits);
                            try isel.emit(switch (src_int_info.bits) {
                                else => unreachable,
                                1...32 => .ands(.wzr, src_mat.ra.w(), .{ .immediate = .{
                                    .N = .word,
                                    .immr = @intCast(32 - active_bits),
                                    .imms = @intCast(32 - active_bits - 1),
                                } }),
                                33...64 => .ands(.xzr, src_mat.ra.x(), .{ .immediate = .{
                                    .N = .doubleword,
                                    .immr = @intCast(64 - active_bits),
                                    .imms = @intCast(64 - active_bits - 1),
                                } }),
                            });
                            try src_mat.finish(isel);
                        }
                    }
                } else return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .trunc => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                if (!dst_ty.isAbiInt(zcu) or !src_ty.isAbiInt(zcu)) return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                const dst_int_info = dst_ty.intInfo(zcu);
                if (src_ty.intInfo(zcu).bits > wide_int_max_bits) {
                    // No part model for the source: it is cut in memory.
                    if (src_ty.intInfo(zcu).bits > wide_int_helper_max_bits)
                        return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                    try isel.wideResize(dst_vi.value, dst_ty, ty_op.operand, src_ty);
                    break :unused;
                }
                switch (dst_int_info.bits) {
                    0 => unreachable,
                    1...64 => |dst_bits| {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        var src_part_it = src_vi.field(src_ty, 0, @min(src_vi.size(isel), 8));
                        const src_part_vi = try src_part_it.only(isel);
                        const src_part_mat = try src_part_vi.?.matReg(isel);
                        try isel.emit(switch (dst_bits) {
                            else => unreachable,
                            1...31 => |bits| switch (dst_int_info.signedness) {
                                .signed => .sbfm(dst_ra.w(), src_part_mat.ra.w(), .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1),
                                }),
                                .unsigned => .ubfm(dst_ra.w(), src_part_mat.ra.w(), .{
                                    .N = .word,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1),
                                }),
                            },
                            32 => .orr(dst_ra.w(), .wzr, .{ .register = src_part_mat.ra.w() }),
                            33...63 => |bits| switch (dst_int_info.signedness) {
                                .signed => .sbfm(dst_ra.x(), src_part_mat.ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1),
                                }),
                                .unsigned => .ubfm(dst_ra.x(), src_part_mat.ra.x(), .{
                                    .N = .doubleword,
                                    .immr = 0,
                                    .imms = @intCast(bits - 1),
                                }),
                            },
                            64 => .orr(dst_ra.x(), .xzr, .{ .register = src_part_mat.ra.x() }),
                        });
                        try src_part_mat.finish(isel);
                    },
                    65...128 => |dst_bits| switch (src_ty.intInfo(zcu).bits) {
                        0 => unreachable,
                        65...wide_int_max_bits => {
                            const src_vi = try isel.use(ty_op.operand);
                            var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                            const dst_hi64_vi = try dst_hi64_it.only(isel);
                            if (try dst_hi64_vi.?.defReg(isel)) |dst_hi64_ra| {
                                var src_hi64_it = src_vi.field(src_ty, 8, 8);
                                const src_hi64_vi = try src_hi64_it.only(isel);
                                const src_hi64_mat = try src_hi64_vi.?.matReg(isel);
                                try isel.emit(switch (dst_int_info.signedness) {
                                    .signed => .sbfm(dst_hi64_ra.x(), src_hi64_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(dst_bits - 64 - 1),
                                    }),
                                    .unsigned => .ubfm(dst_hi64_ra.x(), src_hi64_mat.ra.x(), .{
                                        .N = .doubleword,
                                        .immr = 0,
                                        .imms = @intCast(dst_bits - 64 - 1),
                                    }),
                                });
                                try src_hi64_mat.finish(isel);
                            }
                            var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                            const dst_lo64_vi = try dst_lo64_it.only(isel);
                            if (try dst_lo64_vi.?.defReg(isel)) |dst_lo64_ra| {
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try src_lo64_vi.?.liveOut(isel, dst_lo64_ra);
                            }
                        },
                        else => return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) }),
                    },
                    129...wide_int_helper_max_bits => try isel.wideResize(dst_vi.value, dst_ty, ty_op.operand, src_ty),
                    else => return isel.fail("too big {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) }),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .optional_payload => {
            if (isel.live_values.fetchRemove(air.inst_index)) |payload_vi| unused: {
                defer payload_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const opt_ty = isel.air.typeOf(ty_op.operand, ip);
                if (opt_ty.optionalReprIsPayload(zcu)) {
                    try payload_vi.value.move(isel, ty_op.operand);
                    break :unused;
                }

                const opt_vi = try isel.use(ty_op.operand);
                // The non-payload optional layout is `payload` (child bytes) followed by
                // a one-byte has-value flag, so the payload lives at offset 0. Copy it,
                // handling payloads that span multiple register parts (e.g. `?Token`).
                try payload_vi.value.copyFromField(isel, ty_op.ty, opt_vi, opt_ty, 0);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .optional_payload_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |payload_ptr_vi| {
                defer payload_ptr_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                try payload_ptr_vi.value.move(isel, ty_op.operand);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .optional_payload_ptr_set => {
            // The flag is set even when nobody uses the pointer (a payload without bits).
            const payload_ptr_vi = isel.live_values.fetchRemove(air.inst_index);
            defer if (payload_ptr_vi) |vi| vi.value.deref(isel);
            const ty_op = air.data(air.inst_index).ty_op;
            const opt_ty = isel.air.typeOf(ty_op.operand, ip).childType(zcu);
            if (!opt_ty.optionalReprIsPayload(zcu)) {
                const opt_ptr_vi = try isel.use(ty_op.operand);
                const opt_ptr_mat = try opt_ptr_vi.matReg(isel);
                const has_value_ra = try isel.allocIntReg();
                defer isel.freeReg(has_value_ra);
                try isel.storeReg(
                    has_value_ra,
                    1,
                    opt_ptr_mat.ra,
                    opt_ty.optionalChild(zcu).abiSize(zcu),
                );
                try opt_ptr_mat.finish(isel);
                try isel.emit(.movz(has_value_ra.w(), 1, .{ .lsl = .@"0" }));
            }
            if (payload_ptr_vi) |vi| try vi.value.move(isel, ty_op.operand);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .wrap_optional => {
            if (isel.live_values.fetchRemove(air.inst_index)) |opt_vi| unused: {
                defer opt_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                if (ty_op.ty.optionalReprIsPayload(zcu)) {
                    try opt_vi.value.move(isel, ty_op.operand);
                    break :unused;
                }

                const payload_ty = isel.air.typeOf(ty_op.operand, ip);
                const payload_size = payload_ty.abiSize(zcu);
                if (payload_size <= 8) {
                    // Small optional: keep the clean register decomposition
                    // (`[0, payload][payload, 1]`) so it stays consistent with the ABI /
                    // return-in-registers path. Set the flag via its register part and
                    // move the payload into the payload part.
                    var payload_part_it = opt_vi.value.field(ty_op.ty, 0, payload_size);
                    const payload_part_vi = try payload_part_it.only(isel);
                    try payload_part_vi.?.move(isel, ty_op.operand);
                    var has_value_part_it = opt_vi.value.field(ty_op.ty, payload_size, 1);
                    const has_value_part_vi = try has_value_part_it.only(isel);
                    if (try has_value_part_vi.?.defReg(isel)) |has_value_part_ra|
                        try isel.emit(.movz(has_value_part_ra.w(), 1, .{ .lsl = .@"0" }));
                    break :unused;
                }
                const payload_operand_vi = try isel.use(ty_op.operand);
                // Large optional: memory-resident. Store the has-value flag byte at
                // `[payload_size]` through the optional's own address, then `memcpy` the
                // payload into `[0, payload_size)` via `copyIntoField`.
                {
                    // These registers are only live around the flag store, which executes after the
                    // payload copy. Release them before `copyIntoField`, whose `memcpy` call requires
                    // every caller-saved register to be free.
                    const flag_ra = try isel.allocIntReg();
                    defer isel.freeReg(flag_ra);
                    const opt_addr_ra = try isel.allocIntReg();
                    defer isel.freeReg(opt_addr_ra);
                    try isel.storeReg(flag_ra, 1, opt_addr_ra, @intCast(payload_size));
                    try isel.emit(.movz(flag_ra.w(), 1, .{ .lsl = .@"0" }));
                    try opt_vi.value.address(isel, 0, opt_addr_ra);
                }
                try opt_vi.value.copyIntoField(isel, ty_op.ty, 0, payload_operand_vi, payload_ty);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .unwrap_errunion_payload => {
            if (isel.live_values.fetchRemove(air.inst_index)) |payload_vi| {
                defer payload_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const error_union_ty = isel.air.typeOf(ty_op.operand, ip);

                const error_union_vi = try isel.use(ty_op.operand);
                try payload_vi.value.copyFromField(
                    isel,
                    ty_op.ty,
                    error_union_vi,
                    error_union_ty,
                    codegen.errUnionPayloadOffset(ty_op.ty, zcu),
                );
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .unwrap_errunion_err => {
            if (isel.live_values.fetchRemove(air.inst_index)) |error_set_vi| {
                defer error_set_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const error_union_ty = isel.air.typeOf(ty_op.operand, ip);

                const error_union_vi = try isel.use(ty_op.operand);
                try error_set_vi.value.copyFromField(
                    isel,
                    ty_op.ty,
                    error_union_vi,
                    error_union_ty,
                    codegen.errUnionErrorOffset(error_union_ty.errorUnionPayload(zcu), zcu),
                );
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .unwrap_errunion_payload_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |payload_ptr_vi| unused: {
                defer payload_ptr_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                switch (codegen.errUnionPayloadOffset(ty_op.ty.childType(zcu), zcu)) {
                    0 => try payload_ptr_vi.value.move(isel, ty_op.operand),
                    else => |payload_offset| {
                        const payload_ptr_ra = try payload_ptr_vi.value.defReg(isel) orelse break :unused;
                        const error_union_ptr_vi = try isel.use(ty_op.operand);
                        const error_union_ptr_mat = try error_union_ptr_vi.matReg(isel);
                        try isel.addOffset(.add, payload_ptr_ra, error_union_ptr_mat.ra, payload_offset);
                        try error_union_ptr_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .unwrap_errunion_err_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |error_vi| {
                defer error_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const error_union_ptr_ty = isel.air.typeOf(ty_op.operand, ip);
                const error_union_ptr_info = error_union_ptr_ty.ptrInfo(zcu);
                const error_union_ptr_vi = try isel.use(ty_op.operand);
                const error_union_ptr_mat = try error_union_ptr_vi.matReg(isel);
                _ = try error_vi.value.load(isel, ty_op.ty, error_union_ptr_mat.ra, .{
                    .offset = codegen.errUnionErrorOffset(
                        ZigType.fromInterned(error_union_ptr_info.child).errorUnionPayload(zcu),
                        zcu,
                    ),
                    .@"volatile" = error_union_ptr_info.flags.is_volatile,
                });
                try error_union_ptr_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .errunion_payload_ptr_set => {
            // The error is cleared even when nobody uses the pointer (a payload without bits).
            const payload_ptr_vi = isel.live_values.fetchRemove(air.inst_index);
            defer if (payload_ptr_vi) |vi| vi.value.deref(isel);
            const ty_op = air.data(air.inst_index).ty_op;
            const error_union_ty = isel.air.typeOf(ty_op.operand, ip).childType(zcu);
            const payload_ty = error_union_ty.errorUnionPayload(zcu);
            const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
            const error_set_size = error_union_ty.errorUnionSet(zcu).abiSize(zcu);
            const error_union_ptr_vi = try isel.use(ty_op.operand);
            const error_union_ptr_mat = try error_union_ptr_vi.matReg(isel);
            if (error_set_size > 0) try isel.storeReg(
                .zr,
                error_set_size,
                error_union_ptr_mat.ra,
                codegen.errUnionErrorOffset(payload_ty, zcu),
            );
            if (payload_offset != 0) if (payload_ptr_vi) |vi| if (try vi.value.defReg(isel)) |payload_ptr_ra|
                try isel.addOffset(.add, payload_ptr_ra, error_union_ptr_mat.ra, payload_offset);
            try error_union_ptr_mat.finish(isel);
            if (payload_offset == 0) if (payload_ptr_vi) |vi| try vi.value.move(isel, ty_op.operand);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .wrap_errunion_payload => {
            if (isel.live_values.fetchRemove(air.inst_index)) |error_union_vi| {
                defer error_union_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const error_union_ty = ty_op.ty;
                const error_union_info = ip.indexToKey(error_union_ty.toIntern()).error_union_type;
                const error_set_ty: ZigType = .fromInterned(error_union_info.error_set_type);
                const payload_ty: ZigType = .fromInterned(error_union_info.payload_type);
                const error_set_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
                const error_set_size = error_set_ty.abiSize(zcu);
                const payload_size = payload_ty.abiSize(zcu);

                if (payload_size != 0) {
                    if (payload_size <= 16) {
                        // Preserve register-part definitions for small payloads
                        // (notably slices). Merely storing their bytes through
                        // the aggregate address leaves future payload registers
                        // undefined when the error union is returned indirectly.
                        var payload_part_it = error_union_vi.value.field(error_union_ty, payload_offset, payload_size);
                        const payload_part_vi = try payload_part_it.onlyOrNull(isel);
                        // A payload that covers more than one part of the error union (a 12-byte struct
                        // returned in x0 and x1) has no single part to move into: define the parts that
                        // cover it from the payload's memory image instead.
                        if (payload_part_vi) |part_vi| try part_vi.move(isel, ty_op.operand) else try error_union_vi.value.copyIntoField(
                            isel,
                            error_union_ty,
                            payload_offset,
                            try isel.use(ty_op.operand),
                            payload_ty,
                        );
                    } else try error_union_vi.value.copyIntoField(
                        isel,
                        error_union_ty,
                        payload_offset,
                        try isel.use(ty_op.operand),
                        payload_ty,
                    );
                }
                var error_set_part_it = error_union_vi.value.field(error_union_ty, error_set_offset, error_set_size);
                const error_set_part_vi = try error_set_part_it.only(isel);
                if (try error_set_part_vi.?.defReg(isel)) |error_set_part_ra| try isel.emit(switch (error_set_size) {
                    else => unreachable,
                    1...4 => .orr(error_set_part_ra.w(), .wzr, .{ .register = .wzr }),
                    5...8 => .orr(error_set_part_ra.x(), .xzr, .{ .register = .xzr }),
                });
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .wrap_errunion_err => {
            if (isel.live_values.fetchRemove(air.inst_index)) |error_union_vi| {
                defer error_union_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const error_union_ty = ty_op.ty;
                const error_union_info = ip.indexToKey(error_union_ty.toIntern()).error_union_type;
                const error_set_ty: ZigType = .fromInterned(error_union_info.error_set_type);
                const payload_ty: ZigType = .fromInterned(error_union_info.payload_type);
                const error_set_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
                const error_set_size = error_set_ty.abiSize(zcu);
                const payload_size = payload_ty.abiSize(zcu);

                var error_set_part_it = error_union_vi.value.field(error_union_ty, error_set_offset, error_set_size);
                const error_set_part_vi = try error_set_part_it.only(isel);
                try error_set_part_vi.?.move(isel, ty_op.operand);
                if (payload_size > 0 and payload_size <= 8) {
                    var payload_part_it = error_union_vi.value.field(error_union_ty, payload_offset, payload_size);
                    // A payload split over several parts (an optional's value and flag) is
                    // left undefined part by part simply by not defining it.
                    if (try payload_part_it.only(isel)) |payload_part_vi|
                        try payload_part_vi.defUndef(isel, payload_ty, .{});
                }
                // The error is defined: whatever is still expected in a register is payload or padding,
                // which has no value here. Release those registers (the two of a slice, for example).
                try error_union_vi.value.releaseUndefRegisters(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .struct_field_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty_pl = air.data(air.inst_index).ty_pl;
                const extra = isel.air.extraData(Air.StructField, ty_pl.payload).data;
                switch (codegen.fieldOffset(
                    isel.air.typeOf(extra.struct_operand, ip),
                    ty_pl.ty,
                    extra.field_index,
                    zcu,
                )) {
                    0 => try dst_vi.value.move(isel, extra.struct_operand),
                    else => |field_offset| {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(extra.struct_operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.addOffset(.add, dst_ra, src_mat.ra, field_offset);
                        try src_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                switch (codegen.fieldOffset(
                    isel.air.typeOf(ty_op.operand, ip),
                    ty_op.ty,
                    switch (air_tag) {
                        else => unreachable,
                        .struct_field_ptr_index_0 => 0,
                        .struct_field_ptr_index_1 => 1,
                        .struct_field_ptr_index_2 => 2,
                        .struct_field_ptr_index_3 => 3,
                    },
                    zcu,
                )) {
                    0 => try dst_vi.value.move(isel, ty_op.operand),
                    else => |field_offset| {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.addOffset(.add, dst_ra, src_mat.ra, field_offset);
                        try src_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .agg_field_val => {
            if (isel.live_values.fetchRemove(air.inst_index)) |field_vi| unused: {
                defer field_vi.value.deref(isel);

                const ty_pl = air.data(air.inst_index).ty_pl;
                const extra = isel.air.extraData(Air.StructField, ty_pl.payload).data;
                const agg_ty = isel.air.typeOf(extra.struct_operand, ip);
                const field_ty = ty_pl.ty;
                const field_bit_offset, const field_bit_size, const is_packed = switch (agg_ty.containerLayout(zcu)) {
                    .auto, .@"extern" => .{
                        8 * agg_ty.structFieldOffset(extra.field_index, zcu),
                        8 * field_ty.abiSize(zcu),
                        false,
                    },
                    .@"bitpack" => .{
                        if (zcu.typeToBitpackStruct(agg_ty)) |loaded_struct|
                            zcu.structPackedFieldBitOffset(loaded_struct, extra.field_index)
                        else
                            0,
                        field_ty.bitSize(zcu),
                        true,
                    },
                };
                if (is_packed) packed_field: {
                    // Packed struct field extract. The aggregate is a single
                    // integer of the packed backing width held in register(s);
                    // the field occupies [field_bit_offset, +field_bit_size).
                    // Extract via UBFM/SBFM (bitfield move). Only the in-register
                    // case (backing width <= 64) is handled here; wider packed
                    // backings fall through to the generic failure below.
                    const backing_bits = agg_ty.bitSize(zcu);
                    if (backing_bits > 64) break :packed_field;
                    if (field_bit_size == 0 or field_bit_size > 64) break :packed_field;
                    if (field_bit_offset + field_bit_size > 64) break :packed_field;

                    const dst_ra = try field_vi.value.defReg(isel) orelse break :unused;
                    const agg_vi = try isel.use(extra.struct_operand);
                    const agg_mat = try agg_vi.matReg(isel);

                    const lsb: u6 = @intCast(field_bit_offset);
                    const imms: u6 = @intCast(field_bit_offset + field_bit_size - 1);
                    const signed = field_ty.isAbiInt(zcu) and field_ty.intInfo(zcu).signedness == .signed;
                    // UBFM/SBFM with immr=lsb, imms=lsb+width-1 extracts the field
                    // (== ubfx/sbfx dst, src, #lsb, #width).
                    if (backing_bits > 32) {
                        try isel.emit(if (signed)
                            .sbfm(dst_ra.x(), agg_mat.ra.x(), .{ .N = .doubleword, .immr = lsb, .imms = imms })
                        else
                            .ubfm(dst_ra.x(), agg_mat.ra.x(), .{ .N = .doubleword, .immr = lsb, .imms = imms }));
                    } else {
                        try isel.emit(if (signed)
                            .sbfm(dst_ra.w(), agg_mat.ra.w(), .{ .N = .word, .immr = lsb, .imms = imms })
                        else
                            .ubfm(dst_ra.w(), agg_mat.ra.w(), .{ .N = .word, .immr = lsb, .imms = imms }));
                    }
                    try agg_mat.finish(isel);
                    break :unused;
                }
                if (is_packed) return isel.fail("packed field of {f}", .{
                    isel.fmtType(agg_ty),
                });

                const agg_vi = try isel.use(extra.struct_operand);
                switch (agg_ty.zigTypeTag(zcu)) {
                    else => unreachable,
                    .@"struct" => {
                        // HFAs can arrive in up to four vector registers even
                        // above 16 bytes. Preserve their scalar decomposition
                        // so a producer returning the aggregate can define each
                        // register instead of an opaque stack-backed value.
                        if (field_ty.abiSize(zcu) > 8 and agg_ty.abiSize(zcu) > 16 and
                            !CallAbiIterator.hasVectorAggregateAbi(zcu, agg_ty))
                        {
                            try field_vi.value.copyFromField(isel, field_ty, agg_vi, agg_ty, @divExact(field_bit_offset, 8));
                            break :unused;
                        }
                        // A field of two registers is defined register by register. When it is all of the
                        // aggregate (a tuple whose other fields are comptime), nothing else splits it.
                        const field_size = field_ty.abiSize(zcu);
                        if (field_size > 8 and agg_ty.abiSize(zcu) <= 16 and !CallAbiIterator.fitsVectorRegister(zcu, field_ty)) {
                            var split_it = field_vi.value.field(field_ty, 0, field_size - 1);
                            _ = split_it.next(isel) catch |err| switch (err) {
                                error.OutOfMemory, error.AlreadyReported => |e| return e,
                                error.Canceled => |e| return e,
                                error.PartBudgetExceeded, error.PartStraddle => {
                                    try field_vi.value.copyFromField(isel, field_ty, agg_vi, agg_ty, @divExact(field_bit_offset, 8));
                                    break :unused;
                                },
                            };
                        }
                        var agg_part_it = agg_vi.field(agg_ty, @divExact(field_bit_offset, 8), @divExact(field_bit_size, 8));
                        while (agg_part_it.next(isel) catch |err| switch (err) {
                            error.OutOfMemory, error.AlreadyReported => |e| return e,
                            error.Canceled => |e| return e,
                            error.PartBudgetExceeded, error.PartStraddle => return isel.fail("aggregate too large for register decomposition", .{}),
                        }) |agg_part| {
                            var field_part_it = field_vi.value.field(ty_pl.ty, agg_part.offset, agg_part.vi.size(isel));
                            const field_part_vi = try field_part_it.only(isel);
                            if (field_part_vi.? == agg_part.vi) continue;
                            var field_subpart_it = field_part_vi.?.parts(isel);
                            const field_part_offset = if (field_subpart_it.only()) |field_subpart_vi|
                                field_subpart_vi.get(isel).offset_from_parent
                            else
                                0;
                            while (field_subpart_it.next()) |field_subpart_vi| {
                                const field_subpart_ra = try field_subpart_vi.defReg(isel) orelse continue;
                                const field_subpart_offset, const field_subpart_size = field_subpart_vi.position(isel);
                                var agg_subpart_it = agg_part.vi.field(
                                    field_ty,
                                    agg_part.offset + field_subpart_offset - field_part_offset,
                                    field_subpart_size,
                                );
                                const agg_subpart_vi = try agg_subpart_it.only(isel);
                                try agg_subpart_vi.?.liveOut(isel, field_subpart_ra);
                            }
                        }
                    },
                    .@"union" => {
                        try field_vi.value.defAddr(isel, field_ty, .{}) orelse break :unused;

                        try call.prepareReturn(isel);
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = "memcpy",
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const union_layout = agg_ty.unionGetLayout(zcu);
                        try isel.movImmediate(.x2, field_vi.value.size(isel));
                        try call.paramFieldAddress(isel, agg_vi, agg_ty, union_layout.payloadOffset(), .r1);
                        try call.paramAddress(isel, field_vi.value, .r0);
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .set_union_tag => {
            const bin_op = air.data(air.inst_index).bin_op;
            const union_ty = isel.air.typeOf(bin_op.lhs, ip).childType(zcu);
            const union_layout = union_ty.unionGetLayout(zcu);
            // A tag with a single possible value is not stored: its place would be past the union.
            if (union_layout.tag_size == 0)
                break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
            const tag_vi = try isel.use(bin_op.rhs);
            const union_ptr_vi = try isel.use(bin_op.lhs);
            const union_ptr_mat = try union_ptr_vi.matReg(isel);
            try tag_vi.store(isel, isel.air.typeOf(bin_op.rhs, ip), union_ptr_mat.ra, .{
                .offset = union_layout.tagOffset(),
            });
            try union_ptr_mat.finish(isel);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .get_union_tag => {
            if (isel.live_values.fetchRemove(air.inst_index)) |tag_vi| {
                defer tag_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const union_ty = isel.air.typeOf(ty_op.operand, ip);
                const union_layout = union_ty.unionGetLayout(zcu);
                const union_vi = try isel.use(ty_op.operand);
                var tag_part_it = union_vi.field(union_ty, union_layout.tagOffset(), union_layout.tag_size);
                const tag_part_vi = try tag_part_it.only(isel);
                try tag_vi.value.copy(isel, ty_op.ty, tag_part_vi.?);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .slice => {
            if (isel.live_values.fetchRemove(air.inst_index)) |slice_vi| {
                defer slice_vi.value.deref(isel);
                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                var ptr_part_it = slice_vi.value.field(ty_pl.ty, 0, 8);
                const ptr_part_vi = try ptr_part_it.only(isel);
                try ptr_part_vi.?.move(isel, bin_op.lhs);
                var len_part_it = slice_vi.value.field(ty_pl.ty, 8, 8);
                const len_part_vi = try len_part_it.only(isel);
                try len_part_vi.?.move(isel, bin_op.rhs);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .slice_len => {
            if (isel.live_values.fetchRemove(air.inst_index)) |len_vi| {
                defer len_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const slice_vi = try isel.use(ty_op.operand);
                var len_part_it = slice_vi.field(isel.air.typeOf(ty_op.operand, ip), 8, 8);
                const len_part_vi = try len_part_it.only(isel);
                try len_vi.value.copy(isel, ty_op.ty, len_part_vi.?);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .slice_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |ptr_vi| {
                defer ptr_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const slice_vi = try isel.use(ty_op.operand);
                var ptr_part_it = slice_vi.field(isel.air.typeOf(ty_op.operand, ip), 0, 8);
                const ptr_part_vi = try ptr_part_it.only(isel);
                try ptr_vi.value.copy(isel, ty_op.ty, ptr_part_vi.?);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ptr_slice_len_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                const src_vi = try isel.use(ty_op.operand);
                const src_mat = try src_vi.matReg(isel);
                try isel.emit(.add(dst_ra.x(), src_mat.ra.x(), .{ .immediate = 8 }));
                try src_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ptr_slice_ptr_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| {
                defer dst_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                try dst_vi.value.move(isel, ty_op.operand);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .array_elem_val => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_vi| unused: {
                defer elem_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const array_ty = isel.air.typeOf(bin_op.lhs, ip);
                if (array_ty.isVector(zcu)) {
                    try isel.vecElemVal(.array_elem_val, elem_vi.value, array_ty, .{ .value = bin_op.lhs }, bin_op.rhs) orelse break :unused;
                    break :unused;
                }
                const elem_ty = array_ty.childType(zcu);
                const elem_size = elem_ty.abiSize(zcu);
                if (elem_size <= 16 and array_ty.arrayLenIncludingSentinel(zcu) <= Value.max_parts) if (bin_op.rhs.toInterned()) |index_val| {
                    const elem_offset = elem_size * Constant.fromInterned(index_val).toUnsignedInt(zcu);
                    const array_vi = try isel.use(bin_op.lhs);
                    var elem_part_it = array_vi.field(array_ty, elem_offset, elem_size);
                    const elem_part_vi = try elem_part_it.only(isel);
                    try elem_vi.value.copy(isel, elem_ty, elem_part_vi.?);
                    break :unused;
                };
                // One load into one register only when the element is one value: an element its
                // uses split into parts (the payload and flag of a `?u16`) is defined part by part
                // through memory, or `defReg` defines nothing and every part reads a stale slot.
                const elem_whole = elem_vi.value.parts(isel).only() != null;
                switch (if (elem_whole) elem_size else elem_size | 3) {
                    0 => unreachable,
                    1, 2, 4, 8 => {
                        const elem_ra = try elem_vi.value.defReg(isel) orelse break :unused;
                        const array_ptr_ra = try isel.allocIntReg();
                        defer isel.freeReg(array_ptr_ra);
                        const index_vi = try isel.use(bin_op.rhs);
                        const index_mat = try index_vi.matReg(isel);
                        try isel.emit(switch (elem_size) {
                            else => unreachable,
                            1 => if (elem_vi.value.isVector(isel)) .ldr(elem_ra.b(), .{ .extended_register = .{
                                .base = array_ptr_ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 0 },
                            } }) else switch (elem_vi.value.signedness(isel)) {
                                .signed => .ldrsb(elem_ra.w(), .{ .extended_register = .{
                                    .base = array_ptr_ra.x(),
                                    .index = index_mat.ra.x(),
                                    .extend = .{ .lsl = 0 },
                                } }),
                                .unsigned => .ldrb(elem_ra.w(), .{ .extended_register = .{
                                    .base = array_ptr_ra.x(),
                                    .index = index_mat.ra.x(),
                                    .extend = .{ .lsl = 0 },
                                } }),
                            },
                            2 => if (elem_vi.value.isVector(isel)) .ldr(elem_ra.h(), .{ .extended_register = .{
                                .base = array_ptr_ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 1 },
                            } }) else switch (elem_vi.value.signedness(isel)) {
                                .signed => .ldrsh(elem_ra.w(), .{ .extended_register = .{
                                    .base = array_ptr_ra.x(),
                                    .index = index_mat.ra.x(),
                                    .extend = .{ .lsl = 1 },
                                } }),
                                .unsigned => .ldrh(elem_ra.w(), .{ .extended_register = .{
                                    .base = array_ptr_ra.x(),
                                    .index = index_mat.ra.x(),
                                    .extend = .{ .lsl = 1 },
                                } }),
                            },
                            4 => .ldr(if (elem_vi.value.isVector(isel)) elem_ra.s() else elem_ra.w(), .{ .extended_register = .{
                                .base = array_ptr_ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 2 },
                            } }),
                            8 => .ldr(if (elem_vi.value.isVector(isel)) elem_ra.d() else elem_ra.x(), .{ .extended_register = .{
                                .base = array_ptr_ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 3 },
                            } }),
                            16 => .ldr(elem_ra.q(), .{ .extended_register = .{
                                .base = array_ptr_ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 4 },
                            } }),
                        });
                        try index_mat.finish(isel);
                        const array_vi = try isel.use(bin_op.lhs);
                        try array_vi.address(isel, 0, array_ptr_ra);
                    },
                    else => if (isel.loadsViaRegisters(elem_ty, elem_size)) {
                        const ptr_ra = try isel.allocIntReg();
                        defer isel.freeReg(ptr_ra);
                        if (!try elem_vi.value.load(isel, elem_ty, ptr_ra, .{})) break :unused;
                        const index_vi = try isel.use(bin_op.rhs);
                        try isel.elemPtr(ptr_ra, ptr_ra, .add, elem_size, index_vi);
                        const array_vi = try isel.use(bin_op.lhs);
                        try array_vi.address(isel, 0, ptr_ra);
                    } else {
                        // Unions and aggregates above the register decomposition limit: `memcpy`
                        // from `array + index * elem_size` into a fresh slot of the result.
                        try isel.beginElemMemcpy(elem_vi.value, elem_ty, elem_size) orelse break :unused;
                        const index_vi = try isel.use(bin_op.rhs);
                        try isel.elemPtr(.r1, .r1, .add, elem_size, index_vi);
                        const array_vi = try isel.use(bin_op.lhs);
                        try array_vi.address(isel, 0, .r1);
                        try isel.finishElemMemcpy(elem_vi.value);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .slice_elem_val => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_vi| unused: {
                defer elem_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const slice_ty = isel.air.typeOf(bin_op.lhs, ip);
                const ptr_info = slice_ty.ptrInfo(zcu);
                const elem_size = elem_vi.value.size(isel);
                const elem_is_vector = elem_vi.value.isVector(isel);
                // A split element (see `array_elem_val`) is loaded part by part.
                if (elem_vi.value.parts(isel).only() != null and switch (elem_size) {
                    0 => unreachable,
                    1, 2, 4, 8 => true,
                    16 => elem_is_vector,
                    else => false,
                }) {
                    const elem_ra = try elem_vi.value.defReg(isel) orelse break :unused;
                    const slice_vi = try isel.use(bin_op.lhs);
                    const index_vi = try isel.use(bin_op.rhs);
                    var ptr_part_it = slice_vi.field(slice_ty, 0, 8);
                    const ptr_part_vi = try ptr_part_it.only(isel);
                    const base_mat = try ptr_part_vi.?.matReg(isel);
                    const index_mat = try index_vi.matReg(isel);
                    try isel.emit(switch (elem_size) {
                        else => unreachable,
                        1 => if (elem_is_vector) .ldr(elem_ra.b(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 0 },
                        } }) else switch (elem_vi.value.signedness(isel)) {
                            .signed => .ldrsb(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 0 },
                            } }),
                            .unsigned => .ldrb(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 0 },
                            } }),
                        },
                        2 => if (elem_is_vector) .ldr(elem_ra.h(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 1 },
                        } }) else switch (elem_vi.value.signedness(isel)) {
                            .signed => .ldrsh(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 1 },
                            } }),
                            .unsigned => .ldrh(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 1 },
                            } }),
                        },
                        4 => .ldr(if (elem_is_vector) elem_ra.s() else elem_ra.w(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 2 },
                        } }),
                        8 => .ldr(if (elem_is_vector) elem_ra.d() else elem_ra.x(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 3 },
                        } }),
                        16 => if (elem_is_vector) .ldr(elem_ra.q(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 4 },
                        } }) else unreachable,
                    });
                    try index_mat.finish(isel);
                    try base_mat.finish(isel);
                } else if (!isel.loadsViaRegisters(slice_ty.childType(zcu), elem_size)) {
                    // Unions and aggregates above the register decomposition limit: `memcpy`
                    // from `slice.ptr + index * elem_size` into a fresh slot of the result.
                    try isel.beginElemMemcpy(elem_vi.value, slice_ty.childType(zcu), elem_size) orelse break :unused;
                    const slice_vi = try isel.use(bin_op.lhs);
                    var ptr_part_it = slice_vi.field(slice_ty, 0, 8);
                    const ptr_part_vi = try ptr_part_it.only(isel);
                    const ptr_part_mat = try ptr_part_vi.?.matReg(isel);
                    const index_vi = try isel.use(bin_op.rhs);
                    try isel.elemPtr(.r1, ptr_part_mat.ra, .add, elem_size, index_vi);
                    try ptr_part_mat.finish(isel);
                    try isel.finishElemMemcpy(elem_vi.value);
                } else {
                    const elem_ptr_ra = try isel.allocIntReg();
                    defer isel.freeReg(elem_ptr_ra);
                    if (!try elem_vi.value.load(isel, slice_ty.childType(zcu), elem_ptr_ra, .{
                        .@"volatile" = ptr_info.flags.is_volatile,
                    })) break :unused;
                    const slice_vi = try isel.use(bin_op.lhs);
                    var ptr_part_it = slice_vi.field(slice_ty, 0, 8);
                    const ptr_part_vi = try ptr_part_it.only(isel);
                    const ptr_part_mat = try ptr_part_vi.?.matReg(isel);
                    const index_vi = try isel.use(bin_op.rhs);
                    try isel.elemPtr(elem_ptr_ra, ptr_part_mat.ra, .add, elem_size, index_vi);
                    try ptr_part_mat.finish(isel);
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .slice_elem_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_ptr_vi| unused: {
                defer elem_ptr_vi.value.deref(isel);
                const elem_ptr_ra = try elem_ptr_vi.value.defReg(isel) orelse break :unused;

                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                const elem_size = ty_pl.ty.childType(zcu).abiSize(zcu);

                const slice_vi = try isel.use(bin_op.lhs);
                var ptr_part_it = slice_vi.field(isel.air.typeOf(bin_op.lhs, ip), 0, 8);
                const ptr_part_vi = try ptr_part_it.only(isel);
                const ptr_part_mat = try ptr_part_vi.?.matReg(isel);
                const index_vi = try isel.use(bin_op.rhs);
                try isel.elemPtr(elem_ptr_ra, ptr_part_mat.ra, .add, elem_size, index_vi);
                try ptr_part_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ptr_elem_val => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_vi| unused: {
                defer elem_vi.value.deref(isel);

                const bin_op = air.data(air.inst_index).bin_op;
                const ptr_ty = isel.air.typeOf(bin_op.lhs, ip);
                const ptr_info = ptr_ty.ptrInfo(zcu);
                const elem_size = elem_vi.value.size(isel);
                const elem_is_vector = elem_vi.value.isVector(isel);
                // A split element (see `array_elem_val`) is loaded part by part.
                if (elem_vi.value.parts(isel).only() != null and switch (elem_size) {
                    0 => unreachable,
                    1, 2, 4, 8 => true,
                    16 => elem_is_vector,
                    else => false,
                }) {
                    const elem_ra = try elem_vi.value.defReg(isel) orelse break :unused;
                    const base_vi = try isel.use(bin_op.lhs);
                    const index_vi = try isel.use(bin_op.rhs);
                    const base_mat = try base_vi.matReg(isel);
                    const index_mat = try index_vi.matReg(isel);
                    try isel.emit(switch (elem_size) {
                        else => unreachable,
                        1 => if (elem_is_vector) .ldr(elem_ra.b(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 0 },
                        } }) else switch (elem_vi.value.signedness(isel)) {
                            .signed => .ldrsb(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 0 },
                            } }),
                            .unsigned => .ldrb(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 0 },
                            } }),
                        },
                        2 => if (elem_is_vector) .ldr(elem_ra.h(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 1 },
                        } }) else switch (elem_vi.value.signedness(isel)) {
                            .signed => .ldrsh(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 1 },
                            } }),
                            .unsigned => .ldrh(elem_ra.w(), .{ .extended_register = .{
                                .base = base_mat.ra.x(),
                                .index = index_mat.ra.x(),
                                .extend = .{ .lsl = 1 },
                            } }),
                        },
                        4 => .ldr(if (elem_is_vector) elem_ra.s() else elem_ra.w(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 2 },
                        } }),
                        8 => .ldr(if (elem_is_vector) elem_ra.d() else elem_ra.x(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 3 },
                        } }),
                        16 => if (elem_is_vector) .ldr(elem_ra.q(), .{ .extended_register = .{
                            .base = base_mat.ra.x(),
                            .index = index_mat.ra.x(),
                            .extend = .{ .lsl = 4 },
                        } }) else unreachable,
                    });
                    try index_mat.finish(isel);
                    try base_mat.finish(isel);
                } else if (!isel.loadsViaRegisters(ptr_ty.childType(zcu), elem_size)) {
                    // Unions and aggregates above the register decomposition limit: `memcpy`
                    // from `ptr + index * elem_size` into a fresh slot of the result.
                    try isel.beginElemMemcpy(elem_vi.value, ptr_ty.childType(zcu), elem_size) orelse break :unused;
                    const base_vi = try isel.use(bin_op.lhs);
                    const base_mat = try base_vi.matReg(isel);
                    const index_vi = try isel.use(bin_op.rhs);
                    try isel.elemPtr(.r1, base_mat.ra, .add, elem_size, index_vi);
                    try base_mat.finish(isel);
                    try isel.finishElemMemcpy(elem_vi.value);
                } else {
                    const elem_ptr_ra = try isel.allocIntReg();
                    defer isel.freeReg(elem_ptr_ra);
                    if (!try elem_vi.value.load(isel, ptr_ty.childType(zcu), elem_ptr_ra, .{
                        .@"volatile" = ptr_info.flags.is_volatile,
                    })) break :unused;
                    const base_vi = try isel.use(bin_op.lhs);
                    const base_mat = try base_vi.matReg(isel);
                    const index_vi = try isel.use(bin_op.rhs);
                    try isel.elemPtr(elem_ptr_ra, base_mat.ra, .add, elem_size, index_vi);
                    try base_mat.finish(isel);
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .ptr_elem_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |elem_ptr_vi| unused: {
                defer elem_ptr_vi.value.deref(isel);
                const elem_ptr_ra = try elem_ptr_vi.value.defReg(isel) orelse break :unused;

                const ty_pl = air.data(air.inst_index).ty_pl;
                const bin_op = isel.air.extraData(Air.Bin, ty_pl.payload).data;
                const elem_size = ty_pl.ty.childType(zcu).abiSize(zcu);

                const base_vi = try isel.use(bin_op.lhs);
                const base_mat = try base_vi.matReg(isel);
                const index_vi = try isel.use(bin_op.rhs);
                try isel.elemPtr(elem_ptr_ra, base_mat.ra, .add, elem_size, index_vi);
                try base_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .array_to_vector => unreachable, // legalize .expand_array_to_vector
        .array_to_slice => {
            if (isel.live_values.fetchRemove(air.inst_index)) |slice_vi| {
                defer slice_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                var ptr_part_it = slice_vi.value.field(ty_op.ty, 0, 8);
                const ptr_part_vi = try ptr_part_it.only(isel);
                try ptr_part_vi.?.move(isel, ty_op.operand);
                var len_part_it = slice_vi.value.field(ty_op.ty, 8, 8);
                const len_part_vi = try len_part_it.only(isel);
                if (try len_part_vi.?.defReg(isel)) |len_ra| try isel.movImmediate(
                    len_ra.x(),
                    isel.air.typeOf(ty_op.operand, ip).childType(zcu).arrayLen(zcu),
                );
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        // The `_safe` variants perform the same float-to-int conversion as the
        // unchecked forms. The additional out-of-range trap they imply is not
        // yet emitted here; the produced value is correct for in-range inputs.
        .int_from_float,
        .int_from_float_optimized,
        .int_from_float_safe,
        .int_from_float_optimized_safe,
        => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                if (!dst_ty.isAbiInt(zcu)) return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                const dst_int_info = dst_ty.intInfo(zcu);
                const src_bits = src_ty.floatBits(isel.target);
                switch (@max(dst_int_info.bits, src_bits)) {
                    0 => unreachable,
                    1...64 => {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (src_bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        const src_ra = if (need_fcvt) try isel.allocVecReg() else src_mat.ra;
                        defer if (need_fcvt) isel.freeReg(src_ra);
                        const dst_reg = switch (dst_int_info.bits) {
                            else => unreachable,
                            1...32 => dst_ra.w(),
                            33...64 => dst_ra.x(),
                        };
                        const src_reg = switch (src_bits) {
                            else => unreachable,
                            16 => if (need_fcvt) src_ra.s() else src_ra.h(),
                            32 => src_ra.s(),
                            64 => src_ra.d(),
                        };
                        try isel.emit(switch (dst_int_info.signedness) {
                            .signed => .fcvtzs(dst_reg, src_reg),
                            .unsigned => .fcvtzu(dst_reg, src_reg),
                        });
                        if (need_fcvt) try isel.emit(.fcvt(src_reg, src_mat.ra.h()));
                        try src_mat.finish(isel);
                    },
                    65...128 => {
                        try call.prepareReturn(isel);
                        switch (dst_int_info.bits) {
                            else => unreachable,
                            1...64 => try call.returnLiveIn(isel, dst_vi.value, .r0),
                            65...128 => {
                                var dst_hi64_it = dst_vi.value.field(dst_ty, 8, 8);
                                const dst_hi64_vi = try dst_hi64_it.only(isel);
                                try call.returnLiveIn(isel, dst_hi64_vi.?, .r1);
                                var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                                const dst_lo64_vi = try dst_lo64_it.only(isel);
                                try call.returnLiveIn(isel, dst_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (dst_int_info.bits) {
                                else => unreachable,
                                1...32 => switch (dst_int_info.signedness) {
                                    .signed => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixhfsi",
                                        32 => "__fixsfsi",
                                        64 => "__fixdfsi",
                                        80 => "__fixxfsi",
                                        128 => "__fixtfsi",
                                    },
                                    .unsigned => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixunshfsi",
                                        32 => "__fixunssfsi",
                                        64 => "__fixunsdfsi",
                                        80 => "__fixunsxfsi",
                                        128 => "__fixunstfsi",
                                    },
                                },
                                33...64 => switch (dst_int_info.signedness) {
                                    .signed => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixhfdi",
                                        32 => "__fixsfdi",
                                        64 => "__fixdfdi",
                                        80 => "__fixxfdi",
                                        128 => "__fixtfdi",
                                    },
                                    .unsigned => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixunshfdi",
                                        32 => "__fixunssfdi",
                                        64 => "__fixunsdfdi",
                                        80 => "__fixunsxfdi",
                                        128 => "__fixunstfdi",
                                    },
                                },
                                65...128 => switch (dst_int_info.signedness) {
                                    .signed => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixhfti",
                                        32 => "__fixsfti",
                                        64 => "__fixdfti",
                                        80 => "__fixxfti",
                                        128 => "__fixtfti",
                                    },
                                    .unsigned => switch (src_bits) {
                                        else => unreachable,
                                        16 => "__fixunshfti",
                                        32 => "__fixunssfti",
                                        64 => "__fixunsdfti",
                                        80 => "__fixunsxfti",
                                        128 => "__fixunstfti",
                                    },
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, src_bits, 1, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        switch (src_bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.paramLiveOut(isel, src_vi, .v0),
                            80 => {
                                var src_hi16_it = src_vi.field(src_ty, 8, 8);
                                const src_hi16_vi = try src_hi16_it.only(isel);
                                try call.paramLiveOut(isel, src_hi16_vi.?, .r1);
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try call.paramLiveOut(isel, src_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                    // Wider integers: `__fixdfei(r: [*]u8, bits, a)` writes the result to memory.
                    else => {
                        try dst_vi.value.defAddr(isel, dst_ty, .{}) orelse break :unused;
                        try call.prepareReturn(isel);
                        try call.finishReturn(isel);
                        try call.prepareCallee(isel);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (dst_int_info.signedness) {
                                .signed => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__fixhfei",
                                    32 => "__fixsfei",
                                    64 => "__fixdfei",
                                    80 => "__fixxfei",
                                    128 => "__fixtfei",
                                },
                                .unsigned => switch (src_bits) {
                                    else => unreachable,
                                    16 => "__fixunshfei",
                                    32 => "__fixunssfei",
                                    64 => "__fixunsdfei",
                                    80 => "__fixunsxfei",
                                    128 => "__fixunstfei",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, src_bits, 1, .r2);
                        try call.finishCallee(isel);
                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        if (src_bits == 80) {
                            // Passed like a 16 byte integer, in an even and an odd register.
                            var src_hi16_it = src_vi.field(src_ty, 8, 8);
                            const src_hi16_vi = try src_hi16_it.only(isel);
                            try call.paramLiveOut(isel, src_hi16_vi.?, .r3);
                            var src_lo64_it = src_vi.field(src_ty, 0, 8);
                            const src_lo64_vi = try src_lo64_it.only(isel);
                            try call.paramLiveOut(isel, src_lo64_vi.?, .r2);
                        } else try call.paramLiveOut(isel, src_vi, .v0);
                        try isel.movImmediate(.x1, dst_int_info.bits);
                        try call.paramAddress(isel, dst_vi.value, .r0);
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .float_from_int => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);

                const ty_op = air.data(air.inst_index).ty_op;
                const dst_ty = ty_op.ty;
                const src_ty = isel.air.typeOf(ty_op.operand, ip);
                const dst_bits = dst_ty.floatBits(isel.target);
                if (!src_ty.isAbiInt(zcu)) return isel.fail("bad {t} {f} {f}", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
                const src_int_info = src_ty.intInfo(zcu);
                switch (@max(dst_bits, src_int_info.bits)) {
                    0 => unreachable,
                    1...64 => {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (dst_bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(dst_ra.h(), dst_ra.s()));
                        const src_vi = try isel.use(ty_op.operand);
                        const src_mat = try src_vi.matReg(isel);
                        const dst_reg = switch (dst_bits) {
                            else => unreachable,
                            16 => if (need_fcvt) dst_ra.s() else dst_ra.h(),
                            32 => dst_ra.s(),
                            64 => dst_ra.d(),
                        };
                        const src_reg = switch (src_int_info.bits) {
                            else => unreachable,
                            1...32 => src_mat.ra.w(),
                            33...64 => src_mat.ra.x(),
                        };
                        try isel.emit(switch (src_int_info.signedness) {
                            .signed => .scvtf(dst_reg, src_reg),
                            .unsigned => .ucvtf(dst_reg, src_reg),
                        });
                        try src_mat.finish(isel);
                    },
                    65...128 => {
                        try call.prepareReturn(isel);
                        switch (dst_bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, dst_vi.value, .v0),
                            80 => {
                                var dst_hi16_it = dst_vi.value.field(dst_ty, 8, 8);
                                const dst_hi16_vi = try dst_hi16_it.only(isel);
                                try call.returnLiveIn(isel, dst_hi16_vi.?, .r1);
                                var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                                const dst_lo64_vi = try dst_lo64_it.only(isel);
                                try call.returnLiveIn(isel, dst_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, dst_bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (src_int_info.bits) {
                                else => unreachable,
                                1...32 => switch (src_int_info.signedness) {
                                    .signed => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floatsihf",
                                        32 => "__floatsisf",
                                        64 => "__floatsidf",
                                        80 => "__floatsixf",
                                        128 => "__floatsitf",
                                    },
                                    .unsigned => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floatunsihf",
                                        32 => "__floatunsisf",
                                        64 => "__floatunsidf",
                                        80 => "__floatunsixf",
                                        128 => "__floatunsitf",
                                    },
                                },
                                33...64 => switch (src_int_info.signedness) {
                                    .signed => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floatdihf",
                                        32 => "__floatdisf",
                                        64 => "__floatdidf",
                                        80 => "__floatdixf",
                                        128 => "__floatditf",
                                    },
                                    .unsigned => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floatundihf",
                                        32 => "__floatundisf",
                                        64 => "__floatundidf",
                                        80 => "__floatundixf",
                                        128 => "__floatunditf",
                                    },
                                },
                                65...128 => switch (src_int_info.signedness) {
                                    .signed => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floattihf",
                                        32 => "__floattisf",
                                        64 => "__floattidf",
                                        80 => "__floattixf",
                                        128 => "__floattitf",
                                    },
                                    .unsigned => switch (dst_bits) {
                                        else => unreachable,
                                        16 => "__floatuntihf",
                                        32 => "__floatuntisf",
                                        64 => "__floatuntidf",
                                        80 => "__floatuntixf",
                                        128 => "__floatuntitf",
                                    },
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const src_vi = try isel.use(ty_op.operand);
                        switch (src_int_info.bits) {
                            else => unreachable,
                            1...64 => try call.paramLiveOut(isel, src_vi, .r0),
                            65...128 => {
                                var src_hi64_it = src_vi.field(src_ty, 8, 8);
                                const src_hi64_vi = try src_hi64_it.only(isel);
                                try call.paramLiveOut(isel, src_hi64_vi.?, .r1);
                                var src_lo64_it = src_vi.field(src_ty, 0, 8);
                                const src_lo64_vi = try src_lo64_it.only(isel);
                                try call.paramLiveOut(isel, src_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                    // Wider integers (up to the 4096 bits of this backend) are passed by address to
                    // compiler_rt's arbitrary-width conversions: `__floateidf(a: [*]const u8, bits)`.
                    else => {
                        try call.prepareReturn(isel);
                        if (dst_bits == 80) {
                            var dst_hi16_it = dst_vi.value.field(dst_ty, 8, 8);
                            const dst_hi16_vi = try dst_hi16_it.only(isel);
                            try call.returnLiveIn(isel, dst_hi16_vi.?, .r1);
                            var dst_lo64_it = dst_vi.value.field(dst_ty, 0, 8);
                            const dst_lo64_vi = try dst_lo64_it.only(isel);
                            try call.returnLiveIn(isel, dst_lo64_vi.?, .r0);
                        } else try call.returnLiveIn(isel, dst_vi.value, .v0);
                        try call.finishReturn(isel);
                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, dst_bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (src_int_info.signedness) {
                                .signed => switch (dst_bits) {
                                    else => unreachable,
                                    16 => "__floateihf",
                                    32 => "__floateisf",
                                    64 => "__floateidf",
                                    80 => "__floateixf",
                                    128 => "__floateitf",
                                },
                                .unsigned => switch (dst_bits) {
                                    else => unreachable,
                                    16 => "__floatuneihf",
                                    32 => "__floatuneisf",
                                    64 => "__floatuneidf",
                                    80 => "__floatuneixf",
                                    128 => "__floatuneitf",
                                },
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.finishCallee(isel);
                        try call.prepareParams(isel);
                        try isel.movImmediate(.x1, src_int_info.bits);
                        try call.paramAddress(isel, try isel.use(ty_op.operand), .r0);
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .memset, .memset_safe => |air_tag| {
            const bin_op = air.data(air.inst_index).bin_op;
            const dst_ty = isel.air.typeOf(bin_op.lhs, ip);
            const dst_info = dst_ty.ptrInfo(zcu);
            const fill_byte: union(enum) { constant: u8, value: Air.Inst.Ref } = fill_byte: {
                if (bin_op.rhs.toInterned()) |fill_val| {
                    if (ip.isUndef(fill_val)) switch (air_tag) {
                        else => unreachable,
                        .memset => break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag,
                        .memset_safe => break :fill_byte .{ .constant = 0xaa },
                    };
                    if (try isel.hasRepeatedByteRepr(.fromInterned(fill_val))) |fill_byte|
                        break :fill_byte .{ .constant = fill_byte };
                }
                switch (dst_ty.indexableElem(zcu).abiSize(zcu)) {
                    0 => unreachable,
                    1 => break :fill_byte .{ .value = bin_op.rhs },
                    2, 4, 8 => |size| {
                        const dst_vi = try isel.use(bin_op.lhs);
                        const ptr_ra = try isel.allocIntReg();
                        const fill_vi = try isel.use(bin_op.rhs);
                        const fill_mat = try fill_vi.matReg(isel);
                        // The loop counts down in it: not where the length is, which may be used later.
                        const len_ra = try isel.allocIntReg();

                        const skip_label = isel.instructions.items.len;
                        _ = try isel.instructions.addOne(gpa);
                        try isel.emit(.sub(len_ra.x(), len_ra.x(), .{ .immediate = 1 }));
                        try isel.emit(switch (size) {
                            else => unreachable,
                            2 => if (fill_mat.ra.isVector())
                                .str(fill_mat.ra.h(), .{ .post_index = .{ .base = ptr_ra.x(), .index = 2 } })
                            else
                                .strh(fill_mat.ra.w(), .{ .post_index = .{ .base = ptr_ra.x(), .index = 2 } }),
                            4 => .str(if (fill_mat.ra.isVector()) fill_mat.ra.s() else fill_mat.ra.w(), .{ .post_index = .{ .base = ptr_ra.x(), .index = 4 } }),
                            8 => .str(if (fill_mat.ra.isVector()) fill_mat.ra.d() else fill_mat.ra.x(), .{ .post_index = .{ .base = ptr_ra.x(), .index = 8 } }),
                        });
                        isel.instructions.items[skip_label] = .cbnz(
                            len_ra.x(),
                            -@as(i21, @intCast((isel.instructions.items.len - 1 - skip_label) << 2)),
                        );
                        switch (dst_info.flags.size) {
                            .one => {
                                const len_imm = ZigType.fromInterned(dst_info.child).arrayLen(zcu);
                                assert(len_imm > 0);
                                try isel.movImmediate(len_ra.x(), len_imm);
                                isel.freeReg(len_ra);
                                try fill_mat.finish(isel);
                                isel.freeReg(ptr_ra);
                                try dst_vi.liveOut(isel, ptr_ra);
                            },
                            .many => unreachable,
                            .slice => {
                                try isel.emit(.cbz(
                                    len_ra.x(),
                                    @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                ));
                                // Before anything else can take its register.
                                isel.freeReg(len_ra);
                                var dst_len_it = dst_vi.field(dst_ty, 8, 8);
                                const dst_len_vi = try dst_len_it.only(isel);
                                try dst_len_vi.?.liveOut(isel, len_ra);
                                try fill_mat.finish(isel);
                                isel.freeReg(ptr_ra);
                                var dst_ptr_it = dst_vi.field(dst_ty, 0, 8);
                                const dst_ptr_vi = try dst_ptr_it.only(isel);
                                try dst_ptr_vi.?.liveOut(isel, ptr_ra);
                            },
                            .c => unreachable,
                        }

                        break :air_tag if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
                    },
                    else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(dst_ty) }),
                }
            };

            try call.prepareReturn(isel);
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            try isel.global_relocs.append(gpa, .{
                .name = "memset",
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            const dst_vi = try isel.use(bin_op.lhs);
            switch (dst_info.flags.size) {
                .one => {
                    try isel.movImmediate(.x2, ZigType.fromInterned(dst_info.child).abiSize(zcu));
                    switch (fill_byte) {
                        .constant => |byte| try isel.movImmediate(.w1, byte),
                        .value => |byte| try call.paramLiveOut(isel, try isel.use(byte), .r1),
                    }
                    try call.paramLiveOut(isel, dst_vi, .r0);
                },
                .many => unreachable,
                .slice => {
                    var dst_ptr_it = dst_vi.field(dst_ty, 0, 8);
                    const dst_ptr_vi = try dst_ptr_it.only(isel);
                    var dst_len_it = dst_vi.field(dst_ty, 8, 8);
                    const dst_len_vi = try dst_len_it.only(isel);
                    try isel.elemPtr(.r2, .zr, .add, ZigType.fromInterned(dst_info.child).abiSize(zcu), dst_len_vi.?);
                    switch (fill_byte) {
                        .constant => |byte| try isel.movImmediate(.w1, byte),
                        .value => |byte| try call.paramLiveOut(isel, try isel.use(byte), .r1),
                    }
                    try call.paramLiveOut(isel, dst_ptr_vi.?, .r0);
                },
                .c => unreachable,
            }
            try call.finishParams(isel);

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .memcpy, .memmove => |air_tag| {
            const bin_op = air.data(air.inst_index).bin_op;
            const dst_ty = isel.air.typeOf(bin_op.lhs, ip);
            const dst_info = dst_ty.ptrInfo(zcu);

            try call.prepareReturn(isel);
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            try isel.global_relocs.append(gpa, .{
                .name = @tagName(air_tag),
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            switch (dst_info.flags.size) {
                .one => {
                    const dst_vi = try isel.use(bin_op.lhs);
                    const src_vi = try isel.use(bin_op.rhs);
                    try isel.movImmediate(.x2, ZigType.fromInterned(dst_info.child).abiSize(zcu));
                    try call.paramLiveOut(isel, src_vi, .r1);
                    try call.paramLiveOut(isel, dst_vi, .r0);
                },
                .many => unreachable,
                .slice => {
                    const dst_vi = try isel.use(bin_op.lhs);
                    var dst_ptr_it = dst_vi.field(dst_ty, 0, 8);
                    const dst_ptr_vi = try dst_ptr_it.only(isel);
                    var dst_len_it = dst_vi.field(dst_ty, 8, 8);
                    const dst_len_vi = try dst_len_it.only(isel);
                    const src_vi = try isel.use(bin_op.rhs);
                    try isel.elemPtr(.r2, .zr, .add, ZigType.fromInterned(dst_info.child).abiSize(zcu), dst_len_vi.?);
                    try call.paramLiveOut(isel, src_vi, .r1);
                    try call.paramLiveOut(isel, dst_ptr_vi.?, .r0);
                },
                .c => unreachable,
            }
            try call.finishParams(isel);

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .atomic_load => {
            const atomic_load = air.data(air.inst_index).atomic_load;
            const ptr_ty = isel.air.typeOf(atomic_load.ptr, ip);
            const ptr_info = ptr_ty.ptrInfo(zcu);
            if (atomic_load.order != .unordered and isel.isAtomic128(atomic_load.ptr)) {
                // An unused result still takes the lock, which orders memory like the load would.
                const dst = isel.live_values.fetchRemove(air.inst_index);
                defer if (dst) |dst_vi| dst_vi.value.deref(isel);
                try isel.atomic128Call("__atomic_load_16", if (dst) |dst_vi| dst_vi.value else null, .fromInterned(ptr_info.child), &.{
                    .{ .value = .{ .ref = atomic_load.ptr, .ra = .r0 } },
                    .{ .imm = .{ .value = 5, .ra = .r1 } },
                });
                if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
                break :air_tag;
            }
            if (atomic_load.order == .acquire or atomic_load.order == .seq_cst) {
                try isel.orderedAtomicLoad(air.inst_index, atomic_load.ptr);
                if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
                break :air_tag;
            }
            assert(atomic_load.order == .unordered or atomic_load.order == .monotonic);
            // Newly supported monotonic loads must lower to one aligned access.
            if (atomic_load.order == .monotonic) _ = try isel.atomicInteger(atomic_load.ptr);
            if (ptr_info.packed_offset.host_size > 0) return isel.fail("packed atomic load", .{});

            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| {
                defer dst_vi.value.deref(isel);
                var ptr_mat: ?Value.Materialize = null;
                var dst_part_it = dst_vi.value.parts(isel);
                while (dst_part_it.next()) |dst_part_vi| {
                    const dst_ra = try dst_part_vi.defReg(isel) orelse continue;
                    if (ptr_mat == null) {
                        const ptr_vi = try isel.use(atomic_load.ptr);
                        ptr_mat = try ptr_vi.matReg(isel);
                    }
                    try isel.emit(switch (dst_part_vi.size(isel)) {
                        else => |size| return isel.fail("bad atomic load size of {d} from {f}", .{
                            size, isel.fmtType(ptr_ty),
                        }),
                        1 => switch (dst_part_vi.signedness(isel)) {
                            .signed => .ldrsb(dst_ra.w(), .{ .unsigned_offset = .{
                                .base = ptr_mat.?.ra.x(),
                                .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                            } }),
                            .unsigned => .ldrb(dst_ra.w(), .{ .unsigned_offset = .{
                                .base = ptr_mat.?.ra.x(),
                                .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                            } }),
                        },
                        2 => switch (dst_part_vi.signedness(isel)) {
                            .signed => .ldrsh(dst_ra.w(), .{ .unsigned_offset = .{
                                .base = ptr_mat.?.ra.x(),
                                .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                            } }),
                            .unsigned => .ldrh(dst_ra.w(), .{ .unsigned_offset = .{
                                .base = ptr_mat.?.ra.x(),
                                .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                            } }),
                        },
                        4 => .ldr(dst_ra.w(), .{ .unsigned_offset = .{
                            .base = ptr_mat.?.ra.x(),
                            .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                        } }),
                        8 => .ldr(dst_ra.x(), .{ .unsigned_offset = .{
                            .base = ptr_mat.?.ra.x(),
                            .offset = @intCast(dst_part_vi.get(isel).offset_from_parent),
                        } }),
                    });
                }
                if (ptr_mat) |mat| try mat.finish(isel);
            } else if (ptr_info.flags.is_volatile) return isel.fail("volatile atomic load", .{});

            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .atomic_store_monotonic, .atomic_store_release, .atomic_store_seq_cst => |tag| {
            const store = air.data(air.inst_index).bin_op;
            try isel.atomicIntStore(store.lhs, store.rhs, tag == .atomic_store_release or tag == .atomic_store_seq_cst);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .atomic_rmw => {
            const pl_op = air.data(air.inst_index).pl_op;
            const rmw = isel.air.extraData(Air.AtomicRmw, pl_op.payload).data;
            try isel.atomicIntRmw(air.inst_index, rmw.op(), pl_op.operand, rmw.operand, rmw.ordering());
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .cmpxchg_strong, .cmpxchg_weak => |tag| {
            const ty_pl = air.data(air.inst_index).ty_pl;
            const cmpxchg = isel.air.extraData(Air.Cmpxchg, ty_pl.payload).data;
            try isel.atomicIntCmpxchg(air.inst_index, ty_pl.ty, cmpxchg, tag == .cmpxchg_strong);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .error_name => {
            if (isel.live_values.fetchRemove(air.inst_index)) |name_vi| unused: {
                defer name_vi.value.deref(isel);
                var ptr_part_it = name_vi.value.field(.slice_const_u8_sentinel_0, 0, 8);
                const ptr_part_vi = try ptr_part_it.only(isel);
                const ptr_part_ra = try ptr_part_vi.?.defReg(isel);
                var len_part_it = name_vi.value.field(.slice_const_u8_sentinel_0, 8, 8);
                const len_part_vi = try len_part_it.only(isel);
                const len_part_ra = len_part_ra: {
                    // As for the halves of a wide shift: not the register of the pointer.
                    const ptr_part_lock: RegLock = if (ptr_part_ra) |ra| isel.tryLockReg(ra) else .empty;
                    defer ptr_part_lock.unlock(isel);
                    break :len_part_ra try len_part_vi.?.defReg(isel);
                };
                if (ptr_part_ra == null and len_part_ra == null) break :unused;

                const un_op = air.data(air.inst_index).un_op;
                const error_vi = try isel.use(un_op);
                const error_mat = try error_vi.matReg(isel);
                const ptr_ra = try isel.allocIntReg();
                defer isel.freeReg(ptr_ra);
                const start_ra, const end_ra = range_ras: {
                    const name_lock: RegLock = if (len_part_ra != null) if (ptr_part_ra) |name_ptr_ra|
                        isel.tryLockReg(name_ptr_ra)
                    else
                        .empty else .empty;
                    defer name_lock.unlock(isel);
                    break :range_ras .{ try isel.allocIntReg(), try isel.allocIntReg() };
                };
                defer {
                    isel.freeReg(start_ra);
                    isel.freeReg(end_ra);
                }
                if (len_part_ra) |name_len_ra| try isel.emit(.sub(
                    name_len_ra.w(),
                    end_ra.w(),
                    .{ .register = start_ra.w() },
                ));
                if (ptr_part_ra) |name_ptr_ra| try isel.emit(.add(
                    name_ptr_ra.x(),
                    ptr_ra.x(),
                    .{ .extended_register = .{
                        .register = start_ra.w(),
                        .extend = .{ .uxtw = 0 },
                    } },
                ));
                if (len_part_ra) |_| try isel.emit(.sub(end_ra.w(), end_ra.w(), .{ .immediate = 1 }));
                try isel.emit(.ldp(start_ra.w(), end_ra.w(), .{ .base = start_ra.x() }));
                try isel.emit(.add(start_ra.x(), ptr_ra.x(), .{ .extended_register = .{
                    .register = error_mat.ra.w(),
                    .extend = switch (zcu.errorSetBits()) {
                        else => unreachable,
                        1...8 => .{ .uxtb = 2 },
                        9...16 => .{ .uxth = 2 },
                        17...32 => .{ .uxtw = 2 },
                    },
                } }));
                try isel.lazy_relocs.append(gpa, .{
                    .symbol = .{ .kind = .const_data, .ty = .anyerror_type },
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.add(ptr_ra.x(), ptr_ra.x(), .{ .immediate = 0 }));
                try isel.lazy_relocs.append(gpa, .{
                    .symbol = .{ .kind = .const_data, .ty = .anyerror_type },
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.adrp(ptr_ra.x(), 0));
                try error_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .aggregate_init => {
            if (isel.live_values.fetchRemove(air.inst_index)) |agg_vi| {
                defer agg_vi.value.deref(isel);

                const ty_pl = air.data(air.inst_index).ty_pl;
                const agg_ty = ty_pl.ty;
                switch (ip.indexToKey(agg_ty.toIntern())) {
                    .array_type => |array_type| {
                        const elems: []const Air.Inst.Ref =
                            @ptrCast(isel.air.extra.items[ty_pl.payload..][0..@intCast(array_type.len)]);
                        var elem_offset: u64 = 0;
                        const elem_size = ZigType.fromInterned(array_type.child).abiSize(zcu);
                        for (elems) |elem| {
                            try agg_vi.value.copyIntoField(isel, agg_ty, elem_offset, try isel.use(elem), .fromInterned(array_type.child));
                            elem_offset += elem_size;
                        }
                        switch (array_type.sentinel) {
                            .none => {},
                            else => |sentinel| {
                                try agg_vi.value.copyIntoField(isel, agg_ty, elem_offset, try isel.use(.fromIntern(sentinel)), .fromInterned(array_type.child));
                            },
                        }
                    },
                    .struct_type => {
                        const loaded_struct = ip.loadStructType(agg_ty.toIntern());
                        const elems: []const Air.Inst.Ref =
                            @ptrCast(isel.air.extra.items[ty_pl.payload..][0..loaded_struct.field_types.len]);
                        var field_offset: u64 = 0;
                        var field_it = loaded_struct.iterateRuntimeOrder(ip);
                        while (field_it.next()) |field_index| {
                            const field_ty: ZigType = .fromInterned(loaded_struct.field_types.get(ip)[field_index]);
                            field_offset = loaded_struct.field_offsets.get(ip)[field_index];
                            const field_size = field_ty.abiSize(zcu);
                            if (field_size == 0) continue;
                            try agg_vi.value.copyIntoField(isel, agg_ty, field_offset, try isel.use(elems[field_index]), field_ty);
                            field_offset += field_size;
                        }
                        assert(loaded_struct.alignment.forward(field_offset) == agg_vi.value.size(isel));
                    },
                    .tuple_type => |tuple_type| {
                        const elems: []const Air.Inst.Ref =
                            @ptrCast(isel.air.extra.items[ty_pl.payload..][0..tuple_type.types.len]);
                        var tuple_align: InternPool.Alignment = .@"1";
                        var field_offset: u64 = 0;
                        for (
                            tuple_type.types.get(ip),
                            tuple_type.values.get(ip),
                            elems,
                        ) |field_ty_index, field_val, elem| {
                            if (field_val != .none) continue;
                            const field_ty: ZigType = .fromInterned(field_ty_index);
                            const field_align = field_ty.abiAlignment(zcu);
                            tuple_align = tuple_align.maxStrict(field_align);
                            field_offset = field_align.forward(field_offset);
                            const field_size = field_ty.abiSize(zcu);
                            if (field_size == 0) continue;
                            try agg_vi.value.copyIntoField(isel, agg_ty, field_offset, try isel.use(elem), field_ty);
                            field_offset += field_size;
                        }
                        assert(tuple_align.forward(field_offset) == agg_vi.value.size(isel));
                    },
                    .vector_type => |vector_type| {
                        const elems: []const Air.Inst.Ref =
                            @ptrCast(isel.air.extra.items[ty_pl.payload..][0..@intCast(vector_type.len)]);
                        try isel.vecAggregateInit(agg_vi.value, agg_ty, elems);
                    },
                    else => return isel.fail("aggregate init {f}", .{isel.fmtType(agg_ty)}),
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .union_init => |air_tag| {
            if (isel.live_values.fetchRemove(air.inst_index)) |union_vi| unused: {
                defer union_vi.value.deref(isel);

                const ty_pl = air.data(air.inst_index).ty_pl;
                const extra = isel.air.extraData(Air.UnionInit, ty_pl.payload).data;
                const union_ty = ty_pl.ty;
                const loaded_union = ip.loadUnionType(union_ty.toIntern());
                const union_layout = ZigType.getUnionLayout(loaded_union, zcu);

                if (union_layout.tag_size > 0) unused_tag: {
                    const loaded_tag = ip.loadEnumType(loaded_union.enum_tag_type);
                    var tag_it = union_vi.value.field(union_ty, union_layout.tagOffset(), union_layout.tag_size);
                    const tag_vi = try tag_it.only(isel);
                    const tag_ra = try tag_vi.?.defReg(isel) orelse break :unused_tag;
                    switch (union_layout.tag_size) {
                        0 => unreachable,
                        1...4 => try isel.movImmediate(tag_ra.w(), @as(u32, switch (loaded_tag.field_values.len) {
                            0 => extra.field_index,
                            else => switch (ip.indexToKey(loaded_tag.field_values.get(ip)[extra.field_index]).int.storage) {
                                .u64 => |imm| @intCast(imm),
                                .i64 => |imm| @bitCast(@as(i32, @intCast(imm))),
                                else => unreachable,
                            },
                        })),
                        5...8 => try isel.movImmediate(tag_ra.x(), switch (loaded_tag.field_values.len) {
                            0 => extra.field_index,
                            else => switch (ip.indexToKey(loaded_tag.field_values.get(ip)[extra.field_index]).int.storage) {
                                .u64 => |imm| imm,
                                .i64 => |imm| @bitCast(imm),
                                else => unreachable,
                            },
                        }),
                        else => return isel.fail("too big {t} {f}", .{ air_tag, isel.fmtType(union_ty) }),
                    }
                }
                // The payload is copied in bulk, so we only need its address, without
                // decomposing the opaque payload into register parts. It lies after the tag
                // when no payload needs a greater alignment than the tag.
                try union_vi.value.defAddr(isel, union_ty, .{}) orelse break :unused;

                try call.prepareReturn(isel);
                try call.finishReturn(isel);

                try call.prepareCallee(isel);
                try isel.global_relocs.append(gpa, .{
                    .name = "memcpy",
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.bl(0));
                try call.finishCallee(isel);

                try call.prepareParams(isel);
                const init_vi = try isel.use(extra.init);
                try isel.movImmediate(.x2, init_vi.size(isel));
                try call.paramAddress(isel, init_vi, .r1);
                try call.paramFieldAddress(isel, union_vi.value, union_ty, union_layout.payloadOffset(), .r0);
                try call.finishParams(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .prefetch => {
            const prefetch = air.data(air.inst_index).prefetch;
            if (!(prefetch.rw == .write and prefetch.cache == .instruction)) {
                const maybe_slice_ty = isel.air.typeOf(prefetch.ptr, ip);
                const maybe_slice_vi = try isel.use(prefetch.ptr);
                const ptr_vi = if (maybe_slice_ty.isSlice(zcu)) ptr_vi: {
                    var ptr_part_it = maybe_slice_vi.field(maybe_slice_ty, 0, 8);
                    const ptr_part_vi = try ptr_part_it.only(isel);
                    break :ptr_vi ptr_part_vi.?;
                } else maybe_slice_vi;
                const ptr_mat = try ptr_vi.matReg(isel);
                try isel.emit(.prfm(.{
                    .policy = switch (prefetch.locality) {
                        1, 2, 3 => .keep,
                        0 => .strm,
                    },
                    .target = switch (prefetch.locality) {
                        0, 3 => .l1,
                        2 => .l2,
                        1 => .l3,
                    },
                    .type = switch (prefetch.rw) {
                        .read => switch (prefetch.cache) {
                            .data => .pld,
                            .instruction => .pli,
                        },
                        .write => switch (prefetch.cache) {
                            .data => .pst,
                            .instruction => unreachable,
                        },
                    },
                }, .{ .base = ptr_mat.ra.x() }));
                try ptr_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .mul_add => {
            if (isel.live_values.fetchRemove(air.inst_index)) |res_vi| unused: {
                defer res_vi.value.deref(isel);

                const pl_op = air.data(air.inst_index).pl_op;
                const bin_op = isel.air.extraData(Air.Bin, pl_op.payload).data;
                const ty = isel.air.typeOf(pl_op.operand, ip);
                switch (ty.floatBits(isel.target)) {
                    else => unreachable,
                    16, 32, 64 => |bits| {
                        const res_ra = try res_vi.value.defReg(isel) orelse break :unused;
                        const need_fcvt = switch (bits) {
                            else => unreachable,
                            16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                            32, 64 => false,
                        };
                        if (need_fcvt) try isel.emit(.fcvt(res_ra.h(), res_ra.s()));
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const addend_vi = try isel.use(pl_op.operand);
                        const lhs_mat = try lhs_vi.matReg(isel);
                        const rhs_mat = try rhs_vi.matReg(isel);
                        const addend_mat = try addend_vi.matReg(isel);
                        const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(lhs_ra);
                        const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
                        defer if (need_fcvt) isel.freeReg(rhs_ra);
                        const addend_ra = if (need_fcvt) try isel.allocVecReg() else addend_mat.ra;
                        defer if (need_fcvt) isel.freeReg(addend_ra);
                        try isel.emit(bits: switch (bits) {
                            else => unreachable,
                            16 => if (need_fcvt)
                                continue :bits 32
                            else
                                .fmadd(res_ra.h(), lhs_ra.h(), rhs_ra.h(), addend_ra.h()),
                            32 => .fmadd(res_ra.s(), lhs_ra.s(), rhs_ra.s(), addend_ra.s()),
                            64 => .fmadd(res_ra.d(), lhs_ra.d(), rhs_ra.d(), addend_ra.d()),
                        });
                        if (need_fcvt) {
                            try isel.emit(.fcvt(addend_ra.s(), addend_mat.ra.h()));
                            try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                            try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
                        }
                        try addend_mat.finish(isel);
                        try rhs_mat.finish(isel);
                        try lhs_mat.finish(isel);
                    },
                    80, 128 => |bits| {
                        try call.prepareReturn(isel);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => try call.returnLiveIn(isel, res_vi.value, .v0),
                            80 => {
                                var res_hi16_it = res_vi.value.field(ty, 8, 8);
                                const res_hi16_vi = try res_hi16_it.only(isel);
                                try call.returnLiveIn(isel, res_hi16_vi.?, .r1);
                                var res_lo64_it = res_vi.value.field(ty, 0, 8);
                                const res_lo64_vi = try res_lo64_it.only(isel);
                                try call.returnLiveIn(isel, res_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishReturn(isel);

                        try call.prepareCallee(isel);
                        try call.softFloatReturn(isel, bits);
                        try isel.global_relocs.append(gpa, .{
                            .name = switch (bits) {
                                else => unreachable,
                                16 => "__fmah",
                                32 => "fmaf",
                                64 => "fma",
                                80 => "__fmax",
                                128 => "fmaf128",
                            },
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.bl(0));
                        try call.softFloatParams(isel, bits, 3, .r0);
                        try call.finishCallee(isel);

                        try call.prepareParams(isel);
                        const lhs_vi = try isel.use(bin_op.lhs);
                        const rhs_vi = try isel.use(bin_op.rhs);
                        const addend_vi = try isel.use(pl_op.operand);
                        switch (bits) {
                            else => unreachable,
                            16, 32, 64, 128 => {
                                try call.paramLiveOut(isel, addend_vi, .v2);
                                try call.paramLiveOut(isel, rhs_vi, .v1);
                                try call.paramLiveOut(isel, lhs_vi, .v0);
                            },
                            80 => {
                                var addend_hi16_it = addend_vi.field(ty, 8, 8);
                                const addend_hi16_vi = try addend_hi16_it.only(isel);
                                try call.paramLiveOut(isel, addend_hi16_vi.?, .r5);
                                var addend_lo64_it = addend_vi.field(ty, 0, 8);
                                const addend_lo64_vi = try addend_lo64_it.only(isel);
                                try call.paramLiveOut(isel, addend_lo64_vi.?, .r4);
                                var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                                const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                                var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                                const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                                var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                                const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                                try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                                var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                                const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                                try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                            },
                        }
                        try call.finishParams(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .field_parent_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |dst_vi| unused: {
                defer dst_vi.value.deref(isel);
                const ty_pl = air.data(air.inst_index).ty_pl;
                const extra = isel.air.extraData(Air.FieldParentPtr, ty_pl.payload).data;
                switch (codegen.fieldOffset(
                    ty_pl.ty,
                    isel.air.typeOf(extra.field_ptr, ip),
                    extra.field_index,
                    zcu,
                )) {
                    0 => try dst_vi.value.move(isel, extra.field_ptr),
                    else => |field_offset| {
                        const dst_ra = try dst_vi.value.defReg(isel) orelse break :unused;
                        const src_vi = try isel.use(extra.field_ptr);
                        const src_mat = try src_vi.matReg(isel);
                        try isel.addOffset(.sub, dst_ra, src_mat.ra, field_offset);
                        try src_mat.finish(isel);
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .wasm_memory_size, .wasm_memory_grow => unreachable,
        .cmp_lte_errors_len => {
            if (isel.live_values.fetchRemove(air.inst_index)) |is_vi| unused: {
                defer is_vi.value.deref(isel);
                const is_ra = try is_vi.value.defReg(isel) orelse break :unused;
                try isel.emit(.csinc(is_ra.w(), .wzr, .wzr, .invert(.ls)));

                const un_op = air.data(air.inst_index).un_op;
                const error_vi = try isel.use(un_op);
                const error_mat = try error_vi.matReg(isel);
                const ptr_ra = try isel.allocIntReg();
                defer isel.freeReg(ptr_ra);
                try isel.emit(.subs(.wzr, error_mat.ra.w(), .{ .register = ptr_ra.w() }));
                try isel.lazy_relocs.append(gpa, .{
                    .symbol = .{ .kind = .const_data, .ty = .anyerror_type },
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.ldr(ptr_ra.w(), .{ .base = ptr_ra.x() }));
                try isel.lazy_relocs.append(gpa, .{
                    .symbol = .{ .kind = .const_data, .ty = .anyerror_type },
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.adrp(ptr_ra.x(), 0));
                try error_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .runtime_nav_ptr => {
            if (isel.live_values.fetchRemove(air.inst_index)) |ptr_vi| unused: {
                defer ptr_vi.value.deref(isel);
                const ptr_ra = try ptr_vi.value.defReg(isel) orelse break :unused;

                const ty_nav = air.data(air.inst_index).ty_nav;
                const nav = ip.getNav(ty_nav.nav);
                if (nav.resolved.?.@"threadlocal" and zcu.comp.config.any_non_single_threaded and
                    ZigType.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu))
                {
                    if (!codegen.aarch64.hasThreadLocal(isel.target) or
                        // In these files the linker finds the descriptor of a library's variable too.
                        (nav.getExtern(ip) != null and isel.target.ofmt != .macho and isel.target.ofmt != .elf))
                        return isel.fail("thread-local variables of this kind are not supported on this target", .{});
                    if (codegen.aarch64.hasTlsDescriptor(zcu, ty_nav.nav)) {
                        const words = codegen.aarch64.tlsDescriptorCode(@intCast(@backingInt(ptr_ra) - @backingInt(Register.Alias.r0)));
                        const relocs = codegen.aarch64.tls_descriptor_relocs;
                        var word_index = words.len;
                        while (word_index > 0) {
                            word_index -= 1;
                            if (word_index >= relocs[0] and word_index < relocs[1]) try isel.nav_relocs.append(gpa, .{
                                .nav = ty_nav.nav,
                                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                            });
                            try isel.emit(@bitCast(words[word_index]));
                        }
                        break :unused;
                    }
                    if (isel.target.os.tag.isDarwin()) {
                        try isel.threadLocalDescriptor(ty_nav.nav, ptr_ra);
                        break :unused;
                    }
                    // The variable lies at a link-time constant offset from the thread pointer (TPIDR_EL0),
                    // or on Windows from the block of this module. Emitted backward: that base,
                    // add #hi12, lsl #12, add #lo12.
                    try isel.nav_relocs.append(gpa, .{
                        .nav = ty_nav.nav,
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    });
                    try isel.emit(.add(ptr_ra.x(), ptr_ra.x(), .{ .immediate = 0 }));
                    try isel.nav_relocs.append(gpa, .{
                        .nav = ty_nav.nav,
                        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                    });
                    try isel.emit(.add(ptr_ra.x(), ptr_ra.x(), .{ .shifted_immediate = .{ .immediate = 0, .lsl = .@"12" } }));
                    if (isel.target.os.tag != .windows) try isel.emit(.mrs(ptr_ra.x(), .tpidr_el0)) else {
                        // The block of this module, from the array in the thread environment block:
                        // ldr ptr, [x18, #0x58]; adrp/ldr index, _tls_index; ldr ptr, [ptr, index, uxtw #3].
                        const ptr_lock = isel.lockRegIfFree(ptr_ra);
                        defer ptr_lock.unlock(isel);
                        const index_ra = try isel.allocIntReg();
                        defer isel.freeReg(index_ra);
                        try isel.emit(.ldr(ptr_ra.x(), .{ .extended_register = .{
                            .base = ptr_ra.x(),
                            .index = index_ra.w(),
                            .extend = .{ .uxtw = 3 },
                        } }));
                        try isel.global_relocs.append(gpa, .{
                            .name = "_tls_index",
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.ldr(index_ra.w(), .{ .unsigned_offset = .{ .base = index_ra.x(), .offset = 0 } }));
                        try isel.global_relocs.append(gpa, .{
                            .name = "_tls_index",
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.adrp(index_ra.x(), 0));
                        try isel.emit(.ldr(ptr_ra.x(), .{ .unsigned_offset = .{ .base = .x18, .offset = 0x58 } }));
                    }
                } else if (nav.getExtern(ip) != null or // also of an opaque type, which has no size
                    ZigType.fromInterned(nav.resolved.?.type).isRuntimeFnOrHasRuntimeBits(zcu)) switch (true) {
                    false => {
                        try isel.nav_relocs.append(gpa, .{
                            .nav = ty_nav.nav,
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.adr(ptr_ra.x(), 0));
                    },
                    true => {
                        try isel.nav_relocs.append(gpa, .{
                            .nav = ty_nav.nav,
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        if (codegen.aarch64.isIndirect(isel.target, ip, ty_nav.nav))
                            try isel.emit(.ldr(ptr_ra.x(), .{ .unsigned_offset = .{ .base = ptr_ra.x(), .offset = 0 } }))
                        else
                            try isel.emit(.add(ptr_ra.x(), ptr_ra.x(), .{ .immediate = 0 }));
                        try isel.nav_relocs.append(gpa, .{
                            .nav = ty_nav.nav,
                            .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                        });
                        try isel.emit(.adrp(ptr_ra.x(), 0));
                    },
                } else try isel.movImmediate(ptr_ra.x(), zcu.navAlignment(ty_nav.nav).forward(0xaaaaaaaaaaaaaaaa));
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .c_va_arg => {
            const maybe_arg_vi = isel.live_values.fetchRemove(air.inst_index);
            defer if (maybe_arg_vi) |arg_vi| arg_vi.value.deref(isel);
            const ty_op = air.data(air.inst_index).ty_op;
            const ty = ty_op.ty;
            // As in C, a smaller float is passed as an `f64`.
            const narrow_float = ty.isRuntimeFloat() and ty.floatBits(isel.target) < 64;
            var param_it: CallAbiIterator = .init;
            const param_vi = try param_it.param(isel, if (narrow_float) .f64 else ty);
            defer param_vi.?.deref(isel);
            const passed_vi = switch (param_vi.?.parent(isel)) {
                .unallocated => param_vi.?,
                .stack_slot, .value, .constant => unreachable,
                .address => return isel.fail("{f} as a variable argument is not supported by this backend", .{isel.fmtType(ty)}),
            };
            const passed_is_vector = passed_vi.isVector(isel);
            // Arguments on the stack take whole 8 byte slots.
            const passed_size: u5 = @intCast(@max(8, passed_vi.alignment(isel).forward(passed_vi.size(isel))));
            // The save area has 8 bytes for a general register and 16 for a vector register.
            const saved_size: u5 = if (passed_is_vector) 16 else @intCast(std.mem.alignForward(u64, passed_size, 8));

            const va_list_ptr_vi = try isel.use(ty_op.operand);
            const va_list_ptr_mat = try va_list_ptr_vi.matReg(isel);
            const offs_ra = try isel.allocIntReg();
            defer isel.freeReg(offs_ra);
            const stack_ra = try isel.allocIntReg();
            defer isel.freeReg(stack_ra);

            var part_vis: [2]Value.Index = undefined;
            var arg_part_ras: [2]?Register.Alias = @splat(null);
            const parts_len = parts_len: {
                var parts_len: u2 = 0;
                var part_it = passed_vi.parts(isel);
                while (part_it.next()) |part_vi| : (parts_len += 1) {
                    part_vis[parts_len] = part_vi;
                    const arg_vi = maybe_arg_vi orelse continue;
                    if (narrow_float) {
                        const arg_ra = try arg_vi.value.defReg(isel) orelse continue;
                        try isel.emit(.fcvt(if (ty.floatBits(isel.target) == 16) arg_ra.h() else arg_ra.s(), arg_ra.d()));
                        arg_part_ras[parts_len] = arg_ra;
                        continue;
                    }
                    const part_offset, const part_size = part_vi.position(isel);
                    var arg_part_it = arg_vi.value.field(ty, part_offset, part_size);
                    const arg_part_vi = try arg_part_it.only(isel);
                    arg_part_ras[parts_len] = try arg_part_vi.?.defReg(isel);
                }
                break :parts_len parts_len;
            };
            if (parts_len == 2 and part_vis[0].isVector(isel))
                return isel.fail("{f} as a variable argument is not supported by this backend", .{isel.fmtType(ty)});

            const done_label = isel.instructions.items.len;
            try isel.emit(.str(stack_ra.x(), .{ .unsigned_offset = .{
                .base = va_list_ptr_mat.ra.x(),
                .offset = 0,
            } }));
            try isel.emit(switch (parts_len) {
                else => unreachable,
                1 => if (arg_part_ras[0]) |arg_part_ra| switch (part_vis[0].size(isel)) {
                    else => unreachable,
                    1 => if (arg_part_ra.isVector()) .ldr(arg_part_ra.b(), .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } }) else switch (part_vis[0].signedness(isel)) {
                        .signed => .ldrsb(arg_part_ra.w(), .{ .post_index = .{
                            .base = stack_ra.x(),
                            .index = passed_size,
                        } }),
                        .unsigned => .ldrb(arg_part_ra.w(), .{ .post_index = .{
                            .base = stack_ra.x(),
                            .index = passed_size,
                        } }),
                    },
                    2 => if (arg_part_ra.isVector()) .ldr(arg_part_ra.h(), .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } }) else switch (part_vis[0].signedness(isel)) {
                        .signed => .ldrsh(arg_part_ra.w(), .{ .post_index = .{
                            .base = stack_ra.x(),
                            .index = passed_size,
                        } }),
                        .unsigned => .ldrh(arg_part_ra.w(), .{ .post_index = .{
                            .base = stack_ra.x(),
                            .index = passed_size,
                        } }),
                    },
                    4 => .ldr(if (arg_part_ra.isVector()) arg_part_ra.s() else arg_part_ra.w(), .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } }),
                    8 => .ldr(if (arg_part_ra.isVector()) arg_part_ra.d() else arg_part_ra.x(), .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } }),
                    16 => .ldr(arg_part_ra.q(), .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } }),
                } else .add(stack_ra.x(), stack_ra.x(), .{ .immediate = passed_size }),
                2 => if (arg_part_ras[0] != null or arg_part_ras[1] != null) .ldp(
                    @as(Register.Alias, arg_part_ras[0] orelse .zr).x(),
                    @as(Register.Alias, arg_part_ras[1] orelse .zr).x(),
                    .{ .post_index = .{
                        .base = stack_ra.x(),
                        .index = passed_size,
                    } },
                ) else .add(stack_ra.x(), stack_ra.x(), .{ .immediate = passed_size }),
            });
            try isel.emit(.ldr(stack_ra.x(), .{ .unsigned_offset = .{
                .base = va_list_ptr_mat.ra.x(),
                .offset = 0,
            } }));
            switch (isel.va_list) {
                .other => {},
                .sysv => {
                    const stack_label = isel.instructions.items.len;
                    try isel.emit(.b(
                        @intCast((isel.instructions.items.len + 1 - done_label) << 2),
                    ));
                    switch (parts_len) {
                        else => unreachable,
                        1 => if (arg_part_ras[0]) |arg_part_ra| try isel.emit(switch (part_vis[0].size(isel)) {
                            else => unreachable,
                            1 => if (arg_part_ra.isVector()) .ldr(arg_part_ra.b(), .{ .extended_register = .{
                                .base = stack_ra.x(),
                                .index = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }) else switch (part_vis[0].signedness(isel)) {
                                .signed => .ldrsb(arg_part_ra.w(), .{ .extended_register = .{
                                    .base = stack_ra.x(),
                                    .index = offs_ra.w(),
                                    .extend = .{ .sxtw = 0 },
                                } }),
                                .unsigned => .ldrb(arg_part_ra.w(), .{ .extended_register = .{
                                    .base = stack_ra.x(),
                                    .index = offs_ra.w(),
                                    .extend = .{ .sxtw = 0 },
                                } }),
                            },
                            2 => if (arg_part_ra.isVector()) .ldr(arg_part_ra.h(), .{ .extended_register = .{
                                .base = stack_ra.x(),
                                .index = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }) else switch (part_vis[0].signedness(isel)) {
                                .signed => .ldrsh(arg_part_ra.w(), .{ .extended_register = .{
                                    .base = stack_ra.x(),
                                    .index = offs_ra.w(),
                                    .extend = .{ .sxtw = 0 },
                                } }),
                                .unsigned => .ldrh(arg_part_ra.w(), .{ .extended_register = .{
                                    .base = stack_ra.x(),
                                    .index = offs_ra.w(),
                                    .extend = .{ .sxtw = 0 },
                                } }),
                            },
                            4 => .ldr(if (arg_part_ra.isVector()) arg_part_ra.s() else arg_part_ra.w(), .{ .extended_register = .{
                                .base = stack_ra.x(),
                                .index = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }),
                            8 => .ldr(if (arg_part_ra.isVector()) arg_part_ra.d() else arg_part_ra.x(), .{ .extended_register = .{
                                .base = stack_ra.x(),
                                .index = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }),
                            16 => .ldr(arg_part_ra.q(), .{ .extended_register = .{
                                .base = stack_ra.x(),
                                .index = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }),
                        }),
                        2 => if (arg_part_ras[0] != null or arg_part_ras[1] != null) {
                            try isel.emit(.ldp(
                                @as(Register.Alias, arg_part_ras[0] orelse .zr).x(),
                                @as(Register.Alias, arg_part_ras[1] orelse .zr).x(),
                                .{ .base = stack_ra.x() },
                            ));
                            try isel.emit(.add(stack_ra.x(), stack_ra.x(), .{ .extended_register = .{
                                .register = offs_ra.w(),
                                .extend = .{ .sxtw = 0 },
                            } }));
                        },
                    }
                    try isel.emit(.ldr(stack_ra.x(), .{ .unsigned_offset = .{
                        .base = va_list_ptr_mat.ra.x(),
                        .offset = if (passed_is_vector) 16 else 8,
                    } }));
                    try isel.emit(.@"b."(
                        .gt,
                        @intCast((isel.instructions.items.len + 1 - stack_label) << 2),
                    ));
                    try isel.emit(.str(stack_ra.w(), .{ .unsigned_offset = .{
                        .base = va_list_ptr_mat.ra.x(),
                        .offset = if (passed_is_vector) 28 else 24,
                    } }));
                    try isel.emit(.adds(stack_ra.w(), offs_ra.w(), .{ .immediate = saved_size }));
                    try isel.emit(.tbz(
                        offs_ra.w(),
                        31,
                        @intCast((isel.instructions.items.len + 1 - stack_label) << 2),
                    ));
                    try isel.emit(.ldr(offs_ra.w(), .{ .unsigned_offset = .{
                        .base = va_list_ptr_mat.ra.x(),
                        .offset = if (passed_is_vector) 28 else 24,
                    } }));
                },
            }
            try va_list_ptr_mat.finish(isel);
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .c_va_copy => {
            if (isel.live_values.fetchRemove(air.inst_index)) |va_list_vi| {
                defer va_list_vi.value.deref(isel);
                const ty_op = air.data(air.inst_index).ty_op;
                const va_list_ptr_vi = try isel.use(ty_op.operand);
                const va_list_ptr_mat = try va_list_ptr_vi.matReg(isel);
                _ = try va_list_vi.value.load(isel, ty_op.ty, va_list_ptr_mat.ra, .{});
                try va_list_ptr_mat.finish(isel);
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .c_va_end => if (air.next()) |next_air_tag| continue :air_tag next_air_tag,
        .c_va_start => {
            if (isel.live_values.fetchRemove(air.inst_index)) |va_list_vi| {
                defer va_list_vi.value.deref(isel);
                const ty = air.data(air.inst_index).ty;
                switch (isel.va_list) {
                    .other => |va_list| if (try va_list_vi.value.defReg(isel)) |va_list_ra| try isel.emit(.add(
                        va_list_ra.x(),
                        va_list.base.x(),
                        .{ .immediate = @intCast(va_list.offset) },
                    )),
                    .sysv => |va_list| {
                        var vr_offs_it = va_list_vi.value.field(ty, 28, 4);
                        const vr_offs_vi = try vr_offs_it.only(isel);
                        if (try vr_offs_vi.?.defReg(isel)) |vr_offs_ra| try isel.movImmediate(
                            vr_offs_ra.w(),
                            @as(u32, @bitCast(va_list.__vr_offs)),
                        );
                        var gr_offs_it = va_list_vi.value.field(ty, 24, 4);
                        const gr_offs_vi = try gr_offs_it.only(isel);
                        if (try gr_offs_vi.?.defReg(isel)) |gr_offs_ra| try isel.movImmediate(
                            gr_offs_ra.w(),
                            @as(u32, @bitCast(va_list.__gr_offs)),
                        );
                        var vr_top_it = va_list_vi.value.field(ty, 16, 8);
                        const vr_top_vi = try vr_top_it.only(isel);
                        if (try vr_top_vi.?.defReg(isel)) |vr_top_ra| try isel.emit(.add(
                            vr_top_ra.x(),
                            va_list.__vr_top.base.x(),
                            .{ .immediate = @intCast(va_list.__vr_top.offset) },
                        ));
                        var gr_top_it = va_list_vi.value.field(ty, 8, 8);
                        const gr_top_vi = try gr_top_it.only(isel);
                        if (try gr_top_vi.?.defReg(isel)) |gr_top_ra| try isel.emit(.add(
                            gr_top_ra.x(),
                            va_list.__gr_top.base.x(),
                            .{ .immediate = @intCast(va_list.__gr_top.offset) },
                        ));
                        var stack_it = va_list_vi.value.field(ty, 0, 8);
                        const stack_vi = try stack_it.only(isel);
                        if (try stack_vi.?.defReg(isel)) |stack_ra| try isel.emit(.add(
                            stack_ra.x(),
                            va_list.__stack.base.x(),
                            .{ .immediate = @intCast(va_list.__stack.offset) },
                        ));
                    },
                }
            }
            if (air.next()) |next_air_tag| continue :air_tag next_air_tag;
        },
        .work_item_id, .work_group_size, .work_group_id, .spirv_runtime_array_len => unreachable,
        // `Walk.next` stops at them.
        .block, .loop, .cond_br, .switch_br, .@"try", .try_cold, .try_ptr, .try_ptr_cold, .dbg_inline_block => unreachable,
    }
}

fn emitBlock(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const unwrapped_block = isel.air.unwrapBlock(air_inst_index);
    if (isel.wants_marks) try isel.mark(.leave_block);
    try isel.block(
        air_inst_index,
        unwrapped_block.ty,
        unwrapped_block.body,
    );
    if (isel.wants_marks) try isel.markBlock();
}

fn emitLoop(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const unwrapped_block = isel.air.unwrapBlock(air_inst_index);
    const loops = isel.loops.values();
    const loop_index = isel.loops.getIndex(air_inst_index).?;
    const loop = &loops[loop_index];

    tracking_log.debug("{f}", .{
        isel.fmtDom(air_inst_index, loop.dom, @intCast(isel.blocks.count())),
    });
    tracking_log.debug("{f}", .{isel.fmtLoopLive(air_inst_index)});
    assert(loop.depth == isel.blocks.count());

    if (false) {
        // loops are dumb...
        for (isel.loop_live.list.items[loop.live..loops[loop_index + 1].live]) |live_inst| {
            const live_vi = try isel.use(live_inst.toRef());
            try live_vi.mat(isel);
        }

        // IT'S DOM TIME!!!
        for (isel.blocks.values(), 0..) |*dom_block, dom_index| {
            if (@as(u1, @truncate(isel.dom.items[
                loop.dom + dom_index / @bitSizeOf(DomInt)
            ] >> @truncate(dom_index))) == 0) continue;
            var live_reg_it = dom_block.live_registers.iterator();
            while (live_reg_it.next()) |live_reg_entry| switch (live_reg_entry.value.*) {
                _ => |live_vi| try live_vi.mat(isel),
                .allocating => unreachable,
                .free => {},
            };
        }
    }

    loop.live_registers = isel.live_registers;
    loop.repeat_list = Loop.empty_list;
    try isel.scope(unwrapped_block.body);
    try isel.merge(&loop.live_registers, .{ .fill_extra = true });

    var repeat_label = loop.repeat_list;
    assert(repeat_label != Loop.empty_list);
    while (repeat_label != Loop.empty_list) {
        const instruction = &isel.instructions.items[repeat_label];
        const next_repeat_label = instruction.*;
        instruction.* = .b(-@as(i28, @intCast((isel.instructions.items.len - 1 - repeat_label) << 2)));
        repeat_label = @bitCast(next_repeat_label);
    }
}

/// A branch to code selected before (behind this place in the function), at any distance: one that is
/// too far for the instruction is done by an unconditional branch, which the opposite test skips.
fn branchIf(isel: *Select, test_: union(enum) {
    bit_set: Register,
    zero: Register,
    not_zero: Register,
    cond: codegen.aarch64.encoding.ConditionCode,
}, label: usize) !void {
    const Instruction = codegen.aarch64.encoding.Instruction;
    const distance = (isel.instructions.items.len + 1 - label) << 2;
    const near = switch (test_) {
        .bit_set => distance <= std.math.maxInt(i16) & ~@as(usize, 3),
        else => distance <= std.math.maxInt(i21) & ~@as(usize, 3),
    };
    if (near) return isel.emit(switch (test_) {
        .bit_set => |ra| Instruction.tbnz(ra, 0, @intCast(distance)),
        .zero => |ra| .cbz(ra, @intCast(distance)),
        .not_zero => |ra| .cbnz(ra, @intCast(distance)),
        .cond => |cond| .@"b."(cond, @intCast(distance)),
    });
    if (distance > std.math.maxInt(i28)) return isel.fail("function too big", .{});
    try isel.emit(.b(@intCast(distance)));
    try isel.emit(switch (test_) {
        .bit_set => |ra| Instruction.tbz(ra, 0, 8),
        .zero => |ra| .cbnz(ra, 8),
        .not_zero => |ra| .cbz(ra, 8),
        .cond => |cond| .@"b."(.invert(cond), 8),
    });
}

/// So many registers are free, so that nothing has to come back from memory for the next values.
fn freeRegs(isel: *Select, general: usize, vectors: usize) !void {
    var taken: [8]Register.Alias = undefined;
    var n: usize = 0;
    defer for (taken[0..n]) |ra| isel.freeReg(ra);
    for (0..general + vectors) |k| {
        taken[n] = if (k < general) try isel.allocIntReg() else try isel.allocVecReg();
        n += 1;
    }
}

/// A register for the test of a branch that is selected later, called where the code it branches to
/// starts. If no register is free, one is emptied: its value comes back from memory there. After
/// the code of the other path that would be too late, only that path would load it.
fn reserveForTest(isel: *Select) !Register.Alias {
    const ra = try isel.allocIntReg();
    isel.freeReg(ra);
    return ra;
}

/// Before the test itself: a register is free, by loading again only what the path behind it needs.
fn freeForTest(isel: *Select, reserved: Register.Alias) !void {
    switch (isel.tryAllocIntReg()) {
        .allocated => |ra| isel.freeReg(ra),
        .fill_candidate, .out_of_registers => assert(try isel.fill(reserved)),
    }
}

fn emitCondBr(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const cond_br = isel.air.unwrapCondBr(air_inst_index);

    try isel.scope(cond_br.then_body);
    if (cond_br.branch_hints.then_cov == .poi) try isel.branchCoveragePoint();
    const reserved = try isel.reserveForTest();
    const else_label = isel.instructions.items.len;
    const else_live_registers = isel.live_registers;
    try isel.scope(cond_br.else_body);
    if (cond_br.branch_hints.else_cov == .poi) try isel.branchCoveragePoint();
    try isel.merge(&else_live_registers, .{});

    const cond_vi = try isel.use(cond_br.condition);
    if (cond_vi.register(isel) == null) try isel.freeForTest(reserved);
    const cond_mat = try cond_vi.matReg(isel);
    try isel.branchIf(.{ .bit_set = cond_mat.ra.x() }, else_label);
    try cond_mat.finish(isel);
}

fn emitSwitch(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const switch_br = isel.air.unwrapSwitch(air_inst_index);
    const cond_ty = isel.air.typeOf(switch_br.operand, ip);
    const cond_int_info: std.lang.Type.Int = if (cond_ty.toIntern() == .bool_type)
        .{ .signedness = .unsigned, .bits = 1 }
    else if (cond_ty.isAbiInt(zcu))
        cond_ty.intInfo(zcu)
    else if (cond_ty.isPtrAtRuntime(zcu))
        .{ .signedness = .unsigned, .bits = 64 }
    else
        return isel.fail("bad switch cond {f}", .{isel.fmtType(cond_ty)});

    var final_case = true;
    if (switch_br.else_body_len > 0) {
        var cases_it = switch_br.iterateCases();
        while (cases_it.next()) |_| {}
        try isel.scope(cases_it.elseBody());
        assert(final_case);
        final_case = false;
    }
    const zero_reg: Register = switch (cond_int_info.bits) {
        else => unreachable,
        1...32 => .wzr,
        33...64 => .xzr,
    };
    var cond_mat: ?Value.Materialize = null;
    var cond_reg: Register = undefined;
    var cases_it = switch_br.iterateCases();
    while (cases_it.next()) |case| {
        const reserved = if (cond_mat == null and !final_case) try isel.reserveForTest() else undefined;
        const next_label = isel.instructions.items.len;
        const next_live_registers = isel.live_registers;
        try isel.scope(case.body);
        if (final_case) {
            final_case = false;
            continue;
        }
        try isel.merge(&next_live_registers, .{});
        if (cond_mat == null) {
            var cond_vi = try isel.use(switch_br.operand);
            if (cond_vi.register(isel) == null) try isel.freeForTest(reserved);
            cond_mat = try cond_vi.matReg(isel);
            cond_reg = switch (cond_int_info.bits) {
                else => unreachable,
                1...32 => cond_mat.?.ra.w(),
                33...64 => cond_mat.?.ra.x(),
            };
        }
        if (case.ranges.len == 0 and case.items.len == 1 and Constant.fromInterned(
            case.items[0].toInterned().?,
        ).compareHetero(.eq, .zero_comptime_int, zcu)) {
            try isel.branchIf(.{ .not_zero = cond_reg }, next_label);
            continue;
        }
        try isel.branchIf(.{ .cond = .invert(switch (case.ranges.len) {
            0 => .eq,
            else => .ls,
        }) }, next_label);
        var case_range_index = case.ranges.len;
        while (case_range_index > 0) {
            case_range_index -= 1;

            const low_val: Constant = .fromInterned(case.ranges[case_range_index][0].toInterned().?);
            var low_bigint_space: Constant.BigIntSpace = undefined;
            const low_bigint = low_val.toBigInt(&low_bigint_space, zcu);
            const low_int: i64 = if (low_bigint.positive) @bitCast(
                low_bigint.toInt(u64) catch
                    return isel.fail("too big case range start: {f}", .{isel.fmtConstant(low_val)}),
            ) else low_bigint.toInt(i64) catch
                return isel.fail("too big case range start: {f}", .{isel.fmtConstant(low_val)});

            const high_val: Constant = .fromInterned(case.ranges[case_range_index][1].toInterned().?);
            var high_bigint_space: Constant.BigIntSpace = undefined;
            const high_bigint = high_val.toBigInt(&high_bigint_space, zcu);
            const high_int: i64 = if (high_bigint.positive) @bitCast(
                high_bigint.toInt(u64) catch
                    return isel.fail("too big case range end: {f}", .{isel.fmtConstant(high_val)}),
            ) else high_bigint.toInt(i64) catch
                return isel.fail("too big case range end: {f}", .{isel.fmtConstant(high_val)});

            const adjusted_ra = switch (low_int) {
                0 => cond_mat.?.ra,
                else => try isel.allocIntReg(),
            };
            defer if (adjusted_ra != cond_mat.?.ra) isel.freeReg(adjusted_ra);
            const adjusted_reg = switch (cond_int_info.bits) {
                else => unreachable,
                1...32 => adjusted_ra.w(),
                33...64 => adjusted_ra.x(),
            };
            const delta_int = high_int -% low_int;
            if (case_range_index | case.items.len > 0) {
                if (std.math.cast(u5, delta_int)) |pos_imm| try isel.emit(.ccmp(
                    adjusted_reg,
                    .{ .immediate = pos_imm },
                    .{ .n = false, .z = true, .c = false, .v = false },
                    if (case_range_index > 0) .hi else .ne,
                )) else if (std.math.cast(u5, -%delta_int)) |neg_imm| try isel.emit(.ccmn(
                    adjusted_reg,
                    .{ .immediate = neg_imm },
                    .{ .n = false, .z = true, .c = false, .v = false },
                    if (case_range_index > 0) .hi else .ne,
                )) else {
                    const imm_ra = try isel.allocIntReg();
                    defer isel.freeReg(imm_ra);
                    const imm_reg = switch (cond_int_info.bits) {
                        else => unreachable,
                        1...32 => imm_ra.w(),
                        33...64 => imm_ra.x(),
                    };
                    try isel.emit(.ccmp(
                        adjusted_reg,
                        .{ .register = imm_reg },
                        .{ .n = false, .z = true, .c = false, .v = false },
                        if (case_range_index > 0) .hi else .ne,
                    ));
                    try isel.movImmediate(imm_reg, @bitCast(delta_int));
                }
            } else {
                if (std.math.cast(u12, delta_int)) |pos_imm| try isel.emit(.subs(
                    zero_reg,
                    adjusted_reg,
                    .{ .immediate = pos_imm },
                )) else if (std.math.cast(u12, -%delta_int)) |neg_imm| try isel.emit(.adds(
                    zero_reg,
                    adjusted_reg,
                    .{ .immediate = neg_imm },
                )) else if (if (@as(i12, @truncate(delta_int)) == 0)
                    std.math.cast(u12, delta_int >> 12)
                else
                    null) |pos_imm_lsr_12| try isel.emit(.subs(
                    zero_reg,
                    adjusted_reg,
                    .{ .shifted_immediate = .{ .immediate = pos_imm_lsr_12, .lsl = .@"12" } },
                )) else if (if (@as(i12, @truncate(-%delta_int)) == 0)
                    std.math.cast(u12, -%delta_int >> 12)
                else
                    null) |neg_imm_lsr_12| try isel.emit(.adds(
                    zero_reg,
                    adjusted_reg,
                    .{ .shifted_immediate = .{ .immediate = neg_imm_lsr_12, .lsl = .@"12" } },
                )) else {
                    const imm_ra = try isel.allocIntReg();
                    defer isel.freeReg(imm_ra);
                    const imm_reg = switch (cond_int_info.bits) {
                        else => unreachable,
                        1...32 => imm_ra.w(),
                        33...64 => imm_ra.x(),
                    };
                    try isel.emit(.subs(zero_reg, adjusted_reg, .{ .register = imm_reg }));
                    try isel.movImmediate(imm_reg, @bitCast(delta_int));
                }
            }

            switch (low_int) {
                0 => {},
                else => {
                    if (std.math.cast(u12, low_int)) |pos_imm| try isel.emit(.sub(
                        adjusted_reg,
                        cond_reg,
                        .{ .immediate = pos_imm },
                    )) else if (std.math.cast(u12, -%low_int)) |neg_imm| try isel.emit(.add(
                        adjusted_reg,
                        cond_reg,
                        .{ .immediate = neg_imm },
                    )) else if (if (@as(i12, @truncate(low_int)) == 0)
                        std.math.cast(u12, low_int >> 12)
                    else
                        null) |pos_imm_lsr_12| try isel.emit(.sub(
                        adjusted_reg,
                        cond_reg,
                        .{ .shifted_immediate = .{ .immediate = pos_imm_lsr_12, .lsl = .@"12" } },
                    )) else if (if (@as(i12, @truncate(-%low_int)) == 0)
                        std.math.cast(u12, -%low_int >> 12)
                    else
                        null) |neg_imm_lsr_12| try isel.emit(.add(
                        adjusted_reg,
                        cond_reg,
                        .{ .shifted_immediate = .{ .immediate = neg_imm_lsr_12, .lsl = .@"12" } },
                    )) else {
                        const imm_ra = try isel.allocIntReg();
                        defer isel.freeReg(imm_ra);
                        const imm_reg = switch (cond_int_info.bits) {
                            else => unreachable,
                            1...32 => imm_ra.w(),
                            33...64 => imm_ra.x(),
                        };
                        try isel.emit(.sub(adjusted_reg, cond_reg, .{ .register = imm_reg }));
                        try isel.movImmediate(imm_reg, @bitCast(low_int));
                    }
                },
            }
        }
        var case_item_index = case.items.len;
        while (case_item_index > 0) {
            case_item_index -= 1;

            const item_val: Constant = .fromInterned(case.items[case_item_index].toInterned().?);
            var item_bigint_space: Constant.BigIntSpace = undefined;
            const item_bigint = item_val.toBigInt(&item_bigint_space, zcu);
            const item_int: i64 = if (item_bigint.positive) @bitCast(
                item_bigint.toInt(u64) catch
                    return isel.fail("too big case item: {f}", .{isel.fmtConstant(item_val)}),
            ) else item_bigint.toInt(i64) catch
                return isel.fail("too big case item: {f}", .{isel.fmtConstant(item_val)});

            if (case_item_index > 0) {
                if (std.math.cast(u5, item_int)) |pos_imm| try isel.emit(.ccmp(
                    cond_reg,
                    .{ .immediate = pos_imm },
                    .{ .n = false, .z = true, .c = false, .v = false },
                    .ne,
                )) else if (std.math.cast(u5, -%item_int)) |neg_imm| try isel.emit(.ccmn(
                    cond_reg,
                    .{ .immediate = neg_imm },
                    .{ .n = false, .z = true, .c = false, .v = false },
                    .ne,
                )) else {
                    const imm_ra = try isel.allocIntReg();
                    defer isel.freeReg(imm_ra);
                    const imm_reg = switch (cond_int_info.bits) {
                        else => unreachable,
                        1...32 => imm_ra.w(),
                        33...64 => imm_ra.x(),
                    };
                    try isel.emit(.ccmp(
                        cond_reg,
                        .{ .register = imm_reg },
                        .{ .n = false, .z = true, .c = false, .v = false },
                        .ne,
                    ));
                    try isel.movImmediate(imm_reg, @bitCast(item_int));
                }
            } else {
                if (std.math.cast(u12, item_int)) |pos_imm| try isel.emit(.subs(
                    zero_reg,
                    cond_reg,
                    .{ .immediate = pos_imm },
                )) else if (std.math.cast(u12, -%item_int)) |neg_imm| try isel.emit(.adds(
                    zero_reg,
                    cond_reg,
                    .{ .immediate = neg_imm },
                )) else if (if (@as(i12, @truncate(item_int)) == 0)
                    std.math.cast(u12, item_int >> 12)
                else
                    null) |pos_imm_lsr_12| try isel.emit(.subs(
                    zero_reg,
                    cond_reg,
                    .{ .shifted_immediate = .{ .immediate = pos_imm_lsr_12, .lsl = .@"12" } },
                )) else if (if (@as(i12, @truncate(-%item_int)) == 0)
                    std.math.cast(u12, -%item_int >> 12)
                else
                    null) |neg_imm_lsr_12| try isel.emit(.adds(
                    zero_reg,
                    cond_reg,
                    .{ .shifted_immediate = .{ .immediate = neg_imm_lsr_12, .lsl = .@"12" } },
                )) else {
                    const imm_ra = try isel.allocIntReg();
                    defer isel.freeReg(imm_ra);
                    const imm_reg = switch (cond_int_info.bits) {
                        else => unreachable,
                        1...32 => imm_ra.w(),
                        33...64 => imm_ra.x(),
                    };
                    try isel.emit(.subs(zero_reg, cond_reg, .{ .register = imm_reg }));
                    try isel.movImmediate(imm_reg, @bitCast(item_int));
                }
            }
        }
    }
    if (cond_mat) |mat| try mat.finish(isel);
}

fn emitTry(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const unwrapped_try = isel.air.unwrapTry(air_inst_index);
    const error_union_ty = isel.air.typeOf(unwrapped_try.error_union, &zcu.intern_pool);
    const error_union_info = ip.indexToKey(error_union_ty.toIntern()).error_union_type;
    const payload_ty: ZigType = .fromInterned(error_union_info.payload_type);

    const error_union_vi = try isel.use(unwrapped_try.error_union);
    if (isel.live_values.fetchRemove(air_inst_index)) |payload_vi| {
        defer payload_vi.value.deref(isel);

        var payload_part_it = error_union_vi.field(
            error_union_ty,
            codegen.errUnionPayloadOffset(payload_ty, zcu),
            payload_vi.value.size(isel),
        );
        const payload_part_vi = try payload_part_it.onlyOrNull(isel);
        // A payload that covers more than one part of the error union (a 12-byte struct returned
        // in x0 and x1) has no single part to copy: copy it through the union's memory image.
        if (payload_part_vi) |part_vi|
            try payload_vi.value.copy(isel, payload_ty, part_vi)
        else
            try payload_vi.value.copyFromField(
                isel,
                payload_ty,
                error_union_vi,
                error_union_ty,
                codegen.errUnionPayloadOffset(payload_ty, zcu),
            );
    }

    const reserved = try isel.reserveForTest();
    const cont_label = isel.instructions.items.len;
    const cont_live_registers = isel.live_registers;
    try isel.scope(unwrapped_try.else_body);
    try isel.branchCoveragePoint();
    try isel.merge(&cont_live_registers, .{});

    var error_set_part_it = error_union_vi.field(
        error_union_ty,
        codegen.errUnionErrorOffset(payload_ty, zcu),
        ZigType.fromInterned(error_union_info.error_set_type).abiSize(zcu),
    );
    const error_set_part_vi = try error_set_part_it.only(isel);
    if (error_set_part_vi.?.register(isel) == null) try isel.freeForTest(reserved);
    const error_set_part_mat = try error_set_part_vi.?.matReg(isel);
    try isel.branchIf(.{ .zero = error_set_part_mat.ra.w() }, cont_label);
    try error_set_part_mat.finish(isel);
}

fn emitTryPtr(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const unwrapped_try = isel.air.unwrapTryPtr(air_inst_index);
    const error_union_ty = isel.air.typeOf(unwrapped_try.error_union_ptr, ip).childType(zcu);
    const error_union_info = ip.indexToKey(error_union_ty.toIntern()).error_union_type;
    const payload_ty: ZigType = .fromInterned(error_union_info.payload_type);

    const error_union_ptr_vi = try isel.use(unwrapped_try.error_union_ptr);
    const error_union_ptr_mat = try error_union_ptr_vi.matReg(isel);
    if (isel.live_values.fetchRemove(air_inst_index)) |payload_ptr_vi| unused: {
        defer payload_ptr_vi.value.deref(isel);
        switch (codegen.errUnionPayloadOffset(unwrapped_try.error_union_payload_ptr_ty.childType(zcu), zcu)) {
            0 => try payload_ptr_vi.value.move(isel, unwrapped_try.error_union_ptr),
            else => |payload_offset| {
                const payload_ptr_ra = try payload_ptr_vi.value.defReg(isel) orelse break :unused;
                try isel.addOffset(.add, payload_ptr_ra, error_union_ptr_mat.ra, payload_offset);
            },
        }
    }

    const reserved = try isel.reserveForTest();
    const cont_label = isel.instructions.items.len;
    const cont_live_registers = isel.live_registers;
    try isel.scope(unwrapped_try.else_body);
    try isel.branchCoveragePoint();
    try isel.merge(&cont_live_registers, .{});

    try isel.freeForTest(reserved);
    const error_set_ra = try isel.allocIntReg();
    defer isel.freeReg(error_set_ra);
    // Instructions are emitted backwards: the discriminant load must
    // execute before CBZ, rather than only in the error branch. A
    // caller-clobbered register still holds an arbitrary call result
    // until this load executes.
    try isel.branchIf(.{ .zero = error_set_ra.w() }, cont_label);
    try isel.loadReg(
        error_set_ra,
        ZigType.fromInterned(error_union_info.error_set_type).abiSize(zcu),
        .unsigned,
        error_union_ptr_mat.ra,
        codegen.errUnionErrorOffset(payload_ty, zcu),
    );
    try error_union_ptr_mat.finish(isel);
}

fn emitInlined(isel: *Select, air_inst_index: Air.Inst.Index) codegen.Error!void {
    const dbg_block = isel.air.unwrapDbgBlock(air_inst_index);
    // Backwards: the end comes first.
    if (isel.wants_marks) try isel.mark(.leave_inline);
    try isel.block(air_inst_index, dbg_block.ty, dbg_block.body);
    if (isel.wants_marks) try isel.mark(.{ .enter_inline = dbg_block.func });
}

pub fn verify(isel: *Select, check_values: bool) void {
    if (!std.debug.runtime_safety) return;
    assert(isel.blocks.count() == 1 and isel.blocks.keys()[0] == Select.Block.main);
    assert(isel.active_loops.items.len == 0);
    assert(isel.dom_start == 0 and isel.dom_len == 0);
    var live_reg_it = isel.live_registers.iterator();
    while (live_reg_it.next()) |live_reg_entry| switch (live_reg_entry.value.*) {
        _ => {
            isel.dumpValues(.all);
            unreachable;
        },
        .allocating, .free => {},
    };
    if (check_values) for (isel.values.items) |value| if (value.refs != 0) {
        isel.dumpValues(.only_referenced);
        unreachable;
    };
}

///           Stack Frame Layout
/// +-+-----------------------------------+
/// |R| allocated stack                   |
/// +-+-----------------------------------+
/// |S| caller frame record               |   +---------------+
/// +-+-----------------------------------+ <-| entry/exit FP |
/// |R| caller frame                      |   +---------------+
/// +-+-----------------------------------+
/// |R| variable incoming stack arguments |   +---------------+
/// +-+-----------------------------------+ <-| __stack       |
/// |S| named incoming stack arguments    |   +---------------+
/// +-+-----------------------------------+ <-| entry/exit SP |
/// |S| incoming gr arguments             |   | __gr_top      |
/// +-+-----------------------------------+   +---------------+
/// |S| alignment gap                     |
/// +-+-----------------------------------+
/// |S| frame record                      |   +----------+
/// +-+-----------------------------------+ <-| FP       |
/// |S| incoming vr arguments             |   | __vr_top |
/// +-+-----------------------------------+   +----------+
/// |L| alignment gap                     |
/// +-+-----------------------------------+
/// |L| callee saved vr area              |
/// +-+-----------------------------------+
/// |L| callee saved gr area              |   +----------------------+
/// +-+-----------------------------------+ <-| prologue/epilogue SP |
/// |R| realignment gap                   |   +----------------------+
/// +-+-----------------------------------+
/// |L| locals                            |
/// +-+-----------------------------------+
/// |S| outgoing stack arguments          |   +----+
/// +-+-----------------------------------+ <-| SP |
/// |R| unallocated stack                 |   +----+
/// +-+-----------------------------------+
/// [S] Size computed by `analyze`, can be used by the body.
/// [L] Size computed by `layout`, can be used by the prologue/epilogue.
/// [R] Size unknown until runtime, can vary from one call to the next.
///
/// Constraints that led to this layout:
///  * FP to __stack/__gr_top/__vr_top must only pass through [S]
///  * SP to outgoing stack arguments/locals must only pass through [S]
///  * entry/exit SP to prologue/epilogue SP must only pass through [S/L]
///  * all save areas must be at a positive offset from prologue/epilogue SP
///  * the entry/exit SP to prologue/epilogue SP distance must
///   - be a multiple of 16 due to hardware restrictions on the value of SP
///   - conform to the limit from the first matching condition in the
///     following list due to instruction encoding limitations
///    1. callee saved gr count >= 2: multiple of 8 of at most 504 bytes
///    2. callee saved vr count >= 2: multiple of 8 of at most 504 bytes
///    3. callee saved gr count >= 1: at most 255 bytes
///    4. callee saved vr count >= 1: at most 255 bytes
///    5. variable incoming vr argument count >= 2: multiple of 16 of at most 1008 bytes
///    6. variable incoming vr argument count >= 1: at most 255 bytes
///    7. have frame record: multiple of 8 of at most 504 bytes
/// Counts that this place has been reached, in front of what has been emitted. Another thread that
/// counts for the same place at the same time can make one of the two get lost.
pub fn coveragePoint(isel: *Select, address: Register, count: Register) !void {
    try isel.coverage.append(isel.pt.zcu.gpa, @intCast(isel.instructions.items.len));
    try isel.emit(.strb(count.alias.w(), .{ .base = address.alias.x() }));
    try isel.emit(.add(count.alias.w(), count.alias.w(), .{ .immediate = 1 }));
    try isel.emit(.ldrb(count.alias.w(), .{ .base = address.alias.x() }));
    // `Mir.emit` adds the relocations.
    try isel.emit(.add(address.alias.x(), address.alias.x(), .{ .immediate = 0 }));
    try isel.emit(.adrp(address.alias.x(), 0));
}

fn branchCoveragePoint(isel: *Select) !void {
    if (!isel.counts) return;
    const address = try isel.allocIntReg();
    defer isel.freeReg(address);
    const count = try isel.allocIntReg();
    defer isel.freeReg(count);
    try isel.coveragePoint(address.x(), count.x());
}

/// `ip1 = value of the stack protector`. Like the other functions this one emits backward.
fn loadStackGuard(isel: *Select) !void {
    switch (stack_protector.guard(isel.target)) {
        .thread => |offset| {
            try isel.emit(.ldr(.ip1, .{ .unsigned_offset = .{ .base = .ip1, .offset = @intCast(offset) } }));
            try isel.emit(.mrs(.ip1, .tpidr_el0));
        },
        .symbol => |name| {
            const gpa = isel.pt.zcu.gpa;
            const indirect = isel.target.ofmt != .coff;
            if (indirect) try isel.emit(.ldr(.ip1, .{ .base = .ip1 }));
            try isel.global_relocs.append(gpa, .{
                .name = name,
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                .indirect = indirect,
            });
            try isel.emit(.ldr(.ip1, .{ .unsigned_offset = .{ .base = .ip1, .offset = 0 } }));
            try isel.global_relocs.append(gpa, .{
                .name = name,
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                .indirect = indirect,
            });
            try isel.emit(.adrp(.ip1, 0));
        },
    }
}

/// `ip0 = where the frame keeps it`, for `layout` to complete.
fn stackGuardAddress(isel: *Select) !void {
    isel.stack_guard_labels[isel.stack_guard_labels_len] = @intCast(isel.instructions.items.len);
    isel.stack_guard_labels_len += 1;
    try isel.emit(.nop());
}

/// At the end of the function, before its body is emitted. The registers of a result stay as they
/// are; the link register is restored behind this.
pub fn checkStackGuard(isel: *Select) !void {
    const failure = stack_protector.failure(isel.target);
    const start = isel.instructions.items.len;
    try isel.global_relocs.append(isel.pt.zcu.gpa, .{
        .name = failure.name,
        .reloc = .{ .label = @intCast(start) },
    });
    try isel.emit(.bl(0));
    switch (failure.argument) {
        .none => {},
        .value => try isel.emit(.ldr(.x0, .{ .base = .ip0 })),
        .text => {
            // An empty string.
            try isel.emit(.orr(.x0, .xzr, .{ .register = .ip0 }));
            try isel.emit(.str(.xzr, .{ .base = .ip0 }));
        },
    }
    const skipped = isel.instructions.items.len - start;
    try isel.emit(.cbz(.ip1, @intCast(4 * (skipped + 1))));
    try isel.emit(.sub(.ip1, .lr, .{ .register = .ip1 }));
    try isel.emit(.ldr(.lr, .{ .base = .ip0 }));
    try isel.stackGuardAddress();
    try isel.loadStackGuard();
}

/// At the start of the function, after its body has been emitted.
pub fn saveStackGuard(isel: *Select) !void {
    try isel.emit(.str(.ip1, .{ .base = .ip0 }));
    try isel.stackGuardAddress();
    try isel.loadStackGuard();
    // Above all variables, below the saved registers.
    isel.stack_size = @intCast(InternPool.Alignment.@"16".forward(isel.stack_size) + 16);
}

pub fn layout(
    isel: *Select,
    incoming: CallAbiIterator,
    /// All registers for arguments, for a variadic function.
    save_all_gr: bool,
    save_all_vr: bool,
    saved_gra_len: u7,
    saved_vra_len: u7,
    mod: *const Module,
) !usize {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(isel.nav_index);
    wip_mir_log.debug("{f}<body>:\n", .{nav.fqn.fmt(ip)});

    const stack_size: u24 = @intCast(InternPool.Alignment.@"16".forward(isel.stack_size));

    // The unwind information of Windows has no code for two registers that do not follow each other.
    const only_adjacent = isel.target.os.tag == .windows;
    if (only_adjacent) {
        isel.saveBetween(.r19, .r29);
        isel.saveBetween(.v8, .v16);
    }

    var saves_buf: [10 + 8 + 8 + 2 + 8]struct {
        class: enum { integer, vector },
        needs_restore: bool,
        register: Register,
        offset: u10,
        size: u5,
    } = undefined;
    const saves, const saves_size, const frame_record_offset = saves: {
        var saves_len: usize = 0;
        var saves_size: u10 = 0;
        var save_ra: Register.Alias = undefined;

        // callee saved gr area
        save_ra = .r19;
        while (save_ra != .r29) : (save_ra = @fromBackingInt(@intCast(@backingInt(save_ra) + 1))) {
            if (!isel.saved_registers.contains(save_ra)) continue;
            saves_size = std.mem.alignForward(u10, saves_size, 8);
            saves_buf[saves_len] = .{
                .class = .integer,
                .needs_restore = true,
                .register = save_ra.x(),
                .offset = saves_size,
                .size = 8,
            };
            saves_len += 1;
            saves_size += 8;
        }
        var deferred_gr = if (saves_size == 8 or (saves_size % 16 != 0 and saved_gra_len % 2 != 0)) gr: {
            saves_len -= 1;
            saves_size -= 8;
            break :gr saves_buf[saves_len].register;
        } else null;
        defer assert(deferred_gr == null);

        // callee saved vr area
        save_ra = .v8;
        while (save_ra != .v16) : (save_ra = @fromBackingInt(@intCast(@backingInt(save_ra) + 1))) {
            if (!isel.saved_registers.contains(save_ra)) continue;
            saves_size = std.mem.alignForward(u10, saves_size, 8);
            saves_buf[saves_len] = .{
                .class = .vector,
                .needs_restore = true,
                .register = save_ra.d(),
                .offset = saves_size,
                .size = 8,
            };
            saves_len += 1;
            saves_size += 8;
        }
        if (deferred_gr != null and saved_gra_len % 2 == 0) {
            saves_size = std.mem.alignForward(u10, saves_size, 8);
            saves_buf[saves_len] = .{
                .class = .integer,
                .needs_restore = true,
                .register = deferred_gr.?,
                .offset = saves_size,
                .size = 8,
            };
            saves_len += 1;
            saves_size += 8;
            deferred_gr = null;
        }
        if (saves_size % 16 != 0 and saved_vra_len % 2 != 0) {
            const prev_save = &saves_buf[saves_len - 1];
            switch (prev_save.class) {
                .integer => {},
                .vector => {
                    prev_save.register = prev_save.register.alias.q();
                    prev_save.size = 16;
                    saves_size += 8;
                },
            }
        }

        // incoming vr arguments
        save_ra = if (mod.strip) incoming.nsrn else CallAbiIterator.nsrn_start;
        while (save_ra != if (save_all_vr) CallAbiIterator.nsrn_end else incoming.nsrn) : (save_ra = @fromBackingInt(@intCast(@backingInt(save_ra) + 1))) {
            saves_size = std.mem.alignForward(u10, saves_size, 16);
            saves_buf[saves_len] = .{
                .class = .vector,
                .needs_restore = false,
                .register = save_ra.q(),
                .offset = saves_size,
                .size = 16,
            };
            saves_len += 1;
            saves_size += 16;
        }

        // frame record
        saves_size = std.mem.alignForward(u10, saves_size, 16);
        const frame_record_offset = saves_size;
        saves_buf[saves_len] = .{
            .class = .integer,
            .needs_restore = true,
            .register = .fp,
            .offset = saves_size,
            .size = 8,
        };
        saves_len += 1;
        saves_size += 8;

        saves_size = std.mem.alignForward(u10, saves_size, 8);
        saves_buf[saves_len] = .{
            .class = .integer,
            .needs_restore = true,
            .register = .lr,
            .offset = saves_size,
            .size = 8,
        };
        saves_len += 1;
        saves_size += 8;

        // incoming gr arguments
        if (deferred_gr) |gr| {
            saves_size = std.mem.alignForward(u10, saves_size, 8);
            saves_buf[saves_len] = .{
                .class = .integer,
                .needs_restore = true,
                .register = gr,
                .offset = saves_size,
                .size = 8,
            };
            saves_len += 1;
            saves_size += 8;
            deferred_gr = null;
        } else switch (@as(u1, @truncate(saved_gra_len))) {
            0 => {},
            1 => saves_size += 8,
        }
        save_ra = if (mod.strip) incoming.ngrn else CallAbiIterator.ngrn_start;
        while (save_ra != if (save_all_gr) CallAbiIterator.ngrn_end else incoming.ngrn) : (save_ra = @fromBackingInt(@intCast(@backingInt(save_ra) + 1))) {
            saves_size = std.mem.alignForward(u10, saves_size, 8);
            saves_buf[saves_len] = .{
                .class = .integer,
                .needs_restore = false,
                .register = save_ra.x(),
                .offset = saves_size,
                .size = 8,
            };
            saves_len += 1;
            saves_size += 8;
        }

        assert(InternPool.Alignment.@"16".check(saves_size));
        for (isel.stack_guard_labels[0..isel.stack_guard_labels_len]) |label|
            isel.instructions.items[label] = .sub(.ip0, .fp, .{ .immediate = @as(u12, frame_record_offset) + 8 });
        break :saves .{ saves_buf[0..saves_len], saves_size, frame_record_offset };
    };

    {
        wip_mir_log.debug("{f}<prologue>:", .{nav.fqn.fmt(ip)});

        for (0..mod.patchable_function_entry) |_| {
            try isel.emit(.nop());
        }
        // Signing is a landing place too.
        const branches = mod.branches();
        if (branches.sign != .none)
            try isel.emit(.hint(if (branches.key_b) 27 else 25)) // pacibsp, paciasp
        else if (branches.landing)
            try isel.emit(.hint(34)); // bti c

        var save_index: usize = 0;
        while (save_index < saves.len) if (save_index + 2 <= saves.len and
            (!only_adjacent or areAdjacent(saves[save_index + 0].register, saves[save_index + 1].register)) and
            saves[save_index + 0].class == saves[save_index + 1].class and
            saves[save_index + 0].size == saves[save_index + 1].size and
            saves[save_index + 0].offset + saves[save_index + 0].size == saves[save_index + 1].offset)
        {
            try isel.emit(.stp(
                saves[save_index + 0].register,
                saves[save_index + 1].register,
                switch (saves[save_index + 0].offset) {
                    0 => .{ .pre_index = .{
                        .base = .sp,
                        .index = @intCast(-@as(i11, saves_size)),
                    } },
                    else => |offset| .{ .signed_offset = .{
                        .base = .sp,
                        .offset = @intCast(offset),
                    } },
                },
            ));
            save_index += 2;
        } else {
            try isel.emit(.str(
                saves[save_index].register,
                switch (saves[save_index].offset) {
                    0 => .{ .pre_index = .{
                        .base = .sp,
                        .index = @intCast(-@as(i11, saves_size)),
                    } },
                    else => |offset| .{ .unsigned_offset = .{
                        .base = .sp,
                        .offset = @intCast(offset),
                    } },
                },
            ));
            save_index += 1;
        };

        try isel.emit(.add(.fp, .sp, .{ .immediate = frame_record_offset }));
        const scratch_reg: Register = if (isel.stack_align == .@"16")
            .sp
        else if (stack_size == 0 and frame_record_offset == 0)
            .fp
        else
            .ip0;
        const stack_size_lo: u12 = @truncate(stack_size >> 0);
        const stack_size_hi: u12 = @truncate(stack_size >> 12);
        // Windows grows the stack only by touching one page after the other.
        if (mod.stack_check or isel.target.os.tag == .windows) {
            if (stack_size_hi > 2) {
                try isel.movImmediate(.ip1, stack_size_hi);
                const loop_label = isel.instructions.items.len;
                try isel.emit(.sub(.sp, .sp, .{
                    .shifted_immediate = .{ .immediate = 1, .lsl = .@"12" },
                }));
                try isel.emit(.sub(.ip1, .ip1, .{ .immediate = 1 }));
                try isel.emit(.ldr(.xzr, .{ .base = .sp }));
                try isel.emit(.cbnz(.ip1, -@as(i21, @intCast(
                    (isel.instructions.items.len - loop_label) << 2,
                ))));
            } else for (0..stack_size_hi) |_| {
                try isel.emit(.sub(.sp, .sp, .{
                    .shifted_immediate = .{ .immediate = 1, .lsl = .@"12" },
                }));
                try isel.emit(.ldr(.xzr, .{ .base = .sp }));
            }
            if (stack_size_lo > 0) try isel.emit(.sub(
                scratch_reg,
                .sp,
                .{ .immediate = stack_size_lo },
            )) else if (scratch_reg.alias == Register.Alias.ip0)
                try isel.emit(.add(scratch_reg, .sp, .{ .immediate = 0 }));
        } else {
            if (stack_size_hi > 0) try isel.emit(.sub(scratch_reg, .sp, .{
                .shifted_immediate = .{ .immediate = stack_size_hi, .lsl = .@"12" },
            }));
            if (stack_size_lo > 0) try isel.emit(.sub(
                scratch_reg,
                if (stack_size_hi > 0) scratch_reg else .sp,
                .{ .immediate = stack_size_lo },
            )) else if (scratch_reg.alias == Register.Alias.ip0 and stack_size_hi == 0)
                try isel.emit(.add(scratch_reg, .sp, .{ .immediate = 0 }));
        }
        if (isel.stack_align != .@"16") try isel.emit(.@"and"(.sp, scratch_reg, .{ .immediate = .{
            .N = .doubleword,
            .immr = -%isel.stack_align.toLog2Units(),
            .imms = ~isel.stack_align.toLog2Units(),
        } }));
        wip_mir_log.debug("", .{});
    }

    const epilogue = isel.instructions.items.len;
    if (isel.returns) {
        try isel.emit(.ret(.lr));
        const branches = mod.branches();
        if (branches.sign != .none) try isel.emit(.hint(if (branches.key_b) 31 else 29)); // autibsp, autiasp
        var save_index: usize = 0;
        var first_offset: ?u10 = null;
        while (save_index < saves.len) {
            if (save_index + 2 <= saves.len and saves[save_index + 1].needs_restore and
                (!only_adjacent or areAdjacent(saves[save_index + 0].register, saves[save_index + 1].register)) and
                saves[save_index + 0].class == saves[save_index + 1].class and
                saves[save_index + 0].size == saves[save_index + 1].size and
                saves[save_index + 0].offset + saves[save_index + 0].size == saves[save_index + 1].offset)
            {
                try isel.emit(.ldp(
                    saves[save_index + 0].register,
                    saves[save_index + 1].register,
                    if (first_offset) |offset| .{ .signed_offset = .{
                        .base = .sp,
                        .offset = @intCast(saves[save_index + 0].offset - offset),
                    } } else form: {
                        first_offset = @intCast(saves[save_index + 0].offset);
                        break :form .{ .post_index = .{
                            .base = .sp,
                            .index = @intCast(saves_size - first_offset.?),
                        } };
                    },
                ));
                save_index += 2;
            } else if (saves[save_index].needs_restore) {
                try isel.emit(.ldr(
                    saves[save_index].register,
                    if (first_offset) |offset| .{ .unsigned_offset = .{
                        .base = .sp,
                        .offset = saves[save_index + 0].offset - offset,
                    } } else form: {
                        const offset = saves[save_index + 0].offset;
                        first_offset = offset;
                        break :form .{ .post_index = .{
                            .base = .sp,
                            .index = @intCast(saves_size - offset),
                        } };
                    },
                ));
                save_index += 1;
            } else save_index += 1;
        }
        const offset = stack_size + first_offset.?;
        const offset_lo: u12 = @truncate(offset >> 0);
        const offset_hi: u12 = @truncate(offset >> 12);
        if (isel.stack_align != .@"16" or (offset_lo > 0 and offset_hi > 0)) {
            const fp_offset = @as(i11, first_offset.?) - frame_record_offset;
            try isel.emit(if (fp_offset >= 0)
                .add(.sp, .fp, .{ .immediate = @intCast(fp_offset) })
            else
                .sub(.sp, .fp, .{ .immediate = @intCast(-fp_offset) }));
        } else {
            if (offset_hi > 0) try isel.emit(.add(.sp, .sp, .{
                .shifted_immediate = .{ .immediate = offset_hi, .lsl = .@"12" },
            }));
            if (offset_lo > 0) try isel.emit(.add(.sp, .sp, .{
                .immediate = offset_lo,
            }));
        }
        wip_mir_log.debug("{f}<epilogue>:\n", .{nav.fqn.fmt(ip)});
    }
    return epilogue;
}

fn areAdjacent(first: Register, second: Register) bool {
    return @backingInt(second.alias) == @backingInt(first.alias) + 1;
}

/// Saves the registers in [start, end) that are between two which are saved.
fn saveBetween(isel: *Select, start: Register.Alias, end: Register.Alias) void {
    var last: ?Register.Alias = null;
    var ra = start;
    while (ra != end) : (ra = @fromBackingInt(@intCast(@backingInt(ra) + 1))) {
        if (!isel.saved_registers.contains(ra)) continue;
        if (last) |other| {
            var between = other;
            while (between != ra) : (between = @fromBackingInt(@intCast(@backingInt(between) + 1)))
                isel.saved_registers.insert(between);
        }
        last = ra;
    }
}

fn fmtDom(isel: *Select, inst: Air.Inst.Index, start: u32, len: u32) struct {
    isel: *Select,
    inst: Air.Inst.Index,
    start: u32,
    len: u32,
    pub fn format(data: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("%{d} -> {{", .{@backingInt(data.inst)});
        var first = true;
        for (data.isel.blocks.keys()[0..data.len], 0..) |block_inst_index, dom_index| {
            if (@as(u1, @truncate(data.isel.dom.items[
                data.start + dom_index / @bitSizeOf(DomInt)
            ] >> @truncate(dom_index))) == 0) continue;
            if (first) {
                first = false;
            } else {
                try writer.writeByte(',');
            }
            switch (block_inst_index) {
                Block.main => try writer.writeAll(" %main"),
                else => try writer.print(" %{d}", .{@backingInt(block_inst_index)}),
            }
        }
        if (!first) try writer.writeByte(' ');
        try writer.writeByte('}');
    }
} {
    return .{ .isel = isel, .inst = inst, .start = start, .len = len };
}

fn fmtLoopLive(isel: *Select, loop_inst: Air.Inst.Index) struct {
    isel: *Select,
    inst: Air.Inst.Index,
    pub fn format(data: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const loops = data.isel.loops.values();
        const loop_index = data.isel.loops.getIndex(data.inst).?;
        const live_insts =
            data.isel.loop_live.list.items[loops[loop_index].live..loops[loop_index + 1].live];

        try writer.print("%{d} <- {{", .{@backingInt(data.inst)});
        var first = true;
        for (live_insts) |live_inst| {
            if (first) {
                first = false;
            } else {
                try writer.writeByte(',');
            }
            try writer.print(" %{d}", .{@backingInt(live_inst)});
        }
        if (!first) try writer.writeByte(' ');
        try writer.writeByte('}');
    }
} {
    return .{ .isel = isel, .inst = loop_inst };
}

fn fmtType(isel: *Select, ty: ZigType) ZigType.Formatter {
    return ty.fmt(isel.pt.zcu);
}

fn fmtConstant(isel: *Select, constant: Constant) @typeInfo(@TypeOf(Constant.fmtValue)).@"fn".return_type.? {
    return constant.fmtValue(isel.pt.zcu);
}

fn block(
    isel: *Select,
    air_inst_index: Air.Inst.Index,
    res_ty: ZigType,
    air_body: []const Air.Inst.Index,
) !void {
    if (res_ty.toIntern() != .noreturn_type) {
        isel.blocks.putAssumeCapacityNoClobber(air_inst_index, .{
            .live_registers = isel.live_registers,
            .target_label = @intCast(isel.instructions.items.len),
        });
    }
    try isel.body(air_body);
    if (res_ty.toIntern() != .noreturn_type) {
        const block_entry = isel.blocks.pop().?;
        assert(block_entry.key == air_inst_index);
        if (isel.live_values.fetchRemove(air_inst_index)) |result_vi| result_vi.value.deref(isel);
    }
}

const AtomicInteger = struct {
    size: codegen.aarch64.encoding.Instruction.LoadStore.Size,
    signedness: std.lang.Signedness,
    /// The width of the type. It can be less than that of `size`: memory then holds the value extended.
    bits: u16,

    fn bytes(operand: AtomicInteger) u64 {
        return @as(u64, 1) << @as(u2, @intCast(@backingInt(operand.size)));
    }

    fn register(operand: AtomicInteger, ra: Register.Alias) Register {
        return if (operand.size == .doubleword) ra.x() else ra.w();
    }

    // Byte and halfword exclusive/ordered loads zero-extend their result.
    fn extendSigned(operand: AtomicInteger, isel: *Select, ra: Register.Alias) !void {
        if (operand.signedness == .signed and operand.bytes() < 4) try isel.emit(.sbfm(ra.w(), ra.w(), .{
            .N = .word,
            .immr = 0,
            .imms = @intCast(operand.bytes() * 8 - 1),
        }));
    }
};

/// Whether `pointer` points at a 16-byte integer: such atomics call compiler_rt (`__atomic_*_16`).
fn isAtomic128(isel: *Select, pointer: Air.Inst.Ref) bool {
    const zcu = isel.pt.zcu;
    const ptr_info = isel.air.typeOf(pointer, &zcu.intern_pool).ptrInfo(zcu);
    const ty = ZigType.fromInterned(ptr_info.child);
    return ty.isAbiInt(zcu) and ty.abiSize(zcu) == 16 and ptr_info.packed_offset.host_size == 0;
}

const Atomic128Arg = union(enum) {
    /// A 64-bit value (the pointer) in a register.
    value: struct { ref: Air.Inst.Ref, ra: Register.Alias },
    /// A 128-bit integer in the register pair `lo`, `lo + 1`.
    pair: struct { ref: Air.Inst.Ref, lo: Register.Alias },
    /// The address of a result's memory, or 0 when there is no result.
    result: struct { vi: ?Value.Index, ra: Register.Alias },
    imm: struct { value: u64, ra: Register.Alias },
};

/// `ret = name(args...)` for the 16-byte atomic helpers of compiler_rt; `ret_vi` (a 128-bit integer)
/// comes back in x0 and x1.
fn atomic128Call(isel: *Select, name: [*:0]const u8, ret_vi: ?Value.Index, ret_ty: ZigType, args: []const Atomic128Arg) !void {
    const zcu = isel.pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    try call.prepareReturn(isel);
    if (ret_vi) |vi| {
        var hi_it = vi.field(ret_ty, 8, 8);
        try call.returnLiveIn(isel, (try hi_it.only(isel)).?, .r1);
        var lo_it = vi.field(ret_ty, 0, 8);
        try call.returnLiveIn(isel, (try lo_it.only(isel)).?, .r0);
    }
    try call.finishReturn(isel);
    try call.prepareCallee(isel);
    try isel.global_relocs.append(gpa, .{
        .name = name,
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.bl(0));
    try call.finishCallee(isel);
    try call.prepareParams(isel);
    var index = args.len;
    while (index > 0) {
        index -= 1;
        switch (args[index]) {
            .value => |arg| try call.paramLiveOut(isel, try isel.use(arg.ref), arg.ra),
            .pair => |arg| {
                const vi = try isel.use(arg.ref);
                const ty = isel.air.typeOf(arg.ref, ip);
                const hi_ra: Register.Alias = @fromBackingInt(@intCast(@backingInt(arg.lo) + 1));
                var hi_it = vi.field(ty, 8, 8);
                try call.paramLiveOut(isel, (try hi_it.only(isel)).?, hi_ra);
                var lo_it = vi.field(ty, 0, 8);
                try call.paramLiveOut(isel, (try lo_it.only(isel)).?, arg.lo);
            },
            .result => |arg| if (arg.vi) |vi|
                try call.paramAddress(isel, vi, arg.ra)
            else
                try isel.movImmediate(arg.ra.x(), 0),
            .imm => |arg| try isel.movImmediate(arg.ra.x(), arg.value),
        }
    }
    try call.finishParams(isel);
}

fn atomicInteger(isel: *Select, pointer: Air.Inst.Ref) !AtomicInteger {
    const zcu = isel.pt.zcu;
    const ptr_ty = isel.air.typeOf(pointer, &zcu.intern_pool);
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const ty = ZigType.fromInterned(ptr_info.child);
    // Pointers, pointer-like optionals and bools live in one integer register
    // and move through memory as the unsigned integer of their ABI size.
    const info: std.lang.Type.Int = if (ty.isAbiInt(zcu))
        ty.intInfo(zcu)
    else if (ty.zigTypeTag(zcu) == .bool or ty.isPtrAtRuntime(zcu))
        .{ .signedness = .unsigned, .bits = @intCast(ty.abiSize(zcu) * 8) }
    else
        return isel.fail("unsupported atomic integer type {f}", .{isel.fmtType(ty)});
    const operand: AtomicInteger = .{
        .size = switch (ty.abiSize(zcu)) {
            1 => .byte,
            2 => .halfword,
            4 => .word,
            8 => .doubleword,
            else => return isel.fail("unsupported atomic integer width {d}", .{info.bits}),
        },
        .signedness = info.signedness,
        .bits = info.bits,
    };
    if (ptr_info.packed_offset.host_size != 0 or (ptr_ty.ptrAlignment(zcu).toByteUnits() orelse 0) < operand.bytes())
        return isel.fail("atomic integer access requires natural alignment", .{});
    return operand;
}

fn atomicAcquire(order: std.lang.AtomicOrder) bool {
    return order == .acquire or order == .acq_rel or order == .seq_cst;
}

fn atomicRelease(order: std.lang.AtomicOrder) bool {
    return order == .release or order == .acq_rel or order == .seq_cst;
}

fn orderedAtomicLoad(isel: *Select, inst: Air.Inst.Index, pointer: Air.Inst.Ref) !void {
    const operand = try isel.atomicInteger(pointer);
    const result = isel.live_values.fetchRemove(inst);
    defer if (result) |value| value.value.deref(isel);
    const result_ra = if (result) |value| try value.value.defReg(isel) else null;
    const loaded_ra = result_ra orelse try isel.allocIntReg();
    const lock: RegLock = if (result_ra != null) isel.tryLockReg(loaded_ra) else .{ .ra = loaded_ra };
    defer lock.unlock(isel);
    const address = try (try isel.use(pointer)).matReg(isel);
    if (result_ra != null) try operand.extendSigned(isel, loaded_ra);
    // Keep the acquire even with a dead result, using a real destination register.
    try isel.emit(.loadAtomicSingle(operand.size, operand.register(loaded_ra), address.ra.x(), true, false));
    try address.finish(isel);
}

fn atomicIntStore(isel: *Select, pointer: Air.Inst.Ref, value: Air.Inst.Ref, ordered: bool) !void {
    if (isel.isAtomic128(pointer)) return isel.atomic128Call("__atomic_store_16", null, .void, &.{
        .{ .value = .{ .ref = pointer, .ra = .r0 } },
        .{ .pair = .{ .ref = value, .lo = .r2 } },
        .{ .imm = .{ .value = 5, .ra = .r4 } },
    });
    const operand = try isel.atomicInteger(pointer);
    const address = try (try isel.use(pointer)).matReg(isel);
    const source = try (try isel.use(value)).matReg(isel);
    if (ordered)
        try isel.emit(.storeAtomicSingle(operand.size, operand.register(source.ra), address.ra.x(), true, null))
    else
        try isel.storeReg(source.ra, operand.bytes(), address.ra, 0);
    try source.finish(isel);
    try address.finish(isel);
}

/// An integer read-modify-write whose new value is one instruction of the loaded value and the operand.
fn atomicIntRmw(
    isel: *Select,
    inst: Air.Inst.Index,
    op: std.lang.AtomicRmwOp,
    pointer: Air.Inst.Ref,
    value: Air.Inst.Ref,
    order: std.lang.AtomicOrder,
) !void {
    if (isel.isAtomic128(pointer)) {
        const zcu = isel.pt.zcu;
        const ty = isel.air.typeOf(value, &zcu.intern_pool);
        const signed = ty.intInfo(zcu).signedness == .signed;
        const result = isel.live_values.fetchRemove(inst);
        defer if (result) |old| old.value.deref(isel);
        return isel.atomic128Call(switch (op) {
            .Xchg => "__atomic_exchange_16",
            .Add => "__atomic_fetch_add_16",
            .Sub => "__atomic_fetch_sub_16",
            .And => "__atomic_fetch_and_16",
            .Nand => "__atomic_fetch_nand_16",
            .Or => "__atomic_fetch_or_16",
            .Xor => "__atomic_fetch_xor_16",
            .Max => if (signed) "__sb0_atomic_fetch_max_16" else "__atomic_fetch_umax_16",
            .Min => if (signed) "__sb0_atomic_fetch_min_16" else "__atomic_fetch_umin_16",
        }, if (result) |old| old.value else null, ty, &.{
            .{ .value = .{ .ref = pointer, .ra = .r0 } },
            .{ .pair = .{ .ref = value, .lo = .r2 } },
            .{ .imm = .{ .value = 5, .ra = .r4 } },
        });
    }
    if (isel.air.typeOf(value, &isel.pt.zcu.intern_pool).isRuntimeFloat())
        return isel.atomicFloatRmw(inst, op, pointer, value, order);
    const operand = try isel.atomicInteger(pointer);
    const result = isel.live_values.fetchRemove(inst);
    defer if (result) |old| old.value.deref(isel);
    const result_ra = if (result) |old| try old.value.defReg(isel) else null;
    const loaded_ra = result_ra orelse try isel.allocIntReg();
    const lock: RegLock = if (result_ra != null) isel.tryLockReg(loaded_ra) else .{ .ra = loaded_ra };
    defer lock.unlock(isel);
    const address = try (try isel.use(pointer)).matReg(isel);
    const increment = try (try isel.use(value)).matReg(isel);
    const updated_ra = try isel.allocIntReg();
    defer isel.freeReg(updated_ra);
    const status_ra = try isel.allocIntReg();
    defer isel.freeReg(status_ra);
    const loaded = operand.register(loaded_ra);
    const updated = operand.register(updated_ra);
    if (result_ra != null) try operand.extendSigned(isel, loaded_ra);
    // Select emits backward. The failed store retries the load, update and store.
    const retry = isel.instructions.items.len;
    try isel.emit(.cbnz(status_ra.w(), 0));
    try isel.emit(.storeAtomicSingle(operand.size, updated, address.ra.x(), atomicRelease(order), status_ra.w()));
    const increment_reg = operand.register(increment.ra);
    // An arithmetic result of an odd width is extended before it is stored.
    if (operand.bits < 8 * operand.bytes()) switch (op) {
        .Add, .Sub, .Nand => {
            const imms: u6 = @intCast(operand.bits - 1);
            const wide = operand.size == .doubleword;
            try isel.emit(switch (operand.signedness) {
                .signed => .sbfm(updated, updated, .{ .N = if (wide) .doubleword else .word, .immr = 0, .imms = imms }),
                .unsigned => .ubfm(updated, updated, .{ .N = if (wide) .doubleword else .word, .immr = 0, .imms = imms }),
            });
        },
        else => {},
    };
    switch (op) {
        .Xchg => try isel.emit(.orr(updated, operand.register(.zr), .{ .register = increment_reg })),
        .Add => try isel.emit(.add(updated, loaded, .{ .register = increment_reg })),
        .Sub => try isel.emit(.sub(updated, loaded, .{ .register = increment_reg })),
        .And => try isel.emit(.@"and"(updated, loaded, .{ .register = increment_reg })),
        .Or => try isel.emit(.orr(updated, loaded, .{ .register = increment_reg })),
        .Xor => try isel.emit(.eor(updated, loaded, .{ .register = increment_reg })),
        // Program order: and updated, loaded, increment ; orn updated, zr, updated
        .Nand => {
            try isel.emit(.orn(updated, operand.register(.zr), .{ .register = updated }));
            try isel.emit(.@"and"(updated, loaded, .{ .register = increment_reg }));
        },
        // Program order: [sxt updated, loaded] ; cmp current, increment (extended to the
        // operand width) ; csel updated, current, increment, keep. Exclusive byte and
        // halfword loads zero-extend, so signed narrow operands are sign-extended first;
        // only the low bits of `updated` are stored.
        .Max, .Min => {
            const narrow = operand.bytes() < 4;
            const signed = operand.signedness == .signed;
            const current = if (narrow and signed) updated else loaded;
            const keep: codegen.aarch64.encoding.ConditionCode = switch (op) {
                .Max => if (signed) .ge else .hs,
                .Min => if (signed) .le else .ls,
                else => unreachable,
            };
            try isel.emit(.csel(updated, current, increment_reg, keep));
            try isel.emit(.subs(operand.register(.zr), current, if (narrow) .{ .extended_register = .{
                .register = increment_reg,
                .extend = switch (operand.size) {
                    .byte => if (signed) .{ .sxtb = 0 } else .{ .uxtb = 0 },
                    .halfword => if (signed) .{ .sxth = 0 } else .{ .uxth = 0 },
                    else => unreachable,
                },
            } } else .{ .register = increment_reg }));
            if (narrow and signed) try isel.emit(.sbfm(updated, loaded, .{
                .N = .word,
                .immr = 0,
                .imms = @intCast(operand.bytes() * 8 - 1),
            }));
        },
    }
    try isel.emit(.loadAtomicSingle(operand.size, loaded, address.ra.x(), atomicAcquire(order), true));
    isel.instructions.items[retry] = .cbnz(status_ra.w(), -@as(i21, @intCast((isel.instructions.items.len - 1 - retry) * 4)));
    try increment.finish(isel);
    try address.finish(isel);
}

/// A read-modify-write of a float: the same loop, with the operation done in vector registers.
fn atomicFloatRmw(
    isel: *Select,
    inst: Air.Inst.Index,
    op: std.lang.AtomicRmwOp,
    pointer: Air.Inst.Ref,
    value: Air.Inst.Ref,
    order: std.lang.AtomicOrder,
) !void {
    const zcu = isel.pt.zcu;
    const ty = isel.air.typeOf(value, &zcu.intern_pool);
    const bits = ty.floatBits(isel.target);
    const size: codegen.aarch64.encoding.Instruction.LoadStore.Size = switch (bits) {
        16 => .halfword,
        32 => .word,
        64 => .doubleword,
        else => return isel.fail("unsupported atomic type {f}", .{isel.fmtType(ty)}),
    };
    const ptr_ty = isel.air.typeOf(pointer, &zcu.intern_pool);
    if ((ptr_ty.ptrAlignment(zcu).toByteUnits() orelse 0) < @divExact(bits, 8))
        return isel.fail("atomic access requires natural alignment", .{});
    const result = isel.live_values.fetchRemove(inst);
    defer if (result) |old| old.value.deref(isel);
    const result_ra = if (result) |old| try old.value.defReg(isel) else null;
    // Without `fullfp16` the operation is done in `f32`.
    const need_fcvt = bits == 16 and !isel.target.cpu.has(.aarch64, .fullfp16);
    const loaded_ra = try isel.allocIntReg();
    defer isel.freeReg(loaded_ra);
    const S = struct {
        fn general(ra: Register.Alias, float_bits: u16) Register {
            return if (float_bits == 64) ra.x() else ra.w();
        }
        fn scalar(ra: Register.Alias, float_bits: u16) Register {
            return switch (float_bits) {
                16 => ra.h(),
                32 => ra.s(),
                else => ra.d(),
            };
        }
    };
    const loaded = S.general(loaded_ra, bits);
    // The bits move through `s` for `f16`: `fmov` between `h` and `w` needs `fullfp16`.
    const move_bits = @max(bits, 32);
    if (result_ra) |ra| try isel.emit(.fmov(S.scalar(ra, move_bits), .{ .register = loaded }));

    const address = try (try isel.use(pointer)).matReg(isel);
    const increment = try (try isel.use(value)).matReg(isel);
    const updated_ra = try isel.allocIntReg();
    defer isel.freeReg(updated_ra);
    const status_ra = try isel.allocIntReg();
    defer isel.freeReg(status_ra);
    const temp_ra = try isel.allocVecReg();
    defer isel.freeReg(temp_ra);
    const rhs_ra = if (need_fcvt) try isel.allocVecReg() else increment.ra;
    defer if (need_fcvt) isel.freeReg(rhs_ra);
    const updated = S.general(updated_ra, bits);

    // Select emits backward. The failed store retries the load, update and store.
    const retry = isel.instructions.items.len;
    try isel.emit(.cbnz(status_ra.w(), 0));
    try isel.emit(.storeAtomicSingle(size, updated, address.ra.x(), atomicRelease(order), status_ra.w()));
    if (op == .Xchg) {
        try isel.emit(.fmov(updated, .{ .register = S.scalar(increment.ra, move_bits) }));
    } else {
        try isel.emit(.fmov(updated, .{ .register = S.scalar(temp_ra, move_bits) }));
        if (need_fcvt) try isel.emit(.fcvt(temp_ra.h(), temp_ra.s()));
        const op_bits = if (need_fcvt) 32 else bits;
        const lhs = S.scalar(temp_ra, op_bits);
        const rhs = S.scalar(rhs_ra, op_bits);
        try isel.emit(switch (op) {
            .Add => .fadd(lhs, lhs, rhs),
            .Sub => .fsub(lhs, lhs, rhs),
            .Max => .fmaxnm(lhs, lhs, rhs),
            .Min => .fminnm(lhs, lhs, rhs),
            else => return isel.fail("bad atomic {t} {f}", .{ op, isel.fmtType(ty) }),
        });
        if (need_fcvt) {
            try isel.emit(.fcvt(rhs_ra.s(), increment.ra.h()));
            try isel.emit(.fcvt(temp_ra.s(), temp_ra.h()));
        }
        try isel.emit(.fmov(S.scalar(temp_ra, move_bits), .{ .register = loaded }));
    }
    try isel.emit(.loadAtomicSingle(size, loaded, address.ra.x(), atomicAcquire(order), true));
    isel.instructions.items[retry] = .cbnz(status_ra.w(), -@as(i21, @intCast((isel.instructions.items.len - 1 - retry) * 4)));
    try increment.finish(isel);
    try address.finish(isel);
}

fn atomicIntCmpxchg(isel: *Select, inst: Air.Inst.Index, optional_ty: ZigType, cmpxchg: Air.Cmpxchg, strong: bool) !void {
    if (isel.isAtomic128(cmpxchg.ptr)) {
        // `__sb0_atomic_cmpxchg_16(ptr, ?*?u128 result, expected, desired)` writes the optional result.
        const result = isel.live_values.fetchRemove(inst);
        defer if (result) |observed| observed.value.deref(isel);
        const result_vi: ?Value.Index = if (result) |observed| result_vi: {
            try observed.value.defAddr(isel, optional_ty, .{}) orelse break :result_vi null;
            break :result_vi observed.value;
        } else null;
        return isel.atomic128Call("__sb0_atomic_cmpxchg_16", null, .void, &.{
            .{ .value = .{ .ref = cmpxchg.ptr, .ra = .r0 } },
            .{ .result = .{ .vi = result_vi, .ra = .r1 } },
            .{ .pair = .{ .ref = cmpxchg.expected_value, .lo = .r2 } },
            .{ .pair = .{ .ref = cmpxchg.new_value, .lo = .r4 } },
        });
    }
    const operand = try isel.atomicInteger(cmpxchg.ptr);
    // `?*T` and friends hold null as zero: no presence byte, the result is
    // the observed value on failure and zero on success.
    const payload_repr = optional_ty.optionalReprIsPayload(isel.pt.zcu);
    const result = isel.live_values.fetchRemove(inst);
    defer if (result) |observed| observed.value.deref(isel);
    const result_ra = if (result) |observed| payload: {
        if (payload_repr) break :payload try observed.value.defReg(isel);
        var part = observed.value.field(optional_ty, 0, operand.bytes());
        break :payload try (try part.only(isel)).?.defReg(isel);
    } else null;
    const loaded_ra = result_ra orelse try isel.allocIntReg();
    const loaded_lock: RegLock = if (result_ra != null) isel.tryLockReg(loaded_ra) else .{ .ra = loaded_ra };
    defer loaded_lock.unlock(isel);
    const present_ra = if (payload_repr) null else if (result) |observed| present: {
        var part = observed.value.field(optional_ty, operand.bytes(), 1);
        break :present try (try part.only(isel)).?.defReg(isel);
    } else null;
    const present_lock: RegLock = if (present_ra) |ra| isel.tryLockReg(ra) else .empty;
    defer present_lock.unlock(isel);

    const address = try (try isel.use(cmpxchg.ptr)).matReg(isel);
    const expected = try (try isel.use(cmpxchg.expected_value)).matReg(isel);
    const replacement = try (try isel.use(cmpxchg.new_value)).matReg(isel);
    const status_ra = try isel.allocIntReg();
    defer isel.freeReg(status_ra);
    const loaded = operand.register(loaded_ra);
    const expected_reg = operand.register(expected.ra);

    if (result_ra != null) try operand.extendSigned(isel, loaded_ra);
    const done = isel.instructions.items.len;
    if (present_ra) |ra| try isel.emit(.movz(ra.w(), 1, .{ .lsl = .@"0" }));
    const failure = isel.instructions.items.len;
    try isel.emit(.clrex(15));
    const mismatch = isel.instructions.items.len;
    try isel.emit(.b(@intCast((isel.instructions.items.len + 1 - done) * 4)));
    if (present_ra) |ra| try isel.emit(.movz(ra.w(), 0, .{ .lsl = .@"0" }));
    if (payload_repr) if (result_ra) |ra| try isel.emit(.movz(operand.register(ra), 0, .{ .lsl = .@"0" }));
    const branch_on_status = isel.instructions.items.len;
    try isel.emit(.cbnz(status_ra.w(), if (strong) 0 else @intCast((branch_on_status + 1 - failure) * 4)));
    try isel.emit(.storeAtomicSingle(operand.size, operand.register(replacement.ra), address.ra.x(), atomicRelease(cmpxchg.successOrder()), status_ra.w()));
    try isel.emit(.@"b."(.ne, @intCast((isel.instructions.items.len + 1 - mismatch) * 4)));
    try isel.emit(.subs(operand.register(.zr), loaded, switch (operand.size) {
        .byte => .{ .extended_register = .{ .register = expected_reg, .extend = .{ .uxtb = 0 } } },
        .halfword => .{ .extended_register = .{ .register = expected_reg, .extend = .{ .uxth = 0 } } },
        .word, .doubleword => .{ .register = expected_reg },
    }));
    try isel.emit(.loadAtomicSingle(operand.size, loaded, address.ra.x(), atomicAcquire(cmpxchg.successOrder()) or atomicAcquire(cmpxchg.failureOrder()), true));
    if (strong) isel.instructions.items[branch_on_status] = .cbnz(status_ra.w(), -@as(i21, @intCast((isel.instructions.items.len - branch_on_status - 1) * 4)));
    try replacement.finish(isel);
    try expected.finish(isel);
    try address.finish(isel);
}

pub fn emit(isel: *Select, instruction: codegen.aarch64.encoding.Instruction) !void {
    wip_mir_log.debug("  | {f}", .{instruction});
    if (isel.only_general and !isel.in_assembly and general_only.isVectorWord(@bitCast(instruction))) isel.uses_vectors = true;
    try isel.instructions.append(isel.pt.zcu.gpa, instruction);
}

fn mark(isel: *Select, what: @FieldType(codegen.aarch64.Mir.Mark, "what")) !void {
    try isel.marks.append(isel.pt.zcu.gpa, .{ .label = @intCast(isel.instructions.items.len), .what = what });
}

/// `body`, whose variables are only there while it runs.
fn scope(isel: *Select, air_body: []const Air.Inst.Index) codegen.Error!void {
    // Backwards: the end comes first.
    if (isel.wants_marks) try isel.mark(.leave_block);
    try isel.body(air_body);
    if (isel.wants_marks) try isel.markBlock();
}
/// The start of the block whose `leave_block` came before.
fn markBlock(isel: *Select) !void {
    const label = isel.instructions.items.len;
    if (isel.marks.last()) |last| if (last.what == .leave_block and last.label == label) {
        // Nothing is in it.
        _ = isel.marks.pop();
        return;
    };
    try isel.mark(.enter_block);
}

pub fn markName(isel: *Select, name: []const u8) !codegen.aarch64.Mir.Mark.Name {
    const start = isel.mark_names.items.len;
    try isel.mark_names.appendSlice(isel.pt.zcu.gpa, name);
    return .{ .start = @intCast(start), .len = @intCast(name.len) };
}

/// Where a value is in memory, for the debugger. With `keep` it gets a place there if it has none.
/// Registers are not told: they hold a value only for a few instructions. A value that has a place
/// is written to it as soon as it is computed, and the place is never used for anything else.
pub fn placeOf(isel: *Select, vi: Value.Index, keep: bool) codegen.aarch64.Mir.Mark.Place {
    const offset, const root_vi = vi.valueParent(isel);
    const slot: Value.Indirect = switch (root_vi.parent(isel)) {
        .stack_slot => |stack_slot| stack_slot,
        .unallocated => new: {
            if (!keep) return .unknown;
            const stack_slot = root_vi.allocStackSlot(isel);
            root_vi.setParent(isel, .{ .stack_slot = stack_slot });
            break :new stack_slot;
        },
        // An argument that is passed by its address.
        .address => |address_vi| return switch (isel.placeOf(address_vi, keep)) {
            .memory => |m| if (offset == 0) .{ .pointer = m } else .unknown,
            else => .unknown,
        },
        .value => unreachable,
        .constant => return .unknown,
    };
    return .{ .memory = .{
        .base = if (slot.base == Register.Alias.fp) .fp else .sp,
        .offset = std.math.cast(i32, @as(i65, slot.offset) + offset) orelse return .unknown,
    } };
}

fn markVariable(isel: *Select, air_inst_index: Air.Inst.Index, air_tag: Air.Inst.Tag) !void {
    const zcu = isel.pt.zcu;
    const pl_op = isel.air.instructions.items(.data)[@backingInt(air_inst_index)].pl_op;
    const op_ty = isel.air.typeOf(pl_op.operand, &zcu.intern_pool);
    const place: codegen.aarch64.Mir.Mark.Place = if (pl_op.operand.toInterned()) |known|
        if (air_tag == .dbg_var_ptr) .unknown else .{ .value = known }
    else place: {
        var operand = pl_op.operand.toIndex().?;
        if (air_tag == .dbg_var_ptr) {
            const tags = isel.air.instructions.items(.tag);
            while (tags[@backingInt(operand)] == .ptr_cast or tags[@backingInt(operand)] == .bit_cast) {
                const ty_op = isel.air.instructions.items(.data)[@backingInt(operand)].ty_op;
                operand = ty_op.operand.toIndex() orelse break :place .unknown;
            }
            // Its memory is known when the instructions before this one are done.
            break :place .{ .alloc = operand };
        }
        // Nothing needs the value from here on: by now it may be gone.
        const vi = isel.live_values.get(operand) orelse break :place .unknown;
        break :place isel.placeOf(vi, zcu.navFileScope(isel.nav_index).mod.?.optimize_mode == .debug);
    };
    const air_name: Air.NullTerminatedString = @fromBackingInt(@intCast(pl_op.payload));
    try isel.mark(.{ .variable = .{
        .arg = air_tag == .dbg_arg_inline,
        .name = if (air_name == .none) .none else try isel.markName(air_name.toSlice(isel.air)),
        .type = (if (air_tag == .dbg_var_ptr) op_ty.childType(zcu) else op_ty).toIntern(),
        .place = place,
    } });
}

/// All memory of variables has its place now.
pub fn finishMarks(isel: *Select) void {
    for (isel.marks.items) |*x| switch (x.what) {
        .variable => |*variable| switch (variable.place) {
            .alloc => |inst| variable.place = if (isel.alloc_offsets.get(inst)) |offset|
                .{ .memory = .{ .base = .sp, .offset = offset } }
            else
                .unknown,
            else => {},
        },
        else => {},
    };
}

fn emitPanic(isel: *Select, panic_id: Zcu.SimplePanicId) !void {
    const zcu = isel.pt.zcu;
    try isel.nav_relocs.append(zcu.gpa, .{
        .nav = switch (zcu.intern_pool.indexToKey(zcu.std_lang_decl_values.get(panic_id.toStdLangDecl()))) {
            else => unreachable,
            inline .@"extern", .func => |func| func.owner_nav,
        },
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.bl(0));
}

fn emitLiteral(isel: *Select, bytes: []const u8) !void {
    const words: []align(1) const u32 = @ptrCast(bytes);
    const literals = try isel.literals.addManyAsSlice(isel.pt.zcu.gpa, words.len);
    switch (isel.target.cpu.arch.endian()) {
        .little => @memcpy(literals, words),
        .big => for (words, 0..) |word, word_index| {
            literals[literals.len - 1 - word_index] = @byteSwap(word);
        },
    }
}

pub fn fail(isel: *Select, comptime format: []const u8, args: anytype) codegen.Error {
    @branchHint(.cold);
    return isel.pt.zcu.codegenFail(isel.nav_index, format, args);
}

/// Whether a value of type `ty` (ABI size `size`) can be loaded into register parts.
/// Unions, oversized aggregates and optionals without a payload representation have no
/// register decomposition; they are copied wholesale with `memcpy` instead.
fn loadsViaRegisters(isel: *Select, ty: ZigType, size: u64) bool {
    const zcu = isel.pt.zcu;
    return size <= Value.max_parts and
        ty.zigTypeTag(zcu) != .@"union" and
        !(ty.zigTypeTag(zcu) == .optional and !ty.optionalReprIsPayload(zcu));
}

/// Saturating add/sub of an integer of 1...31 or 33...63 bits (word or doubleword register arithmetic).
/// Emission is in reverse execution order; the program order is
///   add/sub  sum, a, b
///   unsigned add:  ubfm t, sum, #0, #bits-1 ; cmp sum, t ; csinv res, sum, zr, eq ; ubfm res, res, #0, #bits-1
///   unsigned sub:  csel res, sum, zr, cs  (the flags come from subs sum, a, b)
///   signed:        sbfm t, sum, #0, #bits-1 ; cmp sum, t ; sbfm t, sum, #rb-1, #rb-1 ; eor t, t, #maxInt ; csel res, sum, t, eq
fn narrowSat(
    isel: *Select,
    air_tag: Air.Inst.Tag,
    int_info: std.lang.Type.Int,
    res_ra: Register.Alias,
    lhs_ra: Register.Alias,
    rhs_ra: Register.Alias,
) !void {
    const gs: Register.GeneralSize = if (int_info.bits > 32) .doubleword else .word;
    const reg_bits: u6 = if (int_info.bits > 32) 63 else 31;
    const sum_ra = try isel.allocIntReg();
    defer isel.freeReg(sum_ra);
    switch (int_info.signedness) {
        .unsigned => switch (air_tag) {
            else => unreachable,
            .add_sat => {
                const t_ra = try isel.allocIntReg();
                defer isel.freeReg(t_ra);
                try isel.emit(.ubfm(res_ra.general(gs), res_ra.general(gs), .{
                    .N = gs,
                    .immr = 0,
                    .imms = @intCast(int_info.bits - 1),
                }));
                try isel.emit(.csinv(res_ra.general(gs), sum_ra.general(gs), Register.Alias.zr.general(gs), .eq));
                try isel.emit(.subs(Register.Alias.zr.general(gs), sum_ra.general(gs), .{ .register = t_ra.general(gs) }));
                try isel.emit(.ubfm(t_ra.general(gs), sum_ra.general(gs), .{
                    .N = gs,
                    .immr = 0,
                    .imms = @intCast(int_info.bits - 1),
                }));
                try isel.emit(.add(sum_ra.general(gs), lhs_ra.general(gs), .{ .register = rhs_ra.general(gs) }));
            },
            .sub_sat => {
                try isel.emit(.csel(res_ra.general(gs), sum_ra.general(gs), Register.Alias.zr.general(gs), .cs));
                try isel.emit(.subs(sum_ra.general(gs), lhs_ra.general(gs), .{ .register = rhs_ra.general(gs) }));
            },
        },
        .signed => {
            const t_ra = try isel.allocIntReg();
            defer isel.freeReg(t_ra);
            try isel.emit(.csel(res_ra.general(gs), sum_ra.general(gs), t_ra.general(gs), .eq));
            // The saturated value: the sign of the exact result decides between minInt and maxInt.
            if (int_info.bits > 1) try isel.emit(.eor(t_ra.general(gs), t_ra.general(gs), .{ .immediate = .{
                .N = gs,
                .immr = 0,
                .imms = @intCast(int_info.bits - 2),
            } }));
            try isel.emit(.sbfm(t_ra.general(gs), sum_ra.general(gs), .{
                .N = gs,
                .immr = reg_bits,
                .imms = reg_bits,
            }));
            try isel.emit(.subs(Register.Alias.zr.general(gs), sum_ra.general(gs), .{ .register = t_ra.general(gs) }));
            try isel.emit(.sbfm(t_ra.general(gs), sum_ra.general(gs), .{
                .N = gs,
                .immr = 0,
                .imms = @intCast(int_info.bits - 1),
            }));
            try isel.emit(switch (air_tag) {
                else => unreachable,
                .add_sat => .add(sum_ra.general(gs), lhs_ra.general(gs), .{ .register = rhs_ra.general(gs) }),
                .sub_sat => .sub(sum_ra.general(gs), lhs_ra.general(gs), .{ .register = rhs_ra.general(gs) }),
            });
        },
    }
}
/// Saturating shift left of an integer of 2...64 bits. The value is shifted to the top of the register
/// (`k = register bits - bits`), shifted left by the amount, and shifted back: the shift lost no bits
/// exactly when the round trip gives the shifted-up value again. Emission is in reverse execution order;
/// the program order is
///   lsl t, a, #k ; lslv u, t, s ; lsrv/asrv v, u, s ; cmp v, t
///   unsigned: lsr r, u, #k ; csinv res, r, zr, eq ; (ubfm res, res, #0, #bits-1)
///   signed:   asr r, u, #k ; asr z, a, #rb-1 ; eor z, z, #maxInt ; csel res, r, z, eq
fn narrowShlSat(
    isel: *Select,
    int_info: std.lang.Type.Int,
    res_ra: Register.Alias,
    lhs_ra: Register.Alias,
    rhs_ra: Register.Alias,
    rhs_bits: u7,
) !void {
    const gs: Register.GeneralSize = if (int_info.bits > 32) .doubleword else .word;
    const reg_bits: u7 = if (int_info.bits > 32) 64 else 32;
    const bits: u7 = @intCast(int_info.bits);
    const k: u7 = reg_bits - bits;
    const top_ra = if (k == 0) lhs_ra else try isel.allocIntReg();
    defer if (k != 0) isel.freeReg(top_ra);
    const shifted_ra = try isel.allocIntReg();
    defer isel.freeReg(shifted_ra);
    const back_ra = try isel.allocIntReg();
    defer isel.freeReg(back_ra);
    switch (int_info.signedness) {
        .unsigned => {
            if (k != 0) try isel.emit(.ubfm(res_ra.general(gs), res_ra.general(gs), .{
                .N = gs,
                .immr = 0,
                .imms = @intCast(bits - 1),
            }));
            try isel.emit(.csinv(res_ra.general(gs), back_ra.general(gs), Register.Alias.zr.general(gs), .eq));
            try isel.emit(.ubfm(back_ra.general(gs), shifted_ra.general(gs), .{
                .N = gs,
                .immr = @intCast(k),
                .imms = @intCast(reg_bits - 1),
            }));
        },
        .signed => {
            const sat_ra = try isel.allocIntReg();
            defer isel.freeReg(sat_ra);
            try isel.emit(.csel(res_ra.general(gs), back_ra.general(gs), sat_ra.general(gs), .eq));
            try isel.emit(.eor(sat_ra.general(gs), sat_ra.general(gs), .{ .immediate = .{
                .N = gs,
                .immr = 0,
                .imms = @intCast(bits - 2),
            } }));
            try isel.emit(.sbfm(sat_ra.general(gs), lhs_ra.general(gs), .{
                .N = gs,
                .immr = @intCast(reg_bits - 1),
                .imms = @intCast(reg_bits - 1),
            }));
            try isel.emit(.sbfm(back_ra.general(gs), shifted_ra.general(gs), .{
                .N = gs,
                .immr = @intCast(k),
                .imms = @intCast(reg_bits - 1),
            }));
        },
    }
    // The comparison needs the round trip value, which is computed from the shifted value: emitted after
    // (that is, executed before) the selection above. `back_ra` holds the selection result, so the round
    // trip uses `check_ra`.
    const check_ra = try isel.allocIntReg();
    defer isel.freeReg(check_ra);
    try isel.emit(.subs(Register.Alias.zr.general(gs), check_ra.general(gs), .{ .register = top_ra.general(gs) }));
    try isel.emit(switch (int_info.signedness) {
        .unsigned => .lsrv(check_ra.general(gs), shifted_ra.general(gs), rhs_ra.general(gs)),
        .signed => .asrv(check_ra.general(gs), shifted_ra.general(gs), rhs_ra.general(gs)),
    });
    // The instruction takes the amount modulo the size of the register: from there on nothing is left.
    if (rhs_bits > std.math.log2_int(u7, reg_bits)) {
        const rhs_gs: Register.GeneralSize = if (rhs_bits > 32) .doubleword else .word;
        try isel.emit(.csel(shifted_ra.general(gs), shifted_ra.general(gs), Register.Alias.zr.general(gs), .lo));
        try isel.emit(.subs(Register.Alias.zr.general(rhs_gs), rhs_ra.general(rhs_gs), .{ .immediate = reg_bits }));
    }
    try isel.emit(.lslv(shifted_ra.general(gs), top_ra.general(gs), rhs_ra.general(gs)));
    if (k != 0) try isel.emit(.ubfm(top_ra.general(gs), lhs_ra.general(gs), .{
        .N = gs,
        .immr = @intCast(reg_bits - k),
        .imms = @intCast(bits - 1),
    }));
}
/// `amount_ra` = a shift amount of more than 64 bits, or all ones when it does not fit in 64.
fn clampedAmount(isel: *Select, amount_ra: Register.Alias, amount: Air.Inst.Ref) !void {
    const ty = isel.air.typeOf(amount, &isel.pt.zcu.intern_pool);
    const amount_vi = try isel.use(amount);
    const rest_ra = try isel.allocIntReg();
    defer isel.freeReg(rest_ra);
    try isel.emit(.csinv(amount_ra.x(), amount_ra.x(), .xzr, .eq));
    try isel.emit(.subs(.xzr, rest_ra.x(), .{ .immediate = 0 }));
    var offset = ty.abiSize(isel.pt.zcu);
    while (offset > 0) {
        offset -= 8;
        var part_it = amount_vi.field(ty, offset, 8);
        const part_vi = try part_it.only(isel);
        const part_mat = try part_vi.?.matReg(isel);
        try isel.emit(switch (offset) {
            0 => .orr(amount_ra.x(), .xzr, .{ .register = part_mat.ra.x() }),
            8 => .orr(rest_ra.x(), .xzr, .{ .register = part_mat.ra.x() }),
            else => .orr(rest_ra.x(), rest_ra.x(), .{ .register = part_mat.ra.x() }),
        });
        try part_mat.finish(isel);
    }
}
/// The largest integer width with a register part model (`Value.max_parts` 64 bit parts).
const wide_int_max_bits = 1024;
/// The largest integer width the big-integer helpers of `lib/compiler_rt/bigint.sig` take. Integers of
/// 1025..4096 bits have no part model: they live in memory and every operation is a helper call.
const wide_int_helper_max_bits = 4096;

/// Integers of more than 128 bits have no inline lowering. Their operations call the big-integer helpers of
/// `lib/compiler_rt/bigint.sig`, which take operands and results as little-endian 64 bit limbs in memory.
/// Returns the width of `ty` if it is such an integer type of at most 4096 bits, null for any other type,
/// and fails for wider integers.
fn wideIntBits(isel: *Select, air_tag: Air.Inst.Tag, ty: ZigType) !?u16 {
    return isel.helperIntBits(air_tag, ty, 128);
}

/// Like `wideIntBits`, for an operation whose inline lowering stops at `inline_max_bits`.
fn helperIntBits(isel: *Select, air_tag: Air.Inst.Tag, ty: ZigType, inline_max_bits: u16) !?u16 {
    const zcu = isel.pt.zcu;
    if (!ty.isAbiInt(zcu)) return null;
    const bits = ty.intInfo(zcu).bits;
    if (bits <= inline_max_bits) return null;
    if (bits > wide_int_helper_max_bits)
        return isel.fail("too big {t} {f}: integers wider than {d} bits are not supported by this backend", .{ air_tag, isel.fmtType(ty), wide_int_helper_max_bits });
    return bits;
}

/// `res = helper(&operand, bits)` of the bit counting helpers: the count comes back in x0.
fn wideCount(isel: *Select, res_vi: Value.Index, ty: ZigType, name: [*:0]const u8, operand: Air.Inst.Ref) !void {
    if (!res_vi.isUsed(isel)) return;
    try isel.beginWideCall(name, res_vi);
    try isel.wideArgs(res_vi, &.{
        .{ .address = operand },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
    });
}

fn wideSigned(isel: *Select, ty: ZigType) u64 {
    return @intFromBool(ty.intInfo(isel.pt.zcu).signedness == .signed);
}

/// An argument of a call to a big-integer helper; the arguments take the registers x0, x1, ... in order.
const WideArg = union(enum) {
    /// The address of the memory that receives the result value passed to `wideArgs`.
    result,
    /// The address of the memory image of the integer `ref`.
    address: Air.Inst.Ref,
    /// The integer `ref` of at most 64 bits, in a register.
    value: Air.Inst.Ref,
    /// The shift amount `ref` of more than 64 bits, or all ones when it needs them.
    clamped: Air.Inst.Ref,
    /// The 64 bit part at `offset` of the integer `ref` of 65...128 bits, in a register.
    part: struct { ref: Air.Inst.Ref, offset: u64 },
    imm: u64,
    /// The address `sp + offset` of the 4 byte overflow flag.
    flag: u64,
};

/// Begin a call of the compiler_rt function `name` that returns in x0 the value `ret_vi` (or nothing).
/// Emission is in reverse execution order: the sequence that follows (`wideArgs`) executes first.
fn beginWideCall(isel: *Select, name: [*:0]const u8, ret_vi: ?Value.Index) !void {
    const gpa = isel.pt.zcu.gpa;
    try call.prepareReturn(isel);
    if (ret_vi) |vi| try call.returnLiveIn(isel, vi, .r0);
    try call.finishReturn(isel);

    try call.prepareCallee(isel);
    try isel.global_relocs.append(gpa, .{
        .name = name,
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.bl(0));
    try call.finishCallee(isel);

    try call.prepareParams(isel);
}

/// Pass `args` to the call begun with `beginWideCall`. `res_vi` is the value whose address `.result` passes.
fn wideArgs(isel: *Select, res_vi: Value.Index, args: []const WideArg) !void {
    const ip = &isel.pt.zcu.intern_pool;
    const param_regs = [_]Register.Alias{ .r0, .r1, .r2, .r3, .r4, .r5, .r6, .r7 };
    var index = args.len;
    while (index > 0) {
        index -= 1;
        const ra = param_regs[index];
        switch (args[index]) {
            .result => try call.paramAddress(isel, res_vi, ra),
            .address => |ref| try call.paramAddress(isel, try isel.use(ref), ra),
            .value => |ref| try call.paramLiveOut(isel, try isel.use(ref), ra),
            .clamped => |ref| try isel.clampedAmount(ra, ref),
            .part => |part| {
                const vi = try isel.use(part.ref);
                var part_it = vi.field(isel.air.typeOf(part.ref, ip), part.offset, 8);
                const part_vi = try part_it.only(isel);
                try call.paramLiveOut(isel, part_vi.?, ra);
            },
            .imm => |imm| try isel.movImmediate(ra.x(), imm),
            .flag => |offset| try call.paramReg(isel, .sp, offset, ra),
        }
    }
    try call.finishParams(isel);
}

/// `res = helper(&res, &lhs, &rhs, bits, signed)` of the wrapping big-integer helpers of `bigint.sig`.
fn wideBinary(
    isel: *Select,
    res_vi: Value.Index,
    ty: ZigType,
    name: [*:0]const u8,
    lhs: Air.Inst.Ref,
    rhs: Air.Inst.Ref,
) !void {
    try res_vi.defAddr(isel, ty, .{}) orelse return;
    try isel.beginWideCall(name, null);
    try isel.wideArgs(res_vi, &.{
        .result,
        .{ .address = lhs },
        .{ .address = rhs },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
        .{ .imm = isel.wideSigned(ty) },
    });
}

/// `res = helper(&res, &operand, bits, signed)`.
fn wideUnary(isel: *Select, res_vi: Value.Index, ty: ZigType, name: [*:0]const u8, operand: Air.Inst.Ref) !void {
    try res_vi.defAddr(isel, ty, .{}) orelse return;
    try isel.beginWideCall(name, null);
    try isel.wideArgs(res_vi, &.{
        .result,
        .{ .address = operand },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
        .{ .imm = isel.wideSigned(ty) },
    });
}

/// `res = helper(&res, &lhs, amount, bits, signed)`: the shift amount is passed in a register.
fn wideShift(isel: *Select, res_vi: Value.Index, ty: ZigType, name: [*:0]const u8, lhs: Air.Inst.Ref, amount: Air.Inst.Ref) !void {
    try res_vi.defAddr(isel, ty, .{}) orelse return;
    try isel.beginWideCall(name, null);
    try isel.wideArgs(res_vi, &.{
        .result,
        .{ .address = lhs },
        if (isel.air.typeOf(amount, &isel.pt.zcu.intern_pool).intInfo(isel.pt.zcu).bits > 64) .{ .clamped = amount } else .{ .value = amount },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
        .{ .imm = isel.wideSigned(ty) },
    });
}

/// `res = __cmpei4(&lhs, &rhs, bits, signed, op)`: the boolean result comes back in x0.
fn wideCompare(
    isel: *Select,
    res_vi: Value.Index,
    ty: ZigType,
    op: std.math.CompareOperator,
    lhs: Air.Inst.Ref,
    rhs: Air.Inst.Ref,
) !void {
    if (!res_vi.isUsed(isel)) return;
    try isel.beginWideCall("__cmpei4", res_vi);
    try isel.wideArgs(res_vi, &.{
        .{ .address = lhs },
        .{ .address = rhs },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
        .{ .imm = isel.wideSigned(ty) },
        .{ .imm = @backingInt(op) },
    });
}

/// `res = (dst_ty)operand` for an integer cast or truncation to an integer of more than 128 bits, or between
/// integers that are not both of at most 128 bits.
fn wideResize(isel: *Select, res_vi: Value.Index, dst_ty: ZigType, operand: Air.Inst.Ref, src_ty: ZigType) !void {
    const zcu = isel.pt.zcu;
    const dst_info = dst_ty.intInfo(zcu);
    const src_info = src_ty.intInfo(zcu);
    try res_vi.defAddr(isel, dst_ty, .{}) orelse return;
    if (src_info.bits > 128) {
        try isel.beginWideCall("__resizeei4", null);
        try isel.wideArgs(res_vi, &.{
            .result,
            .{ .imm = dst_info.bits },
            .{ .imm = isel.wideSigned(dst_ty) },
            .{ .address = operand },
            .{ .imm = src_info.bits },
            .{ .imm = isel.wideSigned(src_ty) },
        });
    } else {
        try isel.beginWideCall("__resize128ei4", null);
        try isel.wideArgs(res_vi, &.{
            .result,
            .{ .imm = dst_info.bits },
            .{ .imm = isel.wideSigned(dst_ty) },
            if (src_info.bits > 64) .{ .part = .{ .ref = operand, .offset = 0 } } else .{ .value = operand },
            if (src_info.bits > 64) .{ .part = .{ .ref = operand, .offset = 8 } } else .{ .imm = 0 },
            .{ .imm = src_info.bits },
            .{ .imm = isel.wideSigned(src_ty) },
        });
    }
}

/// `add`/`sub` (and their wrapping and checked forms) of an integer of more than 128 bits. The checked forms
/// call the overflow variant of the helper and panic when it reports an overflow.
fn wideAddOrSub(
    isel: *Select,
    res_vi: Value.Index,
    air_tag: Air.Inst.Tag,
    ty: ZigType,
    lhs: Air.Inst.Ref,
    rhs: Air.Inst.Ref,
) !void {
    const signed = isel.wideSigned(ty) != 0;
    const is_add = switch (air_tag) {
        .add, .add_wrap, .add_safe => true,
        else => false,
    };
    switch (air_tag) {
        .add_safe, .sub_safe => {
            const flag_offset = InternPool.Alignment.@"4".forward(isel.stack_size);
            isel.stack_size = @intCast(flag_offset + 4);
            try res_vi.defAddr(isel, ty, .{}) orelse return;
            {
                // The register is free again before the call: `prepareReturn` expects no reserved one.
                const flag_ra = try isel.allocIntReg();
                defer isel.freeReg(flag_ra);
                // Panic unless the flag read back from the stack is zero.
                const skip_label = isel.instructions.items.len;
                try isel.emitPanic(.integer_overflow);
                try isel.emit(.@"b."(.eq, @intCast((isel.instructions.items.len + 1 - skip_label) << 2)));
                try isel.emit(.subs(.wzr, flag_ra.w(), .{ .immediate = 0 }));
                try isel.loadReg(flag_ra, 4, .unsigned, .sp, flag_offset);
            }
            try isel.beginWideCall(if (is_add)
                (if (signed) "__addoei4" else "__uaddoei4")
            else
                (if (signed) "__suboei4" else "__usuboei4"), null);
            try isel.wideArgs(res_vi, &.{
                .result,
                .{ .address = lhs },
                .{ .address = rhs },
                .{ .imm = ty.intInfo(isel.pt.zcu).bits },
                .{ .flag = flag_offset },
            });
        },
        else => try isel.wideBinary(res_vi, ty, if (is_add) "__addei4" else "__subei4", lhs, rhs),
    }
}

/// `add_with_overflow`, `sub_with_overflow` and `mul_with_overflow` of an integer of more than 128 bits: the
/// helper writes the wrapped value and the 4 byte flag.
fn wideOverflow(
    isel: *Select,
    res_vi: Value.Index,
    air_tag: Air.Inst.Tag,
    result_ty: ZigType,
    ty: ZigType,
    lhs: Air.Inst.Ref,
    rhs: Air.Inst.Ref,
) !void {
    const signed = isel.wideSigned(ty) != 0;
    const ty_size = ty.abiSize(isel.pt.zcu);
    var overflow_it = res_vi.field(result_ty, ty_size, 1);
    const overflow_vi = try overflow_it.only(isel);
    var wrapped_it = res_vi.field(result_ty, 0, ty_size);
    const wrapped_vi = (try wrapped_it.only(isel)).?;
    const flag_offset = InternPool.Alignment.@"4".forward(isel.stack_size);
    isel.stack_size = @intCast(flag_offset + 4);
    const overflow_ra = try overflow_vi.?.defReg(isel);
    if (overflow_ra) |ra| try isel.loadReg(ra, 4, .unsigned, .sp, flag_offset);
    const wrapped_used = try wrapped_vi.defAddr(isel, ty, .{}) != null;
    if (overflow_ra == null and !wrapped_used) return;
    try isel.beginWideCall(switch (air_tag) {
        .add_with_overflow => if (signed) "__addoei4" else "__uaddoei4",
        .sub_with_overflow => if (signed) "__suboei4" else "__usuboei4",
        else => if (signed) "__muloei4" else "__umuloei4",
    }, null);
    try isel.wideArgs(wrapped_vi, &.{
        .result,
        .{ .address = lhs },
        .{ .address = rhs },
        .{ .imm = ty.intInfo(isel.pt.zcu).bits },
        .{ .flag = flag_offset },
    });
}

/// Start the `memcpy` that defines the element value `elem_vi` of type `elem_ty` from memory.
/// Emission is in reverse execution order: the caller then emits the computation of the source
/// address into `.r1` (it executes before this sequence), then calls `finishElemMemcpy`.
/// Returns null when `elem_vi` is unused.
fn beginElemMemcpy(isel: *Select, elem_vi: Value.Index, elem_ty: ZigType, size: u64) !?void {
    const gpa = isel.pt.zcu.gpa;
    try elem_vi.defAddr(isel, elem_ty, .{}) orelse return null;

    try call.prepareReturn(isel);
    try call.finishReturn(isel);

    try call.prepareCallee(isel);
    try isel.global_relocs.append(gpa, .{
        .name = "memcpy",
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.bl(0));
    try call.finishCallee(isel);

    try call.prepareParams(isel);
    try isel.movImmediate(.x2, size);
}

/// Complete the sequence started by `beginElemMemcpy`: the destination address goes into `.r0`.
fn finishElemMemcpy(isel: *Select, elem_vi: Value.Index) !void {
    try call.paramAddress(isel, elem_vi, .r0);
    try call.finishParams(isel);
}

/// dst = src
fn movImmediate(isel: *Select, dst_reg: Register, src_imm: u64) !void {
    const sf = dst_reg.format.general;
    if (src_imm == 0) {
        const zr: Register = switch (sf) {
            .word => .wzr,
            .doubleword => .xzr,
        };
        return isel.emit(.orr(dst_reg, zr, .{ .register = zr }));
    }

    const Part = u16;
    const min_part: Part = std.math.minInt(Part);
    const max_part: Part = std.math.maxInt(Part);

    const parts: [4]Part = @bitCast(switch (sf) {
        .word => @as(u32, @intCast(src_imm)),
        .doubleword => @as(u64, @intCast(src_imm)),
    });
    const width: u7 = switch (sf) {
        .word => 32,
        .doubleword => 64,
    };
    const parts_len: u3 = @intCast(@divExact(width, @bitSizeOf(Part)));
    var equal_min_count: u3 = 0;
    var equal_max_count: u3 = 0;
    for (parts[0..parts_len]) |part| {
        equal_min_count += @intFromBool(part == min_part);
        equal_max_count += @intFromBool(part == max_part);
    }

    const equal_fill_count, const fill_part: Part = if (equal_min_count >= equal_max_count)
        .{ equal_min_count, min_part }
    else
        .{ equal_max_count, max_part };
    var remaining_parts = @max(parts_len - equal_fill_count, 1);

    if (remaining_parts > 1) {
        var elem_width: u8 = 2;
        while (elem_width <= width) : (elem_width <<= 1) {
            const emask = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - elem_width);
            const rmask = @divExact(@as(u64, switch (sf) {
                .word => std.math.maxInt(u32),
                .doubleword => std.math.maxInt(u64),
            }), emask);
            const elem = src_imm & emask;
            if (src_imm != elem * rmask) continue;
            const imask: u64 = @bitCast(@as(i64, @bitCast(elem << 63)) >> 63);
            const lsb0 = elem ^ (imask & emask);
            const lsb1 = (lsb0 - 1) | lsb0;
            if ((lsb1 +% 1) & lsb1 == 0) {
                const lo: u6 = @intCast(@ctz(lsb0));
                const hi: u6 = @intCast(@clz(lsb0) - (64 - elem_width));
                const mid: u6 = @intCast(elem_width - lo - hi);
                const smask: u6 = @truncate(imask);
                const mid_masked = mid & ~smask;
                return isel.emit(.orr(
                    dst_reg,
                    switch (sf) {
                        .word => .wzr,
                        .doubleword => .xzr,
                    },
                    .{ .immediate = .{
                        .N = @fromBackingInt(@intCast(elem_width >> 6)),
                        .immr = hi + mid_masked,
                        .imms = ((((lo + hi) & smask) | mid_masked) - 1) | (-%@as(u6, @truncate(elem_width)) << 1),
                    } },
                ));
            }
        }
    }

    var part_index = parts_len;
    while (part_index > 0) {
        part_index -= 1;
        if (part_index >= remaining_parts and parts[part_index] == fill_part) continue;
        remaining_parts -= 1;
        try isel.emit(if (remaining_parts > 0) .movk(
            dst_reg,
            parts[part_index],
            .{ .lsl = @fromBackingInt(@intCast(part_index)) },
        ) else switch (fill_part) {
            else => unreachable,
            min_part => .movz(
                dst_reg,
                parts[part_index],
                .{ .lsl = @fromBackingInt(@intCast(part_index)) },
            ),
            max_part => .movn(
                dst_reg,
                ~parts[part_index],
                .{ .lsl = @fromBackingInt(@intCast(part_index)) },
            ),
        });
    }
    assert(remaining_parts == 0);
}

/// The declaration whose address an asm operand is, or null when it is something else.
fn asmSymbolNav(isel: *Select, operand: Air.Inst.Ref) ?InternPool.Nav.Index {
    const ip = &isel.pt.zcu.intern_pool;
    return switch (ip.indexToKey(operand.toInternedAllowNone() orelse return null)) {
        inline .@"extern", .func => |func| func.owner_nav,
        .ptr => |ptr| switch (ptr.base_addr) {
            .nav => |nav| if (ptr.byte_offset == 0) nav else null,
            else => null,
        },
        else => null,
    };
}

/// The number of the output whose register an asm input shares (`"0"`), or null for other constraints.
fn tiedOutput(constraint: []const u8) ?usize {
    if (constraint.len == 0) return null;
    for (constraint) |char| if (!std.ascii.isDigit(char)) return null;
    return std.fmt.parseInt(usize, constraint, 10) catch std.math.maxInt(usize);
}

/// elem_ptr = base +- elem_size * index
/// elem_ptr, base, and index may alias
/// How the elements of a vector type lie in memory: as whole bytes like an array, or as packed fields of
/// 1, 2 or 4 bits (`bool` vectors). Fails for other element layouts (packed elements of 3, 5, 6, 7 or
/// more than 8 bits that are not whole bytes, such as `u12`).
/// Marks an asm output register as written by the asm: a value that lives in it across the asm is
/// moved out first. Registers already reserved (an output pinned twice) are left as they are.
fn reserveAsmOutput(isel: *Select, output_ra: Register.Alias, reserved: *[32]Register.Alias, reserved_len: *usize) !void {
    const live_vi = isel.live_registers.getPtr(output_ra);
    switch (live_vi.*) {
        _ => {
            if (!try isel.fill(output_ra)) return isel.fail("unable to reserve asm output register", .{});
            assert(live_vi.* == .free);
        },
        .allocating => return,
        .free => {},
    }
    live_vi.* = .allocating;
    if (reserved_len.* == reserved.len) return isel.fail("too many asm outputs", .{});
    reserved[reserved_len.*] = output_ra;
    reserved_len.* += 1;
}

const VectorLayout = union(enum) {
    /// Elements of this many bytes, one after another like in an array.
    bytes: u64,
    /// Bit-packed elements of this many bits (1, for `bool`): element `i` is bits `i * b ..< (i + 1) * b` of the
    /// vector's memory, little endian.
    bits: u6,
};

fn vectorLayout(isel: *Select, air_tag: Air.Inst.Tag, vec_ty: ZigType) !VectorLayout {
    const zcu = isel.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    if (elem_ty.toIntern() != .bool_type) {
        const elem_size = elem_ty.abiSize(zcu);
        if (elem_size > 16) return isel.fail("{t} {f}: vector elements of more than 16 bytes are not supported by this backend", .{ air_tag, isel.fmtType(vec_ty) });
        return .{ .bytes = elem_size };
    }
    if (vec_ty.abiSize(zcu) > 4097) return isel.fail("{t} {f}: bit-packed vectors of more than 4097 bytes are not supported by this backend", .{ air_tag, isel.fmtType(vec_ty) });
    return .{ .bits = 1 };
}

/// Emits (backwards, like everything in `Select`) the address of the 1 or 2 bytes that hold element
/// `index` of a bit-packed vector at `base_ra` of `vec_size` bytes, and the element's bit position in
/// them. An element of at most 7 bits spans at most two bytes; the pair is moved down one byte at the
/// vector's last byte so it never reads past the vector (the shift grows by 8 instead).
///
///     temp = bits; byte = index * temp; shift = byte & 7; byte >>= 3
///     temp = byte > size - 2; byte -= temp; shift += temp << 3      (size >= 2 only)
///     byte = base + byte
fn vecBitAddress(
    isel: *Select,
    byte_ra: Register.Alias,
    shift_ra: Register.Alias,
    temp_ra: Register.Alias,
    base_ra: Register.Alias,
    elem_bits: u6,
    vec_size: u64,
    index_ref: Air.Inst.Ref,
) !void {
    try isel.emit(.add(byte_ra.x(), base_ra.x(), .{ .register = byte_ra.x() }));
    if (vec_size >= 2) {
        try isel.emit(.add(shift_ra.x(), shift_ra.x(), .{ .shifted_register = .{
            .register = temp_ra.x(),
            .shift = .{ .lsl = 3 },
        } }));
        try isel.emit(.sub(byte_ra.x(), byte_ra.x(), .{ .register = temp_ra.x() }));
        try isel.emit(.csinc(temp_ra.x(), .xzr, .xzr, .ls));
        try isel.emit(.subs(.xzr, byte_ra.x(), .{ .immediate = @intCast(vec_size - 2) }));
    }
    try isel.emit(.ubfm(byte_ra.x(), byte_ra.x(), .{ .N = .doubleword, .immr = 3, .imms = 63 }));
    try isel.emit(.ubfm(shift_ra.x(), byte_ra.x(), .{ .N = .doubleword, .immr = 0, .imms = 2 }));
    const index_vi = try isel.use(index_ref);
    const index_mat = try index_vi.matReg(isel);
    try isel.emit(.madd(byte_ra.x(), index_mat.ra.x(), temp_ra.x(), .xzr));
    try isel.movImmediate(temp_ra.x(), elem_bits);
    try index_mat.finish(isel);
}

/// `res = vec[index]` for any index: the element is read from the vector's memory.
const VecBase = union(enum) {
    /// The vector value.
    value: Air.Inst.Ref,
    /// A pointer to the vector.
    pointer: Air.Inst.Ref,

    /// Emits `ra = &vector`.
    fn address(base: VecBase, isel: *Select, ra: Register.Alias) !void {
        switch (base) {
            .value => |vec_ref| {
                const vec_vi = try isel.use(vec_ref);
                try vec_vi.address(isel, 0, ra);
            },
            .pointer => |ptr_ref| {
                const ptr_vi = try isel.use(ptr_ref);
                const ptr_mat = try ptr_vi.matReg(isel);
                try isel.emit(.orr(ra.x(), .xzr, .{ .register = ptr_mat.ra.x() }));
                try ptr_mat.finish(isel);
            },
        }
    }
};

fn vecElemVal(isel: *Select, air_tag: Air.Inst.Tag, res_vi: Value.Index, vec_ty: ZigType, base: VecBase, index_ref: Air.Inst.Ref) !?void {
    const zcu = isel.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    switch (try isel.vectorLayout(air_tag, vec_ty)) {
        .bytes => |elem_size| {
            const ptr_ra = try isel.allocIntReg();
            defer isel.freeReg(ptr_ra);
            if (!try res_vi.load(isel, elem_ty, ptr_ra, .{})) return null;
            const index_vi = try isel.use(index_ref);
            try isel.elemPtr(ptr_ra, ptr_ra, .add, elem_size, index_vi);
            try base.address(isel, ptr_ra);
        },
        .bits => |elem_bits| {
            const vec_size = vec_ty.abiSize(zcu);
            const res_ra = try res_vi.defReg(isel) orelse return null;
            const res_lock = isel.lockReg(res_ra);
            defer res_lock.unlock(isel);
            const byte_ra = try isel.allocIntReg();
            defer isel.freeReg(byte_ra);
            const shift_ra = try isel.allocIntReg();
            defer isel.freeReg(shift_ra);
            const temp_ra = try isel.allocIntReg();
            defer isel.freeReg(temp_ra);
            const base_ra = try isel.allocIntReg();
            defer isel.freeReg(base_ra);
            const signed = elem_ty.isAbiInt(zcu) and elem_ty.intInfo(zcu).signedness == .signed;
            // res = (bytes >> shift), extended from `elem_bits` bits
            try isel.emit(if (signed)
                .sbfm(res_ra.w(), res_ra.w(), .{ .N = .word, .immr = 0, .imms = elem_bits - 1 })
            else
                .ubfm(res_ra.w(), res_ra.w(), .{ .N = .word, .immr = 0, .imms = elem_bits - 1 }));
            try isel.emit(.lsrv(res_ra.w(), res_ra.w(), shift_ra.w()));
            try isel.emit(if (vec_size >= 2)
                .ldrh(res_ra.w(), .{ .base = byte_ra.x() })
            else
                .ldrb(res_ra.w(), .{ .base = byte_ra.x() }));
            try isel.vecBitAddress(byte_ra, shift_ra, temp_ra, base_ra, elem_bits, vec_size, index_ref);
            try base.address(isel, base_ra);
        },
    }
}

/// `vec_ptr.*[index] = value` for any index.
fn vecStoreElem(isel: *Select, vec_ty: ZigType, vec_ptr_ref: Air.Inst.Ref, index_ref: Air.Inst.Ref, value_ref: Air.Inst.Ref) !void {
    const zcu = isel.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    switch (try isel.vectorLayout(.legalize_vec_store_elem, vec_ty)) {
        .bytes => |elem_size| {
            const ptr_ra = try isel.allocIntReg();
            defer isel.freeReg(ptr_ra);
            const value_vi = try isel.use(value_ref);
            try value_vi.store(isel, elem_ty, ptr_ra, .{});
            const vec_ptr_vi = try isel.use(vec_ptr_ref);
            const vec_ptr_mat = try vec_ptr_vi.matReg(isel);
            const index_vi = try isel.use(index_ref);
            try isel.elemPtr(ptr_ra, vec_ptr_mat.ra, .add, elem_size, index_vi);
            try vec_ptr_mat.finish(isel);
        },
        .bits => |elem_bits| {
            const vec_size = vec_ty.abiSize(zcu);
            const byte_ra = try isel.allocIntReg();
            defer isel.freeReg(byte_ra);
            const shift_ra = try isel.allocIntReg();
            defer isel.freeReg(shift_ra);
            const old_ra = try isel.allocIntReg();
            defer isel.freeReg(old_ra);
            const temp_ra = try isel.allocIntReg();
            defer isel.freeReg(temp_ra);
            // old = bytes; old &= ~(mask << shift); old |= (value & mask) << shift; bytes = old
            try isel.emit(if (vec_size >= 2)
                .strh(old_ra.w(), .{ .base = byte_ra.x() })
            else
                .strb(old_ra.w(), .{ .base = byte_ra.x() }));
            try isel.emit(.orr(old_ra.w(), old_ra.w(), .{ .register = temp_ra.w() }));
            try isel.emit(.lslv(temp_ra.w(), temp_ra.w(), shift_ra.w()));
            const value_vi = try isel.use(value_ref);
            const value_mat = try value_vi.matReg(isel);
            try isel.emit(.ubfm(temp_ra.w(), value_mat.ra.w(), .{ .N = .word, .immr = 0, .imms = elem_bits - 1 }));
            try value_mat.finish(isel);
            try isel.emit(.bic(old_ra.w(), old_ra.w(), .{ .register = temp_ra.w() }));
            try isel.emit(.lslv(temp_ra.w(), temp_ra.w(), shift_ra.w()));
            try isel.movImmediate(temp_ra.w(), (@as(u32, 1) << @intCast(elem_bits)) - 1);
            try isel.emit(if (vec_size >= 2)
                .ldrh(old_ra.w(), .{ .base = byte_ra.x() })
            else
                .ldrb(old_ra.w(), .{ .base = byte_ra.x() }));
            const vec_ptr_vi = try isel.use(vec_ptr_ref);
            const vec_ptr_mat = try vec_ptr_vi.matReg(isel);
            try isel.vecBitAddress(byte_ra, shift_ra, temp_ra, vec_ptr_mat.ra, elem_bits, vec_size, index_ref);
            try vec_ptr_mat.finish(isel);
        },
    }
}

/// A vector built from its elements (`@splat` and vector literals), in its memory.
fn vecAggregateInit(isel: *Select, res_vi: Value.Index, vec_ty: ZigType, elems: []const Air.Inst.Ref) !void {
    const zcu = isel.pt.zcu;
    const elem_ty = vec_ty.childType(zcu);
    const vec_layout = try isel.vectorLayout(.aggregate_init, vec_ty);
    try res_vi.defAddr(isel, vec_ty, .{}) orelse return;
    const ptr_ra = try isel.allocIntReg();
    defer isel.freeReg(ptr_ra);
    switch (vec_layout) {
        .bytes => |elem_size| for (elems, 0..) |elem, elem_index| {
            const elem_vi = try isel.use(elem);
            try elem_vi.store(isel, elem_ty, ptr_ra, .{ .offset = elem_size * elem_index });
        },
        .bits => |elem_bits| {
            // Each 64-bit word of the vector is gathered in a register from the elements that overlap
            // it (an element may straddle two words) and stored at once.
            const acc_ra = try isel.allocIntReg();
            defer isel.freeReg(acc_ra);
            const temp_ra = try isel.allocIntReg();
            defer isel.freeReg(temp_ra);
            const vec_size = vec_ty.abiSize(zcu);
            const total_bits = elems.len * elem_bits;
            var word_start: usize = 0;
            while (word_start < total_bits) : (word_start += 64) {
                const byte_offset = word_start / 8;
                const store_size = @min(8, vec_size - byte_offset);
                try isel.storeReg(acc_ra, store_size, ptr_ra, @intCast(byte_offset));
                const first = word_start / elem_bits;
                const last = @min(elems.len, (word_start + 64 + elem_bits - 1) / elem_bits);
                var elem_index = last;
                while (elem_index > first) {
                    elem_index -= 1;
                    const elem_start = elem_index * elem_bits;
                    try isel.emit(.orr(acc_ra.x(), acc_ra.x(), .{ .shifted_register = .{
                        .register = temp_ra.x(),
                        .shift = if (elem_start >= word_start)
                            .{ .lsl = @intCast(elem_start - word_start) }
                        else
                            .{ .lsr = @intCast(word_start - elem_start) },
                    } }));
                    const elem_vi = try isel.use(elems[elem_index]);
                    const elem_mat = try elem_vi.matReg(isel);
                    try isel.emit(.ubfm(temp_ra.x(), elem_mat.ra.x(), .{ .N = .doubleword, .immr = 0, .imms = elem_bits - 1 }));
                    try elem_mat.finish(isel);
                }
                try isel.movImmediate(acc_ra.x(), 0);
            }
        },
    }
    try res_vi.address(isel, 0, ptr_ra);
}

/// `@bitCast` to or from a vector. The bytes are the same: values of the same register shape move,
/// others go through memory.
fn vecBitCast(isel: *Select, air_tag: Air.Inst.Tag, dst_vi: Value.Index, dst_ty: ZigType, src_ref: Air.Inst.Ref, src_ty: ZigType) !void {
    const zcu = isel.pt.zcu;
    const size = dst_ty.abiSize(zcu);
    // Both sides have the same bits (`@Vector(4, bool)` and `u4`); the bits above them are padding, which an
    // integer result clears below.
    if (src_ty.abiSize(zcu) != size)
        return isel.fail("{t} {f} {f}: bit casts between different sizes are not supported by this backend", .{ air_tag, isel.fmtType(dst_ty), isel.fmtType(src_ty) });
    const dst_simd = size <= 16 and CallAbiIterator.fitsVectorRegister(zcu, dst_ty);
    const src_simd = size <= 16 and CallAbiIterator.fitsVectorRegister(zcu, src_ty);
    if (size <= 8 and !dst_simd and !src_simd) {
        // One general register on both sides.
        if (dst_ty.isAbiInt(zcu) and dst_ty.intInfo(zcu).bits < 64) {
            const dst_bits: u6 = @intCast(dst_ty.intInfo(zcu).bits);
            const dst_ra = try dst_vi.defReg(isel) orelse return;
            const src_vi = try isel.use(src_ref);
            const src_mat = try src_vi.matReg(isel);
            try isel.emit(switch (dst_ty.intInfo(zcu).signedness) {
                .signed => .sbfm(dst_ra.x(), src_mat.ra.x(), .{ .N = .doubleword, .immr = 0, .imms = dst_bits - 1 }),
                .unsigned => .ubfm(dst_ra.x(), src_mat.ra.x(), .{ .N = .doubleword, .immr = 0, .imms = dst_bits - 1 }),
            });
            try src_mat.finish(isel);
            return;
        }
        return dst_vi.move(isel, src_ref);
    }
    if (size == 16 and dst_simd and src_simd) return dst_vi.move(isel, src_ref);
    if (size == 8 and dst_simd and src_simd) return dst_vi.move(isel, src_ref);
    if (size <= 16) {
        try dst_vi.defAddr(isel, dst_ty, .{}) orelse return;
        const ptr_ra = try isel.allocIntReg();
        defer isel.freeReg(ptr_ra);
        const src_vi = try isel.use(src_ref);
        try src_vi.store(isel, src_ty, ptr_ra, .{});
        try dst_vi.address(isel, 0, ptr_ra);
        return;
    }
    try isel.beginElemMemcpy(dst_vi, dst_ty, size) orelse return;
    const src_vi = try isel.use(src_ref);
    try call.paramAddress(isel, src_vi, .r1);
    try isel.finishElemMemcpy(dst_vi);
}

fn elemPtr(
    isel: *Select,
    elem_ptr_ra: Register.Alias,
    base_ra: Register.Alias,
    op: codegen.aarch64.encoding.Instruction.AddSubtractOp,
    elem_size: u64,
    index_vi: Value.Index,
) !void {
    const index_mat = try index_vi.matReg(isel);
    switch (@popCount(elem_size)) {
        0 => unreachable,
        1 => try isel.emit(switch (op) {
            .add => switch (base_ra) {
                else => .add(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                    .register = index_mat.ra.x(),
                    .shift = .{ .lsl = @intCast(@ctz(elem_size)) },
                } }),
                .zr => switch (@ctz(elem_size)) {
                    0 => .orr(elem_ptr_ra.x(), .xzr, .{ .register = index_mat.ra.x() }),
                    else => |shift| .ubfm(elem_ptr_ra.x(), index_mat.ra.x(), .{
                        .N = .doubleword,
                        .immr = @intCast(64 - shift),
                        .imms = @intCast(63 - shift),
                    }),
                },
            },
            .sub => .sub(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                .register = index_mat.ra.x(),
                .shift = .{ .lsl = @intCast(@ctz(elem_size)) },
            } }),
        }),
        2 => {
            const shift: u6 = @intCast(@ctz(elem_size));
            const temp_ra, const free_temp_ra = temp_ra: switch (op) {
                .add => switch (base_ra) {
                    else => {
                        const temp_ra = try isel.allocIntReg();
                        errdefer isel.freeReg(temp_ra);
                        try isel.emit(.add(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                            .register = temp_ra.x(),
                            .shift = .{ .lsl = shift },
                        } }));
                        break :temp_ra .{ temp_ra, true };
                    },
                    .zr => {
                        if (shift > 0) try isel.emit(.ubfm(elem_ptr_ra.x(), elem_ptr_ra.x(), .{
                            .N = .doubleword,
                            .immr = -%shift,
                            .imms = ~shift,
                        }));
                        break :temp_ra .{ elem_ptr_ra, false };
                    },
                },
                .sub => {
                    const temp_ra = try isel.allocIntReg();
                    errdefer isel.freeReg(temp_ra);
                    try isel.emit(.sub(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                        .register = temp_ra.x(),
                        .shift = .{ .lsl = shift },
                    } }));
                    break :temp_ra .{ temp_ra, true };
                },
            };
            defer if (free_temp_ra) isel.freeReg(temp_ra);
            try isel.emit(.add(temp_ra.x(), index_mat.ra.x(), .{ .shifted_register = .{
                .register = index_mat.ra.x(),
                .shift = .{ .lsl = @intCast(63 - @clz(elem_size) - shift) },
            } }));
        },
        else => {
            const elem_size_lsb1 = (elem_size - 1) | elem_size;
            if ((elem_size_lsb1 +% 1) & elem_size_lsb1 == 0) {
                const shift: u6 = @intCast(@ctz(elem_size));
                const temp_ra, const free_temp_ra = temp_ra: switch (op) {
                    .add => {
                        const temp_ra = try isel.allocIntReg();
                        errdefer isel.freeReg(temp_ra);
                        try isel.emit(.sub(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                            .register = temp_ra.x(),
                            .shift = .{ .lsl = shift },
                        } }));
                        break :temp_ra .{ temp_ra, true };
                    },
                    .sub => switch (base_ra) {
                        else => {
                            const temp_ra = try isel.allocIntReg();
                            errdefer isel.freeReg(temp_ra);
                            try isel.emit(.add(elem_ptr_ra.x(), base_ra.x(), .{ .shifted_register = .{
                                .register = temp_ra.x(),
                                .shift = .{ .lsl = shift },
                            } }));
                            break :temp_ra .{ temp_ra, true };
                        },
                        .zr => {
                            if (shift > 0) try isel.emit(.ubfm(elem_ptr_ra.x(), elem_ptr_ra.x(), .{
                                .N = .doubleword,
                                .immr = -%shift,
                                .imms = ~shift,
                            }));
                            break :temp_ra .{ elem_ptr_ra, false };
                        },
                    },
                };
                // `allocIntReg` may hand out `elem_ptr_ra` itself (its definition just released it): the
                // flag, not a comparison with `elem_ptr_ra`, says whether the temporary is ours to free.
                defer if (free_temp_ra) isel.freeReg(temp_ra);
                try isel.emit(.sub(temp_ra.x(), index_mat.ra.x(), .{ .shifted_register = .{
                    .register = index_mat.ra.x(),
                    .shift = .{ .lsl = @intCast(64 - @clz(elem_size) - shift) },
                } }));
            } else {
                // General multiply: elem_ptr = index * elem_size (+/-) base.
                // `elem_size` must live in its own register: `elem_ptr_ra` can
                // alias `index_mat.ra` (the register allocator may pick the same
                // register for the result and the index), and instructions are
                // emitted in reverse — so materializing `elem_size` into
                // `elem_ptr_ra` before the multiply would clobber the index when
                // they alias, yielding `index*index` instead of `index*elem_size`.
                // Use a dedicated temp for the size operand to keep the multiply
                // operands independent of the destination.
                const size_ra = try isel.allocIntReg();
                defer isel.freeReg(size_ra);
                try isel.emit(switch (op) {
                    .add => .madd(elem_ptr_ra.x(), index_mat.ra.x(), size_ra.x(), base_ra.x()),
                    .sub => .msub(elem_ptr_ra.x(), index_mat.ra.x(), size_ra.x(), base_ra.x()),
                });
                try isel.movImmediate(size_ra.x(), elem_size);
            }
        },
    }
    try index_mat.finish(isel);
}

fn clzLimb(
    isel: *Select,
    res_ra: Register.Alias,
    src_int_info: std.lang.Type.Int,
    src_ra: Register.Alias,
) !void {
    switch (src_int_info.bits) {
        else => unreachable,
        1...31 => |bits| {
            try isel.emit(.sub(res_ra.w(), res_ra.w(), .{
                .immediate = @intCast(32 - bits),
            }));
            switch (src_int_info.signedness) {
                .signed => {
                    try isel.emit(.clz(res_ra.w(), res_ra.w()));
                    try isel.emit(.ubfm(res_ra.w(), src_ra.w(), .{
                        .N = .word,
                        .immr = 0,
                        .imms = @intCast(bits - 1),
                    }));
                },
                .unsigned => try isel.emit(.clz(res_ra.w(), src_ra.w())),
            }
        },
        32 => try isel.emit(.clz(res_ra.w(), src_ra.w())),
        33...63 => |bits| {
            try isel.emit(.sub(res_ra.w(), res_ra.w(), .{
                .immediate = @intCast(64 - bits),
            }));
            switch (src_int_info.signedness) {
                .signed => {
                    try isel.emit(.clz(res_ra.x(), res_ra.x()));
                    try isel.emit(.ubfm(res_ra.x(), src_ra.x(), .{
                        .N = .doubleword,
                        .immr = 0,
                        .imms = @intCast(bits - 1),
                    }));
                },
                .unsigned => try isel.emit(.clz(res_ra.x(), src_ra.x())),
            }
        },
        64 => try isel.emit(.clz(res_ra.x(), src_ra.x())),
    }
}

fn ctzLimb(
    isel: *Select,
    res_ra: Register.Alias,
    src_int_info: std.lang.Type.Int,
    src_ra: Register.Alias,
) !void {
    switch (src_int_info.bits) {
        else => unreachable,
        1...31 => |bits| {
            try isel.emit(.clz(res_ra.w(), res_ra.w()));
            try isel.emit(.rbit(res_ra.w(), res_ra.w()));
            try isel.emit(.orr(res_ra.w(), src_ra.w(), .{ .immediate = .{
                .N = .word,
                .immr = @intCast(32 - bits),
                .imms = @intCast(32 - bits - 1),
            } }));
        },
        32 => {
            try isel.emit(.clz(res_ra.w(), res_ra.w()));
            try isel.emit(.rbit(res_ra.w(), src_ra.w()));
        },
        33...63 => |bits| {
            try isel.emit(.clz(res_ra.x(), res_ra.x()));
            try isel.emit(.rbit(res_ra.x(), res_ra.x()));
            try isel.emit(.orr(res_ra.x(), src_ra.x(), .{ .immediate = .{
                .N = .doubleword,
                .immr = @intCast(64 - bits),
                .imms = @intCast(64 - bits - 1),
            } }));
        },
        64 => {
            try isel.emit(.clz(res_ra.x(), res_ra.x()));
            try isel.emit(.rbit(res_ra.x(), src_ra.x()));
        },
    }
}

fn cmp(
    isel: *Select,
    res_ra: Register.Alias,
    ty: ZigType,
    orig_lhs_vi: Value.Index,
    op: std.math.CompareOperator,
    orig_rhs_vi: Value.Index,
) !struct { cset_label: usize } {
    var lhs_vi = orig_lhs_vi;
    var rhs_vi = orig_rhs_vi;
    if (!ty.isRuntimeFloat()) {
        const int_info: std.lang.Type.Int = if (ty.toIntern() == .bool_type)
            .{ .signedness = .unsigned, .bits = 1 }
        else if (ty.isAbiInt(isel.pt.zcu))
            ty.intInfo(isel.pt.zcu)
        else if (ty.isPtrAtRuntime(isel.pt.zcu))
            .{ .signedness = .unsigned, .bits = 64 }
        else if (ty.optionalReprIsPayload(isel.pt.zcu) and ty.abiSize(isel.pt.zcu) <= 8)
            // An optional error: null is 0.
            .{ .signedness = .unsigned, .bits = @intCast(8 * ty.abiSize(isel.pt.zcu)) }
        else
            return isel.fail("bad cmp_{t} {f}", .{ op, isel.fmtType(ty) });
        if (int_info.bits > 256) return isel.fail("too big cmp_{t} {f}", .{ op, isel.fmtType(ty) });
        try isel.emit(.csinc(res_ra.w(), .wzr, .wzr, .invert(cond: switch (op) {
            .lt => switch (int_info.signedness) {
                .signed => .lt,
                .unsigned => .lo,
            },
            .lte => switch (int_info.bits) {
                else => unreachable,
                1...64 => switch (int_info.signedness) {
                    .signed => .le,
                    .unsigned => .ls,
                },
                65...128 => {
                    std.mem.swap(Value.Index, &lhs_vi, &rhs_vi);
                    continue :cond .gte;
                },
            },
            .eq => .eq,
            .gte => switch (int_info.signedness) {
                .signed => .ge,
                .unsigned => .hs,
            },
            .gt => switch (int_info.bits) {
                else => unreachable,
                1...64 => switch (int_info.signedness) {
                    .signed => .gt,
                    .unsigned => .hi,
                },
                65...128 => {
                    std.mem.swap(Value.Index, &lhs_vi, &rhs_vi);
                    continue :cond .lt;
                },
            },
            .neq => .ne,
        })));
        // A comparison of optionals jumps over the rest: what must come back from memory does so above it.
        if (lhs_vi.size(isel) <= 8) try isel.freeRegs(2, 0);
        const cset_label = isel.instructions.items.len;

        var part_offset = lhs_vi.size(isel);
        while (part_offset > 0) {
            const part_size = @min(part_offset, 8);
            part_offset -= part_size;
            var lhs_part_it = lhs_vi.field(ty, part_offset, part_size);
            const lhs_part_vi = try lhs_part_it.only(isel);
            const lhs_part_mat = try lhs_part_vi.?.matReg(isel);
            var rhs_part_it = rhs_vi.field(ty, part_offset, part_size);
            const rhs_part_vi = try rhs_part_it.only(isel);
            const rhs_part_mat = try rhs_part_vi.?.matReg(isel);
            try isel.emit(switch (part_size) {
                else => unreachable,
                1...4 => switch (part_offset) {
                    0 => .subs(.wzr, lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                    else => switch (op) {
                        .lt, .lte, .gte, .gt => .sbcs(
                            .wzr,
                            lhs_part_mat.ra.w(),
                            rhs_part_mat.ra.w(),
                        ),
                        .eq, .neq => .ccmp(
                            lhs_part_mat.ra.w(),
                            .{ .register = rhs_part_mat.ra.w() },
                            .{ .n = false, .z = false, .c = false, .v = false },
                            .eq,
                        ),
                    },
                },
                5...8 => switch (part_offset) {
                    0 => .subs(.xzr, lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                    else => switch (op) {
                        .lt, .lte, .gte, .gt => .sbcs(
                            .xzr,
                            lhs_part_mat.ra.x(),
                            rhs_part_mat.ra.x(),
                        ),
                        .eq, .neq => .ccmp(
                            lhs_part_mat.ra.x(),
                            .{ .register = rhs_part_mat.ra.x() },
                            .{ .n = false, .z = false, .c = false, .v = false },
                            .eq,
                        ),
                    },
                },
            });
            try rhs_part_mat.finish(isel);
            try lhs_part_mat.finish(isel);
        }
        return .{ .cset_label = cset_label };
    }
    switch (ty.floatBits(isel.target)) {
        else => unreachable,
        16, 32, 64 => |bits| {
            const need_fcvt = switch (bits) {
                else => unreachable,
                16 => !isel.target.cpu.has(.aarch64, .fullfp16),
                32, 64 => false,
            };
            try isel.emit(.csinc(res_ra.w(), .wzr, .wzr, .invert(switch (op) {
                .lt => .lo,
                .lte => .ls,
                .eq => .eq,
                .gte => .ge,
                .gt => .gt,
                .neq => .ne,
            })));
            try isel.freeRegs(0, if (need_fcvt) 4 else 2);
            const cset_label = isel.instructions.items.len;

            const lhs_mat = try lhs_vi.matReg(isel);
            const rhs_mat = try rhs_vi.matReg(isel);
            const lhs_ra = if (need_fcvt) try isel.allocVecReg() else lhs_mat.ra;
            defer if (need_fcvt) isel.freeReg(lhs_ra);
            const rhs_ra = if (need_fcvt) try isel.allocVecReg() else rhs_mat.ra;
            defer if (need_fcvt) isel.freeReg(rhs_ra);
            try isel.emit(bits: switch (bits) {
                else => unreachable,
                16 => if (need_fcvt)
                    continue :bits 32
                else
                    .fcmp(lhs_ra.h(), .{ .register = rhs_ra.h() }),
                32 => .fcmp(lhs_ra.s(), .{ .register = rhs_ra.s() }),
                64 => .fcmp(lhs_ra.d(), .{ .register = rhs_ra.d() }),
            });
            if (need_fcvt) {
                try isel.emit(.fcvt(rhs_ra.s(), rhs_mat.ra.h()));
                try isel.emit(.fcvt(lhs_ra.s(), lhs_mat.ra.h()));
            }
            try rhs_mat.finish(isel);
            try lhs_mat.finish(isel);
            return .{ .cset_label = cset_label };
        },
        80, 128 => |bits| {
            try call.prepareReturn(isel);
            {
                // What leaves w0 must not go where the result comes afterwards.
                const res_lock = isel.lockRegIfFree(res_ra);
                defer res_lock.unlock(isel);
                try call.returnFill(isel, .r0);
            }
            try isel.emit(.csinc(res_ra.w(), .wzr, .wzr, .invert(cond: switch (op) {
                .lt => .lt,
                .lte => .le,
                .eq => .eq,
                .gte => {
                    std.mem.swap(Value.Index, &lhs_vi, &rhs_vi);
                    continue :cond .lte;
                },
                .gt => {
                    std.mem.swap(Value.Index, &lhs_vi, &rhs_vi);
                    continue :cond .lt;
                },
                .neq => .ne,
            })));
            const cset_label = isel.instructions.items.len;
            try isel.emit(.subs(.wzr, .w0, .{ .immediate = 0 }));
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            try isel.global_relocs.append(isel.pt.zcu.gpa, .{
                .name = switch (bits) {
                    else => unreachable,
                    16 => "__cmphf2",
                    32 => "__cmpsf2",
                    64 => "__cmpdf2",
                    80 => "__cmpxf2",
                    128 => "__cmptf2",
                },
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.softFloatParams(isel, bits, 2, .r0);
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            switch (bits) {
                else => unreachable,
                16, 32, 64, 128 => {
                    try call.paramLiveOut(isel, rhs_vi, .v1);
                    try call.paramLiveOut(isel, lhs_vi, .v0);
                },
                80 => {
                    var rhs_hi16_it = rhs_vi.field(ty, 8, 8);
                    const rhs_hi16_vi = try rhs_hi16_it.only(isel);
                    try call.paramLiveOut(isel, rhs_hi16_vi.?, .r3);
                    var rhs_lo64_it = rhs_vi.field(ty, 0, 8);
                    const rhs_lo64_vi = try rhs_lo64_it.only(isel);
                    try call.paramLiveOut(isel, rhs_lo64_vi.?, .r2);
                    var lhs_hi16_it = lhs_vi.field(ty, 8, 8);
                    const lhs_hi16_vi = try lhs_hi16_it.only(isel);
                    try call.paramLiveOut(isel, lhs_hi16_vi.?, .r1);
                    var lhs_lo64_it = lhs_vi.field(ty, 0, 8);
                    const lhs_lo64_vi = try lhs_lo64_it.only(isel);
                    try call.paramLiveOut(isel, lhs_lo64_vi.?, .r0);
                },
            }
            try call.finishParams(isel);
            return .{ .cset_label = cset_label };
        },
    }
}

/// Emit `ptr_ra = base_ra + offset`. `ptr_ra` may be `base_ra`. Instructions are emitted last to first,
/// so the add of the high part is emitted first and runs last.
fn addressFrom(isel: *Select, ptr_ra: Register.Alias, base_ra: Register.Alias, offset: i65) !void {
    try isel.addOffset(if (offset >= 0) .add else .sub, ptr_ra, base_ra, @intCast(@abs(offset)));
}

/// `dst = base + offset` (`sub`: `base - offset`) for a constant offset. An offset below 16 MiB
/// takes one or two immediate adds (`#lo12` and `#hi12, lsl #12`); a larger one (a field deep
/// in a large struct, an element of a large array) is materialized in a register first, `dst`
/// itself when it is not the base. `base` may be `sp`.
/// Darwin finds a thread-local variable with a function: its address is in the descriptor of the
/// variable, which it takes and answers in x0. It keeps the other registers, except for these.
fn threadLocalDescriptor(isel: *Select, nav: InternPool.Nav.Index, ptr_ra: Register.Alias) !void {
    const gpa = isel.pt.zcu.gpa;
    const saved = [_]Register{ .x0, .lr, .x9, .x15, .x16, .x17 };
    const area: comptime_int = 8 * @as(comptime_int, saved.len);
    // Emitted backward.
    try isel.emit(.ldp(saved[0], saved[1], .{ .post_index = .{ .base = .sp, .index = area } }));
    try isel.emit(.ldp(saved[2], saved[3], .{ .signed_offset = .{ .base = .sp, .offset = 16 } }));
    try isel.emit(.ldp(saved[4], saved[5], .{ .signed_offset = .{ .base = .sp, .offset = 32 } }));
    for (saved, 0..) |reg, index| {
        if (reg.alias != ptr_ra) continue;
        try isel.emit(.str(.x0, .{ .unsigned_offset = .{ .base = .sp, .offset = @intCast(8 * index) } }));
        break;
    } else try isel.emit(.orr(ptr_ra.x(), .xzr, .{ .register = .x0 }));
    try isel.emit(.blr(.x16));
    try isel.emit(.ldr(.x16, .{ .base = .x0 }));
    try isel.nav_relocs.append(gpa, .{
        .nav = nav,
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.ldr(.x0, .{ .unsigned_offset = .{ .base = .x0, .offset = 0 } }));
    try isel.nav_relocs.append(gpa, .{
        .nav = nav,
        .reloc = .{ .label = @intCast(isel.instructions.items.len) },
    });
    try isel.emit(.adrp(.x0, 0));
    try isel.emit(.stp(saved[4], saved[5], .{ .signed_offset = .{ .base = .sp, .offset = 32 } }));
    try isel.emit(.stp(saved[2], saved[3], .{ .signed_offset = .{ .base = .sp, .offset = 16 } }));
    try isel.emit(.stp(saved[0], saved[1], .{ .pre_index = .{ .base = .sp, .index = -area } }));
}

fn addOffset(isel: *Select, op: enum { add, sub }, dst_ra: Register.Alias, base_ra: Register.Alias, offset: u64) !void {
    if (std.math.cast(u24, offset)) |small| {
        const lo12: u12 = @truncate(small >> 0);
        const hi12: u12 = @intCast(small >> 12);
        const hi_base: Register = if (lo12 > 0) dst_ra.x() else base_ra.x();
        if (hi12 > 0) try isel.emit(switch (op) {
            .add => .add(dst_ra.x(), hi_base, .{ .shifted_immediate = .{ .immediate = hi12, .lsl = .@"12" } }),
            .sub => .sub(dst_ra.x(), hi_base, .{ .shifted_immediate = .{ .immediate = hi12, .lsl = .@"12" } }),
        });
        if (lo12 > 0 or hi12 == 0) try isel.emit(switch (op) {
            .add => .add(dst_ra.x(), base_ra.x(), .{ .immediate = lo12 }),
            .sub => .sub(dst_ra.x(), base_ra.x(), .{ .immediate = lo12 }),
        });
        return;
    }
    // Emission is prepend-order: the instruction emitted last runs first. A shifted-register add
    // cannot name sp, so an sp base is copied into dst first (`add dst, sp, #0`).
    const own_temp = dst_ra == base_ra or base_ra == .sp;
    const temp_ra = if (own_temp) try isel.allocIntReg() else dst_ra;
    defer if (own_temp) isel.freeReg(temp_ra);
    const sum_base: Register = if (base_ra == .sp) dst_ra.x() else base_ra.x();
    try isel.emit(switch (op) {
        .add => .add(dst_ra.x(), sum_base, .{ .register = temp_ra.x() }),
        .sub => .sub(dst_ra.x(), sum_base, .{ .register = temp_ra.x() }),
    });
    try isel.movImmediate(temp_ra.x(), offset);
    if (base_ra == .sp) try isel.emit(.add(dst_ra.x(), .sp, .{ .immediate = 0 }));
}

fn loadReg(
    isel: *Select,
    ra: Register.Alias,
    size: u64,
    signedness: std.lang.Signedness,
    base_ra: Register.Alias,
    offset: i65,
) !void {
    switch (size) {
        0 => unreachable,
        1 => {
            if (std.math.cast(u12, offset)) |unsigned_offset| return isel.emit(if (ra.isVector()) .ldr(
                ra.b(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ) else switch (signedness) {
                .signed => .ldrsb(ra.w(), .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } }),
                .unsigned => .ldrb(ra.w(), .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } }),
            });
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(if (ra.isVector())
                .ldur(ra.b(), base_ra.x(), signed_offset)
            else switch (signedness) {
                .signed => .ldursb(ra.w(), base_ra.x(), signed_offset),
                .unsigned => .ldurb(ra.w(), base_ra.x(), signed_offset),
            });
        },
        2 => {
            if (std.math.cast(u13, offset)) |unsigned_offset| if (unsigned_offset % 2 == 0)
                return isel.emit(if (ra.isVector()) .ldr(
                    ra.h(),
                    .{ .unsigned_offset = .{
                        .base = base_ra.x(),
                        .offset = unsigned_offset,
                    } },
                ) else switch (signedness) {
                    .signed => .ldrsh(
                        ra.w(),
                        .{ .unsigned_offset = .{
                            .base = base_ra.x(),
                            .offset = unsigned_offset,
                        } },
                    ),
                    .unsigned => .ldrh(
                        ra.w(),
                        .{ .unsigned_offset = .{
                            .base = base_ra.x(),
                            .offset = unsigned_offset,
                        } },
                    ),
                });
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(if (ra.isVector())
                .ldur(ra.h(), base_ra.x(), signed_offset)
            else switch (signedness) {
                .signed => .ldursh(ra.w(), base_ra.x(), signed_offset),
                .unsigned => .ldurh(ra.w(), base_ra.x(), signed_offset),
            });
        },
        3 => {
            const lo16_ra = try isel.allocIntReg();
            defer isel.freeReg(lo16_ra);
            try isel.emit(.orr(ra.w(), lo16_ra.w(), .{ .shifted_register = .{
                .register = ra.w(),
                .shift = .{ .lsl = 16 },
            } }));
            try isel.loadReg(ra, 1, signedness, base_ra, offset + 2);
            return isel.loadReg(lo16_ra, 2, .unsigned, base_ra, offset);
        },
        4 => {
            if (std.math.cast(u14, offset)) |unsigned_offset| if (unsigned_offset % 4 == 0) return isel.emit(.ldr(
                if (ra.isVector()) ra.s() else ra.w(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.ldur(
                if (ra.isVector()) ra.s() else ra.w(),
                base_ra.x(),
                signed_offset,
            ));
        },
        5, 6 => {
            const lo32_ra = try isel.allocIntReg();
            defer isel.freeReg(lo32_ra);
            try isel.emit(.orr(ra.x(), lo32_ra.x(), .{ .shifted_register = .{
                .register = ra.x(),
                .shift = .{ .lsl = 32 },
            } }));
            try isel.loadReg(ra, size - 4, signedness, base_ra, offset + 4);
            return isel.loadReg(lo32_ra, 4, .unsigned, base_ra, offset);
        },
        7 => {
            const lo32_ra = try isel.allocIntReg();
            defer isel.freeReg(lo32_ra);
            const lo48_ra = try isel.allocIntReg();
            defer isel.freeReg(lo48_ra);
            try isel.emit(.orr(ra.x(), lo48_ra.x(), .{ .shifted_register = .{
                .register = ra.x(),
                .shift = .{ .lsl = 32 + 16 },
            } }));
            try isel.loadReg(ra, 1, signedness, base_ra, offset + 4 + 2);
            try isel.emit(.orr(lo48_ra.x(), lo32_ra.x(), .{ .shifted_register = .{
                .register = lo48_ra.x(),
                .shift = .{ .lsl = 32 },
            } }));
            try isel.loadReg(lo48_ra, 2, .unsigned, base_ra, offset + 4);
            return isel.loadReg(lo32_ra, 4, .unsigned, base_ra, offset);
        },
        8 => {
            if (std.math.cast(u15, offset)) |unsigned_offset| if (unsigned_offset % 8 == 0) return isel.emit(.ldr(
                if (ra.isVector()) ra.d() else ra.x(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.ldur(
                if (ra.isVector()) ra.d() else ra.x(),
                base_ra.x(),
                signed_offset,
            ));
        },
        16 => {
            if (std.math.cast(u16, offset)) |unsigned_offset| if (unsigned_offset % 16 == 0) return isel.emit(.ldr(
                ra.q(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.ldur(ra.q(), base_ra.x(), signed_offset));
        },
        else => return isel.fail("bad load size: {d}", .{size}),
    }
    const ptr_ra = try isel.allocIntReg();
    defer isel.freeReg(ptr_ra);
    try isel.loadReg(ra, size, signedness, ptr_ra, 0);
    if (std.math.cast(u24, offset)) |pos_offset| {
        try isel.addOffset(.add, ptr_ra, base_ra, pos_offset);
    } else if (std.math.cast(u24, -offset)) |neg_offset| {
        try isel.addOffset(.sub, ptr_ra, base_ra, neg_offset);
    } else {
        try isel.emit(.add(ptr_ra.x(), base_ra.x(), .{ .register = ptr_ra.x() }));
        try isel.movImmediate(ptr_ra.x(), @truncate(@as(u65, @bitCast(offset))));
    }
}

fn storeReg(
    isel: *Select,
    ra: Register.Alias,
    size: u64,
    base_ra: Register.Alias,
    offset: i65,
) !void {
    switch (size) {
        0 => unreachable,
        1 => {
            if (std.math.cast(u12, offset)) |unsigned_offset| return isel.emit(if (ra.isVector()) .str(
                ra.b(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ) else .strb(
                ra.w(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(if (ra.isVector())
                .stur(ra.b(), base_ra.x(), signed_offset)
            else
                .sturb(ra.w(), base_ra.x(), signed_offset));
        },
        2 => {
            if (std.math.cast(u13, offset)) |unsigned_offset| if (unsigned_offset % 2 == 0)
                return isel.emit(if (ra.isVector()) .str(
                    ra.h(),
                    .{ .unsigned_offset = .{
                        .base = base_ra.x(),
                        .offset = unsigned_offset,
                    } },
                ) else .strh(
                    ra.w(),
                    .{ .unsigned_offset = .{
                        .base = base_ra.x(),
                        .offset = unsigned_offset,
                    } },
                ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(if (ra.isVector())
                .stur(ra.h(), base_ra.x(), signed_offset)
            else
                .sturh(ra.w(), base_ra.x(), signed_offset));
        },
        3 => {
            const hi8_ra = try isel.allocIntReg();
            defer isel.freeReg(hi8_ra);
            try isel.storeReg(hi8_ra, 1, base_ra, offset + 2);
            try isel.storeReg(ra, 2, base_ra, offset);
            return isel.emit(.ubfm(hi8_ra.w(), ra.w(), .{
                .N = .word,
                .immr = 16,
                .imms = 16 + 8 - 1,
            }));
        },
        4 => {
            if (std.math.cast(u14, offset)) |unsigned_offset| if (unsigned_offset % 4 == 0) return isel.emit(.str(
                if (ra.isVector()) ra.s() else ra.w(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.stur(
                if (ra.isVector()) ra.s() else ra.w(),
                base_ra.x(),
                signed_offset,
            ));
        },
        5 => {
            const hi8_ra = try isel.allocIntReg();
            defer isel.freeReg(hi8_ra);
            try isel.storeReg(hi8_ra, 1, base_ra, offset + 4);
            try isel.storeReg(ra, 4, base_ra, offset);
            return isel.emit(.ubfm(hi8_ra.x(), ra.x(), .{
                .N = .doubleword,
                .immr = 32,
                .imms = 32 + 8 - 1,
            }));
        },
        6 => {
            const hi16_ra = try isel.allocIntReg();
            defer isel.freeReg(hi16_ra);
            try isel.storeReg(hi16_ra, 2, base_ra, offset + 4);
            try isel.storeReg(ra, 4, base_ra, offset);
            return isel.emit(.ubfm(hi16_ra.x(), ra.x(), .{
                .N = .doubleword,
                .immr = 32,
                .imms = 32 + 16 - 1,
            }));
        },
        7 => {
            const hi16_ra = try isel.allocIntReg();
            defer isel.freeReg(hi16_ra);
            const hi8_ra = try isel.allocIntReg();
            defer isel.freeReg(hi8_ra);
            try isel.storeReg(hi8_ra, 1, base_ra, offset + 6);
            try isel.storeReg(hi16_ra, 2, base_ra, offset + 4);
            try isel.storeReg(ra, 4, base_ra, offset);
            try isel.emit(.ubfm(hi8_ra.x(), ra.x(), .{
                .N = .doubleword,
                .immr = 32 + 16,
                .imms = 32 + 16 + 8 - 1,
            }));
            return isel.emit(.ubfm(hi16_ra.x(), ra.x(), .{
                .N = .doubleword,
                .immr = 32,
                .imms = 32 + 16 - 1,
            }));
        },
        8 => {
            if (std.math.cast(u15, offset)) |unsigned_offset| if (unsigned_offset % 8 == 0) return isel.emit(.str(
                if (ra.isVector()) ra.d() else ra.x(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.stur(
                if (ra.isVector()) ra.d() else ra.x(),
                base_ra.x(),
                signed_offset,
            ));
        },
        16 => {
            if (std.math.cast(u16, offset)) |unsigned_offset| if (unsigned_offset % 16 == 0) return isel.emit(.str(
                ra.q(),
                .{ .unsigned_offset = .{
                    .base = base_ra.x(),
                    .offset = unsigned_offset,
                } },
            ));
            if (std.math.cast(i9, offset)) |signed_offset| return isel.emit(.stur(ra.q(), base_ra.x(), signed_offset));
        },
        else => return isel.fail("bad store size: {d}", .{size}),
    }
    const ptr_ra = try isel.allocIntReg();
    defer isel.freeReg(ptr_ra);
    try isel.storeReg(ra, size, ptr_ra, 0);
    if (std.math.cast(u24, offset)) |pos_offset| {
        try isel.addOffset(.add, ptr_ra, base_ra, pos_offset);
    } else if (std.math.cast(u24, -offset)) |neg_offset| {
        try isel.addOffset(.sub, ptr_ra, base_ra, neg_offset);
    } else {
        try isel.emit(.add(ptr_ra.x(), base_ra.x(), .{ .register = ptr_ra.x() }));
        try isel.movImmediate(ptr_ra.x(), @truncate(@as(u65, @bitCast(offset))));
    }
}

const DomInt = u8;

pub const Value = struct {
    refs: u32,
    flags: Flags,
    offset_from_parent: u64,
    parent_payload: Parent.Payload,
    location_payload: Location.Payload,
    parts: Value.Index,

    /// Must be at least 16 to compute call abi.
    /// Must be at least 16, the largest hardware alignment.
    pub const max_parts = 16;
    pub const PartsLen = std.math.IntFittingRange(0, Value.max_parts);

    comptime {
        if (!std.debug.runtime_safety) assert(@sizeOf(Value) == 32);
    }

    pub const Flags = bitpack struct(u32) {
        alignment: InternPool.Alignment,
        parent_tag: Parent.Tag,
        location_tag: Location.Tag,
        parts_len_minus_one: std.math.IntFittingRange(0, Value.max_parts - 1),
        unused: u18 = 0,
    };

    pub const Parent = union(enum(u3)) {
        unallocated: void,
        stack_slot: Indirect,
        address: Value.Index,
        value: Value.Index,
        constant: Constant,

        pub const Tag = @typeInfo(Parent).@"union".tag_type.?;
        pub const Payload = Payload: {
            const info = @typeInfo(Parent).@"union";
            break :Payload @Union(.auto, null, info.field_names, info.field_types[0..], &@splat(.{}));
        };
    };

    pub const Location = union(enum(u1)) {
        large: struct {
            size: u64,
        },
        small: struct {
            size: u5,
            signedness: std.lang.Signedness,
            is_vector: bool,
            hint: Register.Alias,
            register: Register.Alias,
        },

        pub const Tag = @typeInfo(Location).@"union".tag_type.?;
        pub const Payload = Payload: {
            const info = @typeInfo(Location).@"union";
            break :Payload @Union(.auto, null, info.field_names, info.field_types[0..], &@splat(.{}));
        };
    };

    pub const Indirect = bitpack struct(u32) {
        base: Register.Alias,
        offset: i25,

        pub fn withOffset(ind: Indirect, offset: i25) Indirect {
            return .{
                .base = ind.base,
                .offset = ind.offset + offset,
            };
        }
    };

    pub const Index = enum(u32) {
        allocating = std.math.maxInt(u32) - 1,
        free = std.math.maxInt(u32) - 0,
        _,

        fn get(vi: Value.Index, isel: *Select) *Value {
            return &isel.values.items[@backingInt(vi)];
        }

        fn setAlignment(vi: Value.Index, isel: *Select, new_alignment: InternPool.Alignment) void {
            vi.get(isel).flags.alignment = new_alignment;
        }

        pub fn alignment(vi: Value.Index, isel: *Select) InternPool.Alignment {
            return vi.get(isel).flags.alignment;
        }

        pub fn setParent(vi: Value.Index, isel: *Select, new_parent: Parent) void {
            const value = vi.get(isel);
            assert(value.flags.parent_tag == .unallocated);
            value.flags.parent_tag = new_parent;
            value.parent_payload = switch (new_parent) {
                .unallocated => unreachable,
                inline else => |payload, tag| @unionInit(Parent.Payload, @tagName(tag), payload),
            };
            if (value.refs > 0) switch (new_parent) {
                .unallocated => unreachable,
                .stack_slot, .constant => {},
                .address, .value => |parent_vi| _ = parent_vi.ref(isel),
            };
        }

        pub fn changeStackSlot(vi: Value.Index, isel: *Select, new_stack_slot: Indirect) void {
            const value = vi.get(isel);
            assert(value.flags.parent_tag == .stack_slot);
            value.flags.parent_tag = .unallocated;
            vi.setParent(isel, .{ .stack_slot = new_stack_slot });
        }

        pub fn parent(vi: Value.Index, isel: *Select) Parent {
            const value = vi.get(isel);
            return switch (value.flags.parent_tag) {
                inline else => |tag| @unionInit(
                    Parent,
                    @tagName(tag),
                    @field(value.parent_payload, @tagName(tag)),
                ),
            };
        }

        pub fn valueParent(initial_vi: Value.Index, isel: *Select) struct { u64, Value.Index } {
            var offset: u64 = 0;
            var vi = initial_vi;
            parent: switch (vi.parent(isel)) {
                else => return .{ offset, vi },
                .value => |parent_vi| {
                    offset += vi.position(isel)[0];
                    vi = parent_vi;
                    continue :parent parent_vi.parent(isel);
                },
            }
        }

        pub fn location(vi: Value.Index, isel: *Select) Location {
            const value = vi.get(isel);
            return switch (value.flags.location_tag) {
                inline else => |tag| @unionInit(
                    Location,
                    @tagName(tag),
                    @field(value.location_payload, @tagName(tag)),
                ),
            };
        }

        pub fn position(vi: Value.Index, isel: *Select) struct { u64, u64 } {
            return .{ vi.get(isel).offset_from_parent, vi.size(isel) };
        }

        pub fn size(vi: Value.Index, isel: *Select) u64 {
            return switch (vi.location(isel)) {
                inline else => |loc| loc.size,
            };
        }

        fn setHint(vi: Value.Index, isel: *Select, new_hint: Register.Alias) void {
            vi.get(isel).location_payload.small.hint = new_hint;
        }

        pub fn hint(vi: Value.Index, isel: *Select) ?Register.Alias {
            return switch (vi.location(isel)) {
                .large => null,
                .small => |loc| switch (loc.hint) {
                    .zr => null,
                    else => |hint_reg| hint_reg,
                },
            };
        }

        fn setSignedness(vi: Value.Index, isel: *Select, new_signedness: std.lang.Signedness) void {
            const value = vi.get(isel);
            assert(value.location_payload.small.size <= 2);
            value.location_payload.small.signedness = new_signedness;
        }

        pub fn signedness(vi: Value.Index, isel: *Select) std.lang.Signedness {
            const value = vi.get(isel);
            return switch (value.flags.location_tag) {
                .large => .unsigned,
                .small => value.location_payload.small.signedness,
            };
        }

        fn setIsVector(vi: Value.Index, isel: *Select) void {
            const is_vector = &vi.get(isel).location_payload.small.is_vector;
            assert(!is_vector.*);
            is_vector.* = true;
        }

        pub fn isVector(vi: Value.Index, isel: *Select) bool {
            const value = vi.get(isel);
            return switch (value.flags.location_tag) {
                .large => false,
                .small => value.location_payload.small.is_vector,
            };
        }

        pub fn register(vi: Value.Index, isel: *Select) ?Register.Alias {
            return switch (vi.location(isel)) {
                .large => null,
                .small => |loc| switch (loc.register) {
                    .zr => null,
                    else => |reg| reg,
                },
            };
        }

        pub fn isUsed(vi: Value.Index, isel: *Select) bool {
            return vi.valueParent(isel)[1].parent(isel) != .unallocated or vi.hasRegisterRecursive(isel);
        }

        /// Define every part of `vi` that a later use expects in a register, without giving it a value.
        fn releaseUndefRegisters(vi: Value.Index, isel: *Select) !void {
            if (vi.register(isel)) |_| {
                _ = try vi.defReg(isel);
                return;
            }
            var part_it = vi.parts(isel);
            if (part_it.only() == null) while (part_it.next()) |part_vi| try part_vi.releaseUndefRegisters(isel);
        }

        fn hasRegisterRecursive(vi: Value.Index, isel: *Select) bool {
            if (vi.register(isel)) |_| return true;
            var part_it = vi.parts(isel);
            if (part_it.only() == null) while (part_it.next()) |part_vi| if (part_vi.hasRegisterRecursive(isel)) return true;
            return false;
        }

        fn setParts(vi: Value.Index, isel: *Select, parts_len: Value.PartsLen) void {
            assert(parts_len > 1);
            const value = vi.get(isel);
            assert(value.flags.parts_len_minus_one == 0);
            value.parts = @fromBackingInt(@intCast(isel.values.items.len));
            value.flags.parts_len_minus_one = @intCast(parts_len - 1);
        }

        fn addPart(vi: Value.Index, isel: *Select, part_offset: u64, part_size: u64) Value.Index {
            const part_vi = isel.initValueAdvanced(vi.alignment(isel), part_offset, part_size);
            tracking_log.debug("${d} <- ${d}[{d}]", .{
                @backingInt(part_vi),
                @backingInt(vi),
                part_offset,
            });
            part_vi.setParent(isel, .{ .value = vi });
            return part_vi;
        }

        pub fn parts(vi: Value.Index, isel: *Select) Value.PartIterator {
            const value = vi.get(isel);
            return switch (value.flags.parts_len_minus_one) {
                0 => .initOne(vi),
                else => |parts_len_minus_one| .{
                    .vi = value.parts,
                    .remaining = @as(Value.PartsLen, parts_len_minus_one) + 1,
                },
            };
        }

        fn containingParts(vi: Value.Index, isel: *Select, part_offset: u64, part_size: u64) Value.PartIterator {
            const start_vi = vi.partAtOffset(isel, part_offset);
            const start_offset, const start_size = start_vi.position(isel);
            if (part_offset >= start_offset and part_size <= start_size) return .initOne(start_vi);
            const end_vi = vi.partAtOffset(isel, part_size - 1 + part_offset);
            return .{
                .vi = start_vi,
                .remaining = @intCast(@backingInt(end_vi) - @backingInt(start_vi) + 1),
            };
        }
        comptime {
            _ = containingParts;
        }

        fn partAtOffset(vi: Value.Index, isel: *Select, offset: u64) Value.Index {
            const SearchPartIndex = std.math.IntFittingRange(0, Value.max_parts * 2 - 1);
            const value = vi.get(isel);
            var last: SearchPartIndex = value.flags.parts_len_minus_one;
            if (last == 0) return vi;
            var first: SearchPartIndex = 0;
            last += 1;
            while (true) {
                const mid = (first + last) / 2;
                const mid_vi: Value.Index = @fromBackingInt(@intCast(@backingInt(value.parts) + mid));
                if (mid == first) return mid_vi;
                if (offset < mid_vi.get(isel).offset_from_parent) last = mid else first = mid;
            }
        }

        fn field(
            vi: Value.Index,
            ty: ZigType,
            field_offset: u64,
            field_size: u64,
        ) Value.FieldPartIterator {
            assert(field_size > 0);
            return .{
                .vi = vi,
                .ty = ty,
                .field_offset = field_offset,
                .field_size = field_size,
                .next_offset = 0,
            };
        }

        fn ref(initial_vi: Value.Index, isel: *Select) Value.Index {
            var vi = initial_vi;
            while (true) {
                const refs = &vi.get(isel).refs;
                refs.* += 1;
                if (refs.* > 1) return initial_vi;
                switch (vi.parent(isel)) {
                    .unallocated, .stack_slot, .constant => {},
                    .address, .value => |parent_vi| {
                        vi = parent_vi;
                        continue;
                    },
                }
                return initial_vi;
            }
        }

        pub fn deref(initial_vi: Value.Index, isel: *Select) void {
            var vi = initial_vi;
            while (true) {
                const refs = &vi.get(isel).refs;
                refs.* -= 1;
                if (refs.* > 0) return;
                switch (vi.parent(isel)) {
                    .unallocated, .constant => {},
                    .stack_slot => {
                        // reuse stack slot
                    },
                    .address, .value => |parent_vi| {
                        vi = parent_vi;
                        continue;
                    },
                }
                return;
            }
        }

        fn move(dst_vi: Value.Index, isel: *Select, src_ref: Air.Inst.Ref) !void {
            try dst_vi.copy(
                isel,
                isel.air.typeOf(src_ref, &isel.pt.zcu.intern_pool),
                try isel.use(src_ref),
            );
        }

        fn copy(dst_vi: Value.Index, isel: *Select, ty: ZigType, src_vi: Value.Index) !void {
            try dst_vi.copyAdvanced(isel, src_vi, .{
                .ty = ty,
                .dst_vi = dst_vi,
                .dst_offset = 0,
                .src_vi = src_vi,
                .src_offset = 0,
            });
        }

        /// Copy `src_vi` (a value of type `src_ty`) into the
        /// `[field_offset, field_offset + src size)` region of the aggregate `dst_vi`
        /// (interpreted with layout `dst_ty`). This is the write-direction counterpart of
        /// `copyFromField`, used when constructing an aggregate (e.g. writing the payload
        /// of a `wrap_optional`). Multi-part regions are copied part by part; regions with
        /// no register decomposition are filled wholesale via `memcpy`.
        fn copyIntoField(
            dst_vi: Value.Index,
            isel: *Select,
            dst_ty: ZigType,
            field_offset: u64,
            src_vi: Value.Index,
            src_ty: ZigType,
        ) !void {
            const src_size = src_vi.size(isel);
            // A source that fits in one general register decomposes to a single part at
            // `[field_offset, field_offset + src_size)` with no straddle, so extract it
            // directly. Anything larger may span multiple register parts whose boundaries
            // need not line up with the destination field boundaries; copy it wholesale
            // via `memcpy` from the source's address, matching the union-init path.
            if (src_size <= 8) {
                var dst_field_it = dst_vi.field(dst_ty, field_offset, src_size);
                if (dst_field_it.onlyPart(isel)) |dst_field_vi| {
                    if (dst_field_vi) |field_vi| {
                        try field_vi.copy(isel, src_ty, src_vi);
                        return;
                    }
                } else |err| switch (err) {
                    // The field is not a part of the destination and cannot be made one (it straddles
                    // parts, or the destination has more fields than parts can describe, as an
                    // aggregate_init of a 17-field struct or a [28]u8 does): store the source through
                    // the destination's address below.
                    error.PartStraddle, error.PartBudgetExceeded => {},
                    error.OutOfMemory, error.AlreadyReported => |e| return e,
                    error.Canceled => |e| return e,
                }
            }
            // Large non-HFA values live in caller storage. HFAs still use up
            // to four vector registers, so keep the store/decomposition path
            // below for those instead of addressing an uninitialized slot.
            // A union of more than one register has no register decomposition either (its single part is wider than a
            // register and cannot be split), so it is copied through memory like the other large values.
            if ((src_size > 16 and !CallAbiIterator.hasVectorAggregateAbi(isel.pt.zcu, src_ty)) or
                (src_size > 8 and src_ty.zigTypeTag(isel.pt.zcu) == .@"union"))
            {
                // A later use may have taken parts of the destination into registers (`return f() catch
                // |err| ...` forwarding a 64-byte `error{..}!Token` moves the parts of the wrapped error
                // union into the returned block result). The `memcpy` only writes memory: load them from
                // the bytes it wrote. Emitted first, so this runs after the call.
                try dst_vi.reloadRegisterParts(isel, dst_vi, 0, field_offset, src_size);
                try call.prepareReturn(isel);
                try call.finishReturn(isel);
                try call.prepareCallee(isel);
                try isel.global_relocs.append(isel.pt.zcu.gpa, .{
                    .name = "memcpy",
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.bl(0));
                try call.finishCallee(isel);
                try call.prepareParams(isel);
                try isel.movImmediate(.x2, src_size);
                try call.paramAddress(isel, src_vi, .r1);
                try call.paramFieldAddress(isel, dst_vi, dst_ty, field_offset, .r0);
                try call.finishParams(isel);
                return;
            }
            // Write the multi-register source (e.g. a 12-byte `?Token` payload) into the
            // destination field by storing the source's register parts directly to the
            // destination field's address, mirroring the `.ret` indirect-return path
            // (`matReg`ing a destination pointer then `src_vi.store` to it). The previous
            // approach (`defAddr(src_vi)` + `memcpy` from `src_vi`'s address) relied on the
            // source being materialized to a stack slot; a register-resident source
            // aggregate left that slot uninitialized, so the `memcpy` copied garbage — the
            // observed symptom was a corrupted `?Token` returned from a ring `pop` (its
            // payload never written, only the has-value flag). `store` handles both a
            // multi-part decomposition and a single oversized part (which it further
            // splits), writing exactly the live source bytes with no scratch buffer.
            //
            // Reverse emission: emit the store first (runs last at run time), then the
            // address computation (runs first), so `addr_ra` holds the field address
            // before the store executes.
            //
            // That store only reaches memory. A destination that is not in caller storage may have parts
            // that live in registers (the payload of an `error{..}!S` returned in x0/x1 gets its ABI parts
            // at the `ret`), and those would never see the stored bytes. Define every destination part
            // that covers the field from the source's memory image instead, like the register-sized case.
            reg_parts: {
                _, const dst_top_vi = dst_vi.valueParent(isel);
                switch (dst_top_vi.parent(isel)) {
                    .unallocated, .stack_slot => {},
                    else => break :reg_parts,
                }
                var dst_parts: [Value.max_parts]Value.Index = undefined;
                var dst_parts_len: usize = 0;
                var dst_field_it = dst_vi.field(dst_ty, field_offset, src_size);
                while (dst_field_it.next(isel) catch |err| switch (err) {
                    error.PartBudgetExceeded, error.PartStraddle => break :reg_parts,
                    error.OutOfMemory, error.AlreadyReported => |e| return e,
                    error.Canceled => |e| return e,
                }) |dst_part| {
                    if (dst_parts_len == dst_parts.len) break :reg_parts;
                    // A part wider than one register cannot be defined by a single load.
                    if (dst_part.vi.size(isel) > @as(u64, if (dst_part.vi.isVector(isel)) 16 else 8)) break :reg_parts;
                    dst_parts[dst_parts_len] = dst_part.vi;
                    dst_parts_len += 1;
                }
                var src_part_offset: u64 = 0;
                for (dst_parts[0..dst_parts_len]) |dst_part_vi| {
                    const dst_part_size = dst_part_vi.size(isel);
                    defer src_part_offset += dst_part_size;
                    const dst_part_ra = try dst_part_vi.defReg(isel) orelse continue;
                    const dst_part_lock = isel.lockReg(dst_part_ra);
                    defer dst_part_lock.unlock(isel);
                    const src_addr_ra = try isel.allocIntReg();
                    defer isel.freeReg(src_addr_ra);
                    try isel.loadReg(dst_part_ra, dst_part_size, dst_part_vi.signedness(isel), src_addr_ra, 0);
                    try src_vi.address(isel, src_part_offset, src_addr_ra);
                }
                return;
            }
            // The field could not be served part by part (it is one part wider than a register, such
            // as a slice that fills a tuple `.{text}` whose two parts are `print`'s argument registers):
            // define the register parts that cover it from the stored bytes, as the `memcpy` path does.
            try dst_vi.reloadRegisterParts(isel, dst_vi, 0, field_offset, src_size);
            const addr_ra = try isel.allocIntReg();
            defer isel.freeReg(addr_ra);
            try src_vi.store(isel, src_ty, addr_ra, .{ .split = true });
            try dst_vi.address(isel, field_offset, addr_ra);
        }

        /// Define the parts of `vi` (at `vi_offset` in `root_vi`) that live in registers and lie in
        /// `[offset, offset + size)` of `root_vi` by loading them from its memory image, which a `memcpy`
        /// has just written. A part with no register of its own is read from memory by its uses.
        fn reloadRegisterParts(vi: Value.Index, isel: *Select, root_vi: Value.Index, vi_offset: u64, region_offset: u64, region_size: u64) !void {
            const vi_size = vi.size(isel);
            if (vi_offset >= region_offset + region_size or vi_offset + vi_size <= region_offset) return;
            if (vi.register(isel) == null) {
                var part_it = vi.parts(isel);
                if (part_it.only() != null) return;
                while (part_it.next()) |part_vi| try part_vi.reloadRegisterParts(
                    isel,
                    root_vi,
                    vi_offset + part_vi.get(isel).offset_from_parent,
                    region_offset,
                    region_size,
                );
                return;
            }
            // Only part of this register would be written.
            if (vi_offset < region_offset or vi_offset + vi_size > region_offset + region_size)
                return isel.fail("copy of {d} bytes at {d} straddles a register part at {d}", .{ region_size, region_offset, vi_offset });
            const ra = (try vi.defReg(isel)).?;
            const lock = isel.lockReg(ra);
            defer lock.unlock(isel);
            const addr_ra = try isel.allocIntReg();
            defer isel.freeReg(addr_ra);
            try isel.loadReg(ra, vi_size, vi.signedness(isel), addr_ra, 0);
            try root_vi.address(isel, vi_offset, addr_ra);
        }

        /// Copy the `[field_offset, field_offset + dst size)` region of the aggregate
        /// `src_vi` (interpreted with layout `src_ty`) into `dst_vi` (a value of type
        /// `dst_ty`). Unlike `field(...).only()`, this handles regions larger than one
        /// register (e.g. a 12-byte `?Token` payload) by copying them wholesale via
        /// `memcpy` from the source region's address; register-sized regions take the
        /// direct single-part fast path.
        fn copyFromField(
            dst_vi: Value.Index,
            isel: *Select,
            dst_ty: ZigType,
            src_vi: Value.Index,
            src_ty: ZigType,
            field_offset: u64,
        ) !void {
            const dst_size = dst_vi.size(isel);
            // A destination that fits in one general register maps to a single source
            // part with no straddle. Larger regions may span multiple register parts
            // whose boundaries need not align with the source field decomposition, so
            // copy them wholesale via `memcpy` from the source field's address.
            if (dst_size <= 8) {
                var field_it = src_vi.field(src_ty, field_offset, dst_size);
                if (field_it.onlyPart(isel)) |src_field_vi| {
                    if (src_field_vi) |field_vi| {
                        // A narrow signed payload extracted from an aggregate must
                        // keep its sign when materialized from caller storage.
                        if (dst_size <= 2 and dst_vi.signedness(isel) == .signed)
                            field_vi.setSignedness(isel, .signed);
                        try dst_vi.copy(isel, dst_ty, field_vi);
                        return;
                    }
                } else |err| switch (err) {
                    // The field is not a part of the source and cannot be made one (it straddles
                    // parts, or the source has more fields than parts can describe): copy it
                    // through memory below.
                    error.PartStraddle, error.PartBudgetExceeded => {},
                    error.OutOfMemory, error.AlreadyReported => |e| return e,
                    error.Canceled => |e| return e,
                }
            }
            try dst_vi.defAddr(isel, dst_ty, .{}) orelse return;

            try call.prepareReturn(isel);
            try call.finishReturn(isel);

            try call.prepareCallee(isel);
            try isel.global_relocs.append(isel.pt.zcu.gpa, .{
                .name = "memcpy",
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.finishCallee(isel);

            try call.prepareParams(isel);
            try isel.movImmediate(.x2, dst_size);
            try call.paramFieldAddress(isel, src_vi, src_ty, field_offset, .r1);
            try call.paramAddress(isel, dst_vi, .r0);
            try call.finishParams(isel);
        }

        /// Nesting of `copyAdvanced` calls never exceeds the nesting of aggregate types (a handful of
        /// levels in practice). The bound turns any cycle into a diagnostic instead of a stack overflow.
        const copy_advanced_max_depth = 64;

        /// Whether `vi` is exactly the `size` bytes at `offset` of the Value tree rooted at `root_vi`.
        fn coversRegion(vi: Value.Index, isel: *Select, root_vi: Value.Index, offset: u64, region_size: u64) bool {
            if (vi.size(isel) != region_size) return false;
            const vi_offset, const vi_top = vi.valueParent(isel);
            const root_offset, const root_top = root_vi.valueParent(isel);
            return vi_top == root_top and vi_offset == root_offset + offset;
        }

        /// Define `dst_vi` from the memory behind `src_vi` with `memcpy`. Used when a region cannot be
        /// served by register-sized parts of both sides (`FieldPartIterator.next` reports
        /// `error.PartStraddle`): both operands are addressed in memory, so every register-resident
        /// part is stored to (or loaded from) its stack slot by its own definition or use.
        fn copyThroughMemory(
            dst_vi: Value.Index,
            isel: *Select,
            src_vi: Value.Index,
            root: struct { ty: ZigType, dst_vi: Value.Index },
        ) !void {
            const copy_size = @min(dst_vi.size(isel), src_vi.size(isel));
            try dst_vi.defAddr(isel, root.ty, .{ .root_vi = root.dst_vi }) orelse return;
            try call.prepareReturn(isel);
            try call.finishReturn(isel);
            try call.prepareCallee(isel);
            try isel.global_relocs.append(isel.pt.zcu.gpa, .{
                .name = "memcpy",
                .reloc = .{ .label = @intCast(isel.instructions.items.len) },
            });
            try isel.emit(.bl(0));
            try call.finishCallee(isel);
            try call.prepareParams(isel);
            try isel.movImmediate(.x2, copy_size);
            try call.paramAddress(isel, src_vi, .r1);
            try call.paramAddress(isel, dst_vi, .r0);
            try call.finishParams(isel);
        }

        fn copyAdvanced(dst_vi: Value.Index, isel: *Select, src_vi: Value.Index, root: struct {
            ty: ZigType,
            dst_vi: Value.Index,
            dst_offset: u64,
            src_vi: Value.Index,
            src_offset: u64,
            depth: u8 = 0,
        }) !void {
            if (dst_vi == src_vi) return;
            if (root.depth >= copy_advanced_max_depth)
                return isel.fail("copyAdvanced recursion limit exceeded copying {f}", .{isel.fmtType(root.ty)});
            // Opaque wide unions have no scalar register representation.
            // Copy their complete addressable storage instead of forcing a
            // payload through FieldPartIterator.only().
            if (root.ty.zigTypeTag(isel.pt.zcu) == .@"union" and src_vi.size(isel) > 16) {
                try dst_vi.defAddr(isel, root.ty, .{ .root_vi = root.dst_vi }) orelse return;
                try call.prepareReturn(isel);
                try call.finishReturn(isel);
                try call.prepareCallee(isel);
                try isel.global_relocs.append(isel.pt.zcu.gpa, .{
                    .name = "memcpy",
                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                });
                try isel.emit(.bl(0));
                try call.finishCallee(isel);
                try call.prepareParams(isel);
                try isel.movImmediate(.x2, src_vi.size(isel));
                try call.paramAddress(isel, src_vi, .r1);
                try call.paramAddress(isel, dst_vi, .r0);
                try call.finishParams(isel);
                return;
            }
            var dst_part_it = dst_vi.parts(isel);
            if (dst_part_it.only()) |dst_part_vi| {
                var src_part_it = src_vi.parts(isel);
                if (src_part_it.only()) |src_part_vi| only: {
                    const src_part_size = src_part_vi.size(isel);
                    if (src_part_size > @as(@TypeOf(src_part_size), if (src_part_vi.isVector(isel)) 16 else 8)) {
                        var subpart_it = root.src_vi.field(root.ty, root.src_offset, src_part_size - 1);
                        if (subpart_it.next(isel)) |_| {
                            src_part_it = src_vi.parts(isel);
                            assert(src_part_it.only() == null);
                            break :only;
                        } else |err| switch (err) {
                            error.OutOfMemory, error.AlreadyReported => |e| return e,
                            error.Canceled => |e| return e,
                            // The region cannot be decomposed into register-sized parts
                            // within the fixed part budget (e.g. an unaligned byte array
                            // or an opaque union payload). Copy it wholesale via `memcpy`.
                            error.PartBudgetExceeded, error.PartStraddle => {
                                const gpa = isel.pt.zcu.gpa;
                                try dst_part_vi.defAddr(isel, root.ty, .{ .root_vi = root.dst_vi }) orelse return;
                                try call.prepareReturn(isel);
                                try call.finishReturn(isel);
                                try call.prepareCallee(isel);
                                try isel.global_relocs.append(gpa, .{
                                    .name = "memcpy",
                                    .reloc = .{ .label = @intCast(isel.instructions.items.len) },
                                });
                                try isel.emit(.bl(0));
                                try call.finishCallee(isel);
                                try call.prepareParams(isel);
                                try isel.movImmediate(.x2, src_part_size);
                                try call.paramAddress(isel, src_part_vi, .r1);
                                try call.paramAddress(isel, dst_part_vi, .r0);
                                try call.finishParams(isel);
                                return;
                            },
                        }
                    }
                    return src_part_vi.liveOut(isel, try dst_part_vi.defReg(isel) orelse return);
                }
                // Find the destination counterpart of every source part before emitting anything. If one
                // of them does not exist as a part (the request straddles destination parts that cannot be
                // split to match), serve the whole region from memory instead of recursing.
                var dst_fields: [Value.max_parts]Value.Index = undefined;
                var fields_len: usize = 0;
                var find_it = src_part_it;
                while (find_it.next()) |src_part_vi| {
                    const src_part_offset, const src_part_size = src_part_vi.position(isel);
                    // The payload of an optional may be nothing.
                    if (src_part_size == 0) {
                        dst_fields[fields_len] = src_part_vi;
                        fields_len += 1;
                        continue;
                    }
                    var dst_field_it = root.dst_vi.field(root.ty, root.dst_offset + src_part_offset, src_part_size);
                    const dst_field_vi = try dst_field_it.onlyOrNull(isel);
                    if (dst_field_vi == null or !dst_field_vi.?.coversRegion(isel, root.dst_vi, root.dst_offset + src_part_offset, src_part_size))
                        return dst_vi.copyThroughMemory(isel, src_vi, .{ .ty = root.ty, .dst_vi = root.dst_vi });
                    dst_fields[fields_len] = dst_field_vi.?;
                    fields_len += 1;
                }
                while (src_part_it.next()) |src_part_vi| {
                    const src_part_offset, const src_part_size = src_part_vi.position(isel);
                    if (src_part_size == 0) continue;
                    const dst_field_vi = dst_fields[fields_len - src_part_it.remaining - 1];
                    try dst_field_vi.copyAdvanced(isel, src_part_vi, .{
                        .ty = root.ty,
                        .dst_vi = root.dst_vi,
                        .dst_offset = root.dst_offset + src_part_offset,
                        .src_vi = root.src_vi,
                        .src_offset = root.src_offset + src_part_offset,
                        .depth = root.depth + 1,
                    });
                }
            } else {
                // A source that is still whole and too wide for one register has to be split to be
                // copied. Split it as the destination is, not by its type. The destination's parts can
                // be the registers of a return value or of an argument, which need not follow the type:
                // `error{..}!?S` with an 8-byte `S` is returned in x0 (the payload) and x1 (the has-value
                // flag, padding and the error), while its type splits into payload, flag and error. A
                // source split by type has no part for x1, so a `null` or an error merged into a returned
                // block (`return if (full) null else err`) could not be copied part by part. Split like
                // the destination, the source is defined exactly as an operand of `ret` is.
                var src_whole_it = src_vi.parts(isel);
                if (src_whole_it.only()) |_| mirror: {
                    const src_size = src_vi.size(isel);
                    if (src_size <= @as(@TypeOf(src_size), if (src_vi.isVector(isel)) 16 else 8)) break :mirror;
                    if (src_size != dst_vi.size(isel)) break :mirror;
                    try isel.values.ensureUnusedCapacity(isel.pt.zcu.gpa, dst_part_it.remaining);
                    src_vi.setParts(isel, dst_part_it.remaining);
                    var mirror_it = dst_part_it;
                    while (mirror_it.next()) |dst_part_vi| {
                        const src_part_vi = src_vi.addPart(
                            isel,
                            dst_part_vi.get(isel).offset_from_parent,
                            dst_part_vi.size(isel),
                        );
                        switch (dst_part_vi.signedness(isel)) {
                            .signed => src_part_vi.setSignedness(isel, .signed),
                            .unsigned => {},
                        }
                        if (dst_part_vi.isVector(isel)) src_part_vi.setIsVector(isel);
                    }
                }
                var src_fields: [Value.max_parts]Value.Index = undefined;
                var fields_len: usize = 0;
                var find_it = dst_part_it;
                while (find_it.next()) |dst_part_vi| {
                    const dst_part_offset, const dst_part_size = dst_part_vi.position(isel);
                    if (dst_part_size == 0) {
                        src_fields[fields_len] = dst_part_vi;
                        fields_len += 1;
                        continue;
                    }
                    var src_field_it = root.src_vi.field(root.ty, root.src_offset + dst_part_offset, dst_part_size);
                    const src_part_vi = try src_field_it.onlyOrNull(isel);
                    if (src_part_vi == null or !src_part_vi.?.coversRegion(isel, root.src_vi, root.src_offset + dst_part_offset, dst_part_size))
                        return dst_vi.copyThroughMemory(isel, src_vi, .{ .ty = root.ty, .dst_vi = root.dst_vi });
                    src_fields[fields_len] = src_part_vi.?;
                    fields_len += 1;
                }
                while (dst_part_it.next()) |dst_part_vi| {
                    const dst_part_offset, const dst_part_size = dst_part_vi.position(isel);
                    if (dst_part_size == 0) continue;
                    const src_part_vi = src_fields[fields_len - dst_part_it.remaining - 1];
                    try dst_part_vi.copyAdvanced(isel, src_part_vi, .{
                        .ty = root.ty,
                        .dst_vi = root.dst_vi,
                        .dst_offset = root.dst_offset + dst_part_offset,
                        .src_vi = root.src_vi,
                        .src_offset = root.src_offset + dst_part_offset,
                        .depth = root.depth + 1,
                    });
                }
            }
        }

        const AddOrSubtractOptions = struct {
            overflow: Overflow,

            const Overflow = union(enum) {
                @"unreachable",
                panic: Zcu.SimplePanicId,
                wrap,
                ra: Register.Alias,

                fn defCond(overflow: Overflow, isel: *Select, cond: codegen.aarch64.encoding.ConditionCode) !void {
                    switch (overflow) {
                        .@"unreachable" => unreachable,
                        .panic => |panic_id| {
                            const skip_label = isel.instructions.items.len;
                            try isel.emitPanic(panic_id);
                            try isel.emit(.@"b."(
                                cond.invert(),
                                @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                            ));
                        },
                        .wrap => {},
                        .ra => |overflow_ra| try isel.emit(.csinc(overflow_ra.w(), .wzr, .wzr, cond.invert())),
                    }
                }
            };
        };
        fn addOrSubtract(
            res_vi: Value.Index,
            isel: *Select,
            ty: ZigType,
            lhs_vi: Value.Index,
            op: codegen.aarch64.encoding.Instruction.AddSubtractOp,
            rhs_vi: Value.Index,
            opts: AddOrSubtractOptions,
        ) !void {
            const zcu = isel.pt.zcu;
            if (!ty.isAbiInt(zcu)) return isel.fail("bad {t} {f}", .{ op, isel.fmtType(ty) });
            const int_info = ty.intInfo(zcu);
            if (int_info.bits > 128) return isel.fail("too big {t} {f}", .{ op, isel.fmtType(ty) });
            var part_offset = res_vi.size(isel);
            var need_wrap = switch (opts.overflow) {
                .@"unreachable" => false,
                .panic, .wrap, .ra => true,
            };
            var need_carry = switch (opts.overflow) {
                .@"unreachable", .wrap => false,
                .panic, .ra => true,
            };
            while (part_offset > 0) : (need_wrap = false) {
                const part_size = @min(part_offset, 8);
                part_offset -= part_size;
                var wrapped_res_part_it = res_vi.field(ty, part_offset, part_size);
                const wrapped_res_part_vi = try wrapped_res_part_it.only(isel);
                const wrapped_res_part_ra = wrapped_res_part_ra: {
                    // The overflow register is only reserved while the result part is defined. A previous
                    // (higher) part may have materialized an operand part in it since (the flag is written
                    // after that part is read), so it is not necessarily free: locking it unconditionally
                    // would free it again on unlock and let a later operand part be assigned the same
                    // register while the live one is still in it (`mov x1, x0` over a live `lhs_hi`).
                    const overflow_ra_lock: RegLock = switch (opts.overflow) {
                        .ra => |ra| isel.lockRegIfFree(ra),
                        else => .empty,
                    };
                    defer overflow_ra_lock.unlock(isel);
                    break :wrapped_res_part_ra try wrapped_res_part_vi.?.defReg(isel) orelse if (need_carry) .zr else continue;
                };
                const unwrapped_res_part_ra = unwrapped_res_part_ra: {
                    if (!need_wrap) break :unwrapped_res_part_ra wrapped_res_part_ra;
                    if (int_info.bits % 32 == 0) {
                        try opts.overflow.defCond(isel, switch (int_info.signedness) {
                            .signed => .vs,
                            .unsigned => switch (op) {
                                .add => .cs,
                                .sub => .cc,
                            },
                        });
                        break :unwrapped_res_part_ra wrapped_res_part_ra;
                    }
                    need_carry = false;
                    const wrapped_part_ra, const unwrapped_part_ra = part_ra: switch (opts.overflow) {
                        .@"unreachable" => unreachable,
                        .panic, .ra => switch (int_info.signedness) {
                            .signed => {
                                try opts.overflow.defCond(isel, .ne);
                                const wrapped_part_ra = switch (wrapped_res_part_ra) {
                                    else => |res_part_ra| res_part_ra,
                                    .zr => try isel.allocIntReg(),
                                };
                                errdefer if (wrapped_part_ra != wrapped_res_part_ra) isel.freeReg(wrapped_part_ra);
                                const unwrapped_part_ra = unwrapped_part_ra: {
                                    const wrapped_res_part_lock: RegLock = switch (wrapped_res_part_ra) {
                                        else => |res_part_ra| isel.lockReg(res_part_ra),
                                        .zr => .empty,
                                    };
                                    defer wrapped_res_part_lock.unlock(isel);
                                    break :unwrapped_part_ra try isel.allocIntReg();
                                };
                                errdefer isel.freeReg(unwrapped_part_ra);
                                switch (part_size) {
                                    else => unreachable,
                                    1...4 => try isel.emit(.subs(.wzr, wrapped_part_ra.w(), .{ .register = unwrapped_part_ra.w() })),
                                    5...8 => try isel.emit(.subs(.xzr, wrapped_part_ra.x(), .{ .register = unwrapped_part_ra.x() })),
                                }
                                break :part_ra .{ wrapped_part_ra, unwrapped_part_ra };
                            },
                            .unsigned => {
                                const unwrapped_part_ra = unwrapped_part_ra: {
                                    const wrapped_res_part_lock: RegLock = switch (wrapped_res_part_ra) {
                                        else => |res_part_ra| isel.lockReg(res_part_ra),
                                        .zr => .empty,
                                    };
                                    defer wrapped_res_part_lock.unlock(isel);
                                    break :unwrapped_part_ra try isel.allocIntReg();
                                };
                                errdefer isel.freeReg(unwrapped_part_ra);
                                const bit: u6 = @truncate(int_info.bits);
                                switch (opts.overflow) {
                                    .@"unreachable", .wrap => unreachable,
                                    .panic => |panic_id| {
                                        const skip_label = isel.instructions.items.len;
                                        try isel.emitPanic(panic_id);
                                        try isel.emit(.tbz(
                                            switch (bit) {
                                                0, 32 => unreachable,
                                                1...31 => unwrapped_part_ra.w(),
                                                33...63 => unwrapped_part_ra.x(),
                                            },
                                            bit,
                                            @intCast((isel.instructions.items.len + 1 - skip_label) << 2),
                                        ));
                                    },
                                    .ra => |overflow_ra| try isel.emit(switch (bit) {
                                        0, 32 => unreachable,
                                        1...31 => .ubfm(overflow_ra.w(), unwrapped_part_ra.w(), .{
                                            .N = .word,
                                            .immr = bit,
                                            .imms = bit,
                                        }),
                                        33...63 => .ubfm(overflow_ra.x(), unwrapped_part_ra.x(), .{
                                            .N = .doubleword,
                                            .immr = bit,
                                            .imms = bit,
                                        }),
                                    }),
                                }
                                break :part_ra .{ wrapped_res_part_ra, unwrapped_part_ra };
                            },
                        },
                        .wrap => .{ wrapped_res_part_ra, wrapped_res_part_ra },
                    };
                    defer if (wrapped_part_ra != wrapped_res_part_ra) isel.freeReg(wrapped_part_ra);
                    errdefer if (unwrapped_part_ra != wrapped_res_part_ra) isel.freeReg(unwrapped_part_ra);
                    if (wrapped_part_ra != .zr) try isel.emit(switch (part_size) {
                        else => unreachable,
                        1...4 => switch (int_info.signedness) {
                            .signed => .sbfm(wrapped_part_ra.w(), unwrapped_part_ra.w(), .{
                                .N = .word,
                                .immr = 0,
                                .imms = @truncate(int_info.bits - 1),
                            }),
                            .unsigned => .ubfm(wrapped_part_ra.w(), unwrapped_part_ra.w(), .{
                                .N = .word,
                                .immr = 0,
                                .imms = @truncate(int_info.bits - 1),
                            }),
                        },
                        5...8 => switch (int_info.signedness) {
                            .signed => .sbfm(wrapped_part_ra.x(), unwrapped_part_ra.x(), .{
                                .N = .doubleword,
                                .immr = 0,
                                .imms = @truncate(int_info.bits - 1),
                            }),
                            .unsigned => .ubfm(wrapped_part_ra.x(), unwrapped_part_ra.x(), .{
                                .N = .doubleword,
                                .immr = 0,
                                .imms = @truncate(int_info.bits - 1),
                            }),
                        },
                    });
                    break :unwrapped_res_part_ra unwrapped_part_ra;
                };
                defer if (unwrapped_res_part_ra != wrapped_res_part_ra) isel.freeReg(unwrapped_res_part_ra);
                var lhs_part_it = lhs_vi.field(ty, part_offset, part_size);
                const lhs_part_vi = try lhs_part_it.only(isel);
                const lhs_part_mat = try lhs_part_vi.?.matReg(isel);
                var rhs_part_it = rhs_vi.field(ty, part_offset, part_size);
                const rhs_part_vi = try rhs_part_it.only(isel);
                const rhs_part_mat = try rhs_part_vi.?.matReg(isel);
                try isel.emit(switch (part_size) {
                    else => unreachable,
                    1...4 => switch (op) {
                        .add => switch (part_offset) {
                            0 => switch (need_carry) {
                                false => .add(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                                true => .adds(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                            },
                            else => switch (need_carry) {
                                false => .adc(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), rhs_part_mat.ra.w()),
                                true => .adcs(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), rhs_part_mat.ra.w()),
                            },
                        },
                        .sub => switch (part_offset) {
                            0 => switch (need_carry) {
                                false => .sub(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                                true => .subs(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), .{ .register = rhs_part_mat.ra.w() }),
                            },
                            else => switch (need_carry) {
                                false => .sbc(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), rhs_part_mat.ra.w()),
                                true => .sbcs(unwrapped_res_part_ra.w(), lhs_part_mat.ra.w(), rhs_part_mat.ra.w()),
                            },
                        },
                    },
                    5...8 => switch (op) {
                        .add => switch (part_offset) {
                            0 => switch (need_carry) {
                                false => .add(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                                true => .adds(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                            },
                            else => switch (need_carry) {
                                false => .adc(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), rhs_part_mat.ra.x()),
                                true => .adcs(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), rhs_part_mat.ra.x()),
                            },
                        },
                        .sub => switch (part_offset) {
                            0 => switch (need_carry) {
                                false => .sub(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                                true => .subs(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), .{ .register = rhs_part_mat.ra.x() }),
                            },
                            else => switch (need_carry) {
                                false => .sbc(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), rhs_part_mat.ra.x()),
                                true => .sbcs(unwrapped_res_part_ra.x(), lhs_part_mat.ra.x(), rhs_part_mat.ra.x()),
                            },
                        },
                    },
                });
                try rhs_part_mat.finish(isel);
                try lhs_part_mat.finish(isel);
                need_carry = true;
            }
        }

        const MemoryAccessOptions = struct {
            root_vi: Value.Index = .free,
            /// The offset from the base register of the first byte of `root_vi`. Ignored when `root_vi` is
            /// `.free`: the accessed value is then the root, at `offset`.
            root_offset: u64 = 0,
            /// The offset from the base register of the first byte of the accessed value. This is a memory
            /// displacement, not a position in the root: an argument passed on the stack is stored at its
            /// slot's offset, and splitting one of its parts must address the root at `offset - root_offset`.
            offset: u64 = 0,
            @"volatile": bool = false,
            split: bool = true,
            wrap: ?std.lang.Type.Int = null,
            expected_live_registers: *const LiveRegisters = &.initFill(.free),
        };

        /// How much of a value too large for one register to ask for, to have it split. An optional
        /// splits at the end of its payload: its flag has the padding with it.
        fn splitSize(isel: *Select, ty: ZigType, whole: u64) u64 {
            const zcu = isel.pt.zcu;
            if (ty.zigTypeTag(zcu) == .optional and !ty.optionalReprIsPayload(zcu) and ty.abiSize(zcu) == whole)
                return @min(whole - 1, ty.optionalChild(zcu).abiSize(zcu));
            return whole - 1;
        }

        fn load(
            vi: Value.Index,
            isel: *Select,
            root_ty: ZigType,
            base_ra: Register.Alias,
            opts: MemoryAccessOptions,
        ) !bool {
            const root_vi: Value.Index, const root_offset: u64 = switch (opts.root_vi) {
                _ => |root_vi| .{ root_vi, opts.root_offset },
                .allocating => unreachable,
                .free => .{ vi, opts.offset },
            };
            var part_it = vi.parts(isel);
            if (part_it.only()) |part_vi| only: {
                const part_size = part_vi.size(isel);
                // Such as the padding that a structure does not have.
                if (part_size == 0) return false;
                const part_is_vector = part_vi.isVector(isel);
                if (part_size > @as(@TypeOf(part_size), if (part_is_vector) 16 else 8)) {
                    if (!opts.split) return false;
                    var subpart_it = root_vi.field(root_ty, opts.offset - root_offset, splitSize(isel, root_ty, part_size));
                    _ = subpart_it.next(isel) catch |err| switch (err) {
                        error.OutOfMemory, error.AlreadyReported => |e| return e,
                        error.Canceled => |e| return e,
                        error.PartBudgetExceeded, error.PartStraddle => |e| return isel.fail(
                            "load of {f} cannot decompose its {d}-byte register part at byte {d}: {s}",
                            .{ isel.fmtType(root_ty), part_size, opts.offset - root_offset, @errorName(e) },
                        ),
                    };
                    part_it = vi.parts(isel);
                    assert(part_it.only() == null);
                    break :only;
                }
                const part_ra = if (try part_vi.defReg(isel)) |part_ra|
                    part_ra
                else if (opts.@"volatile")
                    .zr
                else
                    return false;
                const part_lock: RegLock = switch (part_ra) {
                    else => isel.lockReg(part_ra),
                    .zr => .empty,
                };
                defer switch (opts.expected_live_registers.get(part_ra)) {
                    _ => {},
                    .allocating => unreachable,
                    .free => part_lock.unlock(isel),
                };
                if (opts.wrap) |int_info| switch (int_info.bits) {
                    else => unreachable,
                    1...7, 9...15, 17...31 => |bits| try isel.emit(switch (int_info.signedness) {
                        .signed => .sbfm(part_ra.w(), part_ra.w(), .{
                            .N = .word,
                            .immr = 0,
                            .imms = @intCast(bits - 1),
                        }),
                        .unsigned => .ubfm(part_ra.w(), part_ra.w(), .{
                            .N = .word,
                            .immr = 0,
                            .imms = @intCast(bits - 1),
                        }),
                    }),
                    8, 16, 32 => {},
                    33...63 => |bits| try isel.emit(switch (int_info.signedness) {
                        .signed => .sbfm(part_ra.x(), part_ra.x(), .{
                            .N = .doubleword,
                            .immr = 0,
                            .imms = @intCast(bits - 1),
                        }),
                        .unsigned => .ubfm(part_ra.x(), part_ra.x(), .{
                            .N = .doubleword,
                            .immr = 0,
                            .imms = @intCast(bits - 1),
                        }),
                    }),
                    64 => {},
                };
                try isel.loadReg(part_ra, part_size, part_vi.signedness(isel), base_ra, opts.offset);
                return true;
            }
            var used = false;
            while (part_it.next()) |part_vi| used |= try part_vi.load(isel, root_ty, base_ra, .{
                .root_vi = root_vi,
                .root_offset = root_offset,
                .offset = opts.offset + part_vi.get(isel).offset_from_parent,
                .@"volatile" = opts.@"volatile",
                .split = opts.split,
                .wrap = switch (part_it.remaining) {
                    else => null,
                    0 => if (opts.wrap) |wrap| .{
                        .signedness = wrap.signedness,
                        .bits = @intCast(wrap.bits - 8 * part_vi.position(isel)[0]),
                    } else null,
                },
                .expected_live_registers = opts.expected_live_registers,
            });
            return used;
        }

        fn store(
            vi: Value.Index,
            isel: *Select,
            root_ty: ZigType,
            base_ra: Register.Alias,
            opts: MemoryAccessOptions,
        ) !void {
            const root_vi: Value.Index, const root_offset: u64 = switch (opts.root_vi) {
                _ => |root_vi| .{ root_vi, opts.root_offset },
                .allocating => unreachable,
                .free => .{ vi, opts.offset },
            };
            var part_it = vi.parts(isel);
            if (part_it.only()) |part_vi| only: {
                const part_size = part_vi.size(isel);
                const part_is_vector = part_vi.isVector(isel);
                if (part_size > @as(@TypeOf(part_size), if (part_is_vector) 16 else 8)) {
                    if (!opts.split) return;
                    var subpart_it = root_vi.field(root_ty, opts.offset - root_offset, splitSize(isel, root_ty, part_size));
                    _ = subpart_it.next(isel) catch |err| switch (err) {
                        error.OutOfMemory, error.AlreadyReported => |e| return e,
                        error.Canceled => |e| return e,
                        error.PartBudgetExceeded, error.PartStraddle => |e| return isel.fail(
                            "store of {f} cannot decompose its {d}-byte register part at byte {d}: {s}",
                            .{ isel.fmtType(root_ty), part_size, opts.offset - root_offset, @errorName(e) },
                        ),
                    };
                    part_it = vi.parts(isel);
                    assert(part_it.only() == null);
                    break :only;
                }
                const part_mat = try part_vi.matReg(isel);
                try isel.storeReg(part_mat.ra, part_size, base_ra, opts.offset);
                return part_mat.finish(isel);
            }
            while (part_it.next()) |part_vi| try part_vi.store(isel, root_ty, base_ra, .{
                .root_vi = root_vi,
                .root_offset = root_offset,
                .offset = opts.offset + part_vi.get(isel).offset_from_parent,
                .@"volatile" = opts.@"volatile",
                .split = opts.split,
                .wrap = switch (part_it.remaining) {
                    else => null,
                    0 => if (opts.wrap) |wrap| .{
                        .signedness = wrap.signedness,
                        .bits = @intCast(wrap.bits - 8 * part_vi.position(isel)[0]),
                    } else null,
                },
                .expected_live_registers = opts.expected_live_registers,
            });
        }

        fn mat(vi: Value.Index, isel: *Select) !void {
            if (false) {
                var part_it: Value.PartIterator = if (vi.size(isel) > 8) vi.parts(isel) else .initOne(vi);
                if (part_it.only()) |part_vi| only: {
                    const mat_ra = mat_ra: {
                        if (part_vi.register(isel)) |mat_ra| {
                            part_vi.get(isel).location_payload.small.register = .zr;
                            const live_vi = isel.live_registers.getPtr(mat_ra);
                            assert(live_vi.* == part_vi);
                            live_vi.* = .allocating;
                            break :mat_ra mat_ra;
                        }
                        if (part_vi.hint(isel)) |hint_ra| {
                            const live_vi = isel.live_registers.getPtr(hint_ra);
                            if (live_vi.* == .free) {
                                live_vi.* = .allocating;
                                isel.saved_registers.insert(hint_ra);
                                break :mat_ra hint_ra;
                            }
                        }
                        const part_size = part_vi.size(isel);
                        const part_is_vector = part_vi.isVector(isel);
                        if (part_size <= @as(@TypeOf(part_size), if (part_is_vector) 16 else 8))
                            switch (if (part_is_vector) isel.tryAllocVecReg() else isel.tryAllocIntReg()) {
                                .allocated => |ra| break :mat_ra ra,
                                .fill_candidate, .out_of_registers => {},
                            };
                        _, const parent_vi = vi.valueParent(isel);
                        switch (parent_vi.parent(isel)) {
                            .unallocated => parent_vi.setParent(isel, .{ .stack_slot = parent_vi.allocStackSlot(isel) }),
                            else => {},
                        }
                        break :only;
                    };
                    assert(isel.live_registers.get(mat_ra) == .allocating);
                    try Value.Materialize.finish(.{ .vi = part_vi, .ra = mat_ra }, isel);
                } else while (part_it.next()) |part_vi| try part_vi.mat(isel);
            } else {
                _, const parent_vi = vi.valueParent(isel);
                switch (parent_vi.parent(isel)) {
                    .unallocated => parent_vi.setParent(isel, .{ .stack_slot = parent_vi.allocStackSlot(isel) }),
                    else => {},
                }
            }
        }

        fn matReg(vi: Value.Index, isel: *Select) !Value.Materialize {
            const mat_ra = mat_ra: {
                if (vi.register(isel)) |mat_ra| {
                    vi.get(isel).location_payload.small.register = .zr;
                    const live_vi = isel.live_registers.getPtr(mat_ra);
                    assert(live_vi.* == vi);
                    live_vi.* = .allocating;
                    break :mat_ra mat_ra;
                }
                if (vi.hint(isel)) |hint_ra| {
                    const live_vi = isel.live_registers.getPtr(hint_ra);
                    if (live_vi.* == .free) {
                        live_vi.* = .allocating;
                        isel.saved_registers.insert(hint_ra);
                        break :mat_ra hint_ra;
                    }
                }
                break :mat_ra if (vi.isVector(isel)) try isel.allocVecReg() else try isel.allocIntReg();
            };
            assert(isel.live_registers.get(mat_ra) == .allocating);
            return .{ .vi = vi, .ra = mat_ra };
        }

        fn defAddr(
            def_vi: Value.Index,
            isel: *Select,
            root_ty: ZigType,
            opts: struct {
                root_vi: Value.Index = .free,
                wrap: ?std.lang.Type.Int = null,
                expected_live_registers: *const LiveRegisters = &.initFill(.free),
            },
        ) !?void {
            if (!def_vi.isUsed(isel)) return null;
            const offset_from_parent: i65, const parent_vi = def_vi.valueParent(isel);
            const stack_slot, const allocated = switch (parent_vi.parent(isel)) {
                .unallocated => .{ parent_vi.allocStackSlot(isel), true },
                .stack_slot => |stack_slot| .{ stack_slot, false },
                else => unreachable,
            };
            const outer_returned_slot = isel.returned_slot;
            if (allocated) isel.returned_slot = .{ .vi = parent_vi, .slot = stack_slot };
            defer isel.returned_slot = outer_returned_slot;
            _ = try def_vi.load(isel, root_ty, stack_slot.base, .{
                .root_vi = opts.root_vi,
                .offset = @intCast(stack_slot.offset + offset_from_parent),
                .split = false,
                .wrap = opts.wrap,
                .expected_live_registers = opts.expected_live_registers,
            });
            if (allocated) switch (parent_vi.parent(isel)) {
                .unallocated => parent_vi.setParent(isel, .{ .stack_slot = stack_slot }),
                // A part that had to leave its register during the load has already set it.
                .stack_slot => |set_slot| assert(std.meta.eql(set_slot, stack_slot)),
                else => unreachable,
            };
        }

        fn defReg(def_vi: Value.Index, isel: *Select) !?Register.Alias {
            // A value above `def_vi` can live in a register as a whole (a use took all of it: a `ret` or
            // an argument in one register) while it is defined part by part. Its register is assembled
            // from its parts before any of them is defined here.
            //
            // This used to happen only when no register had been met below that value. When the part
            // being defined had a register of its own as well (another use read just that part: the
            // error of an `error{..}!?u8` that an early `return value` also returns whole in x0), the
            // whole value's register replaced the part's: the part was defined into the register of the
            // whole value, its own register was never defined and no other part reached the whole.
            distribute: while (true) {
                var vi = def_vi;
                const ra = while (true) switch (vi.parent(isel)) {
                    .value => |parent_vi| {
                        vi = parent_vi;
                        if (vi.register(isel)) |ra| break ra;
                    },
                    .unallocated, .stack_slot, .address, .constant => break :distribute,
                };
                vi.get(isel).location_payload.small.register = .zr;
                const live_vi = isel.live_registers.getPtr(ra);
                assert(live_vi.* == vi);
                var part_it = vi.parts(isel);
                assert(part_it.only() == null);

                // The first part takes over the register when it starts the value and has no
                // register yet; the other parts are inserted into it. Otherwise every part is
                // inserted, and the register is free before the first insert.
                const first_part_vi = part_it.next().?;
                if (first_part_vi.get(isel).offset_from_parent == 0 and first_part_vi.register(isel) == null) {
                    first_part_vi.get(isel).location_payload.small.register = ra;
                    live_vi.* = first_part_vi;
                } else {
                    live_vi.* = .allocating;
                    part_it = vi.parts(isel);
                }

                const vi_size = vi.size(isel);
                while (part_it.next()) |part_vi| {
                    const part_offset, const part_size = part_vi.position(isel);
                    const part_mat = try part_vi.matReg(isel);
                    try isel.emit(if (part_vi.isVector(isel)) emit: {
                        // A vector part that fully covers the value is a
                        // whole-register move. A vector part that covers
                        // only a sub-range (e.g. each 8-byte half of a
                        // 16-byte f128 in a Q register) is inserted into
                        // its lane with INS <Vd>.<T>[i], <Vn>.<T>[0].
                        if (part_offset != 0 or part_size != vi_size) {
                            assert(part_size == 2 or part_size == 4 or part_size == 8);
                            assert(part_offset % part_size == 0);
                            const lane = @divExact(part_offset, part_size);
                            break :emit switch (part_size) {
                                else => unreachable,
                                2 => .ins(ra.@"h[]"(@intCast(lane)), part_mat.ra.@"h[]"(0)),
                                4 => .ins(ra.@"s[]"(@intCast(lane)), part_mat.ra.@"s[]"(0)),
                                8 => .ins(ra.@"d[]"(@intCast(lane)), part_mat.ra.@"d[]"(0)),
                            };
                        }
                        break :emit switch (vi_size) {
                            else => unreachable,
                            2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                                .fmov(ra.h(), .{ .register = part_mat.ra.h() })
                            else
                                .dup(ra.h(), part_mat.ra.@"h[]"(0)),
                            4 => .fmov(ra.s(), .{ .register = part_mat.ra.s() }),
                            8 => .fmov(ra.d(), .{ .register = part_mat.ra.d() }),
                            16 => .orr(ra.@"16b"(), part_mat.ra.@"16b"(), .{ .register = part_mat.ra.@"16b"() }),
                        };
                    } else switch (vi_size) {
                        else => unreachable,
                        1...4 => .bfm(ra.w(), part_mat.ra.w(), .{
                            .N = .word,
                            .immr = @as(u5, @truncate(32 - 8 * part_offset)),
                            .imms = @intCast(8 * part_size - 1),
                        }),
                        5...8 => .bfm(ra.x(), part_mat.ra.x(), .{
                            .N = .doubleword,
                            .immr = @as(u6, @truncate(64 - 8 * part_offset)),
                            .imms = @intCast(8 * part_size - 1),
                        }),
                    });
                    try part_mat.finish(isel);
                }
                if (live_vi.* == .allocating) live_vi.* = .free;
            }
            var vi = def_vi;
            var offset: i65 = 0;
            var def_ra: ?Register.Alias = null;
            while (true) {
                if (vi.register(isel)) |ra| {
                    vi.get(isel).location_payload.small.register = .zr;
                    const live_vi = isel.live_registers.getPtr(ra);
                    assert(live_vi.* == vi);
                    live_vi.* = .free;
                    def_ra = ra;
                }
                offset += vi.get(isel).offset_from_parent;
                switch (vi.parent(isel)) {
                    // Only a value that is computed here can be defined. `unreachable` is undefined behavior
                    // in the release compiler: it read the constant's index as a stack slot and stored
                    // through a garbage base register (panicking as "vector alias used as general register").
                    .address => return isel.fail("cannot define a part of an indirect value", .{}),
                    .constant => return isel.fail("cannot define a part of a constant", .{}),
                    .unallocated => return def_ra,
                    .stack_slot => |stack_slot| {
                        offset += stack_slot.offset;
                        const def_is_vector = def_vi.isVector(isel);
                        const ra = def_ra orelse if (def_is_vector) try isel.allocVecReg() else try isel.allocIntReg();
                        defer if (def_ra == null) isel.freeReg(ra);
                        // The value's register was freed above, but the store still reads it: a slot
                        // past the store's immediate range takes a scratch address register, which
                        // must not be this one (`add x9, sp, #off; strb w9, [x9]` stored the
                        // address's low byte instead of the value).
                        if (def_ra) |held| isel.live_registers.getPtr(held).* = .allocating;
                        defer if (def_ra) |held| {
                            isel.live_registers.getPtr(held).* = .free;
                        };
                        try isel.storeReg(ra, def_vi.size(isel), stack_slot.base, offset);
                        return ra;
                    },
                    .value => |parent_vi| vi = parent_vi,
                }
            }
        }

        pub fn defUndef(def_vi: Value.Index, isel: *Select, root_ty: ZigType, opts: struct {
            root_vi: Value.Index = .free,
            offset: u64 = 0,
            split: bool = true,
        }) !void {
            const root_vi = switch (opts.root_vi) {
                _ => |root_vi| root_vi,
                .allocating => unreachable,
                .free => def_vi,
            };
            var part_it = def_vi.parts(isel);
            if (part_it.only()) |part_vi| only: {
                const part_size = part_vi.size(isel);
                const part_is_vector = part_vi.isVector(isel);
                if (part_size > @as(@TypeOf(part_size), if (part_is_vector) 16 else 8)) {
                    if (!opts.split) return;
                    var subpart_it = root_vi.field(root_ty, opts.offset, part_size - 1);
                    _ = subpart_it.next(isel) catch |err| switch (err) {
                        error.OutOfMemory, error.AlreadyReported => |e| return e,
                        error.Canceled => |e| return e,
                        // Undefined wide storage need not be split or poisoned
                        // byte-by-byte. Its address supplies any future uses.
                        error.PartBudgetExceeded, error.PartStraddle => {
                            _ = try part_vi.defAddr(isel, root_ty, .{ .root_vi = root_vi });
                            return;
                        },
                    };
                    part_it = def_vi.parts(isel);
                    assert(part_it.only() == null);
                    break :only;
                }
                return if (try part_vi.defReg(isel)) |part_ra| try isel.emit(if (part_is_vector)
                    .movi(switch (part_size) {
                        else => unreachable,
                        1...8 => part_ra.@"8b"(),
                        9...16 => part_ra.@"16b"(),
                    }, 0xaa, .{ .lsl = 0 })
                else switch (part_size) {
                    else => unreachable,
                    1...4 => .orr(part_ra.w(), .wzr, .{ .immediate = .{
                        .N = .word,
                        .immr = 0b000001,
                        .imms = 0b111100,
                    } }),
                    5...8 => .orr(part_ra.x(), .xzr, .{ .immediate = .{
                        .N = .word,
                        .immr = 0b000001,
                        .imms = 0b111100,
                    } }),
                });
            }
            while (part_it.next()) |part_vi| try part_vi.defUndef(isel, root_ty, .{
                .root_vi = root_vi,
            });
        }

        pub fn liveIn(
            vi: Value.Index,
            isel: *Select,
            src_ra: Register.Alias,
            expected_live_registers: *const LiveRegisters,
        ) !void {
            const src_live_vi = isel.live_registers.getPtr(src_ra);
            if (vi.register(isel)) |dst_ra| {
                const dst_live_vi = isel.live_registers.getPtr(dst_ra);
                assert(dst_live_vi.* == vi);
                if (dst_ra == src_ra) {
                    src_live_vi.* = .allocating;
                    return;
                }
                dst_live_vi.* = .allocating;
                if (try isel.fill(src_ra)) {
                    assert(src_live_vi.* == .free);
                    src_live_vi.* = .allocating;
                }
                assert(src_live_vi.* == .allocating);
                try isel.emit(switch (dst_ra.isVector()) {
                    false => switch (src_ra.isVector()) {
                        false => switch (vi.size(isel)) {
                            else => unreachable,
                            1...4 => .orr(dst_ra.w(), .wzr, .{ .register = src_ra.w() }),
                            5...8 => .orr(dst_ra.x(), .xzr, .{ .register = src_ra.x() }),
                        },
                        true => switch (vi.size(isel)) {
                            else => unreachable,
                            2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                                .fmov(dst_ra.w(), .{ .register = src_ra.h() })
                            else
                                .umov(dst_ra.w(), src_ra.@"h[]"(0)),
                            4 => .fmov(dst_ra.w(), .{ .register = src_ra.s() }),
                            8 => .fmov(dst_ra.x(), .{ .register = src_ra.d() }),
                        },
                    },
                    true => switch (src_ra.isVector()) {
                        false => size: switch (vi.size(isel)) {
                            else => unreachable,
                            2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                                .fmov(dst_ra.h(), .{ .register = src_ra.w() })
                            else
                                continue :size 4,
                            4 => .fmov(dst_ra.s(), .{ .register = src_ra.w() }),
                            8 => .fmov(dst_ra.d(), .{ .register = src_ra.x() }),
                        },
                        true => switch (vi.size(isel)) {
                            else => unreachable,
                            2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                                .fmov(dst_ra.h(), .{ .register = src_ra.h() })
                            else
                                .dup(dst_ra.h(), src_ra.@"h[]"(0)),
                            4 => .fmov(dst_ra.s(), .{ .register = src_ra.s() }),
                            8 => .fmov(dst_ra.d(), .{ .register = src_ra.d() }),
                            16 => .orr(dst_ra.@"16b"(), src_ra.@"16b"(), .{ .register = src_ra.@"16b"() }),
                        },
                    },
                });
                assert(dst_live_vi.* == .allocating);
                dst_live_vi.* = switch (expected_live_registers.get(dst_ra)) {
                    _ => .allocating,
                    .allocating => .allocating,
                    .free => .free,
                };
            } else if (try isel.fill(src_ra)) {
                assert(src_live_vi.* == .free);
                src_live_vi.* = .allocating;
            }
            assert(src_live_vi.* == .allocating);
            vi.get(isel).location_payload.small.register = src_ra;
        }

        pub fn defLiveIn(
            vi: Value.Index,
            isel: *Select,
            src_ra: Register.Alias,
            expected_live_registers: *const LiveRegisters,
        ) !void {
            try vi.liveIn(isel, src_ra, expected_live_registers);
            const offset_from_parent, const parent_vi = vi.valueParent(isel);
            switch (parent_vi.parent(isel)) {
                .unallocated => {},
                .stack_slot => |stack_slot| if (stack_slot.base != Register.Alias.fp) try isel.storeReg(
                    src_ra,
                    vi.size(isel),
                    stack_slot.base,
                    @as(i65, stack_slot.offset) + offset_from_parent,
                ),
                else => unreachable,
            }
            try vi.spillReg(isel, src_ra, 0, expected_live_registers);
        }

        fn spillReg(
            vi: Value.Index,
            isel: *Select,
            src_ra: Register.Alias,
            start_offset: u64,
            expected_live_registers: *const LiveRegisters,
        ) !void {
            assert(isel.live_registers.get(src_ra) == .allocating);
            var part_it = vi.parts(isel);
            if (part_it.only()) |part_vi| {
                const dst_ra = part_vi.register(isel) orelse return;
                if (dst_ra == src_ra) return;
                const part_size = part_vi.size(isel);
                const part_ra = if (part_vi.isVector(isel)) try isel.allocIntReg() else dst_ra;
                defer if (part_ra != dst_ra) isel.freeReg(part_ra);
                if (part_ra != dst_ra) try isel.emit(part_size: switch (part_size) {
                    else => unreachable,
                    2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                        .fmov(dst_ra.h(), .{ .register = part_ra.w() })
                    else
                        continue :part_size 4,
                    4 => .fmov(dst_ra.s(), .{ .register = part_ra.w() }),
                    8 => .fmov(dst_ra.d(), .{ .register = part_ra.x() }),
                });
                try isel.emit(switch (start_offset + part_size) {
                    else => unreachable,
                    1...4 => |end_offset| switch (part_vi.signedness(isel)) {
                        .signed => .sbfm(part_ra.w(), src_ra.w(), .{
                            .N = .word,
                            .immr = @intCast(8 * start_offset),
                            .imms = @intCast(8 * end_offset - 1),
                        }),
                        .unsigned => .ubfm(part_ra.w(), src_ra.w(), .{
                            .N = .word,
                            .immr = @intCast(8 * start_offset),
                            .imms = @intCast(8 * end_offset - 1),
                        }),
                    },
                    5...8 => |end_offset| switch (part_vi.signedness(isel)) {
                        .signed => .sbfm(part_ra.x(), src_ra.x(), .{
                            .N = .doubleword,
                            .immr = @intCast(8 * start_offset),
                            .imms = @intCast(8 * end_offset - 1),
                        }),
                        .unsigned => .ubfm(part_ra.x(), src_ra.x(), .{
                            .N = .doubleword,
                            .immr = @intCast(8 * start_offset),
                            .imms = @intCast(8 * end_offset - 1),
                        }),
                    },
                });
                const value_ra = &part_vi.get(isel).location_payload.small.register;
                assert(value_ra.* == dst_ra);
                value_ra.* = .zr;
                const dst_live_vi = isel.live_registers.getPtr(dst_ra);
                assert(dst_live_vi.* == part_vi);
                dst_live_vi.* = switch (expected_live_registers.get(dst_ra)) {
                    _ => .allocating,
                    .allocating => unreachable,
                    .free => .free,
                };
            } else while (part_it.next()) |part_vi| try part_vi.spillReg(
                isel,
                src_ra,
                start_offset + part_vi.get(isel).offset_from_parent,
                expected_live_registers,
            );
        }

        /// Like `liveOut`, for a region of `vi` that is not a single part of it: `ra` receives the `size`
        /// bytes at `offset` of `vi`, loaded from its memory image. Every part of `vi` stores itself to
        /// that image when it is defined, because taking the address gives `vi` a stack slot.
        fn liveOutRegion(
            vi: Value.Index,
            isel: *Select,
            offset: u64,
            region_size: u64,
            region_signedness: std.lang.Signedness,
            ra: Register.Alias,
        ) !void {
            const fill_ok = try isel.fill(ra);
            assert(fill_ok);
            const live_vi = isel.live_registers.getPtr(ra);
            assert(live_vi.* == .free);
            live_vi.* = .allocating;
            const addr_ra = try isel.allocIntReg();
            defer isel.freeReg(addr_ra);
            try isel.loadReg(ra, region_size, region_signedness, addr_ra, 0);
            try vi.address(isel, offset, addr_ra);
            live_vi.* = .free;
        }

        fn liveOut(vi: Value.Index, isel: *Select, ra: Register.Alias) !void {
            assert(try isel.fill(ra));
            const live_vi = isel.live_registers.getPtr(ra);
            assert(live_vi.* == .free);
            live_vi.* = .allocating;
            try Value.Materialize.finish(.{ .vi = vi, .ra = ra }, isel);
        }

        fn allocStackSlot(vi: Value.Index, isel: *Select) Value.Indirect {
            if (isel.returned_slot) |returned| if (returned.vi == vi) return returned.slot;
            const offset = vi.alignment(isel).forward(isel.stack_size);
            isel.stack_size = @intCast(offset + vi.size(isel));
            tracking_log.debug("${d} -> [sp, #0x{x}]", .{ @backingInt(vi), @abs(offset) });
            return .{
                .base = .sp,
                .offset = @intCast(offset),
            };
        }

        fn address(initial_vi: Value.Index, isel: *Select, initial_offset: u64, ptr_ra: Register.Alias) !void {
            var vi = initial_vi;
            var offset: i65 = vi.get(isel).offset_from_parent + initial_offset;
            parent: switch (vi.parent(isel)) {
                .unallocated => {
                    const stack_slot = vi.allocStackSlot(isel);
                    vi.setParent(isel, .{ .stack_slot = stack_slot });
                    continue :parent .{ .stack_slot = stack_slot };
                },
                .stack_slot => |stack_slot| {
                    offset += stack_slot.offset;
                    try isel.addressFrom(ptr_ra, stack_slot.base, offset);
                },
                .address => |address_vi| {
                    // The value is behind a pointer (an argument passed by reference): `ptr_ra` receives
                    // that pointer plus the offset. `ptr_ra` belongs to the caller (a scratch register it
                    // allocated and frees, or a parameter register it reserves afterwards), so the pointer
                    // is used from a register of its own.
                    //
                    // This was `address_vi.liveOut(isel, ptr_ra)`, which makes the pointer live in
                    // `ptr_ra` from here back to its definition and expects `ptr_ra` to be free. With a
                    // scratch register the caller freed it right after: the pointer stayed assigned to a
                    // register that the code before it was free to reuse, and the value was then read
                    // through whatever that code left there (`start != null` on a `?Tuples` parameter read
                    // the flag byte through a loop index: RAMSQL's joins returned one empty tuple). The
                    // offset was also dropped, so only the first bytes of such a value were addressable.
                    const address_mat = try address_vi.matReg(isel);
                    if (offset != 0 or address_mat.ra != ptr_ra) try isel.addressFrom(ptr_ra, address_mat.ra, offset);
                    try address_mat.finish(isel);
                },
                .value => |parent_vi| {
                    vi = parent_vi;
                    offset += vi.get(isel).offset_from_parent;
                    continue :parent vi.parent(isel);
                },
                .constant => |constant| {
                    const pt = isel.pt;
                    const zcu = pt.zcu;
                    switch (true) {
                        false => {
                            try isel.uav_relocs.append(zcu.gpa, .{
                                .uav = .{
                                    .val = constant.toIntern(),
                                    .orig_ty = (try pt.singleConstPtrType(constant.typeOf(zcu))).toIntern(),
                                },
                                .reloc = .{
                                    .label = @intCast(isel.instructions.items.len),
                                    .addend = @intCast(offset),
                                },
                            });
                            try isel.emit(.adr(ptr_ra.x(), 0));
                        },
                        true => {
                            try isel.uav_relocs.append(zcu.gpa, .{
                                .uav = .{
                                    .val = constant.toIntern(),
                                    .orig_ty = (try pt.singleConstPtrType(constant.typeOf(zcu))).toIntern(),
                                },
                                .reloc = .{
                                    .label = @intCast(isel.instructions.items.len),
                                    .addend = @intCast(offset),
                                },
                            });
                            try isel.emit(.add(ptr_ra.x(), ptr_ra.x(), .{ .immediate = 0 }));
                            try isel.uav_relocs.append(zcu.gpa, .{
                                .uav = .{
                                    .val = constant.toIntern(),
                                    .orig_ty = (try pt.singleConstPtrType(constant.typeOf(zcu))).toIntern(),
                                },
                                .reloc = .{
                                    .label = @intCast(isel.instructions.items.len),
                                    .addend = @intCast(offset),
                                },
                            });
                            try isel.emit(.adrp(ptr_ra.x(), 0));
                        },
                    }
                },
            }
        }
    };

    pub const PartIterator = struct {
        vi: Value.Index,
        remaining: Value.PartsLen,

        fn initOne(vi: Value.Index) PartIterator {
            return .{ .vi = vi, .remaining = 1 };
        }

        pub fn next(it: *PartIterator) ?Value.Index {
            if (it.remaining == 0) return null;
            it.remaining -= 1;
            defer it.vi = @fromBackingInt(@intCast(@backingInt(it.vi) + 1));
            return it.vi;
        }

        pub fn peek(it: PartIterator) ?Value.Index {
            var it_mut = it;
            return it_mut.next();
        }

        pub fn only(it: PartIterator) ?Value.Index {
            return if (it.remaining == 1) it.vi else null;
        }
    };

    const FieldPartIterator = struct {
        vi: Value.Index,
        ty: ZigType,
        field_offset: u64,
        field_size: u64,
        next_offset: u64,

        /// `error.PartStraddle` means the request starts inside a leaf that cannot be split so that a part
        /// begins exactly at the request start (a strict sub-range of a register-sized integer or pointer
        /// leaf), or in padding that no part covers (after the has-value flag of an optional, between
        /// fields). Callers either fall back to memory (`Value.copyAdvanced`) or report a diagnostic (`only`).
        fn next(it: *FieldPartIterator, isel: *Select) !?struct { offset: u64, vi: Value.Index } {
            const next_offset = it.next_offset;
            const next_part_size = it.field_size - next_offset;
            if (next_part_size == 0) return null;
            var next_part_offset = it.field_offset + next_offset;

            const zcu = isel.pt.zcu;
            const ip = &zcu.intern_pool;
            var vi = it.vi;
            var ty = it.ty;
            var ty_size = vi.size(isel);
            assert(ty_size == ty.abiSize(zcu));
            var offset: u64 = 0;
            var size = ty_size;
            assert(next_part_offset + next_part_size <= size);
            // AAPCS64 passes and returns a floating-point field in a general register unless the whole
            // aggregate is a homogeneous floating-point aggregate (or too large to be passed in registers
            // at all). Parts of such aggregates must therefore be general-register parts: giving an
            // `error{..}!f32` a vector payload part conflicts with the general register that holds the
            // whole value. Float values move in and out of those parts with fmov.
            const parts_may_be_vector = ty_size > 16 or
                ((ty_size > 8 or std.math.isPowerOfTwo(ty_size)) and
                    CallAbiIterator.homogeneousAggregateBaseType(zcu, ty.toIntern()) != null);
            // Every iteration either descends into a smaller part or splits the current leaf, so the
            // loop is bounded by the nesting depth. Asserts are compiled out of the release compiler,
            // so a no-progress cycle must be reported here rather than assumed away.
            var steps: u32 = 0;
            while (next_part_offset > 0 or next_part_size < size) {
                steps += 1;
                if (steps > 4096) return isel.fail("Value.FieldPartIterator.next({f}) made no progress", .{isel.fmtType(ty)});
                const part_vi = vi.partAtOffset(isel, next_part_offset);
                if (part_vi != vi) {
                    const part_offset, const part_size = part_vi.position(isel);
                    // Parts need not cover a value: the padding after the has-value flag of an optional
                    // and the padding between fields have none, and `partAtOffset` then answers with the
                    // part before the position. Descending into that part served the request from bytes
                    // the part does not hold. An assert guarded this, but asserts are compiled out of the
                    // release compiler: the position then lay outside the part, and what happened next
                    // depended on the type the walk had last seen.
                    if (next_part_offset < part_offset or next_part_offset - part_offset >= part_size)
                        return error.PartStraddle;
                    vi = part_vi;
                    size = part_size;
                    offset += part_offset;
                    next_part_offset -= part_offset;
                    continue;
                }
                try isel.values.ensureUnusedCapacity(zcu.gpa, Value.max_parts);
                type_key: switch (ip.indexToKey(ty.toIntern())) {
                    else => return isel.fail("Value.FieldPartIterator.next({f})", .{isel.fmtType(ty)}),
                    .int_type => |int_type| switch (int_type.bits) {
                        0 => unreachable,
                        // A strict sub-range of a register-sized integer leaf cannot be split further.
                        1...64 => return error.PartStraddle,
                        65...wide_int_max_bits => |bits| if (offset == 0 and size == ty_size) {
                            const parts_len = @divCeil(bits, 64);
                            vi.setParts(isel, @intCast(parts_len));
                            for (0..parts_len) |part_index| _ = vi.addPart(isel, 8 * part_index, 8);
                        } else return error.PartStraddle,
                        // Wider integers have no register parts: like a large array they stay in
                        // memory, and their operations are big-integer helper calls on addresses.
                        else => return error.PartBudgetExceeded,
                    },
                    // A vector of at most 16 bytes is one register leaf (a SIMD register for 8 and 16 bytes,
                    // see `use`). Larger ones split into 8 byte general register parts by their bytes, like
                    // a wide integer, and above `Value.max_parts` parts they stay in memory.
                    .vector_type => if (ty_size <= 16) return error.PartStraddle else if (offset == 0 and size == ty_size) {
                        const parts_len = @divCeil(ty_size, 8);
                        if (parts_len > Value.max_parts) return error.PartBudgetExceeded;
                        vi.setParts(isel, @intCast(parts_len));
                        for (0..@intCast(parts_len)) |part_index| _ = vi.addPart(isel, 8 * part_index, @min(8, ty_size - 8 * part_index));
                    } else return error.PartStraddle,
                    .ptr_type => |ptr_type| switch (ptr_type.flags.size) {
                        .one, .many, .c => return error.PartStraddle,
                        .slice => if (offset == 0 and size == ty_size) {
                            vi.setParts(isel, 2);
                            _ = vi.addPart(isel, 0, 8);
                            _ = vi.addPart(isel, 8, 8);
                        } else return error.PartStraddle,
                    },
                    .opt_type => |child_type| if (ty.optionalReprIsPayload(zcu)) continue :type_key ip.indexToKey(child_type) else {
                        // Optional layout (non-payload repr) is `payload` (child_size
                        // bytes) followed by a one-byte has-value flag. `offset` is the
                        // byte position of the current `vi` region within the optional, so
                        // the payload occupies `[0, child_size)` and the flag `[child_size]`
                        // in optional-relative coordinates.
                        const child_ty: ZigType = .fromInterned(child_type);
                        const child_size = child_ty.abiSize(zcu);
                        if (offset == 0 and size == child_size) {
                            // The whole payload region: decompose it by the child's layout.
                            ty = child_ty;
                            ty_size = child_size;
                            continue :type_key ip.indexToKey(child_type);
                        }
                        // An optional whose payload fits in a single general register has
                        // a clean register decomposition: payload `[0, child_size)`, the
                        // 1-byte has-value flag `[child_size, 1)`, and any trailing
                        // alignment padding `[child_size + 1, ...)`. The payload part
                        // recurses into the child; the flag is a 1-byte leaf; the padding
                        // is a leaf that is never read (so never materialized). Only split
                        // the whole value at offset 0.
                        if (child_size <= 8 and offset == 0 and size == ty_size) {
                            // Two parts only — payload and flag — matching the ABI
                            // decomposition `it.integers(.{child_size, 1})`. Trailing
                            // alignment padding is intentionally left uncovered (no part)
                            // so it is never materialized into a register.
                            vi.setParts(isel, 2);
                            _ = vi.addPart(isel, 0, child_size);
                            _ = vi.addPart(isel, child_size, 1);
                            break :type_key;
                        }
                        // A request that lies entirely within a larger payload is served by
                        // splitting off the payload region so it can recurse into the child;
                        // the trailing flag/padding tail is created but never materialized.
                        if (offset == 0 and size == ty_size and
                            next_part_offset + next_part_size <= child_size)
                        {
                            vi.setParts(isel, 2);
                            _ = vi.addPart(isel, 0, child_size);
                            _ = vi.addPart(isel, child_size, ty_size - child_size);
                            break :type_key;
                        }
                        // The flag or the whole of a large optional has no clean register
                        // form: report `PartBudgetExceeded` so callers address the optional
                        // in memory (the flag is loaded/stored directly, and the ABI passes
                        // such optionals indirectly).
                        return error.PartBudgetExceeded;
                    },
                    .array_type => |array_type| {
                        const min_part_log2_stride: u5 = if (size > 16) 4 else if (size > 8) 3 else 0;
                        const array_len = array_type.lenIncludingSentinel();
                        if (array_len > Value.max_parts and
                            (@divCeil(size, @as(u64, 1) << min_part_log2_stride)) > Value.max_parts)
                            return error.PartBudgetExceeded;
                        const alignment = vi.alignment(isel);
                        const Part = struct { offset: u64, size: u64, clipped: bool };
                        var parts: [Value.max_parts]Part = undefined;
                        var parts_len: Value.PartsLen = 0;
                        const elem_ty: ZigType = .fromInterned(array_type.child);
                        const elem_size = elem_ty.abiSize(zcu);
                        const elem_signedness = if (ty.isAbiInt(zcu)) elem_signedness: {
                            const elem_int_info = elem_ty.intInfo(zcu);
                            break :elem_signedness if (elem_int_info.bits <= 16) elem_int_info.signedness else null;
                        } else null;
                        const elem_is_vector = parts_may_be_vector and elem_size <= 16 and
                            CallAbiIterator.fitsVectorRegister(zcu, elem_ty);
                        var elem_end: u64 = 0;
                        for (0..@intCast(array_len)) |_| {
                            const elem_begin = elem_end;
                            if (elem_begin >= offset + size) break;
                            elem_end = elem_begin + elem_size;
                            if (elem_end <= offset) continue;
                            if (offset >= elem_begin and offset + size <= elem_begin + elem_size) {
                                ty = elem_ty;
                                ty_size = elem_size;
                                offset -= elem_begin;
                                continue :type_key ip.indexToKey(elem_ty.toIntern());
                            }
                            // Clip the element to the region being split (see the field arms below).
                            const part_begin = @max(elem_begin, offset);
                            const part_end = @min(elem_end, offset + size);
                            const elem_clipped = part_begin != elem_begin or part_end != elem_end;
                            if (parts_len > 0) combine: {
                                const prev_part = &parts[parts_len - 1];
                                const combined_size = part_end - prev_part.offset;
                                if (combined_size > @as(u64, 1) << @min(
                                    min_part_log2_stride,
                                    alignment.toLog2Units(),
                                    @ctz(prev_part.offset),
                                )) break :combine;
                                prev_part.size = combined_size;
                                prev_part.clipped = prev_part.clipped or elem_clipped;
                                continue;
                            }
                            if (parts_len == Value.max_parts)
                                return error.PartBudgetExceeded;
                            parts[parts_len] = .{ .offset = part_begin, .size = part_end - part_begin, .clipped = elem_clipped };
                            parts_len += 1;
                        }
                        if (parts_len < 2)
                            return error.PartBudgetExceeded;
                        vi.setParts(isel, parts_len);
                        for (parts[0..parts_len]) |part| {
                            const subpart_vi = vi.addPart(isel, part.offset - offset, part.size);
                            if (!part.clipped) {
                                if (elem_signedness) |signedness| subpart_vi.setSignedness(isel, signedness);
                                if (elem_is_vector) subpart_vi.setIsVector(isel);
                            }
                        }
                    },
                    .anyframe_type => unreachable,
                    .error_union_type => |error_union_type| {
                        const min_part_log2_stride: u5 = if (size > 16) 4 else if (size > 8) 3 else 0;
                        // Only two layout fields are allocated below, regardless
                        // of the payload size. A wide payload remains addressable;
                        // extracting the small error tag must not exhaust parts.
                        const alignment = vi.alignment(isel);
                        const payload_ty: ZigType = .fromInterned(error_union_type.payload_type);
                        const error_set_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                        const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
                        const Part = struct { offset: u64, size: u64, signedness: ?std.lang.Signedness, is_vector: bool };
                        var parts: [2]Part = undefined;
                        var parts_len: Value.PartsLen = 0;
                        var field_end: u64 = 0;
                        for (0..2) |field_index| {
                            const field_ty: ZigType, const field_begin = switch (@as(enum { error_set, payload }, switch (field_index) {
                                0 => if (error_set_offset < payload_offset) .error_set else .payload,
                                1 => if (error_set_offset < payload_offset) .payload else .error_set,
                                else => unreachable,
                            })) {
                                .error_set => .{ .fromInterned(error_union_type.error_set_type), error_set_offset },
                                .payload => .{ payload_ty, payload_offset },
                            };
                            if (field_begin >= offset + size) break;
                            const field_size = field_ty.abiSize(zcu);
                            if (field_size == 0) continue;
                            field_end = field_begin + field_size;
                            if (field_end <= offset) continue;
                            if (offset >= field_begin and offset + size <= field_begin + field_size) {
                                ty = field_ty;
                                ty_size = field_size;
                                offset -= field_begin;
                                continue :type_key ip.indexToKey(field_ty.toIntern());
                            }
                            // Clip the field to the region being split: a region that starts or ends inside a field
                            // (for instance an ABI register part of an error union) must not get a part that sticks
                            // out of it. A clipped field is no longer a vector or signed leaf.
                            const part_begin = @max(field_begin, offset);
                            const part_end = @min(field_end, offset + size);
                            const field_clipped = part_begin != field_begin or part_end != field_end;
                            const field_signedness = if (!field_clipped and field_ty.isAbiInt(zcu)) field_signedness: {
                                const field_int_info = field_ty.intInfo(zcu);
                                break :field_signedness if (field_int_info.bits <= 16) field_int_info.signedness else null;
                            } else null;
                            const field_is_vector = parts_may_be_vector and !field_clipped and field_size <= 16 and
                                CallAbiIterator.fitsVectorRegister(zcu, field_ty);
                            if (parts_len > 0) combine: {
                                const prev_part = &parts[parts_len - 1];
                                const combined_size = part_end - prev_part.offset;
                                if (combined_size > @as(u64, 1) << @min(
                                    min_part_log2_stride,
                                    alignment.toLog2Units(),
                                    @ctz(prev_part.offset),
                                )) break :combine;
                                prev_part.size = combined_size;
                                prev_part.signedness = null;
                                prev_part.is_vector &= field_is_vector;
                                continue;
                            }
                            parts[parts_len] = .{
                                .offset = part_begin,
                                .size = part_end - part_begin,
                                .signedness = field_signedness,
                                .is_vector = field_is_vector,
                            };
                            parts_len += 1;
                        }
                        if (parts_len < 2)
                            return error.PartBudgetExceeded;
                        vi.setParts(isel, parts_len);
                        for (parts[0..parts_len]) |part| {
                            const subpart_vi = vi.addPart(isel, part.offset - offset, part.size);
                            if (part.signedness) |signedness| subpart_vi.setSignedness(isel, signedness);
                            if (part.is_vector) subpart_vi.setIsVector(isel);
                        }
                    },
                    .simple_type => |simple_type| switch (simple_type) {
                        // Like an integer: no part of a vector register is a value of its own.
                        .f16, .f32, .f64, .f128, .c_longdouble => return error.PartStraddle,
                        .f80 => continue :type_key .{ .int_type = .{ .signedness = .unsigned, .bits = 80 } },
                        .usize,
                        .isize,
                        .c_char,
                        .c_short,
                        .c_ushort,
                        .c_int,
                        .c_uint,
                        .c_long,
                        .c_ulong,
                        .c_longlong,
                        .c_ulonglong,
                        => continue :type_key .{ .int_type = ty.intInfo(zcu) },
                        .anyopaque,
                        .void,
                        .type,
                        .comptime_int,
                        .comptime_float,
                        .noreturn,
                        .null,
                        .undefined,
                        .enum_literal,
                        .adhoc_inferred_error_set,
                        .generic_poison,
                        => unreachable,
                        .bool => continue :type_key .{ .int_type = .{ .signedness = .unsigned, .bits = 1 } },
                        .anyerror => continue :type_key .{ .int_type = .{
                            .signedness = .unsigned,
                            .bits = zcu.errorSetBits(),
                        } },
                    },
                    .struct_type => {
                        const loaded_struct = ip.loadStructType(ty.toIntern());
                        switch (loaded_struct.layout) {
                            .auto, .@"extern" => {},
                            .@"bitpack" => continue :type_key .{
                                .int_type = ip.indexToKey(loaded_struct.bitpack_backing_int_type).int_type,
                            },
                        }
                        const min_part_log2_stride: u5 = if (size > 16) 4 else if (size > 8) 3 else 0;
                        if (loaded_struct.field_types.len > Value.max_parts and
                            (@divCeil(size, @as(u64, 1) << min_part_log2_stride)) > Value.max_parts)
                            return error.PartBudgetExceeded;
                        const alignment = vi.alignment(isel);
                        const Part = struct { offset: u64, size: u64, signedness: ?std.lang.Signedness, is_vector: bool };
                        var parts: [Value.max_parts]Part = undefined;
                        var parts_len: Value.PartsLen = 0;
                        var field_end: u64 = 0;
                        var field_it = loaded_struct.iterateRuntimeOrder(ip);
                        while (field_it.next()) |field_index| {
                            const field_ty: ZigType = .fromInterned(loaded_struct.field_types.get(ip)[field_index]);
                            const field_begin = switch (loaded_struct.field_aligns.getOrNone(ip, field_index)) {
                                .none => field_ty.abiAlignment(zcu),
                                else => |field_align| field_align,
                            }.forward(field_end);
                            if (field_begin >= offset + size) break;
                            const field_size = field_ty.abiSize(zcu);
                            field_end = field_begin + field_size;
                            if (field_end <= offset) continue;
                            if (offset >= field_begin and offset + size <= field_begin + field_size) {
                                ty = field_ty;
                                ty_size = field_size;
                                offset -= field_begin;
                                continue :type_key ip.indexToKey(field_ty.toIntern());
                            }
                            // Clip the field to the region being split: a region that starts or ends inside a field
                            // (for instance an ABI register part of an error union) must not get a part that sticks
                            // out of it. A clipped field is no longer a vector or signed leaf.
                            const part_begin = @max(field_begin, offset);
                            const part_end = @min(field_end, offset + size);
                            const field_clipped = part_begin != field_begin or part_end != field_end;
                            const field_signedness = if (!field_clipped and field_ty.isAbiInt(zcu)) field_signedness: {
                                const field_int_info = field_ty.intInfo(zcu);
                                break :field_signedness if (field_int_info.bits <= 16) field_int_info.signedness else null;
                            } else null;
                            const field_is_vector = parts_may_be_vector and !field_clipped and field_size <= 16 and
                                CallAbiIterator.fitsVectorRegister(zcu, field_ty);
                            if (parts_len > 0) combine: {
                                const prev_part = &parts[parts_len - 1];
                                const combined_size = part_end - prev_part.offset;
                                if (combined_size > @as(u64, 1) << @min(
                                    min_part_log2_stride,
                                    alignment.toLog2Units(),
                                    @ctz(prev_part.offset),
                                )) break :combine;
                                prev_part.size = combined_size;
                                prev_part.signedness = null;
                                prev_part.is_vector &= field_is_vector;
                                continue;
                            }
                            if (parts_len == Value.max_parts)
                                return error.PartBudgetExceeded;
                            parts[parts_len] = .{
                                .offset = part_begin,
                                .size = part_end - part_begin,
                                .signedness = field_signedness,
                                .is_vector = field_is_vector,
                            };
                            parts_len += 1;
                        }
                        if (parts_len < 2)
                            return error.PartBudgetExceeded;
                        vi.setParts(isel, parts_len);
                        for (parts[0..parts_len]) |part| {
                            const subpart_vi = vi.addPart(isel, part.offset - offset, part.size);
                            if (part.signedness) |signedness| subpart_vi.setSignedness(isel, signedness);
                            if (part.is_vector) subpart_vi.setIsVector(isel);
                        }
                    },
                    .tuple_type => |tuple_type| {
                        const min_part_log2_stride: u5 = if (size > 16) 4 else if (size > 8) 3 else 0;
                        if (tuple_type.types.len > Value.max_parts and
                            (@divCeil(size, @as(u64, 1) << min_part_log2_stride)) > Value.max_parts)
                            return error.PartBudgetExceeded;
                        const alignment = vi.alignment(isel);
                        const Part = struct { offset: u64, size: u64, is_vector: bool };
                        var parts: [Value.max_parts]Part = undefined;
                        var parts_len: Value.PartsLen = 0;
                        var field_end: u64 = 0;
                        for (tuple_type.types.get(ip), tuple_type.values.get(ip)) |field_type, field_value| {
                            if (field_value != .none) continue;
                            const field_ty: ZigType = .fromInterned(field_type);
                            const field_begin = field_ty.abiAlignment(zcu).forward(field_end);
                            if (field_begin >= offset + size) break;
                            const field_size = field_ty.abiSize(zcu);
                            if (field_size == 0) continue;
                            field_end = field_begin + field_size;
                            if (field_end <= offset) continue;
                            if (offset >= field_begin and offset + size <= field_begin + field_size) {
                                ty = field_ty;
                                ty_size = field_size;
                                offset -= field_begin;
                                continue :type_key ip.indexToKey(field_ty.toIntern());
                            }
                            // Clip the field to the region being split: a region that starts or ends inside a field
                            // (for instance an ABI register part of an error union) must not get a part that sticks
                            // out of it. A clipped field is no longer a vector or signed leaf.
                            const part_begin = @max(field_begin, offset);
                            const part_end = @min(field_end, offset + size);
                            const field_clipped = part_begin != field_begin or part_end != field_end;
                            const field_is_vector = parts_may_be_vector and !field_clipped and field_size <= 16 and
                                CallAbiIterator.fitsVectorRegister(zcu, field_ty);
                            if (parts_len > 0) combine: {
                                const prev_part = &parts[parts_len - 1];
                                const combined_size = part_end - prev_part.offset;
                                if (combined_size > @as(u64, 1) << @min(
                                    min_part_log2_stride,
                                    alignment.toLog2Units(),
                                    @ctz(prev_part.offset),
                                )) break :combine;
                                prev_part.size = combined_size;
                                prev_part.is_vector &= field_is_vector;
                                continue;
                            }
                            if (parts_len == Value.max_parts)
                                return error.PartBudgetExceeded;
                            parts[parts_len] = .{ .offset = part_begin, .size = part_end - part_begin, .is_vector = field_is_vector };
                            parts_len += 1;
                        }
                        if (parts_len < 2)
                            return error.PartBudgetExceeded;
                        vi.setParts(isel, parts_len);
                        for (parts[0..parts_len]) |part| {
                            const subpart_vi = vi.addPart(isel, part.offset - offset, part.size);
                            if (part.is_vector) subpart_vi.setIsVector(isel);
                        }
                    },
                    .union_type => {
                        const loaded_union = ip.loadUnionType(ty.toIntern());
                        switch (loaded_union.layout) {
                            .auto, .@"extern" => {},
                            .@"bitpack" => continue :type_key .{ .int_type = .{
                                .signedness = .unsigned,
                                .bits = @intCast(ty.bitSize(zcu)),
                            } },
                        }
                        // A union payload is opaque bytes with no per-field register
                        // classification, so decompose the requested region into
                        // register-sized (8-byte) integer chunks. This uniformly handles
                        // tagged and bare (tag-less) unions of any size: a bare union
                        // whose payload exceeds one register (e.g. 12 bytes) splits into
                        // 8 + 4 rather than collapsing to a single indivisible part. A
                        // region that already fits one register is a leaf integer chunk.
                        // Decompose the whole union into register-sized chunks only when
                        // handling the whole value at offset 0 (matching the multi-word
                        // integer path); the outer loop then narrows to the requested
                        // chunk. Anything else has no direct register form and falls back
                        // to a bulk copy.
                        // A union payload is opaque bytes with no per-field register
                        // classification. Serve register-sized field extractions by carving
                        // the current region so the requested sub-region `[npo, npo+nps)`
                        // becomes its own part, then reinterpret that part as an unsigned
                        // integer leaf. This handles both the payload lane and the tag byte
                        // of a small tagged union (e.g. an 8-byte `union(enum)` extracted as
                        // a 4-byte payload at offset 0 and a 1-byte tag at offset 4), which
                        // the ABI/return path materializes via `.only()`.
                        //
                        // If the requested region already covers this whole region and it
                        // fits in a register, reinterpret directly as an integer leaf.
                        if (next_part_offset == 0 and next_part_size == size and size <= 8) {
                            continue :type_key .{ .int_type = .{
                                .signedness = .unsigned,
                                .bits = @intCast(size * 8),
                            } };
                        }
                        // A request that spans more than one register: split a union of two
                        // registers into them, address a larger one in memory instead.
                        if (next_part_size > 8) {
                            if (size <= 8 or size > 16) return error.PartBudgetExceeded;
                            vi.setParts(isel, 2);
                            _ = vi.addPart(isel, 0, 8);
                            _ = vi.addPart(isel, 8, size - 8);
                            continue;
                        }
                        // Carve up to three parts around the requested region:
                        // `[0, npo)`, `[npo, npo+nps)`, `[npo+nps, size)`, skipping empties.
                        // Each part is at most one register wide except the carved head/tail
                        // which are only used as anchors (never materialized as scalars when
                        // wider than a register — the requested middle part is what callers
                        // read). To keep parts register-addressable, split any head/tail
                        // longer than 8 bytes into 8-byte lanes.
                        const req_end2 = next_part_offset + next_part_size;
                        // Unselected head/tail bytes remain opaque addressable
                        // parts. Expanding them into lanes would overflow the
                        // fixed part table while extracting a tag from a large
                        // payload (e.g. a 136-byte SQL text cell).
                        var bounds: [4]u64 = .{ 0, 0, 0, 0 };
                        var nb: usize = 1;
                        if (next_part_offset != 0) {
                            bounds[nb] = next_part_offset;
                            nb += 1;
                        }
                        bounds[nb] = req_end2;
                        nb += 1;
                        if (req_end2 != size) {
                            bounds[nb] = size;
                            nb += 1;
                        }
                        const parts_len = nb - 1;
                        if (parts_len < 2) return error.PartBudgetExceeded;
                        if (parts_len > Value.max_parts) return error.PartBudgetExceeded;
                        vi.setParts(isel, @intCast(parts_len));
                        for (0..parts_len) |pi| {
                            _ = vi.addPart(isel, bounds[pi], bounds[pi + 1] - bounds[pi]);
                        }
                    },
                    .opaque_type, .func_type => continue :type_key .{ .simple_type = .anyopaque },
                    .enum_type => continue :type_key ip.indexToKey(ip.loadEnumType(ty.toIntern()).int_tag_type),
                    .error_set_type,
                    .inferred_error_set_type,
                    => continue :type_key .{ .simple_type = .anyerror },
                    .undef,
                    .simple_value,
                    .@"extern",
                    .func,
                    .int,
                    .err,
                    .error_union,
                    .enum_literal,
                    .enum_tag,
                    .float,
                    .ptr,
                    .slice,
                    .opt,
                    .aggregate,
                    .un,
                    .memoized_call,
                    => unreachable, // values, not types
                }
            }
            it.next_offset = next_offset + size;
            // `next_part_offset` is 0 here (the loop above only exits once the part starts at the request),
            // so the offset of this part within the request is the number of bytes already consumed.
            return .{ .offset = next_offset, .vi = vi };
        }

        fn only(it: *FieldPartIterator, isel: *Select) !?Value.Index {
            return it.tryOnly(isel) catch |err| switch (err) {
                error.PartStraddle => return isel.fail("Value.FieldPartIterator.only({f}) straddles parts", .{isel.fmtType(it.ty)}),
                error.OutOfMemory, error.AlreadyReported => |e| return e,
                error.Canceled => |e| return e,
            };
        }

        /// Like `only`, but reports `error.PartStraddle` to the caller instead of a diagnostic so that it
        /// can serve the region from memory.
        fn tryOnly(it: *FieldPartIterator, isel: *Select) !?Value.Index {
            return it.onlyPart(isel) catch |err| switch (err) {
                error.OutOfMemory, error.AlreadyReported => |e| return e,
                error.Canceled => |e| return e,
                error.PartStraddle => |e| return e,
                error.PartBudgetExceeded => return isel.fail("Value.FieldPartIterator.only({f})", .{isel.fmtType(it.ty)}),
            };
        }

        /// For callers that serve from memory any region that is not exactly one part: null when the
        /// region is several parts, starts or continues where no part can begin (`error.PartStraddle`), or
        /// has no register form at all (`error.PartBudgetExceeded`: the has-value flag of an optional
        /// together with the bytes after it, a value with more fields than parts can describe).
        fn onlyOrNull(it: *FieldPartIterator, isel: *Select) !?Value.Index {
            return it.onlyPart(isel) catch |err| switch (err) {
                error.PartStraddle, error.PartBudgetExceeded => null,
                error.OutOfMemory, error.AlreadyReported => |e| return e,
                error.Canceled => |e| return e,
            };
        }

        /// Like `tryOnly`, but also reports `error.PartBudgetExceeded` to the caller: the region belongs to
        /// a value with more fields or elements than its parts can describe (a struct of more than 16
        /// fields over 256 bytes, an array of more than 16 one-byte elements), which has no register part
        /// there and lives in its memory image.
        fn onlyPart(it: *FieldPartIterator, isel: *Select) !?Value.Index {
            const part = try it.next(isel);
            assert(part.?.offset == 0);
            const second = try it.next(isel);
            return if (second) |_| null else part.?.vi;
        }
    };

    const Materialize = struct {
        vi: Value.Index,
        ra: Register.Alias,

        /// Materialize a whole 128-bit integer constant into this value's
        /// single vector (Q) register `mat.ra`, using the same 64-bit-halves
        /// technique as the f128 float-constant path (INS via a temp GPR, with
        /// `movi` fast paths for zero halves). Used when a >64-bit integer
        /// constant is assigned a vector register rather than being split into
        /// GPR-sized parts.
        fn emitWideInt(mat: Value.Materialize, isel: *Select, bits: u128) codegen.Error!void {
            const ra = mat.ra;
            const hi64: u64 = @intCast(bits >> 64);
            const lo64: u64 = @truncate(bits >> 0);
            const temp_ra = try isel.allocIntReg();
            defer isel.freeReg(temp_ra);
            switch (hi64) {
                0 => {},
                else => {
                    try isel.emit(.fmov(ra.@"d[]"(1), .{ .register = temp_ra.x() }));
                    try isel.movImmediate(temp_ra.x(), hi64);
                },
            }
            switch (lo64) {
                0 => try isel.emit(.movi(switch (hi64) {
                    else => ra.d(),
                    0 => ra.@"2d"(),
                }, 0b00000000, .replicate)),
                else => {
                    try isel.emit(.fmov(ra.d(), .{ .register = temp_ra.x() }));
                    try isel.movImmediate(temp_ra.x(), lo64);
                },
            }
        }

        fn finish(mat: Value.Materialize, isel: *Select) codegen.Error!void {
            const live_vi = isel.live_registers.getPtr(mat.ra);
            assert(live_vi.* == .allocating);
            var vi = mat.vi;
            var offset: u64 = 0;
            const size = mat.vi.size(isel);
            free: while (true) {
                if (vi.register(isel)) |ra| {
                    // `ra` is where `vi` lives and `mat.ra` is where the caller needs it. The two can be
                    // of different register classes (an `f64` part passed in x0/x1 as part of a non-HFA
                    // `error{..}!f64`, or a GPR-classed ABI part consumed as a float): convert with fmov
                    // instead of naming a GPR alias as a vector register or the reverse.
                    if (ra != mat.ra and vi == mat.vi) break :free try isel.moveReg(mat.ra, ra, size);
                    if (ra != mat.ra) break :free try isel.emit(switch (offset + size) {
                        else => unreachable,
                        1...4 => |end_offset| switch (mat.vi.signedness(isel)) {
                            .signed => .sbfm(mat.ra.w(), ra.w(), .{
                                .N = .word,
                                .immr = @intCast(8 * offset),
                                .imms = @intCast(8 * end_offset - 1),
                            }),
                            .unsigned => .ubfm(mat.ra.w(), ra.w(), .{
                                .N = .word,
                                .immr = @intCast(8 * offset),
                                .imms = @intCast(8 * end_offset - 1),
                            }),
                        },
                        5...8 => |end_offset| switch (mat.vi.signedness(isel)) {
                            .signed => .sbfm(mat.ra.x(), ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(8 * offset),
                                .imms = @intCast(8 * end_offset - 1),
                            }),
                            .unsigned => .ubfm(mat.ra.x(), ra.x(), .{
                                .N = .doubleword,
                                .immr = @intCast(8 * offset),
                                .imms = @intCast(8 * end_offset - 1),
                            }),
                        },
                    });
                    mat.vi.get(isel).location_payload.small.register = mat.ra;
                    live_vi.* = mat.vi;
                    return;
                }
                offset += vi.get(isel).offset_from_parent;
                switch (vi.parent(isel)) {
                    .unallocated => {
                        // Values wider than a general register may legitimately live in one vector (Q)
                        // register (see `emitWideInt`), so only scalar-sized values are converted.
                        if (size <= 8 and mat.vi.isVector(isel) != mat.ra.isVector()) {
                            // The producer of `mat.vi` must define it in a register of its own class
                            // (float arithmetic needs a vector register) but the caller wants it in
                            // a register of the other class (an ABI register of a non-HFA aggregate).
                            // Never name `mat.ra` as the producer's register; define `mat.vi` in a
                            // register of its class and convert at this boundary.
                            const vi_ra = if (mat.vi.isVector(isel)) try isel.allocVecReg() else try isel.allocIntReg();
                            try isel.moveReg(mat.ra, vi_ra, size);
                            mat.vi.get(isel).location_payload.small.register = vi_ra;
                            isel.live_registers.getPtr(vi_ra).* = mat.vi;
                            break :free;
                        }
                        mat.vi.get(isel).location_payload.small.register = mat.ra;
                        live_vi.* = mat.vi;
                        return;
                    },
                    .stack_slot => |stack_slot| break :free try isel.loadReg(
                        mat.ra,
                        size,
                        mat.vi.signedness(isel),
                        stack_slot.base,
                        @as(i65, stack_slot.offset) + offset,
                    ),
                    .address => |base_vi| {
                        const base_mat = try base_vi.matReg(isel);
                        try isel.loadReg(mat.ra, size, mat.vi.signedness(isel), base_mat.ra, offset);
                        break :free try base_mat.finish(isel);
                    },
                    .value => |parent_vi| vi = parent_vi,
                    .constant => |initial_constant| {
                        const zcu = isel.pt.zcu;
                        const ip = &zcu.intern_pool;
                        var constant = initial_constant.toIntern();
                        var constant_key = ip.indexToKey(constant);
                        while (true) {
                            constant_key: switch (constant_key) {
                                .int_type,
                                .ptr_type,
                                .array_type,
                                .vector_type,
                                .opt_type,
                                .anyframe_type,
                                .error_union_type,
                                .simple_type,
                                .struct_type,
                                .tuple_type,
                                .union_type,
                                .opaque_type,
                                .enum_type,
                                .func_type,
                                .error_set_type,
                                .inferred_error_set_type,

                                .enum_literal,
                                .memoized_call,
                                => unreachable, // not a runtime value
                                .undef => break :free try isel.emit(if (mat.ra.isVector()) .movi(switch (size) {
                                    else => unreachable,
                                    1...8 => mat.ra.@"8b"(),
                                    9...16 => mat.ra.@"16b"(),
                                }, 0xaa, .{ .lsl = 0 }) else switch (size) {
                                    else => unreachable,
                                    1...4 => .orr(mat.ra.w(), .wzr, .{ .immediate = .{
                                        .N = .word,
                                        .immr = 0b000001,
                                        .imms = 0b111100,
                                    } }),
                                    5...8 => .orr(mat.ra.x(), .xzr, .{ .immediate = .{
                                        .N = .word,
                                        .immr = 0b000001,
                                        .imms = 0b111100,
                                    } }),
                                }),
                                .simple_value => |simple_value| switch (simple_value) {
                                    .void, .null, .@"unreachable" => unreachable,
                                    .true => continue :constant_key .{ .int = .{
                                        .ty = .bool_type,
                                        .storage = .{ .u64 = 1 },
                                    } },
                                    .false => continue :constant_key .{ .int = .{
                                        .ty = .bool_type,
                                        .storage = .{ .u64 = 0 },
                                    } },
                                },
                                .int => |int| break :free switch (int.storage) {
                                    .u64 => |imm| if (size > 8 and mat.ra.isVector())
                                        // A wide value assigned a whole vector (Q) register.
                                        break :free try mat.emitWideInt(isel, @as(u128, imm))
                                    else
                                        try isel.movImmediate(switch (size) {
                                            else => mat.ra.x(), // GPR-sized part of a wider value; `offset` selects the 8-byte chunk.
                                            1...4 => mat.ra.w(),
                                            5...8 => mat.ra.x(),
                                        }, @bitCast(std.math.shr(u64, imm, 8 * offset))),
                                    .i64 => |imm| if (size > 8 and mat.ra.isVector())
                                        break :free try mat.emitWideInt(isel, @as(u128, @bitCast(@as(i128, imm))))
                                    else switch (size) {
                                        else => try isel.movImmediate(mat.ra.x(), @bitCast(std.math.shr(i64, imm, 8 * offset))),
                                        1...4 => try isel.movImmediate(mat.ra.w(), @as(u32, @bitCast(@as(i32, @truncate(std.math.shr(i64, imm, 8 * offset)))))),
                                        5...8 => try isel.movImmediate(mat.ra.x(), @bitCast(std.math.shr(i64, imm, 8 * offset))),
                                    },
                                    .big_int => |big_int| {
                                        if (size > 8 and mat.ra.isVector()) {
                                            // A wide (>64-bit, e.g. u128/i128) integer constant lands
                                            // in a single vector (Q) register; materialize it the same
                                            // way as an f128 constant: 64-bit halves via a temp GPR.
                                            var bits: u128 = 0;
                                            const limb_bits = @bitSizeOf(std.math.big.Limb);
                                            const total_limbs = @divExact(128, limb_bits);
                                            var li: usize = total_limbs;
                                            for (0..total_limbs) |_| {
                                                li -= 1;
                                                bits <<= limb_bits;
                                                if (li < big_int.limbs.len) bits |= big_int.limbs[li];
                                            }
                                            if (!big_int.positive) bits = -%bits;
                                            break :free try mat.emitWideInt(isel, bits);
                                        }
                                        var imm: u64 = 0;
                                        const limb_bits = @bitSizeOf(std.math.big.Limb);
                                        const limbs = @divExact(64, limb_bits);
                                        var limb_index: usize = @intCast(@divExact(offset, @divExact(limb_bits, 8)) + limbs);
                                        for (0..limbs) |_| {
                                            limb_index -= 1;
                                            if (limb_index >= big_int.limbs.len) continue;
                                            if (limb_bits < 64) imm <<= limb_bits;
                                            imm |= big_int.limbs[limb_index];
                                        }
                                        if (!big_int.positive) {
                                            limb_index = @min(limb_index, big_int.limbs.len);
                                            imm = while (limb_index > 0) {
                                                limb_index -= 1;
                                                if (big_int.limbs[limb_index] != 0) break ~imm;
                                            } else -%imm;
                                        }
                                        try isel.movImmediate(mat.ra.x(), imm);
                                    },
                                },
                                .err => |err| continue :constant_key .{ .int = .{
                                    .ty = err.ty,
                                    .storage = .{ .u64 = ip.getErrorValueIfExists(err.name).? },
                                } },
                                .error_union => |error_union| {
                                    const error_union_type = ip.indexToKey(error_union.ty).error_union_type;
                                    const error_set_ty: ZigType = .fromInterned(error_union_type.error_set_type);
                                    const payload_ty: ZigType = .fromInterned(error_union_type.payload_type);
                                    const error_set_offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                                    const error_set_size = error_set_ty.abiSize(zcu);
                                    if (offset >= error_set_offset and offset + size <= error_set_offset + error_set_size) {
                                        offset -= error_set_offset;
                                        continue :constant_key switch (error_union.val) {
                                            .err_name => |err_name| .{ .err = .{
                                                .ty = error_union_type.error_set_type,
                                                .name = err_name,
                                            } },
                                            .payload => .{ .int = .{
                                                .ty = error_union_type.error_set_type,
                                                .storage = .{ .u64 = 0 },
                                            } },
                                        };
                                    }
                                    const payload_offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
                                    const payload_size = payload_ty.abiSize(zcu);
                                    if (offset >= payload_offset and offset + size <= payload_offset + payload_size) {
                                        offset -= payload_offset;
                                        switch (error_union.val) {
                                            .err_name => continue :constant_key .{ .undef = error_union_type.payload_type },
                                            .payload => |payload| {
                                                constant = payload;
                                                constant_key = ip.indexToKey(constant);
                                                continue :constant_key constant_key;
                                            },
                                        }
                                    }
                                },
                                .enum_tag => |enum_tag| continue :constant_key .{ .int = ip.indexToKey(enum_tag.int).int },
                                .float => |float| storage: switch (float.storage) {
                                    .f16 => |imm| {
                                        if (!mat.ra.isVector()) continue :constant_key .{ .int = .{
                                            .ty = .u16_type,
                                            .storage = .{ .u64 = @as(u16, @bitCast(imm)) },
                                        } };
                                        const feat_fp16 = isel.target.cpu.has(.aarch64, .fullfp16);
                                        if (feat_fp16) {
                                            const Repr = std.math.FloatRepr(f16);
                                            const repr: Repr = @bitCast(imm);
                                            if (repr.mantissa & (std.math.maxInt(Repr.Mantissa) >> 5) == 0 and switch (repr.exponent) {
                                                .denormal, .infinite => false,
                                                else => std.math.cast(i3, repr.exponent.unbias() - 1) != null,
                                            }) break :free try isel.emit(.fmov(mat.ra.h(), .{ .immediate = imm }));
                                        }
                                        const bits: u16 = @bitCast(imm);
                                        if (bits == 0) break :free try isel.emit(.movi(mat.ra.d(), 0b00000000, .replicate));
                                        if (bits & std.math.maxInt(u8) == 0) break :free try isel.emit(.movi(
                                            mat.ra.@"4h"(),
                                            @intCast(@shrExact(bits, 8)),
                                            .{ .lsl = 8 },
                                        ));
                                        const temp_ra = try isel.allocIntReg();
                                        defer isel.freeReg(temp_ra);
                                        try isel.emit(.fmov(if (feat_fp16) mat.ra.h() else mat.ra.s(), .{ .register = temp_ra.w() }));
                                        break :free try isel.movImmediate(temp_ra.w(), bits);
                                    },
                                    .f32 => |imm| {
                                        if (!mat.ra.isVector()) continue :constant_key .{ .int = .{
                                            .ty = .u32_type,
                                            .storage = .{ .u64 = @as(u32, @bitCast(imm)) },
                                        } };
                                        const Repr = std.math.FloatRepr(f32);
                                        const repr: Repr = @bitCast(imm);
                                        if (repr.mantissa & (std.math.maxInt(Repr.Mantissa) >> 5) == 0 and switch (repr.exponent) {
                                            .denormal, .infinite => false,
                                            else => std.math.cast(i3, repr.exponent.unbias() - 1) != null,
                                        }) break :free try isel.emit(.fmov(mat.ra.s(), .{ .immediate = @floatCast(imm) }));
                                        const bits: u32 = @bitCast(imm);
                                        if (bits == 0) break :free try isel.emit(.movi(mat.ra.d(), 0b00000000, .replicate));
                                        if (bits & std.math.maxInt(u24) == 0) break :free try isel.emit(.movi(
                                            mat.ra.@"2s"(),
                                            @intCast(@shrExact(bits, 24)),
                                            .{ .lsl = 24 },
                                        ));
                                        const temp_ra = try isel.allocIntReg();
                                        defer isel.freeReg(temp_ra);
                                        try isel.emit(.fmov(mat.ra.s(), .{ .register = temp_ra.w() }));
                                        break :free try isel.movImmediate(temp_ra.w(), bits);
                                    },
                                    .f64 => |imm| {
                                        if (!mat.ra.isVector()) continue :constant_key .{ .int = .{
                                            .ty = .u64_type,
                                            .storage = .{ .u64 = @as(u64, @bitCast(imm)) },
                                        } };
                                        const Repr = std.math.FloatRepr(f64);
                                        const repr: Repr = @bitCast(imm);
                                        if (repr.mantissa & (std.math.maxInt(Repr.Mantissa) >> 5) == 0 and switch (repr.exponent) {
                                            .denormal, .infinite => false,
                                            else => std.math.cast(i3, repr.exponent.unbias() - 1) != null,
                                        }) break :free try isel.emit(.fmov(mat.ra.d(), .{ .immediate = @floatCast(imm) }));
                                        const bits: u64 = @bitCast(imm);
                                        if (bits == 0) break :free try isel.emit(.movi(mat.ra.d(), 0b00000000, .replicate));
                                        const temp_ra = try isel.allocIntReg();
                                        defer isel.freeReg(temp_ra);
                                        try isel.emit(.fmov(mat.ra.d(), .{ .register = temp_ra.x() }));
                                        break :free try isel.movImmediate(temp_ra.x(), bits);
                                    },
                                    .f80 => |imm| break :free try isel.movImmediate(
                                        mat.ra.x(),
                                        @truncate(std.math.shr(u80, @bitCast(imm), 8 * offset)),
                                    ),
                                    .f128 => |imm| switch (ZigType.fromInterned(float.ty).floatBits(isel.target)) {
                                        else => unreachable,
                                        16 => continue :storage .{ .f16 = @floatCast(imm) },
                                        32 => continue :storage .{ .f32 = @floatCast(imm) },
                                        64 => continue :storage .{ .f64 = @floatCast(imm) },
                                        128 => {
                                            const bits: u128 = @bitCast(imm);
                                            // A half of it in a general register, as in an argument `[1]f128`.
                                            if (!mat.ra.isVector()) break :free try isel.movImmediate(
                                                mat.ra.x(),
                                                @truncate(std.math.shr(u128, bits, 8 * offset)),
                                            );
                                            const hi64: u64 = @intCast(bits >> 64);
                                            const lo64: u64 = @truncate(bits >> 0);
                                            const temp_ra = try isel.allocIntReg();
                                            defer isel.freeReg(temp_ra);
                                            switch (hi64) {
                                                0 => {},
                                                else => {
                                                    try isel.emit(.fmov(mat.ra.@"d[]"(1), .{ .register = temp_ra.x() }));
                                                    try isel.movImmediate(temp_ra.x(), hi64);
                                                },
                                            }
                                            break :free switch (lo64) {
                                                0 => try isel.emit(.movi(switch (hi64) {
                                                    else => mat.ra.d(),
                                                    0 => mat.ra.@"2d"(),
                                                }, 0b00000000, .replicate)),
                                                else => {
                                                    try isel.emit(.fmov(mat.ra.d(), .{ .register = temp_ra.x() }));
                                                    try isel.movImmediate(temp_ra.x(), lo64);
                                                },
                                            };
                                        },
                                    },
                                },
                                .ptr => |ptr| {
                                    assert(offset == 0 and size == 8);
                                    break :free switch (ptr.base_addr) {
                                        .nav => |nav| if (ip.getNav(nav).getExtern(ip) != null or
                                            ZigType.fromInterned(ip.getNav(nav).resolved.?.type).isRuntimeFnOrHasRuntimeBits(zcu)) switch (true) {
                                            false => {
                                                try isel.nav_relocs.append(zcu.gpa, .{
                                                    .nav = nav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = ptr.byte_offset,
                                                    },
                                                });
                                                try isel.emit(.adr(mat.ra.x(), 0));
                                            },
                                            true => {
                                                // The address of an extern symbol is loaded from the GOT, so an
                                                // offset from it is added afterwards. Emitted backward.
                                                const indirect = codegen.aarch64.isIndirect(isel.target, ip, nav);
                                                if (indirect and ptr.byte_offset != 0)
                                                    try isel.addOffset(.add, mat.ra, mat.ra, ptr.byte_offset);
                                                const addend = if (indirect) 0 else ptr.byte_offset;
                                                try isel.nav_relocs.append(zcu.gpa, .{
                                                    .nav = nav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = addend,
                                                    },
                                                });
                                                if (indirect)
                                                    try isel.emit(.ldr(mat.ra.x(), .{ .unsigned_offset = .{ .base = mat.ra.x(), .offset = 0 } }))
                                                else
                                                    try isel.emit(.add(mat.ra.x(), mat.ra.x(), .{ .immediate = 0 }));
                                                try isel.nav_relocs.append(zcu.gpa, .{
                                                    .nav = nav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = addend,
                                                    },
                                                });
                                                try isel.emit(.adrp(mat.ra.x(), 0));
                                            },
                                        } else continue :constant_key .{ .int = .{
                                            .ty = .usize_type,
                                            .storage = .{ .u64 = zcu.navAlignment(nav).forward(0xaaaaaaaaaaaaaaaa) },
                                        } },
                                        .uav => |uav| if (ZigType.fromInterned(ip.typeOf(uav.val)).isRuntimeFnOrHasRuntimeBits(zcu)) switch (true) {
                                            false => {
                                                try isel.uav_relocs.append(zcu.gpa, .{
                                                    .uav = uav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = ptr.byte_offset,
                                                    },
                                                });
                                                try isel.emit(.adr(mat.ra.x(), 0));
                                            },
                                            true => {
                                                try isel.uav_relocs.append(zcu.gpa, .{
                                                    .uav = uav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = ptr.byte_offset,
                                                    },
                                                });
                                                try isel.emit(.add(mat.ra.x(), mat.ra.x(), .{ .immediate = 0 }));
                                                try isel.uav_relocs.append(zcu.gpa, .{
                                                    .uav = uav,
                                                    .reloc = .{
                                                        .label = @intCast(isel.instructions.items.len),
                                                        .addend = ptr.byte_offset,
                                                    },
                                                });
                                                try isel.emit(.adrp(mat.ra.x(), 0));
                                            },
                                        } else continue :constant_key .{ .int = .{
                                            .ty = .usize_type,
                                            .storage = .{ .u64 = ZigType.fromInterned(uav.orig_ty).ptrAlignment(zcu).forward(0xaaaaaaaaaaaaaaaa) },
                                        } },
                                        .int => continue :constant_key .{ .int = .{
                                            .ty = .usize_type,
                                            .storage = .{ .u64 = ptr.byte_offset },
                                        } },
                                        .eu_payload => |base| {
                                            var base_ptr = ip.indexToKey(base).ptr;
                                            const eu_ty = ip.indexToKey(base_ptr.ty).ptr_type.child;
                                            const payload_ty = ip.indexToKey(eu_ty).error_union_type.payload_type;
                                            base_ptr.byte_offset += codegen.errUnionPayloadOffset(.fromInterned(payload_ty), zcu) + ptr.byte_offset;
                                            continue :constant_key .{ .ptr = base_ptr };
                                        },
                                        .opt_payload => |base| {
                                            var base_ptr = ip.indexToKey(base).ptr;
                                            base_ptr.byte_offset += ptr.byte_offset;
                                            continue :constant_key .{ .ptr = base_ptr };
                                        },
                                        .field => |field| {
                                            var base_ptr = ip.indexToKey(field.base).ptr;
                                            const agg_ty: ZigType = .fromInterned(ip.indexToKey(base_ptr.ty).ptr_type.child);
                                            // A slice's fields are its pointer and its length (`&global_slice.len`):
                                            // a slice type has no struct layout (as in `codegen.lowerPtr`).
                                            const field_offset: u64 = if (agg_ty.isSlice(zcu)) switch (field.index) {
                                                Constant.slice_ptr_index => 0,
                                                Constant.slice_len_index => @divExact(isel.target.ptrBitWidth(), 8),
                                                else => unreachable,
                                            } else agg_ty.structFieldOffset(@intCast(field.index), zcu);
                                            base_ptr.byte_offset += field_offset + ptr.byte_offset;
                                            continue :constant_key .{ .ptr = base_ptr };
                                        },
                                        .arr_elem => |arr_elem| {
                                            var base_ptr = ip.indexToKey(arr_elem.base).ptr;
                                            const elem_ty: ZigType = .fromInterned(ip.indexToKey(base_ptr.ty).ptr_type.child);
                                            base_ptr.byte_offset += elem_ty.abiSize(zcu) * arr_elem.index + ptr.byte_offset;
                                            continue :constant_key .{ .ptr = base_ptr };
                                        },
                                        .comptime_alloc, .comptime_field => unreachable,
                                    };
                                },
                                .slice => |slice| switch (offset) {
                                    0 => continue :constant_key switch (ip.indexToKey(slice.ptr)) {
                                        else => unreachable,
                                        .undef => |undef| .{ .undef = undef },
                                        .ptr => |ptr| .{ .ptr = ptr },
                                    },
                                    else => {
                                        assert(offset == @divExact(isel.target.ptrBitWidth(), 8));
                                        offset = 0;
                                        continue :constant_key .{ .int = ip.indexToKey(slice.len).int };
                                    },
                                },
                                .opt => |opt| {
                                    const child_ty = ip.indexToKey(opt.ty).opt_type;
                                    const child_size = ZigType.fromInterned(child_ty).abiSize(zcu);
                                    if (offset == child_size and size == 1) {
                                        offset = 0;
                                        continue :constant_key .{ .simple_value = switch (opt.val) {
                                            .none => .false,
                                            else => .true,
                                        } };
                                    }
                                    const opt_ty: ZigType = .fromInterned(opt.ty);
                                    if (offset + size <= child_size) continue :constant_key switch (opt.val) {
                                        .none => if (opt_ty.optionalReprIsPayload(zcu)) .{ .int = .{
                                            .ty = opt.ty,
                                            .storage = .{ .u64 = 0 },
                                        } } else .{ .undef = child_ty },
                                        else => |child| {
                                            constant = child;
                                            constant_key = ip.indexToKey(constant);
                                            continue :constant_key constant_key;
                                        },
                                    };
                                },
                                .aggregate => |aggregate| switch (ip.indexToKey(aggregate.ty)) {
                                    else => unreachable,
                                    .array_type => |array_type| {
                                        const elem_size = ZigType.fromInterned(array_type.child).abiSize(zcu);
                                        const elem_offset = @mod(offset, elem_size);
                                        if (size <= elem_size - elem_offset) {
                                            defer offset = elem_offset;
                                            continue :constant_key switch (aggregate.storage) {
                                                .bytes => |bytes| .{ .int = .{ .ty = .u8_type, .storage = .{
                                                    .u64 = bytes.toSlice(array_type.lenIncludingSentinel(), ip)[@intCast(@divFloor(offset, elem_size))],
                                                } } },
                                                .elems => |elems| {
                                                    constant = elems[@intCast(@divFloor(offset, elem_size))];
                                                    constant_key = ip.indexToKey(constant);
                                                    continue :constant_key constant_key;
                                                },
                                                .repeated_elem => |repeated_elem| {
                                                    constant = repeated_elem;
                                                    constant_key = ip.indexToKey(constant);
                                                    continue :constant_key constant_key;
                                                },
                                            };
                                        }
                                        // A register-sized run of a byte array (e.g. a 4-byte
                                        // `[_]u8{...}` loaded as one word) spans multiple
                                        // elements. Materialize the requested `size` bytes as
                                        // a little-endian integer built from the element bytes;
                                        // without this the multi-element load falls through and
                                        // the constant reads as zero. Handles all three array
                                        // storage encodings.
                                        if (elem_size == 1 and size >= 1 and size <= 8) packed_run: {
                                            const arr_len = array_type.lenIncludingSentinel();
                                            var packed_value: u64 = 0;
                                            var byte_index: u64 = 0;
                                            while (byte_index < size) : (byte_index += 1) {
                                                const elem_index: u64 = offset + byte_index;
                                                // Bytes beyond the array length are trailing
                                                // padding and read as zero.
                                                if (elem_index >= arr_len) continue;
                                                // Each element is an interned key: an `undefined`
                                                // byte reads as 0xaa like every other undefined
                                                // constant here, an `i8` is stored as `.i64`. Reading
                                                // `.int.storage.u64` off any other key read another
                                                // union field and embedded a byte that changed with
                                                // the InternPool's (thread-dependent) state.
                                                const elem_byte: u8 = switch (aggregate.storage) {
                                                    .bytes => |bytes| bytes.toSlice(arr_len, ip)[@intCast(elem_index)],
                                                    .elems => |elems| constByte(ip, elems[@intCast(elem_index)]) orelse break :packed_run,
                                                    .repeated_elem => |repeated_elem| constByte(ip, repeated_elem) orelse break :packed_run,
                                                };
                                                packed_value |= @as(u64, elem_byte) << @intCast(8 * byte_index);
                                            }
                                            defer offset = 0;
                                            continue :constant_key .{ .int = .{
                                                .ty = switch (size) {
                                                    1 => .u8_type,
                                                    2 => .u16_type,
                                                    3, 4 => .u32_type,
                                                    else => .u64_type,
                                                },
                                                .storage = .{ .u64 = packed_value },
                                            } };
                                        }
                                    },
                                    .vector_type => {},
                                    .struct_type => {
                                        const loaded_struct = ip.loadStructType(aggregate.ty);
                                        switch (loaded_struct.layout) {
                                            .auto, .@"extern" => {
                                                var field_offset: u64 = 0;
                                                var field_it = loaded_struct.iterateRuntimeOrder(ip);
                                                while (field_it.next()) |field_index| {
                                                    if (loaded_struct.field_is_comptime_bits.get(ip, field_index)) continue;
                                                    const field_ty: ZigType = .fromInterned(loaded_struct.field_types.get(ip)[field_index]);
                                                    field_offset = loaded_struct.field_offsets.get(ip)[field_index];
                                                    const field_size = field_ty.abiSize(zcu);
                                                    if (offset >= field_offset and offset + size <= field_offset + field_size) {
                                                        offset -= field_offset;
                                                        constant = switch (aggregate.storage) {
                                                            .bytes => unreachable,
                                                            .elems => |elems| elems[field_index],
                                                            .repeated_elem => |repeated_elem| repeated_elem,
                                                        };
                                                        constant_key = ip.indexToKey(constant);
                                                        continue :constant_key constant_key;
                                                    }
                                                    field_offset += field_size;
                                                }
                                            },
                                            .@"bitpack" => {},
                                        }
                                    },
                                    .tuple_type => |tuple_type| {
                                        var field_offset: u64 = 0;
                                        for (tuple_type.types.get(ip), tuple_type.values.get(ip), 0..) |field_type, field_value, field_index| {
                                            if (field_value != .none) continue;
                                            const field_ty: ZigType = .fromInterned(field_type);
                                            field_offset = field_ty.abiAlignment(zcu).forward(field_offset);
                                            const field_size = field_ty.abiSize(zcu);
                                            if (offset >= field_offset and offset + size <= field_offset + field_size) {
                                                offset -= field_offset;
                                                constant = switch (aggregate.storage) {
                                                    .bytes => unreachable,
                                                    .elems => |elems| elems[field_index],
                                                    .repeated_elem => |repeated_elem| repeated_elem,
                                                };
                                                constant_key = ip.indexToKey(constant);
                                                continue :constant_key constant_key;
                                            }
                                            field_offset += field_size;
                                        }
                                    },
                                },
                                .un => |un| {
                                    const loaded_union = ip.loadUnionType(un.ty);
                                    const union_layout = ZigType.getUnionLayout(loaded_union, zcu);
                                    if (loaded_union.has_runtime_tag) {
                                        const tag_offset = union_layout.tagOffset();
                                        if (offset >= tag_offset and offset + size <= tag_offset + union_layout.tag_size) {
                                            offset -= tag_offset;
                                            continue :constant_key switch (ip.indexToKey(un.tag)) {
                                                else => unreachable,
                                                .int => |int| .{ .int = int },
                                                .enum_tag => |enum_tag| .{ .enum_tag = enum_tag },
                                            };
                                        }
                                    }
                                    const payload_offset = union_layout.payloadOffset();
                                    // Recurse into the active payload field only when the
                                    // requested chunk lies entirely within that field's own
                                    // bytes. A tag-less/`void`-active union (or a chunk that
                                    // straddles the padding beyond the active field) falls
                                    // through to the raw byte-buffer materialization below,
                                    // which reads the constant's in-memory representation.
                                    const active_payload_size = ZigType.fromInterned(ip.typeOf(un.val)).abiSize(zcu);
                                    if (active_payload_size > 0 and
                                        offset >= payload_offset and
                                        offset + size <= payload_offset + active_payload_size)
                                    {
                                        offset -= payload_offset;
                                        constant = un.val;
                                        constant_key = ip.indexToKey(constant);
                                        continue :constant_key constant_key;
                                    }
                                },
                                else => {},
                            }
                            // Large enough to hold any aggregate/union that the part
                            // iterator will decompose into register-sized chunks (bounded
                            // by `Value.max_parts` 8-byte parts); bigger values are passed
                            // indirectly and never reach per-chunk materialization here.
                            var buffer: [Value.max_parts * 8]u8 = @splat(0);
                            if (ZigType.fromInterned(constant_key.typeOf()).abiSize(zcu) <= buffer.len and
                                (try isel.writeToMemory(.fromInterned(constant), &buffer) or
                                    try isel.writeFields(constant_key, &buffer, offset, size)))
                            {
                                constant_key = if (mat.ra.isVector()) .{ .float = switch (size) {
                                    else => unreachable,
                                    2 => .{ .ty = .f16_type, .storage = .{ .f16 = @bitCast(std.mem.readInt(
                                        u16,
                                        buffer[@intCast(offset)..][0..2],
                                        isel.target.cpu.arch.endian(),
                                    )) } },
                                    4 => .{ .ty = .f32_type, .storage = .{ .f32 = @bitCast(std.mem.readInt(
                                        u32,
                                        buffer[@intCast(offset)..][0..4],
                                        isel.target.cpu.arch.endian(),
                                    )) } },
                                    8 => .{ .ty = .f64_type, .storage = .{ .f64 = @bitCast(std.mem.readInt(
                                        u64,
                                        buffer[@intCast(offset)..][0..8],
                                        isel.target.cpu.arch.endian(),
                                    )) } },
                                    16 => .{ .ty = .f128_type, .storage = .{ .f128 = @bitCast(std.mem.readInt(
                                        u128,
                                        buffer[@intCast(offset)..][0..16],
                                        isel.target.cpu.arch.endian(),
                                    )) } },
                                } } else .{ .int = .{
                                    .ty = .u64_type,
                                    .storage = .{ .u64 = switch (size) {
                                        else => unreachable,
                                        inline 1...8 => |ct_size| std.mem.readInt(
                                            @Int(.unsigned, 8 * ct_size),
                                            buffer[@intCast(offset)..][0..ct_size],
                                            isel.target.cpu.arch.endian(),
                                        ),
                                    } },
                                } };
                                offset = 0;
                                continue;
                            }
                            return isel.fail("unsupported value <{f}, {f}>", .{
                                isel.fmtType(.fromInterned(constant_key.typeOf())),
                                isel.fmtConstant(.fromInterned(constant)),
                            });
                        }
                    },
                }
            }
            live_vi.* = .free;
        }
    };
};
fn initValue(isel: *Select, ty: ZigType) Value.Index {
    const zcu = isel.pt.zcu;
    return isel.initValueAdvanced(ty.abiAlignment(zcu), 0, ty.abiSize(zcu));
}
fn initValueAdvanced(
    isel: *Select,
    parent_alignment: InternPool.Alignment,
    offset_from_parent: u64,
    size: u64,
) Value.Index {
    defer isel.values.addOneAssumeCapacity().* = .{
        .refs = 0,
        .flags = .{
            .alignment = .fromLog2Units(@min(parent_alignment.toLog2Units(), @ctz(offset_from_parent))),
            .parent_tag = .unallocated,
            .location_tag = if (size > 16) .large else .small,
            .parts_len_minus_one = 0,
        },
        .offset_from_parent = offset_from_parent,
        .parent_payload = .{ .unallocated = {} },
        .location_payload = if (size > 16) .{ .large = .{
            .size = size,
        } } else .{ .small = .{
            .size = @intCast(size),
            .signedness = .unsigned,
            .is_vector = false,
            .hint = .zr,
            .register = .zr,
        } },
        .parts = undefined,
    };
    return @fromBackingInt(@intCast(isel.values.items.len));
}
const WhichValues = enum { only_referenced, all };
pub fn dumpValues(isel: *Select, which: WhichValues) void {
    dumpValuesInner(isel, which) catch |err| @panic(@errorName(err));
}
fn dumpValuesInner(isel: *Select, which: WhichValues) !void {
    const zcu = isel.pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(isel.nav_index);

    const locked_stderr = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    const stderr = &locked_stderr.file_writer.interface;

    var reverse_live_values: std.array_hash_map.Auto(Value.Index, std.ArrayList(Air.Inst.Index)) = .empty;
    defer {
        for (reverse_live_values.values()) |*list| list.deinit(gpa);
        reverse_live_values.deinit(gpa);
    }
    {
        try reverse_live_values.ensureTotalCapacity(gpa, isel.live_values.count());
        var live_val_it = isel.live_values.iterator();
        while (live_val_it.next()) |live_val_entry| switch (live_val_entry.value_ptr.*) {
            _ => {
                const gop = reverse_live_values.getOrPutAssumeCapacity(live_val_entry.value_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(gpa, live_val_entry.key_ptr.*);
            },
            .allocating, .free => unreachable,
        };
    }

    var reverse_live_registers: std.AutoHashMapUnmanaged(Value.Index, Register.Alias) = .empty;
    defer reverse_live_registers.deinit(gpa);
    {
        try reverse_live_registers.ensureTotalCapacity(gpa, @typeInfo(Register.Alias).@"enum".field_names.len);
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| switch (live_reg_entry.value.*) {
            _ => reverse_live_registers.putAssumeCapacityNoClobber(live_reg_entry.value.*, live_reg_entry.key),
            .allocating, .free => {},
        };
    }

    var roots: std.array_hash_map.Auto(Value.Index, u32) = .empty;
    defer roots.deinit(gpa);
    {
        try roots.ensureTotalCapacity(gpa, isel.values.items.len);
        var vi: Value.Index = @fromBackingInt(@intCast(isel.values.items.len));
        while (@backingInt(vi) > 0) {
            vi = @fromBackingInt(@intCast(@backingInt(vi) - 1));
            if (which == .only_referenced and vi.get(isel).refs == 0) continue;
            while (true) switch (vi.parent(isel)) {
                .unallocated, .stack_slot, .constant => break,
                .value => |parent_vi| vi = parent_vi,
                .address => |address_vi| break roots.putAssumeCapacity(address_vi, 0),
            };
            roots.putAssumeCapacity(vi, 0);
        }
    }

    try stderr.print("# Begin {s} Value Dump: {f}:\n", .{ @typeName(Select), nav.fqn.fmt(ip) });
    while (roots.pop()) |root_entry| {
        const vi = root_entry.key;
        const value = vi.get(isel);
        try stderr.splatByteAll(' ', 2 * (@as(usize, 1) + root_entry.value));
        try stderr.print("${d}", .{@backingInt(vi)});
        {
            var first = true;
            if (reverse_live_values.get(vi)) |aiis| for (aiis.items) |aii| {
                if (aii == Block.main) {
                    try stderr.print("{s}%main", .{if (first) " <- " else ", "});
                } else {
                    try stderr.print("{s}%{d}", .{ if (first) " <- " else ", ", @backingInt(aii) });
                }
                first = false;
            };
            if (reverse_live_registers.get(vi)) |ra| {
                try stderr.print("{s}{t}", .{ if (first) " <- " else ", ", ra });
                first = false;
            }
        }
        try stderr.writeByte(':');
        switch (value.flags.parent_tag) {
            .unallocated => if (value.offset_from_parent != 0) try stderr.print(" +0x{x}", .{value.offset_from_parent}),
            .stack_slot => {
                try stderr.print(" [{t}, #{s}0x{x}", .{
                    value.parent_payload.stack_slot.base,
                    if (value.parent_payload.stack_slot.offset < 0) "-" else "",
                    @abs(value.parent_payload.stack_slot.offset),
                });
                if (value.offset_from_parent != 0) try stderr.print("+0x{x}", .{value.offset_from_parent});
                try stderr.writeByte(']');
            },
            .value => try stderr.print(" ${d}+0x{x}", .{ @backingInt(value.parent_payload.value), value.offset_from_parent }),
            .address => try stderr.print(" ${d}[0x{x}]", .{ @backingInt(value.parent_payload.address), value.offset_from_parent }),
            .constant => try stderr.print(" <{f}, {f}>", .{
                isel.fmtType(value.parent_payload.constant.typeOf(zcu)),
                isel.fmtConstant(value.parent_payload.constant),
            }),
        }
        try stderr.print(" align({t})", .{value.flags.alignment});
        switch (value.flags.location_tag) {
            .large => try stderr.print(" size=0x{x} large", .{value.location_payload.large.size}),
            .small => {
                const loc = value.location_payload.small;
                try stderr.print(" size=0x{x}", .{loc.size});
                switch (loc.signedness) {
                    .unsigned => {},
                    .signed => try stderr.writeAll(" signed"),
                }
                if (loc.hint != .zr) try stderr.print(" hint={t}", .{loc.hint});
                if (loc.register != .zr) try stderr.print(" loc={t}", .{loc.register});
            },
        }
        try stderr.print(" refs={d}\n", .{value.refs});

        var part_index = value.flags.parts_len_minus_one;
        if (part_index > 0) while (true) : (part_index -= 1) {
            roots.putAssumeCapacityNoClobber(
                @fromBackingInt(@intCast(@backingInt(value.parts) + part_index)),
                root_entry.value + 1,
            );
            if (part_index == 0) break;
        };
    }
    try stderr.print("# End {s} Value Dump: {f}\n\n", .{ @typeName(Select), nav.fqn.fmt(ip) });
}

fn hasRepeatedByteRepr(isel: *Select, constant: Constant) error{OutOfMemory}!?u8 {
    const zcu = isel.pt.zcu;
    const ty = constant.typeOf(zcu);
    const abi_size = std.math.cast(usize, ty.abiSize(zcu)) orelse return null;
    const byte_buffer = try zcu.gpa.alloc(u8, abi_size);
    defer zcu.gpa.free(byte_buffer);
    return if (try isel.writeToMemory(constant, byte_buffer) and
        std.mem.allEqual(u8, byte_buffer[1..], byte_buffer[0])) byte_buffer[0] else null;
}

/// Writes the fields of a constant struct that `size` bytes at `offset` touch, when another one has
/// no bytes yet, such as a pointer.
fn writeFields(isel: *Select, key: InternPool.Key, buffer: []u8, offset: u64, size: u64) !bool {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    const aggregate = switch (key) {
        .aggregate => |aggregate| aggregate,
        else => return false,
    };
    const loaded_struct = switch (ip.indexToKey(aggregate.ty)) {
        .struct_type => ip.loadStructType(aggregate.ty),
        else => return false,
    };
    if (loaded_struct.layout == .@"bitpack") return false;
    @memset(buffer, 0);
    var field_it = loaded_struct.iterateRuntimeOrder(ip);
    while (field_it.next()) |field_index| {
        if (loaded_struct.field_is_comptime_bits.get(ip, field_index)) continue;
        const field_offset = loaded_struct.field_offsets.get(ip)[field_index];
        const field_size = ZigType.fromInterned(loaded_struct.field_types.get(ip)[field_index]).abiSize(zcu);
        if (field_size == 0 or field_offset >= offset + size or field_offset + field_size <= offset) continue;
        const field = switch (aggregate.storage) {
            .bytes => unreachable,
            .elems => |elems| elems[field_index],
            .repeated_elem => |repeated_elem| repeated_elem,
        };
        if (!try isel.writeToMemory(.fromInterned(field), buffer[@intCast(field_offset)..][0..@intCast(field_size)])) return false;
    }
    return true;
}

fn writeToMemory(isel: *Select, constant: Constant, buffer: []u8) error{OutOfMemory}!bool {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    if (try isel.writeKeyToMemory(ip.indexToKey(constant.toIntern()), buffer)) return true;
    const ty = constant.typeOf(zcu);
    if (ty.zigTypeTag(zcu) == .vector and !constant.isUndef(zcu)) {
        // The layout of `vectorLayout`: elements one after another, bools bit-packed.
        const elem_ty = ty.childType(zcu);
        const elem_size: usize = @intCast(elem_ty.abiSize(zcu));
        const len: usize = @intCast(ty.vectorLen(zcu));
        const size: usize = @intCast(ty.abiSize(zcu));
        if (buffer.len < size) return false;
        @memset(buffer[0..size], 0);
        const aggregate = ip.indexToKey(constant.toIntern()).aggregate;
        for (0..len) |index| {
            const elem: Constant = .fromInterned(switch (aggregate.storage) {
                .bytes => |bytes| try isel.pt.intern(.{ .int = .{
                    .ty = elem_ty.toIntern(),
                    .storage = .{ .u64 = bytes.at(index, ip) },
                } }),
                .elems => |elems| elems[index],
                .repeated_elem => |elem| elem,
            });
            if (elem.isUndef(zcu)) continue;
            if (elem_ty.toIntern() != .bool_type) {
                if (!try isel.writeToMemory(elem, buffer[index * elem_size ..][0..@intCast(elem_size)])) return false;
            } else if (elem.toBool()) buffer[index / 8] |= @as(u8, 1) << @intCast(index % 8);
        }
        return true;
    }
    constant.writeToMemory(zcu, buffer) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ReinterpretDeclRef, error.IllDefinedMemoryLayout => return false,
    };
    return true;
}
fn writeKeyToMemory(isel: *Select, constant_key: InternPool.Key, buffer: []u8) error{OutOfMemory}!bool {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    switch (constant_key) {
        .int_type,
        .ptr_type,
        .array_type,
        .vector_type,
        .opt_type,
        .anyframe_type,
        .error_union_type,
        .simple_type,
        .struct_type,
        .tuple_type,
        .union_type,
        .opaque_type,
        .enum_type,
        .func_type,
        .error_set_type,
        .inferred_error_set_type,

        .enum_literal,
        .memoized_call,
        => unreachable, // not a runtime value
        .err => |err| {
            const error_int = ip.getErrorValueIfExists(err.name).?;
            switch (buffer.len) {
                else => unreachable,
                inline 1...4 => |size| std.mem.writeInt(
                    @Int(.unsigned, 8 * size),
                    buffer[0..size],
                    @intCast(error_int),
                    isel.target.cpu.arch.endian(),
                ),
            }
        },
        .error_union => |error_union| {
            const error_union_type = ip.indexToKey(error_union.ty).error_union_type;
            const error_set_ty: ZigType = .fromInterned(error_union_type.error_set_type);
            const payload_ty: ZigType = .fromInterned(error_union_type.payload_type);
            const error_set = buffer[@intCast(codegen.errUnionErrorOffset(payload_ty, zcu))..][0..@intCast(error_set_ty.abiSize(zcu))];
            switch (error_union.val) {
                .err_name => |err_name| if (!try isel.writeKeyToMemory(.{ .err = .{
                    .ty = error_set_ty.toIntern(),
                    .name = err_name,
                } }, error_set)) return false,
                .payload => |payload| {
                    if (!try isel.writeToMemory(
                        .fromInterned(payload),
                        buffer[@intCast(codegen.errUnionPayloadOffset(payload_ty, zcu))..][0..@intCast(payload_ty.abiSize(zcu))],
                    )) return false;
                    @memset(error_set, 0);
                },
            }
        },
        .opt => |opt| {
            const child_size: usize = @intCast(ZigType.fromInterned(ip.indexToKey(opt.ty).opt_type).abiSize(zcu));
            switch (opt.val) {
                // Null has no observable payload. Initialize the whole slot so
                // repeated-byte detection can safely recognize a zero fill.
                .none => @memset(buffer, 0),
                else => |child_constant| {
                    if (!try isel.writeToMemory(.fromInterned(child_constant), buffer[0..child_size])) return false;
                    if (!ZigType.fromInterned(opt.ty).optionalReprIsPayload(zcu)) buffer[child_size] = @intFromBool(true);
                },
            }
        },
        .aggregate => |aggregate| switch (ip.indexToKey(aggregate.ty)) {
            else => unreachable,
            .array_type => |array_type| {
                var elem_offset: usize = 0;
                const elem_size: usize = @intCast(ZigType.fromInterned(array_type.child).abiSize(zcu));
                const len_including_sentinel: usize = @intCast(array_type.lenIncludingSentinel());
                switch (aggregate.storage) {
                    .bytes => |bytes| @memcpy(buffer[0..len_including_sentinel], bytes.toSlice(len_including_sentinel, ip)),
                    .elems => |elems| for (elems) |elem| {
                        if (!try isel.writeToMemory(.fromInterned(elem), buffer[elem_offset..][0..elem_size])) return false;
                        elem_offset += elem_size;
                    },
                    .repeated_elem => |repeated_elem| for (0..len_including_sentinel) |_| {
                        if (!try isel.writeToMemory(.fromInterned(repeated_elem), buffer[elem_offset..][0..elem_size])) return false;
                        elem_offset += elem_size;
                    },
                }
            },
            .vector_type => return false,
            .struct_type => {
                const loaded_struct = ip.loadStructType(aggregate.ty);
                switch (loaded_struct.layout) {
                    .auto => {
                        var field_offset: u64 = 0;
                        var field_it = loaded_struct.iterateRuntimeOrder(ip);
                        while (field_it.next()) |field_index| {
                            if (loaded_struct.field_is_comptime_bits.get(ip, field_index)) continue;
                            const field_ty: ZigType = .fromInterned(loaded_struct.field_types.get(ip)[field_index]);
                            field_offset = loaded_struct.field_offsets.get(ip)[field_index];
                            const field_size = field_ty.abiSize(zcu);
                            if (!try isel.writeToMemory(.fromInterned(switch (aggregate.storage) {
                                .bytes => unreachable,
                                .elems => |elems| elems[field_index],
                                .repeated_elem => |repeated_elem| repeated_elem,
                            }), buffer[@intCast(field_offset)..][0..@intCast(field_size)])) return false;
                            field_offset += field_size;
                        }
                    },
                    .@"extern", .@"bitpack" => return false,
                }
            },
            .tuple_type => |tuple_type| {
                var field_offset: u64 = 0;
                for (tuple_type.types.get(ip), tuple_type.values.get(ip), 0..) |field_type, field_value, field_index| {
                    if (field_value != .none) continue;
                    const field_ty: ZigType = .fromInterned(field_type);
                    field_offset = field_ty.abiAlignment(zcu).forward(field_offset);
                    const field_size = field_ty.abiSize(zcu);
                    if (!try isel.writeToMemory(.fromInterned(switch (aggregate.storage) {
                        .bytes => unreachable,
                        .elems => |elems| elems[field_index],
                        .repeated_elem => |repeated_elem| repeated_elem,
                    }), buffer[@intCast(field_offset)..][0..@intCast(field_size)])) return false;
                    field_offset += field_size;
                }
            },
        },
        .un => |un| {
            // Serialize a union constant: zero the whole slot (covering padding and any
            // bytes beyond the active field, e.g. a `void`/small active variant in a
            // larger union), then write the tag (if any) and the active payload field.
            const loaded_union = ip.loadUnionType(un.ty);
            const union_layout = ZigType.getUnionLayout(loaded_union, zcu);
            @memset(buffer, 0);
            if (loaded_union.has_runtime_tag) {
                const tag_offset: usize = @intCast(union_layout.tagOffset());
                const tag_size: usize = @intCast(union_layout.tag_size);
                if (!try isel.writeToMemory(.fromInterned(un.tag), buffer[tag_offset..][0..tag_size])) return false;
            }
            const payload_offset: usize = @intCast(union_layout.payloadOffset());
            const payload_ty: ZigType = .fromInterned(ip.typeOf(un.val));
            const payload_size: usize = @intCast(payload_ty.abiSize(zcu));
            if (payload_size > 0) {
                if (!try isel.writeToMemory(.fromInterned(un.val), buffer[payload_offset..][0..payload_size])) return false;
            }
        },
        else => return false,
    }
    return true;
}

const TryAllocRegResult = union(enum) {
    allocated: Register.Alias,
    fill_candidate: Register.Alias,
    out_of_registers,
};

fn tryAllocIntReg(isel: *Select) TryAllocRegResult {
    var failed_result: TryAllocRegResult = .out_of_registers;
    // A 3, 5, 6 or 7 byte value is reloaded with two or three loads and a scratch register, which
    // can evict another register in turn: prefer evicting a value that reloads with one load.
    var failed_result_is_odd = false;
    var ra: Register.Alias = .r0;
    while (true) : (ra = @fromBackingInt(@intCast(@backingInt(ra) + 1))) {
        if (ra == .r18) continue; // The Platform Register
        if (ra == trace_ra and isel.hasTraces()) continue;
        if (ra == Register.Alias.fp) continue;
        const live_vi = isel.live_registers.getPtr(ra);
        switch (live_vi.*) {
            _ => |vi| {
                const odd = !std.math.isPowerOfTwo(vi.size(isel));
                switch (failed_result) {
                    .allocated => unreachable,
                    .fill_candidate => if (failed_result_is_odd and !odd) {
                        failed_result = .{ .fill_candidate = ra };
                        failed_result_is_odd = false;
                    },
                    .out_of_registers => {
                        failed_result = .{ .fill_candidate = ra };
                        failed_result_is_odd = odd;
                    },
                }
            },
            .allocating => {},
            .free => {
                live_vi.* = .allocating;
                isel.saved_registers.insert(ra);
                return .{ .allocated = ra };
            },
        }
        if (ra == Register.Alias.lr) return failed_result;
    }
}

/// Whether inline assembly says that it changes the register.
fn asmChanges(isel: *Select, clobbers: InternPool.Index, ra: Register.Alias) bool {
    const zcu = isel.pt.zcu;
    const val: Constant = .fromInterned(clobbers);
    const ty = val.typeOf(zcu);
    var buf: Constant.BigIntSpace = undefined;
    const set = val.toBigInt(&buf, zcu);
    const limb_bits = @bitSizeOf(std.math.big.Limb);
    for (0..ty.structFieldCount(zcu)) |i| {
        if (i / limb_bits >= set.limbs.len or @as(u1, @truncate(set.limbs[i / limb_bits] >> @intCast(i % limb_bits))) == 0) continue;
        const reg = Register.parse(ty.structFieldName(i, zcu).toSlice(&zcu.intern_pool).?) orelse continue;
        if (reg.alias == ra) return true;
    }
    return false;
}

fn allocIntReg(isel: *Select) !Register.Alias {
    switch (isel.tryAllocIntReg()) {
        .allocated => |ra| return ra,
        .fill_candidate => |ra| {
            assert(try isel.fillMemory(ra));
            const live_vi = isel.live_registers.getPtr(ra);
            assert(live_vi.* == .free);
            live_vi.* = .allocating;
            return ra;
        },
        .out_of_registers => return isel.fail("ran out of registers", .{}),
    }
}

fn tryAllocVecReg(isel: *Select) TryAllocRegResult {
    var failed_result: TryAllocRegResult = .out_of_registers;
    var ra: Register.Alias = .v0;
    while (true) : (ra = @fromBackingInt(@intCast(@backingInt(ra) + 1))) {
        const live_vi = isel.live_registers.getPtr(ra);
        switch (live_vi.*) {
            _ => switch (failed_result) {
                .allocated => unreachable,
                .fill_candidate => {},
                .out_of_registers => failed_result = .{ .fill_candidate = ra },
            },
            .allocating => {},
            .free => {
                live_vi.* = .allocating;
                isel.saved_registers.insert(ra);
                return .{ .allocated = ra };
            },
        }
        if (ra == Register.Alias.v31) return failed_result;
    }
}

fn allocVecReg(isel: *Select) !Register.Alias {
    switch (isel.tryAllocVecReg()) {
        .allocated => |ra| return ra,
        .fill_candidate => |ra| {
            assert(try isel.fillMemory(ra));
            return ra;
        },
        .out_of_registers => return isel.fail("ran out of registers", .{}),
    }
}

const RegLock = struct {
    ra: Register.Alias,
    const empty: RegLock = .{ .ra = .zr };
    fn unlock(lock: RegLock, isel: *Select) void {
        switch (lock.ra) {
            else => |ra| isel.freeReg(ra),
            .zr => {},
        }
    }
};
fn lockReg(isel: *Select, ra: Register.Alias) RegLock {
    assert(ra != .zr);
    const live_vi = isel.live_registers.getPtr(ra);
    assert(live_vi.* == .free);
    live_vi.* = .allocating;
    return .{ .ra = ra };
}
/// Lock `ra` when it is free; when it is in use (allocating or holding a live value) leave it alone.
fn lockRegIfFree(isel: *Select, ra: Register.Alias) RegLock {
    assert(ra != .zr);
    const live_vi = isel.live_registers.getPtr(ra);
    switch (live_vi.*) {
        .free => {
            live_vi.* = .allocating;
            return .{ .ra = ra };
        },
        _, .allocating => return .empty,
    }
}
fn tryLockReg(isel: *Select, ra: Register.Alias) RegLock {
    assert(ra != .zr);
    const live_vi = isel.live_registers.getPtr(ra);
    switch (live_vi.*) {
        _ => unreachable,
        .allocating => return .{ .ra = .zr },
        .free => {
            live_vi.* = .allocating;
            return .{ .ra = ra };
        },
    }
}

fn freeReg(isel: *Select, ra: Register.Alias) void {
    assert(ra != .zr);
    const live_vi = isel.live_registers.getPtr(ra);
    assert(live_vi.* == .allocating);
    live_vi.* = .free;
}

fn use(isel: *Select, air_ref: Air.Inst.Ref) !Value.Index {
    const zcu = isel.pt.zcu;
    const ip = &zcu.intern_pool;
    try isel.values.ensureUnusedCapacity(zcu.gpa, 1);
    const vi, const ty = if (air_ref.toIndex()) |air_inst_index| vi_ty: {
        const live_gop = try isel.live_values.getOrPut(zcu.gpa, air_inst_index);
        if (live_gop.found_existing) return live_gop.value_ptr.*;
        const ty = isel.air.typeOf(air_ref, ip);
        const vi = isel.initValue(ty);
        tracking_log.debug("${d} <- %{d}", .{
            @backingInt(vi),
            @backingInt(air_inst_index),
        });
        live_gop.value_ptr.* = vi.ref(isel);
        break :vi_ty .{ vi, ty };
    } else vi_ty: {
        const constant: Constant = .fromInterned(air_ref.toInterned().?);
        const ty = constant.typeOf(zcu);
        const vi = isel.initValue(ty);
        tracking_log.debug("${d} <- <{f}, {f}>", .{
            @backingInt(vi),
            isel.fmtType(ty),
            isel.fmtConstant(constant),
        });
        vi.setParent(isel, .{ .constant = constant });
        break :vi_ty .{ vi, ty };
    };
    if (ty.isAbiInt(zcu)) {
        const int_info = ty.intInfo(zcu);
        if (int_info.bits <= 16) vi.setSignedness(isel, int_info.signedness);
    } else if (vi.size(isel) <= 16 and
        CallAbiIterator.fitsVectorRegister(zcu, ty)) vi.setIsVector(isel);
    return vi;
}

/// Copy `size` bytes held in `src_ra` into `dst_ra`. Either register may be a general-purpose or a
/// vector register; moves between the two classes use `fmov` (or `umov` for `f16` without `fullfp16`).
fn moveReg(isel: *Select, dst_ra: Register.Alias, src_ra: Register.Alias, size: u64) codegen.Error!void {
    try isel.emit(switch (dst_ra.isVector()) {
        false => switch (src_ra.isVector()) {
            false => switch (size) {
                else => return isel.fail("moveReg of {d} bytes between general registers", .{size}),
                1...4 => .orr(dst_ra.w(), .wzr, .{ .register = src_ra.w() }),
                5...8 => .orr(dst_ra.x(), .xzr, .{ .register = src_ra.x() }),
            },
            true => switch (size) {
                else => return isel.fail("moveReg of {d} bytes from a vector to a general register", .{size}),
                2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                    .fmov(dst_ra.w(), .{ .register = src_ra.h() })
                else
                    .umov(dst_ra.w(), src_ra.@"h[]"(0)),
                4 => .fmov(dst_ra.w(), .{ .register = src_ra.s() }),
                8 => .fmov(dst_ra.x(), .{ .register = src_ra.d() }),
            },
        },
        true => switch (src_ra.isVector()) {
            false => sz: switch (size) {
                else => return isel.fail("moveReg of {d} bytes from a general to a vector register", .{size}),
                2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                    .fmov(dst_ra.h(), .{ .register = src_ra.w() })
                else
                    continue :sz 4,
                4 => .fmov(dst_ra.s(), .{ .register = src_ra.w() }),
                8 => .fmov(dst_ra.d(), .{ .register = src_ra.x() }),
            },
            true => switch (size) {
                else => return isel.fail("moveReg of {d} bytes between vector registers", .{size}),
                2 => if (isel.target.cpu.has(.aarch64, .fullfp16))
                    .fmov(dst_ra.h(), .{ .register = src_ra.h() })
                else
                    .dup(dst_ra.h(), src_ra.@"h[]"(0)),
                4 => .fmov(dst_ra.s(), .{ .register = src_ra.s() }),
                8 => .fmov(dst_ra.d(), .{ .register = src_ra.d() }),
                16 => .orr(dst_ra.@"16b"(), src_ra.@"16b"(), .{ .register = src_ra.@"16b"() }),
            },
        },
    });
}

fn fill(isel: *Select, dst_ra: Register.Alias) codegen.Error!bool {
    switch (dst_ra) {
        else => {},
        Register.Alias.fp, .zr, .sp, .pc, .fpcr, .fpsr, .ffr => return false,
    }
    const dst_live_vi = isel.live_registers.getPtr(dst_ra);
    const dst_vi = switch (dst_live_vi.*) {
        _ => |dst_vi| dst_vi,
        .allocating => return false,
        .free => return true,
    };
    const src_ra = src_ra: {
        if (dst_vi.hint(isel)) |hint_ra| {
            assert(dst_live_vi.* == dst_vi);
            dst_live_vi.* = .allocating;
            defer dst_live_vi.* = dst_vi;
            if (try isel.fill(hint_ra)) {
                isel.saved_registers.insert(hint_ra);
                break :src_ra hint_ra;
            }
        }
        switch (if (dst_vi.isVector(isel)) isel.tryAllocVecReg() else isel.tryAllocIntReg()) {
            .allocated => |ra| break :src_ra ra,
            .fill_candidate, .out_of_registers => return isel.fillMemory(dst_ra),
        }
    };
    try dst_vi.liveIn(isel, src_ra, comptime &.initFill(.free));
    const src_live_vi = isel.live_registers.getPtr(src_ra);
    assert(src_live_vi.* == .allocating);
    src_live_vi.* = dst_vi;
    return true;
}

fn fillMemory(isel: *Select, dst_ra: Register.Alias) codegen.Error!bool {
    const dst_live_vi = isel.live_registers.getPtr(dst_ra);
    const dst_vi = switch (dst_live_vi.*) {
        _ => |dst_vi| dst_vi,
        .allocating => return false,
        .free => return true,
    };
    const dst_vi_ra = &dst_vi.get(isel).location_payload.small.register;
    assert(dst_vi_ra.* == dst_ra);
    const base_ra = if (dst_ra.isVector()) try isel.allocIntReg() else dst_ra;
    defer if (base_ra != dst_ra) isel.freeReg(base_ra);
    // A 3, 5, 6 or 7 byte part is assembled from narrower loads. Their scratch registers may evict
    // other values, never this one: it is marked as being allocated while they are chosen (without
    // that, the eviction picked this register again and recursed until the compiler's stack ran out).
    if (!dst_ra.isVector()) switch (dst_vi.size(isel)) {
        3, 5, 6, 7 => |size| {
            dst_live_vi.* = .allocating;
            defer dst_live_vi.* = dst_vi;
            try isel.loadReg(dst_ra, size, dst_vi.signedness(isel), base_ra, 0);
        },
        else => {},
    };
    if (dst_ra.isVector() or std.math.isPowerOfTwo(dst_vi.size(isel))) try isel.emit(switch (dst_vi.size(isel)) {
        else => unreachable,
        1 => if (dst_ra.isVector())
            .ldr(dst_ra.b(), .{ .base = base_ra.x() })
        else switch (dst_vi.signedness(isel)) {
            .signed => .ldrsb(dst_ra.w(), .{ .base = base_ra.x() }),
            .unsigned => .ldrb(dst_ra.w(), .{ .base = base_ra.x() }),
        },
        2 => if (dst_ra.isVector())
            .ldr(dst_ra.h(), .{ .base = base_ra.x() })
        else switch (dst_vi.signedness(isel)) {
            .signed => .ldrsh(dst_ra.w(), .{ .base = base_ra.x() }),
            .unsigned => .ldrh(dst_ra.w(), .{ .base = base_ra.x() }),
        },
        4 => .ldr(if (dst_ra.isVector()) dst_ra.s() else dst_ra.w(), .{ .base = base_ra.x() }),
        8 => .ldr(if (dst_ra.isVector()) dst_ra.d() else dst_ra.x(), .{ .base = base_ra.x() }),
        16 => .ldr(dst_ra.q(), .{ .base = base_ra.x() }),
    });
    dst_vi_ra.* = .zr;
    try dst_vi.address(isel, 0, base_ra);
    dst_live_vi.* = .free;
    return true;
}

/// Merges possibly differing value tracking into a consistent state.
///
/// At a conditional branch, if a value is expected in the same register on both
/// paths, or only expected in a register on only one path, tracking is updated:
///
///     $0 -> r0 // final state is now consistent with both paths
///      b.cond else
///     then:
///     $0 -> r0 // updated if not already consistent with else
///      ...
///      b end
///     else:
///     $0 -> r0
///      ...
///     end:
///
/// At a conditional branch, if a value is expected in different registers on
/// each path, mov instructions are emitted:
///
///     $0 -> r0 // final state is now consistent with both paths
///      b.cond else
///     then:
///     $0 -> r0 // updated to be consistent with else
///      mov x1, x0 // emitted to merge the inconsistent states
///     $0 -> r1
///      ...
///      b end
///     else:
///     $0 -> r0
///      ...
///     end:
///
/// At a loop, a value that is expected in a register at the repeats is updated:
///
///     $0 -> r0 // final state is now consistent with all paths
///     loop:
///     $0 -> r0 // updated to be consistent with the repeats
///      ...
///     $0 -> r0
///      b.cond loop
///      ...
///     $0 -> r0
///      b loop
///
/// At a loop, a value that is expected in a register at the top is filled:
///
///     $0 -> [sp, #A] // final state is now consistent with all paths
///     loop:
///     $0 -> [sp, #A] // updated to be consistent with the repeats
///      ldr x0, [sp, #A] // emitted to merge the inconsistent states
///     $0 -> r0
///      ...
///     $0 -> [sp, #A]
///      b.cond loop
///      ...
///     $0 -> [sp, #A]
///      b loop
///
/// At a loop, if a value that is expected in different registers on each path,
/// mov instructions are emitted:
///
///     $0 -> r0 // final state is now consistent with all paths
///     loop:
///     $0 -> r0 // updated to be consistent with the repeats
///      mov x1, x0 // emitted to merge the inconsistent states
///     $0 -> r1
///      ...
///     $0 -> r0
///      b.cond loop
///      ...
///     $0 -> r0
///      b loop
fn merge(
    isel: *Select,
    expected_live_registers: *const LiveRegisters,
    comptime opts: struct { fill_extra: bool = false },
) !void {
    var live_reg_it = isel.live_registers.iterator();
    while (live_reg_it.next()) |live_reg_entry| {
        const ra = live_reg_entry.key;
        const actual_vi = live_reg_entry.value;
        const expected_vi = expected_live_registers.get(ra);
        switch (expected_vi) {
            else => switch (actual_vi.*) {
                _ => {},
                .allocating => unreachable,
                .free => actual_vi.* = .allocating,
            },
            .free => {},
        }
    }
    live_reg_it = isel.live_registers.iterator();
    while (live_reg_it.next()) |live_reg_entry| {
        const ra = live_reg_entry.key;
        const actual_vi = live_reg_entry.value;
        const expected_vi = expected_live_registers.get(ra);
        switch (expected_vi) {
            _ => {
                switch (actual_vi.*) {
                    _ => _ = if (opts.fill_extra) {
                        assert(try isel.fillMemory(ra));
                        assert(actual_vi.* == .free);
                    },
                    .allocating => actual_vi.* = .free,
                    .free => unreachable,
                }
                try expected_vi.liveIn(isel, ra, expected_live_registers);
            },
            .allocating => if (if (opts.fill_extra) try isel.fillMemory(ra) else try isel.fill(ra)) {
                assert(actual_vi.* == .free);
                actual_vi.* = .allocating;
            },
            .free => if (opts.fill_extra) assert(try isel.fillMemory(ra) and actual_vi.* == .free),
        }
    }
    live_reg_it = isel.live_registers.iterator();
    while (live_reg_it.next()) |live_reg_entry| {
        const ra = live_reg_entry.key;
        const actual_vi = live_reg_entry.value;
        const expected_vi = expected_live_registers.get(ra);
        switch (expected_vi) {
            _ => {
                assert(actual_vi.* == .allocating and expected_vi.register(isel) == ra);
                actual_vi.* = expected_vi;
            },
            .allocating => assert(actual_vi.* == .allocating),
            .free => if (opts.fill_extra) assert(actual_vi.* == .free),
        }
    }
}

const call = struct {
    const param_reg: Value.Index = @fromBackingInt(@intCast(@backingInt(Value.Index.allocating) - 2));
    const callee_clobbered_reg: Value.Index = @fromBackingInt(@intCast(@backingInt(Value.Index.allocating) - 1));
    const caller_saved_regs: LiveRegisters = .init(.{
        .r0 = param_reg,
        .r1 = param_reg,
        .r2 = param_reg,
        .r3 = param_reg,
        .r4 = param_reg,
        .r5 = param_reg,
        .r6 = param_reg,
        .r7 = param_reg,
        .r8 = param_reg,
        .r9 = callee_clobbered_reg,
        .r10 = callee_clobbered_reg,
        .r11 = callee_clobbered_reg,
        .r12 = callee_clobbered_reg,
        .r13 = callee_clobbered_reg,
        .r14 = callee_clobbered_reg,
        .r15 = callee_clobbered_reg,
        .r16 = callee_clobbered_reg,
        .r17 = callee_clobbered_reg,
        .r18 = callee_clobbered_reg,
        .r19 = .free,
        .r20 = .free,
        .r21 = .free,
        .r22 = .free,
        .r23 = .free,
        .r24 = .free,
        .r25 = .free,
        .r26 = .free,
        .r27 = .free,
        .r28 = .free,
        .r29 = .free,
        .r30 = callee_clobbered_reg,
        .zr = .free,
        .sp = .free,

        .pc = .free,

        .v0 = param_reg,
        .v1 = param_reg,
        .v2 = param_reg,
        .v3 = param_reg,
        .v4 = param_reg,
        .v5 = param_reg,
        .v6 = param_reg,
        .v7 = param_reg,
        .v8 = .free,
        .v9 = .free,
        .v10 = .free,
        .v11 = .free,
        .v12 = .free,
        .v13 = .free,
        .v14 = .free,
        .v15 = .free,
        .v16 = callee_clobbered_reg,
        .v17 = callee_clobbered_reg,
        .v18 = callee_clobbered_reg,
        .v19 = callee_clobbered_reg,
        .v20 = callee_clobbered_reg,
        .v21 = callee_clobbered_reg,
        .v22 = callee_clobbered_reg,
        .v23 = callee_clobbered_reg,
        .v24 = callee_clobbered_reg,
        .v25 = callee_clobbered_reg,
        .v26 = callee_clobbered_reg,
        .v27 = callee_clobbered_reg,
        .v28 = callee_clobbered_reg,
        .v29 = callee_clobbered_reg,
        .v30 = callee_clobbered_reg,
        .v31 = callee_clobbered_reg,

        .fpcr = .free,
        .fpsr = .free,

        .p0 = callee_clobbered_reg,
        .p1 = callee_clobbered_reg,
        .p2 = callee_clobbered_reg,
        .p3 = callee_clobbered_reg,
        .p4 = callee_clobbered_reg,
        .p5 = callee_clobbered_reg,
        .p6 = callee_clobbered_reg,
        .p7 = callee_clobbered_reg,
        .p8 = callee_clobbered_reg,
        .p9 = callee_clobbered_reg,
        .p10 = callee_clobbered_reg,
        .p11 = callee_clobbered_reg,
        .p12 = callee_clobbered_reg,
        .p13 = callee_clobbered_reg,
        .p14 = callee_clobbered_reg,
        .p15 = callee_clobbered_reg,

        .ffr = .free,
    });
    fn prepareReturn(isel: *Select) !void {
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| switch (caller_saved_regs.get(live_reg_entry.key)) {
            else => unreachable,
            param_reg, callee_clobbered_reg => switch (live_reg_entry.value.*) {
                _ => {},
                .allocating => unreachable,
                .free => live_reg_entry.value.* = .allocating,
            },
            .free => {},
        };
    }
    fn returnFill(isel: *Select, ra: Register.Alias) !void {
        const live_vi = isel.live_registers.getPtr(ra);
        if (try isel.fill(ra)) {
            assert(live_vi.* == .free);
            live_vi.* = .allocating;
        }
        assert(live_vi.* == .allocating);
    }
    fn returnLiveIn(isel: *Select, vi: Value.Index, ra: Register.Alias) !void {
        try vi.defLiveIn(isel, ra, &caller_saved_regs);
    }
    fn finishReturn(isel: *Select) !void {
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| {
            switch (live_reg_entry.value.*) {
                _ => |live_vi| switch (live_vi.size(isel)) {
                    else => unreachable,
                    // Odd sizes (a 3, 5, 6 or 7 byte part) load and store like the
                    // power-of-two sizes: `loadReg`/`storeReg` handle all of 1...8.
                    1...8 => {},
                    16 => {
                        assert(try isel.fillMemory(live_reg_entry.key));
                        assert(live_reg_entry.value.* == .free);
                        switch (caller_saved_regs.get(live_reg_entry.key)) {
                            else => unreachable,
                            param_reg, callee_clobbered_reg => live_reg_entry.value.* = .allocating,
                            .free => {},
                        }
                        continue;
                    },
                },
                .allocating, .free => {},
            }
            switch (caller_saved_regs.get(live_reg_entry.key)) {
                else => unreachable,
                param_reg, callee_clobbered_reg => switch (live_reg_entry.value.*) {
                    _ => {
                        assert(try isel.fill(live_reg_entry.key));
                        assert(live_reg_entry.value.* == .free);
                        live_reg_entry.value.* = .allocating;
                    },
                    .allocating => {},
                    // A scratch register of the code that stores the result took it from a value.
                    .free => live_reg_entry.value.* = .allocating,
                },
                .free => {},
            }
        }
    }
    fn prepareCallee(isel: *Select) !void {
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| switch (caller_saved_regs.get(live_reg_entry.key)) {
            else => unreachable,
            param_reg => assert(live_reg_entry.value.* == .allocating),
            callee_clobbered_reg => isel.freeReg(live_reg_entry.key),
            .free => {},
        };
    }
    fn finishCallee(_: *Select) !void {}
    /// Whether compiler_rt takes and returns a float of `bits` bits as two integers. The code around a
    /// call has it in vector registers in either case: it moves right before and after the `bl`, where
    /// the parameter registers hold nothing else.
    fn isSoftFloat(isel: *const Select, bits: u16) bool {
        return bits == 128 and std.sig.target.compilerRtFloatAbi(isel.target, bits) == .soft;
    }
    /// Emitted before the `bl`, so it executes after it.
    fn softFloatReturn(isel: *Select, bits: u16) !void {
        if (!isSoftFloat(isel, bits)) return;
        try isel.emit(.fmov(Register.Alias.v0.@"d[]"(1), .{ .register = .x1 }));
        try isel.emit(.fmov(Register.Alias.v0.d(), .{ .register = .x0 }));
    }
    /// Emitted after the `bl`, so it executes before it. `first_ra` gets the low half of the first one.
    fn softFloatParams(isel: *Select, bits: u16, count: u5, first_ra: Register.Alias) !void {
        if (!isSoftFloat(isel, bits)) return;
        for (0..count) |index| {
            const vec_ra: Register.Alias = @fromBackingInt(@intCast(@backingInt(Register.Alias.v0) + index));
            const lo_ra: Register.Alias = @fromBackingInt(@intCast(@backingInt(first_ra) + 2 * index));
            const hi_ra: Register.Alias = @fromBackingInt(@intCast(@backingInt(first_ra) + 2 * index + 1));
            try isel.emit(.fmov(hi_ra.x(), .{ .register = vec_ra.@"d[]"(1) }));
            try isel.emit(.fmov(lo_ra.x(), .{ .register = vec_ra.d() }));
        }
    }
    fn prepareParams(_: *Select) !void {}
    fn paramLiveOut(isel: *Select, vi: Value.Index, ra: Register.Alias) !void {
        if (!ra.isVector()) {
            var part_it = vi.parts(isel);
            if (part_it.only()) |part_vi| {
                // A float in a general register, as Windows passes it to a variadic function.
                if (part_vi.isVector(isel)) return paramRegion(isel, vi, 0, vi.size(isel), .unsigned, ra);
            } else while (part_it.next()) |part_vi| {
                if (part_vi.isVector(isel)) return paramRegion(isel, vi, 0, vi.size(isel), .unsigned, ra);
            }
        }
        isel.freeReg(ra);
        try vi.liveOut(isel, ra);
        const live_vi = isel.live_registers.getPtr(ra);
        if (live_vi.* == .free) live_vi.* = .allocating;
    }
    /// Pass the `size` bytes at `offset` of `vi` in `ra`, loading them from `vi`'s memory image.
    fn paramRegion(isel: *Select, vi: Value.Index, offset: u64, region_size: u64, signedness: std.lang.Signedness, ra: Register.Alias) !void {
        isel.freeReg(ra);
        try vi.liveOutRegion(isel, offset, region_size, signedness, ra);
        const live_vi = isel.live_registers.getPtr(ra);
        if (live_vi.* == .free) live_vi.* = .allocating;
    }
    fn paramAddress(isel: *Select, vi: Value.Index, ra: Register.Alias) !void {
        isel.freeReg(ra);
        try vi.address(isel, 0, ra);
        const live_vi = isel.live_registers.getPtr(ra);
        if (live_vi.* == .free) live_vi.* = .allocating;
    }
    fn paramFieldAddress(isel: *Select, vi: Value.Index, _: ZigType, field_offset: u64, ra: Register.Alias) !void {
        isel.freeReg(ra);
        try vi.address(isel, field_offset, ra);
        const live_vi = isel.live_registers.getPtr(ra);
        if (live_vi.* == .free) live_vi.* = .allocating;
    }
    /// Place the address `base_ra + offset` into parameter register `ra`.
    /// Instructions are emitted in prepend (reverse-execution) order, matching
    /// `Value.address`: the `hi12` add is emitted first so it executes last.
    fn paramReg(isel: *Select, base_ra: Register.Alias, offset: u64, ra: Register.Alias) !void {
        isel.freeReg(ra);
        if (offset == 0) {
            try isel.emit(.orr(ra.x(), .xzr, .{ .register = base_ra.x() }));
        } else {
            try isel.addOffset(.add, ra, base_ra, offset);
        }
        const live_vi = isel.live_registers.getPtr(ra);
        if (live_vi.* == .free) live_vi.* = .allocating;
    }
    fn finishParams(isel: *Select) !void {
        var live_reg_it = isel.live_registers.iterator();
        while (live_reg_it.next()) |live_reg_entry| switch (caller_saved_regs.get(live_reg_entry.key)) {
            else => unreachable,
            param_reg => switch (live_reg_entry.value.*) {
                _ => {},
                .allocating => live_reg_entry.value.* = .free,
                .free => unreachable,
            },
            callee_clobbered_reg, .free => {},
        };
    }
};

pub const CallAbiIterator = struct {
    /// Next General-purpose Register Number
    ngrn: Register.Alias,
    /// Next SIMD and Floating-point Register Number
    nsrn: Register.Alias,
    /// next stacked argument address
    nsaa: u24,
    /// Windows passes every argument of a variadic function, floats too, as if all were on the stack,
    /// with the first 64 bytes in x0 to x7.
    windows_var_args: enum {
        no,
        /// A call: those registers, then the stack.
        caller,
        /// The function itself, which has stored x0 to x7 below the stack arguments: all in memory.
        callee,
    } = .no,
    /// A value has its first half in x7 and the other half on the stack.
    halves_apart: bool = false,
    /// C's functions, for the optimizer (opt.sig): a union of floats goes as a struct of them does.
    unions: bool = false,

    pub const ngrn_start: Register.Alias = .r0;
    pub const ngrn_end: Register.Alias = .r8;
    pub const nsrn_start: Register.Alias = .v0;
    pub const nsrn_end: Register.Alias = .v8;
    pub const nsaa_start: u42 = 0;

    pub const init: CallAbiIterator = .{
        // A.1
        .ngrn = ngrn_start,
        // A.2
        .nsrn = nsrn_start,
        // A.3
        .nsaa = nsaa_start,
    };

    pub fn param(it: *CallAbiIterator, isel: *Select, ty: ZigType) !?Value.Index {
        const zcu = isel.pt.zcu;
        const ip = &zcu.intern_pool;

        if (!ty.hasRuntimeBits(zcu)) return null;
        try isel.values.ensureUnusedCapacity(zcu.gpa, Value.max_parts);
        const wip_vi = isel.initValue(ty);
        type_key: switch (ip.indexToKey(ty.toIntern())) {
            else => return isel.fail("CallAbiIterator.param({f})", .{isel.fmtType(ty)}),
            .int_type => |int_type| switch (int_type.bits) {
                0 => unreachable,
                1...16 => {
                    wip_vi.setSignedness(isel, int_type.signedness);
                    // C.7
                    it.integer(isel, wip_vi);
                },
                // C.7
                17...64 => it.integer(isel, wip_vi),
                // C.9
                65...128 => it.integers(isel, wip_vi, @splat(@divExact(wip_vi.size(isel), 2))),
                else => it.indirect(isel, wip_vi),
            },
            .array_type => switch (wip_vi.size(isel)) {
                0 => unreachable,
                1...8 => it.integer(isel, wip_vi),
                9...16 => |size| it.integers(isel, wip_vi, .{ 8, size - 8 }),
                else => it.indirect(isel, wip_vi),
            },
            // C.1: short vectors (8 and 16 bytes) go in SIMD registers; other vectors are passed as
            // composites of their size.
            .vector_type => switch (wip_vi.size(isel)) {
                0 => unreachable,
                8, 16 => it.vector(isel, wip_vi),
                1...7 => it.integer(isel, wip_vi),
                9...15 => |size| it.integers(isel, wip_vi, .{ 8, size - 8 }),
                else => it.indirect(isel, wip_vi),
            },
            .ptr_type => |ptr_type| switch (ptr_type.flags.size) {
                .one, .many, .c => continue :type_key .{ .int_type = .{
                    .signedness = .unsigned,
                    .bits = 64,
                } },
                .slice => it.integers(isel, wip_vi, @splat(8)),
            },
            .opt_type => |child_type| if (ty.optionalReprIsPayload(zcu))
                continue :type_key ip.indexToKey(child_type)
            else switch (ZigType.fromInterned(child_type).abiSize(zcu)) {
                // Only the flag, but as long as the alignment of the payload.
                0 => switch (wip_vi.size(isel)) {
                    0 => unreachable,
                    1 => continue :type_key .{ .simple_type = .bool },
                    2...8 => it.integer(isel, wip_vi),
                    else => it.indirect(isel, wip_vi),
                },
                // The has-value flag byte sits at offset `child_size`. It can be read as
                // its own register part only when that offset lands on an 8-byte register
                // boundary (i.e. `child_size` is a multiple of 8): then the value splits
                // into `[0, child_size)` payload words plus a clean `[child_size, 1]` flag
                // register. When the flag would fall in the middle of a register (any
                // other `child_size`, e.g. a 12-byte `?Token` payload), splitting the
                // register to isolate the flag byte leaks the sibling payload-tail part,
                // so such optionals are passed indirectly (by reference) instead. This is
                // permitted by AAPCS and keeps both caller and callee consistent.
                8 => it.integers(isel, wip_vi, .{ 8, 1 }),
                else => it.indirect(isel, wip_vi),
            },
            .anyframe_type => unreachable,
            .error_union_type => |error_union_type| switch (wip_vi.size(isel)) {
                0 => unreachable,
                1...8 => it.integer(isel, wip_vi),
                9...16 => {
                    var sizes: [2]u64 = @splat(0);
                    const payload_ty: ZigType = .fromInterned(error_union_type.payload_type);
                    {
                        const error_set_ty: ZigType = .fromInterned(error_union_type.error_set_type);
                        const offset = codegen.errUnionErrorOffset(payload_ty, zcu);
                        const end = offset % 8 + error_set_ty.abiSize(zcu);
                        const part_index: usize = @intCast(offset / 8);
                        sizes[part_index] = @max(sizes[part_index], @min(end, 8));
                        if (end > 8) sizes[part_index + 1] = @max(sizes[part_index + 1], end - 8);
                    }
                    {
                        const offset = codegen.errUnionPayloadOffset(payload_ty, zcu);
                        const end = offset % 8 + payload_ty.abiSize(zcu);
                        const part_index: usize = @intCast(offset / 8);
                        sizes[part_index] = @max(sizes[part_index], @min(end, 8));
                        if (end > 8) sizes[part_index + 1] = @max(sizes[part_index + 1], end - 8);
                    }
                    it.integers(isel, wip_vi, sizes);
                },
                else => it.indirect(isel, wip_vi),
            },
            .simple_type => |simple_type| switch (simple_type) {
                .f16, .f32, .f64, .f128, .c_longdouble => it.vector(isel, wip_vi),
                .f80 => continue :type_key .{ .int_type = .{ .signedness = .unsigned, .bits = 80 } },
                .usize,
                .isize,
                .c_char,
                .c_short,
                .c_ushort,
                .c_int,
                .c_uint,
                .c_long,
                .c_ulong,
                .c_longlong,
                .c_ulonglong,
                => continue :type_key .{ .int_type = ty.intInfo(zcu) },
                // B.1
                .anyopaque => it.indirect(isel, wip_vi),
                .bool => continue :type_key .{ .int_type = .{ .signedness = .unsigned, .bits = 1 } },
                .anyerror => continue :type_key .{ .int_type = .{
                    .signedness = .unsigned,
                    .bits = zcu.errorSetBits(),
                } },
                .void,
                .type,
                .comptime_int,
                .comptime_float,
                .noreturn,
                .null,
                .undefined,
                .enum_literal,
                .adhoc_inferred_error_set,
                .generic_poison,
                => unreachable,
            },
            .struct_type => {
                const loaded_struct = ip.loadStructType(ty.toIntern());
                switch (loaded_struct.layout) {
                    .auto, .@"extern" => {},
                    .@"bitpack" => continue :type_key ip.indexToKey(loaded_struct.bitpack_backing_int_type),
                }
                const size = wip_vi.size(isel);
                if (it.unions) if (floatsOfUnion(zcu, ty)) |fdt| {
                    it.vectors(isel, wip_vi, fdt, @intCast(@shrExact(size, fdt.log2Size())));
                    break :type_key;
                };
                if (size <= 16 * 4) homogeneous_aggregate: {
                    const fdt = homogeneousStructBaseType(zcu, &loaded_struct) orelse break :homogeneous_aggregate;
                    const parts_len = @shrExact(size, fdt.log2Size());
                    if (parts_len > 4) break :homogeneous_aggregate;
                    it.vectors(isel, wip_vi, fdt, @intCast(parts_len));
                    break :type_key;
                }
                switch (size) {
                    0 => unreachable,
                    1...8 => it.integer(isel, wip_vi),
                    9...16 => {
                        var part_offset: u64 = 0;
                        var part_sizes: [2]u64 = undefined;
                        var parts_len: Value.PartsLen = 0;
                        var next_field_end: u64 = 0;
                        var field_it = loaded_struct.iterateRuntimeOrder(ip);
                        while (part_offset < size) {
                            const field_end = next_field_end;
                            const next_field_begin = if (field_it.next()) |field_index| next_field_begin: {
                                const field_ty: ZigType = .fromInterned(loaded_struct.field_types.get(ip)[field_index]);
                                const next_field_begin = switch (loaded_struct.field_aligns.getOrNone(ip, field_index)) {
                                    .none => field_ty.abiAlignment(zcu),
                                    else => |field_align| field_align,
                                }.forward(field_end);
                                next_field_end = next_field_begin + field_ty.abiSize(zcu);
                                break :next_field_begin next_field_begin;
                            } else std.mem.alignForward(u64, size, 8);
                            while (next_field_begin - part_offset >= 8) {
                                // A single field (such as a slice) can span both
                                // general-register lanes of a small aggregate.
                                const part_size = @min(field_end - part_offset, 8);
                                part_sizes[parts_len] = part_size;
                                assert(part_offset + part_size <= size);
                                parts_len += 1;
                                part_offset += part_size;
                                if (part_offset >= field_end) part_offset = next_field_begin;
                            }
                        }
                        assert(parts_len == part_sizes.len);
                        it.integers(isel, wip_vi, part_sizes);
                    },
                    else => it.indirect(isel, wip_vi),
                }
            },
            .tuple_type => |tuple_type| {
                const size = wip_vi.size(isel);
                if (size <= 16 * 4) homogeneous_aggregate: {
                    const fdt = homogeneousTupleBaseType(zcu, tuple_type) orelse break :homogeneous_aggregate;
                    const parts_len = @shrExact(size, fdt.log2Size());
                    if (parts_len > 4) break :homogeneous_aggregate;
                    it.vectors(isel, wip_vi, fdt, @intCast(parts_len));
                    break :type_key;
                }
                switch (size) {
                    0 => unreachable,
                    1...8 => it.integer(isel, wip_vi),
                    9...16 => {
                        var part_offset: u64 = 0;
                        var part_sizes: [2]u64 = undefined;
                        var parts_len: Value.PartsLen = 0;
                        var next_field_end: u64 = 0;
                        var field_index: usize = 0;
                        while (part_offset < size) {
                            const field_end = next_field_end;
                            const next_field_begin = while (field_index < tuple_type.types.len) {
                                defer field_index += 1;
                                if (tuple_type.values.get(ip)[field_index] != .none) continue;
                                const field_ty: ZigType = .fromInterned(tuple_type.types.get(ip)[field_index]);
                                const next_field_begin = field_ty.abiAlignment(zcu).forward(field_end);
                                next_field_end = next_field_begin + field_ty.abiSize(zcu);
                                break next_field_begin;
                            } else std.mem.alignForward(u64, size, 8);
                            while (next_field_begin - part_offset >= 8) {
                                const part_size = @min(field_end - part_offset, 8);
                                part_sizes[parts_len] = part_size;
                                assert(part_offset + part_size <= size);
                                parts_len += 1;
                                part_offset += part_size;
                                if (part_offset >= field_end) part_offset = next_field_begin;
                            }
                        }
                        assert(parts_len == part_sizes.len);
                        it.integers(isel, wip_vi, part_sizes);
                    },
                    else => it.indirect(isel, wip_vi),
                }
            },
            .union_type => {
                const loaded_union = ip.loadUnionType(ty.toIntern());
                switch (loaded_union.layout) {
                    .auto, .@"extern" => {},
                    .@"bitpack" => continue :type_key .{ .int_type = .{
                        .signedness = .unsigned,
                        .bits = @intCast(ty.bitSize(zcu)),
                    } },
                }
                if (it.unions) if (floatsOfUnion(zcu, ty)) |fdt| {
                    it.vectors(isel, wip_vi, fdt, @intCast(@shrExact(wip_vi.size(isel), fdt.log2Size())));
                    break :type_key;
                };
                switch (wip_vi.size(isel)) {
                    0 => unreachable,
                    1...8 => it.integer(isel, wip_vi),
                    9...16 => {
                        const union_layout = ZigType.getUnionLayout(loaded_union, zcu);
                        var sizes: [2]u64 = @splat(0);
                        if (union_layout.tag_size != 0) {
                            const offset = union_layout.tagOffset();
                            const end = offset % 8 + union_layout.tag_size;
                            const part_index: usize = @intCast(offset / 8);
                            sizes[part_index] = @max(sizes[part_index], @min(end, 8));
                            if (end > 8) sizes[part_index + 1] = @max(sizes[part_index + 1], end - 8);
                        }
                        {
                            const offset = union_layout.payloadOffset();
                            const end = offset % 8 + union_layout.payload_size;
                            const part_index: usize = @intCast(offset / 8);
                            sizes[part_index] = @max(sizes[part_index], @min(end, 8));
                            if (end > 8) sizes[part_index + 1] = @max(sizes[part_index + 1], end - 8);
                        }
                        it.integers(isel, wip_vi, sizes);
                    },
                    else => it.indirect(isel, wip_vi),
                }
            },
            .opaque_type, .func_type => continue :type_key .{ .simple_type = .anyopaque },
            .enum_type => continue :type_key ip.indexToKey(ip.loadEnumType(ty.toIntern()).int_tag_type),
            .error_set_type,
            .inferred_error_set_type,
            => continue :type_key .{ .simple_type = .anyerror },
            .undef,
            .simple_value,
            .@"extern",
            .func,
            .int,
            .err,
            .error_union,
            .enum_literal,
            .enum_tag,
            .float,
            .ptr,
            .slice,
            .opt,
            .aggregate,
            .un,
            .memoized_call,
            => unreachable, // values, not types
        }
        if (it.halves_apart) return isel.fail("a variable argument that is half in a register is not supported by this backend", .{});
        return wip_vi.ref(isel);
    }

    pub fn nonSysvVarArg(it: *CallAbiIterator, isel: *Select, ty: ZigType) !?Value.Index {
        if (it.windows_var_args != .no) return it.param(isel, ty);
        const ngrn = it.ngrn;
        defer it.ngrn = ngrn;
        it.ngrn = ngrn_end;
        const nsrn = it.nsrn;
        defer it.nsrn = nsrn;
        it.nsrn = nsrn_end;
        return it.param(isel, ty);
    }

    pub fn ret(it: *CallAbiIterator, isel: *Select, ty: ZigType) !?Value.Index {
        const wip_vi = try it.param(isel, ty) orelse return null;
        switch (wip_vi.parent(isel)) {
            .unallocated, .stack_slot => {},
            .value, .constant => unreachable,
            .address => |address_vi| {
                assert(address_vi.hint(isel) == ngrn_start);
                address_vi.setHint(isel, ngrn_end);
            },
        }
        return wip_vi;
    }

    pub const FundamentalDataType = enum {
        half,
        single,
        double,
        quad,
        vector64,
        vector128,
        fn log2Size(fdt: FundamentalDataType) u3 {
            return switch (fdt) {
                .half => 1,
                .single => 2,
                .double, .vector64 => 3,
                .quad, .vector128 => 4,
            };
        }
        fn size(fdt: FundamentalDataType) u64 {
            return @as(u64, 1) << fdt.log2Size();
        }
    };
    fn homogeneousAggregateBaseType(zcu: *Zcu, initial_ty: InternPool.Index) ?FundamentalDataType {
        const ip = &zcu.intern_pool;
        // Floats are integers there.
        if (general_only.needed(zcu.getTarget())) return null;
        var ty = initial_ty;
        return type_key: switch (ip.indexToKey(ty)) {
            else => null,
            .array_type => |array_type| {
                ty = array_type.child;
                continue :type_key ip.indexToKey(ty);
            },
            .vector_type => switch (ZigType.fromInterned(ty).abiSize(zcu)) {
                else => null,
                8 => .vector64,
                16 => .vector128,
            },
            .simple_type => |simple_type| switch (simple_type) {
                .f16 => .half,
                .f32 => .single,
                .f64 => .double,
                .f128 => .quad,
                .c_longdouble => switch (zcu.getTarget().cTypeBitSize(.longdouble).?) {
                    else => unreachable,
                    64 => .double,
                    80 => null,
                    128 => .quad,
                },
                else => null,
            },
            .struct_type => homogeneousStructBaseType(zcu, &ip.loadStructType(ty)),
            .tuple_type => |tuple_type| homogeneousTupleBaseType(zcu, tuple_type),
        };
    }
    /// Whether one vector register holds a whole `ty` of at most 16 bytes. `[3]f32` is made of floats, but
    /// there is no 12 byte load or store: it is split into parts, and `[3]f16` stays in a general register.
    fn fitsVectorRegister(zcu: *Zcu, ty: ZigType) bool {
        const size = ty.abiSize(zcu);
        return size > 0 and std.math.isPowerOfTwo(size) and homogeneousAggregateBaseType(zcu, ty.toIntern()) != null;
    }
    fn hasVectorAggregateAbi(zcu: *Zcu, ty: ZigType) bool {
        switch (ty.zigTypeTag(zcu)) {
            .@"struct" => {},
            else => return false,
        }
        const size = ty.abiSize(zcu);
        if (size > 16 * 4) return false;
        const fdt = homogeneousAggregateBaseType(zcu, ty.toIntern()) orelse return false;
        return @shrExact(size, fdt.log2Size()) <= 4;
    }
    fn homogeneousStructBaseType(zcu: *Zcu, loaded_struct: *const InternPool.LoadedStructType) ?FundamentalDataType {
        const ip = &zcu.intern_pool;
        var common_fdt: ?FundamentalDataType = null;
        for (0.., loaded_struct.field_types.get(ip)) |field_index, field_ty| {
            if (loaded_struct.field_is_comptime_bits.get(ip, field_index)) continue;
            if (loaded_struct.field_aligns.getOrNone(ip, field_index) != .none) return null;
            if (!ZigType.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;
            const fdt = homogeneousAggregateBaseType(zcu, field_ty) orelse return null;
            if (common_fdt == null) common_fdt = fdt else if (fdt != common_fdt) return null;
        }
        return common_fdt;
    }
    fn homogeneousTupleBaseType(zcu: *Zcu, tuple_type: InternPool.Key.TupleType) ?FundamentalDataType {
        const ip = &zcu.intern_pool;
        var common_fdt: ?FundamentalDataType = null;
        for (tuple_type.values.get(ip), tuple_type.types.get(ip)) |field_val, field_ty| {
            if (field_val != .none) continue;
            if (!ZigType.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;
            const fdt = homogeneousAggregateBaseType(zcu, field_ty) orelse return null;
            if (common_fdt == null) common_fdt = fdt else if (fdt != common_fdt) return null;
        }
        return common_fdt;
    }

    /// The same for a type of C with a union in it.
    fn unionBaseType(zcu: *Zcu, ty: ZigType) ?FundamentalDataType {
        const ip = &zcu.intern_pool;
        var common_fdt: ?FundamentalDataType = null;
        switch (ip.indexToKey(ty.toIntern())) {
            .union_type => {
                const loaded_union = ip.loadUnionType(ty.toIntern());
                if (loaded_union.layout != .@"extern") return null;
                for (loaded_union.field_types.get(ip)) |field_ty| {
                    if (!ZigType.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;
                    const fdt = unionBaseType(zcu, .fromInterned(field_ty)) orelse return null;
                    if (common_fdt == null) common_fdt = fdt else if (fdt != common_fdt) return null;
                }
            },
            .struct_type => {
                const loaded_struct = ip.loadStructType(ty.toIntern());
                if (loaded_struct.layout != .@"extern") return null;
                for (0.., loaded_struct.field_types.get(ip)) |field_index, field_ty| {
                    if (loaded_struct.field_is_comptime_bits.get(ip, field_index)) continue;
                    if (loaded_struct.field_aligns.getOrNone(ip, field_index) != .none) return null;
                    if (!ZigType.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;
                    const fdt = unionBaseType(zcu, .fromInterned(field_ty)) orelse return null;
                    if (common_fdt == null) common_fdt = fdt else if (fdt != common_fdt) return null;
                }
            },
            .array_type => |array_type| return unionBaseType(zcu, .fromInterned(array_type.child)),
            else => return homogeneousAggregateBaseType(zcu, ty.toIntern()),
        }
        return common_fdt;
    }
    /// What one to four floats or vectors are that AAPCS64 sees in `ty`, and `param` without `unions` does not.
    fn floatsOfUnion(zcu: *Zcu, ty: ZigType) ?FundamentalDataType {
        const size = ty.abiSize(zcu);
        if (size > 16 * 4 or homogeneousAggregateBaseType(zcu, ty.toIntern()) != null) return null;
        const fdt = unionBaseType(zcu, ty) orelse return null;
        return if (size % fdt.size() == 0 and size / fdt.size() <= 4) fdt else null;
    }
    /// Whether C has a value of type `ty`, or `back` a result, elsewhere than `param` and `ret` say.
    pub fn differs(zcu: *Zcu, ty: ZigType, back: bool) bool {
        if (!ty.hasRuntimeBits(zcu)) return false;
        switch (ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => return floatsOfUnion(zcu, ty) != null,
            .vector => {
                const size = ty.abiSize(zcu);
                // Each bit has a place of its own, or a wider lane.
                if (ty.childType(zcu).zigTypeTag(zcu) == .bool) return size <= 16 and (back or size > 4);
                if (back) return size < 8;
                // C has them as four bytes, not as the first of eight.
                return size <= 4 and zcu.getTarget().cpu.arch.endian() == .big;
            },
            else => return false,
        }
    }
    /// Whether that is so for any argument or the result of a function of C.
    pub fn anyDiffers(zcu: *Zcu, func_info: *const InternPool.Key.FuncType) bool {
        switch (func_info.cc) {
            .auto, .naked => return false,
            else => {},
        }
        if (differs(zcu, .fromInterned(func_info.return_type), true)) return true;
        for (func_info.param_types.get(&zcu.intern_pool)) |param_type| if (differs(zcu, .fromInterned(param_type), false)) return true;
        return false;
    }

    const Spec = struct {
        offset: u64,
        size: u64,
    };

    fn stack(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index) void {
        // C.12
        it.nsaa = @intCast(wip_vi.alignment(isel).forward(it.nsaa));
        const parent_vi = switch (wip_vi.parent(isel)) {
            .unallocated, .stack_slot => wip_vi,
            .address, .constant => unreachable,
            .value => |parent_vi| parent_vi,
        };
        switch (parent_vi.parent(isel)) {
            .unallocated => parent_vi.setParent(isel, .{ .stack_slot = .{
                .base = .sp,
                .offset = it.nsaa,
            } }),
            .stack_slot => {},
            .address, .value, .constant => unreachable,
        }
        it.nsaa += @intCast(wip_vi.size(isel));
    }

    fn integer(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index) void {
        assert(wip_vi.size(isel) <= 8);
        const natural_alignment = wip_vi.alignment(isel);
        assert(natural_alignment.order(.@"16").compare(.lte));
        wip_vi.setAlignment(isel, natural_alignment.maxStrict(.@"8"));
        if (it.ngrn == ngrn_end) return it.stack(isel, wip_vi);
        wip_vi.setHint(isel, it.ngrn);
        it.ngrn = @fromBackingInt(@intCast(@backingInt(it.ngrn) + 1));
    }

    fn integers(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index, part_sizes: [2]u64) void {
        assert(wip_vi.size(isel) <= 16);
        const natural_alignment = wip_vi.alignment(isel);
        assert(natural_alignment.order(.@"16").compare(.lte));
        wip_vi.setAlignment(isel, natural_alignment.maxStrict(.@"8"));
        // C.8
        if (natural_alignment == .@"16") it.ngrn = @fromBackingInt(@intCast(std.mem.alignForward(
            @typeInfo(Register.Alias).@"enum".tag_type,
            @backingInt(it.ngrn),
            2,
        )));
        // C.11, C.13: a value that needs more general registers than remain is passed on the stack whole and
        // takes the remaining registers out of use. Giving its first part x7 sent the second part to `stack`,
        // which placed the whole value at NSAA but advanced NSAA by only that part: the next stack argument
        // overlapped the value's second half.
        if (@backingInt(it.ngrn) + part_sizes.len > @backingInt(ngrn_end)) {
            if (it.windows_var_args == .caller and it.ngrn != ngrn_end) it.halves_apart = true;
            it.ngrn = ngrn_end;
            return it.stack(isel, wip_vi);
        }
        wip_vi.setParts(isel, part_sizes.len);
        for (0.., part_sizes) |part_index, part_size|
            it.integer(isel, wip_vi.addPart(isel, 8 * part_index, part_size));
    }

    /// A float, or a struct or vector of them, that goes in general registers.
    fn general(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index) void {
        switch (wip_vi.size(isel)) {
            0...8 => it.integer(isel, wip_vi),
            9...16 => |size| it.integers(isel, wip_vi, .{ 8, size - 8 }),
            else => it.indirect(isel, wip_vi),
        }
    }

    fn vector(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index) void {
        assert(wip_vi.size(isel) <= 16);
        if (it.windows_var_args == .caller or isel.only_general) return it.general(isel, wip_vi);
        const natural_alignment = wip_vi.alignment(isel);
        assert(natural_alignment.order(.@"16").compare(.lte));
        wip_vi.setAlignment(isel, natural_alignment.maxStrict(.@"8"));
        wip_vi.setIsVector(isel);
        if (it.nsrn == nsrn_end) return it.stack(isel, wip_vi);
        wip_vi.setHint(isel, it.nsrn);
        it.nsrn = @fromBackingInt(@intCast(@backingInt(it.nsrn) + 1));
    }

    fn vectors(
        it: *CallAbiIterator,
        isel: *Select,
        wip_vi: Value.Index,
        fdt: FundamentalDataType,
        parts_len: Value.PartsLen,
    ) void {
        const fdt_log2_size = fdt.log2Size();
        assert(wip_vi.size(isel) == @shlExact(@as(u9, parts_len), fdt_log2_size));
        if (it.windows_var_args == .caller or isel.only_general or (it.windows_var_args == .callee and wip_vi.size(isel) > 16))
            return it.general(isel, wip_vi);
        const natural_alignment = wip_vi.alignment(isel);
        assert(natural_alignment.order(.@"16").compare(.lte));
        wip_vi.setAlignment(isel, natural_alignment.maxStrict(.@"8"));
        if (@backingInt(it.nsrn) > @backingInt(nsrn_end) - parts_len) return it.stack(isel, wip_vi);
        if (parts_len == 1) return it.vector(isel, wip_vi);
        wip_vi.setParts(isel, parts_len);
        const fdt_size = @as(u64, 1) << fdt_log2_size;
        for (0..parts_len) |part_index|
            it.vector(isel, wip_vi.addPart(isel, part_index << fdt_log2_size, fdt_size));
    }

    fn indirect(it: *CallAbiIterator, isel: *Select, wip_vi: Value.Index) void {
        const wip_address_vi = isel.initValue(.usize);
        wip_vi.setParent(isel, .{ .address = wip_address_vi });
        it.integer(isel, wip_address_vi);
    }
};

const Air = @import("../../Air.sig");
const assert = std.safety.assert;
const codegen = @import("../../codegen.sig");
const Constant = @import("../../Value.sig");
const InternPool = @import("../../InternPool.sig");
const Module = @import("../../Module.sig");
const Register = codegen.aarch64.encoding.Register;
const Select = @This();
const general_only = @import("../general_only.sig");
const stack_protector = @import("../stack_protector.sig");
const std = @import("std");
const tracking_log = std.log.scoped(.tracking);
const wip_mir_log = std.log.scoped(.@"wip-mir");
const Zcu = @import("../../Zcu.sig");
const zpm_assembler = @import("assembler.sig");
const ZigType = @import("../../Type.sig");

/// One byte of a byte-sized aggregate element: its integer value (either
/// signedness), 0xaa when undefined, or null for any other key (the caller
/// then takes the general path).
fn constByte(ip: *const InternPool, index: InternPool.Index) ?u8 {
    return switch (ip.indexToKey(index)) {
        .undef => 0xaa,
        .int => |int| switch (int.storage) {
            .u64 => |value| @truncate(value),
            .i64 => |value| @truncate(@as(u64, @bitCast(value))),
            else => null,
        },
        else => null,
    };
}
