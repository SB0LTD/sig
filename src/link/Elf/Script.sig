//! Linker scripts (`-T`): parser and expressions. `script_layout.sig` applies them.
//!
//! Supported: `ENTRY`, `SECTIONS`, `ASSERT`, `PROVIDE`, `PROVIDE_HIDDEN`, `HIDDEN`, assignments, output
//! sections with an address, `ALIGN`, `NOLOAD` and `AT`, input patterns with `KEEP`, `EXCLUDE_FILE` and
//! the `SORT` family, `COMMON`, `BYTE`, `SHORT`, `LONG`, `QUAD`, `/DISCARD/`. Everything else is refused
//! with the line it is on.

entry: ?[]const u8 = null,
/// Top-level assignments and assertions, and what is inside of `SECTIONS`, in the order of the file.
commands: []const Command = &.{},
has_sections: bool = false,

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
    line: usize,

    pub fn isDot(a: Assignment) bool {
        return mem.eql(u8, a.name, ".");
    }
};

pub const Assertion = struct {
    condition: *const Expr,
    message: []const u8,
    line: usize,
};

pub const OutputSection = struct {
    name: []const u8,
    address: ?*const Expr = null,
    load_address: ?*const Expr = null,
    alignment: ?*const Expr = null,
    no_load: bool = false,
    statements: []const Statement = &.{},
    line: usize,

    pub fn isDiscard(section: OutputSection) bool {
        return mem.eql(u8, section.name, "/DISCARD/");
    }
};

pub const Statement = union(enum) {
    assignment: Assignment,
    assertion: Assertion,
    input: Input,
    data: Data,
};

pub const Data = struct {
    size: u4,
    value: *const Expr,
    line: usize,
};

pub const Input = struct {
    file: []const u8,
    exclude_files: []const []const u8,
    patterns: []const Pattern,
    keep: bool,
};

pub const Sort = enum { none, name, alignment, init_priority };

pub const Pattern = struct {
    name: []const u8,
    exclude_files: []const []const u8 = &.{},
    sort: Sort = .none,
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
    sizeof_headers,
    max_page_size,
    common_page_size,

    pub const SectionProperty = enum { address, load_address, size, alignment };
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
    line: usize = 0,
    message: []const u8 = "",
    /// What the message is about, if anything.
    subject: []const u8 = "",
};

const Script = @This();

/// Everything is allocated with `arena`; `source` must outlive the result.
pub fn parse(arena: Allocator, source: []const u8, failure: *Failure) error{ InvalidScript, OutOfMemory }!Script {
    var p: Parser = .{ .arena = arena, .source = source, .failure = failure };
    var script: Script = .{};
    var commands: std.ArrayList(Command) = .empty;
    while (!try p.atEnd()) {
        if (try p.eat(";")) continue;
        const start = p;
        const word = try p.name();
        if (mem.eql(u8, word, "ENTRY")) {
            try p.expect("(");
            script.entry = try p.name();
            try p.expect(")");
        } else if (mem.eql(u8, word, "SECTIONS")) {
            script.has_sections = true;
            try p.expect("{");
            while (!try p.eat("}")) {
                if (try p.eat(";")) continue;
                if (try p.assignmentOrAssertion()) |x| {
                    try commands.append(arena, switch (x) {
                        .assignment => |a| .{ .assignment = a },
                        .assertion => |a| .{ .assertion = a },
                    });
                    continue;
                }
                const section_start = p;
                const name = try p.name();
                if (mem.eql(u8, name, "ENTRY")) {
                    try p.expect("(");
                    script.entry = try p.name();
                    try p.expect(")");
                    continue;
                }
                if (mem.eql(u8, name, "OVERLAY") or mem.eql(u8, name, "INCLUDE"))
                    return section_start.fail("this command is not supported", name);
                try commands.append(arena, .{ .section = try p.outputSection(name) });
            }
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
        } else {
            p = start;
            const x = (try p.assignmentOrAssertion()) orelse
                return p.fail("this command is not supported", word);
            try commands.append(arena, switch (x) {
                .assignment => |a| .{ .assignment = a },
                .assertion => |a| .{ .assertion = a },
            });
        }
    }
    script.commands = commands.items;
    return script;
}

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    pos: usize = 0,
    failure: *Failure,

    const Error = error{ InvalidScript, OutOfMemory };

    fn line(p: Parser) usize {
        return 1 + mem.countScalar(u8, p.source[0..@min(p.pos, p.source.len)], '\n');
    }

    fn fail(p: Parser, message: []const u8, subject: []const u8) error{InvalidScript} {
        p.failure.* = .{ .line = p.line(), .message = message, .subject = subject };
        return error.InvalidScript;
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
                try p.expect("(");
                result.alignment = try p.expression();
                try p.expect(")");
            } else if (try p.eatWord("AT")) {
                try p.expect("(");
                result.load_address = try p.expression();
                try p.expect(")");
            } else return p.fail("this attribute of an output section is not supported", section_name);
        }

        var statements: std.ArrayList(Statement) = .empty;
        while (!try p.eat("}")) {
            if (try p.atEnd()) return p.fail("expected", "}");
            if (try p.eat(";")) continue;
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
            for ([_][]const u8{ "FILL", "CREATE_OBJECT_SYMBOLS", "CONSTRUCTORS", "ASCIZ", "INCLUDE" }) |word| {
                if (try p.eatWord(word)) return p.fail("this command is not supported", word);
            }
            try statements.append(p.arena, .{ .input = try p.inputPattern() });
        }
        try p.skipSpace();
        if (p.pos < p.source.len) switch (p.source[p.pos]) {
            '>' => return p.fail("memory regions are not supported", section_name),
            ':' => return p.fail("program headers in linker scripts are not supported", section_name),
            '=' => return p.fail("fill values are not supported", section_name),
            else => {},
        };
        result.statements = statements.items;
        return result;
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

    fn fileList(p: *Parser) Error![]const []const u8 {
        try p.expect("(");
        var list: std.ArrayList([]const u8) = .empty;
        while (!try p.eat(")")) try list.append(p.arena, try p.name());
        return list.items;
    }

    fn inputPattern(p: *Parser) Error!Input {
        var result: Input = .{ .file = undefined, .exclude_files = &.{}, .patterns = &.{}, .keep = false };
        if (try p.eatWord("EXCLUDE_FILE")) result.exclude_files = try p.fileList();
        if (try p.eatWord("SORT") or try p.eatWord("SORT_BY_NAME")) return p.fail("sorted file names are not supported", "");
        result.file = try p.name();
        if (try p.peekIs(":")) return p.fail("patterns with an archive name are not supported", result.file);
        if (!try p.peekIs("(")) return p.fail("expected a list of input sections after", result.file);
        try p.expect("(");

        var patterns: std.ArrayList(Pattern) = .empty;
        var exclude_files: []const []const u8 = &.{};
        while (!try p.eat(")")) {
            if (try p.eatWord("EXCLUDE_FILE")) {
                exclude_files = try p.fileList();
                continue;
            }
            const sort: Sort = if (try p.eatWord("SORT_BY_INIT_PRIORITY"))
                .init_priority
            else if (try p.eatWord("SORT_BY_ALIGNMENT"))
                .alignment
            else if (try p.eatWord("SORT_BY_NAME") or try p.eatWord("SORT"))
                .name
            else {
                if (try p.eatWord("SORT_NONE")) return p.fail("SORT_NONE is not supported", "");
                try patterns.append(p.arena, .{ .name = try p.name(), .exclude_files = exclude_files });
                exclude_files = &.{};
                continue;
            };
            try p.expect("(");
            while (!try p.eat(")")) {
                if (try p.peekIs("SORT")) return p.fail("nested sorting is not supported", "");
                if (try p.eatWord("EXCLUDE_FILE")) {
                    exclude_files = try p.fileList();
                    continue;
                }
                try patterns.append(p.arena, .{ .name = try p.name(), .exclude_files = exclude_files, .sort = sort });
            }
            exclude_files = &.{};
        }
        result.patterns = patterns.items;
        return result;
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
            .ABSOLUTE, .DATA_SEGMENT_END => (try p.expression()).*,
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
/// `section(name, property) EvalError!u64`, `headersSize() u64`, `maxPageSize() u64`,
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

/// The first pattern of the script that selects an input section. `file_name` is null for sections
/// that the linker makes.
pub fn findInput(script: *const Script, file_name: ?[]const u8, section_name: []const u8) ?Match {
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
            if (!matchesFile(input.file, file_name)) continue;
            if (isExcluded(input.exclude_files, file_name)) continue;
            for (input.patterns, 0..) |pattern, k| {
                if (!glob.match(pattern.name, section_name)) continue;
                if (isExcluded(pattern.exclude_files, file_name)) continue;
                return .{ .command = @intCast(i), .statement = @intCast(j), .pattern = @intCast(k) };
            }
        }
    }
    return null;
}

fn matchesFile(pattern: []const u8, file_name: ?[]const u8) bool {
    if (mem.eql(u8, pattern, "*")) return true;
    const name = file_name orelse return false;
    return glob.match(pattern, name) or glob.match(pattern, std.fs.path.basename(name));
}

fn isExcluded(patterns: []const []const u8, file_name: ?[]const u8) bool {
    for (patterns) |pattern| if (matchesFile(pattern, file_name)) return true;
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
    }) |case| {
        const source = try arena.allocator().print("x = {s};", .{case[0]});
        var failure: Failure = .{};
        const script = try parse(arena.allocator(), source, &failure);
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
    , &failure);
    try std.testing.expectEqualStrings("_start", script.entry.?);
    try std.testing.expect(script.has_sections);
    try std.testing.expectEqual(@as(usize, 10), script.commands.len);

    const boot = script.findInput("a.o", ".text.boot").?;
    try std.testing.expectEqual(@as(u32, 0), boot.statement);
    try std.testing.expectEqual(@as(u32, 1), script.findInput("a.o", ".text.main").?.statement);
    try std.testing.expectEqualStrings(".text", script.commands[boot.command].section.name);
    try std.testing.expect(script.commands[script.findInput("a.o", ".comment").?.command].section.isDiscard());
    try std.testing.expect(script.findInput("a.o", ".data") == null);
    try std.testing.expect(script.findInput("lib/crt1.o", ".init_array") == null);
    try std.testing.expect(script.findInput("a.o", ".init_array") != null);

    const bss = script.commands[script.findInput("a.o", "COMMON").?.command].section;
    try std.testing.expect(bss.no_load);
    try std.testing.expect(bss.statements[3].assignment.provide);
}

test "what is not supported has a line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "\nMEMORY { rom : ORIGIN = 0, LENGTH = 1M }",
        "\nPHDRS { text PT_LOAD; }",
        "SECTIONS {\n .text : { *(.text) } > rom }",
        "SECTIONS {\n .text : { *(.text) } =0x90 }",
        "SECTIONS {\n .text : { *(.text)",
        "x = 1;\ny = 08;",
        "x = 1;\ny = 1 +;",
    }) |source| {
        var failure: Failure = .{};
        try std.testing.expectError(error.InvalidScript, parse(arena.allocator(), source, &failure));
        try std.testing.expectEqual(@as(usize, 2), failure.line);
    }
}

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const glob = @import("glob.sig");
