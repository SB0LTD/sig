//! This file contains the functionality for emitting x86_64 MIR as machine code

lower: Lower,
bin_file: *link.File,
pt: Zcu.PerThread,
atom_id: link.File.AtomId,
/// `.none` for what is generated for a type.
func_index: InternPool.Index,
/// How far away things may be.
reach: enum {
    /// Everything is within 2 GB, or in the lowest or highest 2 GB.
    near,
    /// The functions are. (`-mcmodel=medium`)
    near_code,
    /// Nothing is. (`-mcmodel=large`)
    far,
} = .near,
debug_output: link.File.DebugInfoOutput,
w: *std.Io.Writer,

prev_di_loc: Loc,
/// Relative to the beginning of `code`.
prev_di_pc: usize,

code_offset_mapping: std.ArrayList(u32),
relocs: std.ArrayList(Reloc),
/// How many bytes the instructions before each one take at most; empty: nobody asks (`measure`).
most: std.ArrayList(u32) = .empty,
table_relocs: std.ArrayList(TableReloc),

pub const Error = Lower.Error || codegen.Error || std.Io.Writer.Error || error{
    EmitFail,
} || std.posix.MMapError || std.posix.MRemapError || link.File.UpdateDebugInfoError;

pub fn emitMir(emit: *Emit) Error!void {
    const comp = emit.bin_file.comp;
    const gpa = comp.gpa;
    const mod = if (emit.func_index == .none) comp.root_mod else emit.pt.zcu.navFileScope(emit.pt.zcu.funcInfo(emit.func_index).owner_nav).mod.?;
    emit.reach = if (emit.bin_file.cast(.elf) == null and emit.bin_file.cast(.elf2) == null) .near else switch (mod.code_model) {
        .medium => .near_code,
        .large => .far,
        else => .near,
    };
    // One more for the end: a jump to code that is never reached can go there.
    try emit.code_offset_mapping.resize(gpa, emit.lower.mir.instructions.len + 1);
    emit.relocs.clearRetainingCapacity();
    emit.most.clearRetainingCapacity();
    if (mod.optimize_mode != .debug and emit.reach == .near and emit.lower.mir.coverage.len == 0) try emit.measure();
    emit.table_relocs.clearRetainingCapacity();
    var local_index: usize = 0;
    // Jumps right behind one through a register may be a table of them, which counts on their length.
    var table = false;
    var ends_in_call = false;
    const coverage_base: i32 = @intCast(emit.pt.zcu.fuzz_points.items.len);
    var coverage = emit.lower.mir.coverage;
    for (0..emit.lower.mir.instructions.len) |mir_i| {
        const mir_index: Mir.Inst.Index = @intCast(mir_i);
        emit.code_offset_mapping.items[mir_index] = @intCast(emit.w.end);
        const lowered = try emit.lower.lowerMir(mir_index);
        const counts = coverage.len != 0 and coverage[0] == mir_index;
        // `add byte ptr [register + number]`
        if (counts) emit.lower.result_insts[0].ops[0].mem.sib.disp += coverage_base;
        defer if (counts) {
            coverage = coverage[1..];
        };
        var lowered_relocs = lowered.relocs;
        lowered_inst: for (lowered.insts, 0..) |lowered_inst, lowered_index| {
            if (lowered_inst.prefix == .directive) {
                const start_offset: u32 = @intCast(emit.w.end);
                switch (emit.debug_output) {
                    inline .dwarf, .dwarf2, .eh_frame => |dwarf| switch (lowered_inst.encoding.mnemonic) {
                        .@".cfi_def_cfa" => try dwarf.genCfa(start_offset, .{ .def_cfa = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_def_cfa_register" => try dwarf.genCfa(start_offset, .{
                            .def_cfa_register = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_def_cfa_offset" => try dwarf.genCfa(start_offset, .{
                            .def_cfa_offset = lowered_inst.ops[0].imm.signed,
                        }),
                        .@".cfi_adjust_cfa_offset" => try dwarf.genCfa(start_offset, .{
                            .adjust_cfa_offset = lowered_inst.ops[0].imm.signed,
                        }),
                        .@".cfi_offset" => try dwarf.genCfa(start_offset, .{ .offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_val_offset" => try dwarf.genCfa(start_offset, .{ .val_offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_rel_offset" => try dwarf.genCfa(start_offset, .{ .rel_offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_register" => try dwarf.genCfa(start_offset, .{ .register = .{
                            lowered_inst.ops[0].reg.dwarfNum(),
                            lowered_inst.ops[1].reg.dwarfNum(),
                        } }),
                        .@".cfi_restore" => try dwarf.genCfa(start_offset, .{
                            .restore = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_undefined" => try dwarf.genCfa(start_offset, .{
                            .undefined = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_same_value" => try dwarf.genCfa(start_offset, .{
                            .same_value = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_remember_state" => try dwarf.genCfa(start_offset, .remember_state),
                        .@".cfi_restore_state" => try dwarf.genCfa(start_offset, .restore_state),
                        .@".cfi_escape" => try dwarf.genCfa(start_offset, .{
                            .escape = lowered_inst.ops[0].bytes,
                        }),
                        else => unreachable,
                    },
                    .code_view, .none => {},
                }
                continue;
            }
            var reloc_info_buf: [2]RelocInfo = undefined;
            var reloc_info_index: usize = 0;
            const ip = &emit.pt.zcu.intern_pool;
            while (lowered_relocs.len > 0 and
                lowered_relocs[0].lowered_inst_index == lowered_index) : ({
                lowered_relocs = lowered_relocs[1..];
                reloc_info_index += 1;
            }) reloc_info_buf[reloc_info_index] = .{
                .op_index = lowered_relocs[0].op_index,
                .off = lowered_relocs[0].off,
                .target = target: switch (lowered_relocs[0].target) {
                    .inst => |inst| .{ .inst = inst },
                    .table => .table,
                    .nav => |nav| {
                        const symbol_id = try emit.bin_file.navSymbol(nav);
                        const target_symbol: RelocInfo.Target.Symbol = if (ip.getNav(nav).getExtern(ip)) |@"extern"| .{
                            .symbol = symbol_id,
                            .is_extern = switch (@"extern".visibility) {
                                .default => true,
                                .hidden, .protected => false,
                            },
                            .is_dll_import = @"extern".is_dll_import,
                            .force_pcrel_direct = switch (@"extern".relocation) {
                                .any => false,
                                .pcrel => true,
                            },
                        } else .{ .symbol = symbol_id, .is_extern = false };
                        if (ip.getNav(nav).resolved.?.@"threadlocal" and comp.config.any_non_single_threaded) {
                            break :target .{ .tlv = target_symbol };
                        } else {
                            break :target .{ .symbol = target_symbol };
                        }
                    },
                    .uav => |uav| .{ .symbol = .{
                        .symbol = try emit.bin_file.uavSymbol(
                            emit.pt,
                            uav.val,
                            Type.fromInterned(uav.orig_ty).ptrAlignment(emit.pt.zcu),
                        ),
                        .is_extern = false,
                    } },
                    .lazy_sym => |lazy_sym| .{ .symbol = .{
                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file|
                            @fromBackingInt(@intCast(
                                elf_file.zigObjectPtr().?.getOrCreateMetadataForLazySymbol(elf_file, emit.pt, lazy_sym) catch |err|
                                    return emit.fail("{s} creating lazy symbol", .{@errorName(err)}),
                            ))
                        else if (emit.bin_file.cast(.elf2)) |elf|
                            try elf.lazySymbol(lazy_sym)
                        else if (emit.bin_file.cast(.macho)) |macho_file|
                            @fromBackingInt(@intCast(macho_file.getZigObject().?.getOrCreateMetadataForLazySymbol(macho_file, emit.pt, lazy_sym) catch |err|
                                return emit.fail("{s} creating lazy symbol", .{@errorName(err)})))
                        else if (emit.bin_file.cast(.coff)) |coff|
                            @fromBackingInt(@intCast(@backingInt(try coff.lazySymbol(lazy_sym))))
                        else
                            return emit.fail("lazy symbols unimplemented for {s}", .{@tagName(emit.bin_file.tag)}),
                        .is_extern = false,
                    } },
                    .extern_func => |extern_func| .{ .symbol = .{
                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file|
                            @fromBackingInt(@intCast(try elf_file.getGlobalSymbol(extern_func.toSlice(&emit.lower.mir).?, null)))
                        else if (emit.bin_file.cast(.elf2)) |elf| try elf.externSymbol(.{
                            .name = extern_func.toSlice(&emit.lower.mir).?,
                            .lib_name = null,
                            .type = if (stack_protector.isVariable(extern_func.toSlice(&emit.lower.mir).?)) .OBJECT else .FUNC,
                        }) else if (emit.bin_file.cast(.macho)) |macho_file|
                            @fromBackingInt(@intCast(try macho_file.getGlobalSymbol(extern_func.toSlice(&emit.lower.mir).?, null)))
                        else if (emit.bin_file.cast(.coff)) |coff| @fromBackingInt(@intCast(@backingInt(try coff.globalSymbol(.{
                            .name = extern_func.toSlice(&emit.lower.mir).?,
                        })))) else return emit.fail("external symbol unimplemented for {s}", .{@tagName(emit.bin_file.tag)}),
                        .is_extern = true,
                    } },
                },
            };
            const reloc_info = reloc_info_buf[0..reloc_info_index];
            for (reloc_info) |*reloc| switch (reloc.target) {
                .inst, .table => {},
                .symbol => |target| {
                    switch (lowered_inst.encoding.mnemonic) {
                        .call => if (emit.reach == .far) {
                            // No argument is there.
                            try emit.loadFar(.r10, target, reloc.off);
                            try emit.encodeInst(try .new(.none, .call, &.{.{ .reg = .r10 }}, emit.lower.target), &.{});
                            continue :lowered_inst;
                        } else {
                            reloc.target = .{ .branch = target };
                            if (target.is_dll_import and emit.bin_file.cast(.coff) != null) {
                                try emit.encodeInst(try .new(.none, .call, &.{
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                            } else {
                                try emit.encodeInst(lowered_inst, reloc_info);
                            }
                            continue :lowered_inst;
                        },
                        else => {},
                    }
                    if (emit.reach != .near) {
                        const to = lowered_inst.ops[0].reg.to64();
                        try emit.loadFar(to, target, reloc.off);
                        switch (lowered_inst.encoding.mnemonic) {
                            .lea => {},
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{ .reg = to } }) },
                            }, emit.lower.target), &.{}),
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.elf) != null or emit.bin_file.cast(.elf2) != null) {
                        if (!comp.config.pic) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .imm = .s(0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{}) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        } else if (target.is_extern) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.macho)) |_| {
                        if (target.is_extern) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.coff)) |_| {
                        if (target.is_dll_import) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else return emit.fail("TODO implement relocs for {s}", .{
                        @tagName(emit.bin_file.tag),
                    });
                    continue :lowered_inst;
                },
                .branch, .tls, .far => unreachable,
                .tlv => |target| {
                    if (emit.bin_file.cast(.elf) != null or emit.bin_file.cast(.elf2) != null) {
                        // TODO handle extern TLS vars, i.e., emit GD model
                        if (comp.config.pic) switch (lowered_inst.encoding.mnemonic) {
                            .lea, .mov => {
                                // Here, we currently assume local dynamic TLS vars, and so
                                // we emit LD model.
                                try emit.encodeInst(try .new(.none, .lea, &.{
                                    .{ .reg = .rdi },
                                    .{ .mem = .initRip(.none, 0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .tls = target.symbol },
                                }});
                                try emit.encodeInst(try .new(.none, .call, &.{
                                    .{ .imm = .s(0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 0,
                                    .target = .{ .branch = .{
                                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file| @fromBackingInt(@intCast(try elf_file.getGlobalSymbol(
                                            "__tls_get_addr",
                                            if (comp.config.link_libc) "c" else null,
                                        ))) else if (emit.bin_file.cast(.elf2)) |elf| try elf.externSymbol(.{
                                            .name = "__tls_get_addr",
                                            .lib_name = if (comp.config.link_libc) "c" else null,
                                            .type = .FUNC,
                                        }) else unreachable,
                                        .is_extern = true,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(.none, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea, .mov => {
                                // Since we are linking statically, we emit LE model directly.
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .fs } }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(.none, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.macho)) |_| switch (lowered_inst.encoding.mnemonic) {
                        .lea => {
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                .{ .reg = .rdi },
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info);
                            try emit.encodeInst(try .new(.none, .call, &.{
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rdi } }) },
                            }, emit.lower.target), &.{});
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .reg = .rax },
                            }, emit.lower.target), &.{});
                        },
                        .mov => {
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                .{ .reg = .rdi },
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info);
                            try emit.encodeInst(try .new(.none, .call, &.{
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rdi } }) },
                            }, emit.lower.target), &.{});
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rax } }) },
                            }, emit.lower.target), &.{});
                        },
                        else => unreachable,
                    } else if (emit.bin_file.cast(.coff)) |coff| {
                        switch (emit.lower.target.cpu.arch) {
                            else => unreachable,
                            .x86, .x86c16 => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .eax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .fs },
                                        .disp = 4 * 11,
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .edi },
                                    .{ .mem = .initSib(.dword, .{}) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .symbol = .{
                                        .symbol = @fromBackingInt(@intCast(@backingInt(
                                            try coff.globalSymbol(.{ .name = "__tls_index" }),
                                        ))),
                                        .is_extern = false,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .eax },
                                    .{ .mem = .initSib(.dword, .{
                                        .base = .{ .reg = .eax },
                                        .scale_index = .{ .index = .edi, .scale = 4 },
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[1].mem.sib.ptr_size, .{
                                        .base = .{ .reg = .eax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            .x86_64 => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .gs },
                                        .disp = 8 * 11,
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .edi },
                                    .{ .mem = .initRip(.dword, 0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .symbol = .{
                                        .symbol = @fromBackingInt(@intCast(@backingInt(
                                            try coff.globalSymbol(.{ .name = "_tls_index" }),
                                        ))),
                                        .is_extern = false,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .rax },
                                        .scale_index = .{ .index = .rdi, .scale = 8 },
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[1].mem.sib.ptr_size, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                        }
                    } else return emit.fail("TODO implement relocs for {s}", .{
                        @tagName(emit.bin_file.tag),
                    });
                    continue :lowered_inst;
                },
            };
            const jump = lowered_inst.encoding.mnemonic == .jmp;
            if (!jump) table = false else if (reloc_info.len == 0) table = true;
            if (!table and reloc_info.len == 1 and reloc_info[0].target == .inst and emit.near(mir_index, reloc_info[0].target.inst, reloc_info[0].off)) {
                if (shortJump(lowered_inst.encoding.mnemonic)) |opcode| {
                    const at: u32 = @intCast(emit.w.end);
                    emit.w.writeAll(&.{ opcode, 0 }) catch return error.OutOfMemory;
                    try emit.relocs.append(emit.lower.allocator, .{
                        .inst_offset = at,
                        .inst_length = 2,
                        .source_offset = 1,
                        .source_length = 1,
                        .target = reloc_info[0].target.inst,
                        .target_offset = reloc_info[0].off,
                    });
                    continue;
                }
            }
            try emit.encodeInst(lowered_inst, reloc_info);
        }
        assert(lowered_relocs.len == 0);
        if (lowered.insts.len != 0) ends_in_call = lowered.insts[lowered.insts.len - 1].encoding.mnemonic == .call;

        if (lowered.insts.len == 0) {
            const mir_inst = emit.lower.mir.instructions.get(mir_index);
            assert(mir_inst.tag == .pseudo);
            switch (mir_inst.ops) {
                else => unreachable,
                .pseudo_dbg_prologue_end_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        try dwarf.setPrologueEnd();
                        log.debug("mirDbgPrologueEnd (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                    },
                    .code_view => |wip| wip.setPrologueEnd(emit.w.end),
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_line_stmt_line_column => try emit.dbgAdvanceLineAndPc(.{
                    .line = mir_inst.data.line_column.line,
                    .column = mir_inst.data.line_column.column,
                    .is_stmt = true,
                }),
                .pseudo_dbg_line_line_column => try emit.dbgAdvanceLineAndPc(.{
                    .line = mir_inst.data.line_column.line,
                    .column = mir_inst.data.line_column.column,
                    .is_stmt = false,
                }),
                .pseudo_dbg_epilogue_begin_line_column => {
                    switch (emit.debug_output) {
                        inline .dwarf, .dwarf2 => |dwarf| {
                            try dwarf.setEpilogueBegin();
                            log.debug("mirDbgEpilogueBegin (line={d}, col={d})", .{
                                emit.prev_di_loc.line, emit.prev_di_loc.column,
                            });
                        },
                        .code_view, .eh_frame, .none => {},
                    }
                    try emit.dbgAdvanceLineAndPc(.{
                        .line = mir_inst.data.line_column.line,
                        .column = mir_inst.data.line_column.column,
                    });
                },
                .pseudo_dbg_enter_block_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgEnterBlock (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.enterBlock(emit.w.end);
                    },
                    .code_view => |wip| try wip.enterBlock(emit.w.end),
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_leave_block_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgLeaveBlock (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.leaveBlock(emit.w.end);
                    },
                    .code_view => |wip| try wip.leaveBlock(emit.w.end),
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_enter_inline_func => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgEnterInline (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        if (try dwarf.enterInlineFunc(mir_inst.data.ip_index, emit.w.end, emit.prev_di_loc.line, emit.prev_di_loc.column)) {
                            emit.prev_di_loc.line = 0;
                            emit.prev_di_loc.column = 0;
                        }
                    },
                    .code_view => |wip| try wip.enterInlineFunc(emit.w.end, mir_inst.data.ip_index),
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_leave_inline_func => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgLeaveInline (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        if (try dwarf.leaveInlineFunc(mir_inst.data.ip_index, emit.w.end)) {
                            emit.prev_di_loc.line = 0;
                            emit.prev_di_loc.column = 0;
                        }
                    },
                    .code_view => |wip| try wip.leaveInlineFunc(emit.w.end),
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_end_none => try emit.dbgAdvanceLineAndPc(.{
                    .line = emit.prev_di_loc.line,
                    .column = emit.prev_di_loc.column,
                    .end = true,
                }),
                .pseudo_dbg_arg_i_s,
                .pseudo_dbg_arg_i_u,
                .pseudo_dbg_arg_i_64,
                .pseudo_dbg_arg_ro,
                .pseudo_dbg_arg_fa,
                .pseudo_dbg_arg_m,
                .pseudo_dbg_var_i_s,
                .pseudo_dbg_var_i_u,
                .pseudo_dbg_var_i_64,
                .pseudo_dbg_var_ro,
                .pseudo_dbg_var_fa,
                .pseudo_dbg_var_m,
                => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf, tag| {
                        const DwarfLoc, const addr_loc = switch (tag) {
                            .dwarf => .{ link.File.Dwarf.Loc, "addr_reloc" },
                            .dwarf2 => .{ link.File.Dwarf2.Loc, "addrx_sym" },
                            .code_view, .eh_frame, .none => comptime unreachable,
                        };
                        var loc_buf: [3]DwarfLoc = undefined;
                        const loc: DwarfLoc = loc: switch (mir_inst.ops) {
                            else => unreachable,
                            .pseudo_dbg_arg_i_s,
                            .pseudo_dbg_arg_i_u,
                            .pseudo_dbg_var_i_s,
                            .pseudo_dbg_var_i_u,
                            => .{ .stack_value = stack_value: {
                                loc_buf[0] = switch (emit.lower.imm(mir_inst.ops, mir_inst.data.i.i)) {
                                    .signed => |s| .{ .consts = s },
                                    .unsigned => |u| .{ .constu = u },
                                };
                                break :stack_value &loc_buf[0];
                            } },
                            .pseudo_dbg_arg_i_64, .pseudo_dbg_var_i_64 => .{ .stack_value = stack_value: {
                                loc_buf[0] = .{ .constu = mir_inst.data.i64 };
                                break :stack_value &loc_buf[0];
                            } },
                            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa => {
                                const reg_off = emit.lower.mir.resolveFrameAddr(mir_inst.data.fa);
                                loc_buf[0] = .{ .breg = reg_off.reg.dwarfNum() };
                                loc_buf[1] = .{ .consts = reg_off.off };
                                loc_buf[2] = .{ .plus = .{ &loc_buf[0], &loc_buf[1] } };
                                // A pointer: the address is the value, not where the value is.
                                break :loc .{ .stack_value = &loc_buf[2] };
                            },
                            .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
                                const mem = emit.lower.mir.resolveMemoryExtra(mir_inst.data.x.payload).decode();
                                break :loc .{ .plus = .{
                                    base: {
                                        loc_buf[0] = switch (mem.base()) {
                                            .none => .{ .constu = 0 },
                                            .reg => |reg| .{ .breg = reg.dwarfNum() },
                                            .frame, .table, .rip_inst => unreachable,
                                            .nav => |nav| @unionInit(
                                                DwarfLoc,
                                                addr_loc,
                                                try emit.bin_file.navSymbol(nav),
                                            ),
                                            .uav => |uav| @unionInit(
                                                DwarfLoc,
                                                addr_loc,
                                                try emit.bin_file.uavSymbol(
                                                    emit.pt,
                                                    uav.val,
                                                    Type.fromInterned(uav.orig_ty).ptrAlignment(emit.pt.zcu),
                                                ),
                                            ),
                                            .lazy_sym, .extern_func => unreachable,
                                        };
                                        break :base &loc_buf[0];
                                    },
                                    disp: {
                                        loc_buf[1] = switch (mem.disp()) {
                                            .signed => |s| .{ .consts = s },
                                            .unsigned => |u| .{ .constu = u },
                                        };
                                        break :disp &loc_buf[1];
                                    },
                                } };
                            },
                        };

                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try dwarf.genLocalVarDebugInfo(
                            switch (mir_inst.ops) {
                                else => unreachable,
                                .pseudo_dbg_arg_i_s,
                                .pseudo_dbg_arg_i_u,
                                .pseudo_dbg_arg_i_64,
                                .pseudo_dbg_arg_ro,
                                .pseudo_dbg_arg_fa,
                                .pseudo_dbg_arg_m,
                                => .arg,
                                .pseudo_dbg_var_i_s,
                                .pseudo_dbg_var_i_u,
                                .pseudo_dbg_var_i_64,
                                .pseudo_dbg_var_ro,
                                .pseudo_dbg_var_fa,
                                .pseudo_dbg_var_m,
                                => .local_var,
                            },
                            local.name.toSlice(&emit.lower.mir),
                            .fromInterned(local.type),
                            loc,
                        );
                    },
                    .code_view => |wip| {
                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try wip.addVariable(local.name.toSlice(&emit.lower.mir), local.type, switch (mir_inst.ops) {
                            else => .unknown,
                            .pseudo_dbg_arg_i_s,
                            .pseudo_dbg_arg_i_u,
                            .pseudo_dbg_var_i_s,
                            .pseudo_dbg_var_i_u,
                            => .{ .number = switch (emit.lower.imm(mir_inst.ops, mir_inst.data.i.i)) {
                                .signed => |x| .{ .i = x },
                                .unsigned => |x| .{ .u = x },
                            } },
                            .pseudo_dbg_arg_i_64, .pseudo_dbg_var_i_64 => .{ .number = .{ .u = mir_inst.data.i64 } },
                            // A pointer to the frame that is not in memory itself: there is no record for it.
                            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa => .unknown,
                            .pseudo_dbg_arg_m, .pseudo_dbg_var_m => loc: {
                                const mem = emit.lower.mir.resolveMemoryExtra(mir_inst.data.x.payload).decode();
                                break :loc switch (mem.base()) {
                                    .reg => |reg| .{ .memory = .{ .reg = reg.dwarfNum(), .offset = switch (mem.disp()) {
                                        .signed => |x| x,
                                        .unsigned => |x| @bitCast(@as(u32, @truncate(x))),
                                    } } },
                                    else => .unknown,
                                };
                            },
                        });
                    },
                    .eh_frame, .none => local_index += 1,
                },
                .pseudo_dbg_arg_val, .pseudo_dbg_var_val => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try dwarf.genLocalConstDebugInfo(
                            switch (mir_inst.ops) {
                                else => unreachable,
                                .pseudo_dbg_arg_val => .comptime_arg,
                                .pseudo_dbg_var_val => .local_const,
                            },
                            local.name.toSlice(&emit.lower.mir),
                            .fromInterned(mir_inst.data.ip_index),
                        );
                    },
                    .code_view => |wip| {
                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try wip.addConstant(local.name.toSlice(&emit.lower.mir), mir_inst.data.ip_index);
                    },
                    .eh_frame, .none => local_index += 1,
                },
                .pseudo_dbg_var_args_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| try dwarf.genVarArgsDebugInfo(),
                    .code_view, .eh_frame, .none => {},
                },
                .pseudo_raw_bytes => try emit.w.writeAll(mir_inst.data.bytes.get(emit.lower.mir)),
                .pseudo_jmp_extern_func => {
                    // A call with another opcode.
                    const start = emit.w.end;
                    if (emit.reach == .far) {
                        try emit.loadFar(.r10, .{
                            .symbol = try emit.functionSymbol(mir_inst.data.extern_func.toSlice(&emit.lower.mir).?),
                            .is_extern = true,
                        }, 0);
                        try emit.encodeInst(try .new(.none, .jmp, &.{.{ .reg = .r10 }}, emit.lower.target), &.{});
                        continue;
                    }
                    try emit.encodeInst(try .new(.none, .call, &.{
                        .{ .imm = .s(0) },
                    }, emit.lower.target), &.{.{
                        .op_index = 0,
                        .target = .{ .branch = .{
                            .symbol = try emit.functionSymbol(mir_inst.data.extern_func.toSlice(&emit.lower.mir).?),
                            .is_extern = true,
                        } },
                    }});
                    emit.w.buffered()[start] = 0xe9;
                },
                .pseudo_dead_none => {},
            }
        }
    }
    // A call that does not come back: Windows looks for the unwind information of its return address,
    // which has to be in this function still.
    if (ends_in_call and emit.lower.target.os.tag == .windows) try emit.w.writeByte(0xcc);
    emit.code_offset_mapping.items[emit.lower.mir.instructions.len] = @intCast(emit.w.end);
    const places = &emit.lower.mir.places;
    if (places.vars.len != 0) {
        const starts = try gpa.alloc(u32, places.points.len);
        defer gpa.free(starts);
        for (places.points, starts) |p, *start| start.* = emit.code_offset_mapping.items[p.at] - @intFromBool(p.less);
        switch (emit.debug_output) {
            .dwarf => |dwarf| try places.describe(gpa, link.File.Dwarf.Loc, dwarf, starts, .little),
            .dwarf2 => |dwarf| try places.describe(gpa, link.File.Dwarf2.Loc, dwarf, starts, .little),
            .code_view => |wip| try places.describeCodeView(wip, starts),
            .eh_frame, .none => {},
        }
    }
    for (emit.lower.mir.coverage) |mir_index| @import("../coverage.sig").add(
        emit.pt.zcu,
        emit.pt.zcu.funcInfo(emit.func_index).owner_nav,
        emit.code_offset_mapping.items[mir_index + 1],
    ) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.TooManyPoints => return emit.fail("too much code for the counters of the fuzzer", .{}),
    };
    for (emit.relocs.items) |reloc| {
        const target = emit.code_offset_mapping.items[reloc.target];
        const disp = @as(i64, @intCast(target)) - @as(i64, @intCast(reloc.inst_offset + reloc.inst_length)) + reloc.target_offset;
        const inst_bytes = emit.w.buffered()[reloc.inst_offset..][0..reloc.inst_length];
        switch (reloc.source_length) {
            else => unreachable,
            inline 1, 4 => |source_length| std.mem.writeInt(
                @Int(.signed, @as(u16, 8) * source_length),
                inst_bytes[reloc.source_offset..][0..source_length],
                std.math.cast(@Int(.signed, @as(u16, 8) * source_length), disp) orelse return emit.fail("a jump of {d} bytes does not fit its instruction", .{disp}),
                .little,
            ),
        }
    }
    if (emit.lower.mir.table.len > 0) {
        const ptr_size = @divExact(emit.lower.target.ptrBitWidth(), 8);
        var table_offset = std.mem.alignForward(u32, @intCast(emit.w.end), ptr_size);
        try emit.w.splatByteAll(0, table_offset + ptr_size * emit.lower.mir.table.len - emit.w.end);
        if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;

            for (emit.table_relocs.items) |table_reloc| try atom.addReloc(gpa, .{
                .offset = table_reloc.source_offset,
                .info = .{ .type = @intCast(@backingInt(std.elf.R_X86_64.@"32S")), .sym = @intCast(@backingInt(emit.atom_id)) },
                .addend = @as(i64, table_offset) + table_reloc.target_offset,
            }, zo);
            for (emit.lower.mir.table) |entry| {
                try atom.addReloc(gpa, .{
                    .offset = table_offset,
                    .info = .{ .type = @intCast(@backingInt(std.elf.R_X86_64.@"64")), .sym = @intCast(@backingInt(emit.atom_id)) },
                    .addend = emit.code_offset_mapping.items[entry],
                }, zo);
                table_offset += ptr_size;
            }
        } else if (emit.bin_file.cast(.elf2)) |elf| {
            for (emit.table_relocs.items) |table_reloc| try elf.addAtomReloc(
                emit.atom_id,
                table_reloc.source_offset,
                elf.symbolForAtom(emit.atom_id),
                @as(i64, table_offset) + table_reloc.target_offset,
                .{ .X86_64 = .@"32S" },
            );
            for (emit.lower.mir.table) |entry| {
                try elf.addAtomReloc(
                    emit.atom_id,
                    table_offset,
                    elf.symbolForAtom(emit.atom_id),
                    emit.code_offset_mapping.items[entry],
                    .{ .X86_64 = .@"64" },
                );
                table_offset += ptr_size;
            }
        } else unreachable;
    }
}

pub fn deinit(emit: *Emit) void {
    const gpa = emit.bin_file.comp.gpa;
    emit.most.deinit(gpa);
    emit.code_offset_mapping.deinit(gpa);
    emit.relocs.deinit(gpa);
    emit.table_relocs.deinit(gpa);
    emit.* = undefined;
}

const RelocInfo = struct {
    op_index: Lower.InstOpIndex,
    off: i32 = 0,
    target: Target,

    const Target = union(enum) {
        inst: Mir.Inst.Index,
        table,
        branch: Symbol,
        symbol: Symbol,
        tlv: Symbol,
        tls: link.File.SymbolId,
        /// All 64 bits of the address, in an ELF file.
        far: Symbol,

        const Symbol = struct {
            symbol: link.File.SymbolId,
            is_extern: bool,
            is_dll_import: bool = false,
            force_pcrel_direct: bool = false,
        };
    };
};

/// A function of another object file.
fn functionSymbol(emit: *Emit, name: []const u8) Error!link.File.SymbolId {
    if (emit.bin_file.cast(.elf)) |elf_file| {
        return @fromBackingInt(@intCast(try elf_file.getGlobalSymbol(name, null)));
    } else if (emit.bin_file.cast(.elf2)) |elf| {
        return elf.externSymbol(.{ .name = name, .lib_name = null, .type = .FUNC });
    } else if (emit.bin_file.cast(.macho)) |macho_file| {
        return @fromBackingInt(@intCast(try macho_file.getGlobalSymbol(name, null)));
    } else if (emit.bin_file.cast(.coff)) |coff| {
        return @fromBackingInt(@intCast(@backingInt(try coff.globalSymbol(.{ .name = name }))));
    } else return emit.fail("external symbol unimplemented for {s}", .{@tagName(emit.bin_file.tag)});
}

/// `movabs reg, symbol + off`
fn loadFar(emit: *Emit, reg: bits.Register, target: RelocInfo.Target.Symbol, off: i32) Error!void {
    try emit.encodeInst(try .new(.none, .mov, &.{
        .{ .reg = reg },
        // Too large for any shorter form; the relocation replaces it.
        .{ .imm = .u(std.math.maxInt(u63)) },
    }, emit.lower.target), &.{.{ .op_index = 1, .off = off, .target = .{ .far = target } }});
}

/// What every instruction takes at most, with long jumps: those to code not written yet can then be
/// short where that is enough.
fn measure(emit: *Emit) Error!void {
    const n = emit.lower.mir.instructions.len;
    try emit.most.ensureTotalCapacity(emit.lower.allocator, n + 1);
    var sum: u32 = 0;
    for (0..n) |i| {
        emit.most.appendAssumeCapacity(sum);
        const lowered = try emit.lower.lowerMir(@intCast(i));
        insts: for (lowered.insts, 0..) |inst, k| {
            if (inst.prefix == .directive) continue;
            // Names of other things may need an address first, or a call for a variable of the
            // thread: these get their form later.
            for (lowered.relocs) |reloc| if (reloc.lowered_inst_index == k) switch (reloc.target) {
                .inst, .table => {},
                else => {
                    sum += if (inst.encoding.mnemonic == .call) 16 else 48;
                    continue :insts;
                },
            };
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            inst.encode(&w, .{}) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |e| return e,
            };
            sum += @intCast(w.end);
        }
    }
    emit.most.appendAssumeCapacity(sum);
}
/// Whether a jump in `from` reaches `to` with one byte.
fn near(emit: *const Emit, from: Mir.Inst.Index, to: Mir.Inst.Index, off: i32) bool {
    if (emit.most.items.len == 0 or off != 0) return false;
    if (to <= from) return emit.w.end + 2 - emit.code_offset_mapping.items[to] <= 128;
    return emit.most.items[to] - emit.most.items[from] <= 127;
}
fn shortJump(m: encoder.Instruction.Mnemonic) ?u8 {
    return switch (m) {
        .jmp => 0xeb,
        .jo => 0x70,
        .jno => 0x71,
        .jb, .jc, .jnae => 0x72,
        .jae, .jnb, .jnc => 0x73,
        .je, .jz => 0x74,
        .jne, .jnz => 0x75,
        .jbe, .jna => 0x76,
        .ja, .jnbe => 0x77,
        .js => 0x78,
        .jns => 0x79,
        .jp, .jpe => 0x7a,
        .jnp, .jpo => 0x7b,
        .jl, .jnge => 0x7c,
        .jge, .jnl => 0x7d,
        .jle, .jng => 0x7e,
        .jg, .jnle => 0x7f,
        else => null,
    };
}

fn encodeInst(emit: *Emit, lowered_inst: Instruction, reloc_info: []const RelocInfo) Error!void {
    const comp = emit.bin_file.comp;
    const gpa = comp.gpa;
    const pic = comp.config.pic;
    const start_offset: u32 = @intCast(emit.w.end);
    lowered_inst.encode(emit.w, .{}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const end_offset: u32 = @intCast(emit.w.end);
    for (reloc_info) |reloc| switch (reloc.target) {
        .inst => |target_inst| {
            const inst_length: u4 = @intCast(end_offset - start_offset);
            const reloc_offset, const reloc_length = reloc_offset_length: {
                var reloc_offset = inst_length;
                var op_index: usize = lowered_inst.ops.len;
                while (true) {
                    op_index -= 1;
                    const op = lowered_inst.encoding.data.ops[op_index];
                    if (op == .none) continue;
                    const is_mem = op.isMemory();
                    const enc_length: u4 = if (is_mem) switch (lowered_inst.ops[op_index].mem.sib.base) {
                        .rip_inst => 4,
                        else => unreachable,
                    } else @intCast(@divCeil(op.immBitSize(), 8));
                    reloc_offset -= enc_length;
                    if (op_index == reloc.op_index) break :reloc_offset_length .{ reloc_offset, enc_length };
                    assert(!is_mem);
                }
            };
            try emit.relocs.append(emit.lower.allocator, .{
                .inst_offset = start_offset,
                .inst_length = inst_length,
                .source_offset = reloc_offset,
                .source_length = reloc_length,
                .target = target_inst,
                .target_offset = reloc.off,
            });
        },
        .table => try emit.table_relocs.append(emit.lower.allocator, .{
            .source_offset = end_offset - 4,
            .target_offset = reloc.off,
        }),
        .symbol => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = if (!pic)
                .@"32S"
            else if (target.is_extern and !target.force_pcrel_direct)
                .GOTPCREL
            else
                .PC32;
            try atom.addReloc(gpa, .{
                .offset = end_offset - 4,
                .info = .{ .type = @intCast(@backingInt(r_type)), .sym = @intCast(@backingInt(target.symbol)) },
                .addend = if (pic) reloc.off - 4 else reloc.off,
            }, zo);
        } else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = if (target.is_extern and !target.force_pcrel_direct) .got_load else .signed,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addAtomReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            if (pic) reloc.off - 4 else reloc.off,
            .{ .X86_64 = rt: {
                if (!pic) break :rt .@"32S";
                if (target.is_extern and !target.force_pcrel_direct) break :rt .GOTPCREL;
                break :rt .PC32;
            } },
        ) else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .REL32 },
        ) else unreachable,
        .branch => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = .PLT32;
            try atom.addReloc(gpa, .{
                .offset = end_offset - 4,
                .info = .{ .type = @intCast(@backingInt(r_type)), .sym = @intCast(@backingInt(target.symbol)) },
                .addend = reloc.off - 4,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addAtomReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            reloc.off - 4,
            .{ .X86_64 = .PLT32 },
        ) else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = .branch,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .REL32 },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
        .far => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            try atom.addReloc(gpa, .{
                .offset = end_offset - 8,
                .info = .{ .type = @intCast(@backingInt(std.elf.R_X86_64.@"64")), .sym = @intCast(@backingInt(target.symbol)) },
                .addend = reloc.off,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addAtomReloc(
            emit.atom_id,
            end_offset - 8,
            target.symbol,
            reloc.off,
            .{ .X86_64 = .@"64" },
        ) else unreachable,
        .tls => |target_symbol| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = if (pic) .TLSLD else unreachable;
            try atom.addReloc(gpa, .{
                .offset = end_offset - 4,
                .info = .{ .type = @intCast(@backingInt(r_type)), .sym = @intCast(@backingInt(target_symbol)) },
                .addend = reloc.off - 4,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addAtomReloc(
            emit.atom_id,
            end_offset - 4,
            target_symbol,
            reloc.off - 4,
            .{ .X86_64 = if (pic) .TLSLD else unreachable },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
        .tlv => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = if (pic) .DTPOFF32 else .TPOFF32;
            try atom.addReloc(gpa, .{
                .offset = end_offset - 4,
                .info = .{ .type = @intCast(@backingInt(r_type)), .sym = @intCast(@backingInt(target.symbol)) },
                .addend = reloc.off,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addAtomReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            reloc.off,
            .{ .X86_64 = if (pic) .DTPOFF32 else .TPOFF32 },
        ) else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = .tlv,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .SECREL },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
    };
}

fn fail(emit: *Emit, comptime format: []const u8, args: anytype) Error {
    return switch (emit.lower.fail(format, args)) {
        error.LowerFail => error.EmitFail,
        else => |e| e,
    };
}

const Reloc = struct {
    /// Offset of the instruction.
    inst_offset: u32,
    /// Length of the instruction.
    inst_length: u4,
    /// Offset of the relocation within the instruction.
    source_offset: u4,
    /// Length of the relocation.
    source_length: u4,
    /// Target of the relocation.
    target: Mir.Inst.Index,
    /// Offset from the target.
    target_offset: i32,
};

const TableReloc = struct {
    /// Offset of the relocation.
    source_offset: u32,
    /// Offset from the start of the table.
    target_offset: i32,
};

const Loc = struct {
    line: u32,
    column: u32,
    is_stmt: ?bool = null,
    end: bool = false,
};

fn dbgAdvanceLineAndPc(emit: *Emit, loc: Loc) Error!void {
    switch (emit.debug_output) {
        inline .dwarf, .dwarf2 => |dwarf| {
            const delta_line = @as(i33, loc.line) - @as(i33, emit.prev_di_loc.line);
            const delta_pc: usize = emit.w.end - emit.prev_di_pc;
            log.debug("  (advance pc={d} and line={d})", .{ delta_pc, delta_line });
            if (loc.is_stmt) |is_stmt| if (is_stmt != emit.prev_di_loc.is_stmt) try dwarf.negateStmt();
            if (loc.column != emit.prev_di_loc.column) try dwarf.setColumn(loc.column);
            try dwarf.advanceLineAndPc(delta_line, delta_pc, loc.end);
            emit.prev_di_loc = loc;
            emit.prev_di_pc = emit.w.end;
        },
        .code_view => |wip| if (!loc.end) {
            try wip.setLine(emit.w.end, loc.line, loc.column, loc.is_stmt orelse true);
            emit.prev_di_loc = loc;
            emit.prev_di_pc = emit.w.end;
        },
        .eh_frame, .none => {},
    }
}

const assert = std.safety.assert;
const bits = @import("bits.sig");
const codegen = @import("../../codegen.sig");
const Emit = @This();
const encoder = @import("encoder.sig");
const Instruction = encoder.Instruction;
const InternPool = @import("../../InternPool.sig");
const link = @import("../../link.sig");
const log = std.log.scoped(.emit);
const Lower = @import("Lower.sig");
const Mir = @import("Mir.sig");
const stack_protector = @import("../stack_protector.sig");
const std = @import("std");
const Type = @import("../../Type.sig");
const Zcu = @import("../../Zcu.sig");
