//! `<getopt.h>` of mingw-w64, which is the getopt_long of OpenBSD and NetBSD with their messages.
//!
//! Copyright (c) 2002 Todd C. Miller <Todd.Miller@courtesan.com>
//!
//! Permission to use, copy, modify, and distribute this software for any
//! purpose with or without fee is hereby granted, provided that the above
//! copyright notice and this permission notice appear in all copies.
//!
//! THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
//! WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
//! MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
//! ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
//! WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
//! ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
//! OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
//!
//! Sponsored in part by the Defense Advanced Research Projects
//! Agency (DARPA) and Air Force Research Laboratory, Air Force
//! Materiel Command, USAF, under agreement number F39502-99-1-0512.
//!
//! Copyright (c) 2000 The NetBSD Foundation, Inc.
//! All rights reserved.
//!
//! This code is derived from software contributed to The NetBSD Foundation
//! by Dieter Baron and Thomas Klausner.
//!
//! Redistribution and use in source and binary forms, with or without
//! modification, are permitted provided that the following conditions
//! are met:
//! 1. Redistributions of source code must retain the above copyright
//!    notice, this list of conditions and the following disclaimer.
//! 2. Redistributions in binary form must reproduce the above copyright
//!    notice, this list of conditions and the following disclaimer in the
//!    documentation and/or other materials provided with the distribution.
//!
//! THIS SOFTWARE IS PROVIDED BY THE NETBSD FOUNDATION, INC. AND CONTRIBUTORS
//! ``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
//! TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
//! PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION OR CONTRIBUTORS
//! BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
//! CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
//! SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
//! INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
//! CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
//! ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
//! POSSIBILITY OF SUCH DAMAGE.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&optarg, "optarg");
        symbol(&optind, "optind");
        symbol(&opterr, "opterr");
        symbol(&optopt, "optopt");
        // The name that the header gives `optreset`.
        symbol(&optreset, "__mingw_optreset");

        symbol(&getopt, "getopt");
        symbol(&getopt_long, "getopt_long");
        symbol(&getopt_long_only, "getopt_long_only");
    }
}

extern "c" fn getenv_s(size: *usize, buffer: ?[*]u8, buffer_size: usize, name: [*:0]const u8) c_int;
extern "c" fn __acrt_iob_func(index: c_uint) *anyopaque;
extern "c" fn fputs(string: [*:0]const u8, file: *anyopaque) c_int;
extern "c" fn fwrite(bytes: [*]const u8, size: usize, count: usize, file: *anyopaque) usize;

/// The argument of the last option.
var optarg: ?[*:0]u8 = null;
/// The next element of argv. 0 is for programs that start again that way instead of with `optreset`.
var optind: c_int = 1;
/// Whether to write messages.
var opterr: c_int = 1;
/// The option that was wrong.
var optopt: c_int = '?';
var optreset: c_int = 0;

/// What is left of an argument with options.
var place: [*:0]u8 = @constCast("");
/// Arguments that are no options, and that are still to be moved behind the options that follow:
/// where they begin, and where those options do.
var others_begin: ?c_int = null;
var others_end: ?c_int = null;
var posixly_correct: ?bool = null;

const Args = [*]?[*:0]u8;

const Flags = struct {
    /// Move the arguments that are no options to the end.
    permute: bool = false,
    /// Return them as arguments of an option 1.
    all: bool = false,
    /// A long option may have one hyphen.
    long_only: bool = false,
};

/// struct option
const Option = extern struct {
    name: ?[*:0]const u8,
    /// no_argument, required_argument, optional_argument
    has_argument: c_int,
    flag: ?*c_int,
    value: c_int,
};
const required_argument = 1;

fn getopt(argc: c_int, argv: Args, options: ?[*:0]const u8) callconv(.c) c_int {
    return next(argc, argv, options, null, null, .{});
}

fn getopt_long(
    argc: c_int,
    argv: Args,
    options: ?[*:0]const u8,
    long_options: ?[*]const Option,
    index: ?*c_int,
) callconv(.c) c_int {
    return next(argc, argv, options, long_options, index, .{ .permute = true });
}

fn getopt_long_only(
    argc: c_int,
    argv: Args,
    options: ?[*:0]const u8,
    long_options: ?[*]const Option,
    index: ?*c_int,
) callconv(.c) c_int {
    return next(argc, argv, options, long_options, index, .{ .permute = true, .long_only = true });
}

fn argument(argv: Args, index: c_int) ?[*:0]u8 {
    return argv[@intCast(index)];
}

/// `program: text -- option`, unless the options begin with a colon.
fn complain(argv: Args, options: [*:0]const u8, text: [*:0]const u8, option: []const u8) void {
    if (opterr == 0 or options[0] == ':') return;
    const stderr = __acrt_iob_func(2);
    _ = fputs(argv[0] orelse "(null)", stderr);
    _ = fputs(": ", stderr);
    _ = fputs(text, stderr);
    _ = fputs(" -- ", stderr);
    _ = fwrite(option.ptr, 1, option.len, stderr);
    _ = fputs("\n", stderr);
}

/// What to return for an option without its argument.
fn missing(options: [*:0]const u8) c_int {
    return if (options[0] == ':') ':' else '?';
}

/// Exchanges the two neighbouring blocks of argv before `end`.
fn permute(argv: Args, begin: c_int, middle: c_int, end: c_int) void {
    const args = argv[@intCast(begin)..@intCast(end)];
    std.mem.rotate(?[*:0]u8, args, @intCast(middle - begin));
}

/// Moves the arguments that were skipped behind the options, and returns -1 for the end.
fn finish(argv: Args) c_int {
    if (others_end) |end| {
        permute(argv, others_begin.?, end, optind);
        optind -= end - others_begin.?;
    }
    others_begin = null;
    others_end = null;
    return -1;
}

fn next(
    argc: c_int,
    argv: Args,
    maybe_options: ?[*:0]const u8,
    long_options: ?[*]const Option,
    index: ?*c_int,
    given_flags: Flags,
) c_int {
    var options = maybe_options orelse return -1;
    var flags = given_flags;
    if (optind == 0) {
        optind = 1;
        optreset = 1;
    }
    if (posixly_correct == null or optreset != 0) {
        var size: usize = 0;
        posixly_correct = getenv_s(&size, null, 0, "POSIXLY_CORRECT") == 0 and size > 0;
    }
    if (options[0] == '-') {
        flags.all = true;
    } else if (posixly_correct.? or options[0] == '+') {
        flags.permute = false;
    }
    if (options[0] == '+' or options[0] == '-') options += 1;

    optarg = null;
    if (optreset != 0) {
        others_begin = null;
        others_end = null;
    }

    while (optreset != 0 or place[0] == 0) {
        optreset = 0;
        if (optind >= argc) {
            place = @constCast("");
            // Without options after them, the others are where they belong.
            if (others_end == null) {
                if (others_begin) |begin| optind = begin;
            }
            return finish(argv);
        }
        place = argument(argv, optind).?;
        if (place[0] != '-' or (place[1] == 0 and find(options, '-') == null)) {
            const other = place;
            place = @constCast("");
            if (flags.all) {
                optarg = other;
                optind += 1;
                return 1;
            }
            if (!flags.permute) return -1;
            if (others_begin) |begin| {
                if (others_end) |end| {
                    permute(argv, begin, end, optind);
                    others_begin = optind - (end - begin);
                    others_end = null;
                }
            } else {
                others_begin = optind;
            }
            optind += 1;
            continue;
        }
        if (others_begin != null and others_end == null) others_end = optind;

        // A lone "-" stays whole.
        if (place[1] != 0) {
            place += 1;
            if (place[0] == '-' and place[1] == 0) {
                optind += 1;
                place = @constCast("");
                return finish(argv);
            }
        }
        break;
    }

    if (long_options) |list| {
        // Not for a "-" alone, or amid short options.
        if (place != argument(argv, optind) and (place[0] == '-' or flags.long_only)) {
            var short_too = false;
            if (place[0] == '-') {
                place += 1;
            } else if (place[0] != ':' and find(options, place[0]) != null) {
                short_too = true;
            }
            if (parseLong(argv, options, list, index, short_too)) |result| {
                place = @constCast("");
                return result;
            }
        }
    }
    return parseShort(argc, argv, options, long_options, index);
}

/// Where `char` is in the options.
fn find(options: [*:0]const u8, char: u8) ?[*:0]const u8 {
    var rest = options;
    while (rest[0] != 0) : (rest += 1) {
        if (rest[0] == char) return rest;
    }
    return null;
}

fn parseShort(
    argc: c_int,
    argv: Args,
    options: [*:0]const u8,
    long_options: ?[*]const Option,
    index: ?*c_int,
) c_int {
    const char = place[0];
    // As the C type char, which has a sign on Windows.
    const option: c_int = @as(i8, @bitCast(char));
    place += 1;
    const known = if (char == ':' or (char == '-' and place[0] != 0)) null else find(options, char);
    const entry = known orelse {
        // A "-" alone is no option.
        if (char == '-' and place[0] == 0) return -1;
        if (place[0] == 0) optind += 1;
        complain(argv, options, "unknown option", &.{char});
        optopt = option;
        return '?';
    };

    const is_long = long_options != null and char == 'W' and entry[1] == ';';
    if (!is_long and entry[1] != ':') {
        if (place[0] == 0) optind += 1;
        return option;
    }

    // The argument: what follows in the same element, or, if it must be, the next element.
    optarg = null;
    const optional = !is_long and entry[2] == ':';
    if (place[0] != 0) {
        if (!is_long) optarg = place;
    } else if (!optional) {
        optind += 1;
        if (optind >= argc) {
            place = @constCast("");
            complain(argv, options, "option requires an argument", &.{char});
            optopt = option;
            return missing(options);
        }
        if (is_long) place = argument(argv, optind).? else optarg = argument(argv, optind);
    }
    if (is_long) {
        // "-W name" is "--name".
        const result = parseLong(argv, options, long_options.?, index, false).?;
        place = @constCast("");
        return result;
    }
    place = @constCast("");
    optind += 1;
    return option;
}

/// Parses `place` as a long option, which may be shortened if that is clear. Returns null if there is
/// none of that name and it may be short options as well.
fn parseLong(
    argv: Args,
    options: [*:0]const u8,
    long_options: [*]const Option,
    index: ?*c_int,
    short_too: bool,
) ?c_int {
    const whole: [:0]u8 = std.mem.span(place);
    const equals = std.mem.findScalar(u8, whole, '=');
    const name = whole[0 .. equals orelse whole.len];
    optind += 1;

    var match: ?usize = null;
    var ambiguous = false;
    var i: usize = 0;
    while (long_options[i].name) |long_name| : (i += 1) {
        const candidate = std.mem.span(long_name);
        if (!std.mem.startsWith(u8, candidate, name)) continue;
        if (candidate.len == name.len) {
            match = i;
            ambiguous = false;
            break;
        }
        // One letter is rather a short option.
        if (short_too and name.len == 1) continue;
        if (match) |other| {
            const a = long_options[i];
            const b = long_options[other];
            if (a.has_argument != b.has_argument or a.flag != b.flag or a.value != b.value) ambiguous = true;
        } else {
            match = i;
        }
    }
    if (ambiguous) {
        complain(argv, options, "ambiguous option", name);
        optopt = 0;
        return '?';
    }
    const found = match orelse {
        if (short_too) {
            optind -= 1;
            return null;
        }
        complain(argv, options, "unknown option", whole);
        optopt = 0;
        return '?';
    };
    const option = &long_options[found];

    if (option.has_argument == 0) {
        if (equals != null) {
            complain(argv, options, "option doesn't take an argument", name);
            optopt = if (option.flag == null) option.value else 0;
            return missing(options);
        }
    } else if (equals) |at| {
        optarg = place + at + 1;
    } else if (option.has_argument == required_argument) {
        // At the end of argv this is its null.
        optarg = argument(argv, optind);
        optind += 1;
        if (optarg == null) {
            complain(argv, options, "option requires an argument", whole);
            optopt = if (option.flag == null) option.value else 0;
            optind -= 1;
            return missing(options);
        }
    }

    if (index) |to| to.* = @intCast(found);
    if (option.flag) |flag| {
        flag.* = option.value;
        return 0;
    }
    return option.value;
}

test "getopt_long moves the other arguments to the end" {
    if (!builtin.target.isMinGW() or !builtin.link_libc) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    const expectEqualStrings = std.testing.expectEqualStrings;
    const long = [_]Option{
        .{ .name = "verbose", .has_argument = 0, .flag = null, .value = 'v' },
        .{ .name = "output", .has_argument = 1, .flag = null, .value = 'o' },
        .{ .name = null, .has_argument = 0, .flag = null, .value = 0 },
    };
    var args = [_]?[*:0]u8{
        @constCast("test"), @constCast("one"),   @constCast("-ab5"),  @constCast("two"),
        @constCast("--verb"), @constCast("--output=x"), @constCast("--"), @constCast("-c"),
        null,
    };
    const argc = args.len - 1;
    optind = 0;
    try expectEqual('a', getopt_long(argc, &args, "ab:", &long, null));
    try expectEqual('b', getopt_long(argc, &args, "ab:", &long, null));
    try expectEqualStrings("5", std.mem.span(optarg.?));
    try expectEqual('v', getopt_long(argc, &args, "ab:", &long, null));
    var index: c_int = 0;
    try expectEqual('o', getopt_long(argc, &args, "ab:", &long, &index));
    try expectEqual(1, index);
    try expectEqualStrings("x", std.mem.span(optarg.?));
    try expectEqual(-1, getopt_long(argc, &args, "ab:", &long, null));
    try expectEqual(5, optind);
    for ([_][]const u8{ "one", "two", "-c" }, args[5..8]) |expected, arg| {
        try expectEqualStrings(expected, std.mem.span(arg.?));
    }
}
