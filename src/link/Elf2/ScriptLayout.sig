//! Applies a linker script with `SECTIONS`: which pieces of the program go where, addresses,
//! segments and symbols. It knows nothing about the linker: `Elf2.placeByScript` gives it the pieces
//! and moves them to the addresses that it finds.
//!
//! An output section of the script becomes one section. Pieces that no pattern selects go to the
//! output section with their usual name, or else into one behind the last section of their kind.

arena: Allocator,
script: *const Script,
options: Options,
pieces: []Piece,
/// Symbols that the script uses and that the program defines.
references: std.array_hash_map.String(Reference) = .empty,
/// Symbols that the script assigns, without those that only are a proposal (`PROVIDE`) for
/// something that the program has.
symbols: std.array_hash_map.String(Symbol) = .empty,

steps: std.ArrayList(Step) = .empty,
outputs: std.ArrayList(Output) = .empty,
segments: std.ArrayList(Segment) = .empty,
/// Those of the script, in its order.
regions: []Region = &.{},
gaps: std.ArrayList(Gap) = .empty,
data: std.ArrayList(Data) = .empty,
snapshot: std.ArrayList(u64) = .empty,
failure: Failure = .{},
/// The headers of the file are loaded with the first segment.
has_headers: bool = false,

// The state of a pass.
final: bool = false,
location: u64 = 0,
/// Load address minus address.
load_delta: u64 = 0,
region: ?u32 = null,
load_region: ?u32 = null,
/// What symbols at the location counter belong to.
output: ?u32 = null,

pub const Error = Script.EvalError;

pub const Options = struct {
    page_size: u64,
    common_page_size: u64,
    /// Where the location counter starts.
    base: u64 = 0,
    ehdr_size: u64,
    phdr_size: u64,
    /// Program headers next to those of segments and notes, without `PHDRS`.
    special_headers: u64 = 0,
    stack_size: u64 = 0,
    /// The highest address, plus one.
    limit: u64,
    sort_section: ?enum { name, alignment } = null,
};

pub const Piece = struct {
    name: []const u8,
    file: ?Script.InputFile,
    size: u64,
    alignment: u64,
    write: bool,
    execute: bool,
    /// Without contents in the file.
    zero: bool,
    type: elf.SHT = .PROGBITS,
    /// Thread-local variables. Those with `zero` take no addresses from others.
    tls: bool = false,
    /// Keeps its name if no pattern selects it.
    keeps_name: bool = false,
    /// The linker made it, and it comes directly behind that piece, wherever that is.
    after: ?u32 = null,

    // The result.
    address: u64 = 0,
    /// Null for discarded ones.
    output: ?u32 = null,
};

pub const Reference = struct {
    /// Null: `value` is the address.
    piece: ?u32,
    /// The distance to the start of the piece.
    value: u64,
};

pub const Symbol = struct {
    value: u64 = 0,
    output: ?u32 = null,
    assigned: bool = false,
    absolute: bool,
};

pub const Failure = struct {
    line: u32 = 0,
    message: []const u8 = "",
};

const Region = struct {
    origin: u64 = 0,
    length: u64 = 0,
    /// Behind the last output section in it.
    cursor: u64 = 0,
};

/// Bytes between the contents of a section, and what goes there.
pub const Gap = struct { output: u32, address: u64, size: u64, pattern: []const u8 };

/// `BYTE`, `SHORT`, `LONG`, `QUAD`.
pub const Data = struct { output: u32, address: u64, value: u64, size: u4 };

const Step = union(enum) {
    assignment: Script.Assignment,
    assertion: Script.Assertion,
    /// Index in `outputs`.
    output: u32,
};

const Item = union(enum) {
    /// Index in `pieces`.
    piece: u32,
    statement: *const Script.Statement,
};

pub const Output = struct {
    name: []const u8,
    source: ?*const Script.OutputSection,
    items: []const Item = &.{},
    /// It has pieces or data, or moves the location counter.
    used: bool = false,
    write: bool = false,
    execute: bool = false,
    zerofill: bool = false,
    tls: bool = false,
    type: elf.SHT = .PROGBITS,
    content_alignment: u64 = 1,
    region: ?u32 = null,
    load_region: ?u32 = null,
    /// Indexes of program headers of the script.
    headers: []const u32 = &.{},
    /// Index in `segments`.
    segment: ?u32 = null,

    alignment: u64 = 1,
    address: u64 = 0,
    end: u64 = 0,
    load_delta: u64 = 0,

    fn kind(output: *const Output) u8 {
        // Both parts of the thread-local variables stay together.
        if (output.tls) return 2;
        return kindOf(output.write, output.execute, output.zerofill);
    }

    /// It gets a program header of its own.
    pub fn isNote(output: *const Output) bool {
        return output.type == .NOTE and output.used;
    }

    pub fn takesSpace(output: *const Output) bool {
        return output.end > output.address;
    }

    /// The part of the thread-local variables that starts as zero. Each thread has its own, so the
    /// image has none, and what follows has the same addresses.
    pub fn isTlsZero(output: *const Output) bool {
        return output.tls and output.zerofill;
    }

    /// It is part of a segment that is loaded.
    pub fn isLoaded(output: *const Output) bool {
        return output.takesSpace() and !output.isTlsZero();
    }

    fn contentEnd(output: *const Output) u64 {
        return if (output.zerofill) output.address else output.end;
    }
};

fn kindOf(write: bool, execute: bool, zerofill: bool) u8 {
    if (execute) return 1;
    if (!write) return 0;
    return if (zerofill) 3 else 2;
}

pub const Segment = struct {
    flags: elf.PF,
    address: u64,
    /// Behind the last byte that the file holds.
    content_end: u64,
    end: u64,
    load_delta: u64,
    ends_with_zerofill: bool = false,
    offset: u64 = 0,
    /// The program header of the script that it is.
    header: ?u32 = null,
};

pub const ProgramHeader = struct {
    type: elf.PT,
    flags: elf.PF,
    offset: u64,
    address: u64,
    load_address: u64,
    file_size: u64,
    size: u64,
    alignment: u64,
};

const ScriptLayout = @This();

fn fail(l: *ScriptLayout, line: u32, comptime format: []const u8, args: anytype) Error {
    l.failure = .{ .line = line, .message = try l.arena.print(format, args) };
    return error.InvalidScript;
}

/// Names that the script uses without assigning them, once each.
pub fn referencedNames(arena: Allocator, script: *const Script) Allocator.Error![]const []const u8 {
    var names: std.array_hash_map.String(void) = .empty;
    for (script.regions) |region| {
        try addNames(arena, &names, region.origin);
        try addNames(arena, &names, region.length);
    }
    for (script.headers) |header| {
        if (header.load_address) |x| try addNames(arena, &names, x);
        if (header.flags) |x| try addNames(arena, &names, x);
    }
    for (script.commands) |command| switch (command) {
        .assignment => |a| try addNames(arena, &names, a.value),
        .assertion => |a| try addNames(arena, &names, a.condition),
        .section => |section| {
            for ([_]?*const Expr{ section.address, section.alignment, section.sub_alignment, section.load_address }) |expr| {
                if (expr) |x| try addNames(arena, &names, x);
            }
            if (section.fill) |fill| if (fill == .value) try addNames(arena, &names, fill.value.expr);
            for (section.statements) |statement| switch (statement) {
                .assignment => |a| try addNames(arena, &names, a.value),
                .assertion => |a| try addNames(arena, &names, a.condition),
                .data => |d| try addNames(arena, &names, d.value),
                .fill => |fill| if (fill == .value) try addNames(arena, &names, fill.value.expr),
                .input => {},
            };
        },
    };
    return names.keys();
}

fn addNames(arena: Allocator, names: *std.array_hash_map.String(void), expr: *const Expr) Allocator.Error!void {
    switch (expr.*) {
        .symbol, .defined => |name| try names.put(arena, name, {}),
        else => for (operands(expr)) |operand| if (operand) |x| try addNames(arena, names, x),
    }
}

fn operands(expr: *const Expr) [3]?*const Expr {
    return switch (expr.*) {
        .not, .complement, .negate, .log2, .absolute => |x| .{ x, null, null },
        .binary => |b| .{ b.lhs, b.rhs, null },
        .conditional => |c| .{ c.condition, c.then, c.@"else" },
        .@"align" => |a| .{ a.alignment, a.value, null },
        .max, .min => |pair| .{ pair[0], pair[1], null },
        else => .{ null, null, null },
    };
}

pub fn usesLocation(expr: *const Expr) bool {
    switch (expr.*) {
        .dot => return true,
        .@"align" => |a| if (a.value == null) return true,
        else => {},
    }
    for (operands(expr)) |operand| if (operand) |x| if (usesLocation(x)) return true;
    return false;
}

/// Whether the value is an address that moves together with the program, and not only a number.
/// `context.isRelativeSymbol(name)` says it for a symbol.
pub fn isRelative(expr: *const Expr, context: anytype) bool {
    return switch (expr.*) {
        .dot => true,
        .symbol => |name| context.isRelativeSymbol(name),
        .@"align" => |a| if (a.value) |x| isRelative(x, context) else true,
        .section => |s| s.property == .address,
        .binary => |b| switch (b.op) {
            .add, .bit_and, .bit_or, .bit_xor => isRelative(b.lhs, context) or isRelative(b.rhs, context),
            // The distance between two addresses does not move.
            .subtract => isRelative(b.lhs, context) and !isRelative(b.rhs, context),
            else => false,
        },
        .conditional => |c| isRelative(c.then, context) or isRelative(c.@"else", context),
        .max, .min => |pair| isRelative(pair[0], context) or isRelative(pair[1], context),
        else => false,
    };
}

/// For names that the script does not assign, as far as the layout knows.
pub fn isRelativeSymbol(l: *const ScriptLayout, name: []const u8) bool {
    return if (l.symbols.get(name)) |symbol| !symbol.absolute else true;
}

/// Before this, `references` has to have everything that the program defines of the names that the
/// script uses, and of those that it only proposes. Fields of `pieces` get the result.
pub fn run(l: *ScriptLayout) Error!void {
    for (l.script.commands) |command| switch (command) {
        .assignment => |a| try l.declare(a),
        .assertion => {},
        .section => |section| for (section.statements) |statement| switch (statement) {
            .assignment => |a| try l.declare(a),
            else => {},
        },
    };
    l.regions = try l.arena.alloc(Region, l.script.regions.len);
    @memset(l.regions, .{});
    try l.plan();
    try l.allocate();
}

fn declare(l: *ScriptLayout, a: Script.Assignment) Allocator.Error!void {
    if (a.isDot() or (a.provide and l.references.contains(a.name))) return;
    const gop = try l.symbols.getOrPut(l.arena, a.name);
    if (!gop.found_existing) gop.value_ptr.* = .{ .absolute = true };
    if (isRelative(a.value, l)) gop.value_ptr.absolute = false;
}

const Entry = struct {
    piece: u32,
    statement: u32,
    /// Patterns that are not sorted take the input in its order, whichever of them matches.
    group: u32,
    sort: Script.Sort = .none,
    then_sort: Script.Sort = .none,
    name: []const u8,
    alignment: u64,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        if (a.statement != b.statement) return a.statement < b.statement;
        if (a.group != b.group) return a.group < b.group;
        for ([_]Script.Sort{ a.sort, a.then_sort }) |sort| switch (sort) {
            .none, .keep => {},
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
        };
        return a.piece < b.piece;
    }
};

/// Lower runs earlier. `.ctors` and `.dtors` are read backwards.
fn initPriority(name: []const u8) u32 {
    const dot = mem.findScalarLast(u8, name, '.') orelse return 65536;
    const number = std.fmt.parseUnsigned(u16, name[dot + 1 ..], 10) catch return 65536;
    if (mem.startsWith(u8, name, ".ctors") or mem.startsWith(u8, name, ".dtors")) return 65535 - @as(u32, number);
    return number;
}

fn entryFor(l: *const ScriptLayout, match: Script.Match, i: u32) Entry {
    const patterns = l.script.commands[match.command].section.statements[match.statement].input.patterns;
    const piece = &l.pieces[i];
    var sort = patterns[match.pattern].sort;
    var group = match.pattern;
    var joins = sort == .keep;
    if (sort == .none) {
        if (l.options.sort_section) |default| {
            if (mem.findAny(u8, patterns[group].name, "*?[") != null) sort = switch (default) {
                .name => .name,
                .alignment => .alignment,
            };
        } else joins = true;
    }
    if (joins) while (group > 0 and isUnsorted(patterns[group - 1].sort)) {
        group -= 1;
    };
    return .{
        .piece = i,
        .statement = match.statement,
        .group = group,
        .sort = sort,
        .then_sort = patterns[match.pattern].then_sort,
        .name = piece.name,
        .alignment = piece.alignment,
    };
}

fn isUnsorted(sort: Script.Sort) bool {
    return sort == .none or sort == .keep;
}

/// Where a section usually goes.
fn usualName(name: []const u8) []const u8 {
    for ([_][]const u8{
        ".text",  ".rodata", ".data.rel.ro",      ".data",      ".bss",       ".sdata2", ".sbss2", ".sdata", ".sbss",
        ".ctors", ".dtors",  ".gcc_except_table", ".ARM.exidx", ".ARM.extab",
    }) |start| {
        const rest = mem.cutPrefix(u8, name, start) orelse continue;
        if (rest.len == 0 or rest[0] == '.') return start;
    }
    return name;
}

fn plan(l: *ScriptLayout) Error!void {
    const arena = l.arena;
    const commands = l.script.commands;
    const lists = try arena.alloc(std.ArrayList(Entry), commands.len);
    @memset(lists, .empty);
    var unplaced: std.array_hash_map.String(std.ArrayList(u32)) = .empty;
    for (l.pieces, 0..) |*piece, n| {
        const i: u32 = @intCast(n);
        if (piece.after != null) continue;
        if (l.script.findInput(piece.file, piece.name)) |match| {
            if (commands[match.command].section.isDiscard()) continue;
            try lists[match.command].append(arena, l.entryFor(match, i));
            continue;
        }
        const name = if (piece.keeps_name) piece.name else usualName(piece.name);
        for (commands, lists) |*command, *list| {
            if (command.* != .section or !mem.eql(u8, command.section.name, name)) continue;
            // Behind everything that the script puts there.
            try list.append(arena, .{
                .piece = i,
                .statement = @intCast(command.section.statements.len),
                .group = 0,
                .name = piece.name,
                .alignment = piece.alignment,
            });
            break;
        } else {
            const gop = try unplaced.getOrPutValue(arena, name, .empty);
            try gop.value_ptr.append(arena, i);
        }
    }

    for (commands, lists) |*command, *list| {
        if (command.* != .section or command.section.isDiscard()) continue;
        mem.sort(Entry, list.items, {}, Entry.lessThan);
        try l.addOutput(&command.section, list.items);
    }
    const number_of_placed = l.outputs.items.len;
    for (unplaced.keys(), unplaced.values()) |name, *list| {
        const items = try arena.alloc(Item, list.items.len);
        var output: Output = .{ .name = name, .source = null, .items = items, .used = true, .zerofill = true };
        for (list.items, items) |i, *item| {
            item.* = .{ .piece = i };
            l.addTo(&output, i);
        }
        l.setType(&output, false);
        for (list.items) |i| l.pieces[i].output = @intCast(l.outputs.items.len);
        try l.outputs.append(arena, output);
    }

    for (l.pieces, 0..) |*piece, n| {
        const before = piece.after orelse continue;
        const output = &l.outputs.items[l.pieces[before].output orelse continue];
        const at = for (output.items, 1..) |item, at| {
            if (item == .piece and item.piece == before) break at;
        } else unreachable;
        const items = try arena.alloc(Item, output.items.len + 1);
        @memcpy(items[0..at], output.items[0..at]);
        items[at] = .{ .piece = @intCast(n) };
        @memcpy(items[at + 1 ..], output.items[at..]);
        output.items = items;
        piece.output = l.pieces[before].output;
        l.addTo(output, @intCast(n));
    }

    // What the script does not mention stays in the order of the kinds.
    var next: u32 = 0;
    for (commands) |command| switch (command) {
        .assignment => |a| try l.steps.append(arena, .{ .assignment = a }),
        .assertion => |a| try l.steps.append(arena, .{ .assertion = a }),
        .section => |section| {
            if (section.isDiscard()) continue;
            try l.steps.append(arena, .{ .output = next });
            for (0..4) |kind| for (l.outputs.items[number_of_placed..], number_of_placed..) |*output, i| {
                if (output.kind() == kind and closestKind(l.outputs.items[0..number_of_placed], output) == next)
                    try l.steps.append(arena, .{ .output = @intCast(i) });
            };
            next += 1;
        },
    };
    for (0..4) |kind| for (l.outputs.items[number_of_placed..], number_of_placed..) |*output, i| {
        if (output.kind() == kind and closestKind(l.outputs.items[0..number_of_placed], output) == null)
            try l.steps.append(arena, .{ .output = @intCast(i) });
    };
    try l.assignRegions();
    try l.assignHeaders();
}

fn addTo(l: *const ScriptLayout, output: *Output, i: u32) void {
    const piece = &l.pieces[i];
    if (piece.write) output.write = true;
    if (piece.execute) output.execute = true;
    if (piece.tls) output.tls = true;
    if (!piece.zero) output.zerofill = false;
    output.content_alignment = @max(output.content_alignment, piece.alignment);
}

fn setType(l: *const ScriptLayout, output: *Output, mixed: bool) void {
    output.type = if (output.zerofill) .NOBITS else .PROGBITS;
    if (output.zerofill or mixed) return;
    // Arrays of functions and notes keep their type if there is nothing else.
    var common: ?elf.SHT = null;
    for (output.items) |item| switch (item) {
        .piece => |i| {
            const t = l.pieces[i].type;
            if (common != null and common.? != t) return;
            common = t;
        },
        .statement => {},
    };
    if (common) |t| output.type = t;
}

fn addOutput(l: *ScriptLayout, section: *const Script.OutputSection, entries: []const Entry) Error!void {
    var output: Output = .{ .name = section.name, .source = section };
    var has_data = false;
    var moves = false;
    var fills = section.fill != null;
    for (section.statements) |statement| switch (statement) {
        .fill => fills = true,
        .data => has_data = true,
        .assignment => |a| if (a.isDot()) {
            moves = true;
        },
        else => {},
    };
    // A pattern in space that nothing else takes is data as well.
    if (fills and moves) has_data = true;

    output.zerofill = !has_data;
    for (entries) |entry| l.addTo(&output, entry.piece);
    if (output.tls) for (entries) |entry| {
        if (!l.pieces[entry.piece].tls) return l.fail(section.line, "{s} has thread-local variables together with something else ({s})", .{
            section.name, l.pieces[entry.piece].name,
        });
    };
    if (section.no_load) output.zerofill = true;
    output.used = entries.len != 0 or has_data or moves;
    if (entries.len == 0) {
        if (moves and !has_data) {
            // Room that the program uses, as for a stack.
            output.write = true;
        } else if (l.outputs.items.len != 0) {
            // Without contents it has the permissions of the one before.
            const last = &l.outputs.items[l.outputs.items.len - 1];
            output.write = last.write;
            output.execute = last.execute;
        }
    }

    var items: std.ArrayList(Item) = .empty;
    const index: u32 = @intCast(l.outputs.items.len);
    var next: usize = 0;
    for (section.statements, 0..) |*statement, i| switch (statement.*) {
        .assignment, .assertion, .fill, .data => try items.append(l.arena, .{ .statement = statement }),
        .input => while (next < entries.len and entries[next].statement == i) : (next += 1) {
            try items.append(l.arena, .{ .piece = entries[next].piece });
        },
    };
    while (next < entries.len) : (next += 1) try items.append(l.arena, .{ .piece = entries[next].piece });
    for (entries) |entry| l.pieces[entry.piece].output = index;
    output.items = items.items;
    l.setType(&output, has_data);
    try l.outputs.append(l.arena, output);
}

/// The last output section whose kind differs least.
fn closestKind(outputs: []const Output, wanted: *const Output) ?u32 {
    const kind = wanted.kind();
    if (wanted.tls) {
        var last: ?u32 = null;
        for (outputs, 0..) |*output, i| {
            if (output.used and output.tls) last = @intCast(i);
        }
        if (last) |i| return i;
    }
    var best: ?u32 = null;
    var best_distance: u8 = 255;
    for (outputs, 0..) |*output, i| {
        if (!output.used) continue;
        const other = output.kind();
        const distance = if (other > kind) other - kind else kind - other;
        if (distance > best_distance) continue;
        best = @intCast(i);
        best_distance = distance;
    }
    return best;
}

fn assignRegions(l: *ScriptLayout) Error!void {
    if (l.script.regions.len == 0) return;
    var previous: ?u32 = null;
    for (l.steps.items) |step| {
        if (step != .output) continue;
        const output = &l.outputs.items[step.output];
        defer previous = output.region orelse previous;
        const section = output.source orelse {
            // What the script does not mention follows its neighbour.
            output.region = previous;
            continue;
        };
        if (section.load_region) |name| output.load_region = l.script.findRegion(name).?;
        if (section.region) |name| {
            output.region = l.script.findRegion(name).?;
            continue;
        }
        if (section.address != null or !output.used) continue;
        const attributes: Script.Region.Attributes = .{
            .read_only = !output.write,
            .write = output.write,
            .execute = output.execute,
            .allocated = true,
            .initialized = !output.zerofill,
        };
        output.region = for (l.script.regions, 0..) |region, i| {
            if (region.accepts(attributes)) break @intCast(i);
        } else return l.fail(section.line, "{s} is in no memory region: name one with '>' behind it", .{section.name});
    }
}

fn assignHeaders(l: *ScriptLayout) Error!void {
    if (!l.script.has_headers) return;
    // The first segment has what the script does not assign.
    var previous: []const u32 = for (l.script.headers, 0..) |header, i| {
        if (header.type == pt_load) break try l.arena.dupe(u32, &.{@as(u32, @intCast(i))});
    } else &.{};
    for (l.steps.items) |step| {
        if (step != .output) continue;
        const output = &l.outputs.items[step.output];
        defer previous = output.headers;
        output.headers = previous;
        const names = if (output.source) |section| section.headers else continue;
        if (names.len == 0) continue;
        var headers: std.ArrayList(u32) = try .initCapacity(l.arena, names.len);
        for (names) |name| {
            if (mem.eql(u8, name, "NONE")) continue;
            headers.appendAssumeCapacity(l.script.findHeader(name).?);
        }
        output.headers = headers.items;
    }
}

const pt_load = @backingInt(elf.PT.LOAD);

fn headersSize(l: *const ScriptLayout) u64 {
    var count: u64 = l.script.headers.len;
    if (!l.script.has_headers) {
        count = l.options.special_headers + l.segments.items.len;
        for (l.outputs.items) |*output| {
            if (output.isNote()) count += 1;
        }
    }
    return l.options.ehdr_size + l.options.phdr_size * count;
}

fn allocate(l: *ScriptLayout) Error!void {
    // Expressions can refer to what comes later, so repeat until nothing changes.
    const max_passes = 16;
    for (0..max_passes) |_| {
        if (!try l.pass()) break;
    } else return l.fail(0, "the addresses do not settle: they depend on each other", .{});
    l.final = true;
    _ = try l.pass();
    try l.checkOverlaps();

    // The headers are loaded as well if there is room for them below the first section.
    const page_size = l.options.page_size;
    const headers_size = l.headersSize();
    if (l.segments.items.len != 0) {
        const first = &l.segments.items[0];
        const lowest = for (l.segments.items) |segment| {
            if (segment.address < first.address) break false;
        } else true;
        const page_start = first.address - first.address % page_size;
        const wanted = if (first.header) |h| l.script.headers[h].file_header else true;
        for (l.segments.items[1..]) |segment| {
            const header = l.script.headers[segment.header orelse break];
            if (header.file_header)
                return l.fail(header.line, "{s} has FILEHDR but is not the first segment with contents", .{header.name});
        }
        if (first.header != null and wanted and first.address - page_start < headers_size) {
            const header = l.script.headers[first.header.?];
            return l.fail(header.line, "there is no room for the headers of the file below 0x{x}, where {s} starts: leave SIZEOF_HEADERS bytes", .{
                first.address, header.name,
            });
        }
        if (wanted and (lowest or first.header != null) and first.address - page_start >= headers_size and first.content_end > first.address) {
            first.address = page_start;
            l.has_headers = true;
        }
    }
    var offset: u64 = if (l.has_headers) 0 else headers_size;
    for (l.segments.items) |*segment| {
        offset += (segment.address -% offset) % page_size;
        segment.offset = offset;
        offset += segment.content_end - segment.address;
    }
}

/// Where in the file the contents of an output section are.
pub fn fileOffset(l: *const ScriptLayout, output: *const Output) u64 {
    const segment = &l.segments.items[output.segment orelse return 0];
    return segment.offset + @min(output.address -% segment.address, segment.content_end - segment.address);
}

/// The program headers for the file, without those that the linker adds if there is no `PHDRS`.
pub fn programHeaders(l: *ScriptLayout) Error![]const ProgramHeader {
    var result: std.ArrayList(ProgramHeader) = .empty;
    if (!l.script.has_headers) {
        for (l.segments.items) |*segment| try result.append(l.arena, .{
            .type = .LOAD,
            .flags = segment.flags,
            .offset = segment.offset,
            .address = segment.address,
            .load_address = segment.address +% segment.load_delta,
            .file_size = segment.content_end - segment.address,
            .size = segment.end - segment.address,
            .alignment = l.options.page_size,
        });
        return result.items;
    }
    for (l.script.headers, 0..) |header, i| {
        const h: u32 = @intCast(i);
        const pt: elf.PT = @fromBackingInt(@intCast(header.type));
        var ph: ProgramHeader = .{
            .type = pt,
            .flags = .{ .R = true },
            .offset = 0,
            .address = 0,
            .load_address = 0,
            .file_size = 0,
            .size = 0,
            .alignment = 1,
        };
        var first: ?*const Output = null;
        var content_end: u64 = 0;
        var end: u64 = 0;
        for (l.steps.items) |step| {
            if (step != .output) continue;
            const output = &l.outputs.items[step.output];
            if (!output.takesSpace() or mem.findScalar(u32, output.headers, h) == null) continue;
            if (output.isTlsZero() and pt != .TLS) continue;
            if (output.write) ph.flags.W = true;
            if (output.execute) ph.flags.X = true;
            if (first == null) first = output;
            content_end = @max(content_end, output.contentEnd());
            end = @max(end, output.end);
            ph.alignment = @max(ph.alignment, output.alignment);
        }
        if (header.type == pt_load) {
            ph.alignment = l.options.page_size;
            for (l.segments.items) |*segment| if (segment.header == h) {
                ph.address = segment.address;
                ph.offset = segment.offset;
                ph.load_address = segment.address +% segment.load_delta;
                ph.file_size = segment.content_end - segment.address;
                ph.size = segment.end - segment.address;
            };
        } else if (pt == .PHDR) {
            if (!l.has_headers) return l.fail(header.line, "{s} is PT_PHDR, but no PT_LOAD has FILEHDR and PHDRS", .{header.name});
            const start = &l.segments.items[0];
            ph.offset = l.options.ehdr_size;
            ph.address = start.address + ph.offset;
            ph.load_address = ph.address +% start.load_delta;
            ph.size = l.headersSize() - ph.offset;
            ph.file_size = ph.size;
            ph.alignment = 8;
        } else if (pt == elf.PT.GNU_STACK) {
            ph.flags.W = true;
            ph.size = l.options.stack_size;
        } else if (first) |output| {
            ph.address = output.address;
            ph.load_address = output.address +% output.load_delta;
            ph.size = end - output.address;
            ph.file_size = content_end -| output.address;
            ph.offset = l.fileOffset(output);
        }
        if (header.flags) |expr| {
            const value = try l.evaluate(expr, header.line);
            ph.flags = @bitCast(math.cast(u32, value) orelse
                return l.fail(header.line, "the flags 0x{x} of {s} have more than 32 bits", .{ value, header.name }));
        }
        if (header.load_address) |expr| ph.load_address = try l.evaluate(expr, header.line);
        try result.append(l.arena, ph);
    }
    return result.items;
}

fn pass(l: *ScriptLayout) Error!bool {
    l.location = l.options.base;
    l.load_delta = 0;
    l.region = null;
    l.load_region = null;
    l.output = null;
    l.data.clearRetainingCapacity();
    l.gaps.clearRetainingCapacity();
    for (l.regions, l.script.regions) |*region, source| {
        region.origin = try l.evaluate(source.origin, source.line);
        region.length = try l.evaluate(source.length, source.line);
        region.cursor = region.origin;
    }
    for (l.steps.items) |step| switch (step) {
        .assignment => |a| try l.assign(a, false),
        .assertion => |a| try l.checkAssertion(a),
        .output => |index| try l.place(index),
    };
    l.segments.clearRetainingCapacity();
    if (l.script.has_headers) try l.makeScriptSegments() else try l.makeSegments();

    const size = l.symbols.count() + 3 * l.outputs.items.len + 1;
    var changed = l.snapshot.items.len != size;
    try l.snapshot.resize(l.arena, size);
    var i: usize = 0;
    for (l.symbols.values()) |symbol| l.record(&i, &changed, symbol.value);
    for (l.outputs.items) |*output| {
        l.record(&i, &changed, output.address);
        l.record(&i, &changed, output.end);
        l.record(&i, &changed, output.load_delta);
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
    line: u32,

    pub fn dot(c: Context) u64 {
        return c.layout.location;
    }

    pub fn symbol(c: Context, name: []const u8) Script.EvalError!u64 {
        const l = c.layout;
        if (l.symbols.get(name)) |found| {
            if (found.assigned) return found.value;
            return l.fail(c.line, "the symbol {s} is used before it is assigned", .{name});
        }
        const reference = l.references.get(name) orelse
            return l.fail(c.line, "undefined symbol {s}", .{name});
        const piece = &l.pieces[reference.piece orelse return reference.value];
        if (piece.output == null) return l.fail(c.line, "{s} is in a section that the script discards", .{name});
        return piece.address +% reference.value;
    }

    pub fn isDefined(c: Context, name: []const u8) bool {
        return c.layout.symbols.contains(name) or c.layout.references.contains(name);
    }

    pub fn section(c: Context, name: []const u8, property: Expr.SectionProperty) Script.EvalError!u64 {
        // The script itself comes first in `outputs`.
        const output = for (c.layout.outputs.items) |*output| {
            if (mem.eql(u8, output.name, name)) break output;
        } else {
            if (property == .size or property == .alignment) return 0;
            return c.layout.fail(c.line, "there is no output section {s}", .{name});
        };
        return switch (property) {
            .address => output.address,
            .load_address => output.address +% output.load_delta,
            .size => output.end - output.address,
            .alignment => output.alignment,
        };
    }

    pub fn region(c: Context, name: []const u8, property: Expr.RegionProperty) Script.EvalError!u64 {
        const index = c.layout.script.findRegion(name) orelse
            return c.layout.fail(c.line, "there is no memory region {s}", .{name});
        return switch (property) {
            .origin => c.layout.regions[index].origin,
            .length => c.layout.regions[index].length,
        };
    }

    pub fn headersSize(c: Context) u64 {
        return c.layout.headersSize();
    }

    pub fn maxPageSize(c: Context) u64 {
        return c.layout.options.page_size;
    }

    pub fn commonPageSize(c: Context) u64 {
        return c.layout.options.common_page_size;
    }

    pub fn fail(c: Context, message: []const u8) error{InvalidScript} {
        c.layout.failure = .{ .line = c.line, .message = message };
        return error.InvalidScript;
    }
};

/// Before the last pass, what cannot be computed yet is zero.
fn evaluate(l: *ScriptLayout, expr: *const Expr, line: u32) Error!u64 {
    return Script.eval(expr, @as(Context, .{ .layout = l, .line = line })) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidScript => |e| return if (l.final) e else 0,
    };
}

fn assign(l: *ScriptLayout, a: Script.Assignment, in_section: bool) Error!void {
    const value = try l.evaluate(a.value, a.line);
    if (a.isDot()) {
        if (in_section and value < l.location) {
            if (!l.final) return;
            return l.fail(a.line, "the location counter cannot move backwards inside of an output section, from 0x{x} to 0x{x}", .{
                l.location, value,
            });
        }
        l.location = value;
        return;
    }
    // The program has its own.
    const symbol = l.symbols.getPtr(a.name) orelse return;
    symbol.value = value;
    symbol.output = l.output;
    symbol.assigned = true;
}

fn checkAssertion(l: *ScriptLayout, a: Script.Assertion) Error!void {
    if (!l.final) return;
    if (try l.evaluate(a.condition, a.line) != 0) return;
    return l.fail(a.line, "assertion failed: {s}", .{a.message});
}

fn place(l: *ScriptLayout, index: u32) Error!void {
    const output = &l.outputs.items[index];
    if (!output.used) {
        output.address = if (output.region) |r| l.regions[r].cursor else l.location;
        output.end = output.address;
        output.load_delta = l.load_delta;
        for (output.items) |item| switch (item.statement.*) {
            .assignment => |a| try l.assign(a, true),
            .assertion => |a| try l.checkAssertion(a),
            else => {},
        };
        return;
    }
    // Without a load address of its own, a section keeps the distance of the one before, unless that
    // was in another region.
    const same_region = l.region == output.region and l.load_region == null;
    l.region = output.region;
    l.load_region = output.load_region;
    if (output.region) |r| l.location = l.regions[r].cursor;

    const line = if (output.source) |section| section.line else 0;
    var sub_alignment: ?u64 = null;
    var fill: ?[]const u8 = null;
    output.alignment = output.content_alignment;
    if (output.source) |section| {
        if (section.address) |expr| l.location = try l.evaluate(expr, line);
        if (section.sub_alignment) |expr| {
            sub_alignment = try l.evaluateAlignment(output, expr);
            output.alignment = sub_alignment.?;
        }
        if (section.alignment) |expr| output.alignment = @max(output.alignment, try l.evaluateAlignment(output, expr));
        if (section.fill) |x| fill = try l.fillPattern(x);
    }
    l.location = forward(l.location, output.alignment);
    output.address = l.location;
    l.output = index;
    if (output.source != null and output.source.?.load_address != null) {
        l.load_delta = (try l.evaluate(output.source.?.load_address.?, line)) -% output.address;
    } else if (output.load_region) |r| {
        l.load_delta = forward(l.regions[r].cursor, output.alignment) -% output.address;
    } else if (!same_region) {
        l.load_delta = 0;
    }
    output.load_delta = l.load_delta;

    for (output.items) |item| switch (item) {
        .piece => |i| {
            const piece = &l.pieces[i];
            const address = forward(l.location, sub_alignment orelse piece.alignment);
            try l.addGap(index, l.location, address, fill);
            piece.address = address;
            l.location = address +% piece.size;
        },
        .statement => |statement| switch (statement.*) {
            .assignment => |a| {
                const before = l.location;
                try l.assign(a, true);
                try l.addGap(index, before, l.location, fill);
            },
            .assertion => |a| try l.checkAssertion(a),
            .fill => |x| fill = try l.fillPattern(x),
            .data => |d| {
                try l.data.append(l.arena, .{
                    .output = index,
                    .address = l.location,
                    .value = try l.evaluate(d.value, d.line),
                    .size = d.size,
                });
                l.location +%= d.size;
            },
            .input => unreachable, // `addOutput` replaces them
        },
    };
    output.end = @max(l.location, output.address);
    if (output.isTlsZero()) {
        l.location = output.address;
        return;
    }

    if (output.region) |r| {
        const region = &l.regions[r];
        region.cursor = @max(region.cursor, output.end);
        try l.checkRegion(output, r, output.address, output.end);
    }
    if (output.load_region) |r| if (r != output.region and !output.zerofill) {
        const region = &l.regions[r];
        const load_start = output.address +% output.load_delta;
        const load_end = output.end +% output.load_delta;
        region.cursor = @max(region.cursor, load_end);
        try l.checkRegion(output, r, load_start, load_end);
    };
}

fn forward(value: u64, alignment: u64) u64 {
    return (value +% (alignment - 1)) & ~(alignment - 1);
}

fn checkRegion(l: *ScriptLayout, output: *const Output, r: u32, start: u64, end: u64) Error!void {
    if (!l.final) return;
    const line = if (output.source) |section| section.line else l.script.regions[r].line;
    const region = l.regions[r];
    const name = l.script.regions[r].name;
    if (start < region.origin)
        return l.fail(line, "{s} at 0x{x} is below the memory region {s}, which starts at 0x{x}", .{
            output.name, start, name, region.origin,
        });
    if (end - region.origin > region.length)
        return l.fail(line, "{s} does not fit into the memory region {s}: {d} bytes too many", .{
            output.name, name, end - region.origin - region.length,
        });
}

fn evaluateAlignment(l: *ScriptLayout, output: *const Output, expr: *const Expr) Error!u64 {
    const line = output.source.?.line;
    const alignment = try l.evaluate(expr, line);
    if (alignment != 0 and math.isPowerOfTwo(alignment)) return alignment;
    if (!l.final) return 1;
    return l.fail(line, "the alignment 0x{x} of {s} is not a power of two", .{ alignment, output.name });
}

fn fillPattern(l: *ScriptLayout, fill: Script.Fill) Error![]const u8 {
    switch (fill) {
        .bytes => |bytes| return bytes,
        .value => |x| {
            const value = try l.evaluate(x.expr, x.line);
            if (!l.final) return &.{0};
            const bytes = try l.arena.create([4]u8);
            mem.writeInt(u32, bytes, @truncate(value), .big);
            return bytes;
        },
    }
}

fn addGap(l: *ScriptLayout, output: u32, start: u64, end: u64, fill: ?[]const u8) Error!void {
    const pattern = fill orelse return;
    if (!l.final or end <= start or l.outputs.items[output].zerofill) return;
    try l.gaps.append(l.arena, .{ .output = output, .address = start, .size = end - start, .pattern = pattern });
}

fn makeSegments(l: *ScriptLayout) Error!void {
    for (l.steps.items) |step| {
        if (step != .output) continue;
        const output = &l.outputs.items[step.output];
        output.segment = null;
        if (!output.isLoaded()) continue;
        const has_contents = !output.zerofill;
        const flags: elf.PF = .{ .R = true, .W = output.write, .X = output.execute };
        if (l.segments.items.len != 0) {
            const last = &l.segments.items[l.segments.items.len - 1];
            if (last.flags.W == flags.W and last.flags.X == flags.X and
                last.load_delta == output.load_delta and
                output.address >= last.end and output.address - last.end < l.options.page_size and
                !(has_contents and last.ends_with_zerofill))
            {
                last.end = output.end;
                if (has_contents) last.content_end = output.end;
                last.ends_with_zerofill = !has_contents;
                output.segment = @intCast(l.segments.items.len - 1);
                continue;
            }
        }
        output.segment = @intCast(l.segments.items.len);
        try l.segments.append(l.arena, .{
            .flags = flags,
            .address = output.address,
            .content_end = output.contentEnd(),
            .end = output.end,
            .load_delta = output.load_delta,
            .ends_with_zerofill = !has_contents,
        });
    }
}

/// The segments that `PHDRS` describes.
fn makeScriptSegments(l: *ScriptLayout) Error!void {
    for (l.outputs.items) |*output| output.segment = null;
    for (l.script.headers, 0..) |header, i| {
        if (header.type != pt_load) continue;
        const h: u32 = @intCast(i);
        if (header.file_header != header.program_headers)
            return l.fail(header.line, "{s} needs both FILEHDR and PHDRS or none of them", .{header.name});
        var segment: ?Segment = null;
        for (l.steps.items) |step| {
            if (step != .output) continue;
            const output = &l.outputs.items[step.output];
            if (!output.isLoaded() or mem.findScalar(u32, output.headers, h) == null) continue;
            const line = if (output.source) |section| section.line else header.line;
            if (output.segment != null)
                return l.fail(line, "{s} is in more than one PT_LOAD segment", .{output.name});
            output.segment = @intCast(l.segments.items.len);
            if (segment == null) segment = .{
                .flags = .{},
                .address = output.address,
                .content_end = output.contentEnd(),
                .end = output.end,
                .load_delta = output.load_delta,
                .header = h,
            };
            const s = &segment.?;
            if (l.final and output.address < s.address)
                return l.fail(line, "{s} is in the segment {s} but has a lower address than the start of it", .{
                    output.name, header.name,
                });
            if (l.final and header.load_address == null and output.load_delta != s.load_delta)
                return l.fail(line, "{s} is in the segment {s} but is loaded at another distance than the start of it", .{
                    output.name, header.name,
                });
            s.content_end = @max(s.content_end, output.contentEnd());
            s.end = @max(s.end, output.end);
        }
        if (segment) |s| try l.segments.append(l.arena, s);
    }
    if (!l.final) return;
    for (l.outputs.items) |*output| {
        if (!output.isLoaded() or output.segment != null) continue;
        const line = if (output.source) |section| section.line else 0;
        return l.fail(line, "{s} is in no PT_LOAD segment of PHDRS", .{output.name});
    }
}

fn checkOverlaps(l: *ScriptLayout) Error!void {
    const Range = struct {
        start: u64,
        end: u64,
        output: *const Output,

        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.start < b.start;
        }

        fn overlay(range: @This()) u32 {
            return if (range.output.source) |section| section.overlay else 0;
        }
    };
    for ([_]bool{ false, true }) |loaded| {
        var ranges: std.ArrayList(Range) = .empty;
        for (l.outputs.items) |*output| {
            if (!output.isLoaded()) continue;
            if (loaded and output.zerofill) continue;
            const line = if (output.source) |section| section.line else 0;
            if (output.end > l.options.limit)
                return l.fail(line, "{s} ends at 0x{x}, beyond the address space", .{ output.name, output.end });
            const delta = if (loaded) output.load_delta else 0;
            try ranges.append(l.arena, .{ .start = output.address +% delta, .end = output.end +% delta, .output = output });
        }
        mem.sort(Range, ranges.items, {}, Range.lessThan);
        var highest: usize = 0;
        for (ranges.items, 0..) |range, i| {
            if (i == 0) continue;
            const before = ranges.items[highest];
            if (range.end > before.end) highest = i;
            if (range.start >= before.end) continue;
            if (!loaded and range.overlay() != 0 and range.overlay() == before.overlay()) continue;
            const line = if (range.output.source) |section| section.line else 0;
            return l.fail(line, "{s} at 0x{x} overlaps {s}, which ends at 0x{x}{s}", .{
                range.output.name, range.start, before.output.name, before.end, if (loaded) " (load addresses)" else "",
            });
        }
    }
}

test run {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Script.Failure = .{};
    const script = try Script.parse(arena,
        \\MEMORY { rom (rx) : ORIGIN = 0x1000, LENGTH = 0x1000  ram (rw) : ORIGIN = 0x20000000, LENGTH = 0x100 }
        \\SECTIONS {
        \\  .text : { KEEP(*(.vectors)) *(.text .text.*) . = ALIGN(16); _etext = .; } > rom
        \\  .data : { _data = .; *(.data*) LONG(0x11223344) } > ram AT > rom
        \\  _load = LOADADDR(.data);
        \\  .bss (NOLOAD) : { *(.bss*) *(COMMON) _end = .; } > ram
        \\  PROVIDE(main = 1);
        \\  /DISCARD/ : { *(.junk) }
        \\}
    , null, &failure);
    const file: Script.InputFile = .{ .name = "a.o" };
    var pieces = [_]Piece{
        .{ .name = ".text.main", .file = file, .size = 6, .alignment = 4, .write = false, .execute = true, .zero = false },
        .{ .name = ".vectors", .file = file, .size = 8, .alignment = 4, .write = false, .execute = false, .zero = false },
        .{ .name = ".data", .file = file, .size = 4, .alignment = 4, .write = true, .execute = false, .zero = false },
        .{ .name = ".bss.x", .file = file, .size = 12, .alignment = 8, .write = true, .execute = false, .zero = true },
        .{ .name = ".junk", .file = file, .size = 12, .alignment = 8, .write = false, .execute = false, .zero = false },
        .{ .name = ".rodata.y", .file = file, .size = 3, .alignment = 2, .write = false, .execute = false, .zero = false },
    };
    var l: ScriptLayout = .{
        .arena = arena,
        .script = &script,
        .pieces = &pieces,
        .options = .{ .page_size = 0x1000, .common_page_size = 0x1000, .ehdr_size = 52, .phdr_size = 32, .limit = 1 << 32 },
    };
    try l.references.put(arena, "main", .{ .piece = 0, .value = 2 });
    try l.run();
    try std.testing.expectEqual(0x1008, pieces[0].address);
    try std.testing.expectEqual(0x1000, pieces[1].address);
    try std.testing.expectEqual(0x20000000, pieces[2].address);
    try std.testing.expectEqual(0x20000008, pieces[3].address);
    try std.testing.expectEqual(null, pieces[4].output);
    try std.testing.expectEqualStrings(".rodata", l.outputs.items[pieces[5].output.?].name);
    try std.testing.expectEqual(0x1010, l.symbols.get("_etext").?.value);
    try std.testing.expectEqual(0x20000014, l.symbols.get("_end").?.value);
    try std.testing.expect(!l.symbols.contains("main"));
    const text = &l.outputs.items[0];
    try std.testing.expectEqual(elf.SHT.PROGBITS, text.type);
    try std.testing.expectEqual(elf.SHT.NOBITS, l.outputs.items[2].type);
    try std.testing.expectEqual(l.symbols.get("_load").?.value, l.outputs.items[1].address +% l.outputs.items[1].load_delta);
    try std.testing.expectEqual(1, l.data.items.len);
    const headers = try l.programHeaders();
    for (headers) |ph| try std.testing.expectEqual(ph.address % 0x1000, ph.offset % 0x1000);
}

test "thread-local variables" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Script.Failure = .{};
    for ([_][]const u8{
        \\SECTIONS {
        \\  . = 0x10000;
        \\  .text : { *(.text) }
        \\  .tdata : { *(.tdata .tdata.*) }
        \\  .tbss : { *(.tbss .tbss.*) _inside = .; }
        \\  .data : { _data = .; *(.data) }
        \\}
        ,
        // Both follow what is most like them.
        \\SECTIONS { . = 0x10000; .text : { *(.text) } .bss : { *(.bss) } }
        ,
    }, 0..) |source, n| {
        const script = try Script.parse(arena, source, null, &failure);
        var pieces = [_]Piece{
            .{ .name = ".text", .file = null, .size = 16, .alignment = 16, .write = false, .execute = true, .zero = false },
            .{ .name = ".tdata", .file = null, .size = 8, .alignment = 8, .write = true, .execute = false, .zero = false, .tls = true },
            .{ .name = ".tbss", .file = null, .size = 0x100, .alignment = 1, .write = true, .execute = false, .zero = true, .tls = true },
            .{ .name = ".data", .file = null, .size = 4, .alignment = 4, .write = true, .execute = false, .zero = false },
        };
        var l: ScriptLayout = .{
            .arena = arena,
            .script = &script,
            .pieces = &pieces,
            .options = .{ .page_size = 0x1000, .common_page_size = 0x1000, .ehdr_size = 64, .phdr_size = 56, .limit = 1 << 32 },
        };
        try l.run();
        try std.testing.expectEqual(pieces[1].address + 8, pieces[2].address);
        const zero = &l.outputs.items[pieces[2].output.?];
        try std.testing.expect(zero.isTlsZero() and zero.segment == null);
        try std.testing.expectEqual(0x100, zero.end - zero.address);
        for (l.segments.items) |segment| try std.testing.expect(segment.end <= 0x10020);
        if (n != 0) continue;
        try std.testing.expectEqual(pieces[2].address, pieces[3].address);
        try std.testing.expectEqual(pieces[3].address, l.symbols.get("_data").?.value);
        try std.testing.expectEqual(pieces[2].address + 0x100, l.symbols.get("_inside").?.value);
    }
}

test isRelative {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: Script.Failure = .{};
    const script = try Script.parse(arena,
        \\a = 0x10; b = a + 4; c = start + b; d = c - start; e = ABSOLUTE(c); f = (c + 15) & ~15; g = c >> 12;
    , null, &failure);
    var l: ScriptLayout = .{
        .arena = arena,
        .script = &script,
        .pieces = &.{},
        .options = .{ .page_size = 0x1000, .common_page_size = 0x1000, .ehdr_size = 64, .phdr_size = 56, .limit = 1 << 32 },
    };
    for (script.commands) |command| try l.declare(command.assignment);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g" }, [_]bool{ false, false, true, false, false, true, false }) |name, relative| {
        try std.testing.expectEqual(relative, l.isRelativeSymbol(name));
    }
}

const std = @import("std");
const elf = std.elf;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const Script = @import("../Elf/Script.sig");
const Expr = Script.Expr;
