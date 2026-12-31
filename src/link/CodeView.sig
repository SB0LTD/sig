//! Debug information for Windows: CodeView records in object files, and a PDB next to a program.
//!
//! While functions are generated, their backend tells a `WipFunc` where lines, blocks, inlined
//! calls and variables are. Everything else waits until the flush, when all types are resolved and
//! all addresses are known. Then `prepare` and `finish` write
//!
//! - for a program or DLL: the PDB, with the debug information of the C objects in it merged in, and
//!   the entry in the image's debug directory that names it;
//! - for an object file: its `.debug$S` and `.debug$T` sections.
//!
//! The first is for images that change in place. The others are linked from an object file with these
//! sections by `Coff/Linker.sig`, and `Coff/Pdb.sig` writes their PDB.
//!
//! The records and the PDB's streams are written by zpm (`src/pdb`, `docs/PDB.md` there). A
//! compiler that is built without it (`have_pdb`) makes no debug information here.
//!
//! What is there for x86-64: lines with columns, inlined calls with their own lines, blocks,
//! arguments and variables in memory, constants, global variables, all types. ARM64 has the same.
//! Unoptimized code keeps every variable in memory, so no register ranges are needed. Functions from
//! the optimizer have lines and inlined calls, and no variables.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.safety.assert;
const log = std.log.scoped(.codeview);

const build_options = @import("build_options");
pub const have_pdb = @hasDecl(build_options, "have_pdb") and build_options.have_pdb;
const pdb = @import("sig_pdb");
const cv = pdb.cv;

const codegen = @import("../codegen.sig");
const Coff = @import("Coff.sig");
const frame = @import("Coff/frame.sig");
const Compilation = @import("../Compilation.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const Zcu = @import("../Zcu.sig");
const access = Coff.debug_access;

const CodeView = @This();

gpa: Allocator,
funcs: std.array_hash_map.Auto(InternPool.Nav.Index, Func) = .empty,
/// Structs, unions and enums whose layout is resolved.
complete: std.array_hash_map.Auto(InternPool.Index, void) = .empty,
inputs: std.ArrayList(Input) = .empty,
wip: WipFunc = .{ .gpa = undefined },
/// What the last flush made of types. The next one adds to it.
kept: ?*Types = null,
/// The checksums of source files, for the next flush.
checksums: std.array_hash_map.Auto(Zcu.File.Index, Checksum) = .empty,

const Checksum = struct { stat: @FieldType(Zcu.File, "stat"), sum: [Sha256.digest_length]u8 };
const Sha256 = std.crypto.hash.sha2.Sha256;

/// A function that is in the output.
const Func = struct {
    index: InternPool.Index,
    size: u32,
    prologue_end: u32,
    items: []const Item,
    /// The names of its variables.
    text: []const u8,
    /// Of `Item.moving`.
    parts: []const Part,

    fn deinit(func: Func, gpa: Allocator) void {
        gpa.free(func.items);
        gpa.free(func.text);
        gpa.free(func.parts);
    }
};

/// What a backend said, in the order of the code. `pc` counts from the start of the function,
/// lines from the declaration of the function they are in.
const Item = union(enum) {
    line: struct { pc: u32, line: u32, column: u32, is_stmt: bool },
    enter_block: u32,
    leave_block: u32,
    enter_inline: struct { pc: u32, func: InternPool.Index },
    leave_inline: u32,
    variable: struct { name: Name, type: InternPool.Index, reg: u32, offset: i32, by_address: bool = false },
    number: struct { name: Name, type: InternPool.Index, value: Number },
    constant: struct { name: Name, value: InternPool.Index },
    /// One that is now here and now there: `n` of the parts from `first` on.
    moving: struct { name: Name, type: InternPool.Index, arg: bool, by_address: bool, first: u32, n: u32 },

    const Name = struct { start: u32, len: u32 };
};
pub const Number = union(enum) { u: u64, i: i64 };

/// Between two places in the code `size` bytes of a variable from `off` on are there; `whole`: these
/// are all. Registers have DWARF's numbers.
pub const Part = struct {
    start: u32,
    end: u32,
    off: u32,
    size: u32,
    whole: bool,
    at: union(enum) { reg: u32, memory: struct { reg: u32, offset: i32 } },
};

/// Where a variable is while its function runs.
pub const Loc = union(enum) {
    /// In memory, `offset` bytes after what the register with this DWARF number holds.
    memory: struct { reg: u32, offset: i32 },
    /// Its address is in memory there.
    pointer: struct { reg: u32, offset: i32 },
    number: Number,
    /// In a place that is not described.
    unknown,
};

/// The debug sections of one object file that is linked in.
const Input = struct {
    object: Coff.InputObject.Index,
    sections: std.ArrayList(Section),
    /// The indices of its types in `kept`.
    map: ?[]const u32 = null,

    const Section = struct { types: bool, data: []u8, fixes: []const Fix };
    const Fix = struct { offset: u32, symbol: Coff.Symbol.Index, kind: enum { offset, section } };
};

pub fn create(arena: Allocator, gpa: Allocator) Allocator.Error!?*CodeView {
    if (!have_pdb) return null;
    const codeview = try arena.create(CodeView);
    codeview.* = .{ .gpa = gpa };
    codeview.wip.gpa = gpa;
    return codeview;
}

pub fn deinit(codeview: *CodeView) void {
    const gpa = codeview.gpa;
    if (have_pdb) codeview.dropTypes();
    for (codeview.funcs.values()) |func| func.deinit(gpa);
    codeview.funcs.deinit(gpa);
    codeview.complete.deinit(gpa);
    for (codeview.inputs.items) |*input| {
        for (input.sections.items) |part| {
            gpa.free(part.data);
            gpa.free(part.fixes);
        }
        input.sections.deinit(gpa);
    }
    codeview.inputs.deinit(gpa);
    codeview.wip.deinit();
    codeview.checksums.deinit(gpa);
}

pub fn updateContainerType(codeview: *CodeView, ty: InternPool.Index, success: bool) Allocator.Error!void {
    if (success)
        try codeview.complete.put(codeview.gpa, ty, {})
    else
        _ = codeview.complete.swapRemove(ty);
    if (have_pdb) if (codeview.kept) |kept| {
        if (kept.asked.contains(ty)) kept.stale = true;
    };
}

fn dropTypes(codeview: *CodeView) void {
    const kept = codeview.kept orelse return;
    codeview.kept = null;
    for (codeview.inputs.items) |*input| input.map = null;
    kept.deinit();
    codeview.gpa.destroy(kept);
}
/// The types of the last flush if they still say the truth, or none.
fn keptTypes(codeview: *CodeView, zcu: ?*Zcu) Allocator.Error!*Types {
    if (codeview.kept) |kept| {
        if (kept.usable(zcu)) return kept;
        codeview.dropTypes();
    }
    const gpa = codeview.gpa;
    const kept = try gpa.create(Types);
    errdefer gpa.destroy(kept);
    kept.* = try .init(gpa);
    codeview.kept = kept;
    return kept;
}

/// The records about types, and which type each is about.
pub const Types = struct {
    gpa: Allocator,
    /// For names and the maps of object files.
    arena: std.heap.ArenaAllocator,
    table: pdb.Table,
    ids: pdb.Table,
    /// The index that stands for a type wherever it is used.
    map: std.array_hash_map.Auto(InternPool.Index, u32) = .empty,
    /// The records with a type's fields.
    definitions: std.array_hash_map.Auto(InternPool.Index, Definition) = .empty,
    /// Types that need a definition still. Empty after a flush.
    pending: std.ArrayList(InternPool.Index) = .empty,
    names: std.array_hash_map.String(InternPool.Index) = .empty,

    // What the records depend on.

    /// Structs, unions and enums whose layout, or lack of one, went into a record.
    asked: std.array_hash_map.Auto(InternPool.Index, void) = .empty,
    /// The error sets of functions that infer theirs.
    inferred: std.array_hash_map.Auto(InternPool.Index, InternPool.Index) = .empty,
    /// The number of names in `anyerror`.
    errors: usize = 0,

    /// The size of both tables after the first flush. What is not used any more stays in them, so
    /// they are made anew when they have grown much.
    fresh: ?usize = null,
    /// Something has changed, or a flush did not reach its end.
    stale: bool = false,
    /// `asked` is not complete.
    missed: bool = false,
    /// Two types had the same name.
    clash: bool = false,

    const Definition = struct { index: u32, name: []const u8 };

    fn init(gpa: Allocator) Allocator.Error!Types {
        const table = try newTable(gpa, 1 << 20, 1 << 14);
        errdefer freeTable(gpa, table);
        const ids = try newTable(gpa, 1 << 18, 1 << 12);
        return .{ .gpa = gpa, .arena = .init(gpa), .table = table, .ids = ids };
    }
    fn deinit(kept: *Types) void {
        const gpa = kept.gpa;
        freeTable(gpa, kept.table);
        freeTable(gpa, kept.ids);
        kept.map.deinit(gpa);
        kept.definitions.deinit(gpa);
        kept.pending.deinit(gpa);
        kept.names.deinit(gpa);
        kept.asked.deinit(gpa);
        kept.inferred.deinit(gpa);
        kept.arena.deinit();
    }
    pub fn newTable(gpa: Allocator, size: usize, count: usize) Allocator.Error!pdb.Table {
        const bytes = try gpa.alloc(u8, size);
        errdefer gpa.free(bytes);
        const starts = try gpa.alloc(u32, count);
        errdefer gpa.free(starts);
        const hashes = try gpa.alloc(u32, count);
        errdefer gpa.free(hashes);
        return .init(bytes, starts, hashes, try gpa.alloc(u32, 2 * count));
    }
    pub fn freeTable(gpa: Allocator, table: pdb.Table) void {
        gpa.free(table.bytes);
        gpa.free(table.starts);
        gpa.free(table.hashes);
        gpa.free(table.slots);
    }

    fn usedBytes(kept: *const Types) usize {
        return kept.table.n + kept.ids.n;
    }
    fn usable(kept: *const Types, opt_zcu: ?*Zcu) bool {
        if (kept.stale) return false;
        const fresh = kept.fresh orelse return false;
        if (kept.usedBytes() > 2 * fresh + (1 << 20)) return false;
        const zcu = opt_zcu orelse return true;
        const ip = &zcu.intern_pool;
        if (kept.errors != ip.global_error_set.getNamesFromMainThread().len) return false;
        for (kept.inferred.keys(), kept.inferred.values()) |func, resolved| {
            if (ip.funcIesResolvedUnordered(func) != resolved) return false;
        }
        return true;
    }
    /// The flush has used all of it without an error.
    fn done(kept: *Types, opt_zcu: ?*Zcu) void {
        if (opt_zcu) |zcu| kept.errors = zcu.intern_pool.global_error_set.getNamesFromMainThread().len;
        if (kept.fresh == null) kept.fresh = kept.usedBytes();
        kept.stale = kept.missed;
    }
};

// ── What backends call ──

pub const WipFunc = struct {
    gpa: Allocator,
    items: std.ArrayList(Item) = .empty,
    text: std.ArrayList(u8) = .empty,
    /// For `addMoving`.
    parts: std.ArrayList(Part) = .empty,
    prologue_end: u32 = 0,
    /// How many inlined calls are open.
    depth: u32 = 0,

    fn deinit(w: *WipFunc) void {
        w.items.deinit(w.gpa);
        w.text.deinit(w.gpa);
        w.parts.deinit(w.gpa);
    }
    /// From `pc` on the code belongs to this line. Lines count from the declaration of the
    /// function, inlined or not, that is being generated; columns count from 0.
    pub fn setLine(w: *WipFunc, pc: usize, line: u32, column: u32, is_stmt: bool) Allocator.Error!void {
        try w.items.append(w.gpa, .{ .line = .{
            .pc = @intCast(pc),
            .line = line,
            .column = column,
            .is_stmt = is_stmt,
        } });
    }
    pub fn setPrologueEnd(w: *WipFunc, pc: usize) void {
        if (w.depth == 0) w.prologue_end = @intCast(pc);
    }
    pub fn enterBlock(w: *WipFunc, pc: usize) Allocator.Error!void {
        try w.items.append(w.gpa, .{ .enter_block = @intCast(pc) });
    }
    pub fn leaveBlock(w: *WipFunc, pc: usize) Allocator.Error!void {
        try w.items.append(w.gpa, .{ .leave_block = @intCast(pc) });
    }
    /// The code up to `leaveInlineFunc` is that of `func`, called in the last line that was set.
    pub fn enterInlineFunc(w: *WipFunc, pc: usize, func: InternPool.Index) Allocator.Error!void {
        try w.items.append(w.gpa, .{ .enter_inline = .{ .pc = @intCast(pc), .func = func } });
        w.depth += 1;
    }
    pub fn leaveInlineFunc(w: *WipFunc, pc: usize) Allocator.Error!void {
        try w.items.append(w.gpa, .{ .leave_inline = @intCast(pc) });
        w.depth -= 1;
    }
    pub fn addVariable(w: *WipFunc, opt_name: ?[]const u8, ty: InternPool.Index, loc: Loc) Allocator.Error!void {
        const name = try w.addName(opt_name orelse return);
        try w.items.append(w.gpa, switch (loc) {
            .memory => |m| .{ .variable = .{ .name = name, .type = ty, .reg = m.reg, .offset = m.offset } },
            .pointer => |m| .{ .variable = .{ .name = name, .type = ty, .reg = m.reg, .offset = m.offset, .by_address = true } },
            .number => |x| .{ .number = .{ .name = name, .type = ty, .value = x } },
            .unknown => return,
        });
    }
    /// Its parts are those in `parts` from `first` on. `by_address`: they are of its address.
    pub fn addMoving(w: *WipFunc, opt_name: ?[]const u8, ty: InternPool.Index, arg: bool, by_address: bool, first: usize) Allocator.Error!void {
        const n = w.parts.items.len - first;
        if (n == 0) return;
        const name = try w.addName(opt_name orelse return);
        try w.items.append(w.gpa, .{ .moving = .{ .name = name, .type = ty, .arg = arg, .by_address = by_address, .first = @intCast(first), .n = @intCast(n) } });
    }
    pub fn addConstant(w: *WipFunc, opt_name: ?[]const u8, value: InternPool.Index) Allocator.Error!void {
        const name = try w.addName(opt_name orelse return);
        try w.items.append(w.gpa, .{ .constant = .{ .name = name, .value = value } });
    }
    fn addName(w: *WipFunc, name: []const u8) Allocator.Error!Item.Name {
        const start = w.text.items.len;
        try w.text.appendSlice(w.gpa, name);
        return .{ .start = @intCast(start), .len = @intCast(name.len) };
    }
};

/// The output for a backend that generates `func_index` now. `finishFunc` follows.
pub fn startFunc(codeview: *CodeView, zcu: *const Zcu, func_index: InternPool.Index) Allocator.Error!*WipFunc {
    const w = &codeview.wip;
    w.items.clearRetainingCapacity();
    w.text.clearRetainingCapacity();
    w.parts.clearRetainingCapacity();
    w.prologue_end = 0;
    w.depth = 0;
    const func = zcu.funcInfo(func_index);
    try w.setLine(0, func.lbrace_line, func.lbrace_column, true);
    return w;
}
pub fn finishFunc(codeview: *CodeView, zcu: *const Zcu, func_index: InternPool.Index, size: usize) Allocator.Error!void {
    const gpa = codeview.gpa;
    const w = &codeview.wip;
    assert(w.depth == 0);
    try codeview.funcs.ensureUnusedCapacity(gpa, 1);
    const items = try gpa.dupe(Item, w.items.items);
    errdefer gpa.free(items);
    const text = try gpa.dupe(u8, w.text.items);
    errdefer gpa.free(text);
    const parts = try gpa.dupe(Part, w.parts.items);
    const gop = codeview.funcs.getOrPutAssumeCapacity(zcu.funcInfo(func_index).owner_nav);
    if (gop.found_existing) gop.value_ptr.deinit(gpa);
    gop.value_ptr.* = .{
        .index = func_index,
        .size = @intCast(size),
        .prologue_end = w.prologue_end,
        .items = items,
        .text = text,
        .parts = parts,
    };
}
/// The function is not described: it failed, or its module has no debug information.
pub fn dropFunc(codeview: *CodeView, nav: InternPool.Nav.Index) void {
    const old = codeview.funcs.fetchSwapRemove(nav) orelse return;
    old.value.deinit(codeview.gpa);
}

// ── Object files that are linked in ──

/// Keeps the debug sections of an object file. `sections` and `symbols` are those of
/// `Coff.loadObject`, which has decided by now what goes into the image.
pub fn loadInput(
    codeview: *CodeView,
    coff: *Coff,
    object: Coff.InputObject.Index,
    sections: anytype,
    symbols: anytype,
    fr: *Io.File.Reader,
    file_offset: u64,
) !void {
    const gpa = codeview.gpa;
    var input: Input = .{ .object = object, .sections = .empty };
    errdefer {
        for (input.sections.items) |part| {
            gpa.free(part.data);
            gpa.free(part.fixes);
        }
        input.sections.deinit(gpa);
    }
    for (sections) |*part| {
        const name = part.name.toSlice(coff);
        const has_types = std.mem.eql(u8, name, ".debug$T");
        if (!has_types and !std.mem.eql(u8, name, ".debug$S")) continue;
        if (part.header.size_of_raw_data == 0) continue;

        // What describes a function that another object has already goes with that function.
        var root = part;
        for (0..sections.len) |_| {
            if (root.comdat != .ASSOCIATIVE) break;
            root = &sections[@intCast(@backingInt(root.comdat_association) - 1)];
        }
        if (root != part and root.comdat_result == .skip) continue;

        const data = try gpa.alloc(u8, part.header.size_of_raw_data);
        errdefer gpa.free(data);
        try fr.seekTo(file_offset + part.header.pointer_to_raw_data);
        try fr.interface.readSliceAll(data);

        var fixes: std.ArrayList(Input.Fix) = .empty;
        defer fixes.deinit(gpa);
        try fr.seekTo(file_offset + part.header.pointer_to_relocations);
        var count: u32 = part.header.number_of_relocations;
        if (part.header.flags.LNK_NRELOC_OVFL and count == 0xffff) {
            // The first one only holds the number of all, itself included.
            const first = try fr.interface.take(relocation_size);
            count = std.mem.readInt(u32, first[0..4], .little) -| 1;
        }
        for (0..count) |_| {
            const bytes = try fr.interface.take(relocation_size);
            const offset = std.mem.readInt(u32, bytes[0..4], .little) -% part.header.virtual_address;
            const symbol = symbols.getPtr(std.mem.readInt(u32, bytes[4..8], .little)) orelse continue;
            const kind = relocKind(coff, std.mem.readInt(u16, bytes[8..10], .little)) orelse continue;
            const len: u32 = switch (kind) {
                .offset => 4,
                .section => 2,
            };
            if (offset > data.len or data.len - offset < len) continue;
            try fixes.append(gpa, .{ .offset = offset, .symbol = symbol.si, .kind = kind });
        }
        const owned_fixes = try fixes.toOwnedSlice(gpa);
        errdefer gpa.free(owned_fixes);
        try input.sections.append(gpa, .{ .types = has_types, .data = data, .fixes = owned_fixes });
    }
    if (input.sections.items.len == 0) return;
    try codeview.inputs.append(gpa, input);
}

const relocation_size = 10;
const RelocKind = @FieldType(Input.Fix, "kind");

fn relocKind(coff: *Coff, number: u16) ?RelocKind {
    inline for (.{ .offset, .section }) |kind| {
        if (relocNumber(coff, kind) == number) return kind;
    }
    return null;
}
fn relocNumber(coff: *Coff, kind: RelocKind) ?u16 {
    return switch (access.targetLoad(coff, &coff.headerPtr().machine)) {
        .AMD64 => @backingInt(@as(std.coff.IMAGE.REL.AMD64, switch (kind) {
            .offset => .SECREL,
            .section => .SECTION,
        })),
        .ARM64 => @backingInt(@as(std.coff.IMAGE.REL.ARM64, switch (kind) {
            .offset => .SECREL,
            .section => .SECTION,
        })),
        .I386 => @backingInt(@as(std.coff.IMAGE.REL.I386, switch (kind) {
            .offset => .SECREL,
            .section => .SECTION,
        })),
        else => null,
    };
}

// ── The flush ──

/// Makes room in the output for what `finish` writes. Everything else has its place by now, except
/// for base relocations.
pub fn prepare(codeview: *CodeView, coff: *Coff, arena: Allocator) link.Error!void {
    if (!have_pdb) unreachable;
    (if (access.isImage(coff)) prepareImage(coff, arena) else codeview.prepareObject(coff, arena)) catch |err|
        return fail(coff, err);
}
/// Writes the PDB and the image's reference to it. Everything has its final address.
pub fn finish(codeview: *CodeView, coff: *Coff, arena: Allocator) link.Error!void {
    if (!have_pdb) unreachable;
    if (access.isImage(coff)) codeview.finishImage(coff, arena) catch |err| return fail(coff, err);
}

pub const WriteError = link.Error || error{
    MappedFileIo,
    /// The program has more debug information than the format can hold.
    TooLarge,
    Internal,
};

fn fail(coff: *Coff, err: WriteError) link.Error {
    const diags = &coff.base.comp.link_diags;
    return switch (err) {
        error.MappedFileIo => diags.fail("linker failed to write debug information: {t}", .{coff.mf.io_err.?}),
        error.TooLarge, error.Internal => diags.fail("linker failed to write debug information: {t}", .{err}),
        else => |e| e,
    };
}

/// The errors of zpm's writers, given that there is always room and records have the right form.
pub fn narrow(err: anyerror) WriteError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLong, error.TooLarge => error.TooLarge,
        else => error.Internal,
    };
}

const image_section = ".buildid";
const debug_directory_size = @sizeOf(std.coff.DebugDirectoryEntry);

pub fn pdbPath(
    base: *const link.File,
    options: *const link.File.OpenOptions,
    arena: Allocator,
) Allocator.Error!struct { Io.Dir, []const u8 } {
    if (options.pdb_out_path) |path| return .{ Io.Dir.cwd(), path };
    const sub_path = base.emit.sub_path;
    const extension = std.fs.path.extension(sub_path);
    return .{
        base.emit.root_dir.handle,
        try arena.print("{s}.pdb", .{sub_path[0 .. sub_path.len - extension.len]}),
    };
}

fn prepareImage(coff: *Coff, arena: Allocator) WriteError!void {
    const gpa = coff.base.comp.gpa;
    _, const path = try pdbPath(&coff.base, &coff.options, arena);
    const size = debug_directory_size + 24 + std.fs.path.basename(path).len + 1;
    const ni = (try section(coff, image_section, .{
        .CNT_INITIALIZED_DATA = true,
        .MEM_READ = true,
    })).node(coff);
    try ni.resizeLeaf(gpa, &coff.mf, ni.alignment(&coff.mf).forward(size));
    while (try access.idle(coff)) {}
}

fn section(coff: *Coff, name: []const u8, flags: std.coff.SectionHeader.Flags) WriteError!Coff.Symbol.Index {
    const string = try access.getOrPutString(coff, name);
    if (coff.section_table.getPtr(string)) |existing| return existing.si;
    const si = try access.addSection(coff, string, flags);
    try settle(coff);
    return si;
}
fn settle(coff: *Coff) WriteError!void {
    while (try access.resolve(coff)) {}
    while (try access.idle(coff)) {}
}

fn finishImage(codeview: *CodeView, coff: *Coff, arena: Allocator) WriteError!void {
    var b: Builder = try .init(codeview, coff, arena, .image);
    defer b.deinit();
    try b.ownProgram();
    try b.mergeInputs();
    const guid = try b.identity();

    const dir, const path = try pdbPath(&coff.base, &coff.options, arena);
    try b.writePdb(guid, dir, path);
    b.kept.done(b.zcu);

    // The entry of the debug directory, then what it points to.
    const si = coff.section_table.getPtr(try access.getOrPutString(coff, image_section)).?.si;
    const ni = si.node(coff);
    const rva = si.get(coff).rva;
    const bytes = ni.slice(&coff.mf);
    @memset(bytes, 0);
    const name = std.fs.path.basename(path);
    const data = bytes[debug_directory_size..];
    data[0..24].* = pdb.rsds(guid, 1);
    @memcpy(data[24..][0..name.len], name);
    cv.put(u32, bytes, 12, @backingInt(std.coff.DebugType.CODEVIEW));
    cv.put(u32, bytes, 16, @intCast(24 + name.len + 1));
    cv.put(u32, bytes, 20, rva + debug_directory_size);
    cv.put(u32, bytes, 24, @intCast(ni.fileLocation(&coff.mf, false).offset + debug_directory_size));
    const directory = coff.dataDirectoryPtr(.DEBUG);
    access.targetStore(coff, &directory.virtual_address, rva);
    access.targetStore(coff, &directory.size, debug_directory_size);
    const header = coff.headerPtr();
    var flags = access.targetLoad(coff, &header.flags);
    flags.DEBUG_STRIPPED = false;
    access.targetStore(coff, &header.flags, flags);
}

/// An object file: symbols and lines name code by relocations.
fn prepareObject(codeview: *CodeView, coff: *Coff, arena: Allocator) WriteError!void {
    const zcu = coff.base.comp.zcu orelse return;
    if (zcu.llvm_object != null) return;
    // Everything that is named here needs a symbol.
    for (coff.navs.values()) |si| if (si.get(coff).ni != .none) try coff.pendingSymbolTableEntry(si);
    try settle(coff);

    var b: Builder = try .init(codeview, coff, arena, .object);
    defer b.deinit();
    try b.ownProgram();

    var symbols: std.ArrayList(u8) = .empty;
    defer symbols.deinit(b.gpa);
    try b.debugS(&symbols);
    try writeObjectSection(coff, ".debug$S", symbols.items, b.fixes.items);

    symbols.clearRetainingCapacity();
    try b.debugT(&symbols);
    try writeObjectSection(coff, ".debug$T", symbols.items, &.{});
    b.kept.done(b.zcu);
}

/// A place in a section of an object file that the linker fills in: the offset of a symbol in its
/// section (4 bytes), then the number of the section (2 bytes).
const ObjectFix = struct { at: u32, symbol: Coff.Symbol.Index };

fn writeObjectSection(coff: *Coff, name: []const u8, bytes: []const u8, fixes: []const ObjectFix) WriteError!void {
    const gpa = coff.base.comp.gpa;
    const si = try section(coff, name, .{
        .CNT_INITIALIZED_DATA = true,
        .MEM_DISCARDABLE = true,
        .MEM_READ = true,
    });
    const number = si.get(coff).section_number;
    const ni = si.node(coff);
    try ni.resizeLeaf(gpa, &coff.mf, ni.alignment(&coff.mf).forward(bytes.len));

    // The header has 16 bits for the number of relocations. When they are not enough, the first
    // relocation says how many there are.
    const count = 2 * fixes.len;
    number.section(coff).relocation_count = @intCast(count);
    const overflow = count >= 0xffff;
    const table_len = count + @intFromBool(overflow);
    const table = &number.section(coff).relocation_table_ni;
    if (table_len > 0) {
        const table_size = table_len * relocation_size;
        if (table.unwrap()) |table_ni| {
            try table_ni.resizeLeaf(gpa, &coff.mf, table_size);
        } else {
            try coff.nodes.ensureUnusedCapacity(gpa, 1);
            table.* = .wrap(try access.sectionParent(coff).addFloatingChild(gpa, &coff.mf, .{
                .size = table_size,
                .alignment = .@"2",
                .moved = true,
                .resized = true,
            }));
            coff.nodes.appendAssumeCapacity(.{ .relocation_table = number });
        }
    }
    try settle(coff);

    const content = ni.slice(&coff.mf);
    @memcpy(content[0..bytes.len], bytes);
    @memset(content[bytes.len..], 0);
    if (table_len > 0) {
        const out = table.unwrap().?.slice(&coff.mf);
        var n: usize = 0;
        if (overflow) {
            cv.put(u32, out, 0, @intCast(table_len));
            cv.put(u32, out, 4, 0);
            cv.put(u16, out, 8, 0);
            n += relocation_size;
        }
        for (fixes) |fix| {
            const symbol = fix.symbol.sti(coff).unwrap() orelse return error.Internal;
            inline for (.{ .{ .offset, 0 }, .{ .section, 4 } }) |part| {
                cv.put(u32, out, n, fix.at + part[1]);
                cv.put(u32, out, n + 4, symbol);
                cv.put(u16, out, n + 8, relocNumber(coff, part[0]) orelse return error.Internal);
                n += relocation_size;
            }
        }
    }

    // The section ends with its last record, not with the padding of the file.
    const header = number.header(coff);
    var flags = access.targetLoad(coff, &header.flags);
    flags.LNK_NRELOC_OVFL = overflow;
    access.targetStore(coff, &header.flags, flags);
    access.targetStore(coff, &header.size_of_raw_data, @intCast(bytes.len));
    access.targetStore(coff, &header.number_of_relocations, @intCast(@min(table_len, 0xffff)));
    if (coff.symbolTableSectionAuxEntryPtr(si.sti(coff))) |aux| {
        access.targetStore(coff, &aux.length, @intCast(bytes.len));
        access.targetStore(coff, &aux.number_of_relocations, @intCast(@min(table_len, 0xffff)));
    }
}

// ── What every PDB needs, whichever linker made the image (see `Coff/Pdb.sig`) ──

pub fn enlarge(gpa: Allocator, table: *pdb.Table) WriteError!void {
    const old = table.*;
    const new = try Types.newTable(gpa, 2 * old.bytes.len, 2 * old.starts.len);
    errdefer Types.freeTable(gpa, new);
    table.grow(new.bytes, new.starts, new.hashes, new.slots) catch |err| return narrow(err);
    Types.freeTable(gpa, old);
}
pub fn newNames(arena: Allocator) WriteError!pdb.Names {
    return pdb.Names.init(try arena.alloc(u8, 1 << 16), try arena.alloc(u32, 1 << 11)) catch |err| return narrow(err);
}
/// Room for `count` names that have `len` bytes with their zeros.
pub fn enlargeNames(arena: Allocator, names: *pdb.Names, count: usize, len: usize) WriteError!void {
    while (!names.fitsAll(count, len)) names.grow(
        try arena.alloc(u8, 2 * names.bytes.len),
        try arena.alloc(u32, 2 * names.slots.len),
    ) catch |err| return narrow(err);
}

pub const MergeError = WriteError || error{ Invalid, Unsupported };
pub fn mergeError(err: anyerror) MergeError {
    return switch (err) {
        error.Invalid => error.Invalid,
        // Its records are longer or deeper than any compiler's.
        error.Unsupported, error.NoSpace, error.TooLong => error.Unsupported,
        else => narrow(err),
    };
}
/// Adds the types of a `.debug$T` section. The result, in `arena`, has their new indices.
pub fn mergeTypes(
    gpa: Allocator,
    arena: Allocator,
    table: *pdb.Table,
    ids: *pdb.Table,
    data: []const u8,
    scratch: []u8,
) MergeError![]const u32 {
    const room = pdb.merge.countTypes(data) catch |err| return mergeError(err);
    const map = try arena.alloc(u32, room);
    while (true) {
        const count = pdb.merge.addTypes(table, ids, data, map, scratch) catch |err| switch (err) {
            error.NoSpace => {
                try enlarge(gpa, table);
                try enlarge(gpa, ids);
                continue;
            },
            else => return mergeError(err),
        };
        return map[0..count];
    }
}
pub fn warnLeftOut(name: []const u8, err: error{ Invalid, Unsupported }) void {
    // The program is right without it: the file's functions just have no source.
    log.warn("debug information of {s} is left out: {s}", .{ name, switch (err) {
        error.Unsupported => "it is in another file or of an unknown kind",
        error.Invalid => "it is damaged",
    } });
}

/// Writes the PDB. The first `globals_end` bytes of the symbols are globals, the others publics;
/// their indexes are made here.
pub fn writeFile(
    comp: *Compilation,
    dir: Io.Dir,
    path: []const u8,
    arena: Allocator,
    globals_end: usize,
    parts: pdb.Program,
) WriteError!void {
    createFile(comp.io, dir, path, arena, globals_end, parts) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.AlreadyReported, error.TooLarge, error.Internal => |e| return e,
        else => |e| return comp.link_diags.fail("failed to write '{s}': {t}", .{ path, e }),
    };
}

/// The same for whoever has no compilation.
pub fn createFile(
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    arena: Allocator,
    globals_end: usize,
    parts: pdb.Program,
) !void {
    var whole = parts;
    const symbols = whole.symbols;
    const count = pdb.gsi.count(symbols) catch |err| return narrow(err);
    const entries = try arena.alloc(pdb.gsi.Entry, count);
    whole.globals = pdb.gsi.Index.init(symbols, 0, globals_end, entries) catch |err| return narrow(err);
    whole.publics = pdb.gsi.Index.init(
        symbols,
        globals_end,
        symbols.len,
        entries[whole.globals.entries.len..],
    ) catch |err| return narrow(err);
    const layout = whole.layout(
        try arena.alloc(u32, whole.streams()),
        try arena.alloc(u32, whole.streams()),
    ) catch |err| return narrow(err);
    const scratch = try arena.alloc(u32, @max(whole.publics.entries.len, whole.modules.len));

    const file = try dir.createFile(io, path, .{});
    defer file.close(io);
    var file_writer = file.writer(io, try arena.alloc(u8, 1 << 16));
    whole.write(&layout, &file_writer.interface, scratch) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
        else => return narrow(err),
    };
    file_writer.interface.flush() catch return file_writer.err.?;
}

/// Collects the records of one output.
const Builder = struct {
    codeview: *CodeView,
    coff: *Coff,
    zcu: ?*Zcu,
    gpa: Allocator,
    arena: Allocator,
    output: enum { image, object },
    cpu: cv.Cpu,

    kept: *Types,
    names: pdb.Names,
    /// Object files only: where `symbols` name an id. Ids follow the types in one table there, so
    /// their indices are known only after all types are.
    id_places: std.ArrayList(u32) = .empty,
    /// Room for one record.
    scratch: []u8,

    symbols: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(u8) = .empty,
    /// Images only: what is found by name.
    globals: std.ArrayList(u8) = .empty,
    /// Object files only: first those of `symbols`, then those of `lines`.
    symbol_fixes: std.ArrayList(ObjectFix) = .empty,
    line_fixes: std.ArrayList(ObjectFix) = .empty,
    fixes: std.ArrayList(ObjectFix) = .empty,
    checksums: std.ArrayList(u8) = .empty,

    files: std.array_hash_map.Auto(Zcu.File.Index, u32) = .empty,
    file_names: std.ArrayList(u32) = .empty,
    inlinees: std.array_hash_map.Auto(InternPool.Index, ?cv.Inlinee) = .empty,
    /// Object files and archives' members of other compilers, and ours, which is the first.
    modules: std.ArrayList(pdb.Module) = .empty,
    contributions: std.ArrayList(pdb.Contribution) = .empty,
    input_modules: std.array_hash_map.Auto(Coff.InputObject.Index, u16) = .empty,

    rows: std.ArrayList(Row) = .empty,

    const Row = struct { pc: u32, line: u32, column: u32, is_stmt: bool };

    fn init(codeview: *CodeView, coff: *Coff, arena: Allocator, output: @FieldType(Builder, "output")) WriteError!Builder {
        const gpa = coff.base.comp.gpa;
        // The object file of LLVM is one of the inputs.
        const opt_zcu = if (coff.base.comp.zcu) |zcu| if (zcu.llvm_object == null) zcu else null else null;
        const kept = try codeview.keptTypes(opt_zcu);
        kept.stale = true; // until `done`
        kept.clash = false;
        return .{
            .codeview = codeview,
            .coff = coff,
            .zcu = opt_zcu,
            .gpa = gpa,
            .arena = arena,
            .output = output,
            .cpu = switch (access.targetLoad(coff, &coff.headerPtr().machine)) {
                .AMD64 => .x64,
                .ARM64 => .arm64,
                .I386 => .x86,
                else => return error.Internal,
            },
            .kept = kept,
            .names = try newNames(arena),
            .scratch = try arena.alloc(u8, pdb.merge.scratch_size),
        };
    }
    fn deinit(b: *Builder) void {
        const gpa = b.gpa;
        b.symbols.deinit(gpa);
        b.lines.deinit(gpa);
        b.globals.deinit(gpa);
        b.symbol_fixes.deinit(gpa);
        b.line_fixes.deinit(gpa);
        b.fixes.deinit(gpa);
        b.checksums.deinit(gpa);
        b.files.deinit(gpa);
        b.file_names.deinit(gpa);
        b.inlinees.deinit(gpa);
        b.modules.deinit(gpa);
        b.contributions.deinit(gpa);
        b.input_modules.deinit(gpa);
        b.id_places.deinit(gpa);
        b.rows.deinit(gpa);
    }
    /// `program`, with types of an earlier flush if possible.
    fn ownProgram(b: *Builder) WriteError!void {
        try b.program();
        if (!b.kept.clash or b.kept.fresh == null) return;
        // A type may have the name of one that is gone, and debuggers would find the old one.
        b.codeview.dropTypes();
        b.kept = try b.codeview.keptTypes(b.zcu);
        b.kept.stale = true;
        b.symbols.clearRetainingCapacity();
        b.lines.clearRetainingCapacity();
        b.globals.clearRetainingCapacity();
        b.symbol_fixes.clearRetainingCapacity();
        b.line_fixes.clearRetainingCapacity();
        b.id_places.clearRetainingCapacity();
        b.checksums.clearRetainingCapacity();
        b.files.clearRetainingCapacity();
        b.file_names.clearRetainingCapacity();
        b.inlinees.clearRetainingCapacity();
        b.modules.clearRetainingCapacity();
        b.contributions.clearRetainingCapacity();
        try b.program();
    }

    // ── Writing records ──

    /// Appends what `write` writes, which is at most `room` bytes.
    fn append(b: *Builder, list: *std.ArrayList(u8), room: usize, comptime write: anytype, args: anytype) WriteError!void {
        try list.ensureUnusedCapacity(b.gpa, room);
        var o: cv.Out = .init(list.unusedCapacitySlice());
        @call(.auto, write, .{&o} ++ args) catch |err| return narrow(err);
        list.items.len += o.n;
    }
    fn symbol(b: *Builder, list: *std.ArrayList(u8), comptime write: anytype, args: anytype) WriteError!void {
        try b.append(list, pdb.merge.scratch_size, write, args);
    }
    fn addType(b: *Builder, comptime write: anytype, args: anytype) WriteError!u32 {
        return b.addRecord(&b.kept.table, write, args);
    }
    fn addId(b: *Builder, comptime write: anytype, args: anytype) WriteError!u32 {
        return b.addRecord(&b.kept.ids, write, args);
    }
    /// The record of `symbols` that starts at `start` has the index of an id at `at`.
    fn idPlace(b: *Builder, start: usize, at: usize) WriteError!void {
        if (b.output == .object) try b.id_places.append(b.gpa, @intCast(start + at));
    }
    fn addRecord(b: *Builder, table: *pdb.Table, comptime write: anytype, args: anytype) WriteError!u32 {
        var o: cv.Out = .init(b.scratch);
        @call(.auto, write, .{&o} ++ args) catch |err| return narrow(err);
        return b.put(table, o.written());
    }
    fn put(b: *Builder, table: *pdb.Table, record: []const u8) WriteError!u32 {
        if (!table.fits(record.len)) try enlarge(b.gpa, table);
        return table.add(record) catch |err| return narrow(err);
    }
    fn addName(b: *Builder, name: []const u8) WriteError!u32 {
        try enlargeNames(b.arena, &b.names, 1, name.len + 1);
        return b.names.add(name) catch |err| return narrow(err);
    }
    // ── Our own code ──

    const Place = struct { offset: u32, section: u16, characteristics: u32 };

    /// Where a symbol is. In an object file that is for the linker to say.
    fn place(b: *Builder, si: Coff.Symbol.Index) ?Place {
        const coff = b.coff;
        const sym = si.get(coff);
        if (sym.ni == .none) return null;
        const number = @backingInt(sym.section_number);
        if (number <= 0) return null;
        const header = sym.section_number.header(coff);
        const characteristics: u32 = @bitCast(access.targetLoad(coff, &header.flags));
        return switch (b.output) {
            .image => .{
                .offset = sym.rva - access.targetLoad(coff, &header.virtual_address),
                .section = @intCast(number),
                .characteristics = characteristics,
            },
            .object => .{ .offset = 0, .section = 0, .characteristics = characteristics },
        };
    }
    /// The same for debug information: a variable of a thread counts from the start of its block.
    fn symbolPlace(b: *Builder, si: Coff.Symbol.Index) ?Place {
        var where = b.place(si) orelse return null;
        if (b.output == .object) return where;
        const coff = b.coff;
        const block = (coff.pseudo_section_table.get(.@".tls") orelse return where).get(coff);
        var it = si.get(coff).ni;
        while (it.unwrap()) |ni| : (it = ni.parent(&coff.mf)) if (it == block.ni) {
            where.offset = si.get(coff).rva - block.rva;
            break;
        };
        return where;
    }
    /// `at`: of the offset field in the last record or subsection of `list`, which began at `start`.
    fn fix(b: *Builder, list: *std.ArrayList(ObjectFix), start: usize, at: usize, si: Coff.Symbol.Index) WriteError!void {
        if (b.output == .image) return;
        try list.append(b.gpa, .{ .at = @intCast(start + at), .symbol = si });
    }

    /// The module with the code this compilation generated.
    fn program(b: *Builder) WriteError!void {
        const zcu = b.zcu orelse return;
        const ip = &zcu.intern_pool;
        const comp = zcu.comp;
        const codeview = b.codeview;
        const coff = b.coff;
        const object_name = try b.arena.print("{s}.obj", .{comp.root_name});

        try b.symbol(&b.symbols, cv.objname, .{object_name});
        const version = build_options.semver;
        try b.symbol(&b.symbols, cv.compile3, .{ b.cpu, 0, [4]u16{
            @intCast(version.major),
            @intCast(version.minor),
            @intCast(version.patch),
            0,
        }, "Sig" });

        for (codeview.funcs.keys(), codeview.funcs.values()) |nav, *func| {
            const si = coff.navs.get(nav) orelse continue;
            const where = b.place(si) orelse continue;
            try b.function(nav, func, si, where);
        }
        for (coff.navs.keys(), coff.navs.values()) |nav_index, si| {
            if (codeview.funcs.contains(nav_index)) continue;
            const nav = ip.getNav(nav_index);
            const resolved = nav.resolved orelse continue;
            if (ip.isFunctionType(resolved.type)) continue;
            const mod = zcu.navFileScope(nav_index).mod orelse continue;
            if (mod.strip) continue;
            const where = b.symbolPlace(si) orelse continue;
            const thread_local = resolved.@"threadlocal" and comp.config.any_non_single_threaded;
            const ty = try b.useWhole(.fromInterned(resolved.type));
            const list = if (b.output == .image) &b.globals else &b.symbols;
            const start = list.items.len;
            try b.symbol(list, cv.data32, .{
                if (thread_local) cv.S.lthread32 else cv.S.ldata32,
                ty,
                where.offset,
                where.section,
                nav.fqn.toSlice(ip),
            });
            try b.fix(&b.symbol_fixes, start, cv.data_offset_at, si);
        }
        try b.definePending();
        for (b.kept.definitions.values()) |definition| {
            const list = if (b.output == .image) &b.globals else &b.symbols;
            try b.symbol(list, cv.udt, .{ definition.index, definition.name });
        }
        const first_id: u32 = if (b.output == .image) 0 else b.kept.table.count;
        for (b.id_places.items) |at| cv.put(u32, b.symbols.items, at, cv.get(u32, b.symbols.items, at) + first_id);

        // The files, and the first lines of the functions that were inlined.
        try b.append(&b.lines, 16 + b.checksums.items.len, subsection, .{ cv.Sub.checksums, b.checksums.items });
        var inlinees: std.ArrayList(cv.Inlinee) = .empty;
        defer inlinees.deinit(b.gpa);
        for (b.inlinees.values()) |inlinee| if (inlinee) |x| {
            try inlinees.append(b.gpa, .{ .id = x.id + first_id, .file = x.file, .line = x.line });
        };
        if (inlinees.items.len > 0) try b.append(
            &b.lines,
            16 + inlinees.items.len * @sizeOf(cv.Inlinee),
            cv.inlineeLines,
            .{@as([]const cv.Inlinee, inlinees.items)},
        );

        if (b.output == .image) {
            cv.linkScopes(b.symbols.items, pdb.module_symbols_at, try b.arena.alloc(u32, 1 << 16)) catch |err| return narrow(err);
            try b.modules.append(b.gpa, .{
                .name = object_name,
                .object = object_name,
                .symbols = b.symbols.items,
                .lines = b.lines.items,
                .files = b.file_names.items,
            });
        }
    }
    fn subsection(o: *cv.Out, kind: u32, bytes: []const u8) cv.Error!void {
        const at = try cv.beginSub(o, kind);
        try o.bytes(bytes);
        try cv.endSub(o, at);
    }

    const Decl = struct {
        /// The place of the file's entry among the checksums.
        file: u32,
        /// From 1.
        line: u32,
    };
    /// Null: the source has changed, and the function is gone.
    fn declOf(b: *Builder, nav_index: InternPool.Nav.Index) WriteError!?Decl {
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const resolved = ip.getNav(nav_index).srcInst(ip).resolveFull(ip) orelse return null;
        const file = zcu.fileByIndex(resolved.file);
        const zir = file.zir orelse return null;
        const gop = try b.files.getOrPut(b.gpa, resolved.file);
        if (!gop.found_existing) {
            gop.value_ptr.* = @intCast(b.checksums.items.len);
            const name = try b.addName(try file.path.toAbsolute(&zcu.comp.dirs, b.arena));
            if (try b.checksumOf(resolved.file)) |sum|
                try b.append(&b.checksums, cv.checksum_entry + sum.len, cv.fileChecksum, .{ name, .sha256, @as([]const u8, &sum) })
            else
                try b.append(&b.checksums, cv.checksum_entry, cv.fileChecksum, .{ name, .none, "" });
            try b.file_names.append(b.gpa, name);
        }
        return .{ .file = gop.value_ptr.*, .line = zir.getDeclaration(resolved.inst).src_line + 1 };
    }

    /// By it a debugger knows whether it shows the source that was compiled. Null: the file is not
    /// that any more. The source is often not in memory, because its ZIR came from the cache; then
    /// it is read, so that the output is the same either way.
    fn checksumOf(b: *Builder, index: Zcu.File.Index) WriteError!?[Sha256.digest_length]u8 {
        const zcu = b.zcu.?;
        const io = zcu.comp.io;
        const file = zcu.fileByIndex(index);
        var sum: [Sha256.digest_length]u8 = undefined;
        if (file.is_builtin) {
            Sha256.hash(file.source orelse return null, &sum, .{});
            return sum;
        }
        const all = &b.codeview.checksums;
        if (all.get(index)) |known| if (sameFile(known.stat, file.stat)) return known.sum;
        if (file.source) |source| {
            Sha256.hash(source, &sum, .{});
        } else {
            const source = readSource(b.gpa, io, zcu, file) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => return null,
            };
            defer b.gpa.free(source);
            Sha256.hash(source, &sum, .{});
        }
        try all.put(b.codeview.gpa, index, .{ .stat = file.stat, .sum = sum });
        return sum;
    }
    fn sameFile(x: @FieldType(Zcu.File, "stat"), y: @FieldType(Zcu.File, "stat")) bool {
        return x.size == y.size and x.inode == y.inode and x.mtime.nanoseconds == y.mtime.nanoseconds;
    }
    fn readSource(gpa: Allocator, io: Io, zcu: *const Zcu, file: *const Zcu.File) ![]u8 {
        const dir, const sub_path = file.path.openInfo(&zcu.comp.dirs);
        const opened = try dir.openFile(io, sub_path, .{});
        defer opened.close(io);
        if (!sameFile(.init(try opened.stat(io)), file.stat)) return error.FileChanged;
        const source = try gpa.alloc(u8, @intCast(file.stat.size));
        errdefer gpa.free(source);
        var file_reader = opened.reader(io, &.{});
        file_reader.interface.readSliceAll(source) catch |err| return switch (err) {
            error.ReadFailed => file_reader.err.?,
            error.EndOfStream => error.FileChanged,
        };
        return source;
    }

    fn function(b: *Builder, nav_index: InternPool.Nav.Index, func: *const Func, si: Coff.Symbol.Index, where: Place) WriteError!void {
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const decl = try b.declOf(nav_index) orelse return;
        const name = ip.getNav(nav_index).fqn.toSlice(ip);
        const signature = try b.use(.fromInterned(zcu.funcInfo(func.index).ty));

        const start = b.symbols.items.len;
        try b.symbol(&b.symbols, cv.proc, .{cv.Proc{
            .global = false,
            .id = b.output == .object,
            .code_size = func.size,
            .debug_start = func.prologue_end,
            .debug_end = func.size,
            .type = switch (b.output) {
                .image => signature,
                .object => try b.addId(cv.funcId, .{ 0, signature, name }),
            },
            .offset = where.offset,
            .segment = where.section,
            .flags = switch (zcu.navFileScope(nav_index).mod.?.optimize_mode) {
                .debug => 0,
                .safe, .fast, .small => cv.Proc.optimized,
            },
            .name = name,
        }});
        try b.fix(&b.symbol_fixes, start, cv.Proc.offset_at, si);
        try b.idPlace(start, cv.Proc.type_at);
        if (b.frameOf(si, func.size)) |x| {
            // Variables name their register themselves; this is what unwinders start from.
            const register: cv.FrameBase = if (x.pointer) .frame else .stack;
            try b.symbol(&b.symbols, cv.frameproc, .{cv.FrameProc{
                .size = x.locals,
                .saved_registers = x.saved,
                .locals = register,
                .params = register,
            }});
        }

        const items = func.items;
        const partner = try b.gpa.alloc(u32, items.len);
        defer b.gpa.free(partner);
        const shown = try b.gpa.alloc(bool, items.len);
        defer b.gpa.free(shown);
        try pairScopes(b.gpa, items, partner, shown);

        // First what is in the function itself, then the calls that are inlined into it: a call is
        // not looked for inside a block.
        var i: usize = 0;
        while (i < items.len) : (i += 1) switch (items[i]) {
            .enter_inline => i = partner[i],
            .enter_block => |pc| if (shown[i]) {
                const at = b.symbols.items.len;
                const end = items[partner[i]].leave_block;
                try b.symbol(&b.symbols, cv.block32, .{ end - pc, where.offset + pc, where.section, "" });
                try b.fix(&b.symbol_fixes, at, cv.block_offset_at, si);
            },
            .leave_block => if (shown[i]) try b.symbol(&b.symbols, cv.end, .{cv.S.end}),
            .moving => |x| try b.moving(func, x, si, where),
            else => try b.variable(func, items[i]),
        };
        i = 0;
        while (i < items.len) : (i += 1) switch (items[i]) {
            .enter_inline => |call| {
                const end = partner[i];
                if (items[end].leave_inline == call.pc or !try b.inlinedCall(func, i, end, partner)) {
                    // Nothing is left of it, or it has no source any more.
                    i = end;
                }
            },
            .leave_inline => try b.symbol(&b.symbols, cv.end, .{cv.S.inlinesite_end}),
            else => {},
        };
        try b.symbol(&b.symbols, cv.end, .{switch (b.output) {
            .image => cv.S.end,
            .object => cv.S.proc_id_end,
        }});

        try b.collectRows(items, 0, items.len, partner, func.size);
        const rows = try b.gpa.alloc(cv.LineRow, b.rows.items.len);
        defer b.gpa.free(rows);
        for (rows, b.rows.items) |*to, row| to.* = .{
            .code = row.pc,
            .line = decl.line + row.line,
            .column = @intCast(@min(row.column + 1, 0xffff)),
            .statement = row.is_stmt,
        };
        const lines_start = b.lines.items.len;
        try b.append(&b.lines, cv.linesSize(rows.len), cv.lines, .{
            where.offset, where.section, func.size, decl.file, @as([]const cv.LineRow, rows),
        });
        try b.fix(&b.line_fixes, lines_start, cv.lines_offset_at, si);

        if (b.output == .image) {
            try b.contributions.append(b.gpa, .{
                .section = where.section,
                .offset = where.offset,
                .size = func.size,
                .characteristics = where.characteristics,
                .module = 0,
            });
            // The first module: its symbols start right after the signature.
            try b.symbol(&b.globals, cv.procref, .{ false, @as(u32, @intCast(pdb.module_symbols_at + start)), 0, name });
        }
    }

    fn frameOf(b: *Builder, si: Coff.Symbol.Index, size: u32) ?frame.Frame {
        const ni = si.get(b.coff).ni.unwrap() orelse return null;
        const node = ni.sliceConst(&b.coff.mf);
        const code = node[0..@min(size, node.len)];
        return switch (b.cpu) {
            .x86, .arm => null,
            .x64 => frame.of(.x86_64, code),
            .arm64 => frame.of(.aarch64, code),
        };
    }

    /// `partner[i]`: the other end of the block or call that starts or ends at `i`. `shown[i]`:
    /// whether a block, outside of inlined calls, has variables.
    fn pairScopes(gpa: Allocator, items: []const Item, partner: []u32, shown: []bool) WriteError!void {
        @memset(shown, false);
        var open: std.ArrayList(u32) = .empty;
        defer open.deinit(gpa);
        var depth: usize = 0;
        for (items, 0..) |item, i| switch (item) {
            .enter_block => try open.append(gpa, @intCast(i)),
            .enter_inline => {
                try open.append(gpa, @intCast(i));
                depth += 1;
            },
            .leave_block, .leave_inline => {
                const first = open.pop() orelse return error.Internal;
                partner[first] = @intCast(i);
                partner[i] = first;
                shown[i] = shown[first];
                if (item == .leave_inline) depth -= 1;
                if (item == .leave_inline and items[first] != .enter_inline) return error.Internal;
                if (item == .leave_block and items[first] != .enter_block) return error.Internal;
            },
            .variable, .number, .constant, .moving => if (depth == 0) for (open.items) |block| {
                shown[block] = true;
            },
            .line => {},
        };
        if (open.items.len != 0) return error.Internal;
    }

    /// The lines of `items[from..to]` without those of calls that are inlined there. The code of
    /// such a call stays with the line it is called in.
    fn collectRows(b: *Builder, items: []const Item, from: usize, to: usize, partner: []const u32, end_pc: u32) WriteError!void {
        b.rows.clearRetainingCapacity();
        var i = from;
        while (i < to) : (i += 1) switch (items[i]) {
            .enter_inline => i = partner[i],
            .line => |x| try b.addRow(.{ .pc = x.pc, .line = x.line, .column = x.column, .is_stmt = x.is_stmt }, end_pc),
            else => {},
        };
    }
    fn addRow(b: *Builder, row: Row, end_pc: u32) WriteError!void {
        if (row.pc >= end_pc) return;
        const all = b.rows.items;
        if (all.len > 0) {
            const last = &all[all.len - 1];
            if (row.pc < last.pc) return error.Internal;
            if (row.pc == last.pc) {
                // No code is in between.
                last.* = row;
                return;
            }
            if (row.line == last.line and row.column == last.column and row.is_stmt == last.is_stmt) return;
        }
        try b.rows.append(b.gpa, row);
    }

    /// Opens the record of the call at `items[start]` and writes its variables. The calls inside
    /// follow it.
    fn inlinedCall(b: *Builder, func: *const Func, start: usize, end: usize, partner: []const u32) WriteError!bool {
        const items = func.items;
        const call = items[start].enter_inline;
        const inlinee = try b.inlineeOf(call.func) orelse return false;
        const end_pc = items[end].leave_inline;

        // What is there before the first statement belongs to its opening brace.
        const callee = b.zcu.?.funcInfo(call.func);
        try b.collectRows(items, start + 1, end, partner, end_pc);
        const rows = b.rows.items;
        const buf = try b.gpa.alloc(u8, @min(64 + 32 * (rows.len + 1), cv.max_record));
        defer b.gpa.free(buf);
        var annotations: cv.Annotations = .init(buf);
        annotations.file = inlinee.file;
        if (rows.len == 0 or rows[0].pc > call.pc) annotations.row(
            call.pc,
            @intCast(callee.lbrace_line),
            inlinee.file,
        ) catch |err| return narrow(err);
        for (rows) |row| {
            if (row.pc < call.pc) return error.Internal;
            annotations.row(row.pc, @intCast(row.line), inlinee.file) catch |err| return narrow(err);
        }
        annotations.close(end_pc) catch |err| return narrow(err);
        try b.idPlace(b.symbols.items.len, cv.inlinee_at);
        try b.symbol(&b.symbols, cv.inlinesite, .{ inlinee.id, @as([]const u8, annotations.o.written()) });

        var i = start + 1;
        while (i < end) : (i += 1) switch (items[i]) {
            .enter_inline => i = partner[i],
            else => try b.variable(func, items[i]),
        };
        return true;
    }
    fn inlineeOf(b: *Builder, func_index: InternPool.Index) WriteError!?cv.Inlinee {
        if (b.inlinees.get(func_index)) |known| return known;
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const func = zcu.funcInfo(func_index);
        const inlinee: ?cv.Inlinee = if (try b.declOf(func.owner_nav)) |decl| .{
            .id = try b.addId(cv.funcId, .{
                0,
                try b.use(.fromInterned(func.ty)),
                ip.getNav(func.owner_nav).fqn.toSlice(ip),
            }),
            .file = decl.file,
            .line = decl.line,
        } else null;
        try b.inlinees.put(b.gpa, func_index, inlinee);
        return inlinee;
    }

    fn moving(b: *Builder, func: *const Func, x: @FieldType(Item, "moving"), si: Coff.Symbol.Index, where: Place) WriteError!void {
        const ty: Type = .fromInterned(x.type);
        if (!b.hasBits(ty)) return;
        var index = try b.useWhole(ty);
        if (x.by_address) index = try b.addType(cv.reference, .{ index, @as(u8, @intCast(Type.ptrAbiSize(b.zcu.?.getTarget()))) });
        try b.symbol(&b.symbols, cv.local, .{ index, @as(u16, if (x.arg) cv.Local.param else 0), nameIn(func, x.name) });
        for (func.parts[x.first..][0..x.n]) |*p| {
            const reg = (switch (p.at) {
                .reg => |r| b.cpu.part(r, p.size),
                .memory => |m| b.cpu.register(m.reg),
            }) orelse continue;
            var start = p.start;
            while (start < p.end) {
                // The length has 16 bits.
                const len: u16 = @intCast(@min(p.end - start, 0xf000));
                const range: cv.Range = .{ .offset = where.offset + start, .segment = where.section, .len = len };
                const at = b.symbols.items.len;
                switch (p.at) {
                    .reg => if (p.whole)
                        try b.symbol(&b.symbols, cv.defrangeRegister, .{ reg, range })
                    else
                        try b.symbol(&b.symbols, cv.defrangeSubfieldRegister, .{ reg, @as(u12, @intCast(p.off)), range }),
                    .memory => |m| if (p.whole)
                        try b.symbol(&b.symbols, cv.defrangeRegisterRel, .{ reg, m.offset, range })
                    else
                        try b.symbol(&b.symbols, cv.defrangeRegisterRelPart, .{ reg, @as(u12, @intCast(p.off)), m.offset, range }),
                }
                // The place of the code comes behind the register, its flags and one number more.
                try b.fix(&b.symbol_fixes, at, if (p.at == .reg and p.whole) 8 else 12, si);
                start += len;
            }
        }
    }
    fn variable(b: *Builder, func: *const Func, item: Item) WriteError!void {
        const zcu = b.zcu.?;
        switch (item) {
            else => {},
            .variable => |x| {
                const reg = b.cpu.register(x.reg) orelse return;
                const ty: Type = .fromInterned(x.type);
                if (!b.hasBits(ty)) return;
                var index = try b.useWhole(ty);
                if (x.by_address) index = try b.addType(cv.reference, .{ index, @as(u8, @intCast(Type.ptrAbiSize(zcu.getTarget()))) });
                try b.symbol(&b.symbols, cv.regrel32, .{ x.offset, index, reg, nameIn(func, x.name) });
            },
            .number => |x| {
                const ty: Type = .fromInterned(x.type);
                if (!b.isNumber(ty)) return;
                try b.symbol(&b.symbols, cv.constant, .{ try b.use(ty), numberOf(x.value), nameIn(func, x.name) });
            },
            .constant => |x| {
                const value: Value = .fromInterned(x.value);
                if (value.isUndef(zcu)) return;
                const ty = value.typeOf(zcu);
                const index = if (ty.toIntern() == .comptime_int_type)
                    cv.Basic.i64
                else if (b.isNumber(ty))
                    try b.use(ty)
                else
                    return;
                const number = b.numberOfValue(value) orelse return;
                try b.symbol(&b.symbols, cv.constant, .{ index, number, nameIn(func, x.name) });
            },
        }
    }
    fn nameIn(func: *const Func, name: Item.Name) []const u8 {
        return func.text[name.start..][0..name.len];
    }
    fn numberOf(x: Number) cv.Number {
        return switch (x) {
            .u => |v| .{ .u = v },
            .i => |v| .{ .i = v },
        };
    }
    /// Null: it needs more than 64 bits.
    fn numberOfValue(b: *Builder, value: Value) ?cv.Number {
        var space: Value.BigIntSpace = undefined;
        const big = value.toBigInt(&space, b.zcu.?);
        if (big.toInt(u64)) |x| return .{ .u = x } else |_| {}
        if (big.toInt(i64)) |x| return .{ .i = x } else |_| {}
        return null;
    }
    fn isNumber(b: *Builder, ty: Type) bool {
        return b.hasBits(ty) and switch (ty.zigTypeTag(b.zcu.?)) {
            .int, .bool, .@"enum" => true,
            else => false,
        };
    }

    // ── Types ──

    /// Whether the layout is known. That of a type which only pointers mention may never be.
    fn isComplete(b: *Builder, ty: Type) bool {
        const zcu = b.zcu.?;
        if (ty.isGenericPoison()) return false;
        return switch (ty.zigTypeTag(zcu)) {
            .array, .vector => b.isComplete(ty.childType(zcu)),
            .optional => b.isComplete(ty.optionalChild(zcu)),
            .error_union => b.isComplete(ty.errorUnionPayload(zcu)),
            .@"fn", .@"opaque" => false,
            .@"struct" => if (ty.isTuple(zcu)) {
                for (0..ty.structFieldCount(zcu)) |i| {
                    if (!b.isComplete(ty.fieldType(i, zcu))) return false;
                }
                return true;
            } else b.isResolved(ty),
            .@"union", .@"enum" => b.isResolved(ty),
            else => true,
        };
    }
    fn isResolved(b: *Builder, ty: Type) bool {
        const kept = b.kept;
        kept.asked.put(b.gpa, ty.toIntern(), {}) catch {
            kept.missed = true;
        };
        return b.codeview.complete.contains(ty.toIntern());
    }
    fn hasBits(b: *Builder, ty: Type) bool {
        return b.isComplete(ty) and ty.hasRuntimeBits(b.zcu.?);
    }

    /// The index of a type. For structs and unions it only names the type: so they can point to
    /// each other. `T_VOID` stands for a type without a value at run time.
    fn use(b: *Builder, ty: Type) WriteError!u32 {
        if (b.kept.map.get(ty.toIntern())) |known| return known;
        const made = try b.make(ty);
        try b.kept.map.put(b.gpa, ty.toIntern(), made);
        return made;
    }
    /// The same with the fields.
    fn useWhole(b: *Builder, ty: Type) WriteError!u32 {
        const index = try b.use(ty);
        return if (b.isNamedAggregate(ty) and b.hasBits(ty)) b.define(ty) else index;
    }
    fn definePending(b: *Builder) WriteError!void {
        while (b.kept.pending.pop()) |ty| _ = try b.define(.fromInterned(ty));
    }

    fn isNamedAggregate(b: *Builder, ty: Type) bool {
        return switch (b.zcu.?.intern_pool.indexToKey(ty.toIntern())) {
            .struct_type, .union_type => true,
            else => false,
        };
    }
    /// Different types have different names: debuggers find a type by its name.
    fn typeName(b: *Builder, ty: Type) WriteError![]const u8 {
        const arena = b.kept.arena.allocator();
        const name = try arena.print("{f}", .{ty.fmt(b.zcu.?)});
        const gop = try b.kept.names.getOrPut(b.gpa, name);
        if (!gop.found_existing) gop.value_ptr.* = ty.toIntern();
        if (gop.value_ptr.* == ty.toIntern()) return name;
        b.kept.clash = true;
        return arena.print("{s}#{d}", .{ name, @backingInt(ty.toIntern()) });
    }

    fn make(b: *Builder, ty: Type) WriteError!u32 {
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        if (ty.isGenericPoison()) return cv.Basic.void_;
        switch (ip.indexToKey(ty.toIntern())) {
            .func_type => |func_type| return b.functionType(func_type),
            .ptr_type => |ptr_type| if (ptr_type.flags.size == .slice) {
                var fields: Fields = try .init(b, 2, 6);
                defer fields.deinit();
                try fields.member(try b.use(ty.slicePtrFieldType(zcu)), 0, "ptr");
                try fields.member(try b.use(.usize), Type.ptrAbiSize(zcu.getTarget()), "len");
                return b.structType(&fields, ty.abiSize(zcu), try b.typeName(ty));
            } else {
                var child = try b.use(.fromInterned(ptr_type.child));
                if (child != cv.Basic.void_ and (ptr_type.flags.is_const or ptr_type.flags.is_volatile) and
                    !ip.isFunctionType(ptr_type.child))
                {
                    child = try b.addType(cv.modifier, .{ child, ptr_type.flags.is_const, ptr_type.flags.is_volatile });
                }
                return b.addType(cv.pointer, .{ child, @as(u8, @intCast(Type.ptrAbiSize(zcu.getTarget()))) });
            },
            .struct_type, .union_type => {
                const complete = b.hasBits(ty);
                if (complete) try b.kept.pending.append(b.gpa, ty.toIntern());
                const name = try b.typeName(ty);
                return if (b.isPlainUnion(ty))
                    b.addType(cv.unionType, .{ 0, cv.Property.forward, 0, 0, name })
                else
                    b.addType(cv.structure, .{ cv.LF.structure, 0, cv.Property.forward, 0, 0, name });
            },
            else => {},
        }
        if (!b.hasBits(ty)) return cv.Basic.void_;

        switch (ip.indexToKey(ty.toIntern())) {
            else => return cv.Basic.void_,
            .int_type => return b.intType(ty),
            .simple_type => |simple| switch (simple) {
                .bool => return cv.Basic.bool8,
                .f16, .f32, .f64, .f80, .f128, .c_longdouble => return switch (ty.floatBits(zcu.getTarget())) {
                    16 => cv.Basic.f16,
                    32 => cv.Basic.f32,
                    64 => cv.Basic.f64,
                    80 => cv.Basic.f80,
                    128 => cv.Basic.f128,
                    else => unreachable,
                },
                .usize, .isize, .c_char, .c_short, .c_ushort, .c_int, .c_uint, .c_long, .c_ulong, .c_longlong, .c_ulonglong => return b.intType(ty),
                .anyerror => return b.errorSet(ty, ip.global_error_set.getNamesFromMainThread()),
                .adhoc_inferred_error_set => return b.use(.anyerror),
                else => return cv.Basic.void_,
            },
            .error_set_type => |set| return b.errorSet(ty, set.names.get(ip)),
            .inferred_error_set_type => |func_index| {
                const resolved = ip.funcIesResolvedUnordered(func_index);
                try b.kept.inferred.put(b.gpa, func_index, resolved);
                return b.use(if (resolved == .none) .anyerror else .fromInterned(resolved));
            },
            .enum_type => return b.enumType(ty),
            .array_type, .vector_type => {
                const child = ty.childType(zcu);
                const size = ty.abiSize(zcu);
                const len = switch (ip.indexToKey(ty.toIntern())) {
                    .array_type => ty.arrayLenIncludingSentinel(zcu),
                    else => ty.vectorLen(zcu),
                };
                // Vectors of `bool` and of odd integers are not made of whole elements.
                if (!b.hasBits(child) or child.abiSize(zcu) * len > size) return b.bytesType(size);
                return b.addType(cv.array, .{ try b.use(child), cv.Basic.u64, child.abiSize(zcu) * len, "" });
            },
            .opt_type => {
                if (ty.optionalReprIsPayload(zcu)) return b.use(ty.optionalChild(zcu));
                const child = ty.optionalChild(zcu);
                var fields: Fields = try .init(b, 2, 16);
                defer fields.deinit();
                var flag_offset: u64 = 0;
                if (b.hasBits(child)) {
                    flag_offset = child.abiSize(zcu);
                    try fields.member(try b.use(child), 0, "value");
                }
                try fields.member(cv.Basic.bool8, flag_offset, "has_value");
                return b.structType(&fields, ty.abiSize(zcu), try b.typeName(ty));
            },
            .error_union_type => |error_union| {
                const payload: Type = .fromInterned(error_union.payload_type);
                const set: Type = .fromInterned(error_union.error_set_type);
                if (!b.hasBits(payload)) return b.use(set);
                var fields: Fields = try .init(b, 2, 16);
                defer fields.deinit();
                try fields.member(try b.use(payload), codegen.errUnionPayloadOffset(payload, zcu), "value");
                try fields.member(try b.sized(set, Type.anyerror.abiSize(zcu)), codegen.errUnionErrorOffset(payload, zcu), "error");
                return b.structType(&fields, ty.abiSize(zcu), try b.typeName(ty));
            },
            .tuple_type => |tuple| {
                var fields: Fields = try .init(b, tuple.types.len, 10 * tuple.types.len);
                defer fields.deinit();
                for (tuple.types.get(ip), tuple.values.get(ip), 0..) |field_type, value, i| {
                    const field: Type = .fromInterned(field_type);
                    if (value != .none or !b.hasBits(field)) continue;
                    var buf: [16]u8 = undefined;
                    const name = std.mem.print(&buf, "{d}", .{i}) catch unreachable;
                    try fields.member(try b.use(field), ty.structFieldOffset(i, zcu), name);
                }
                return b.structType(&fields, ty.abiSize(zcu), try b.typeName(ty));
            },
        }
    }

    /// A type for the field of a known size: its own, or numbers where it has none.
    fn sized(b: *Builder, ty: Type, size: u64) WriteError!u32 {
        const index = try b.use(ty);
        if (index != cv.Basic.void_) return index;
        return cv.Basic.integer(size, false) orelse b.bytesType(size);
    }
    fn bytesType(b: *Builder, size: u64) WriteError!u32 {
        return b.addType(cv.array, .{ cv.Basic.uchar, cv.Basic.u64, size, "" });
    }
    fn intType(b: *Builder, ty: Type) WriteError!u32 {
        const zcu = b.zcu.?;
        const size = ty.abiSize(zcu);
        if (cv.Basic.integer(size, ty.intInfo(zcu).signedness == .signed)) |basic| return basic;
        if (size % 8 != 0) return b.bytesType(size);
        return b.addType(cv.array, .{ cv.Basic.u64, cv.Basic.u64, size, "" });
    }

    fn functionType(b: *Builder, func_type: InternPool.Key.FuncType) WriteError!u32 {
        const ip = &b.zcu.?.intern_pool;
        var params: std.ArrayList(u32) = .empty;
        defer params.deinit(b.gpa);
        for (func_type.param_types.get(ip)) |param| {
            const ty: Type = .fromInterned(param);
            if (!b.hasBits(ty)) continue;
            try params.append(b.gpa, try b.use(ty));
        }
        // An argument without a type: more may follow.
        if (func_type.is_var_args) try params.append(b.gpa, cv.Basic.none);
        const args = try b.addType(cv.list, .{ cv.LF.arglist, @as([]const u32, params.items) });
        const returns = try b.use(.fromInterned(func_type.return_type));
        return b.addType(cv.procedure, .{ returns, @as(u16, @intCast(params.items.len)), args });
    }

    fn errorSet(b: *Builder, ty: Type, names: []const InternPool.NullTerminatedString) WriteError!u32 {
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const underlying = cv.Basic.integer(Type.anyerror.abiSize(zcu), false) orelse return error.Internal;
        var len: usize = "success".len;
        for (names) |name| len += name.toSlice(ip).len;
        var fields: Fields = try .init(b, names.len + 1, len);
        defer fields.deinit();
        // What an error union or optional holds in its place when there is no error.
        try fields.enumerate(.{ .u = 0 }, "success");
        for (names) |name| {
            const value = ip.getErrorValueIfExists(name) orelse continue;
            try fields.enumerate(.{ .u = value }, name.toSlice(ip));
        }
        const list = try fields.finish();
        return b.addType(cv.enumType, .{ fields.f.members(), 0, underlying, list, try b.typeName(ty) });
    }

    fn enumType(b: *Builder, ty: Type) WriteError!u32 {
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const loaded = ip.loadEnumType(ty.toIntern());
        const tag: Type = .fromInterned(loaded.int_tag_type);
        const underlying = cv.Basic.integer(ty.abiSize(zcu), tag.intInfo(zcu).signedness == .signed) orelse
            return b.intType(tag);
        const names = loaded.field_names.get(ip);
        var len: usize = 0;
        for (names) |name| len += name.toSlice(ip).len;
        var fields: Fields = try .init(b, names.len, len);
        defer fields.deinit();
        for (names, 0..) |name, i| {
            const number: cv.Number = if (loaded.field_values.len == 0)
                .{ .u = i }
            else
                b.numberOfValue(.fromInterned(loaded.field_values.get(ip)[i])) orelse continue;
            try fields.enumerate(number, name.toSlice(ip));
        }
        const list = try fields.finish();
        return b.addType(cv.enumType, .{ fields.f.members(), 0, underlying, list, try b.typeName(ty) });
    }

    /// Whether the type is a CodeView union and not a struct with one inside.
    fn isPlainUnion(b: *Builder, ty: Type) bool {
        const ip = &b.zcu.?.intern_pool;
        if (ip.indexToKey(ty.toIntern()) != .union_type) return false;
        const loaded = ip.loadUnionType(ty.toIntern());
        return loaded.layout != .@"bitpack" and !(b.hasBits(ty) and loaded.has_runtime_tag);
    }

    /// The record with the fields of a struct or union.
    fn define(b: *Builder, ty: Type) WriteError!u32 {
        if (b.kept.definitions.get(ty.toIntern())) |known| return known.index;
        const zcu = b.zcu.?;
        const ip = &zcu.intern_pool;
        const size = ty.abiSize(zcu);
        const name = try b.typeName(ty);
        const index = switch (ip.indexToKey(ty.toIntern())) {
            else => return error.Internal,
            .struct_type => index: {
                const loaded = ip.loadStructType(ty.toIntern());
                const names = loaded.field_names.get(ip);
                const field_types = loaded.field_types.get(ip);
                var len: usize = 4;
                for (names) |field_name| len += field_name.toSlice(ip).len;
                var fields: Fields = try .init(b, names.len + 1, len);
                defer fields.deinit();
                switch (loaded.layout) {
                    .auto, .@"extern" => for (names, field_types, 0..) |field_name, field_type, i| {
                        const field: Type = .fromInterned(field_type);
                        if (loaded.field_is_comptime_bits.get(ip, i) or !b.hasBits(field)) continue;
                        try fields.member(try b.use(field), loaded.field_offsets.get(ip)[i], field_name.toSlice(ip));
                    },
                    .@"bitpack" => if (if (size <= 8) cv.Basic.integer(size, false) else null) |base| {
                        var position: u64 = 0;
                        for (names, field_types) |field_name, field_type| {
                            const bits = Type.fromInterned(field_type).bitSize(zcu);
                            defer position += bits;
                            if (bits == 0) continue;
                            const field = try b.addType(cv.bitfield, .{ base, @as(u8, @intCast(bits)), @as(u8, @intCast(position)) });
                            try fields.member(field, 0, field_name.toSlice(ip));
                        }
                    } else {
                        try fields.member(try b.sized(.fromInterned(loaded.bitpack_backing_int_type), size), 0, "bits");
                    },
                }
                break :index try b.structType(&fields, size, name);
            },
            .union_type => index: {
                const loaded = ip.loadUnionType(ty.toIntern());
                if (loaded.layout == .@"bitpack") {
                    var fields: Fields = try .init(b, 1, 4);
                    defer fields.deinit();
                    try fields.member(try b.sized(.fromInterned(loaded.bitpack_backing_int_type), size), 0, "bits");
                    break :index try b.structType(&fields, size, name);
                }
                const names = ip.loadEnumType(loaded.enum_tag_type).field_names.get(ip);
                var len: usize = 0;
                for (names) |field_name| len += field_name.toSlice(ip).len;
                var fields: Fields = try .init(b, names.len, len);
                defer fields.deinit();
                for (names, loaded.field_types.get(ip)) |field_name, field_type| {
                    const field: Type = .fromInterned(field_type);
                    if (!b.hasBits(field)) continue;
                    try fields.member(try b.use(field), 0, field_name.toSlice(ip));
                }
                const layout = Type.getUnionLayout(loaded, zcu);
                const payload_size = if (loaded.has_runtime_tag) layout.payload_size else size;
                const payload_name = if (loaded.has_runtime_tag) try b.arena.print("{s}.payload", .{name}) else name;
                const list = try fields.finish();
                const payload = try b.addType(cv.unionType, .{ fields.f.members(), 0, list, payload_size, payload_name });
                if (!loaded.has_runtime_tag) break :index payload;

                var parts: Fields = try .init(b, 2, 16);
                defer parts.deinit();
                if (layout.tag_size > 0) try parts.member(
                    try b.sized(.fromInterned(loaded.enum_tag_type), layout.tag_size),
                    layout.tagOffset(),
                    "tag",
                );
                if (layout.payload_size > 0) try parts.member(payload, layout.payloadOffset(), "payload");
                break :index try b.structType(&parts, size, name);
            },
        };
        try b.kept.definitions.put(b.gpa, ty.toIntern(), .{ .index = index, .name = name });
        return index;
    }
    fn structType(b: *Builder, fields: *Fields, size: u64, name: []const u8) WriteError!u32 {
        const list = try fields.finish();
        return b.addType(cv.structure, .{ cv.LF.structure, fields.f.members(), 0, list, size, name });
    }

    const Fields = struct {
        b: *Builder,
        buf: []u8,
        f: cv.Fields,

        /// Room for `count` fields whose names have `names` bytes together.
        fn init(b: *Builder, count: usize, names_len: usize) WriteError!Fields {
            // Kind and access, type, number, zero and padding.
            const buf = try b.gpa.alloc(u8, 24 * count + names_len);
            return .{ .b = b, .buf = buf, .f = .init(buf) };
        }
        fn deinit(fields: *Fields) void {
            fields.b.gpa.free(fields.buf);
        }
        fn member(fields: *Fields, ty: u32, offset: u64, name: []const u8) WriteError!void {
            fields.f.member(ty, offset, name) catch |err| return narrow(err);
        }
        fn enumerate(fields: *Fields, value: cv.Number, name: []const u8) WriteError!void {
            fields.f.enumerate(value, name) catch |err| return narrow(err);
        }
        fn finish(fields: *Fields) WriteError!u32 {
            const b = fields.b;
            var split = fields.f.split();
            var last: ?u32 = null;
            while (true) {
                var o: cv.Out = .init(b.scratch);
                if (!(fields.f.next(&split, &o, last) catch |err| return narrow(err))) return last.?;
                last = try b.put(&b.kept.table, o.written());
            }
        }
    };

    // ── The code of object files ──

    fn mergeInputs(b: *Builder) WriteError!void {
        for (b.codeview.inputs.items) |*input| {
            b.mergeInput(input) catch |err| switch (err) {
                error.Invalid, error.Unsupported => |e| warnLeftOut(try input.object.path(b.coff).toString(b.arena), e),
                else => |e| return e,
            };
        }
        for (b.coff.input_sections.items) |*code| {
            const module = b.input_modules.get(code.ioi) orelse continue;
            const where = b.place(code.si) orelse continue;
            if (code.file_location.size == 0) continue;
            try b.contributions.append(b.gpa, .{
                .section = where.section,
                .offset = where.offset,
                .size = @intCast(code.file_location.size),
                .characteristics = where.characteristics,
                .module = module,
            });
        }
    }
    fn mergeInput(b: *Builder, input: *Input) MergeError!void {
        const coff = b.coff;
        const arena = b.arena;
        var map: []const u32 = &.{};
        var has_types = false;
        var size: usize = 0;
        for (input.sections.items) |*part| {
            if (!part.types) {
                size += part.data.len;
                continue;
            }
            // A file has one such section; a second one's indices would mean other types.
            if (has_types) return error.Unsupported;
            has_types = true;
            map = input.map orelse try mergeTypes(
                b.gpa,
                b.kept.arena.allocator(),
                &b.kept.table,
                &b.kept.ids,
                part.data,
                b.scratch,
            );
            input.map = map;
        }

        const module = std.math.cast(u16, b.modules.items.len) orelse return error.TooLarge;
        try b.globals.ensureUnusedCapacity(b.gpa, 2 * size + 64);
        var globals: cv.Out = .init(b.globals.unusedCapacitySlice());
        var object: pdb.merge.Object = .{
            .ids = &b.kept.ids,
            .names = &b.names,
            .map = map,
            .module = module,
            .symbols = .init(try arena.alloc(u8, 2 * size + 64)),
            .globals = &globals,
            .lines = .init(try arena.alloc(u8, 2 * size + 64)),
            .files = try arena.alloc(u32, size / 8 + 1),
        };
        for (input.sections.items) |*part| if (!part.types) {
            // A copy: another flush starts from what the file has.
            const data = try arena.dupe(u8, part.data);
            for (part.fixes) |x| {
                // What is not in the image has no section.
                const nowhere: Place = .{ .offset = 0, .section = 0, .characteristics = 0 };
                const where = if (x.symbol == .null) nowhere else b.symbolPlace(x.symbol) orelse nowhere;
                switch (x.kind) {
                    .offset => cv.put(u32, data, x.offset, cv.get(u32, data, x.offset) +% where.offset),
                    .section => cv.put(u16, data, x.offset, where.section),
                }
            }
            object.scan(data) catch |err| return mergeError(err);
            try enlargeNames(arena, &b.names, size / 8 + 1, object.strings.len + 1);
            object.add(data) catch |err| return mergeError(err);
        };
        cv.linkScopes(object.symbols.written(), pdb.module_symbols_at, try arena.alloc(u32, 1 << 12)) catch |err|
            return mergeError(err);

        const path = try input.object.path(coff).toString(arena);
        try b.modules.append(b.gpa, .{
            .name = input.object.memberName(coff) orelse path,
            .object = path,
            .symbols = object.symbols.written(),
            .lines = object.lines.written(),
            .files = object.files[0..object.num_files],
        });
        b.globals.items.len += globals.n;

        try b.input_modules.put(b.gpa, input.object, module);
    }

    // ── The output ──

    /// The PDB's GUID: the same for the same program.
    fn identity(b: *Builder) WriteError![16]u8 {
        std.mem.sortUnstable(pdb.Contribution, b.contributions.items, {}, pdb.Contribution.before);
        var hasher: std.crypto.hash.Blake3 = .init(.{});
        for (b.modules.items) |module| {
            hasher.update(module.symbols);
            hasher.update(module.lines);
        }
        hasher.update(b.globals.items);
        hasher.update(b.kept.table.bytes[0..b.kept.table.n]);
        hasher.update(b.kept.ids.bytes[0..b.kept.ids.n]);
        hasher.update(b.names.bytes[0..b.names.n]);
        // The code too: a debugger must not take the PDB of a program that only looks alike.
        for (b.coff.section_table.values()) |x| {
            if (b.coff.section_table.getPtr(try access.getOrPutString(b.coff, image_section)).?.si == x.si) continue;
            hasher.update(x.si.node(b.coff).sliceConst(&b.coff.mf));
        }
        var guid: [16]u8 = undefined;
        hasher.final(&guid);
        return guid;
    }

    fn writePdb(b: *Builder, guid: [16]u8, dir: Io.Dir, path: []const u8) WriteError!void {
        const coff = b.coff;
        const globals_end = b.globals.items.len;
        if (b.zcu) |zcu| for (b.codeview.funcs.keys()) |nav| {
            const where = b.place(coff.navs.get(nav) orelse continue) orelse continue;
            const ip = &zcu.intern_pool;
            try b.symbol(&b.globals, cv.pub32, .{ true, where.offset, where.section, ip.getNav(nav).fqn.toSlice(ip) });
        };
        for (coff.globals.keys(), coff.globals.values()) |name, global| {
            const where = b.place(global.si) orelse continue;
            const code = where.characteristics & 0x2000_0000 != 0; // executable
            try b.symbol(&b.globals, cv.pub32, .{ code, where.offset, where.section, name.toSlice(coff) });
        }

        try writeFile(coff.base.comp, dir, path, b.arena, globals_end, .{
            .cpu = b.cpu,
            .guid = guid,
            .signature = cv.get(u32, &guid, 0),
            .types = &b.kept.table,
            .ids = &b.kept.ids,
            .names = &b.names,
            .modules = b.modules.items,
            .contributions = b.contributions.items,
            .section_headers = @ptrCast(coff.sectionTableSlice()),
            .symbols = b.globals.items,
            .globals = undefined,
            .publics = undefined,
        });
    }

    /// The contents of `.debug$S`, and `fixes` for it.
    fn debugS(b: *Builder, out: *std.ArrayList(u8)) WriteError!void {
        const gpa = b.gpa;
        try out.appendSlice(gpa, &.{ 4, 0, 0, 0 });
        const symbols_at = out.items.len + 8;
        try b.append(out, 16 + b.symbols.items.len, subsection, .{ cv.Sub.symbols, b.symbols.items });
        for (b.symbol_fixes.items) |x| try b.fixes.append(gpa, .{ .at = @intCast(symbols_at + x.at), .symbol = x.symbol });
        const lines_at = out.items.len;
        try out.appendSlice(gpa, b.lines.items);
        for (b.line_fixes.items) |x| try b.fixes.append(gpa, .{ .at = @intCast(lines_at + x.at), .symbol = x.symbol });
        try b.append(out, 16 + b.names.n, subsection, .{ cv.Sub.strings, b.names.bytes[0..b.names.n] });
    }
    /// The contents of `.debug$T`: types, then ids.
    fn debugT(b: *Builder, out: *std.ArrayList(u8)) WriteError!void {
        try out.appendSlice(b.gpa, &.{ 4, 0, 0, 0 });
        try out.appendSlice(b.gpa, b.kept.table.bytes[0..b.kept.table.n]);
        try out.appendSlice(b.gpa, b.kept.ids.bytes[0..b.kept.ids.n]);
    }
};

test "blocks with variables are shown, others are not" {
    if (!have_pdb) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const name: Item.Name = .{ .start = 0, .len = 0 };
    const x: Item = .{ .variable = .{ .name = name, .type = .u32_type, .reg = 6, .offset = -8 } };
    const items = [_]Item{
        .{ .enter_block = 0 }, // 0
        .{ .enter_block = 4 }, // 1
        x,
        .{ .leave_block = 8 }, // 3
        .{ .enter_block = 8 }, // 4
        .{ .enter_inline = .{ .pc = 8, .func = .none } }, // 5
        x,
        .{ .leave_inline = 12 }, // 7
        .{ .leave_block = 12 }, // 8
        .{ .leave_block = 16 }, // 9
    };
    var partner: [items.len]u32 = undefined;
    var shown: [items.len]bool = undefined;
    try Builder.pairScopes(gpa, &items, &partner, &shown);
    try std.testing.expectEqual(9, partner[0]);
    try std.testing.expectEqual(1, partner[3]);
    try std.testing.expectEqual(7, partner[5]);
    try std.testing.expect(shown[0] and shown[1] and shown[3] and shown[9]);
    try std.testing.expect(!shown[4] and !shown[8]);
    try std.testing.expectError(error.Internal, Builder.pairScopes(gpa, items[0..2], partner[0..2], shown[0..2]));
}

test "types are made anew when one has changed" {
    if (!have_pdb) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var codeview: CodeView = .{ .gpa = gpa };
    codeview.wip.gpa = gpa;
    defer codeview.deinit();
    const kept = try codeview.keptTypes(null);
    kept.done(null);
    try std.testing.expectEqual(kept, try codeview.keptTypes(null));
    try kept.asked.put(gpa, .u32_type, {});
    try codeview.updateContainerType(.u8_type, true);
    try std.testing.expect(kept.usable(null));
    try codeview.updateContainerType(.u32_type, true);
    try std.testing.expect(!kept.usable(null));
    try std.testing.expectEqual(0, (try codeview.keptTypes(null)).asked.count());
}
