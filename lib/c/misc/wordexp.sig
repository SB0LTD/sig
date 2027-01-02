//! `wordexp`: the words that the shell makes of a text. The shell itself does it.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const sys = @import("../sys/call.sig");
const call = sys.call;

const File = opaque {};
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn __block_all_sigs(?*anyopaque) void;
extern "c" fn __restore_sigs(*anyopaque) void;
extern "c" fn pipe2(*[2]c_int, c_int) c_int;
extern "c" fn dup2(c_int, c_int) c_int;
extern "c" fn fork() c_int;
extern "c" fn execl([*:0]const u8, ?[*:0]const u8, ...) c_int;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn waitpid(c_int, *c_int, c_int) c_int;
extern "c" fn fdopen(c_int, [*:0]const u8) ?*File;
extern "c" fn fclose(*File) c_int;
extern "c" fn feof(*File) c_int;
extern "c" fn getdelim(*?[*:0]u8, *usize, c_int, *File) isize;
extern "c" fn realloc(?*anyopaque, usize) ?*anyopaque;
extern "c" fn calloc(usize, usize) ?*anyopaque;
extern "c" fn free(?*anyopaque) void;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&wordexp, "wordexp");
        symbol(&wordfree, "wordfree");
    }
}

const WRDE_DOOFFS = 1;
const WRDE_APPEND = 2;
const WRDE_NOCMD = 4;
const WRDE_REUSE = 8;
const WRDE_SHOWERR = 16;

const WRDE_NOSPACE = 1;
const WRDE_BADCHAR = 2;
const WRDE_CMDSUB = 4;
const WRDE_SYNTAX = 5;

/// `count` words, after `offset` empty places.
const Words = extern struct { count: usize, list: ?[*]?[*:0]u8, offset: usize };

fn wordexp(noalias text: [*:0]const u8, noalias words: *Words, flags: c_int) callconv(.c) c_int {
    const disable = 1;
    var state: c_int = undefined;
    _ = pthread_setcancelstate(disable, &state);
    defer _ = pthread_setcancelstate(state, null);

    if (flags & WRDE_REUSE != 0) wordfree(words);
    if (flags & WRDE_NOCMD != 0) {
        const err = check(text);
        if (err != 0) return err;
    }
    return expand(text, words, flags) orelse {
        if (flags & WRDE_APPEND == 0) {
            words.count = 0;
            words.list = null;
        }
        return WRDE_NOSPACE;
    };
}

fn wordfree(words: *Words) callconv(.c) void {
    const list = words.list orelse return;
    for (list[words.offset..][0..words.count]) |word| free(@ptrCast(word));
    free(@ptrCast(list));
    words.list = null;
    words.count = 0;
}

/// Whether the text has none of the characters that are not allowed, and no command. The result is
/// 0 or an error.
fn check(text: [*:0]const u8) c_int {
    var single = false;
    var double = false;
    var depth: usize = 0;
    var i: usize = 0;
    while (text[i] != 0) : (i += 1) switch (text[i]) {
        '\\' => if (!single) {
            i += 1;
            if (text[i] == 0) return WRDE_SYNTAX;
        },
        '\'' => if (!double) {
            single = !single;
        },
        '"' => if (!single) {
            double = !double;
        },
        '(', ')' => |char| if (depth != 0) {
            // In arithmetic.
            if (char == '(') depth += 1 else depth -= 1;
        } else if (!single and !double) return WRDE_BADCHAR,
        '\n', '|', '&', ';', '<', '>', '{', '}' => {
            if (!single and !double and depth == 0) return WRDE_BADCHAR;
        },
        '$' => if (!single and text[i + 1] == '(') {
            if (text[i + 2] != '(') return WRDE_CMDSUB;
            i += 2;
            depth += 2;
        },
        '`' => if (!single) return WRDE_CMDSUB,
        else => {},
    };
    return 0;
}

fn waitFor(pid: c_int) void {
    var status: c_int = undefined;
    while (waitpid(pid, &status, 0) < 0 and sys.errnoIs(.INTR)) {}
}

fn nextWord(file: *File) ?[*:0]u8 {
    var word: ?[*:0]u8 = null;
    var size: usize = 0;
    return if (getdelim(&word, &size, 0, file) < 0) null else word;
}

/// Null when there is no memory, or no process.
fn expand(text: [*:0]const u8, words: *Words, flags: c_int) ?c_int {
    const append = flags & WRDE_APPEND != 0;
    var n: usize = if (append) words.count else 0;
    var list: ?[*]?[*:0]u8 = if (append) words.list else null;
    if (flags & WRDE_DOOFFS != 0) {
        if (words.offset > std.math.maxInt(usize) / @sizeOf(usize) / 4) return null;
        n += words.offset;
    } else {
        words.offset = 0;
    }

    var ends: [2]c_int = undefined;
    if (pipe2(&ends, sys.O.CLOEXEC) < 0) return null;
    var set: sys.SigSet = undefined;
    __block_all_sigs(&set);
    const pid = fork();
    __restore_sigs(&set);
    if (pid < 0) {
        for (ends) |end| _ = call(.close, .{end});
        return null;
    }
    if (pid == 0) runShell(text, ends[1], flags & WRDE_SHOWERR != 0);

    _ = call(.close, .{ends[1]});
    const file = fdopen(ends[0], "r") orelse {
        _ = call(.close, .{ends[0]});
        const SIGKILL = 9;
        _ = call(.kill, .{ pid, SIGKILL });
        waitFor(pid);
        return null;
    };

    // The shell writes an "x" first, if it understands the text.
    free(@ptrCast(nextWord(file)));
    if (feof(file) != 0) {
        _ = fclose(file);
        waitFor(pid);
        return WRDE_SYNTAX;
    }

    var room: usize = if (list != null) n + 1 else 0;
    while (nextWord(file)) |word| {
        if (n + 1 >= room) {
            room += room / 2 + 10;
            list = @ptrCast(@alignCast(realloc(@ptrCast(list), room * @sizeOf(usize)) orelse {
                free(word);
                break;
            }));
        }
        list.?[n] = word;
        n += 1;
        list.?[n] = null;
    }
    const err: c_int = if (feof(file) == 0) WRDE_NOSPACE else 0;
    _ = fclose(file);
    waitFor(pid);

    if (list == null) list = @ptrCast(@alignCast(calloc(n + 1, @sizeOf(usize))));
    words.list = list;
    words.count = n;
    if (flags & WRDE_DOOFFS != 0) {
        if (list) |all| @memset(all[0..words.offset], null);
        words.count -= words.offset;
    }
    return err;
}

fn runShell(text: [*:0]const u8, out: c_int, show_errors: bool) noreturn {
    if (out == 1)
        _ = call(sys.nr.fcntl, .{ 1, sys.F.SETFD, 0 })
    else
        _ = dup2(out, 1);
    const redirection: [*:0]const u8 = if (show_errors) "" else "2>/dev/null";
    const script = "eval \"printf %s\\\\\\\\0 x $1 $2\"";
    const end: ?[*:0]const u8 = null;
    _ = execl("/bin/sh", "sh", "-c", script, "sh", text, redirection, end);
    _exit(1);
}

test check {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0, check("*.c ~/x '$(ls)' \"a;b\" \\`"));
    try expectEqual(0, check("$((1 + (2)))"));
    try expectEqual(WRDE_CMDSUB, check("$(ls)"));
    try expectEqual(WRDE_CMDSUB, check("\"`ls`\""));
    try expectEqual(WRDE_BADCHAR, check("a;b"));
    try expectEqual(WRDE_BADCHAR, check("(a)"));
    try expectEqual(WRDE_SYNTAX, check("a\\"));
}
