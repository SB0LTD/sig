//! Applies a linker script (`-T`): which input sections go where, addresses, segments and symbols.
//!
//! Without `SECTIONS` only the symbols, assertions and the entry point of the script matter, and the
//! usual layout is kept.
//!
//! With `SECTIONS`, one output section of the script becomes one or more neighbouring section headers of
//! the same name: input sections that follow each other share a header (a "run"), and everything that the
//! linker lays out as a unit (generated sections, merged strings, sections of self-hosted code) has its
//! own. Input that the script does not mention goes right after the last output section of its kind.

arena: std.heap.ArenaAllocator,
path: Path,
script: Script,

/// What the script assigns, by name.
symbols: std.array_hash_map.String(ScriptSymbol) = .empty,
/// Other symbols that expressions mention, with their index in `LinkerDefined`.
references: std.array_hash_map.String(Reference) = .empty,

placed: std.ArrayList(Placed) = .empty,
discarded: std.array_hash_map.Auto(Elf.Ref, void) = .empty,
/// The section headers made for input that no pattern selects.
unmatched_start: u32 = 0,
unmatched_end: u32 = 0,

steps: std.ArrayList(Step) = .empty,
logicals: std.ArrayList(Logical) = .empty,
segments: std.ArrayList(Segment) = .empty,
snapshot: std.ArrayList(u64) = .empty,
data: std.ArrayList(Data) = .empty,
saved: std.ArrayList(Saved) = .empty,

// The state of a pass.
final: bool = false,
location: u64 = 0,
/// Load address minus address.
load_delta: u64 = 0,
/// The section header that symbols at the location counter belong to.
section: u32 = 1,
number_of_special_phdrs: u64 = 0,

const ScriptSymbol = struct {
    /// Only if something refers to it and no input file defines it.
    provide: bool,
    /// Does not move with the image.
    absolute: bool,
    index: Symbol.Index = undefined,
    value: u64 = 0,
    section: u32 = 0,
    /// Something was assigned in this pass or an earlier one.
    assigned: bool = false,
};

const Reference = struct {
    /// Only `DEFINED` asks for it.
    weak: bool,
    index: Symbol.Index = undefined,
};

/// An allocated input section and where the script puts it, in the order of the command line.
const Placed = struct {
    ref: Elf.Ref,
    match: ?Script.Match,
    keep: bool,
};

const Step = union(enum) {
    /// Index in `logicals`.
    logical: u32,
    assignment: Script.Assignment,
    assertion: Script.Assertion,
};

const Item = union(enum) {
    /// The following atoms and data belong to this section header.
    run: u32,
    atom: Elf.Ref,
    /// A section header whose contents are laid out elsewhere.
    chunk: u32,
    statement: *const Script.Statement,
};

const Logical = struct {
    name: []const u8,
    source: ?*const Script.OutputSection,
    items: []Item = &.{},
    write: bool = false,
    execute: bool = false,
    zerofill: bool = false,
    /// `.tbss`: the image does not hold it, so it takes no address space.
    thread_zerofill: bool = false,
    /// Only moves the location counter.
    reserve: bool = false,
    alignment: u64 = 1,

    address: u64 = 0,
    end: u64 = 0,
    load_delta: u64 = 0,

    fn kind(logical: Logical) u8 {
        if (logical.execute) return 1;
        if (!logical.write) return 0;
        return if (logical.zerofill) 3 else 2;
    }

    fn takesSpace(logical: Logical) bool {
        return logical.end > logical.address and !logical.thread_zerofill;
    }
};

const Segment = struct {
    flags: elf.PF,
    address: u64,
    /// Behind the last byte that the file holds.
    content_end: u64,
    end: u64,
    load_delta: u64,
    ends_with_zerofill: bool,
    offset: u64 = 0,
};

/// `BYTE`, `SHORT`, `LONG`, `QUAD`.
const Data = struct { shndx: u32, address: u64, value: u64, size: u4 };

/// Contents that were written before the layout was known.
const Saved = struct { shndx: u32, bytes: []const u8 };

const ScriptLayout = @This();

pub fn deinit(l: *ScriptLayout, gpa: Allocator) void {
    l.arena.deinit();
    gpa.destroy(l);
}

pub fn load(elf_file: *Elf) !void {
    const path = elf_file.opts.linker_script orelse return;
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    if (elf_file.script != null)
        return diags.failParse(path, "a linker script cannot be applied to an existing file, link again from the start", .{});

    const l = try gpa.create(ScriptLayout);
    l.* = .{ .arena = .init(gpa), .path = path, .script = .{} };
    elf_file.script = l;
    const arena = l.arena.allocator();

    const source = path.root_dir.handle.readFileAlloc(comp.io, path.sub_path, arena, .limited(64 * 1024 * 1024)) catch |err|
        return diags.failParse(path, "cannot read the linker script: {t}", .{err});
    var failure: Script.Failure = .{};
    l.script = Script.parse(arena, source, &failure) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidScript => return diags.failParse(path, "line {d}: {s}{s}{s}", .{
            failure.line, failure.message, if (failure.subject.len != 0) ": " else "", failure.subject,
        }),
    };

    if (l.script.entry) |name| if (!elf_file.opts.explicit_entry) {
        elf_file.entry_name = name;
        elf_file.opts.explicit_entry = true;
    };
    // A script decides about pages itself, so there is no region that could be protected afterwards.
    if (l.script.has_sections) elf_file.opts.relro = false;

    for (l.script.commands) |command| switch (command) {
        .assignment => |a| try l.addAssignment(a),
        .assertion => {},
        .section => |section| for (section.statements) |statement| switch (statement) {
            .assignment => |a| try l.addAssignment(a),
            else => {},
        },
    };
    for (l.script.commands) |command| switch (command) {
        .assignment => |a| try l.addReferences(a.value, a.line),
        .assertion => |a| try l.addReferences(a.condition, a.line),
        .section => |section| {
            for ([_]?*const Expr{ section.address, section.alignment, section.load_address }) |expr| {
                if (expr) |x| try l.addReferences(x, section.line);
            }
            for (section.statements) |statement| switch (statement) {
                .assignment => |a| try l.addReferences(a.value, a.line),
                .assertion => |a| try l.addReferences(a.condition, a.line),
                .data => |d| try l.addReferences(d.value, d.line),
                .input => {},
            };
        },
    };
    if (!l.script.has_sections) for (l.script.commands) |command| {
        const expr: *const Expr, const line: usize, const moves: bool = switch (command) {
            .assignment => |a| .{ a.value, a.line, a.isDot() },
            .assertion => |a| .{ a.condition, a.line, false },
            .section => unreachable,
        };
        if (moves or usesLocation(expr))
            return diags.failParse(path, "line {d}: the location counter only exists inside of SECTIONS", .{line});
    };
}

fn addAssignment(l: *ScriptLayout, a: Script.Assignment) !void {
    if (a.isDot()) return;
    const gop = try l.symbols.getOrPut(l.arena.allocator(), a.name);
    const absolute = !l.isRelative(a.value);
    if (gop.found_existing) {
        gop.value_ptr.provide = gop.value_ptr.provide and a.provide;
        gop.value_ptr.absolute = gop.value_ptr.absolute and absolute;
    } else {
        gop.value_ptr.* = .{ .provide = a.provide, .absolute = absolute };
    }
}

fn addReferences(l: *ScriptLayout, expr: *const Expr, line: usize) !void {
    const name: []const u8, const weak: bool = switch (expr.*) {
        .symbol => |name| .{ name, false },
        .defined => |name| .{ name, true },
        else => {
            for (operands(expr)) |operand| if (operand) |x| try l.addReferences(x, line);
            return;
        },
    };
    if (l.symbols.contains(name)) return;
    const gop = try l.references.getOrPut(l.arena.allocator(), name);
    if (gop.found_existing) {
        gop.value_ptr.weak = gop.value_ptr.weak and weak;
    } else {
        gop.value_ptr.* = .{ .weak = weak };
    }
}

fn operands(expr: *const Expr) [3]?*const Expr {
    return switch (expr.*) {
        .number, .dot, .symbol, .defined, .section, .sizeof_headers, .max_page_size, .common_page_size => .{ null, null, null },
        .not, .complement, .negate => |x| .{ x, null, null },
        .binary => |b| .{ b.lhs, b.rhs, null },
        .conditional => |c| .{ c.condition, c.then, c.@"else" },
        .@"align" => |a| .{ a.value, a.alignment, null },
        .max, .min => |pair| .{ pair[0], pair[1], null },
    };
}

fn usesLocation(expr: *const Expr) bool {
    switch (expr.*) {
        .dot, .section => return true,
        .@"align" => |a| if (a.value == null) return true,
        else => {},
    }
    for (operands(expr)) |operand| if (operand) |x| if (usesLocation(x)) return true;
    return false;
}

/// Whether the value is an address of the image, which moves when the image does.
fn isRelative(l: *const ScriptLayout, expr: *const Expr) bool {
    return switch (expr.*) {
        .dot => true,
        .symbol => |name| if (l.symbols.get(name)) |sym| !sym.absolute else true,
        .section => |s| s.property == .address or s.property == .load_address,
        .number, .defined, .sizeof_headers, .max_page_size, .common_page_size => false,
        .not, .complement, .negate => false,
        .binary => |b| switch (b.op) {
            .@"or", .@"and", .equal, .not_equal, .less, .greater, .less_equal, .greater_equal => false,
            // The distance between two addresses does not move.
            .subtract => l.isRelative(b.lhs) and !l.isRelative(b.rhs),
            else => l.isRelative(b.lhs) or l.isRelative(b.rhs),
        },
        .conditional => |c| l.isRelative(c.then) or l.isRelative(c.@"else"),
        .@"align" => |a| if (a.value) |x| l.isRelative(x) else true,
        .max, .min => |pair| l.isRelative(pair[0]) or l.isRelative(pair[1]),
    };
}

fn fail(l: *const ScriptLayout, elf_file: *Elf, line: usize, comptime format: []const u8, args: anytype) error{AlreadyReported} {
    @branchHint(.cold);
    return elf_file.base.comp.link_diags.failParse(l.path, "line {d}: " ++ format, .{line} ++ args);
}

/// Whether a section that the linker would make is not wanted.
pub fn discards(l: *const ScriptLayout, name: []const u8) bool {
    const match = l.script.findInput(null, name) orelse return false;
    return l.script.commands[match.command].section.isDiscard();
}

pub fn keepsSection(l: *const ScriptLayout, name: []const u8) bool {
    const match = l.script.findInput(null, name) orelse return false;
    return l.script.commands[match.command].section.statements[match.statement].input.keep;
}

/// Finds the place of every input section. Runs before the garbage collection.
pub fn assign(l: *ScriptLayout, elf_file: *Elf) !void {
    const arena = l.arena.allocator();
    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        for (object.atoms_indexes.items) |atom_index| {
            const atom_ptr = object.atom(atom_index) orelse continue;
            if (!atom_ptr.alive) continue;
            const shdr = atom_ptr.inputShdr(elf_file);
            if (!shdr.flags.shf.ALLOC) {
                const match = l.script.findInput(object.path.sub_path, object.getString(shdr.name)) orelse continue;
                if (l.script.commands[match.command].section.isDiscard()) atom_ptr.alive = false;
                continue;
            }
            const input_name = object.getString(shdr.name);
            const name = if (mem.eql(u8, input_name, ".common") or mem.eql(u8, input_name, ".tls_common"))
                "COMMON"
            else
                input_name;
            const match = l.script.findInput(object.path.sub_path, name) orelse {
                try l.placed.append(arena, .{ .ref = atom_ptr.ref(), .match = null, .keep = false });
                continue;
            };
            const section = &l.script.commands[match.command].section;
            if (section.isDiscard()) {
                atom_ptr.alive = false;
                atom_ptr.markFdesDead(object);
                try l.discarded.put(arena, atom_ptr.ref(), {});
                continue;
            }
            try l.placed.append(arena, .{
                .ref = atom_ptr.ref(),
                .match = match,
                .keep = section.statements[match.statement].input.keep,
            });
        }
    }
}

/// Runs after the garbage collection: what is left must not refer to what the script throws away.
pub fn checkDiscarded(l: *ScriptLayout, elf_file: *Elf) !void {
    const arena = l.arena.allocator();
    const discards_merged = try arena.alloc(bool, elf_file.merge_sections.items.len);
    var any = l.discarded.count() != 0;
    for (elf_file.merge_sections.items, discards_merged) |*msec, *is_discarded| {
        is_discarded.* = l.discards(msec.name(elf_file));
        if (!is_discarded.*) continue;
        any = true;
        for (msec.subsections.items) |*msub| msub.alive = false;
    }
    if (!any) return;

    if (elf_file.zigObjectPtr()) |zo| try l.checkDiscardedInFile(elf_file, zo.asFile(), discards_merged);
    for (elf_file.objects.items) |index| {
        try l.checkDiscardedInFile(elf_file, elf_file.file(index).?, discards_merged);
    }
}

fn checkDiscardedInFile(l: *ScriptLayout, elf_file: *Elf, file: File, discards_merged: []const bool) !void {
    for (file.atoms()) |atom_index| {
        const atom_ptr = file.atom(atom_index) orelse continue;
        if (!atom_ptr.alive or !atom_ptr.inputShdr(elf_file).flags.shf.ALLOC) continue;
        for (atom_ptr.relocs(elf_file)) |rel| {
            const sym = elf_file.symbol(file.resolveSymbol(rel.info.sym, elf_file)) orelse continue;
            const is_discarded = if (sym.mergeSubsection(elf_file)) |msub|
                discards_merged[msub.merge_section_index]
            else if (sym.atom(elf_file)) |target|
                l.discarded.contains(target.ref())
            else
                false;
            if (is_discarded) return elf_file.failFile(file.index(), "{s} refers to {s}, which /DISCARD/ of the linker script removes", .{
                atom_ptr.name(elf_file), sym.name(elf_file),
            });
        }
    }
}

/// Makes the section headers of input that the script does not place. `plan` makes the others, when it
/// is known what goes between them.
pub fn initOutputSections(l: *ScriptLayout, elf_file: *Elf) !void {
    l.unmatched_start = @intCast(elf_file.sections.items(.shdr).len);
    for (l.placed.items) |p| {
        if (p.match != null) continue;
        const atom_ptr = elf_file.atom(p.ref).?;
        if (!atom_ptr.alive) continue;
        try elf_file.file(p.ref.file).?.object.addToOutputSection(atom_ptr, elf_file);
    }
    l.unmatched_end = @intCast(elf_file.sections.items(.shdr).len);
    for (elf_file.objects.items) |index| {
        const object = elf_file.file(index).?.object;
        for (object.atoms_indexes.items) |atom_index| {
            const atom_ptr = object.atom(atom_index) orelse continue;
            if (!atom_ptr.alive or atom_ptr.inputShdr(elf_file).flags.shf.ALLOC) continue;
            try object.addToOutputSection(atom_ptr, elf_file);
        }
    }
}

const Entry = struct {
    what: union(enum) { atom: Elf.Ref, chunk: u32 },
    statement: u32,
    /// Patterns that are not sorted take the input in its order, whichever of them matches.
    group: u32,
    sort: Script.Sort,
    name: []const u8,
    alignment: u64,
    sequence: u64,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        if (a.statement != b.statement) return a.statement < b.statement;
        if (a.group != b.group) return a.group < b.group;
        switch (a.sort) {
            .none => {},
            .name => switch (mem.order(u8, a.name, b.name)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            },
            .alignment => if (a.alignment != b.alignment) return a.alignment > b.alignment,
            .init_priority => {
                const lhs = initPriority(a.name);
                const rhs = initPriority(b.name);
                if (lhs != rhs) return lhs < rhs;
            },
        }
        return a.sequence < b.sequence;
    }
};

/// Lower runs earlier. `.ctors` and `.dtors` are read backwards.
fn initPriority(name: []const u8) u32 {
    const dot = mem.findScalarLast(u8, name, '.') orelse return 65536;
    const number = std.fmt.parseUnsigned(u16, name[dot + 1 ..], 10) catch return 65536;
    if (mem.startsWith(u8, name, ".ctors") or mem.startsWith(u8, name, ".dtors")) return 65535 - @as(u32, number);
    return number;
}

fn entryFor(
    l: *const ScriptLayout,
    elf_file: *Elf,
    match: Script.Match,
    what: @FieldType(Entry, "what"),
    name: []const u8,
    alignment: u64,
    sequence: u64,
) Entry {
    const patterns = l.script.commands[match.command].section.statements[match.statement].input.patterns;
    var sort = patterns[match.pattern].sort;
    var group = match.pattern;
    if (sort == .none) {
        if (elf_file.opts.sort_section) |default| {
            if (mem.findAny(u8, patterns[group].name, "*?[") != null) sort = switch (default) {
                .name => .name,
                .alignment => .alignment,
            };
        }
        if (elf_file.opts.sort_section == null) {
            while (group > 0 and patterns[group - 1].sort == .none) group -= 1;
        }
    }
    return .{
        .what = what,
        .statement = match.statement,
        .group = group,
        .sort = sort,
        .name = name,
        .alignment = alignment,
        .sequence = sequence,
    };
}

/// Decides the order of everything and makes the remaining section headers. Runs when all generated
/// sections exist, right before the section headers are sorted.
pub fn plan(l: *ScriptLayout, elf_file: *Elf) !void {
    const arena = l.arena.allocator();
    const commands = l.script.commands;

    const lists = try arena.alloc(std.ArrayList(Entry), commands.len);
    @memset(lists, .empty);
    for (l.placed.items, 0..) |p, sequence| {
        const match = p.match orelse continue;
        const atom_ptr = elf_file.atom(p.ref).?;
        if (!atom_ptr.alive) continue;
        const alignment = atom_ptr.alignment.toByteUnits() orelse 1;
        try lists[match.command].append(
            arena,
            l.entryFor(elf_file, match, .{ .atom = p.ref }, atom_ptr.name(elf_file), alignment, sequence),
        );
    }

    var unplaced: std.ArrayList(Logical) = .empty;
    for (1..elf_file.sections.items(.shdr).len) |i| {
        const shndx: u32 = @intCast(i);
        const shdr = elf_file.sections.items(.shdr)[shndx];
        if (!shdr.flags.shf.ALLOC) continue;
        const name = try arena.dupe(u8, elf_file.getShString(shdr.name));
        const is_unmatched = shndx >= l.unmatched_start and shndx < l.unmatched_end;
        if (!is_unmatched) if (l.script.findInput(null, name)) |match| {
            const section = &commands[match.command].section;
            if (!section.isDiscard()) {
                try lists[match.command].append(
                    arena,
                    l.entryFor(elf_file, match, .{ .chunk = shndx }, name, shdr.addralign, (@as(u64, 1) << 32) | shndx),
                );
                continue;
            }
            if (isGenerated(elf_file, shndx) or elf_file.sectionSize(shndx) != 0)
                return l.fail(elf_file, section.line, "{s} cannot be discarded: {s}", .{
                    name,
                    if (mem.startsWith(u8, name, ".eh_frame"))
                        "compile the root module without unwind tables instead"
                    else
                        "the linker or the compiler generates it because the program needs it",
                });
        };
        const items = try arena.alloc(Item, 1);
        items[0] = .{ .chunk = shndx };
        try unplaced.append(arena, .{
            .name = name,
            .source = null,
            .items = items,
            .write = shdr.flags.shf.WRITE,
            .execute = shdr.flags.shf.EXECINSTR,
            .zerofill = shdr.type == .NOBITS,
            .thread_zerofill = shdr.type == .NOBITS and shdr.flags.shf.TLS,
            .alignment = @max(1, shdr.addralign),
        });
    }

    for (commands, lists) |*command, *list| {
        const section = switch (command.*) {
            .section => |*s| s,
            else => continue,
        };
        if (section.isDiscard()) continue;
        mem.sort(Entry, list.items, {}, Entry.lessThan);
        // Sections without contents have the permissions of the one before.
        const previous: ?Logical = if (l.logicals.items.len != 0) l.logicals.items[l.logicals.items.len - 1] else null;
        try l.logicals.append(arena, try l.makeLogical(elf_file, section, list.items, previous));
    }

    // Unplaced sections of the same kind stay in the order of their kinds.
    const byKind = struct {
        fn lessThan(_: void, a: Logical, b: Logical) bool {
            return a.kind() < b.kind();
        }
    }.lessThan;
    mem.sort(Logical, unplaced.items, {}, byKind);
    const number_of_placed = l.logicals.items.len;
    const after = try arena.alloc(?usize, unplaced.items.len);
    for (unplaced.items, after) |logical, *position| {
        position.* = closestKind(l.logicals.items[0..number_of_placed], logical.kind());
        try l.logicals.append(arena, logical);
    }

    var next: usize = 0;
    for (commands) |command| switch (command) {
        .assignment => |a| try l.steps.append(arena, .{ .assignment = a }),
        .assertion => |a| try l.steps.append(arena, .{ .assertion = a }),
        .section => |section| {
            if (section.isDiscard()) continue;
            try l.steps.append(arena, .{ .logical = @intCast(next) });
            for (after, number_of_placed..) |position, i| {
                if (position == next) try l.steps.append(arena, .{ .logical = @intCast(i) });
            }
            next += 1;
        },
    };
    for (after, number_of_placed..) |position, i| {
        if (position == null) try l.steps.append(arena, .{ .logical = @intCast(i) });
    }

    // Sorting the section headers by rank makes the rank the index.
    const ranks = elf_file.sections.items(.script_rank);
    ranks[0] = 0;
    var rank: u32 = 1;
    for (l.steps.items) |step| switch (step) {
        .logical => |index| for (l.logicals.items[index].items) |*item| switch (item.*) {
            .run, .chunk => |*shndx| {
                ranks[shndx.*] = rank;
                shndx.* = rank;
                rank += 1;
            },
            else => {},
        },
        else => {},
    };
}

fn isGenerated(elf_file: *Elf, shndx: u32) bool {
    inline for (@typeInfo(@TypeOf(elf_file.section_indexes)).@"struct".field_names) |field_name| {
        if (@field(elf_file.section_indexes, field_name)) |index| if (index == shndx) return true;
    }
    return false;
}

/// The last output section whose kind differs least.
fn closestKind(logicals: []const Logical, kind: u8) ?usize {
    var best: ?usize = null;
    var best_distance: u8 = 255;
    for (logicals, 0..) |logical, i| {
        if (logical.items.len == 0) continue;
        const other = logical.kind();
        const distance = if (other > kind) other - kind else kind - other;
        if (distance > best_distance) continue;
        best = i;
        best_distance = distance;
    }
    return best;
}

fn makeLogical(
    l: *ScriptLayout,
    elf_file: *Elf,
    section: *const Script.OutputSection,
    entries: []const Entry,
    previous: ?Logical,
) !Logical {
    const arena = l.arena.allocator();
    const gpa = elf_file.base.comp.gpa;
    var result: Logical = .{ .name = section.name, .source = section };

    var has_data = false;
    var moves = false;
    for (section.statements) |statement| switch (statement) {
        .data => has_data = true,
        .assignment => |a| if (a.isDot()) {
            moves = true;
        },
        else => {},
    };

    var zerofill = !has_data;
    var thread_local = entries.len != 0 and !has_data;
    for (entries) |entry| {
        const shdr = switch (entry.what) {
            .atom => |ref| elf_file.atom(ref).?.inputShdr(elf_file),
            .chunk => |shndx| elf_file.sections.items(.shdr)[shndx],
        };
        if (shdr.flags.shf.WRITE) result.write = true;
        if (shdr.flags.shf.EXECINSTR) result.execute = true;
        if (!shdr.flags.shf.TLS) thread_local = false;
        if (shdr.type != .NOBITS) zerofill = false;
        result.alignment = @max(result.alignment, switch (entry.what) {
            .atom => |ref| elf_file.atom(ref).?.alignment.toByteUnits() orelse 1,
            .chunk => shdr.addralign,
        });
        if (section.no_load and entry.what == .chunk and shdr.type != .NOBITS)
            return l.fail(elf_file, section.line, "{s} is NOLOAD but contains {s}, which is generated and has contents", .{
                section.name, entry.name,
            });
    }
    if (section.no_load) zerofill = true;
    result.zerofill = zerofill;
    result.thread_zerofill = zerofill and thread_local and !moves;
    result.reserve = entries.len == 0 and !has_data and moves;
    if (entries.len == 0) if (previous) |p| {
        result.write = p.write;
        result.execute = p.execute;
    };
    if (result.reserve) {
        result.write = true;
        result.execute = false;
    }

    const flags: elf.SHF = .{ .ALLOC = true, .WRITE = result.write, .EXECINSTR = result.execute, .TLS = thread_local };
    const name = try arena.dupeSentinel(u8, section.name, 0);
    var items: std.ArrayList(Item) = .empty;
    var run: ?Run = null;
    if (result.reserve) run = try l.startRun(elf_file, &items, name, flags);

    var next: usize = 0;
    for (section.statements, 0..) |*statement, i| switch (statement.*) {
        .assignment, .assertion => try items.append(arena, .{ .statement = statement }),
        .data => {
            if (run == null) run = try l.startRun(elf_file, &items, name, flags);
            run.?.type = .PROGBITS;
            run.?.mixed = true;
            try items.append(arena, .{ .statement = statement });
        },
        .input => while (next < entries.len and entries[next].statement == i) : (next += 1) {
            switch (entries[next].what) {
                .chunk => |shndx| {
                    if (run) |*r| r.finish(elf_file, section.no_load);
                    run = null;
                    try items.append(arena, .{ .chunk = shndx });
                },
                .atom => |ref| {
                    if (run == null) run = try l.startRun(elf_file, &items, name, flags);
                    const atom_ptr = elf_file.atom(ref).?;
                    run.?.add(atom_ptr.inputShdr(elf_file).type, atom_ptr.alignment.toByteUnits() orelse 1);
                    const atom_list = &elf_file.sections.items(.atom_list_2)[run.?.shndx];
                    try atom_list.atoms.put(gpa, ref, {});
                    try items.append(arena, .{ .atom = ref });
                },
            }
        },
    };
    if (run) |*r| r.finish(elf_file, section.no_load);
    result.items = items.items;
    return result;
}

const Run = struct {
    shndx: u32,
    type: ?elf.SHT = null,
    mixed: bool = false,
    alignment: u64 = 1,

    fn add(run: *Run, @"type": elf.SHT, alignment: u64) void {
        run.alignment = @max(run.alignment, alignment);
        if (run.mixed) return;
        const old = run.type orelse {
            run.type = @"type";
            return;
        };
        if (old == @"type") return;
        run.type = .PROGBITS;
        run.mixed = true;
    }

    fn finish(run: *const Run, elf_file: *Elf, no_load: bool) void {
        const shdr = &elf_file.sections.items(.shdr)[run.shndx];
        shdr.type = if (no_load) .NOBITS else run.type orelse .NOBITS;
        shdr.addralign = run.alignment;
        if (shdr.type == .INIT_ARRAY or shdr.type == .FINI_ARRAY or shdr.type == .PREINIT_ARRAY)
            shdr.entsize = elf_file.ptrWidthBytes();
    }
};

fn startRun(l: *ScriptLayout, elf_file: *Elf, items: *std.ArrayList(Item), name: [:0]const u8, flags: elf.SHF) !Run {
    const shndx = try elf_file.addSection(.{
        .name = try elf_file.insertShString(name),
        .type = @intFromEnum(elf.SHT.PROGBITS),
        .flags = @as(elf.Word, @bitCast(flags)),
    });
    const atom_list = &elf_file.sections.items(.atom_list_2)[shndx];
    atom_list.output_section_index = shndx;
    // `place` decides about the addresses.
    atom_list.dirty = false;
    try items.append(l.arena.allocator(), .{ .run = shndx });
    return .{ .shndx = shndx };
}

fn pageSize(elf_file: *const Elf) u64 {
    return @max(1, elf_file.page_size);
}

fn headersSize(l: *const ScriptLayout, elf_file: *const Elf) u64 {
    const ehdr: u64, const phdr: u64 = switch (elf_file.ptr_width) {
        .p32 => .{ @sizeOf(elf.Elf32.Ehdr), @sizeOf(elf.Elf32.Phdr) },
        .p64 => .{ @sizeOf(elf.Elf64.Ehdr), @sizeOf(elf.Elf64.Phdr) },
    };
    // One more for `PT_PHDR`.
    return ehdr + phdr * (l.number_of_special_phdrs + l.segments.items.len + 1);
}

/// Addresses, file offsets and program headers of everything that is loaded.
pub fn allocate(l: *ScriptLayout, elf_file: *Elf) !void {
    const comp = elf_file.base.comp;

    try l.saveContents(elf_file);
    elf_file.phdrs.clearRetainingCapacity();
    elf_file.phdr_indexes = .{};
    for (elf_file.sections.items(.phndx)) |*phndx| phndx.* = .none;
    try elf_file.initSpecialPhdrs();
    l.number_of_special_phdrs = elf_file.phdrs.items.len;

    // Expressions can refer to what comes later, so repeat until nothing changes.
    const max_passes = 16;
    for (0..max_passes) |_| {
        if (!try l.pass(elf_file)) break;
    } else return comp.link_diags.failParse(l.path, "the addresses do not settle: they depend on each other", .{});
    l.final = true;
    _ = try l.pass(elf_file);
    try l.checkOverlaps(elf_file);

    // The headers are loaded as well if there is room for them below the first section.
    const page_size = pageSize(elf_file);
    const headers_size = l.headersSize(elf_file);
    var has_headers = false;
    if (l.segments.items.len != 0) {
        const first = &l.segments.items[0];
        const lowest = for (l.segments.items) |segment| {
            if (segment.address < first.address) break false;
        } else true;
        const page_start = mem.alignBackward(u64, first.address, page_size);
        if (lowest and first.address - page_start >= headers_size and first.content_end > first.address) {
            first.address = page_start;
            has_headers = true;
        }
        elf_file.image_base = first.address;
    }

    var offset: u64 = if (has_headers) 0 else headers_size;
    for (l.segments.items) |*segment| {
        offset += (segment.address -% offset) & (page_size - 1);
        segment.offset = offset;
        const index = try elf_file.addPhdr(.{
            .type = .LOAD,
            .flags = segment.flags,
            .@"align" = page_size,
            .offset = offset,
            .addr = segment.address,
            .filesz = segment.content_end - segment.address,
            .memsz = segment.end - segment.address,
        });
        elf_file.phdrs.items[index.int()].paddr = segment.address +% segment.load_delta;
        offset += segment.content_end - segment.address;
    }
    if (has_headers) {
        const ehdr_size: u64 = switch (elf_file.ptr_width) {
            .p32 => @sizeOf(elf.Elf32.Ehdr),
            .p64 => @sizeOf(elf.Elf64.Ehdr),
        };
        elf_file.phdr_indexes.table = (try elf_file.addPhdr(.{
            .type = .PHDR,
            .flags = .{ .R = true },
            .@"align" = elf_file.ptrWidthBytes(),
            .offset = ehdr_size,
            .addr = elf_file.image_base + ehdr_size,
            .filesz = headers_size - ehdr_size,
            .memsz = headers_size - ehdr_size,
        })).toOptional();
    }

    var segment_index: usize = 0;
    const shdrs = elf_file.sections.items(.shdr);
    for (l.steps.items) |step| {
        const logical = switch (step) {
            .logical => |index| &l.logicals.items[index],
            else => continue,
        };
        // Segments were made in this order.
        while (segment_index + 1 < l.segments.items.len and logical.takesSpace() and
            !contains(l.segments.items[segment_index], logical.*)) segment_index += 1;
        for (logical.items) |item| {
            const shndx = switch (item) {
                .run, .chunk => |shndx| shndx,
                else => continue,
            };
            const shdr = &shdrs[shndx];
            if (elf_file.sections.items(.atom_list_2)[shndx].atoms.count() != 0 and item == .run)
                elf_file.sections.items(.atom_list_2)[shndx].size = shdr.size;
            shdr.offset = 0;
            if (shdr.type == .NOBITS) continue;
            const segment = if (l.segments.items.len != 0) l.segments.items[segment_index] else continue;
            // Only empty sections can be outside.
            const distance = if (shdr.addr >= segment.address and shdr.addr <= segment.content_end)
                shdr.addr - segment.address
            else
                0;
            shdr.offset = segment.offset + distance;
        }
    }
}

fn contains(segment: Segment, logical: Logical) bool {
    return logical.address >= segment.address and logical.end <= segment.end and
        logical.load_delta == segment.load_delta;
}

/// Takes everything that was written so far out of the file: the script decides where it goes.
fn saveContents(l: *ScriptLayout, elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const arena = l.arena.allocator();
    for (elf_file.sections.items(.shdr), 0..) |*shdr, i| {
        const shndx: u32 = @intCast(i);
        const size = elf_file.sectionSize(shndx);
        if (shdr.offset != 0 and shdr.type != .NOBITS and size != 0) {
            const bytes = try arena.alloc(u8, math.cast(usize, size) orelse return error.Overflow);
            @memset(bytes, 0);
            // The file can be shorter: only self-hosted code was written before.
            _ = try elf_file.base.file.?.readPositionalAll(comp.io, bytes, shdr.offset);
            try l.saved.append(arena, .{ .shndx = shndx, .bytes = bytes });
        }
        shdr.offset = 0;
    }
    elf_file.shdr_table_offset = null;
    try elf_file.setLength(0);
}

/// Runs when all file offsets are known.
pub fn restoreContents(l: *ScriptLayout, elf_file: *Elf) !void {
    for (l.saved.items) |saved| {
        try elf_file.pwriteAll(saved.bytes, elf_file.sections.items(.shdr)[saved.shndx].offset);
    }
    l.saved.clearAndFree(l.arena.allocator());
}

/// Runs after the contents of the sections were written.
pub fn writeData(l: *ScriptLayout, elf_file: *Elf) !void {
    const endian = elf_file.getTarget().cpu.arch.endian();
    for (l.data.items) |d| {
        const shdr = elf_file.sections.items(.shdr)[d.shndx];
        if (shdr.type == .NOBITS) continue;
        var bytes: [8]u8 = undefined;
        mem.writeInt(u64, &bytes, d.value, endian);
        const used = switch (endian) {
            .little => bytes[0..d.size],
            .big => bytes[8 - @as(usize, d.size) ..],
        };
        try elf_file.pwriteAll(used, shdr.offset + (d.address - shdr.addr));
    }
}

/// Returns whether anything is different from the pass before.
fn pass(l: *ScriptLayout, elf_file: *Elf) !bool {
    const arena = l.arena.allocator();
    l.location = elf_file.opts.script_base;
    l.load_delta = 0;
    l.section = 1;
    l.data.clearRetainingCapacity();
    for (l.steps.items) |step| switch (step) {
        .assignment => |a| try l.assignSymbol(elf_file, a, false),
        .assertion => |a| try l.checkAssertion(elf_file, a),
        .logical => |index| try l.place(elf_file, &l.logicals.items[index]),
    };
    try l.makeSegments(elf_file);

    const size = l.symbols.count() + 3 * l.logicals.items.len + 1;
    var changed = l.snapshot.items.len != size;
    try l.snapshot.resize(arena, size);
    var i: usize = 0;
    for (l.symbols.values()) |sym| l.record(&i, &changed, sym.value);
    for (l.logicals.items) |logical| {
        l.record(&i, &changed, logical.address);
        l.record(&i, &changed, logical.end);
        l.record(&i, &changed, logical.load_delta);
    }
    l.record(&i, &changed, l.segments.items.len);
    return changed;
}

fn record(l: *ScriptLayout, i: *usize, changed: *bool, value: u64) void {
    if (l.snapshot.items[i.*] != value) changed.* = true;
    l.snapshot.items[i.*] = value;
    i.* += 1;
}

const Context = struct {
    layout: *ScriptLayout,
    elf_file: *Elf,
    line: usize,

    pub fn dot(c: Context) u64 {
        return c.layout.location;
    }

    pub fn symbol(c: Context, name: []const u8) Script.EvalError!u64 {
        const l = c.layout;
        const index = if (l.symbols.get(name)) |sym| index: {
            if (!sym.provide or !isInput(c.elf_file, sym.index)) {
                if (sym.assigned) return sym.value;
                return c.failSymbol("the symbol {s} is used before it is assigned", name);
            }
            break :index sym.index;
        } else l.references.get(name).?.index;
        const obj = c.elf_file.linkerDefinedPtr().?;
        const sym = c.elf_file.symbol(obj.resolveSymbol(index, c.elf_file)) orelse
            return c.failSymbol("undefined symbol {s}", name);
        switch (sym.file(c.elf_file).?) {
            .shared_object => return c.failSymbol("the address of {s} in a shared library is not known", name),
            .linker_defined => if (l.script.has_sections)
                return c.failSymbol("{s} only gets its value when the layout is complete", name),
            else => {},
        }
        return @bitCast(sym.address(.{ .plt = false }, c.elf_file));
    }

    fn failSymbol(c: Context, comptime format: []const u8, name: []const u8) Script.EvalError {
        if (c.layout.final) switch (c.layout.fail(c.elf_file, c.line, format, .{name})) {
            error.AlreadyReported => {},
        };
        return error.InvalidScript;
    }

    pub fn isDefined(c: Context, name: []const u8) bool {
        if (c.layout.symbols.get(name)) |sym| {
            if (!sym.provide) return true;
            return isInput(c.elf_file, sym.index) or sym.assigned;
        }
        const reference = c.layout.references.get(name) orelse return false;
        const obj = c.elf_file.linkerDefinedPtr().?;
        return c.elf_file.symbol(obj.resolveSymbol(reference.index, c.elf_file)) != null;
    }

    pub fn section(c: Context, name: []const u8, property: Expr.SectionProperty) Script.EvalError!u64 {
        // The script itself comes first in `logicals`.
        const logical = for (c.layout.logicals.items) |*logical| {
            if (mem.eql(u8, logical.name, name)) break logical;
        } else {
            if (property == .size or property == .alignment) return 0;
            return c.failSymbol("there is no output section {s}", name);
        };
        return switch (property) {
            .address => logical.address,
            .load_address => logical.address +% logical.load_delta,
            .size => logical.end - logical.address,
            .alignment => logical.alignment,
        };
    }

    pub fn headersSize(c: Context) u64 {
        return c.layout.headersSize(c.elf_file);
    }

    pub fn maxPageSize(c: Context) u64 {
        return pageSize(c.elf_file);
    }

    pub fn commonPageSize(c: Context) u64 {
        return c.elf_file.opts.common_page_size;
    }

    pub fn fail(c: Context, message: []const u8) error{InvalidScript} {
        if (c.layout.final) switch (c.layout.fail(c.elf_file, c.line, "{s}", .{message})) {
            error.AlreadyReported => {},
        };
        return error.InvalidScript;
    }
};

/// Whether an input file defines the symbol with this index in `LinkerDefined`.
fn isInput(elf_file: *Elf, index: Symbol.Index) bool {
    const obj = elf_file.linkerDefinedPtr().?;
    const sym = elf_file.symbol(obj.resolveSymbol(index, elf_file)) orelse return false;
    return sym.file(elf_file).?.index() != obj.index;
}

/// Before the last pass, what cannot be computed yet is zero.
fn evaluate(l: *ScriptLayout, elf_file: *Elf, expr: *const Expr, line: usize) !u64 {
    const context: Context = .{ .layout = l, .elf_file = elf_file, .line = line };
    return Script.eval(expr, context) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidScript => return if (l.final) error.AlreadyReported else 0,
    };
}

fn assignSymbol(l: *ScriptLayout, elf_file: *Elf, a: Script.Assignment, in_section: bool) !void {
    const value = try l.evaluate(elf_file, a.value, a.line);
    if (a.isDot()) {
        if (in_section and value < l.location) {
            if (!l.final) return;
            return l.fail(elf_file, a.line, "the location counter cannot move backwards inside of an output section, from 0x{x} to 0x{x}", .{
                l.location, value,
            });
        }
        l.location = value;
        return;
    }
    const sym = l.symbols.getPtr(a.name).?;
    sym.value = value;
    sym.section = l.section;
    sym.assigned = true;
}

fn checkAssertion(l: *ScriptLayout, elf_file: *Elf, a: Script.Assertion) !void {
    if (!l.final) return;
    if (try l.evaluate(elf_file, a.condition, a.line) != 0) return;
    return l.fail(elf_file, a.line, "assertion failed: {s}", .{a.message});
}

fn place(l: *ScriptLayout, elf_file: *Elf, logical: *Logical) !void {
    const start = l.location;
    if (logical.items.len == 0) {
        logical.address = start;
        logical.end = start;
        logical.load_delta = l.load_delta;
        return;
    }
    const line = if (logical.source) |section| section.line else 0;
    if (logical.source) |section| {
        if (section.address) |expr| l.location = try l.evaluate(elf_file, expr, line);
        if (section.alignment) |expr| {
            const alignment = try l.evaluate(elf_file, expr, line);
            if (alignment != 0 and math.isPowerOfTwo(alignment)) {
                logical.alignment = @max(logical.alignment, alignment);
            } else if (l.final) {
                return l.fail(elf_file, line, "the alignment 0x{x} of {s} is not a power of two", .{ alignment, logical.name });
            }
        }
    }
    l.location = mem.alignForward(u64, l.location, logical.alignment);
    logical.address = l.location;
    if (logical.source) |section| if (section.load_address) |expr| {
        l.load_delta = (try l.evaluate(elf_file, expr, line)) -% logical.address;
    };
    logical.load_delta = l.load_delta;

    var run: ?u32 = null;
    var run_start: ?u64 = null;
    for (logical.items) |item| switch (item) {
        .run => |shndx| {
            run = shndx;
            run_start = if (logical.reserve) l.location else null;
            l.section = shndx;
            elf_file.sections.items(.shdr)[shndx].addr = l.location;
        },
        .atom => |ref| {
            const atom_ptr = elf_file.atom(ref).?;
            const address = atom_ptr.alignment.forward(l.location);
            if (run_start == null) run_start = address;
            atom_ptr.value = @intCast(address - run_start.?);
            l.location = address + atom_ptr.size;
        },
        .chunk => |shndx| {
            l.finishRun(elf_file, run, run_start);
            run = null;
            run_start = null;
            l.section = shndx;
            const shdr = &elf_file.sections.items(.shdr)[shndx];
            shdr.addr = mem.alignForward(u64, l.location, @max(1, shdr.addralign));
            l.location = shdr.addr + shdr.size;
        },
        .statement => |statement| switch (statement.*) {
            .assignment => |a| try l.assignSymbol(elf_file, a, true),
            .assertion => |a| try l.checkAssertion(elf_file, a),
            .data => |d| {
                if (run_start == null) run_start = l.location;
                try l.data.append(l.arena.allocator(), .{
                    .shndx = run.?,
                    .address = l.location,
                    .value = try l.evaluate(elf_file, d.value, d.line),
                    .size = d.size,
                });
                l.location += d.size;
            },
            .input => unreachable,
        },
    };
    l.finishRun(elf_file, run, run_start);
    logical.end = l.location;
    if (logical.thread_zerofill) l.location = start;
}

fn finishRun(l: *ScriptLayout, elf_file: *Elf, run: ?u32, run_start: ?u64) void {
    const shdr = &elf_file.sections.items(.shdr)[run orelse return];
    const start = run_start orelse return;
    shdr.addr = start;
    shdr.size = l.location - start;
    // Only the first run has the alignment of the whole output section.
    if (l.final and start != 0) shdr.addralign = @min(shdr.addralign, @as(u64, 1) << @intCast(@ctz(start)));
}

fn makeSegments(l: *ScriptLayout, elf_file: *Elf) !void {
    const arena = l.arena.allocator();
    const page_size = pageSize(elf_file);
    const shdrs = elf_file.sections.items(.shdr);
    l.segments.clearRetainingCapacity();
    for (l.steps.items) |step| {
        const logical = switch (step) {
            .logical => |index| &l.logicals.items[index],
            else => continue,
        };
        if (!logical.takesSpace()) continue;

        var content_end = logical.address;
        for (logical.items) |item| switch (item) {
            .run, .chunk => |shndx| {
                const shdr = shdrs[shndx];
                if (shdr.type != .NOBITS and shdr.size != 0) content_end = @max(content_end, shdr.addr + shdr.size);
            },
            else => {},
        };
        const has_contents = content_end > logical.address;
        const flags: elf.PF = .{ .R = true, .W = logical.write, .X = logical.execute };

        if (l.segments.items.len != 0) {
            const last = &l.segments.items[l.segments.items.len - 1];
            if (@as(elf.Word, @bitCast(last.flags)) == @as(elf.Word, @bitCast(flags)) and
                last.load_delta == logical.load_delta and
                logical.address >= last.end and logical.address - last.end < page_size and
                !(has_contents and last.ends_with_zerofill))
            {
                last.end = logical.end;
                if (has_contents) last.content_end = content_end;
                last.ends_with_zerofill = !has_contents;
                continue;
            }
        }
        try l.segments.append(arena, .{
            .flags = flags,
            .address = logical.address,
            .content_end = content_end,
            .end = logical.end,
            .load_delta = logical.load_delta,
            .ends_with_zerofill = !has_contents,
        });
    }
}

fn checkOverlaps(l: *ScriptLayout, elf_file: *Elf) !void {
    const arena = l.arena.allocator();
    const Range = struct {
        start: u64,
        end: u64,
        name: []const u8,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.start < b.start;
        }
    };
    const diags = &elf_file.base.comp.link_diags;
    const limit: u64 = if (elf_file.ptr_width == .p32) 1 << 32 else math.maxInt(u64);
    for ([_]bool{ false, true }) |loaded| {
        var ranges: std.ArrayList(Range) = .empty;
        for (l.logicals.items) |logical| {
            if (!logical.takesSpace()) continue;
            if (loaded and logical.zerofill) continue;
            if (logical.end > limit)
                return diags.failParse(l.path, "{s} ends at 0x{x}, beyond the address space", .{ logical.name, logical.end });
            const delta = if (loaded) logical.load_delta else 0;
            try ranges.append(arena, .{
                .start = logical.address +% delta,
                .end = logical.end +% delta,
                .name = logical.name,
            });
        }
        mem.sort(Range, ranges.items, {}, Range.lessThan);
        for (ranges.items, 0..) |range, i| {
            if (i == 0) continue;
            const before = ranges.items[i - 1];
            if (range.start >= before.end) continue;
            return diags.failParse(l.path, "{s} at 0x{x} overlaps {s}, which ends at 0x{x}{s}", .{
                range.name, range.start, before.name, before.end, if (loaded) " (load addresses)" else "",
            });
        }
    }
}

/// The values of the script's symbols. Runs after `LinkerDefined.allocateSymbols`, which knows the
/// usual meaning of some of the names.
pub fn applySymbols(l: *ScriptLayout, elf_file: *Elf) !void {
    if (!l.script.has_sections) {
        l.final = true;
        for (l.script.commands) |command| switch (command) {
            .assignment => |a| try l.assignSymbol(elf_file, a, false),
            .assertion => |a| try l.checkAssertion(elf_file, a),
            .section => unreachable,
        };
    }
    const obj = elf_file.linkerDefinedPtr().?;
    for (l.symbols.values()) |entry| {
        const ref = obj.resolveSymbol(entry.index, elf_file);
        if (ref.file != obj.index) continue;
        const sym = elf_file.symbol(ref).?;
        sym.value = @bitCast(entry.value);
        sym.output_section_index = if (entry.absolute) 0 else @max(1, entry.section);
    }
}

test closestKind {
    var item: [1]Item = .{.{ .chunk = 1 }};
    const logicals = [_]Logical{
        .{ .name = ".text", .source = null, .items = &item, .execute = true },
        .{ .name = ".empty", .source = null },
        .{ .name = ".data", .source = null, .items = &item, .write = true },
        .{ .name = ".bss", .source = null, .items = &item, .write = true, .zerofill = true },
    };
    try std.testing.expectEqual(@as(?usize, 0), closestKind(&logicals, 0));
    try std.testing.expectEqual(@as(?usize, 0), closestKind(&logicals, 1));
    try std.testing.expectEqual(@as(?usize, 2), closestKind(&logicals, 2));
    try std.testing.expectEqual(@as(?usize, 3), closestKind(&logicals, 3));
    try std.testing.expectEqual(@as(?usize, null), closestKind(&.{}, 0));
}

test initPriority {
    try std.testing.expectEqual(@as(u32, 101), initPriority(".init_array.101"));
    try std.testing.expectEqual(@as(u32, 101), initPriority(".init_array.00101"));
    try std.testing.expectEqual(@as(u32, 65536), initPriority(".init_array"));
    try std.testing.expectEqual(@as(u32, 101), initPriority(".ctors.65434"));
}

const std = @import("std");
const elf = std.elf;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const Path = std.Build.Cache.Path;

const Elf = @import("../Elf.sig");
const Expr = Script.Expr;
const File = @import("file.sig").File;
const Script = @import("Script.sig");
const Symbol = @import("Symbol.sig");
