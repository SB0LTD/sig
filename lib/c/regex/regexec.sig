//! regexec(), after TRE. See tre.sig for its copyright.

const std = @import("std");
const builtin = @import("builtin");
const tre = @import("tre.sig");
const Arena = tre.Arena;
const Assertions = tre.Assertions;
const Class = tre.Class;
const Tnfa = tre.Tnfa;
const Transition = tre.Transition;
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&regexec, "regexec");
    }
}

const Error = error{ OutOfMemory, NoMatch };

/// The C types regoff_t and regmatch_t. Both offsets are -1 if there is no match.
const Offset = isize;
const Match = extern struct { start: Offset, end: Offset };

/// The place in the string. `prev` and `next` are the characters around it.
const Cursor = struct {
    /// Behind `next`.
    str: [*]const u8,
    offset: Offset = -1,
    prev: u32 = 0,
    next: u32 = 0,
    next_len: u8 = 1,

    /// A string with an invalid character does not match.
    fn advance(cursor: *Cursor) error{NoMatch}!void {
        cursor.prev = cursor.next;
        cursor.offset += cursor.next_len;
        var wc: std.c.wchar_t = undefined;
        const len = tre.mbtowc(&wc, cursor.str, 4);
        if (len < 0) return error.NoMatch;
        cursor.next = @bitCast(wc);
        // The zero at the end counts as well.
        cursor.next_len = @intCast(@max(len, 1));
        cursor.str += cursor.next_len;
    }
};

const Matcher = struct {
    tnfa: *const Tnfa,
    eflags: c_int,
    cursor: Cursor,

    /// Whether the conditions of a transition are true here, without those for its character.
    fn matchesPlace(m: *const Matcher, assertions: u32) bool {
        if (assertions == 0) return true;
        const cursor = &m.cursor;
        const by_line = m.tnfa.cflags & tre.NEWLINE != 0;
        if (assertions & Assertions.line_start != 0 and
            (cursor.offset > 0 or m.eflags & tre.NOTBOL != 0) and
            (cursor.prev != '\n' or !by_line)) return false;
        if (assertions & Assertions.line_end != 0 and
            (cursor.next != 0 or m.eflags & tre.NOTEOL != 0) and
            (cursor.next != '\n' or !by_line)) return false;

        const word_assertions = Assertions.word_start | Assertions.word_end |
            Assertions.word_boundary | Assertions.no_word_boundary;
        if (assertions & word_assertions == 0) return true;
        const after_word = isWordChar(cursor.prev);
        const before_word = isWordChar(cursor.next);
        const at_end = cursor.offset == 0 or cursor.next == 0;
        if (assertions & Assertions.word_start != 0 and (after_word or !before_word)) return false;
        if (assertions & Assertions.word_end != 0 and (!after_word or before_word)) return false;
        if (assertions & Assertions.word_boundary != 0 and !at_end and after_word == before_word) return false;
        if (assertions & Assertions.no_word_boundary != 0 and (at_end or after_word != before_word)) return false;
        return true;
    }

    /// Whether the automaton can take a transition with the character that was just read.
    fn matches(m: *const Matcher, transition: *const Transition) bool {
        const char = m.cursor.prev;
        if (char < transition.min or char > transition.max) return false;
        const assertions = transition.assertions;
        if (assertions == 0) return true;
        if (!m.matchesPlace(assertions)) return false;
        if (assertions & Assertions.class != 0 and !m.isInClass(char, transition.class)) return false;
        if (assertions & Assertions.neg_classes != 0) {
            for (transition.neg_classes) |class| if (m.isInClass(char, class)) return false;
        }
        return true;
    }

    fn isInClass(m: *const Matcher, char: u32, class: Class) bool {
        if (m.tnfa.cflags & tre.ICASE == 0) return tre.iswctype(char, class) != 0;
        return tre.iswctype(tre.towlower(char), class) != 0 or tre.iswctype(tre.towupper(char), class) != 0;
    }

    /// Reads the string once and follows all paths through the automaton at the same time. Of paths to the
    /// same state, the tags choose one. The time is always linear in the length of the string, but this
    /// cannot handle back references.
    ///
    /// Returns where the match ends. The caller leaves `match_tags` empty if it does not need them.
    fn runParallel(m: *Matcher, match_tags: []Offset) Error!Offset {
        const tnfa = m.tnfa;
        const num_tags = match_tags.len;
        const num_states = tnfa.num_states;

        const Path = struct { state: [*]const Transition, tags: [*]Offset };
        // The last place where a path came to a state, and that path.
        const Visit = struct { offset: Offset, path: *Path };

        var arena: Arena = .{};
        defer arena.deinit();
        var paths = try arena.alloc(Path, num_states);
        var next_paths = try arena.alloc(Path, num_states);
        const visits = try arena.alloc(Visit, num_states);
        const num_lists = (2 * @as(usize, num_states)) + 1;
        const len = std.math.mul(usize, num_lists, num_tags) catch return error.OutOfMemory;
        const all_tags = (try arena.alloc(Offset, len)).ptr;
        for (visits) |*visit| visit.offset = -1;
        for (paths, next_paths, 0..) |*path, *next_path, i| {
            path.tags = all_tags + (2 * i * num_tags);
            next_path.tags = all_tags + (((2 * i) + 1) * num_tags);
        }
        // Each path has its own memory for tags, and this is for one more. They change places.
        var spare_tags = all_tags + (2 * @as(usize, num_states) * num_tags);

        var match_end: Offset = -1;
        var num_next: usize = 0;
        try m.cursor.advance();
        while (true) {
            const start = m.cursor.offset;
            if (match_end < 0) {
                // Without a match until now, one may start here.
                var i: usize = 0;
                while (tnfa.initial[i].state) |state| : (i += 1) {
                    const transition = &tnfa.initial[i];
                    const visit = &visits[transition.state_id];
                    if (visit.offset >= start or !m.matchesPlace(transition.assertions)) continue;
                    const path = &next_paths[num_next];
                    num_next += 1;
                    path.state = state;
                    @memset(path.tags[0..num_tags], -1);
                    if (num_tags != 0) setTags(path.tags, transition.tags, start);
                    if (state == tnfa.final) {
                        match_end = start;
                        @memcpy(match_tags, path.tags[0..num_tags]);
                    }
                    visit.* = .{ .offset = start, .path = path };
                }
            } else if (num_tags == 0 or num_next == 0) {
                break;
            }
            if (m.cursor.next == 0) break;
            try m.cursor.advance();
            const offset = m.cursor.offset;

            std.mem.swap([]Path, &paths, &next_paths);
            const num_paths = num_next;
            num_next = 0;
            for (paths[0..num_paths]) |path| {
                var i: usize = 0;
                while (path.state[i].state) |state| : (i += 1) {
                    const transition = &path.state[i];
                    if (!m.matches(transition)) continue;
                    @memcpy(spare_tags[0..num_tags], path.tags[0..num_tags]);
                    if (num_tags != 0) setTags(spare_tags, transition.tags, offset);

                    const visit = &visits[transition.state_id];
                    if (visit.offset < offset) {
                        const next_path = &next_paths[num_next];
                        num_next += 1;
                        next_path.state = state;
                        std.mem.swap([*]Offset, &next_path.tags, &spare_tags);
                        visit.* = .{ .offset = offset, .path = next_path };
                        if (state != tnfa.final) continue;
                        if (match_end != -1 and (num_tags == 0 or next_path.tags[0] > match_tags[0])) continue;
                    } else {
                        // Another path has come here too.
                        if (!tagsWin(tnfa.directions, spare_tags[0..num_tags], visit.path.tags)) continue;
                        std.mem.swap([*]Offset, &visit.path.tags, &spare_tags);
                        if (state != tnfa.final) continue;
                    }
                    match_end = offset;
                    @memcpy(match_tags, visit.path.tags[0..num_tags]);
                }
            }
        }
        return if (match_end < 0) error.NoMatch else match_end;
    }

    /// Tries one path after another and keeps the best match. That is for back references, which make this
    /// an NP-complete problem, so it can be extremely slow.
    fn runBacktrack(m: *Matcher, match_tags: []Offset) Error!Offset {
        const tnfa = m.tnfa;
        const num_tags = tnfa.end_tag;
        const string = m.cursor.str;

        var arena: Arena = .{};
        defer arena.deinit();
        const tags = try arena.alloc(Offset, num_tags);
        const submatches = try arena.alloc(Match, tnfa.submatches.len);
        // States that a reference to an empty submatch has led to, so that it cannot do that for ever.
        const seen = try arena.alloc(bool, tnfa.num_states);
        var choices: Choices = .{ .arena = &arena };

        var match_end: Offset = -1;
        var start = m.cursor;
        while (true) {
            // Try from the next place in the string.
            m.cursor = start;
            try m.cursor.advance();
            start = m.cursor;
            @memset(tags, -1);
            @memset(match_tags, -1);
            @memset(seen, false);

            var next: ?*const Transition = null;
            var i: usize = 0;
            while (tnfa.initial[i].state != null) : (i += 1) {
                const transition = &tnfa.initial[i];
                if (!m.matchesPlace(transition.assertions)) continue;
                if (next == null) next = transition else try choices.push(m.cursor, transition, tags);
            }

            while (true) {
                // Without a transition, go back to the last choice.
                var state: [*]const Transition = undefined;
                if (next) |transition| {
                    state = transition.state.?;
                    setTags(tags.ptr, transition.tags, m.cursor.offset);
                } else {
                    const choice = choices.pop() orelse break;
                    state = choice.state;
                    if (state[0].assertions & Assertions.backref != 0) seen[choice.state_id] = false;
                    m.cursor = choice.cursor;
                    @memcpy(tags, choice.tags);
                }
                next = null;

                if (state == tnfa.final) {
                    const offset = m.cursor.offset;
                    if (match_end < offset or (match_end == offset and match_tags.len != 0 and
                        tagsWin(tnfa.directions, tags, match_tags.ptr)))
                    {
                        match_end = offset;
                        if (match_tags.len != 0) @memcpy(match_tags, tags);
                    }
                    continue;
                }

                if (state[0].state != null and state[0].assertions & Assertions.backref != 0) {
                    // All transitions from here have the same reference. Instead of a character, this reads
                    // what the submatch has matched.
                    const number = state[0].backref;
                    fillMatches(tnfa, submatches[0 .. number + 1], tags, m.cursor.offset);
                    const submatch = submatches[number];
                    // A reference from inside of its own submatch. The C version went backwards here.
                    if (submatch.end < submatch.start) continue;
                    const len: usize = @intCast(submatch.end - submatch.start);
                    const str = m.cursor.str - m.cursor.next_len;
                    if (len != 0 and !startsWith(str, (string + @as(usize, @intCast(submatch.start)))[0..len])) continue;
                    const seen_state = &seen[state[0].state_id];
                    if (len == 0 and seen_state.*) continue;
                    seen_state.* = len == 0;
                    m.cursor.str = str + len;
                    m.cursor.offset += @as(Offset, @intCast(len)) - m.cursor.next_len;
                } else if (m.cursor.next == 0) {
                    continue;
                }
                try m.cursor.advance();

                i = 0;
                while (state[i].state != null) : (i += 1) {
                    const transition = &state[i];
                    if (!m.matches(transition)) continue;
                    if (next == null) next = transition else try choices.push(m.cursor, transition, tags);
                }
            }
            if (match_end >= 0) return match_end;
            // As in the C version, this is the end of the last path that was tried.
            if (m.cursor.next == 0) return error.NoMatch;
        }
    }
};

/// The transitions that the backtracking matcher has yet to try.
const Choices = struct {
    arena: *Arena,
    top: ?*Choice = null,
    /// Used before, and free again.
    unused: ?*Choice = null,

    const Choice = struct {
        below: ?*Choice,
        cursor: Cursor,
        state: [*]const Transition,
        state_id: u32,
        /// After the transition.
        tags: []Offset,
    };

    fn push(choices: *Choices, cursor: Cursor, transition: *const Transition, tags: []const Offset) Error!void {
        const choice = choices.unused orelse try choices.arena.create(Choice{
            .below = null,
            .cursor = undefined,
            .state = undefined,
            .state_id = undefined,
            .tags = try choices.arena.alloc(Offset, tags.len),
        });
        choices.unused = choice.below;
        choice.below = choices.top;
        choices.top = choice;
        choice.cursor = cursor;
        choice.state = transition.state.?;
        choice.state_id = transition.state_id;
        @memcpy(choice.tags, tags);
        setTags(choice.tags.ptr, transition.tags, cursor.offset);
    }

    /// The result is good until the next `push`.
    fn pop(choices: *Choices) ?*const Choice {
        const choice = choices.top orelse return null;
        choices.top = choice.below;
        choice.below = choices.unused;
        choices.unused = choice;
        return choice;
    }
};

fn isWordChar(char: u32) bool {
    return char == '_' or std.c.iswalnum(char) != 0;
}

/// Stops at a difference, so it never reads past the end of a string.
fn startsWith(str: [*]const u8, prefix: []const u8) bool {
    for (prefix, 0..) |char, i| if (str[i] != char) return false;
    return true;
}

fn setTags(values: [*]Offset, tags: []const u32, offset: Offset) void {
    for (tags) |tag| values[tag] = offset;
}

/// Whether the path with the tags `a` is better than the one with `b`.
fn tagsWin(directions: []const tre.Direction, a: []const Offset, b: [*]const Offset) bool {
    for (a, directions[0..a.len], 0..) |value, direction, i| {
        if (value != b[i]) return (value < b[i]) == (direction == .minimize);
    }
    return false;
}

/// Finds the submatches from the tags.
fn fillMatches(tnfa: *const Tnfa, matches: []Match, tags: []const Offset, match_end: Offset) void {
    const count = @min(matches.len, tnfa.submatches.len);
    for (matches[0..count], tnfa.submatches[0..count]) |*match, submatch| {
        match.start = if (submatch.start_tag == tnfa.end_tag) match_end else tags[submatch.start_tag];
        match.end = if (submatch.end_tag == tnfa.end_tag) match_end else tags[submatch.end_tag];
        // With one end missing, this was no part of the match.
        if (match.start == -1 or match.end == -1) match.* = .{ .start = -1, .end = -1 };
    }
    // A submatch is not valid if it is outside of one of those around it, which always come first.
    for (matches[0..count], tnfa.submatches[0..count]) |*match, submatch| {
        for (submatch.parents) |parent| {
            if (match.start < matches[parent].start or match.end > matches[parent].end) {
                match.* = .{ .start = -1, .end = -1 };
            }
        }
    }
    @memset(matches[count..], .{ .start = -1, .end = -1 });
}

fn exec(tnfa: *const Tnfa, string: [*:0]const u8, matches: []Match, eflags: c_int) Error!void {
    var arena: Arena = .{};
    defer arena.deinit();
    const tags = try arena.alloc(Offset, if (matches.len != 0) tnfa.end_tag else 0);
    var matcher: Matcher = .{ .tnfa = tnfa, .eflags = eflags, .cursor = .{ .str = string } };
    const match_end = if (tnfa.has_backrefs) try matcher.runBacktrack(tags) else try matcher.runParallel(tags);
    fillMatches(tnfa, matches, tags, match_end);
}

pub fn regexec(
    noalias preg: *const tre.Regex,
    noalias string: [*:0]const u8,
    num_matches: usize,
    noalias matches: ?[*]Match,
    eflags: c_int,
) callconv(.c) c_int {
    const tnfa = preg.tnfa.?;
    const wanted: []Match = if (num_matches == 0 or tnfa.cflags & tre.NOSUB != 0) &.{} else matches.?[0..num_matches];
    const result: tre.Result = if (exec(tnfa, string, wanted, eflags)) .ok else |err| switch (err) {
        error.OutOfMemory => .no_space,
        error.NoMatch => .no_match,
    };
    return @backingInt(result);
}

const TestCase = struct {
    pattern: [*:0]const u8,
    string: [*:0]const u8,
    /// Start and end of the match and its submatches. Null if there is no match.
    expected: ?[]const [2]Offset,
    cflags: c_int = tre.EXTENDED,
};

test "regular expressions" {
    if (!builtin.target.isMuslLibC() or !builtin.link_libc) return error.SkipZigTest;
    const regcomp = @import("regcomp.sig");
    const none: [2]Offset = .{ -1, -1 };
    const cases = [_]TestCase{
        .{ .pattern = "abc", .string = "xxabcxx", .expected = &.{.{ 2, 5 }} },
        .{ .pattern = "", .string = "abc", .expected = &.{.{ 0, 0 }} },
        .{ .pattern = "a|ab|abc", .string = "abcd", .expected = &.{.{ 0, 3 }} },
        .{ .pattern = "(a|ab)(c)(d*)", .string = "abcd", .expected = &.{ .{ 0, 4 }, .{ 0, 2 }, .{ 2, 3 }, .{ 3, 4 } } },
        .{ .pattern = "(a*)(b*)", .string = "aabb", .expected = &.{ .{ 0, 4 }, .{ 0, 2 }, .{ 2, 4 } } },
        .{ .pattern = "(a)|(b)", .string = "b", .expected = &.{ .{ 0, 1 }, none, .{ 0, 1 } } },
        .{ .pattern = "x(ab){2,3}", .string = "xabababab", .expected = &.{ .{ 0, 7 }, .{ 5, 7 } } },
        .{ .pattern = "^[[:alpha:]_]+[0-9]*$", .string = "abc_12", .expected = &.{.{ 0, 6 }} },
        .{ .pattern = "[^a-c]", .string = "abcd", .expected = &.{.{ 3, 4 }} },
        .{ .pattern = "[^[:digit:]x]+", .string = "12xab3", .expected = &.{.{ 3, 5 }} },
        .{ .pattern = "\\<b\\w*", .string = "ab bcd", .expected = &.{.{ 3, 6 }} },
        .{ .pattern = "a.c", .string = "a\nc", .expected = &.{.{ 0, 3 }} },
        .{ .pattern = "a.c", .string = "a\nc", .expected = null, .cflags = tre.EXTENDED | tre.NEWLINE },
        .{ .pattern = "^b$", .string = "a\nb\nc", .expected = &.{.{ 2, 3 }}, .cflags = tre.EXTENDED | tre.NEWLINE },
        .{ .pattern = "HeL[l]o", .string = "hello", .expected = &.{.{ 0, 5 }}, .cflags = tre.EXTENDED | tre.ICASE },
        .{ .pattern = "\\(ab*\\)\\1", .string = "xabbabb", .expected = &.{ .{ 1, 7 }, .{ 1, 4 } }, .cflags = 0 },
        .{ .pattern = "\\(a\\)\\1", .string = "ab", .expected = null, .cflags = 0 },
        .{ .pattern = "a\\{2\\}", .string = "aaa", .expected = &.{.{ 0, 2 }}, .cflags = 0 },
        .{ .pattern = "a+", .string = "aa+", .expected = &.{.{ 1, 3 }}, .cflags = 0 },
        .{ .pattern = "\\x41\\x{42}", .string = "AB", .expected = &.{.{ 0, 2 }} },
    };
    for (cases) |case| {
        var preg: tre.Regex = undefined;
        try std.testing.expectEqual(0, regcomp.regcomp(&preg, case.pattern, case.cflags));
        defer regcomp.regfree(&preg);
        var matches: [5]Match = undefined;
        const result = regexec(&preg, case.string, matches.len, &matches, 0);
        const expected = case.expected orelse {
            try std.testing.expectEqual(@backingInt(tre.Result.no_match), result);
            continue;
        };
        try std.testing.expectEqual(0, result);
        try std.testing.expectEqual(expected.len - 1, preg.nsub);
        for (matches, 0..) |match, i| {
            const offsets = if (i < expected.len) expected[i] else none;
            try std.testing.expectEqual(offsets[0], match.start);
            try std.testing.expectEqual(offsets[1], match.end);
        }
    }

    const errors = [_]struct { [*:0]const u8, tre.Result }{
        .{ "(a", .parenthesis },
        .{ "a)b(", .parenthesis },
        .{ "[a", .bracket },
        .{ "[b-a]", .range },
        .{ "[[:none:]]", .character_class },
        .{ "[[.a.]]", .collating_element },
        .{ "*a", .bad_repetition },
        .{ "a{2,1}", .bad_brace },
        .{ "a{256}", .bad_brace },
        .{ "a\\", .escape },
        .{ "\\x{41", .brace },
    };
    for (errors) |case| {
        var preg: tre.Regex = undefined;
        try std.testing.expectEqual(@backingInt(case[1]), regcomp.regcomp(&preg, case[0], tre.EXTENDED));
    }
}
