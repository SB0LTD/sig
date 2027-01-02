//! Names of files: their parts, their real form, and walks through directories.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const directory = @import("../dirent.sig");
const files = @import("../stat.sig");
const sys = @import("../sys/call.sig");
const S = files.S;

extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn strdup([*:0]const u8) ?[*:0]u8;
extern "c" fn getcwd(?[*]u8, usize) ?[*:0]u8;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&basename, "basename");
        symbol(&basename, "__xpg_basename");
        symbol(&dirname, "dirname");
        symbol(&realpath, "realpath");
        symbol(&nftw, "nftw");
    }
}

const path_max = 4096;

var dot = ".".*;
var slash = "/".*;

/// Both change the text, and give a part of it.
fn basename(given: ?[*:0]u8) callconv(.c) [*:0]u8 {
    const s = std.mem.span(given orelse return &dot);
    if (s.len == 0) return &dot;
    var end = s.len;
    while (end > 1 and s[end - 1] == '/') : (end -= 1) s[end - 1] = 0;
    var start = end - 1;
    while (start != 0 and s[start - 1] != '/') start -= 1;
    return s.ptr + start;
}

fn dirname(given: ?[*:0]u8) callconv(.c) [*:0]u8 {
    const s = std.mem.span(given orelse return &dot);
    if (s.len == 0) return &dot;
    var end = std.mem.trimEnd(u8, s, "/").len;
    if (end == 0) return &slash;
    while (end != 0 and s[end - 1] != '/') end -= 1;
    if (end == 0) return &dot;
    end = std.mem.trimEnd(u8, s[0..end], "/").len;
    if (end == 0) return &slash;
    s[end] = 0;
    return s.ptr;
}

fn failNull(comptime e: sys.E) ?[*:0]u8 {
    sys.setErrno(e);
    return null;
}

fn slashes(s: []const u8) usize {
    var n: usize = 0;
    while (s[n] == '/') n += 1;
    return n;
}

/// Takes the next part from the stack of parts that are left, with the slashes behind it. What is
/// not a link moves to the output, and what a link contains goes onto the stack.
fn realpath(noalias name_z: ?[*:0]const u8, noalias resolved: ?[*]u8) callconv(.c) ?[*:0]u8 {
    const symloop_max = 40;
    var stack: [path_max + 1]u8 = undefined;
    var output: [path_max]u8 = undefined;

    const name = std.mem.span(name_z orelse return failNull(.INVAL));
    if (name.len == 0) return failNull(.NOENT);
    if (name.len >= path_max) return failNull(.NAMETOOLONG);

    var p = stack.len - name.len - 1;
    var q: usize = 0;
    @memcpy(stack[p..][0..name.len], name);
    stack[stack.len - 1] = 0;
    // What is before has to be a directory.
    var check_dir = false;
    // How often the output starts with "../".
    var ups: usize = 0;
    var links: usize = 0;

    restart: while (true) {
        while (true) : (p += slashes(stack[p..])) {
            // "/" or "//" is a part, and starts from nothing.
            if (stack[p] == '/') {
                check_dir = false;
                ups = 0;
                output[0] = '/';
                q = 1;
                p += 1;
                // Exactly two slashes at the start are special.
                if (stack[p] == '/' and stack[p + 1] != '/') {
                    output[1] = '/';
                    q = 2;
                }
                continue;
            }
            const part_len = partLen(stack[p..]);
            if (part_len == 0 and !check_dir) break :restart;

            if (part_len == 1 and stack[p] == '.') {
                p += 1;
                continue;
            }

            // The part goes to the output at least for a while, to ask whether it is a link.
            var len = part_len;
            if (q != 0 and output[q - 1] != '/') {
                if (p == 0) return failNull(.NAMETOOLONG);
                p -= 1;
                stack[p] = '/';
                len += 1;
            }
            if (q + len >= path_max) return failNull(.NAMETOOLONG);
            @memcpy(output[q..][0..len], stack[p..][0..len]);
            output[q + len] = 0;
            p += len;

            var ask = true;
            const up = part_len == 2 and stack[p - 2] == '.' and stack[p - 1] == '.';
            if (up) {
                // Parts that it could take back come after the "../"s. If there are none, this
                // is another one, for the current directory at the end.
                if (q <= 3 * ups) {
                    ups += 1;
                    q += len;
                    continue;
                }
                // A part before that is known to be a directory needs no question.
                ask = check_dir;
            }

            if (ask) {
                const r = sys.ret(readLink(@ptrCast(&output), stack[0..p]));
                if (r == p) return failNull(.NAMETOOLONG);
                if (r == 0) return failNull(.NOENT);
                if (r > 0) {
                    links += 1;
                    if (links == symloop_max) return failNull(.LOOP);
                    const link_len: usize = @intCast(r);
                    // No second slash where the two meet.
                    if (stack[link_len - 1] == '/') p += slashes(stack[p..]);
                    p -= link_len;
                    @memmove(stack[p..][0..link_len], stack[0..link_len]);
                    continue :restart;
                }
                if (!sys.errnoIs(.INVAL)) return null;
            }

            // It is not a link.
            check_dir = false;
            if (up) {
                while (q != 0 and output[q - 1] != '/') q -= 1;
                if (q > 1 and (q > 2 or output[0] != '/')) q -= 1;
                continue;
            }
            if (part_len != 0) q += len;
            check_dir = stack[p] != 0;
        }
    }

    output[q] = 0;
    if (output[0] != '/') {
        if (getcwd(&stack, stack.len) == null) return null;
        var len = std.mem.findScalar(u8, &stack, 0).?;
        // The "../"s at the start.
        p = 0;
        while (ups != 0) : (ups -= 1) {
            while (len > 1 and stack[len - 1] != '/') len -= 1;
            if (len > 1) len -= 1;
            p += 2;
            if (p < q) p += 1;
        }
        if (q != p and stack[len - 1] != '/') {
            stack[len] = '/';
            len += 1;
        }
        const rest = q - p;
        if (len + rest + 1 >= path_max) return failNull(.NAMETOOLONG);
        @memmove(output[len..][0 .. rest + 1], output[p..][0 .. rest + 1]);
        @memcpy(output[0..len], stack[0..len]);
        q = len + rest;
    }
    const to = resolved orelse return strdup(@ptrCast(&output));
    @memcpy(to[0 .. q + 1], output[0 .. q + 1]);
    return @ptrCast(to);
}

fn partLen(s: []const u8) usize {
    var n: usize = 0;
    while (s[n] != '/' and s[n] != 0) n += 1;
    return n;
}

/// With no room, 0 bytes of a link fit, and the caller sees that the room is full.
fn readLink(path: [*:0]const u8, buf: []u8) isize {
    var dummy: [1]u8 = undefined;
    const r = sys.call(.readlinkat, .{
        sys.AT.FDCWD, path, if (buf.len == 0) @as([*]u8, &dummy) else buf.ptr, @max(buf.len, 1),
    });
    return if (buf.len == 0) @min(r, 0) else r;
}

// Walks.

const Ftw = extern struct { base: c_int, level: c_int };
const Visit = *const fn ([*:0]const u8, *const files.Stat, c_int, *Ftw) callconv(.c) c_int;

/// What the function of the program gets to know about a file.
const Type = struct {
    const F = 1;
    const D = 2;
    const DNR = 3;
    const NS = 4;
    const SL = 5;
    const DP = 6;
    const SLN = 7;
};

const Walk = struct {
    /// The name of the current file, and room for longer ones.
    path: [path_max + 1]u8,
    visit: Visit,
    physical: bool,
    one_file_system: bool,
    depth_first: bool,

    const Parent = struct {
        before: ?*const Parent,
        dev: c_ulonglong,
        ino: c_ulonglong,
        level: c_int,
        /// Where the names of its files start.
        base: usize,
    };

    fn pathZ(w: *const Walk) [*:0]const u8 {
        return @ptrCast(&w.path);
    }

    /// The file whose name has `len` bytes in `path`. `fd_limit` is how many directories may be
    /// open.
    fn step(w: *Walk, len: usize, fd_limit: c_int, parent: ?*const Parent) c_int {
        const plain_len = if (len != 0 and w.path[len - 1] == '/') len - 1 else len;
        var st: files.Stat = undefined;
        st.dev = 0;
        st.ino = 0;
        var kind: c_int = undefined;
        const r = if (w.physical) files.lstat(w.pathZ(), &st) else files.stat(w.pathZ(), &st);
        if (r < 0) {
            if (!w.physical and sys.errnoIs(.NOENT) and files.lstat(w.pathZ(), &st) == 0) {
                kind = Type.SLN;
            } else {
                if (!sys.errnoIs(.ACCES)) return -1;
                kind = Type.NS;
            }
        } else kind = switch (st.mode & S.IFMT) {
            S.IFDIR => if (w.depth_first) Type.DP else Type.D,
            S.IFLNK => if (w.physical) Type.SL else Type.SLN,
            else => Type.F,
        };

        if (parent) |h| if (w.one_file_system and kind != Type.NS and st.dev != h.dev) return 0;

        const this: Parent = .{
            .before = parent,
            .dev = st.dev,
            .ino = st.ino,
            .level = if (parent) |h| h.level + 1 else 0,
            .base = plain_len + 1,
        };
        var info: Ftw = .{
            .level = this.level,
            .base = @intCast(if (parent) |h| h.base else w.lastPart(plain_len)),
        };

        const is_dir = kind == Type.D or kind == Type.DP;
        var fd: c_int = -1;
        var err: c_int = 0;
        if (is_dir) {
            fd = open(w.pathZ(), sys.O.RDONLY);
            err = std.c._errno().*;
            if (fd < 0 and sys.errnoIs(.ACCES)) kind = Type.DNR;
            if (fd_limit == 0) _ = sys.call(.close, .{fd});
        }

        if (!w.depth_first) {
            const answer = w.visit(w.pathZ(), &st, kind, &info);
            if (answer != 0) return answer;
        }

        // A link to a directory above would never end.
        var above = parent;
        while (above) |h| : (above = h.before) {
            if (h.dev == st.dev and h.ino == st.ino) return 0;
        }

        if ((kind == Type.D or kind == Type.DP) and fd_limit != 0) {
            if (fd < 0) {
                std.c._errno().* = err;
                return -1;
            }
            const dir = directory.fdopendir(fd) orelse {
                _ = sys.call(.close, .{fd});
                return -1;
            };
            const answer = w.entries(dir, len, plain_len, fd_limit - 1, &this);
            _ = directory.closedir(dir);
            if (answer != 0) return answer;
        }

        w.path[len] = 0;
        return if (w.depth_first) w.visit(w.pathZ(), &st, kind, &info) else 0;
    }

    fn entries(w: *Walk, dir: *directory.Dir, len: usize, plain_len: usize, fd_limit: c_int, this: *const Parent) c_int {
        while (directory.readdir(dir)) |entry| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len >= path_max - len) return sys.fail(.NAMETOOLONG);
            w.path[plain_len] = '/';
            const end = plain_len + 1 + name.len;
            @memcpy(w.path[plain_len + 1 .. end], name);
            w.path[end] = 0;
            const answer = w.step(end, fd_limit, this);
            if (answer != 0) return answer;
        }
        return 0;
    }

    /// Where the last part of the name that the program gave starts.
    fn lastPart(w: *const Walk, plain_len: usize) usize {
        var k = plain_len;
        while (k != 0 and w.path[k] == '/') k -= 1;
        while (k != 0 and w.path[k - 1] != '/') k -= 1;
        return k;
    }
};

pub fn nftw(path: [*:0]const u8, visit: Visit, fd_limit: c_int, flags: c_int) callconv(.c) c_int {
    const FTW_PHYS = 1;
    const FTW_MOUNT = 2;
    const FTW_DEPTH = 8;
    if (fd_limit <= 0) return 0;
    const name = std.mem.span(path);
    if (name.len > path_max) return sys.fail(.NAMETOOLONG);

    var walk: Walk = .{
        .path = undefined,
        .visit = visit,
        .physical = flags & FTW_PHYS != 0,
        .one_file_system = flags & FTW_MOUNT != 0,
        .depth_first = flags & FTW_DEPTH != 0,
    };
    @memcpy(walk.path[0..name.len], name);
    walk.path[name.len] = 0;

    const disable = 1;
    var state: c_int = undefined;
    _ = pthread_setcancelstate(disable, &state);
    const r = walk.step(name.len, fd_limit, null);
    _ = pthread_setcancelstate(state, null);
    return r;
}

test "the parts of names" {
    const cases = [_][3][]const u8{
        .{ "/usr/lib", "/usr", "lib" }, .{ "/usr/", "/", "usr" }, .{ "usr", ".", "usr" },
        .{ "/", "/", "/" },             .{ ".", ".", "." },       .{ "..", ".", ".." },
        .{ "", ".", "." },              .{ "a//b//", "a", "b" },  .{ "///", "/", "/" },
    };
    for (cases) |case| {
        var buf: [16]u8 = undefined;
        for (case[1..], 0..) |expected, i| {
            @memcpy(buf[0..case[0].len], case[0]);
            buf[case[0].len] = 0;
            const name: [*:0]u8 = @ptrCast(&buf);
            try std.testing.expectEqualStrings(expected, std.mem.span(if (i == 0) dirname(name) else basename(name)));
        }
    }
}
