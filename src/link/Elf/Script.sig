//! Linker scripts (`-T`): parser and expressions. `ScriptLayout.sig` applies them.
//!
//! Supported: `ENTRY`, `EXTERN`, `SECTIONS`, `MEMORY`, `REGION_ALIAS`, `PHDRS`, `INCLUDE`, `ASSERT`,
//! `PROVIDE`, `PROVIDE_HIDDEN`, `HIDDEN`, assignments, output sections with an address, `ALIGN`,
//! `SUBALIGN`, `NOLOAD`, `AT`, regions, program headers and fill values, `OVERLAY`, input patterns with
//! `KEEP`, `EXCLUDE_FILE`, archive names and the `SORT` family, `COMMON`, `BYTE`, `SHORT`, `LONG`,
//! `QUAD`, `FILL`, `/DISCARD/`. Everything else is refused with the line it is on.

entry: ?[]const u8 = null,
/// Symbols that must be found, like `-u`.
externs: []const []const u8 = &.{},
/// Top-level assignments and assertions, and what is inside of `SECTIONS`, in the order of the file.
commands: []const Command = &.{},
regions: []const Region = &.{},
/// Other names of regions.
aliases: []const Alias = &.{},
headers: []const Header = &.{},
has_sections: bool = false,
has_headers: bool = false,
/// The names of the included files. The upper bits of a line are an index here, plus one.
included: []const []const u8 = &.{},

const line_bits = 20;

/// A line, and which file it is in if not the script itself.
pub fn location(script: *const Script, line: u32) struct { file: ?[]const u8, line: u32 } {
    const file = line >> line_bits;
    return .{
        .file = if (file == 0) null else script.included[file - 1],
        .line = line & ((1 << line_bits) - 1),
    };
}

pub const Region = struct {
    name: []const u8,
    /// Sections without a region of their own go to the first region that has one of these...
    with: Attributes = .{},
    /// ...and none of those.
    without: Attributes = .{},
    origin: *const Expr,
    length: *const Expr,
    line: u32,

    pub const Attributes = bitpack struct {
        read_only: bool = false,
        write: bool = false,
        execute: bool = false,
        allocated: bool = false,
        initialized: bool = false,

        fn overlap(a: Attributes, b: Attributes) bool {
            return @as(u5, @bitCast(a)) & @as(u5, @bitCast(b)) != 0;
        }
    };

    pub fn accepts(region: Region, attributes: Attributes) bool {
        return region.with.overlap(attributes) and !region.without.overlap(attributes);
    }
};

pub const Alias = struct { name: []const u8, region: u32 };

pub fn findRegion(script: *const Script, name: []const u8) ?u32 {
    for (script.regions, 0..) |region, i| if (mem.eql(u8, region.name, name)) return @intCast(i);
    for (script.aliases) |alias| if (mem.eql(u8, alias.name, name)) return alias.region;
    return null;
}

/// A program header.
pub const Header = struct {
    name: []const u8,
    type: u32,
    file_header: bool = false,
    program_headers: bool = false,
    load_address: ?*const Expr = null,
    flags: ?*const Expr = null,
    line: u32,
};

pub fn findHeader(script: *const Script, name: []const u8) ?u32 {
    for (script.headers, 0..) |header, i| if (mem.eql(u8, header.name, name)) return @intCast(i);
    return null;
}

/// What goes between the contents of a section.
pub const Fill = union(enum) {
    /// A single hexadecimal number: its digits are the pattern.
    bytes: []const u8,
    /// Four bytes, the highest first.
    value: struct { expr: *const Expr, line: u32 },
};

pub const Command = union(enum) {
    assignment: Assignment,
    assertion: Assertion,
    section: OutputSection,
};

pub const Assignment = struct {
    /// "." is the location counter.
    name: []const u8,
    value: *const Expr,
    /// Only if an input file refers to the symbol and none defines it.
    provide: bool = false,
    line: u32,

    pub fn isDot(a: Assignment) bool {
        return mem.eql(u8, a.name, ".");
    }
};

pub const Assertion = struct {
    condition: *const Expr,
    message: []const u8,
    line: u32,
};

pub const OutputSection = struct {
    name: []const u8,
    address: ?*const Expr = null,
    load_address: ?*const Expr = null,
    alignment: ?*const Expr = null,
    /// The alignment of every input section, instead of its own.
    sub_alignment: ?*const Expr = null,
    no_load: bool = false,
    region: ?[]const u8 = null,
    load_region: ?[]const u8 = null,
    /// The program headers that have the section. Empty: those of the section before.
    headers: []const []const u8 = &.{},
    fill: ?Fill = null,
    /// Other than 0: sections with the same number share their addresses.
    overlay: u32 = 0,
    statements: []const Statement = &.{},
    line: u32,

    pub fn isDiscard(section: OutputSection) bool {
        return mem.eql(u8, section.name, "/DISCARD/");
    }
};

pub const Statement = union(enum) {
    assignment: Assignment,
    assertion: Assertion,
    input: Input,
    data: Data,
    fill: Fill,
};

pub const Data = struct {
    size: u4,
    value: *const Expr,
    line: u32,
};

/// `archive:member`, `archive:`, `:file` or only `file`.
pub const FilePattern = struct {
    kind: enum {
        /// Any file, by its path or the last part of it.
        file,
        /// A file in an archive.
        member,
        /// A file in no archive.
        plain,
    } = .file,
    archive: []const u8 = "*",
    name: []const u8,

    fn matches(pattern: FilePattern, input: InputFile) bool {
        switch (pattern.kind) {
            .file => {},
            .member => if (!matchesPath(pattern.archive, input.archive orelse return false)) return false,
            .plain => if (input.archive != null) return false,
        }
        return matchesPath(pattern.name, input.name);
    }

    fn matchesPath(pattern: []const u8, path: []const u8) bool {
        return glob.match(pattern, path) or glob.match(pattern, std.fs.path.basename(path));
    }
};

pub const InputFile = struct {
    archive: ?[]const u8 = null,
    name: []const u8,
};

pub const Input = struct {
    file: FilePattern,
    exclude_files: []const FilePattern,
    patterns: []const Pattern,
    keep: bool,
};

/// `keep` is `none` that `--sort-section` does not change either.
pub const Sort = enum { none, keep, name, alignment, init_priority };

pub const Pattern = struct {
    name: []const u8,
    exclude_files: []const FilePattern = &.{},
    sort: Sort = .none,
    /// Between equals of `sort`.
    then_sort: Sort = .none,
};

pub const Expr = union(enum) {
    number: u64,
    dot,
    symbol: []const u8,
    not: *const Expr,
    complement: *const Expr,
    negate: *const Expr,
    binary: struct { op: BinaryOp, lhs: *const Expr, rhs: *const Expr },
    conditional: struct { condition: *const Expr, then: *const Expr, @"else": *const Expr },
    /// Null aligns the location counter.
    @"align": struct { value: ?*const Expr, alignment: *const Expr },
    max: [2]*const Expr,
    min: [2]*const Expr,
    defined: []const u8,
    section: struct { property: SectionProperty, name: []const u8 },
    region: struct { property: RegionProperty, name: []const u8 },
    log2: *const Expr,
    /// The same number, which does not move together with the program.
    absolute: *const Expr,
    sizeof_headers,
    max_page_size,
    common_page_size,

    pub const SectionProperty = enum { address, load_address, size, alignment };
    pub const RegionProperty = enum { origin, length };
};

pub const BinaryOp = enum {
    @"or",
    @"and",
    bit_or,
    bit_xor,
    bit_and,
    equal,
    not_equal,
    less,
    greater,
    less_equal,
    greater_equal,
    shift_left,
    shift_right,
    add,
    subtract,
    multiply,
    divide,
    remainder,

    fn precedence(op: BinaryOp) u8 {
        return switch (op) {
            .@"or" => 1,
            .@"and" => 2,
            .bit_or => 3,
            .bit_xor => 4,
            .bit_and => 5,
            .equal, .not_equal => 6,
            .less, .greater, .less_equal, .greater_equal => 7,
            .shift_left, .shift_right => 8,
            .add, .subtract => 9,
            .multiply, .divide, .remainder => 10,
        };
    }
};

pub const Failure = struct {
    line: u32 = 0,
    message: []const u8 = "",
    /// The included file with the line.
    file: ?[]const u8 = null,
    /// What the message is about, if anything.
    subject: []const u8 = "",
};

const Script = @This();

/// Finds the files that `INCLUDE` names.
pub const Includes = struct {
    context: *anyopaque,
    /// Null: it cannot be read.
    readFn: *const fn (context: *anyopaque, arena: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8,
};

/// Everything is allocated with `arena`; `source` must outlive the result.
pub fn parse(
    arena: Allocator,
    source: []const u8,
    includes: ?Includes,
    failure: *Failure,
) error{ InvalidScript, OutOfMemory }!Script {
    var p: Parser = .{ .arena = arena, .source = source, .includes = includes, .failure = failure };
    var script: Script = .{};
    while (!try p.atEnd()) {
        if (try p.eat(";") or try p.include()) continue;
        if (try p.assignmentOrAssertion()) |x| {
            try p.addCommand(x);
            continue;
        }
        const start = p;
        const word = try p.name();
        if (mem.eql(u8, word, "ENTRY")) {
            try p.entryName(&script);
        } else if (mem.eql(u8, word, "EXTERN")) {
            try p.expect("(");
            while (!try p.eat(")")) {
                if (!try p.eat(",")) try p.externs.append(arena, try p.name());
            }
        } else if (mem.eql(u8, word, "SECTIONS")) {
            script.has_sections = true;
            try p.expect("{");
            while (!try p.eat("}")) {
                if (try p.eat(";") or try p.include()) continue;
                if (try p.assignmentOrAssertion()) |x| {
                    try p.addCommand(x);
                    continue;
                }
                const name = try p.name();
                if (mem.eql(u8, name, "ENTRY")) {
                    try p.entryName(&script);
                } else if (mem.eql(u8, name, "OVERLAY")) {
                    try p.overlay();
                } else {
                    try p.commands.append(arena, .{ .section = try p.outputSection(name) });
                }
            }
        } else if (mem.eql(u8, word, "MEMORY")) {
            try p.expect("{");
            while (!try p.eat("}")) {
                if (!try p.include()) try p.region();
            }
        } else if (mem.eql(u8, word, "REGION_ALIAS")) {
            try p.expect("(");
            const alias = try p.name();
            try p.expect(",");
            const target = try p.name();
            try p.expect(")");
            script.regions = p.regions.items;
            script.aliases = p.aliases.items;
            const index = script.findRegion(target) orelse return p.fail("there is no memory region", target);
            if (script.findRegion(alias) != null) return p.fail("the name of a memory region is used twice", alias);
            try p.aliases.append(arena, .{ .name = alias, .region = index });
        } else if (mem.eql(u8, word, "PHDRS")) {
            script.has_headers = true;
            try p.expect("{");
            while (!try p.eat("}")) try p.header();
        } else if (mem.eql(u8, word, "OUTPUT_FORMAT")) {
            // The target already decides the format.
            try p.expect("(");
            const format = try p.name();
            if (!mem.startsWith(u8, format, "elf")) return p.fail("the output format is not ELF", format);
            while (!try p.eat(")")) {
                if (try p.eat(",")) continue;
                _ = try p.name();
            }
        } else if (mem.eql(u8, word, "OUTPUT_ARCH")) {
            try p.expect("(");
            while (!try p.eat(")")) {
                if (try p.eat(":")) continue;
                _ = try p.name();
            }
        } else return start.fail("this command is not supported", word);
    }
    script.commands = p.commands.items;
    script.externs = p.externs.items;
    script.regions = p.regions.items;
    script.aliases = p.aliases.items;
    script.headers = p.headers.items;
    script.included = p.included.items;

    for (script.commands) |command| switch (command) {
        .section => |section| {
            for ([_]?[]const u8{ section.region, section.load_region }) |opt_name| {
                const name = opt_name orelse continue;
                if (script.findRegion(name) == null) return p.failAt(section.line, "there is no memory region", name);
            }
            for (section.headers) |name| {
                if (mem.eql(u8, name, "NONE")) continue;
                if (script.findHeader(name) == null) return p.failAt(section.line, "there is no program header", name);
            }
        },
        else => {},
    };
    return script;
}

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    pos: usize = 0,
    includes: ?Includes,
    failure: *Failure,

    commands: std.ArrayList(Command) = .empty,
    externs: std.ArrayList([]const u8) = .empty,
    regions: std.ArrayList(Region) = .empty,
    aliases: std.ArrayList(Alias) = .empty,
    headers: std.ArrayList(Header) = .empty,
    /// Names of the included files, and where their text is in `source`.
    included: std.ArrayList([]const u8) = .empty,
    inserted: std.ArrayList(Range) = .empty,
    number_of_overlays: u32 = 0,

    const Range = struct { start: usize, end: usize };
    const Error = error{ InvalidScript, OutOfMemory };

    /// See `Script.location`.
    fn line(p: Parser) u32 {
        const pos = @min(p.pos, p.source.len);
        // A file that another one includes comes later in the list and is inside of it.
        var file: usize = 0;
        var start: usize = 0;
        for (p.inserted.items, 1..) |range, i| {
            if (pos < range.start or pos >= range.end) continue;
            file = i;
            start = range.start;
        }
        var result: usize = 1;
        for (p.source[start..pos], start..) |c, at| {
            if (c != '\n') continue;
            const elsewhere = for (p.inserted.items[file..]) |range| {
                if (at >= range.start and at < range.end) break true;
            } else false;
            if (!elsewhere) result += 1;
        }
        return @intCast((file << line_bits) | @min(result, (1 << line_bits) - 1));
    }

    fn fail(p: Parser, message: []const u8, subject: []const u8) error{InvalidScript} {
        return p.failAt(p.line(), message, subject);
    }

    fn failAt(p: Parser, at_line: u32, message: []const u8, subject: []const u8) error{InvalidScript} {
        const script: Script = .{ .included = p.included.items };
        const place = script.location(at_line);
        p.failure.* = .{ .line = place.line, .file = place.file, .message = message, .subject = subject };
        return error.InvalidScript;
    }

    /// `INCLUDE file`: the text of the file takes the place of the command.
    fn include(p: *Parser) Error!bool {
        try p.skipSpace();
        const start = p.pos;
        if (!try p.eatWord("INCLUDE")) return false;
        const file_name = try p.name();
        if (p.inserted.items.len == 200) return p.fail("too many included files", file_name);
        const text = (if (p.includes) |x| try x.readFn(x.context, p.arena, file_name) else null) orelse
            return p.fail("cannot read the included file", file_name);
        const rest = p.source[p.pos..];
        for (p.inserted.items) |*range| {
            if (start >= range.start and start < range.end) range.end = range.end - (p.pos - start) + text.len + 1;
        }
        try p.included.append(p.arena, file_name);
        try p.inserted.append(p.arena, .{ .start = start, .end = start + text.len + 1 });
        p.source = try mem.concat(p.arena, u8, &.{ p.source[0..start], text, "\n", rest });
        p.pos = start;
        return true;
    }

    fn addCommand(p: *Parser, x: AssignmentOrAssertion) Error!void {
        try p.commands.append(p.arena, switch (x) {
            .assignment => |a| .{ .assignment = a },
            .assertion => |a| .{ .assertion = a },
        });
    }

    fn entryName(p: *Parser, script: *Script) Error!void {
        try p.expect("(");
        script.entry = try p.name();
        try p.expect(")");
    }

    /// `rom (rx) : ORIGIN = 0x08000000, LENGTH = 512K`
    fn region(p: *Parser) Error!void {
        const at_line = p.line();
        const region_name = try p.name();
        var result: Region = .{ .name = region_name, .origin = undefined, .length = undefined, .line = at_line };
        if (try p.eat("(")) {
            var attributes = &result.with;
            for (try p.name()) |c| switch (c) {
                '!' => attributes = if (attributes == &result.with) &result.without else &result.with,
                'r', 'R' => attributes.read_only = true,
                'w', 'W' => attributes.write = true,
                'x', 'X' => attributes.execute = true,
                'a', 'A' => attributes.allocated = true,
                'i', 'I', 'l', 'L' => attributes.initialized = true,
                else => return p.fail("unknown attribute of a memory region", region_name),
            };
            try p.expect(")");
        }
        try p.expect(":");
        if (!try p.eatWord("ORIGIN") and !try p.eatWord("org") and !try p.eatWord("o"))
            return p.fail("expected", "ORIGIN");
        try p.expect("=");
        result.origin = try p.expression();
        _ = try p.eat(",");
        if (!try p.eatWord("LENGTH") and !try p.eatWord("len") and !try p.eatWord("l"))
            return p.fail("expected", "LENGTH");
        try p.expect("=");
        result.length = try p.expression();
        const script: Script = .{ .regions = p.regions.items, .aliases = p.aliases.items };
        if (script.findRegion(region_name) != null) return p.fail("the name of a memory region is used twice", region_name);
        try p.regions.append(p.arena, result);
    }

    /// `text PT_LOAD FILEHDR PHDRS AT (0x1000) FLAGS (5);`
    fn header(p: *Parser) Error!void {
        const at_line = p.line();
        const header_name = try p.name();
        const type_line = p.*;
        const type_name = try p.name();
        const types = [_]struct { []const u8, u32 }{
            .{ "PT_NULL", 0 },
            .{ "PT_LOAD", 1 },
            .{ "PT_DYNAMIC", 2 },
            .{ "PT_INTERP", 3 },
            .{ "PT_NOTE", 4 },
            .{ "PT_SHLIB", 5 },
            .{ "PT_PHDR", 6 },
            .{ "PT_TLS", 7 },
            .{ "PT_GNU_EH_FRAME", 0x6474e550 },
            .{ "PT_GNU_STACK", 0x6474e551 },
            .{ "PT_GNU_RELRO", 0x6474e552 },
            .{ "PT_GNU_PROPERTY", 0x6474e553 },
            .{ "PT_ARM_EXIDX", 0x70000001 },
        };
        var result: Header = .{
            .name = header_name,
            .type = for (types) |t| {
                if (mem.eql(u8, t[0], type_name)) break t[1];
            } else std.fmt.parseInt(u32, type_name, 0) catch
                return type_line.fail("unknown type of a program header", type_name),
            .line = at_line,
        };
        while (!try p.eat(";")) {
            if (try p.eatWord("FILEHDR")) {
                result.file_header = true;
            } else if (try p.eatWord("PHDRS")) {
                result.program_headers = true;
            } else if (try p.eatWord("AT")) {
                result.load_address = try p.argument();
            } else if (try p.eatWord("FLAGS")) {
                result.flags = try p.argument();
            } else return p.fail("this attribute of a program header is not supported", header_name);
        }
        const script: Script = .{ .headers = p.headers.items };
        if (script.findHeader(header_name) != null) return p.fail("the name of a program header is used twice", header_name);
        try p.headers.append(p.arena, result);
    }

    /// An expression in parentheses.
    fn argument(p: *Parser) Error!*const Expr {
        try p.expect("(");
        const result = try p.expression();
        try p.expect(")");
        return result;
    }

    /// Sections with the same address, one after the other in memory where they are loaded.
    fn overlay(p: *Parser) Error!void {
        const at_line = p.line();
        p.number_of_overlays += 1;
        const address: ?*const Expr = if (try p.peekIs(":")) null else try p.expression();
        try p.expect(":");
        if (try p.eatWord("NOCROSSREFS")) return p.fail("this is not supported", "NOCROSSREFS");
        const load_address: ?*const Expr = if (try p.eatWord("AT")) try p.argument() else null;
        try p.expect("{");
        var sections: std.ArrayList(OutputSection) = .empty;
        while (!try p.eat("}")) {
            var section: OutputSection = .{ .name = try p.name(), .line = p.line(), .overlay = p.number_of_overlays };
            try p.expect("{");
            try p.sectionContents(&section);
            while (try p.eat(":")) try p.addHeader(&section);
            if (try p.eat("=")) section.fill = try p.fill();
            _ = try p.eat(",");
            try sections.append(p.arena, section);
        }
        if (sections.items.len == 0) return p.fail("the overlay is empty", "");
        var placement: OutputSection = .{ .name = "OVERLAY", .line = at_line };
        try p.sectionPlacement(&placement);

        const Property = Expr.SectionProperty;
        const of = struct {
            fn of(q: *Parser, property: Property, section_name: []const u8) Error!*const Expr {
                return q.create(.{ .section = .{ .property = property, .name = section_name } });
            }
        }.of;
        const items = sections.items;
        var alignment = try of(p, .alignment, items[0].name);
        var largest = try of(p, .size, items[0].name);
        for (items[1..]) |section| {
            alignment = try p.create(.{ .max = .{ alignment, try of(p, .alignment, section.name) } });
            largest = try p.create(.{ .max = .{ largest, try of(p, .size, section.name) } });
        }
        for (items, 0..) |*section, i| {
            section.region = placement.region;
            section.load_region = placement.load_region;
            if (section.headers.len == 0) section.headers = placement.headers;
            if (section.fill == null) section.fill = placement.fill;
            section.alignment = alignment;
            if (i == 0) {
                section.address = address;
                section.load_address = load_address;
                continue;
            }
            section.address = try of(p, .address, items[0].name);
            if (section.load_region != null) continue;
            const end = try p.create(.{ .binary = .{
                .op = .add,
                .lhs = try of(p, .load_address, items[i - 1].name),
                .rhs = try of(p, .size, items[i - 1].name),
            } });
            section.load_address = try p.create(.{ .@"align" = .{
                .value = end,
                .alignment = try of(p, .alignment, section.name),
            } });
        }
        for (items) |section| try p.commands.append(p.arena, .{ .section = section });
        for (items) |section| {
            const start = try of(p, .load_address, section.name);
            const end = try p.create(.{ .binary = .{ .op = .add, .lhs = start, .rhs = try of(p, .size, section.name) } });
            const symbol_name = try mem.concat(p.arena, u8, &.{ "__load_start_", try identifier(p.arena, section.name) });
            const end_name = try mem.concat(p.arena, u8, &.{ "__load_stop_", try identifier(p.arena, section.name) });
            for ([_][]const u8{ symbol_name, end_name }, [_]*const Expr{ start, end }) |name_, value| {
                try p.commands.append(p.arena, .{ .assignment = .{
                    .name = name_,
                    .value = value,
                    .provide = true,
                    .line = at_line,
                } });
            }
        }
        const overlay_end = try p.create(.{ .binary = .{
            .op = .add,
            .lhs = try of(p, .address, items[0].name),
            .rhs = largest,
        } });
        try p.commands.append(p.arena, .{ .assignment = .{ .name = ".", .value = overlay_end, .line = at_line } });
    }

    /// The characters of a section name that a symbol can have in C.
    fn identifier(arena: Allocator, section_name: []const u8) Error![]const u8 {
        var result: std.ArrayList(u8) = try .initCapacity(arena, section_name.len);
        for (section_name) |c| if (std.ascii.isAlphanumeric(c) or c == '_') result.appendAssumeCapacity(c);
        return result.items;
    }

    fn addHeader(p: *Parser, section: *OutputSection) Error!void {
        const old = section.headers;
        const new = try p.arena.alloc([]const u8, old.len + 1);
        @memcpy(new[0..old.len], old);
        new[old.len] = try p.name();
        section.headers = new;
    }

    /// Behind the `}` of a section: `> region AT > region :header =fill`.
    fn sectionPlacement(p: *Parser, section: *OutputSection) Error!void {
        if (try p.eat(">")) section.region = try p.name();
        if (try p.eatWord("AT")) {
            try p.expect(">");
            if (section.load_address != null) return p.fail("AT and AT> exclude each other", section.name);
            section.load_region = try p.name();
        }
        while (try p.eat(":")) try p.addHeader(section);
        if (try p.eat("=")) section.fill = try p.fill();
        _ = try p.eat(",");
    }

    fn fill(p: *Parser) Error!Fill {
        const at_line = p.line();
        // Without parentheses no operator can follow: `=0xff /DISCARD/`.
        const in_parentheses = try p.eat("(");
        try p.skipSpace();
        const start = p.pos;
        const rest = p.source[start..];
        if (mem.startsWith(u8, rest, "0x") or mem.startsWith(u8, rest, "0X")) {
            var len: usize = 2;
            while (len < rest.len and std.ascii.isHex(rest[len])) len += 1;
            const digits = rest[2..len];
            p.pos += len;
            const at_end = len == rest.len or !isSymbolChar(rest[len]);
            if (digits.len != 0 and at_end and (!in_parentheses or try p.eat(")"))) {
                const bytes = try p.arena.alloc(u8, (digits.len + 1) / 2);
                @memset(bytes, 0);
                for (digits, (digits.len & 1)..) |c, i| {
                    const digit = std.fmt.charToDigit(c, 16) catch unreachable;
                    bytes[i / 2] = (bytes[i / 2] << 4) | digit;
                }
                return .{ .bytes = bytes };
            }
            p.pos = start;
        }
        const expr = if (in_parentheses) try p.expression() else try p.unary();
        if (in_parentheses) try p.expect(")");
        return .{ .value = .{ .expr = expr, .line = at_line } };
    }

    fn skipSpace(p: *Parser) Error!void {
        while (p.pos < p.source.len) {
            const rest = p.source[p.pos..];
            switch (rest[0]) {
                ' ', '\t', '\r', '\n' => p.pos += 1,
                '#' => p.pos += mem.findScalar(u8, rest, '\n') orelse rest.len,
                '/' => {
                    if (!mem.startsWith(u8, rest, "/*")) return;
                    const end = mem.find(u8, rest, "*/") orelse return p.fail("comment without end", "");
                    p.pos += end + 2;
                },
                else => return,
            }
        }
    }

    fn atEnd(p: *Parser) Error!bool {
        try p.skipSpace();
        return p.pos >= p.source.len;
    }

    fn peekIs(p: *Parser, text: []const u8) Error!bool {
        try p.skipSpace();
        return mem.startsWith(u8, p.source[p.pos..], text);
    }

    fn eat(p: *Parser, text: []const u8) Error!bool {
        if (!try p.peekIs(text)) return false;
        p.pos += text.len;
        return true;
    }

    fn expect(p: *Parser, text: []const u8) Error!void {
        if (!try p.eat(text)) return p.fail("expected", text);
    }

    /// `text` as a whole word.
    fn eatWord(p: *Parser, text: []const u8) Error!bool {
        if (!try p.peekIs(text)) return false;
        const end = p.pos + text.len;
        if (end < p.source.len and isSymbolChar(p.source[end])) return false;
        p.pos = end;
        return true;
    }

    /// Names and patterns of files and sections, which may contain most punctuation.
    fn name(p: *Parser) Error![]const u8 {
        try p.skipSpace();
        const rest = p.source[p.pos..];
        if (rest.len == 0) return p.fail("unexpected end of file", "");
        if (rest[0] == '"') return p.string();
        var len: usize = 0;
        while (len < rest.len) : (len += 1) {
            // A set like `[a-z]` in a pattern can contain anything.
            if (rest[len] == '[') if (mem.findScalar(u8, rest[len..], ']')) |set_len| {
                len += set_len;
                continue;
            };
            switch (rest[len]) {
                ' ', '\t', '\r', '\n', '(', ')', '{', '}', ';', ',', ':', '"', '=' => break,
                else => {},
            }
        }
        if (len == 0) return p.fail("expected a name instead of", rest[0..1]);
        p.pos += len;
        return rest[0..len];
    }

    fn string(p: *Parser) Error![]const u8 {
        try p.skipSpace();
        const rest = p.source[p.pos..];
        if (rest.len == 0 or rest[0] != '"') return p.fail("expected a string", "");
        const len = mem.findScalar(u8, rest[1..], '"') orelse return p.fail("string without end", "");
        p.pos += len + 2;
        return rest[1..][0..len];
    }

    fn isSymbolChar(c: u8) bool {
        return switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '$' => true,
            else => false,
        };
    }

    /// Names inside of expressions.
    fn symbol(p: *Parser) Error!?[]const u8 {
        try p.skipSpace();
        const rest = p.source[p.pos..];
        if (rest.len == 0) return null;
        if (rest[0] == '"') return try p.string();
        if (!isSymbolChar(rest[0]) or std.ascii.isDigit(rest[0])) return null;
        var len: usize = 1;
        while (len < rest.len and isSymbolChar(rest[len])) len += 1;
        p.pos += len;
        return rest[0..len];
    }

    fn create(p: *Parser, expr: Expr) Error!*const Expr {
        const ptr = try p.arena.create(Expr);
        ptr.* = expr;
        return ptr;
    }

    const AssignmentOrAssertion = union(enum) { assignment: Assignment, assertion: Assertion };

    /// Returns null, without moving, if something else follows.
    fn assignmentOrAssertion(p: *Parser) Error!?AssignmentOrAssertion {
        try p.skipSpace();
        const start = p.pos;
        const at_line = p.line();
        if (try p.eatWord("ASSERT")) {
            try p.expect("(");
            const condition = try p.expression();
            try p.expect(",");
            const message = try p.string();
            try p.expect(")");
            return .{ .assertion = .{ .condition = condition, .message = message, .line = at_line } };
        }
        for ([_]struct { []const u8, bool }{
            .{ "PROVIDE_HIDDEN", true }, .{ "PROVIDE", true }, .{ "HIDDEN", false },
        }) |entry| {
            if (!try p.eatWord(entry[0])) continue;
            try p.expect("(");
            var result = (try p.assignment()) orelse return p.fail("expected an assignment", "");
            try p.expect(")");
            result.provide = entry[1];
            result.line = at_line;
            return .{ .assignment = result };
        }
        if (try p.assignment()) |result| {
            try p.expect(";");
            return .{ .assignment = result };
        }
        p.pos = start;
        return null;
    }

    fn assignment(p: *Parser) Error!?Assignment {
        try p.skipSpace();
        const start = p.pos;
        const at_line = p.line();
        const symbol_name = (try p.symbol()) orelse return null;
        const op: ?BinaryOp = if (try p.peekIs("=="))
            null
        else if (try p.eat("="))
            return .{ .name = symbol_name, .value = try p.expression(), .line = at_line }
        else inline for ([_]struct { []const u8, BinaryOp }{
            .{ "+=", .add },         .{ "-=", .subtract },     .{ "*=", .multiply }, .{ "/=", .divide },
            .{ "<<=", .shift_left }, .{ ">>=", .shift_right }, .{ "&=", .bit_and },  .{ "|=", .bit_or },
        }) |entry| {
            if (try p.eat(entry[0])) break entry[1];
        } else null;
        if (op) |binary_op| {
            const old = try p.create(if (mem.eql(u8, symbol_name, ".")) .dot else .{ .symbol = symbol_name });
            const value = try p.create(.{ .binary = .{ .op = binary_op, .lhs = old, .rhs = try p.expression() } });
            return .{ .name = symbol_name, .value = value, .line = at_line };
        }
        p.pos = start;
        return null;
    }

    fn outputSection(p: *Parser, section_name: []const u8) Error!OutputSection {
        var result: OutputSection = .{ .name = section_name, .line = p.line() };
        try p.sectionType(&result);
        if (!try p.peekIs(":")) {
            result.address = try p.expression();
            try p.sectionType(&result);
        }
        try p.expect(":");
        while (!try p.eat("{")) {
            if (try p.eatWord("ALIGN")) {
                result.alignment = try p.argument();
            } else if (try p.eatWord("SUBALIGN")) {
                result.sub_alignment = try p.argument();
            } else if (try p.eatWord("AT")) {
                result.load_address = try p.argument();
            } else return p.fail("this attribute of an output section is not supported", section_name);
        }

        try p.sectionContents(&result);
        try p.sectionPlacement(&result);
        return result;
    }

    /// Up to and with the `}`.
    fn sectionContents(p: *Parser, result: *OutputSection) Error!void {
        var statements: std.ArrayList(Statement) = .empty;
        while (!try p.eat("}")) {
            if (try p.atEnd()) return p.fail("expected", "}");
            if (try p.eat(";") or try p.include()) continue;
            if (try p.assignmentOrAssertion()) |x| {
                try statements.append(p.arena, switch (x) {
                    .assignment => |a| .{ .assignment = a },
                    .assertion => |a| .{ .assertion = a },
                });
                continue;
            }
            const at_line = p.line();
            const data_size: ?u4 = if (try p.eatWord("BYTE"))
                1
            else if (try p.eatWord("SHORT"))
                2
            else if (try p.eatWord("LONG"))
                4
            else if (try p.eatWord("QUAD") or try p.eatWord("SQUAD"))
                8
            else
                null;
            if (data_size) |size| {
                try p.expect("(");
                const value = try p.expression();
                try p.expect(")");
                try statements.append(p.arena, .{ .data = .{ .size = size, .value = value, .line = at_line } });
                continue;
            }
            if (try p.eatWord("KEEP")) {
                try p.expect("(");
                var input = try p.inputPattern();
                input.keep = true;
                try p.expect(")");
                try statements.append(p.arena, .{ .input = input });
                continue;
            }
            if (try p.eatWord("FILL")) {
                if (!try p.peekIs("(")) return p.fail("expected", "(");
                try statements.append(p.arena, .{ .fill = try p.fill() });
                continue;
            }
            // Only for object formats without sections of constructors.
            if (try p.eatWord("CONSTRUCTORS")) continue;
            for ([_][]const u8{ "CREATE_OBJECT_SYMBOLS", "ASCIZ" }) |word| {
                if (try p.eatWord(word)) return p.fail("this command is not supported", word);
            }
            try statements.append(p.arena, .{ .input = try p.inputPattern() });
        }
        result.statements = statements.items;
    }

    fn sectionType(p: *Parser, result: *OutputSection) Error!void {
        const start = p.pos;
        if (try p.eat("(")) {
            if (try p.eatWord("NOLOAD")) {
                result.no_load = true;
                return p.expect(")");
            }
            for ([_][]const u8{ "COPY", "INFO", "OVERLAY", "DSECT", "READONLY", "TYPE" }) |word| {
                if (try p.eatWord(word)) return p.fail("this section type is not supported", word);
            }
        }
        p.pos = start;
    }

    fn fileList(p: *Parser) Error![]const FilePattern {
        try p.expect("(");
        var list: std.ArrayList(FilePattern) = .empty;
        while (!try p.eat(")")) try list.append(p.arena, try p.filePattern());
        return list.items;
    }

    fn filePattern(p: *Parser) Error!FilePattern {
        if (try p.eat(":")) return .{ .kind = .plain, .name = try p.name() };
        const first = try p.name();
        // No space around the colon.
        if (p.pos >= p.source.len or p.source[p.pos] != ':') return .{ .name = first };
        p.pos += 1;
        const has_member = p.pos < p.source.len and switch (p.source[p.pos]) {
            ' ', '\t', '\r', '\n', '(', ')' => false,
            else => true,
        };
        return .{ .kind = .member, .archive = first, .name = if (has_member) try p.name() else "*" };
    }

    fn inputPattern(p: *Parser) Error!Input {
        var result: Input = .{ .file = undefined, .exclude_files = &.{}, .patterns = &.{}, .keep = false };
        if (try p.eatWord("EXCLUDE_FILE")) result.exclude_files = try p.fileList();
        if (try p.eatWord("SORT") or try p.eatWord("SORT_BY_NAME")) return p.fail("sorted file names are not supported", "");
        result.file = try p.filePattern();
        if (!try p.peekIs("(")) return p.fail("expected a list of input sections after", result.file.name);
        try p.expect("(");

        var patterns: std.ArrayList(Pattern) = .empty;
        var exclude_files: []const FilePattern = &.{};
        while (!try p.eat(")")) {
            if (try p.eatWord("EXCLUDE_FILE")) {
                exclude_files = try p.fileList();
                continue;
            }
            const sort = (try p.sortWord()) orelse {
                try patterns.append(p.arena, .{ .name = try p.name(), .exclude_files = exclude_files });
                exclude_files = &.{};
                continue;
            };
            try p.expect("(");
            const then_sort = try p.sortWord();
            if (then_sort != null) try p.expect("(");
            while (!try p.eat(")")) {
                if (try p.eatWord("EXCLUDE_FILE")) {
                    exclude_files = try p.fileList();
                    continue;
                }
                if (try p.sortWord() != null) return p.fail("sorting is nested too deeply", "");
                try patterns.append(p.arena, .{
                    .name = try p.name(),
                    .exclude_files = exclude_files,
                    .sort = sort,
                    .then_sort = then_sort orelse .none,
                });
            }
            if (then_sort != null) try p.expect(")");
            exclude_files = &.{};
        }
        result.patterns = patterns.items;
        return result;
    }

    fn sortWord(p: *Parser) Error!?Sort {
        for ([_]struct { []const u8, Sort }{
            .{ "SORT_BY_INIT_PRIORITY", .init_priority },
            .{ "SORT_BY_ALIGNMENT", .alignment },
            .{ "SORT_BY_NAME", .name },
            .{ "SORT_NONE", .keep },
            .{ "SORT", .name },
        }) |x| if (try p.eatWord(x[0])) return x[1];
        return null;
    }

    fn expression(p: *Parser) Error!*const Expr {
        const condition = try p.binary(0);
        if (!try p.eat("?")) return condition;
        const then = try p.expression();
        try p.expect(":");
        return p.create(.{ .conditional = .{ .condition = condition, .then = then, .@"else" = try p.expression() } });
    }

    fn binary(p: *Parser, min_precedence: u8) Error!*const Expr {
        var lhs = try p.unary();
        while (try p.binaryOp()) |found| {
            if (found.op.precedence() <= min_precedence) return lhs;
            p.pos += found.len;
            const rhs = try p.binary(found.op.precedence());
            lhs = try p.create(.{ .binary = .{ .op = found.op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn binaryOp(p: *Parser) Error!?struct { op: BinaryOp, len: usize } {
        try p.skipSpace();
        const rest = p.source[p.pos..];
        // Longer operators first.
        for ([_]struct { []const u8, BinaryOp }{
            .{ "||", .@"or" },      .{ "&&", .@"and" },      .{ "==", .equal },          .{ "!=", .not_equal },
            .{ "<=", .less_equal }, .{ ">=", .greater_equal }, .{ "<<", .shift_left },     .{ ">>", .shift_right },
            .{ "|", .bit_or },      .{ "^", .bit_xor },      .{ "&", .bit_and },         .{ "<", .less },
            .{ ">", .greater },     .{ "+", .add },          .{ "-", .subtract },        .{ "*", .multiply },
            .{ "/", .divide },      .{ "%", .remainder },
        }) |entry| {
            if (mem.startsWith(u8, rest, entry[0])) return .{ .op = entry[1], .len = entry[0].len };
        }
        return null;
    }

    fn unary(p: *Parser) Error!*const Expr {
        if (try p.eat("!")) return p.create(.{ .not = try p.unary() });
        if (try p.eat("~")) return p.create(.{ .complement = try p.unary() });
        if (try p.eat("-")) return p.create(.{ .negate = try p.unary() });
        if (try p.eat("+")) return p.unary();
        if (try p.eat("(")) {
            const result = try p.expression();
            try p.expect(")");
            return result;
        }
        return p.primary();
    }

    fn primary(p: *Parser) Error!*const Expr {
        try p.skipSpace();
        if (p.pos < p.source.len and std.ascii.isDigit(p.source[p.pos])) return p.create(.{ .number = try p.number() });
        const word = (try p.symbol()) orelse return p.fail("expected an expression", "");
        if (mem.eql(u8, word, ".")) return p.create(.dot);
        if (mem.eql(u8, word, "SIZEOF_HEADERS")) return p.create(.sizeof_headers);
        if (!try p.peekIs("(")) return p.create(.{ .symbol = word });

        const Function = enum {
            ALIGN,
            ABSOLUTE,
            ADDR,
            LOADADDR,
            SIZEOF,
            ALIGNOF,
            DEFINED,
            MAX,
            MIN,
            CONSTANT,
            DATA_SEGMENT_ALIGN,
            DATA_SEGMENT_END,
            DATA_SEGMENT_RELRO_END,
            ORIGIN,
            LENGTH,
            LOG2CEIL,
            SEGMENT_START,
        };
        const function = std.meta.stringToEnum(Function, word) orelse
            return p.fail("this function is not supported", word);
        try p.expect("(");
        const result: Expr = switch (function) {
            .ALIGN => result: {
                const first = try p.expression();
                if (!try p.eat(",")) break :result .{ .@"align" = .{ .value = null, .alignment = first } };
                break :result .{ .@"align" = .{ .value = first, .alignment = try p.expression() } };
            },
            .DATA_SEGMENT_ALIGN => result: {
                const first = try p.expression();
                try p.expect(",");
                _ = try p.expression();
                break :result .{ .@"align" = .{ .value = null, .alignment = first } };
            },
            // The memory that becomes read-only ends with a page.
            .DATA_SEGMENT_RELRO_END => result: {
                _ = try p.expression();
                try p.expect(",");
                break :result .{ .@"align" = .{ .value = try p.expression(), .alignment = try p.create(.max_page_size) } };
            },
            .ABSOLUTE => .{ .absolute = try p.expression() },
            .DATA_SEGMENT_END => (try p.expression()).*,
            .ORIGIN => .{ .region = .{ .property = .origin, .name = try p.name() } },
            .LENGTH => .{ .region = .{ .property = .length, .name = try p.name() } },
            .LOG2CEIL => .{ .log2 = try p.expression() },
            // Only an option of the linker that we do not have would change the default.
            .SEGMENT_START => result: {
                _ = try p.name();
                try p.expect(",");
                break :result (try p.expression()).*;
            },
            .ADDR => .{ .section = .{ .property = .address, .name = try p.name() } },
            .LOADADDR => .{ .section = .{ .property = .load_address, .name = try p.name() } },
            .SIZEOF => .{ .section = .{ .property = .size, .name = try p.name() } },
            .ALIGNOF => .{ .section = .{ .property = .alignment, .name = try p.name() } },
            .DEFINED => .{ .defined = try p.name() },
            .MAX, .MIN => result: {
                const first = try p.expression();
                try p.expect(",");
                const pair = [2]*const Expr{ first, try p.expression() };
                break :result if (function == .MAX) .{ .max = pair } else .{ .min = pair };
            },
            .CONSTANT => result: {
                const constant = try p.name();
                if (mem.eql(u8, constant, "MAXPAGESIZE")) break :result .max_page_size;
                if (mem.eql(u8, constant, "COMMONPAGESIZE")) break :result .common_page_size;
                return p.fail("unknown constant", constant);
            },
        };
        try p.expect(")");
        return p.create(result);
    }

    /// Decimal, hexadecimal and octal numbers, with the suffix `K` or `M`.
    fn number(p: *Parser) Error!u64 {
        const rest = p.source[p.pos..];
        var len: usize = 0;
        while (len < rest.len and std.ascii.isAlphanumeric(rest[len])) len += 1;
        p.pos += len;
        const text = rest[0..len];
        var digits = text;
        const is_hex = digits.len > 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X');
        var shift: u6 = 0;
        switch (digits[digits.len - 1]) {
            'K', 'k' => shift = 10,
            'M', 'm' => shift = 20,
            else => {},
        }
        if (shift != 0) digits = digits[0 .. digits.len - 1];
        const base: u8 = if (is_hex) 16 else if (digits.len > 1 and digits[0] == '0') 8 else 10;
        const value = std.fmt.parseInt(u64, if (is_hex) digits[2..] else digits, base) catch
            return p.fail("invalid number", text);
        return math.mul(u64, value, @as(u64, 1) << shift) catch return p.fail("invalid number", text);
    }
};

pub const EvalError = error{ InvalidScript, OutOfMemory };

/// `context` has: `dot() u64`, `symbol(name) EvalError!u64`, `isDefined(name) bool`,
/// `section(name, property) EvalError!u64`, `region(name, property) EvalError!u64`, `headersSize() u64`, `maxPageSize() u64`,
/// `commonPageSize() u64` and `fail(message) error{InvalidScript}`.
pub fn eval(expr: *const Expr, context: anytype) EvalError!u64 {
    return switch (expr.*) {
        .number => |x| x,
        .dot => context.dot(),
        .symbol => |name| try context.symbol(name),
        .not => |x| @intFromBool(try eval(x, context) == 0),
        .complement => |x| ~try eval(x, context),
        .negate => |x| 0 -% try eval(x, context),
        .binary => |b| {
            const lhs = try eval(b.lhs, context);
            // `DEFINED(x) && x` must not look at `x` if it does not exist.
            switch (b.op) {
                .@"and" => return if (lhs == 0) 0 else @intFromBool(try eval(b.rhs, context) != 0),
                .@"or" => return if (lhs != 0) 1 else @intFromBool(try eval(b.rhs, context) != 0),
                else => {},
            }
            const rhs = try eval(b.rhs, context);
            return switch (b.op) {
                .@"and", .@"or" => unreachable,
                .bit_or => lhs | rhs,
                .bit_xor => lhs ^ rhs,
                .bit_and => lhs & rhs,
                .equal => @intFromBool(lhs == rhs),
                .not_equal => @intFromBool(lhs != rhs),
                .less => @intFromBool(lhs < rhs),
                .greater => @intFromBool(lhs > rhs),
                .less_equal => @intFromBool(lhs <= rhs),
                .greater_equal => @intFromBool(lhs >= rhs),
                .shift_left => if (rhs > 63) 0 else lhs << @intCast(rhs),
                .shift_right => if (rhs > 63) 0 else lhs >> @intCast(rhs),
                .add => lhs +% rhs,
                .subtract => lhs -% rhs,
                .multiply => lhs *% rhs,
                .divide => if (rhs == 0) context.fail("division by zero") else lhs / rhs,
                .remainder => if (rhs == 0) context.fail("division by zero") else lhs % rhs,
            };
        },
        .conditional => |c| if (try eval(c.condition, context) != 0)
            try eval(c.then, context)
        else
            try eval(c.@"else", context),
        .@"align" => |a| {
            const value = if (a.value) |x| try eval(x, context) else context.dot();
            return alignValue(value, try eval(a.alignment, context)) orelse
                context.fail("the alignment is not a power of two");
        },
        .max => |pair| @max(try eval(pair[0], context), try eval(pair[1], context)),
        .min => |pair| @min(try eval(pair[0], context), try eval(pair[1], context)),
        .defined => |name| @intFromBool(context.isDefined(name)),
        .section => |s| try context.section(s.name, s.property),
        .region => |r| try context.region(r.name, r.property),
        .log2 => |x| {
            const value = try eval(x, context);
            return if (value <= 1) 0 else 64 - @as(u64, @clz(value - 1));
        },
        .absolute => |x| try eval(x, context),
        .sizeof_headers => context.headersSize(),
        .max_page_size => context.maxPageSize(),
        .common_page_size => context.commonPageSize(),
    };
}

fn alignValue(value: u64, alignment: u64) ?u64 {
    if (alignment == 0) return value;
    if (!math.isPowerOfTwo(alignment)) return null;
    return (value +% (alignment - 1)) & ~(alignment - 1);
}

pub const Match = struct {
    /// Index in `commands`.
    command: u32,
    /// Index in `statements` of the output section.
    statement: u32,
    /// Index in `patterns` of the statement.
    pattern: u32,
};

/// The first pattern of the script that selects an input section. `file` is null for sections that the
/// linker makes.
pub fn findInput(script: *const Script, file: ?InputFile, section_name: []const u8) ?Match {
    for (script.commands, 0..) |command, i| {
        const section = switch (command) {
            .section => |s| s,
            else => continue,
        };
        for (section.statements, 0..) |statement, j| {
            const input = switch (statement) {
                .input => |x| x,
                else => continue,
            };
            if (!matchesFile(input.file, file)) continue;
            if (isExcluded(input.exclude_files, file)) continue;
            for (input.patterns, 0..) |pattern, k| {
                if (!glob.match(pattern.name, section_name)) continue;
                if (isExcluded(pattern.exclude_files, file)) continue;
                return .{ .command = @intCast(i), .statement = @intCast(j), .pattern = @intCast(k) };
            }
        }
    }
    return null;
}

fn matchesFile(pattern: FilePattern, file: ?InputFile) bool {
    if (pattern.kind == .file and mem.eql(u8, pattern.name, "*")) return true;
    return pattern.matches(file orelse return false);
}

fn isExcluded(patterns: []const FilePattern, file: ?InputFile) bool {
    for (patterns) |pattern| if (matchesFile(pattern, file)) return true;
    return false;
}

const TestContext = struct {
    location: u64 = 0,

    fn dot(c: TestContext) u64 {
        return c.location;
    }
    fn symbol(_: TestContext, name: []const u8) EvalError!u64 {
        return if (mem.eql(u8, name, "base")) 0x1000 else error.InvalidScript;
    }
    fn isDefined(_: TestContext, name: []const u8) bool {
        return mem.eql(u8, name, "base");
    }
    fn section(_: TestContext, _: []const u8, _: Expr.SectionProperty) EvalError!u64 {
        return 0x20;
    }
    fn region(_: TestContext, _: []const u8, property: Expr.RegionProperty) EvalError!u64 {
        return if (property == .origin) 0x20000000 else 0x10000;
    }
    fn headersSize(_: TestContext) u64 {
        return 64;
    }
    fn maxPageSize(_: TestContext) u64 {
        return 0x10000;
    }
    fn commonPageSize(_: TestContext) u64 {
        return 0x1000;
    }
    fn fail(_: TestContext, _: []const u8) error{InvalidScript} {
        return error.InvalidScript;
    }
};

test eval {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, u64 }{
        .{ "1 + 2 * 3", 7 },
        .{ "(1 + 2) * 3", 9 },
        .{ "10 - 2 - 3", 5 },
        .{ "64K", 65536 },
        .{ "2M", 2 << 20 },
        .{ "0x10K", 0x4000 },
        .{ "1 << 4 | 1", 17 },
        .{ "ALIGN(0x1000)", 0x2000 },
        .{ "ALIGN(5, 4)", 8 },
        .{ ". + 1", 0x1235 },
        .{ "base + SIZEOF(.text)", 0x1020 },
        .{ "DEFINED(base) ? 1 : 2", 1 },
        .{ "DEFINED(other) ? other : 2", 2 },
        .{ "MAX(3, 4) == 4 && !(1 > 2)", 1 },
        .{ "~0 & 0xff", 0xff },
        .{ "-1 + 2", 1 },
        .{ "ORIGIN(ram) + LENGTH(ram)", 0x20010000 },
        .{ "LOG2CEIL(0x1001)", 13 },
        .{ "LOG2CEIL(0x1000)", 12 },
        .{ "SEGMENT_START(\"text-segment\", 0x400000)", 0x400000 },
        .{ "DATA_SEGMENT_RELRO_END(16, 0x10001)", 0x20000 },
    }) |case| {
        const source = try arena.allocator().print("x = {s};", .{case[0]});
        var failure: Failure = .{};
        const script = try parse(arena.allocator(), source, null, &failure);
        const value = script.commands[0].assignment.value;
        try std.testing.expectEqual(case[1], try eval(value, TestContext{ .location = 0x1234 }));
    }
}

test "a kernel" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failure: Failure = .{};
    const script = try parse(arena.allocator(),
        \\/* comment */
        \\ENTRY(_start)
        \\STACK_SIZE = 64K;
        \\SECTIONS
        \\{
        \\    . = 0x40080000;
        \\    __image_start = .;
        \\    .text : ALIGN(4096) {
        \\        KEEP(*(.text.boot))
        \\        *(.text .text.*)
        \\        . = ALIGN(8);
        \\    }
        \\    .rodata ALIGN(4K) : AT(ADDR(.rodata) - 0x1000) { *(.rodata*) LONG(0x1234) }
        \\    .bss (NOLOAD) : { __bss_start = .; *(.bss .bss.*) *(COMMON) PROVIDE(__bss_end = .); }
        \\    .ctors : { KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*) EXCLUDE_FILE(*crt*.o) .init_array)) }
        \\    . += STACK_SIZE;
        \\    ASSERT(. < 0x50000000, "too large")
        \\    /DISCARD/ : { *(.comment) *(.note*) }
        \\}
    , null, &failure);
    try std.testing.expectEqualStrings("_start", script.entry.?);
    try std.testing.expect(script.has_sections);
    try std.testing.expectEqual(@as(usize, 10), script.commands.len);

    const boot = script.findInput(.{ .name = "a.o" }, ".text.boot").?;
    try std.testing.expectEqual(@as(u32, 0), boot.statement);
    try std.testing.expectEqual(@as(u32, 1), script.findInput(.{ .name = "a.o" }, ".text.main").?.statement);
    try std.testing.expectEqualStrings(".text", script.commands[boot.command].section.name);
    try std.testing.expect(script.commands[script.findInput(.{ .name = "a.o" }, ".comment").?.command].section.isDiscard());
    try std.testing.expect(script.findInput(.{ .name = "a.o" }, ".data") == null);
    try std.testing.expect(script.findInput(.{ .name = "lib/crt1.o" }, ".init_array") == null);
    try std.testing.expect(script.findInput(.{ .name = "a.o" }, ".init_array") != null);

    const bss = script.commands[script.findInput(.{ .name = "a.o" }, "COMMON").?.command].section;
    try std.testing.expect(bss.no_load);
    try std.testing.expect(bss.statements[3].assignment.provide);
}

test "what is not supported has a line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "\nMEMORY { rom : ORIGIN = 0, SIZE = 1M }",
        "\nPHDRS { text PT_CODE; }",
        "SECTIONS {\n .text : { *(.text) } > rom }",
        "SECTIONS {\n .text : { *(.text) } :text }",
        "\nINCLUDE other.ld",
        "SECTIONS {\n .text : { *(.text)",
        "x = 1;\ny = 08;",
        "x = 1;\ny = 1 +;",
    }) |source| {
        var failure: Failure = .{};
        try std.testing.expectError(error.InvalidScript, parse(arena.allocator(), source, null, &failure));
        try std.testing.expectEqual(@as(u32, 2), failure.line);
    }
}

test "firmware" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const files = struct {
        fn read(_: *anyopaque, _: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
            if (mem.eql(u8, name, "memory.x")) return
                \\MEMORY {
                \\  FLASH (rx) : ORIGIN = 0x08000000, LENGTH = 512K
                \\  RAM (rw!x) : org = 0x20000000 len = 128K
                \\}
                \\INCLUDE inner.x
            ;
            if (mem.eql(u8, name, "inner.x")) return "\n\ninner = 1;";
            return null;
        }
    };
    var unused: u8 = 0;
    const includes: Includes = .{ .context = &unused, .readFn = files.read };
    var failure: Failure = .{};
    const script = try parse(arena.allocator(),
        \\INCLUDE memory.x
        \\REGION_ALIAS("CODE", FLASH)
        \\EXTERN(__reset, __vectors);
        \\PHDRS { text PT_LOAD FILEHDR PHDRS FLAGS(5); stack PT_GNU_STACK; }
        \\_stack = ORIGIN(RAM) + LENGTH(RAM);
        \\SECTIONS {
        \\  .text : SUBALIGN(4) { *libc.a:printf.o(.text) :main.o(.text) *(SORT_NONE(.text)) FILL(0xdeadbe) } > CODE :text =0x90
        \\  .data : { *(SORT_BY_ALIGNMENT(SORT_BY_NAME(.data*))) } > RAM AT > CODE = (1 + 1)
        \\  OVERLAY : AT(0x9000) { .one { *(.one) } .two { *(.two) } } > RAM
        \\}
        \\broken = 1;
    , includes, &failure);
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 2), script.regions.len);
    try testing.expectEqual(@as(?u32, 0), script.findRegion("CODE"));
    try testing.expect(script.regions[0].accepts(.{ .execute = true, .write = true }));
    try testing.expect(!script.regions[1].accepts(.{ .execute = true, .write = true }));
    try testing.expectEqualStrings("__vectors", script.externs[1]);
    try testing.expect(script.headers[0].file_header and script.headers[0].program_headers);
    try testing.expectEqual(@as(u32, 0x6474e551), script.headers[1].type);

    const inner = script.location(script.commands[0].assignment.line);
    try testing.expectEqualStrings("inner.x", inner.file.?);
    try testing.expectEqual(@as(u32, 3), inner.line);
    const last = script.location(script.commands[script.commands.len - 1].assignment.line);
    try testing.expect(last.file == null);
    try testing.expectEqual(@as(u32, 11), last.line);

    const text = script.commands[2].section;
    try testing.expectEqualStrings("CODE", text.region.?);
    try testing.expectEqualStrings("text", text.headers[0]);
    try testing.expectEqualSlices(u8, &.{0x90}, text.fill.?.bytes);
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe }, text.statements[3].fill.bytes);
    try testing.expectEqual(@as(u32, 0), script.findInput(.{ .archive = "lib/libc.a", .name = "printf.o" }, ".text").?.statement);
    try testing.expectEqual(@as(u32, 1), script.findInput(.{ .name = "main.o" }, ".text").?.statement);
    try testing.expectEqual(@as(u32, 2), script.findInput(.{ .archive = "lib/libm.a", .name = "main.o" }, ".text").?.statement);
    try testing.expectEqual(Sort.keep, text.statements[2].input.patterns[0].sort);

    const data = script.commands[3].section;
    try testing.expectEqualStrings("CODE", data.load_region.?);
    try testing.expect(data.fill.? == .value);
    const pattern = data.statements[0].input.patterns[0];
    try testing.expectEqual(Sort.alignment, pattern.sort);
    try testing.expectEqual(Sort.name, pattern.then_sort);

    const two = script.commands[5].section;
    try testing.expectEqual(@as(u32, 1), two.overlay);
    try testing.expect(two.address.?.* == .section);
    try testing.expectEqualStrings("__load_start_one", script.commands[6].assignment.name);
    try testing.expect(script.commands[10].assignment.isDot());
}

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const glob = @import("glob.sig");
