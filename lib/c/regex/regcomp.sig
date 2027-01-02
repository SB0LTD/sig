//! regcomp() and regfree(), after TRE. See tre.sig for its copyright.

const std = @import("std");
const builtin = @import("builtin");
const tre = @import("tre.sig");
const Arena = tre.Arena;
const Assertions = tre.Assertions;
const Class = tre.Class;
const List = tre.List;
const Submatch = tre.Submatch;
const Tnfa = tre.Tnfa;
const Transition = tre.Transition;
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&regcomp, "regcomp");
        symbol(&regfree, "regfree");
    }
}

const Error = error{
    OutOfMemory,
    BadPattern,
    CollatingElement,
    CharacterClass,
    Escape,
    BackReference,
    Bracket,
    Parenthesis,
    Brace,
    BadBrace,
    Range,
    BadRepetition,
};

const max_repetitions = 255;
const max_class_name = 14;
const max_int = std.math.maxInt(c_int);

/// This keeps positions, submatches and tags far from an overflow before repetitions are expanded.
/// Later ones are checked.
const max_pattern = 1024000;
const max_tasks = 4 * max_pattern;

/// A node of the syntax tree.
const Node = struct {
    data: Data,
    submatch: ?u32 = null,
    /// In this node and below.
    num_submatches: u32 = 0,
    num_tags: u32 = 0,
    /// Whether it can match the empty string.
    nullable: bool = false,
    /// What the characters that it matches first and last can be.
    first: []const Position = &.{},
    last: []const Position = &.{},

    const Data = union(enum) {
        empty,
        /// Some `Assertions`.
        assertion: u32,
        tag: u32,
        backref: Backref,
        chars: Chars,
        /// Of more than two parts, all but the last are on the left.
        catenation: [2]*Node,
        alternation: [2]*Node,
        repetition: Repetition,
    };

    /// Each leaf that matches something has a position, which becomes a state of the automaton.
    const Backref = struct { number: u32, position: u32 };

    const Chars = struct {
        min: u32,
        max: u32,
        position: u32,
        class: Class = 0,
        neg_classes: []const Class = &.{},
    };

    const Repetition = struct { arg: *Node, min: u32, max: ?u32 };
};

const Position = struct {
    position: u32,
    min: u32,
    max: u32,
    tags: []const u32 = &.{},
    assertions: u32 = 0,
    class: Class = 0,
    neg_classes: []const Class = &.{},
    backref: ?u32 = null,
};

fn newNode(arena: *Arena, data: Node.Data) Error!*Node {
    return arena.create(Node{ .data = data });
}

fn newCatenation(arena: *Arena, left_or_null: ?*Node, right: *Node) Error!*Node {
    const left = left_or_null orelse return right;
    const node = try newNode(arena, .{ .catenation = .{ left, right } });
    node.num_submatches = left.num_submatches + right.num_submatches;
    return node;
}

fn newAlternation(arena: *Arena, left_or_null: ?*Node, right: *Node) Error!*Node {
    const left = left_or_null orelse return right;
    const node = try newNode(arena, .{ .alternation = .{ left, right } });
    node.num_submatches = left.num_submatches + right.num_submatches;
    return node;
}

fn newRepetition(arena: *Arena, arg: *Node, min: u32, max: ?u32) Error!*Node {
    const node = try newNode(arena, .{ .repetition = .{ .arg = arg, .min = min, .max = max } });
    node.num_submatches = arg.num_submatches;
    return node;
}

/// Basic expressions:
///   Regex  =  Branch | '^' | '$' | '^$' | '^' Branch | Branch '$' | '^' Branch '$'
///   Branch =  Atom | Branch Atom
///   Atom   =  char | quoted_char | '.' | Bracket | Atom Dup | '\(' Branch '\)' | back_ref
///   Dup    =  '*' | '\{' Count '\}' | '\{' Count ',\}' | '\{' Count ',' Count '\}'
/// ('^' at the start and '$' at the end of a subexpression may be anchors or literals.)
///
/// Extended expressions:
///   Regex  =  Branch | Regex '|' Branch
///   Branch =  Atom | Branch Atom
///   Atom   =  char | quoted_char | '.' | Bracket | Atom Dup | '(' Regex ')' | '^' | '$'
///   Dup    =  '*' | '+' | '?' | '{' Count '}' | '{' Count ',}' | '{' Count ',' Count '}'
/// (a*+?, ^*, $+, \X, {, and (|a) are not specified.)
const Parser = struct {
    /// For the tree.
    arena: *Arena,
    /// For what the automaton will use too.
    result_arena: *Arena,
    cflags: c_int,
    /// What is next.
    s: [*:0]const u8,
    /// Where the current branch starts.
    start: [*:0]const u8,
    num_submatches: u32 = 1,
    num_positions: u32 = 0,
    max_backref: u32 = 0,
    groups: List(Group, max_pattern) = .{},

    /// What is around a subexpression.
    const Group = struct { alternatives: ?*Node, branch: ?*Node, submatch: u32 };

    fn isExtended(p: *const Parser) bool {
        return p.cflags & tre.EXTENDED != 0;
    }

    fn nextPosition(p: *Parser) u32 {
        defer p.num_positions += 1;
        return p.num_positions;
    }

    /// Whether `char` comes next as an operator, which needs a backslash in a basic expression.
    fn atOperator(p: *const Parser, char: u8) bool {
        return if (p.isExtended()) p.s[0] == char else p.s[0] == '\\' and p.s[1] == char;
    }

    fn skipOperator(p: *Parser) void {
        p.s += @as(usize, if (p.isExtended()) 1 else 2);
    }

    fn parse(p: *Parser) Error!*Node {
        defer p.groups.deinit();
        var alternatives: ?*Node = null;
        var branch: ?*Node = null;
        var submatch: u32 = 0;
        while (true) {
            if (p.atOperator('(')) {
                try p.groups.append(.{ .alternatives = alternatives, .branch = branch, .submatch = submatch });
                alternatives = null;
                branch = null;
                submatch = p.num_submatches;
                p.num_submatches += 1;
                p.skipOperator();
                p.start = p.s;
                continue;
            }
            var node = if (p.atClose()) try newNode(p.arena, .empty) else try p.parseAtom();

            // Once more for each subexpression that ends here, for it is an atom of the one around it.
            while (true) {
                node = try p.parseRepetitions(node);
                branch = try newCatenation(p.arena, branch, node);
                const at_alternative = p.atOperator('|');
                if (!at_alternative and !p.atClose() and p.s[0] != 0) break;

                // Empty branches as in (), (|a) and (a|) are not specified. They match the empty string.
                alternatives = try newAlternation(p.arena, alternatives, branch.?);
                branch = null;
                if (at_alternative) {
                    p.skipOperator();
                    p.start = p.s;
                    break;
                }
                const at_end = p.s[0] == 0;
                if (!at_end) p.skipOperator();
                node = try p.markSubmatch(alternatives.?, submatch);
                const group = p.groups.pop() orelse return if (at_end) node else error.Parenthesis;
                if (at_end) return error.Parenthesis;
                alternatives = group.alternatives;
                branch = group.branch;
                submatch = group.submatch;
            }
        }
    }

    /// In an extended expression, a parenthesis that closes nothing is a literal.
    fn atClose(p: *const Parser) bool {
        return p.atOperator(')') and (!p.isExtended() or p.groups.len != 0);
    }

    fn markSubmatch(p: *Parser, node: *Node, submatch: u32) Error!*Node {
        var result = node;
        if (node.submatch != null) {
            result = try newCatenation(p.arena, try newNode(p.arena, .empty), node);
        }
        result.submatch = submatch;
        result.num_submatches += 1;
        return result;
    }

    fn parseRepetitions(p: *Parser, atom: *Node) Error!*Node {
        var node = atom;
        while (true) {
            // `\+` and `\?` in basic expressions are an extension.
            switch (p.s[0]) {
                '*' => {},
                '+', '?', '{' => if (!p.isExtended()) return node,
                '\\' => {
                    if (p.isExtended()) return node;
                    switch (p.s[1]) {
                        '+', '?', '{' => p.s += 1,
                        else => return node,
                    }
                },
                else => return node,
            }
            // In "^*" at the start of a basic expression the star is a literal.
            if (!p.isExtended() and p.s == p.start + 1 and p.start[0] == '^') return node;

            // Several repetitions in a row are not specified, but (a+)+ has to work, so a++ may as well.
            var min: u32 = 0;
            var max: ?u32 = null;
            const operator = p.s[0];
            p.s += 1;
            switch (operator) {
                '{' => {
                    min = p.parseCount() orelse return error.BadBrace;
                    max = min;
                    if (p.s[0] == ',') {
                        p.s += 1;
                        max = p.parseCount();
                    }
                    if (min > max_repetitions) return error.BadBrace;
                    if (max) |limit| if (limit < min or limit > max_repetitions) return error.BadBrace;
                    if (!p.atOperator('}')) return error.BadBrace;
                    p.skipOperator();
                },
                '+' => min = 1,
                '?' => max = 1,
                else => {},
            }
            node = if (max == 0) try newNode(p.arena, .empty) else try newRepetition(p.arena, node, min, max);
        }
    }

    fn parseCount(p: *Parser) ?u32 {
        if (!std.ascii.isDigit(p.s[0])) return null;
        var count: u32 = 0;
        while (std.ascii.isDigit(p.s[0]) and count <= max_repetitions) : (p.s += 1) {
            count = (10 * count) + (p.s[0] - '0');
        }
        return count;
    }

    fn newChars(p: *Parser, min: u32, max: u32, position: u32) Error!*Node {
        return newNode(p.arena, .{ .chars = .{ .min = min, .max = max, .position = position } });
    }

    fn parseAtom(p: *Parser) Error!*Node {
        const extended = p.isExtended();
        switch (p.s[0]) {
            '[' => {
                p.s += 1;
                return p.parseBracket();
            },
            '\\' => return p.parseEscape(),
            '.' => {
                p.s += 1;
                const first = p.nextPosition();
                if (p.cflags & tre.NEWLINE == 0) return p.newChars(0, tre.max_char, first);
                const before = try p.newChars(0, '\n' - 1, first);
                const after = try p.newChars('\n' + 1, tre.max_char, p.nextPosition());
                return newAlternation(p.arena, before, after);
            },
            // This is special everywhere in extended expressions, and at the start of basic ones.
            '^' => if (extended or p.s == p.start) {
                p.s += 1;
                return newNode(p.arena, .{ .assertion = Assertions.line_start });
            },
            // This is special everywhere in extended expressions, and at the end of a basic subexpression.
            '$' => if (extended or p.s[1] == 0 or (p.s[1] == '\\' and (p.s[2] == ')' or p.s[2] == '|'))) {
                p.s += 1;
                return newNode(p.arena, .{ .assertion = Assertions.line_end });
            },
            '*', '{', '+', '?' => if (extended) return error.BadRepetition,
            '|' => if (extended) return newNode(p.arena, .empty),
            0 => return newNode(p.arena, .empty),
            else => {},
        }
        return p.parseLiteral();
    }

    fn parseLiteral(p: *Parser) Error!*Node {
        var wc: std.c.wchar_t = undefined;
        const len = tre.mbtowc(&wc, p.s, std.math.maxInt(usize));
        if (len < 0) return error.BadPattern;
        p.s += @intCast(len);
        const char: u32 = @bitCast(wc);
        const position = p.nextPosition();
        if (p.cflags & tre.ICASE != 0 and (std.c.iswupper(char) != 0 or std.c.iswlower(char) != 0)) {
            // More than two cases of a character are not supported.
            const upper = tre.towupper(char);
            const lower = tre.towlower(char);
            return newAlternation(p.arena, try p.newChars(upper, upper, position), try p.newChars(lower, lower, position));
        }
        return p.newChars(char, char, position);
    }

    fn parseEscape(p: *Parser) Error!*Node {
        const char = p.s[1];
        // What these stand for is a single atom.
        const expansion: ?[*:0]const u8 = switch (char) {
            't' => "\t",
            'n' => "\n",
            'r' => "\r",
            'f' => "\x0c",
            'a' => "\x07",
            'e' => "\x1b",
            'w' => "[[:alnum:]_]",
            'W' => "[^[:alnum:]_]",
            's' => "[[:space:]]",
            'S' => "[^[:space:]]",
            'd' => "[[:digit:]]",
            'D' => "[^[:digit:]]",
            else => null,
        };
        if (expansion) |text| {
            const end = p.s + 2;
            p.s = text;
            defer p.s = end;
            if (text[0] != '[') return p.parseLiteral();
            p.s += 1;
            return p.parseBracket();
        }

        const extended = p.isExtended();
        switch (char) {
            0 => return error.Escape,
            'b', 'B', '<', '>' => {
                p.s += 2;
                return newNode(p.arena, .{ .assertion = switch (char) {
                    'b' => Assertions.word_boundary,
                    'B' => Assertions.no_word_boundary,
                    '<' => Assertions.word_start,
                    else => Assertions.word_end,
                } });
            },
            'x' => {
                p.s += 2;
                const in_braces = p.s[0] == '{';
                if (in_braces) p.s += 1;
                const max_digits: usize = if (in_braces) 8 else 2;
                var value: u32 = 0;
                for (0..max_digits) |_| {
                    if (value > tre.max_char) break;
                    const digit = std.fmt.charToDigit(p.s[0], 16) catch break;
                    value = (16 * value) + digit;
                    p.s += 1;
                }
                if (in_braces) {
                    if (p.s[0] != '}') return error.Brace;
                    p.s += 1;
                }
                return p.newChars(value, value, p.nextPosition());
            },
            // In a basic expression these are repetitions, here of nothing.
            '{', '+', '?' => if (!extended) return error.BadRepetition,
            // An alternative to nothing. This leaves the operator for later.
            '|' => if (!extended) return newNode(p.arena, .empty),
            '1'...'9' => if (!extended) {
                p.s += 2;
                const number = char - '0';
                p.max_backref = @max(p.max_backref, number);
                return newNode(p.arena, .{ .backref = .{ .number = number, .position = p.nextPosition() } });
            },
            else => {},
        }
        // Other characters with a backslash are literals, which is an extension.
        p.s += 1;
        return p.parseLiteral();
    }

    const Ranges = List(Node.Chars, 1 << 15);

    fn parseBracket(p: *Parser) Error!*Node {
        // All alternatives have the same position.
        const position = p.nextPosition();
        const negate = p.s[0] == '^';
        if (negate) p.s += 1;

        var ranges: Ranges = .{};
        defer ranges.deinit();
        var neg_classes_buf: [64]Class = undefined;
        const num_neg_classes = try p.parseBracketTerms(&ranges, if (negate) &neg_classes_buf else null);

        var node: ?*Node = null;
        if (!negate) {
            for (ranges.items()) |range| {
                var chars = range;
                chars.position = position;
                node = try newAlternation(p.arena, node, try newNode(p.arena, .{ .chars = chars }));
            }
            return node.?;
        }

        // POSIX wants that no kind of non-matching list matches newlines, with that flag.
        if (p.cflags & tre.NEWLINE != 0) try ranges.append(.{ .min = '\n', .max = '\n', .position = position });
        std.mem.sortUnstable(Node.Chars, ranges.items(), {}, rangeLessThan);
        // Go on behind the last one.
        try ranges.append(.{ .min = tre.max_char + 1, .max = tre.max_char + 1, .position = position });

        const neg_classes = try p.result_arena.dupe(Class, neg_classes_buf[0..num_neg_classes]);
        var min: u32 = 0;
        for (ranges.items()) |range| {
            if (range.min > min) {
                const gap: Node.Chars = .{ .min = min, .max = range.min - 1, .position = position, .neg_classes = neg_classes };
                node = try newAlternation(p.arena, node, try newNode(p.arena, .{ .chars = gap }));
            }
            min = @max(min, range.max + 1);
        }
        // If nothing is left, this is a range without characters.
        return node orelse p.newChars(1, 0, position);
    }

    fn rangeLessThan(_: void, a: Node.Chars, b: Node.Chars) bool {
        return a.min < b.min;
    }

    /// List    =  Term | List Term, and then ']'
    /// Term    =  Char | Range | Chclass | Eqclass
    /// Range   =  Char '-' Char | Char '-' '-'
    /// Char    =  Coll | coll_single
    /// Meta    =  ']' | '-'
    /// Coll    =  '[.' coll_single '.]' | '[.' coll_multi '.]' | '[.' Meta '.]'
    /// Eqclass =  '[=' coll_single '=]' | '[=' coll_multi '=]'
    /// Chclass =  '[:' class ':]'
    /// A coll_single is any character, but '-' only at either end, ']' only at the start, and '^'
    /// anywhere else.
    ///
    /// Without `neg_classes` the classes go into `ranges` too. Returns how many of `neg_classes` are used.
    fn parseBracketTerms(p: *Parser, ranges: *Ranges, neg_classes: ?*[64]Class) Error!usize {
        const start = p.s;
        var num_neg_classes: usize = 0;
        while (true) {
            const s = p.s;
            var wc: std.c.wchar_t = undefined;
            var len = tre.mbtowc(&wc, s, std.math.maxInt(usize));
            if (len <= 0) return if (s[0] != 0) error.BadPattern else error.Bracket;
            if (s[0] == ']' and s != start) {
                p.s += 1;
                return num_neg_classes;
            }
            // [a-z--@] is an extension, for [a-z] or [--@].
            if (s[0] == '-' and s != start and s[1] != ']' and (s[1] != '-' or s[2] == ']')) return error.Range;
            // Collating symbols and equivalence classes are not supported.
            if (s[0] == '[' and (s[1] == '.' or s[1] == '=')) return error.CollatingElement;

            if (s[0] == '[' and s[1] == ':') {
                const class = try p.parseClass();
                if (neg_classes) |classes| {
                    if (num_neg_classes == classes.len) return error.OutOfMemory;
                    classes[num_neg_classes] = class;
                    num_neg_classes += 1;
                } else {
                    try ranges.append(.{ .min = 0, .max = tre.max_char, .position = 0, .class = class });
                }
                continue;
            }

            const min: u32 = @bitCast(wc);
            var max = min;
            p.s += @intCast(len);
            if (p.s[0] == '-' and p.s[1] != ']') {
                p.s += 1;
                len = tre.mbtowc(&wc, p.s, std.math.maxInt(usize));
                if (len <= 0) return error.Range;
                max = @bitCast(wc);
                if (min > max) return error.Range;
                p.s += @intCast(len);
            }
            try ranges.append(.{ .min = min, .max = max, .position = 0 });
            // POSIX seems to want negation before the other case is added, but most implementations do it
            // in this order, and the right one would need a better representation of sets.
            if (p.cflags & tre.ICASE != 0) try addOtherCase(ranges, min, max);
        }
    }

    fn parseClass(p: *Parser) Error!Class {
        const name = p.s + 2;
        var buf: [max_class_name + 1]u8 = undefined;
        var len: usize = 0;
        while (name[len] != ':') : (len += 1) {
            if (name[len] == 0 or len + 1 == max_class_name) return error.CharacterClass;
            buf[len] = name[len];
        }
        buf[len] = 0;
        const class = tre.wctype(@ptrCast(&buf));
        if (class == 0 or name[len + 1] != ']') return error.CharacterClass;
        p.s = name + len + 2;
        return class;
    }

    /// Assumes that no character is both upper and lower case, and that each has one other case.
    fn addOtherCase(ranges: *Ranges, min: u32, max: u32) Error!void {
        var char = min;
        while (char <= max) {
            const convert = if (std.c.iswlower(char) != 0)
                &tre.towupper
            else if (std.c.iswupper(char) != 0)
                &tre.towlower
            else {
                char += 1;
                continue;
            };
            const first = convert(char);
            var end = first + 1;
            char += 1;
            while (char <= max and convert(char) == end) {
                char += 1;
                end += 1;
            }
            try ranges.append(.{ .min = first, .max = end - 1, .position = 0 });
        }
    }
};

/// Adds tags to the tree where they are needed to find the submatches.
const Tagger = struct {
    arena: *Arena,
    /// Null in a first pass, which only counts the tags.
    tnfa: ?*Tnfa,
    tasks: List(Task, max_tasks) = .{},

    /// Starts (2 * submatch) and ends (2 * submatch + 1) that the next tag will stand for.
    ends: []u32,
    ends_start: usize = 0,
    ends_len: usize = 0,
    /// The submatches around the current node.
    parents: []u32,
    num_parents: usize = 0,

    /// The tag that will be added next, and the one after it.
    tag: u32 = 0,
    next_tag: u32 = 1,
    num_tags: u32 = 0,
    direction: tre.Direction = .minimize,

    const Task = union(enum) {
        visit: *Node,
        end_submatch: u32,
        after_repetition: struct { node: *Node, arg: *Node, added: bool },
        after_left: struct { next_tag: u32, reserved: ?u32 },
        after_catenation: struct { node: *Node, children: [2]*Node },
        between_alternatives,
        after_alternation: struct {
            node: *Node,
            children: [2]*Node,
            tags: [2]u32,
            ends_start: usize,
            added: bool,
        },
    };

    /// Returns the number of tags.
    fn run(arena: *Arena, tree: *Node, num_submatches: u32, tnfa: ?*Tnfa) Error!u32 {
        var t: Tagger = .{
            .arena = arena,
            .tnfa = tnfa,
            .ends = try arena.alloc(u32, 2 * @as(usize, num_submatches)),
            .parents = try arena.alloc(u32, num_submatches),
        };
        defer t.tasks.deinit();
        try t.tasks.append(.{ .visit = tree });
        while (t.tasks.pop()) |task| switch (task) {
            .visit => |node| try t.visit(node),
            .end_submatch => |submatch| {
                t.addEnd((2 * submatch) + 1);
                t.num_parents -= 1;
            },
            .after_repetition => |after| {
                if (tnfa == null) after.node.num_tags = after.arg.num_tags + @intFromBool(after.added);
                t.direction = .maximize;
            },
            .after_left => |after| {
                t.next_tag = after.next_tag;
                if (after.reserved) |tag| t.tag = tag;
            },
            .after_catenation => |after| if (tnfa == null) {
                after.node.num_tags = after.children[0].num_tags + after.children[1].num_tags;
            },
            // The right side does not see what the left side has left over.
            .between_alternatives => t.ends_start = t.ends_len,
            .after_alternation => |after| {
                const node = after.node;
                const has_submatches = node.num_submatches > 0;
                if (tnfa == null) {
                    node.num_tags = after.children[0].num_tags + after.children[1].num_tags +
                        @intFromBool(after.added) + @as(u32, if (has_submatches) 2 else 0);
                }
                t.ends_start = after.ends_start;
                // Tags behind both sides, with the lower one on the left, make the left side win.
                if (has_submatches) {
                    if (tnfa) |result| {
                        for (after.children, after.tags) |child, tag| {
                            const copy = try moveDown(arena, child);
                            child.data = .{ .catenation = .{ copy, try newNode(arena, .{ .tag = tag }) } };
                            result.directions[tag] = .maximize;
                        }
                    }
                    t.num_tags += 2;
                }
                t.direction = .maximize;
            },
        };
        if (tnfa) |result| t.useTag(result);
        return t.num_tags;
    }

    fn visit(t: *Tagger, node: *Node) Error!void {
        if (node.submatch) |submatch| {
            t.addEnd(2 * submatch);
            if (t.tnfa) |tnfa| {
                tnfa.submatches[submatch].parents = try tnfa.arena.dupe(u32, t.parents[0..t.num_parents]);
            }
            try t.tasks.append(.{ .end_submatch = submatch });
        }
        const need_tag = t.ends_len > t.ends_start;
        switch (node.data) {
            .empty, .assertion, .tag => {},
            .backref, .chars => if (need_tag) {
                if (t.tnfa == null) node.num_tags = 1;
                try t.addTag(node);
            },
            .catenation => |parts| {
                const children = parts;
                try t.tasks.append(.{ .after_catenation = .{ .node = node, .children = children } });
                try t.tasks.append(.{ .visit = children[1] });
                const next_tag = t.next_tag + children[0].num_tags;
                var reserved: ?u32 = null;
                if (children[0].num_tags > 0 and children[1].num_tags > 0) {
                    // The right side gets the next tag.
                    reserved = t.next_tag;
                    t.next_tag += 1;
                }
                try t.tasks.append(.{ .after_left = .{ .next_tag = next_tag, .reserved = reserved } });
                try t.tasks.append(.{ .visit = children[0] });
            },
            .repetition => |repetition| {
                const arg = repetition.arg;
                try t.tasks.append(.{ .after_repetition = .{ .node = node, .arg = arg, .added = need_tag } });
                try t.tasks.append(.{ .visit = arg });
                if (need_tag) try t.addTag(node);
                t.direction = .minimize;
            },
            .alternation => |sides| {
                const children = sides;
                try t.tasks.append(.{ .after_alternation = .{
                    .node = node,
                    .children = children,
                    .tags = if (need_tag) .{ t.next_tag, t.next_tag + 1 } else .{ t.tag, t.next_tag },
                    .ends_start = t.ends_start,
                    .added = need_tag,
                } });
                try t.tasks.append(.{ .visit = children[1] });
                try t.tasks.append(.between_alternatives);
                try t.tasks.append(.{ .visit = children[0] });
                if (need_tag) try t.addTag(node);
                if (node.num_submatches > 0) {
                    // The next two tags are for the ends of both sides.
                    t.tag = t.next_tag + 1;
                    t.next_tag += 2;
                }
            },
        }
        if (node.submatch) |submatch| {
            t.parents[t.num_parents] = submatch;
            t.num_parents += 1;
        }
    }

    fn addEnd(t: *Tagger, end: u32) void {
        t.ends[t.ends_len] = end;
        t.ends_len += 1;
    }

    /// Makes what is waiting in `ends` use the current tag.
    fn useTag(t: *Tagger, tnfa: *Tnfa) void {
        for (t.ends[t.ends_start..t.ends_len]) |end| {
            const submatch = &tnfa.submatches[end / 2];
            if (end % 2 == 0) submatch.start_tag = t.tag else submatch.end_tag = t.tag;
        }
        t.ends_len = t.ends_start;
    }

    /// Adds the current tag before the node.
    fn addTag(t: *Tagger, node: *Node) Error!void {
        if (t.tnfa) |tnfa| {
            const copy = try moveDown(t.arena, node);
            node.data = .{ .catenation = .{ try newNode(t.arena, .{ .tag = t.tag }), copy } };
            tnfa.directions[t.tag] = t.direction;
            t.useTag(tnfa);
        }
        t.ends_len = t.ends_start;
        t.tag = t.next_tag;
        t.num_tags += 1;
        t.next_tag += 1;
    }

    /// A new node with what is in this one, so that this one can become its parent.
    fn moveDown(arena: *Arena, node: *const Node) Error!*Node {
        const data = node.data;
        return newNode(arena, data);
    }
};

fn addPositions(a: u32, b: u32) Error!u32 {
    const sum = @as(u64, a) + b;
    return if (sum > max_int) error.OutOfMemory else @intCast(sum);
}

/// Replaces repetitions with other counts than 0, 1 and infinity by copies of what they repeat.
const Expander = struct {
    arena: *Arena,
    directions: []tre.Direction,
    /// What to add to the positions of the current nodes, because of copies before them.
    offset: u32 = 0,
    max_position: u32 = 0,

    const CopyTask = struct { node: *const Node, result: **Node };
    const Task = union(enum) {
        visit: *Node,
        after_repetition: struct { node: *Node, offset: u32 },
    };

    const Tags = enum { keep, remove, maximize_first };

    /// Changes the number of positions.
    fn run(e: *Expander, tree: *Node, num_positions: *u32) Error!void {
        var tasks: List(Task, max_tasks) = .{};
        defer tasks.deinit();
        var total_offset: u32 = 0;
        var depth: u32 = 0;
        try tasks.append(.{ .visit = tree });
        while (tasks.pop()) |task| switch (task) {
            .visit => |node| switch (node.data) {
                .empty, .assertion, .tag => {},
                .chars => |*chars| try e.move(&chars.position),
                .backref => |*backref| try e.move(&backref.position),
                .alternation, .catenation => |children| {
                    try tasks.append(.{ .visit = children[1] });
                    try tasks.append(.{ .visit = children[0] });
                },
                .repetition => |repetition| {
                    try tasks.append(.{ .after_repetition = .{ .node = node, .offset = e.offset } });
                    try tasks.append(.{ .visit = repetition.arg });
                    // If there will be copies, they get the offset later.
                    if (needsCopies(repetition)) e.offset = 0;
                    depth += 1;
                },
            },
            .after_repetition => |after| {
                e.offset = after.offset;
                const repetition = after.node.data.repetition;
                if (needsCopies(repetition)) {
                    const copies = try e.expand(repetition);
                    const data = copies.data;
                    after.node.data = data;
                }
                depth -= 1;
                total_offset = try addPositions(total_offset, e.offset - after.offset);
                if (depth == 0) e.offset = total_offset;
            },
        };
        // The largest position should never be above the number of them.
        num_positions.* = @max(try addPositions(num_positions.*, total_offset), e.max_position);
    }

    fn needsCopies(repetition: Node.Repetition) bool {
        return repetition.min > 1 or (repetition.max orelse 0) > 1;
    }

    fn move(e: *Expander, position: *u32) Error!void {
        position.* = try addPositions(position.*, e.offset);
        e.max_position = @max(e.max_position, position.*);
    }

    /// Returns a{2,4} as aa(|a(|a)), and a{2,} as aaa*.
    fn expand(e: *Expander, repetition: Node.Repetition) Error!*Node {
        const arena = e.arena;
        const arg = repetition.arg;
        // The last copy does not count: its offset is for what follows.
        var last_offset = e.offset;
        var required: ?*Node = null;
        for (0..repetition.min) |i| {
            last_offset = e.offset;
            const node = try e.copy(arg, if (i + 1 < repetition.min) .remove else .maximize_first);
            required = try newCatenation(arena, required, node);
        }
        var optional: ?*Node = null;
        if (repetition.max) |max| {
            for (repetition.min..max) |_| {
                last_offset = e.offset;
                const node = try e.copy(arg, .keep);
                const more = if (optional) |rest| try newCatenation(arena, node, rest) else node;
                optional = try newAlternation(arena, try newNode(arena, .empty), more);
            }
        } else {
            last_offset = e.offset;
            optional = try newRepetition(arena, try e.copy(arg, .keep), 0, null);
        }
        e.offset = last_offset;
        return if (optional) |rest| newCatenation(arena, required, rest) else required.?;
    }

    /// Copies a tree, and increases the offset by the number of its positions.
    fn copy(e: *Expander, tree: *const Node, tags: Tags) Error!*Node {
        var tasks: List(CopyTask, max_tasks) = .{};
        defer tasks.deinit();
        var num_copied: u32 = 0;
        var is_first_tag = true;
        var root: *Node = undefined;
        try tasks.append(.{ .node = tree, .result = &root });
        while (tasks.pop()) |task| {
            const data = task.node.data;
            const node = try newNode(e.arena, data);
            task.result.* = node;
            switch (node.data) {
                .empty, .assertion => {},
                // A bracket expression has one position for several nodes, so this leaves holes between the
                // states. They only waste memory.
                .chars => |*chars| {
                    try e.move(&chars.position);
                    num_copied +|= 1;
                },
                .backref => |*backref| {
                    try e.move(&backref.position);
                    num_copied +|= 1;
                },
                .tag => |tag| switch (tags) {
                    .keep => {},
                    .remove => node.data = .empty,
                    .maximize_first => {
                        if (is_first_tag) e.directions[tag] = .maximize;
                        is_first_tag = false;
                    },
                },
                .alternation, .catenation => |*children| {
                    try tasks.append(.{ .node = children[1], .result = &children[1] });
                    try tasks.append(.{ .node = children[0], .result = &children[0] });
                },
                .repetition => |*repetition| {
                    try tasks.append(.{ .node = repetition.arg, .result = &repetition.arg });
                },
            }
        }
        e.offset = try addPositions(e.offset, num_copied);
        return root;
    }
};

/// Finds which positions can come first and last in each node.
const Analyzer = struct {
    arena: *Arena,
    /// What is on the empty path through a node.
    tags: List(u32, max_tasks) = .{},
    assertions: u32 = 0,
    empty_tasks: List(*const Node, max_tasks) = .{},

    const Task = struct { node: *Node, children_done: bool };

    fn run(arena: *Arena, tree: *Node) Error!void {
        var a: Analyzer = .{ .arena = arena };
        defer a.tags.deinit();
        defer a.empty_tasks.deinit();
        var tasks: List(Task, max_tasks) = .{};
        defer tasks.deinit();
        try tasks.append(.{ .node = tree, .children_done = false });
        while (tasks.pop()) |task| {
            const node = task.node;
            if (task.children_done) {
                try a.combine(node);
                continue;
            }
            switch (node.data) {
                .empty, .assertion, .tag => node.nullable = true,
                .backref => |backref| {
                    const any: Position = .{ .position = backref.position, .min = 0, .max = tre.max_char };
                    var last = any;
                    last.backref = backref.number;
                    node.first = try arena.dupe(Position, &.{any});
                    node.last = try arena.dupe(Position, &.{last});
                },
                .chars => |chars| {
                    const first: Position = .{ .position = chars.position, .min = chars.min, .max = chars.max };
                    // Transitions take the classes from the position that they leave.
                    var last = first;
                    last.class = chars.class;
                    last.neg_classes = chars.neg_classes;
                    node.first = try arena.dupe(Position, &.{first});
                    node.last = try arena.dupe(Position, &.{last});
                },
                .alternation, .catenation => |children| {
                    try tasks.append(.{ .node = node, .children_done = true });
                    try tasks.append(.{ .node = children[1], .children_done = false });
                    try tasks.append(.{ .node = children[0], .children_done = false });
                },
                .repetition => |repetition| {
                    try tasks.append(.{ .node = node, .children_done = true });
                    try tasks.append(.{ .node = repetition.arg, .children_done = false });
                },
            }
        }
    }

    fn combine(a: *Analyzer, node: *Node) Error!void {
        switch (node.data) {
            .alternation => |children| {
                const left = children[0];
                const right = children[1];
                node.nullable = left.nullable or right.nullable;
                node.first = try a.join(left.first, right.first);
                node.last = try a.join(left.last, right.last);
            },
            .repetition => |repetition| {
                const arg = repetition.arg;
                node.nullable = repetition.min == 0 or arg.nullable;
                node.first = arg.first;
                node.last = arg.last;
            },
            .catenation => |children| {
                const left = children[0];
                const right = children[1];
                node.nullable = left.nullable and right.nullable;
                node.first = left.first;
                if (left.nullable) {
                    try a.findEmptyPath(left);
                    node.first = try a.join(right.first, left.first);
                }
                node.last = right.last;
                if (right.nullable) {
                    try a.findEmptyPath(right);
                    node.last = try a.join(left.last, right.last);
                }
                a.tags.len = 0;
                a.assertions = 0;
            },
            else => unreachable,
        }
    }

    /// Returns both lists together. What `findEmptyPath` has found is added to the first one.
    fn join(a: *Analyzer, first: []const Position, second: []const Position) Error![]const Position {
        const tags = a.tags.items();
        const result = try a.arena.alloc(Position, first.len + second.len);
        for (result[0..first.len], first) |*position, old| {
            position.* = old;
            position.assertions |= a.assertions;
            if (tags.len != 0) {
                const both = try a.arena.alloc(u32, old.tags.len + tags.len);
                @memcpy(both[0..old.tags.len], old.tags);
                @memcpy(both[old.tags.len..], tags);
                position.tags = both;
            }
        }
        @memcpy(result[first.len..], second);
        return result;
    }

    /// Finds the path through a nullable node that POSIX prefers, and collects its tags and assertions.
    fn findEmptyPath(a: *Analyzer, tree: *const Node) Error!void {
        a.tags.len = 0;
        a.assertions = 0;
        try a.empty_tasks.append(tree);
        while (a.empty_tasks.pop()) |node| switch (node.data) {
            .empty => {},
            .assertion => |assertion| a.assertions |= assertion,
            .tag => |tag| if (std.mem.findScalar(u32, a.tags.items(), tag) == null) try a.tags.append(tag),
            .backref, .chars => unreachable,
            // What starts earlier has priority.
            .alternation => |children| try a.empty_tasks.append(children[if (children[0].nullable) 0 else 1]),
            .catenation => |children| {
                try a.empty_tasks.append(children[0]);
                try a.empty_tasks.append(children[1]);
            },
            // An empty match is better than none.
            .repetition => |repetition| if (repetition.arg.nullable) try a.empty_tasks.append(repetition.arg),
        };
    }
};

/// Makes the transitions between the positions. This takes O(n^2) space in the worst case.
const Builder = struct {
    arena: *Arena,
    /// Empty in a first pass, which only counts.
    transitions: []Transition = &.{},
    /// Where the transitions of each position start.
    offsets: []const u32 = &.{},
    /// How many each position has.
    counts: []u32,

    fn run(b: *Builder, tree: *const Node) Error!void {
        var tasks: List(*const Node, max_tasks) = .{};
        defer tasks.deinit();
        try tasks.append(tree);
        while (tasks.pop()) |node| switch (node.data) {
            .alternation => |children| {
                try tasks.append(children[1]);
                try tasks.append(children[0]);
            },
            .catenation => |children| {
                try b.connect(children[0].last, children[1].first);
                try tasks.append(children[1]);
                try tasks.append(children[0]);
            },
            .repetition => |repetition| {
                const arg = repetition.arg;
                // The others have at most one.
                if (repetition.max == null) try b.connect(arg.last, arg.first);
                try tasks.append(arg);
            },
            else => {},
        };
    }

    fn connect(b: *Builder, from: []const Position, to: []const Position) Error!void {
        for (from) |source| {
            const count = &b.counts[source.position];
            if (b.transitions.len == 0) {
                const sum = @as(u64, count.*) + to.len;
                if (sum > max_int) return error.OutOfMemory;
                count.* = @intCast(sum);
                continue;
            }
            var previous: ?u32 = null;
            for (to) |target| {
                // The parts of a bracket expression all have the same position.
                if (previous == target.position) continue;
                previous = target.position;

                var assertions = source.assertions | target.assertions;
                if (source.class != 0) assertions |= Assertions.class;
                if (source.neg_classes.len != 0) assertions |= Assertions.neg_classes;
                if (source.backref != null) assertions |= Assertions.backref;
                b.transitions[b.offsets[source.position] + count.*] = .{
                    .min = source.min,
                    .max = source.max,
                    .state = b.transitions.ptr + b.offsets[target.position],
                    .state_id = target.position,
                    .tags = try b.joinTags(source.tags, target.tags),
                    .assertions = assertions,
                    .class = source.class,
                    .backref = source.backref orelse 0,
                    .neg_classes = source.neg_classes,
                };
                count.* += 1;
            }
        }
    }

    /// Returns the tags of both without duplicates.
    fn joinTags(b: *Builder, first: []const u32, second: []const u32) Error![]const u32 {
        if (first.len + second.len == 0) return &.{};
        const result = try b.arena.alloc(u32, first.len + second.len);
        @memcpy(result[0..first.len], first);
        var len = first.len;
        for (second) |tag| {
            if (std.mem.findScalar(u32, first, tag) != null) continue;
            result[len] = tag;
            len += 1;
        }
        return result[0..len];
    }
};

const no_transition: Transition = .{
    .min = 0,
    .max = 0,
    .state = null,
    .state_id = 0,
    .tags = &.{},
    .assertions = 0,
    .class = 0,
    .backref = 0,
    .neg_classes = &.{},
};

/// `tree_arena` is for what is needed no longer than this takes.
fn compile(preg: *tre.Regex, tnfa: *Tnfa, tree_arena: *Arena, pattern: [*:0]const u8, cflags: c_int) Error!void {
    if (std.c.strnlen(@ptrCast(pattern), max_pattern) >= max_pattern) return error.OutOfMemory;
    const arena = &tnfa.arena;

    var parser: Parser = .{
        .arena = tree_arena,
        .result_arena = arena,
        .cflags = cflags,
        .s = pattern,
        .start = pattern,
    };
    const expression = try parser.parse();
    const num_submatches = parser.num_submatches;
    preg.nsub = num_submatches - 1;
    if (parser.max_backref > preg.nsub) return error.BackReference;
    tnfa.has_backrefs = parser.max_backref != 0;

    if (tnfa.has_backrefs or cflags & tre.NOSUB == 0) {
        tnfa.end_tag = try Tagger.run(tree_arena, expression, num_submatches, null);
        tnfa.directions = try arena.alloc(tre.Direction, @as(usize, tnfa.end_tag) + 1);
        @memset(tnfa.directions, .maximize);
        tnfa.submatches = try arena.alloc(Submatch, num_submatches);
        @memset(tnfa.submatches, .{ .start_tag = 0, .end_tag = 0, .parents = &.{} });
        _ = try Tagger.run(tree_arena, expression, num_submatches, tnfa);
    }

    var num_states = parser.num_positions;
    var expander: Expander = .{ .arena = tree_arena, .directions = tnfa.directions };
    try expander.run(expression, &num_states);

    // One more leaf stands for the final state.
    const final = try parser.newChars(0, 0, num_states);
    num_states = try addPositions(num_states, 1);
    const tree = try newCatenation(tree_arena, expression, final);
    try Analyzer.run(tree_arena, tree);

    const counts = try tree_arena.alloc(u32, num_states);
    @memset(counts, 0);
    var builder: Builder = .{ .arena = arena, .counts = counts };
    try builder.run(tree);

    const offsets = try tree_arena.alloc(u32, num_states);
    var num_transitions: u32 = 0;
    for (offsets, counts) |*offset, *count| {
        offset.* = num_transitions;
        // One more marks the end of a state.
        num_transitions = try addPositions(num_transitions, try addPositions(count.*, 1));
        count.* = 0;
    }
    const transitions = try arena.alloc(Transition, num_transitions);
    @memset(transitions, no_transition);
    builder.offsets = offsets;
    builder.transitions = transitions;
    try builder.run(tree);

    const initial = try arena.alloc(Transition, tree.first.len + 1);
    @memset(initial, no_transition);
    for (initial[0..tree.first.len], tree.first) |*transition, position| {
        transition.state = transitions.ptr + offsets[position.position];
        transition.state_id = position.position;
        transition.tags = try arena.dupe(u32, position.tags);
        transition.assertions = position.assertions;
    }

    tnfa.initial = initial.ptr;
    tnfa.final = transitions.ptr + offsets[tree.last[0].position];
    tnfa.num_states = num_states;
}

pub fn regcomp(noalias preg: *tre.Regex, noalias pattern: [*:0]const u8, cflags: c_int) callconv(.c) c_int {
    preg.tnfa = null;
    const memory = std.c.malloc(@sizeOf(Tnfa)) orelse return @backingInt(tre.Result.no_space);
    const tnfa: *Tnfa = @ptrCast(@alignCast(memory));
    tnfa.* = .{
        .arena = .{},
        .initial = undefined,
        .final = undefined,
        .submatches = &.{},
        .directions = &.{},
        .end_tag = 0,
        .num_states = 0,
        .cflags = cflags,
        .has_backrefs = false,
    };
    preg.tnfa = tnfa;

    var tree_arena: Arena = .{};
    defer tree_arena.deinit();
    compile(preg, tnfa, &tree_arena, pattern, cflags) catch |err| {
        regfree(preg);
        const result: tre.Result = switch (err) {
            error.OutOfMemory => .no_space,
            error.BadPattern => .bad_pattern,
            error.CollatingElement => .collating_element,
            error.CharacterClass => .character_class,
            error.Escape => .escape,
            error.BackReference => .back_reference,
            error.Bracket => .bracket,
            error.Parenthesis => .parenthesis,
            error.Brace => .brace,
            error.BadBrace => .bad_brace,
            error.Range => .range,
            error.BadRepetition => .bad_repetition,
        };
        return @backingInt(result);
    };
    return @backingInt(tre.Result.ok);
}

pub fn regfree(preg: *tre.Regex) callconv(.c) void {
    const tnfa = preg.tnfa orelse return;
    tnfa.arena.deinit();
    std.c.free(tnfa);
    preg.tnfa = null;
}
