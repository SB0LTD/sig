const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const fnm = @import("fnmatch.sig");
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&glob, "glob");
        symbol(&globfree, "globfree");
    }
}

const Dirent = extern struct {
    ino: u64,
    off: i64,
    reclen: c_ushort,
    type: u8,
    name: [256]u8,
};

const Passwd = extern struct {
    name: ?[*:0]u8,
    passwd: ?[*:0]u8,
    uid: linux.uid_t,
    gid: linux.gid_t,
    gecos: ?[*:0]u8,
    dir: ?[*:0]u8,
    shell: ?[*:0]u8,
};

extern "c" fn opendir([*:0]const u8) ?*anyopaque;
extern "c" fn readdir(*anyopaque) ?*Dirent;
extern "c" fn closedir(*anyopaque) c_int;
extern "c" fn getpwnam_r([*:0]const u8, *Passwd, [*]u8, usize, *?*Passwd) c_int;
extern "c" fn getpwuid_r(linux.uid_t, *Passwd, [*]u8, usize, *?*Passwd) c_int;

/// The C struct glob_t.
const Glob = extern struct {
    count: usize,
    paths: ?[*]?[*:0]u8,
    /// How many null pointers come first, with DOOFFS.
    offset: usize,
    dummy1: c_int,
    dummy2: [5]?*anyopaque,
};

const ERR = 0x01;
const MARK = 0x02;
const NOSORT = 0x04;
const DOOFFS = 0x08;
const NOCHECK = 0x10;
const APPEND = 0x20;
const NOESCAPE = 0x40;
const PERIOD = 0x80;
const TILDE = 0x1000;
const TILDE_CHECK = 0x4000;

const NOSPACE = 1;
const ABORTED = 2;
const NOMATCH = 3;

const PATH_MAX = linux.PATH_MAX;

const ErrorFn = *const fn ([*:0]const u8, c_int) callconv(.c) c_int;

/// A path that was found. Its name follows it in memory; the result of glob() points to the names.
const Match = extern struct {
    next: ?*Match,

    fn name(match: *Match) [*]u8 {
        return @as([*]u8, @ptrCast(match)) + @sizeOf(Match);
    }

    fn ofName(chars: [*:0]u8) *Match {
        return @ptrCast(@alignCast(@as([*]u8, @ptrCast(chars)) - @sizeOf(Match)));
    }
};

/// The matches in the order in which they were found.
const Matches = struct {
    first: ?*Match = null,
    last: ?*Match = null,

    /// `mark` adds a slash at the end, if there is none.
    fn append(matches: *Matches, path: []const u8, mark: bool) error{OutOfMemory}!void {
        const match: *Match = @ptrCast(@alignCast(std.c.malloc(@sizeOf(Match) + path.len + 2) orelse return error.OutOfMemory));
        match.next = null;
        const name = match.name();
        @memcpy(name[0..path.len], path);
        name[path.len] = 0;
        if (mark and path.len != 0 and path[path.len - 1] != '/') {
            name[path.len] = '/';
            name[path.len + 1] = 0;
        }
        if (matches.last) |last| last.next = match else matches.first = match;
        matches.last = match;
    }

    fn free(matches: *Matches) void {
        var next = matches.first;
        while (next) |match| {
            next = match.next;
            std.c.free(match);
        }
    }
};

/// The mode of a file, or null with errno set.
fn modeOf(path: [*:0]const u8, flags: u32) ?u16 {
    var info: linux.Statx = undefined;
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true };
    if (std.c.statx(linux.AT.FDCWD, path, flags | linux.AT.NO_AUTOMOUNT, mask, &info) != 0) return null;
    return info.mode;
}

const Search = struct {
    flags: c_int,
    onError: ErrorFn,
    matches: Matches = .{},
    /// The path so far.
    buf: [PATH_MAX:0]u8,

    fn has(search: *const Search, flag: c_int) bool {
        return search.flags & flag != 0;
    }

    /// Returns ABORTED if the error is to end the search.
    fn fail(search: *Search, err: c_int) c_int {
        return if (search.onError(&search.buf, err) != 0 or search.has(ERR)) ABORTED else 0;
    }

    /// Finds what matches `pattern_start` below the first `start` bytes of the path. `known_type` is the
    /// type of the file that they name, or 0. Changes the pattern, and restores it if it succeeds.
    fn run(search: *Search, start: usize, known_type: u8, pattern_start: [*:0]u8) c_int {
        const buf = &search.buf;
        var pos = start;
        var file_type = known_type;
        var pattern = pattern_start;

        // Without MARK the type does not matter.
        if (file_type == 0 and !search.has(MARK)) file_type = linux.DT.REG;

        // If only slashes are left, the type of a directory stays true.
        if (pattern[0] != 0 and file_type != linux.DT.DIR) file_type = 0;
        while (pos + 1 < PATH_MAX and pattern[0] == '/') {
            buf[pos] = '/';
            pos += 1;
            pattern += 1;
        }

        // Copy as much of the pattern as is literal, without its escapes.
        var i: usize = 0;
        var j: usize = 0;
        var in_bracket = false;
        var overflow = false;
        while (pattern[i] != '*' and pattern[i] != '?' and (!in_bracket or pattern[i] != ']')) {
            if (pattern[i] == 0) {
                if (overflow) return 0;
                pattern += i;
                pos += j;
                break;
            } else if (pattern[i] == '[') {
                in_bracket = true;
            } else if (pattern[i] == '\\' and !search.has(NOESCAPE)) {
                // Inside brackets a backslash is not special, so with a ']' next the expression is complete.
                if (in_bracket and pattern[i + 1] == ']') break;
                // A backslash at the end never matches.
                if (pattern[i + 1] == 0) return 0;
                i += 1;
            }
            const char = pattern[i];
            if (char == '/') {
                if (overflow) return 0;
                in_bracket = false;
            }
            // If this may be inside a bracket expression, it matters only later that it does not fit: a long
            // expression may well have short matches.
            if (pos + j + 1 < PATH_MAX) {
                buf[pos + j] = char;
                j += 1;
            } else if (in_bracket) {
                overflow = true;
            } else {
                return 0;
            }
            i += 1;
            if (char == '/') {
                pattern += i;
                pos += j;
                i = 0;
                j = 0;
            }
            // The path is another one now.
            file_type = 0;
        }
        buf[pos] = 0;

        if (pattern[0] == 0) return search.finish(pos, file_type);

        var separator = std.mem.findScalar(u8, std.mem.span(pattern), '/');
        var separator_char: u8 = '/';
        if (separator) |found| {
            // If the slash has an escape, the pattern for this directory has to end before that.
            if (!search.has(NOESCAPE)) {
                var first = found;
                while (first > 0 and pattern[first - 1] == '\\') first -= 1;
                if ((found - first) % 2 != 0) {
                    separator = found - 1;
                    separator_char = '\\';
                }
            }
        }

        const dir = opendir(if (pos != 0) buf else ".") orelse return search.fail(std.c._errno().*);
        const errno_before = std.c._errno().*;
        const result = search.readDirectory(dir, pos, pattern, separator, separator_char);
        if (result == 0) std.c._errno().* = errno_before;
        return result;
    }

    /// Goes on below each entry of `dir`, which matches the first component of the pattern.
    fn readDirectory(search: *Search, dir: *anyopaque, pos: usize, pattern: [*:0]u8, separator: ?usize, separator_char: u8) c_int {
        const match_flags = (if (search.has(NOESCAPE)) @as(c_int, fnm.NOESCAPE) else 0) |
            (if (search.has(PERIOD)) 0 else @as(c_int, fnm.PERIOD));
        while (true) {
            std.c._errno().* = 0;
            const entry = readdir(dir) orelse break;
            // Skip what is no directory when there is pattern left.
            if (separator != null and entry.type != 0 and entry.type != linux.DT.DIR and entry.type != linux.DT.LNK) continue;

            const name: [*:0]const u8 = @ptrCast(&entry.name);
            const len = std.mem.len(name);
            if (len >= PATH_MAX - pos) continue;

            {
                if (separator) |at| pattern[at] = 0;
                defer if (separator) |at| {
                    pattern[at] = separator_char;
                };
                if (fnm.fnmatch(pattern, name, match_flags) != 0) continue;

                // With GLOB_PERIOD, do not match . and .. unless they would match without it.
                const is_dots = std.mem.eql(u8, name[0..len], ".") or std.mem.eql(u8, name[0..len], "..");
                if (separator != null and search.has(PERIOD) and is_dots and
                    fnm.fnmatch(pattern, name, match_flags | fnm.PERIOD) != 0) continue;
            }

            @memcpy(search.buf[pos..][0 .. len + 1], name[0 .. len + 1]);
            const rest: [*:0]u8 = if (separator) |at| pattern + at else @constCast("");
            const result = search.run(pos + len, entry.type, rest);
            if (result != 0) {
                _ = closedir(dir);
                return result;
            }
        }
        const read_error = std.c._errno().*;
        _ = closedir(dir);
        return if (read_error != 0) search.fail(read_error) else 0;
    }

    /// Adds the path if it exists.
    fn finish(search: *Search, len: usize, known_type: u8) c_int {
        const buf = &search.buf;
        var file_type = known_type;
        // To mark directories, the type of a symlink says nothing; that of its target counts. Try it first
        // unless this is known to be no symlink. If that fails, or the type does not matter, the file itself
        // tells whether it exists, so that broken symlinks are found.
        if (search.has(MARK) and (file_type == 0 or file_type == linux.DT.LNK)) {
            if (modeOf(buf, 0)) |mode| {
                file_type = if (mode & linux.S.IFMT == linux.S.IFDIR) linux.DT.DIR else linux.DT.REG;
            }
        }
        if (file_type == 0 and modeOf(buf, linux.AT.SYMLINK_NOFOLLOW) == null) {
            const err = std.c._errno().*;
            return if (err != @backingInt(std.c.E.NOENT)) search.fail(err) else 0;
        }
        search.matches.append(buf[0..len], search.has(MARK) and file_type == linux.DT.DIR) catch return NOSPACE;
        return 0;
    }

    /// Puts the home directory that a pattern with a tilde names into the path. Sets `pattern` to the rest
    /// and `pos` to the length of the path.
    fn expandTilde(search: *Search, pattern: *[*:0]u8, pos: *usize) c_int {
        const user = pattern.* + 1;
        const user_len = std.mem.findScalar(u8, std.mem.span(user), '/') orelse std.mem.len(user);
        const delimiter = user[user_len];
        pattern.* = user + user_len;
        if (delimiter != 0) {
            user[user_len] = 0;
            pattern.* += 1;
        }

        const buf = &search.buf;
        const from_environment = if (user[0] == 0) std.c.getenv("HOME") else null;
        const home: [*:0]const u8 = from_environment orelse blk: {
            var entry: Passwd = undefined;
            var result: ?*Passwd = null;
            const err = if (user[0] != 0)
                getpwnam_r(user, &entry, buf, PATH_MAX, &result)
            else
                getpwuid_r(std.c.getuid(), &entry, buf, PATH_MAX, &result);
            if (err == @backingInt(std.c.E.NOMEM)) return NOSPACE;
            if (err != 0 or result == null) return NOMATCH;
            break :blk entry.dir orelse return NOMATCH;
        };

        // `home` may be a later part of `buf`.
        var i: usize = 0;
        while (i < PATH_MAX - 2 and home[i] != 0) : (i += 1) buf[i] = home[i];
        if (home[i] != 0) return NOMATCH;
        buf[i] = delimiter;
        if (delimiter != 0) {
            i += 1;
            buf[i] = 0;
        }
        pos.* = i;
        return 0;
    }
};

fn ignoreError(path: [*:0]const u8, err: c_int) callconv(.c) c_int {
    _ = path;
    _ = err;
    return 0;
}

fn glob(noalias pattern: [*:0]const u8, flags: c_int, onError: ?ErrorFn, noalias g: *Glob) callconv(.c) c_int {
    var offset = if (flags & DOOFFS != 0) g.offset else 0;
    if (flags & APPEND == 0) {
        g.offset = offset;
        g.count = 0;
        g.paths = null;
    }

    var search: Search = .{ .flags = flags, .onError = onError orelse &ignoreError, .buf = undefined };
    const matches = &search.matches;
    const pattern_len = std.mem.len(pattern);
    var result: c_int = 0;
    if (pattern_len != 0) {
        const memory: [*]u8 = @ptrCast(std.c.malloc(pattern_len + 1) orelse return NOSPACE);
        defer std.c.free(memory);
        @memcpy(memory[0 .. pattern_len + 1], pattern[0 .. pattern_len + 1]);
        var rest: [*:0]u8 = @ptrCast(memory);
        var pos: usize = 0;
        search.buf[0] = 0;
        if (flags & (TILDE | TILDE_CHECK) != 0 and rest[0] == '~') result = search.expandTilde(&rest, &pos);
        if (result == 0) result = search.run(pos, 0, rest);
    }
    if (result == NOSPACE) {
        matches.free();
        return NOSPACE;
    }

    if (matches.first == null) {
        if (flags & NOCHECK != 0) {
            matches.append(pattern[0..pattern_len], false) catch return NOSPACE;
        } else if (result == 0) {
            return NOMATCH;
        }
    }
    var count: usize = 0;
    var next = matches.first;
    while (next) |match| : (next = match.next) count += 1;

    const appending = flags & APPEND != 0;
    const old_count = if (appending) g.count else 0;
    const size = (offset + old_count + count + 1) * @sizeOf(?[*:0]u8);
    const memory = if (appending) std.c.realloc(@ptrCast(g.paths), size) else std.c.malloc(size);
    const paths: [*]?[*:0]u8 = @ptrCast(@alignCast(memory orelse {
        matches.free();
        return NOSPACE;
    }));
    g.paths = paths;
    if (!appending) @memset(paths[0..offset], null);
    offset += old_count;

    next = matches.first;
    for (paths[offset..][0..count]) |*path| {
        const match = next.?;
        path.* = @ptrCast(match.name());
        next = match.next;
    }
    paths[offset + count] = null;
    g.count += count;

    if (flags & NOSORT == 0) std.mem.sortUnstable(?[*:0]u8, paths[offset..][0..count], {}, pathLessThan);
    return result;
}

fn pathLessThan(_: void, a: ?[*:0]u8, b: ?[*:0]u8) bool {
    return std.mem.orderZ(u8, a.?, b.?) == .lt;
}

fn globfree(g: *Glob) callconv(.c) void {
    if (g.paths) |paths| {
        for (paths[g.offset..][0..g.count]) |path| std.c.free(Match.ofName(path.?));
    }
    std.c.free(@ptrCast(g.paths));
    g.count = 0;
    g.paths = null;
}
