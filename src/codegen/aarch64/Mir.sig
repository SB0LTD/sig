prologue: []const Instruction,
body: []const Instruction,
epilogue: []const Instruction,
literals: []const u32,
nav_relocs: []const Reloc.Nav,
uav_relocs: []const Reloc.Uav,
lazy_relocs: []const Reloc.Lazy,
global_relocs: []const Reloc.Global,
literal_relocs: []const Reloc.Literal,
/// The labels of the instructions that count for `-ffuzz`, the last instruction first.
coverage: []const u32 = &.{},
/// Heap-owned name strings referenced by some `global_relocs` (inline-asm
/// symbol branches / symbol-address materializations). Freed by `deinit`.
/// Other `global_relocs` names are static string literals and are not owned.
owned_reloc_names: []const [*:0]const u8 = &.{},
/// Where source positions change, from the last to the first, like `body`.
marks: []const Mark = &.{},
/// The names of variables in `marks`.
mark_names: []const u8 = &.{},
/// Where variables are in optimized code. Points count the instructions of the body in front of them.
places: @import("../debug_places.sig").Places = .{},

pub const Mark = struct {
    /// How many instructions of the body follow.
    label: u32,
    what: union(enum) {
        /// Counted from the declaration of the function it is in.
        stmt: struct { line: u32, column: u32 },
        enter_inline: InternPool.Index,
        leave_inline,
        enter_block,
        leave_block,
        /// An argument or variable that is there from here to the end of its block.
        variable: struct { arg: bool, name: Name, type: InternPool.Index, place: Place },
        /// More arguments without names.
        var_args,
    },

    pub const Name = struct {
        start: u32,
        len: u32,

        pub const none: Name = .{ .start = std.math.maxInt(u32), .len = 0 };
    };
    pub const Place = union(enum) {
        memory: Memory,
        /// Memory holds its address.
        pointer: Memory,
        value: InternPool.Index,
        /// Where this instruction put it. Only while instructions are selected.
        alloc: @import("../../Air.sig").Inst.Index,
        /// It has no place, or none that is sure.
        unknown,

        /// After the prologue neither register changes.
        pub const Memory = struct {
            base: enum { fp, sp },
            offset: i32,

            /// As DWARF counts registers.
            fn register(m: Memory) u32 {
                return switch (m.base) {
                    .fp => 29,
                    .sp => 31,
                };
            }
        };
    };

    fn nameOf(mir: *const Mir, name: Name) ?[]const u8 {
        if (name.start == Name.none.start) return null;
        return mir.mark_names[name.start..][0..name.len];
    }
};

pub const Reloc = struct {
    label: u32,
    addend: u64 align(@alignOf(u32)) = 0,

    pub const Nav = struct {
        nav: InternPool.Nav.Index,
        reloc: Reloc,
    };

    pub const Uav = struct {
        uav: InternPool.Key.Ptr.BaseAddr.Uav,
        reloc: Reloc,
    };

    pub const Lazy = struct {
        symbol: link.File.LazySymbol,
        reloc: Reloc,
    };

    pub const Global = struct {
        name: [*:0]const u8,
        reloc: Reloc,
        /// A variable that may be in another file: its address is in a table.
        indirect: bool = false,
    };

    pub const Literal = struct {
        label: u32,
    };
};

pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
    assert(mir.body.ptr + mir.body.len == mir.prologue.ptr);
    assert(mir.prologue.ptr + mir.prologue.len == mir.epilogue.ptr);
    gpa.free(mir.body.ptr[0 .. mir.body.len + mir.prologue.len + mir.epilogue.len]);
    gpa.free(mir.literals);
    gpa.free(mir.nav_relocs);
    gpa.free(mir.uav_relocs);
    gpa.free(mir.lazy_relocs);
    gpa.free(mir.global_relocs);
    gpa.free(mir.literal_relocs);
    gpa.free(mir.coverage);
    for (mir.owned_reloc_names) |name| gpa.free(std.mem.span(name));
    gpa.free(mir.owned_reloc_names);
    gpa.free(mir.marks);
    gpa.free(mir.mark_names);
    mir.places.deinit(gpa);
    mir.* = undefined;
}

pub fn emit(
    mir: Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom_id: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) link.EmitError!void {
    mir.emitAll(lf, pt, func_index, atom_id, w, debug_output) catch |err| switch (err) {
        error.AlreadyReported, error.Canceled, error.OutOfMemory, error.WriteFailed => |e| return e,
        else => return pt.zcu.codegenFail(pt.zcu.funcInfo(func_index).owner_nav, "emit MIR failed: {s}", .{@errorName(err)}),
    };
}

fn emitAll(
    mir: Mir,
    lf: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    atom_index: link.File.AtomId,
    w: *std.Io.Writer,
    debug_output: link.File.DebugInfoOutput,
) !void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const func = zcu.funcInfo(func_index);
    const nav = ip.getNav(func.owner_nav);
    const mod = zcu.navFileScope(func.owner_nav).mod.?;
    const target = &mod.resolved_target.result;
    mir_log.debug("{f}:", .{nav.fqn.fmt(ip)});

    const func_align = switch (nav.resolved.?.@"align") {
        .none => switch (mod.optimize_mode) {
            .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
            .small => target_util.minFunctionAlignment(target),
        },
        else => |a| a.maxStrict(target_util.minFunctionAlignment(target)),
    };
    var wrapper: shell.Shell = .{};
    if (shell.needed(target, zcu.typeToFunc(.fromInterned(func.ty)).?.cc)) wrapper = shell.make(zcu, mod, func.ty, null);
    const code_len = wrapper.n / Instruction.size + mir.prologue.len + mir.body.len + mir.epilogue.len;
    const literals_align_gap = -%code_len & (@divExact(
        @as(u5, @intCast(func_align.minStrict(.@"16").toByteUnits().?)),
        Instruction.size,
    ) - 1);
    try w.rebase(w.end, Instruction.size * (code_len + literals_align_gap + mir.literals.len));
    w.writeAll(wrapper.bytes()) catch unreachable;
    emitInstructionsForward(w, mir.prologue) catch unreachable;
    emitInstructionsBackward(w, mir.body) catch unreachable;
    const body_end: u32 = @intCast(w.end);
    emitInstructionsBackward(w, mir.epilogue) catch unreachable;
    switch (debug_output) {
        inline .dwarf2, .eh_frame => |dwarf| {
            // The key for signed return addresses is said once for the whole program.
            const branches = mod.branches();
            const other_key = branches.sign != .none and branches.key_b != zcu.comp.root_mod.branches().key_b;
            if (other_key or zcu.typeToFunc(.fromInterned(func.ty)).?.cc == .naked)
                try frame.describeUnknown(dwarf)
            else
                try frame.describe(dwarf, w, wrapper.n, target.cpu.arch.endian() == .big);
        },
        .dwarf, .code_view, .none => {},
    }
    if (mir.places.vars.len != 0) {
        const starts = try zcu.gpa.alloc(u32, mir.places.points.len);
        defer zcu.gpa.free(starts);
        for (mir.places.points, starts) |p, *start| start.* = body_end - Instruction.size * (@as(u32, @intCast(mir.body.len)) - p.at) - @intFromBool(p.less);
        const endian = target.cpu.arch.endian();
        switch (debug_output) {
            .dwarf => |dwarf| try mir.places.describe(zcu.gpa, link.File.Dwarf.Loc, dwarf, starts, endian),
            .dwarf2 => |dwarf| try mir.places.describe(zcu.gpa, link.File.Dwarf2.Loc, dwarf, starts, endian),
            .code_view => |wip| try mir.places.describeCodeView(wip, starts),
            .eh_frame, .none => {},
        }
    }
    switch (debug_output) {
        .code_view => |wip| {
            wip.setPrologueEnd(wrapper.n + Instruction.size * mir.prologue.len);
            var it = std.mem.reverseIterator(mir.marks);
            while (it.next()) |mark| {
                const pc = body_end - Instruction.size * mark.label;
                switch (mark.what) {
                    .stmt => |x| try wip.setLine(pc, x.line, x.column, true),
                    .enter_inline => |callee| try wip.enterInlineFunc(pc, callee),
                    .leave_inline => try wip.leaveInlineFunc(pc),
                    .enter_block => try wip.enterBlock(pc),
                    .leave_block => try wip.leaveBlock(pc),
                    .variable => |x| switch (x.place) {
                        .value => |value| try wip.addConstant(Mark.nameOf(&mir, x.name), value),
                        else => try wip.addVariable(Mark.nameOf(&mir, x.name), x.type, switch (x.place) {
                            .memory => |m| .{ .memory = .{ .reg = m.register(), .offset = m.offset } },
                            .pointer => |m| .{ .pointer = .{ .reg = m.register(), .offset = m.offset } },
                            .value, .alloc, .unknown => .unknown,
                        }),
                    },
                    .var_args => {},
                }
            }
            if (mir.epilogue.len > 0) try wip.setLine(body_end, func.rbrace_line, func.rbrace_column, true);
        },
        inline .dwarf, .dwarf2 => |dwarf, tag| {
            const Loc = switch (tag) {
                .dwarf => link.File.Dwarf.Loc,
                .dwarf2 => link.File.Dwarf2.Loc,
                .code_view, .eh_frame, .none => comptime unreachable,
            };
            var line = func.lbrace_line;
            var column = func.lbrace_column;
            var last: usize = 0;
            var current = func_index;
            var callers: std.ArrayList(InternPool.Index) = .empty;
            defer callers.deinit(zcu.gpa);
            try dwarf.setPrologueEnd();
            var it = std.mem.reverseIterator(mir.marks);
            while (it.next()) |mark| {
                const pc = body_end - Instruction.size * mark.label;
                const moved = switch (mark.what) {
                    .stmt => |x| {
                        if (x.column != column) try dwarf.setColumn(x.column);
                        try dwarf.advanceLineAndPc(@as(i33, x.line) - line, pc - last, false);
                        line = x.line;
                        column = x.column;
                        last = pc;
                        continue;
                    },
                    .enter_inline => |callee| moved: {
                        try callers.append(zcu.gpa, current);
                        current = callee;
                        break :moved try dwarf.enterInlineFunc(callee, pc, line, column);
                    },
                    .leave_inline => moved: {
                        current = callers.pop().?;
                        break :moved try dwarf.leaveInlineFunc(current, pc);
                    },
                    .enter_block => {
                        try dwarf.enterBlock(pc);
                        continue;
                    },
                    .leave_block => {
                        try dwarf.leaveBlock(pc);
                        continue;
                    },
                    .variable => |x| {
                        const name = Mark.nameOf(&mir, x.name);
                        var base: Loc = undefined;
                        var offset: Loc = undefined;
                        var address: Loc = undefined;
                        switch (x.place) {
                            .memory, .pointer => |m| {
                                base = .{ .breg = m.register() };
                                offset = .{ .consts = m.offset };
                                address = .{ .plus = .{ &base, &offset } };
                            },
                            .value, .alloc, .unknown => {},
                        }
                        switch (x.place) {
                            .value => |value| try dwarf.genLocalConstDebugInfo(
                                if (x.arg) .comptime_arg else .local_const,
                                name,
                                .fromInterned(value),
                            ),
                            else => try dwarf.genLocalVarDebugInfo(
                                if (x.arg) .arg else .local_var,
                                name,
                                .fromInterned(x.type),
                                switch (x.place) {
                                    .memory => address,
                                    .pointer => .{ .deref = &address },
                                    .value, .alloc, .unknown => .empty,
                                },
                            ),
                        }
                        continue;
                    },
                    .var_args => {
                        try dwarf.genVarArgsDebugInfo();
                        continue;
                    },
                };
                // Lines count from the declaration; an incremental line table starts again there.
                if (moved) {
                    line = 0;
                    column = 0;
                }
            }
            if (mir.epilogue.len > 0) {
                try dwarf.setEpilogueBegin();
                if (func.rbrace_column != column) try dwarf.setColumn(func.rbrace_column);
                try dwarf.advanceLineAndPc(@as(i33, func.rbrace_line) - line, body_end - last, false);
                last = body_end;
            }
            try dwarf.advanceLineAndPc(0, w.end - last, true);
        },
        .eh_frame, .none => {},
    }
    w.splatByteAll(0, Instruction.size * literals_align_gap) catch unreachable;
    w.writeAll(@ptrCast(mir.literals)) catch unreachable;
    mir_log.debug("", .{});

    // The other code models.
    var far: Far = .{
        .gpa = zcu.gpa,
        .lf = lf,
        .atom = atom_index,
        .w = w,
        .model = switch (mod.code_model) {
            .tiny => .tiny,
            .large => .large,
            else => .small,
        },
    };
    defer far.deinit();

    for (mir.nav_relocs) |nav_reloc| if (ip.getNav(nav_reloc.nav).resolved.?.@"threadlocal" and
        zcu.comp.config.any_non_single_threaded and
        @import("../aarch64.sig").hasTlsDescriptor(zcu, nav_reloc.nav)) try emitDescriptorReloc(
        lf,
        zcu,
        atom_index,
        try lf.navSymbol(nav_reloc.nav),
        mir.body[nav_reloc.reloc.label],
        body_end - Instruction.size * (1 + nav_reloc.reloc.label),
    ) else try emitReloc(
        &far,
        lf,
        zcu,
        atom_index,
        try navSymbol(lf, ip, nav_reloc.nav, mir.body[nav_reloc.reloc.label]),
        mir.body[nav_reloc.reloc.label],
        body_end - Instruction.size * (1 + nav_reloc.reloc.label),
        nav_reloc.reloc.addend,
        if (ip.getNav(nav_reloc.nav).resolved.?.@"threadlocal" and zcu.comp.config.any_non_single_threaded)
            .tprel
        else if (@import("../aarch64.sig").isIndirect(target, ip, nav_reloc.nav)) .got_load else .direct,
    );
    for (mir.uav_relocs) |uav_reloc| try emitReloc(
        &far,
        lf,
        zcu,
        atom_index,
        try lf.uavSymbol(
            pt,
            uav_reloc.uav.val,
            ZigType.fromInterned(uav_reloc.uav.orig_ty).ptrAlignment(zcu),
        ),
        mir.body[uav_reloc.reloc.label],
        body_end - Instruction.size * (1 + uav_reloc.reloc.label),
        uav_reloc.reloc.addend,
        .direct,
    );
    for (mir.lazy_relocs) |lazy_reloc| try emitReloc(
        &far,
        lf,
        zcu,
        atom_index,
        if (lf.cast(.elf)) |ef|
            @fromBackingInt(@intCast(ef.zigObjectPtr().?.getOrCreateMetadataForLazySymbol(ef, pt, lazy_reloc.symbol) catch |err|
                return zcu.codegenFail(func.owner_nav, "{s} creating lazy symbol", .{@errorName(err)})))
        else if (lf.cast(.elf2)) |elf|
            try elf.lazySymbol(lazy_reloc.symbol)
        else if (lf.cast(.macho)) |mf|
            @fromBackingInt(@intCast(mf.getZigObject().?.getOrCreateMetadataForLazySymbol(mf, pt, lazy_reloc.symbol) catch |err|
                return zcu.codegenFail(func.owner_nav, "{s} creating lazy symbol", .{@errorName(err)})))
        else if (lf.cast(.sb0)) |sb0|
            try sb0.getOrCreateLazySymbol(lazy_reloc.symbol)
        else if (lf.cast(.coff)) |coff|
            @bitCast(try coff.lazySymbol(lazy_reloc.symbol))
        else
            return zcu.codegenFail(func.owner_nav, "external symbols unimplemented for {t}", .{lf.tag}),
        mir.body[lazy_reloc.reloc.label],
        body_end - Instruction.size * (1 + lazy_reloc.reloc.label),
        lazy_reloc.reloc.addend,
        .direct,
    );
    for (mir.global_relocs) |global_reloc| try emitReloc(
        &far,
        lf,
        zcu,
        atom_index,
        try globalSymbol(lf, zcu, func.owner_nav, std.mem.span(global_reloc.name)),
        mir.body[global_reloc.reloc.label],
        body_end - Instruction.size * (1 + global_reloc.reloc.label),
        global_reloc.reloc.addend,
        if (global_reloc.indirect) .got_load else .direct,
    );
    const coverage_base = zcu.fuzz_points.items.len;
    for (0..mir.coverage.len) |number| {
        // `adrp`, `add`, then the counting
        const label = mir.coverage[mir.coverage.len - 1 - number];
        const counters = if (zcu.coverage.counters) |x|
            try lf.navSymbol(x)
        else
            try globalSymbol(lf, zcu, func.owner_nav, codegen_coverage.counters_name);
        for ([_]u32{ label + 4, label + 3 }) |address_label| try emitReloc(
            &far,
            lf,
            zcu,
            atom_index,
            counters,
            mir.body[address_label],
            body_end - Instruction.size * (1 + address_label),
            coverage_base + number,
            .direct,
        );
        codegen_coverage.add(zcu, func.owner_nav, body_end - Instruction.size * label) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.TooManyPoints => return zcu.codegenFail(func.owner_nav, "too much code for the counters of the fuzzer", .{}),
        };
    }
    const literal_reloc_offset: i19 = @intCast(mir.epilogue.len + literals_align_gap);
    for (mir.literal_relocs) |literal_reloc| {
        var instruction = mir.body[literal_reloc.label];
        instruction.load_store.register_literal.group.imm19 += literal_reloc_offset;
        instruction.write(
            w.buffered()[body_end - Instruction.size * (1 + literal_reloc.label) ..][0..Instruction.size],
        );
    }
    try far.finish();
}

fn globalSymbol(lf: *link.File, zcu: *Zcu, owner_nav: InternPool.Nav.Index, name: [:0]const u8) !link.File.SymbolId {
    return if (lf.cast(.elf)) |ef|
        @fromBackingInt(@intCast(try ef.getGlobalSymbol(name, null)))
    else if (lf.cast(.elf2)) |elf|
        try elf.externSymbol(.{ .name = name, .lib_name = null, .type = .NOTYPE })
    else if (lf.cast(.macho)) |mf|
        @fromBackingInt(@intCast(try mf.getGlobalSymbol(name, null)))
    else if (lf.cast(.sb0)) |sb0|
        try sb0.getGlobalSymbol(name, null)
    else if (lf.cast(.coff)) |coff|
        @bitCast(try coff.globalSymbol(.{ .name = name }))
    else
        return zcu.codegenFail(owner_nav, "external symbols unimplemented for {t}", .{lf.tag});
}

fn navSymbol(lf: *link.File, ip: *const InternPool, nav: InternPool.Nav.Index, instruction: Instruction) !link.File.SymbolId {
    if (lf.cast(.coff)) |coff| if (ip.getNav(nav).getExtern(ip)) |@"extern"| if (@"extern".is_dll_import) switch (instruction.decode()) {
        // A direct branch goes to the import thunk, not to the slot with the address.
        .branch_exception_generating_system => return @bitCast(try coff.globalSymbol(.{
            .name = @"extern".name.toSlice(ip),
            .lib_name = @"extern".lib_name.toSlice(ip),
            .type = .code,
        })),
        else => {},
    };
    return lf.navSymbol(nav);
}

fn emitInstructionsForward(w: *std.Io.Writer, instructions: []const Instruction) !void {
    for (instructions) |instruction| try emitInstruction(w, instruction);
}
fn emitInstructionsBackward(w: *std.Io.Writer, instructions: []const Instruction) !void {
    var instruction_index = instructions.len;
    while (instruction_index > 0) {
        instruction_index -= 1;
        try emitInstruction(w, instructions[instruction_index]);
    }
}
fn emitInstruction(w: *std.Io.Writer, instruction: Instruction) !void {
    mir_log.debug("    {f}", .{instruction});
    instruction.write(try w.writableArray(Instruction.size));
}

/// For an instruction of `tlsDescriptorCode`.
fn emitDescriptorReloc(
    lf: *link.File,
    zcu: *Zcu,
    atom_index: link.File.AtomId,
    sym_index: link.File.SymbolId,
    instruction: Instruction,
    offset: u32,
) !void {
    const r_type: std.elf.R_AARCH64 = switch (instruction.decode()) {
        else => unreachable,
        .data_processing_immediate => |decoded| switch (decoded.decode()) {
            else => unreachable,
            .pc_relative_addressing => .TLSDESC_ADR_PAGE21,
            .add_subtract_immediate => .TLSDESC_ADD_LO12,
        },
        .load_store => .TLSDESC_LD64_LO12,
        .branch_exception_generating_system => .TLSDESC_CALL,
    };
    try Far.addReloc(lf, zcu.gpa, atom_index, offset, sym_index, 0, r_type);
}

fn emitReloc(
    far: *Far,
    lf: *link.File,
    zcu: *Zcu,
    atom_index: link.File.AtomId,
    sym_index: link.File.SymbolId,
    instruction: Instruction,
    offset: u32,
    addend: u64,
    /// `tprel`: the offset of a thread-local variable from the thread pointer
    /// (local-exec TLS: `add #hi12, lsl #12` then `add #lo12`); in Mach-O files, its descriptor.
    kind: enum { direct, got_load, tprel },
) !void {
    if (kind != .tprel and try far.take(instruction, offset, sym_index, addend, if (kind == .got_load) .got_load else .direct)) return;
    const gpa = zcu.gpa;
    if (lf.cast(.coff)) |coff| return coff.addReloc(
        @bitCast(atom_index),
        offset,
        @bitCast(sym_index),
        .{ .known = @bitCast(addend) },
        .{ .ARM64 = switch (instruction.decode()) {
            else => unreachable,
            .branch_exception_generating_system => .BRANCH26,
            .load_store => .PAGEOFFSET_12L,
            .data_processing_immediate => |decoded| switch (decoded.decode()) {
                else => unreachable,
                .pc_relative_addressing => |pc_relative_addressing| switch (pc_relative_addressing.group.op) {
                    .adr => .REL21,
                    .adrp => .PAGEBASE_REL21,
                },
                .add_subtract_immediate => |add_subtract_immediate| switch (kind) {
                    .direct => .PAGEOFFSET_12A,
                    .got_load => unreachable,
                    .tprel => switch (add_subtract_immediate.group.sh) {
                        .@"0" => .SECREL_LOW12A,
                        .@"12" => .SECREL_HIGH12A,
                    },
                },
            },
        } },
    );
    switch (instruction.decode()) {
        else => unreachable,
        .data_processing_immediate => |decoded| if (lf.cast(.elf) != null or lf.cast(.elf2) != null) {
            const r_type: std.elf.R_AARCH64 = switch (decoded.decode()) {
                else => unreachable,
                .pc_relative_addressing => |pc_relative_addressing| switch (pc_relative_addressing.group.op) {
                    .adr => switch (kind) {
                        .direct => .ADR_PREL_LO21,
                        .got_load, .tprel => unreachable,
                    },
                    .adrp => switch (kind) {
                        .direct => .ADR_PREL_PG_HI21,
                        .got_load => .ADR_GOT_PAGE,
                        .tprel => unreachable,
                    },
                },
                .add_subtract_immediate => |add_subtract_immediate| switch (add_subtract_immediate.group.op) {
                    .add => switch (kind) {
                        .direct => .ADD_ABS_LO12_NC,
                        .tprel => switch (add_subtract_immediate.group.sh) {
                            .@"0" => .TLSLE_ADD_TPREL_LO12_NC,
                            .@"12" => .TLSLE_ADD_TPREL_HI12,
                        },
                        .got_load => unreachable,
                    },
                    .sub => unreachable,
                },
            };
            try Far.addReloc(lf, gpa, atom_index, offset, sym_index, addend, r_type);
        } else if (lf.cast(.macho)) |mf| {
            const zo = mf.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(atom_index)].getAtom(mf).?;
            switch (decoded.decode()) {
                else => unreachable,
                .pc_relative_addressing => |pc_relative_addressing| switch (pc_relative_addressing.group.op) {
                    .adr => unreachable,
                    .adrp => try atom.addReloc(mf, .{
                        .tag = .@"extern",
                        .offset = offset,
                        .target = @backingInt(sym_index),
                        .addend = @bitCast(addend),
                        .type = switch (kind) {
                            .direct => .page,
                            .got_load => .got_load_page,
                            .tprel => .tlvp_page,
                        },
                        .meta = .{
                            .pcrel = true,
                            .has_subtractor = false,
                            .length = 2,
                            .symbolnum = @intCast(@backingInt(sym_index)),
                        },
                    }),
                },
                .add_subtract_immediate => |add_subtract_immediate| switch (add_subtract_immediate.group.op) {
                    .add => try atom.addReloc(mf, .{
                        .tag = .@"extern",
                        .offset = offset,
                        .target = @backingInt(sym_index),
                        .addend = @bitCast(addend),
                        .type = switch (kind) {
                            .direct => .pageoff,
                            .got_load => .got_load_pageoff,
                            .tprel => unreachable,
                        },
                        .meta = .{
                            .pcrel = false,
                            .has_subtractor = false,
                            .length = 2,
                            .symbolnum = @intCast(@backingInt(sym_index)),
                        },
                    }),
                    .sub => unreachable,
                },
            }
        } else if (lf.cast(.sb0)) |sb0| {
            // SB0 flat images have no GOT; `got_load` page/pageoff refs resolve
            // directly to the symbol's intra-image address.
            const kind_sb0: @TypeOf(sb0.*).RelocKind = switch (decoded.decode()) {
                else => unreachable,
                .pc_relative_addressing => |pc| switch (pc.group.op) {
                    .adr => .adr_prel_lo21,
                    .adrp => .adr_prel_pg_hi21,
                },
                .add_subtract_immediate => |add_subtract_immediate| switch (kind) {
                    .direct, .got_load => .add_abs_lo12,
                    // `add xR, xR, #hi12, lsl #12` then `add xR, xR, #lo12`.
                    .tprel => switch (add_subtract_immediate.group.sh) {
                        .@"0" => .tprel_lo12,
                        .@"12" => .tprel_hi12,
                    },
                },
            };
            try sb0.addReloc(atom_index, offset, sym_index, @bitCast(addend), kind_sb0);
        },
        .branch_exception_generating_system => |decoded| if (lf.cast(.elf) != null or lf.cast(.elf2) != null) {
            const r_type: std.elf.R_AARCH64 = switch (decoded.decode().unconditional_branch_immediate.group.op) {
                .b => .JUMP26,
                .bl => .CALL26,
            };
            try Far.addReloc(lf, gpa, atom_index, offset, sym_index, addend, r_type);
        } else if (lf.cast(.macho)) |mf| {
            const zo = mf.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(atom_index)].getAtom(mf).?;
            try atom.addReloc(mf, .{
                .tag = .@"extern",
                .offset = offset,
                .target = @backingInt(sym_index),
                .addend = @bitCast(addend),
                .type = .branch,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(sym_index)),
                },
            });
        } else if (lf.cast(.sb0)) |sb0| {
            try sb0.addReloc(atom_index, offset, sym_index, @bitCast(addend), .branch26);
        },
        .load_store => |decoded| if (lf.cast(.elf) != null or lf.cast(.elf2) != null) {
            const r_type: std.elf.R_AARCH64 = switch (decoded.decode().register_unsigned_immediate.decode()) {
                .integer => |integer| switch (integer.decode()) {
                    .unallocated, .prfm => unreachable,
                    .strb, .ldrb, .ldrsb => switch (kind) {
                        .direct => .LDST8_ABS_LO12_NC,
                        .got_load, .tprel => unreachable,
                    },
                    .strh, .ldrh, .ldrsh => switch (kind) {
                        .direct => .LDST16_ABS_LO12_NC,
                        .got_load, .tprel => unreachable,
                    },
                    .ldrsw => switch (kind) {
                        .direct => .LDST32_ABS_LO12_NC,
                        .got_load, .tprel => unreachable,
                    },
                    inline .str, .ldr => |encoded, mnemonic| switch (encoded.sf) {
                        .word => .LDST32_ABS_LO12_NC,
                        .doubleword => switch (kind) {
                            .direct => .LDST64_ABS_LO12_NC,
                            .got_load => switch (mnemonic) {
                                else => comptime unreachable,
                                .str => unreachable,
                                .ldr => .LD64_GOT_LO12_NC,
                            },
                            .tprel => unreachable,
                        },
                    },
                },
                .vector => |vector| switch (kind) {
                    .direct => switch (vector.group.opc1.decode(vector.group.size)) {
                        .byte => .LDST8_ABS_LO12_NC,
                        .half => .LDST16_ABS_LO12_NC,
                        .single => .LDST32_ABS_LO12_NC,
                        .double => .LDST64_ABS_LO12_NC,
                        .quad => .LDST128_ABS_LO12_NC,
                    },
                    .got_load, .tprel => unreachable,
                },
            };
            try Far.addReloc(lf, gpa, atom_index, offset, sym_index, addend, r_type);
        } else if (lf.cast(.macho)) |mf| {
            const zo = mf.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(atom_index)].getAtom(mf).?;
            try atom.addReloc(mf, .{
                .tag = .@"extern",
                .offset = offset,
                .target = @backingInt(sym_index),
                .addend = @bitCast(addend),
                .type = switch (kind) {
                    .direct => .pageoff,
                    .got_load => .got_load_pageoff,
                    .tprel => .tlvp_pageoff,
                },
                .meta = .{
                    .pcrel = false,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(sym_index)),
                },
            });
        } else if (lf.cast(.sb0)) |sb0| {
            // The LDST low-12 immediate is scaled by the access size; derive the
            // log2 size so the SB0 linker can unscale the resolved low bits.
            const size_log2: u3 = switch (decoded.decode().register_unsigned_immediate.decode()) {
                .integer => |integer| switch (integer.decode()) {
                    .unallocated, .prfm => unreachable,
                    .strb, .ldrb, .ldrsb => 0,
                    .strh, .ldrh, .ldrsh => 1,
                    .ldrsw => 2,
                    .str => |encoded| switch (encoded.sf) {
                        .word => 2,
                        .doubleword => 3,
                    },
                    .ldr => |encoded| switch (encoded.sf) {
                        .word => 2,
                        .doubleword => 3,
                    },
                },
                .vector => |vector| switch (vector.group.opc1.decode(vector.group.size)) {
                    .byte => 0,
                    .half => 1,
                    .single => 2,
                    .double => 3,
                    .quad => 4,
                },
            };
            // A GOT load (`ldr xT, [xN, #:got_lo12:sym]`) of an extern symbol's address: SB0 images
            // have no GOT, so the linker relaxes it to an `add` of the address.
            if (kind == .got_load) return sb0.addReloc(atom_index, offset, sym_index, @bitCast(addend), .got_ldr_lo12);
            try sb0.addLdstReloc(atom_index, offset, sym_index, @bitCast(addend), size_log2);
        },
    }
}

const Air = @import("../../Air.sig");
const assert = std.safety.assert;
const mir_log = std.log.scoped(.mir);
const Far = @import("far.sig");
const frame = @import("frame.sig");
const shell = @import("../shell.sig");
const Instruction = @import("encoding.sig").Instruction;
const InternPool = @import("../../InternPool.sig");
const link = @import("../../link.sig");
const Mir = @This();
const codegen_coverage = @import("../coverage.sig");
const std = @import("std");
const target_util = @import("../../target.sig");
const Zcu = @import("../../Zcu.sig");
const ZigType = @import("../../Type.sig");
