//! The options of a command line.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

extern "c" const stderr: *anyopaque;
extern "c" fn flockfile(*anyopaque) void;
extern "c" fn funlockfile(*anyopaque) void;
extern "c" fn fputs([*:0]const u8, *anyopaque) c_int;
extern "c" fn fwrite([*]const u8, usize, usize, *anyopaque) usize;
extern "c" fn putc(c_int, *anyopaque) c_int;
extern "c" fn mbtowc(*c_int, [*]const u8, usize) c_int;
extern "c" fn mblen([*]const u8, usize) c_int;
extern "c" fn __lctrans_cur([*:0]const u8) [*:0]const u8;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&optarg, "optarg");
        symbol(&optind, "optind");
        symbol(&opterr, "opterr");
        symbol(&optopt, "optopt");
        symbol(&optpos, "__optpos");
        symbol(&optreset, "__optreset");
        symbol(&optreset, "optreset");

        symbol(&printMessage, "__getopt_msg");
        symbol(&getopt, "getopt");
        symbol(&getopt, "__posix_getopt");
        symbol(&getopt_long, "getopt_long");
        symbol(&getopt_long_only, "getopt_long_only");
    }
}

var optarg: ?[*:0]u8 = null;
var optind: c_int = 1;
var opterr: c_int = 1;
var optopt: c_int = 0;
/// Where the next option is in an argument with several.
var optpos: c_int = 0;
var optreset: c_int = 0;

const Args = [*]?[*:0]u8;
const max_char = 4;

fn printMessage(program: [*:0]const u8, text: [*:0]const u8, option: [*]const u8, len: usize) callconv(.c) void {
    const file = stderr;
    const translated = __lctrans_cur(text);
    flockfile(file);
    if (fputs(program, file) >= 0 and
        fwrite(translated, std.mem.len(translated), 1, file) != 0 and
        fwrite(option, 1, len, file) == len) _ = putc('\n', file);
    funlockfile(file);
}

fn complain(args: Args, text: [*:0]const u8, option: []const u8) void {
    printMessage(args[0] orelse "", text, option.ptr, option.len);
}

fn restart() void {
    if (optind != 0 and optreset == 0) return;
    optreset = 0;
    optpos = 0;
    optind = 1;
}

/// The argument at `optind`, if there is one.
fn current(argc: c_int, args: Args) ?[*:0]u8 {
    return if (optind >= argc) null else args[@intCast(optind)];
}

pub fn getopt(argc: c_int, args: Args, given: [*:0]const u8) callconv(.c) c_int {
    restart();
    const arg = current(argc, args) orelse return -1;
    if (arg[0] != '-') {
        if (given[0] != '-') return -1;
        optarg = arg;
        optind += 1;
        return 1;
    }
    if (arg[1] == 0) return -1;
    if (arg[1] == '-' and arg[2] == 0) {
        optind += 1;
        return -1;
    }

    if (optpos == 0) optpos = 1;
    const option = arg + @as(usize, @intCast(optpos));
    var char: c_int = undefined;
    var len = mbtowc(&char, option, max_char);
    if (len < 0) {
        len = 1;
        char = 0xfffd;
    }
    const option_text = option[0..@intCast(len)];
    optpos += len;
    if (arg[@intCast(optpos)] == 0) {
        optind += 1;
        optpos = 0;
    }

    const options = if (given[0] == '-' or given[0] == '+') given + 1 else given;
    var i: usize = 0;
    var known: c_int = 0;
    while (true) {
        const n = mbtowc(&known, options + i, max_char);
        i += if (n > 0) @intCast(n) else 1;
        if (n == 0 or known == char) break;
    }

    const quiet = options[0] == ':';
    if (known != char or char == ':') {
        optopt = char;
        if (!quiet and opterr != 0) complain(args, ": unrecognized option: ", option_text);
        return '?';
    }
    if (options[i] != ':') return char;

    // It has an argument, in the same word or the next. With two colons only in the same.
    optarg = null;
    if (options[i + 1] != ':' or optpos != 0) {
        // Past the last word this is the null pointer at the end.
        const word = args[@intCast(optind)];
        optind += 1;
        optarg = if (optpos != 0) word.? + @as(usize, @intCast(optpos)) else word;
        optpos = 0;
    }
    if (optind > argc) {
        optopt = char;
        if (quiet) return ':';
        if (opterr != 0) complain(args, ": option requires an argument: ", option_text);
        return '?';
    }
    return char;
}

const Option = extern struct { name: ?[*:0]const u8, has_arg: c_int, flag: ?*c_int, val: c_int };
const required_argument = 1;

fn getopt_long(argc: c_int, args: Args, options: [*:0]const u8, long: ?[*]const Option, index: ?*c_int) callconv(.c) c_int {
    return getLong(argc, args, options, long, index, false);
}

fn getopt_long_only(argc: c_int, args: Args, options: [*:0]const u8, long: ?[*]const Option, index: ?*c_int) callconv(.c) c_int {
    return getLong(argc, args, options, long, index, true);
}

/// Options may come after other arguments: then they move before them.
fn getLong(argc: c_int, args: Args, options: [*:0]const u8, long: ?[*]const Option, index: ?*c_int, only: bool) c_int {
    restart();
    _ = current(argc, args) orelse return -1;

    const skipped: usize = @intCast(optind);
    if (options[0] != '+' and options[0] != '-') {
        var i = optind;
        while (true) : (i += 1) {
            if (i >= argc) return -1;
            const arg = args[@intCast(i)] orelse return -1;
            if (arg[0] == '-' and arg[1] != 0) break;
        }
        optind = i;
    }

    const resumed: usize = @intCast(optind);
    const result = parseLong(args, options, long, index, only) orelse getopt(argc, args, options);
    if (resumed > skipped) {
        const end: usize = @intCast(optind);
        std.mem.rotate(?[*:0]u8, args[skipped..end], resumed - skipped);
        optind = @intCast(skipped + (end - resumed));
    }
    return result;
}

/// Null when the argument at `optind` is not a long option.
fn parseLong(args: Args, options: [*:0]const u8, given: ?[*]const Option, index: ?*c_int, only: bool) ?c_int {
    optarg = null;
    const long = given orelse return null;
    const arg = args[@intCast(optind)].?;
    if (arg[0] != '-') return null;
    const two_dashes = arg[1] == '-';
    if (if (two_dashes) arg[2] == 0 else !only or arg[1] == 0) return null;
    const colon = options[@intFromBool(options[0] == '+' or options[0] == '-')] == ':';

    const start = arg + 1;
    const text = arg + @as(usize, if (two_dashes) 2 else 1);
    const word = std.mem.span(text);
    const len = std.mem.findScalar(u8, word, '=') orelse word.len;
    const typed = word[0..len];

    // The name, or the beginning of one name only.
    var matches: usize = 0;
    var match: usize = 0;
    var i: usize = 0;
    while (long[i].name) |name_z| : (i += 1) {
        const name = std.mem.span(name_z);
        if (!std.mem.startsWith(u8, name, typed)) continue;
        match = i;
        if (name.len == len) {
            matches = 1;
            break;
        }
        matches += 1;
    }
    // With one dash, a single letter is rather a short option.
    const len_after_dash = len + @intFromBool(two_dashes);
    if (matches == 1 and only and len_after_dash == mblen(start, max_char)) {
        const letter = start[0..len_after_dash];
        if (std.mem.find(u8, std.mem.span(options), letter) != null) matches += 1;
    }

    if (matches == 1) {
        const option = long[match];
        optind += 1;
        if (text[len] == '=') {
            if (option.has_arg == 0) {
                optopt = option.val;
                if (!colon and opterr != 0)
                    complain(args, ": option does not take an argument: ", std.mem.span(option.name.?));
                return '?';
            }
            optarg = text + len + 1;
        } else if (option.has_arg == required_argument) {
            optarg = args[@intCast(optind)];
            if (optarg == null) {
                optopt = option.val;
                if (colon) return ':';
                if (opterr != 0)
                    complain(args, ": option requires an argument: ", std.mem.span(option.name.?));
                return '?';
            }
            optind += 1;
        }
        if (index) |to| to.* = @intCast(match);
        if (option.flag) |flag| {
            flag.* = option.val;
            return 0;
        }
        return option.val;
    }
    if (!two_dashes) return null;

    optopt = 0;
    if (!colon and opterr != 0)
        complain(args, if (matches != 0) ": option is ambiguous: " else ": unrecognized option: ", word);
    optind += 1;
    return '?';
}
