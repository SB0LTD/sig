//! musl's `dirent` folder: reading directories.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../c.sig").symbol;

const files = @import("stat.sig");
const sys = @import("sys/call.sig");
const call = sys.call;

extern "c" fn calloc(usize, usize) ?*anyopaque;
extern "c" fn malloc(usize) ?*anyopaque;
extern "c" fn realloc(?*anyopaque, usize) ?*anyopaque;
extern "c" fn free(?*anyopaque) void;
extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn close(c_int) c_int;
extern "c" fn lseek(c_int, i64, c_int) i64;
extern "c" fn strcoll([*:0]const u8, [*:0]const u8) c_int;
extern "c" fn strverscmp([*:0]const u8, [*:0]const u8) c_int;
extern "c" fn qsort(?*anyopaque, usize, usize, *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int) void;
extern "c" fn __lock(*c_int) void;
extern "c" fn __unlock(*c_int) void;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&opendir, "opendir");
        symbol(&fdopendir, "fdopendir");
        symbol(&closedir, "closedir");
        symbol(&dirfd, "dirfd");
        symbol(&readdir, "readdir");
        symbol(&readdir_r, "readdir_r");
        symbol(&rewinddir, "rewinddir");
        symbol(&seekdir, "seekdir");
        symbol(&telldir, "telldir");
        symbol(&scandir, "scandir");
        symbol(&alphasort, "alphasort");
        symbol(&versionsort, "versionsort");
    }
}

/// `struct dirent`, as the system gives it: `reclen` bytes of it are there.
pub const Dirent = extern struct {
    ino: c_ulonglong,
    off: c_longlong,
    reclen: c_ushort,
    type: u8,
    name: [256]u8,

    fn nameZ(entry: *const Dirent) [*:0]const u8 {
        return @ptrCast(&entry.name);
    }
};

pub const Dir = extern struct {
    tell: i64,
    fd: c_int,
    pos: c_int,
    end: c_int,
    lock: [1]c_int,
    buf: [2048]u8 align(8),
};

fn newDir(fd: c_int) ?*Dir {
    const dir: *Dir = @ptrCast(@alignCast(calloc(1, @sizeOf(Dir)) orelse return null));
    dir.fd = fd;
    return dir;
}

pub fn opendir(name: [*:0]const u8) callconv(.c) ?*Dir {
    const fd = open(name, sys.O.RDONLY | sys.O.DIRECTORY | sys.O.CLOEXEC);
    if (fd < 0) return null;
    return newDir(fd) orelse {
        _ = call(.close, .{fd});
        return null;
    };
}

pub fn fdopendir(fd: c_int) callconv(.c) ?*Dir {
    var st: files.Stat = undefined;
    if (files.fstat(fd, &st) < 0) return null;
    if (call(sys.nr.fcntl, .{ fd, sys.F.GETFL }) & sys.O.PATH != 0) {
        sys.setErrno(.BADF);
        return null;
    }
    if (st.mode & files.S.IFMT != files.S.IFDIR) {
        sys.setErrno(.NOTDIR);
        return null;
    }
    const dir = newDir(fd) orelse return null;
    _ = call(sys.nr.fcntl, .{ fd, sys.F.SETFD, sys.FD_CLOEXEC });
    return dir;
}

pub fn closedir(dir: *Dir) callconv(.c) c_int {
    const r = close(dir.fd);
    free(dir);
    return r;
}

fn dirfd(dir: *Dir) callconv(.c) c_int {
    return dir.fd;
}

pub fn readdir(dir: *Dir) callconv(.c) ?*Dirent {
    if (dir.pos >= dir.end) {
        const len = call(.getdents64, .{ dir.fd, &dir.buf, dir.buf.len });
        if (len <= 0) {
            // A directory that was removed has no entries.
            if (len < 0 and len != sys.neg(.NOENT)) std.c._errno().* = @intCast(-len);
            return null;
        }
        dir.end = @intCast(len);
        dir.pos = 0;
    }
    const entry: *Dirent = @ptrCast(@alignCast(&dir.buf[@intCast(dir.pos)]));
    dir.pos += entry.reclen;
    dir.tell = entry.off;
    return entry;
}

fn copyEntry(to: *anyopaque, entry: *const Dirent) void {
    const bytes: [*]const u8 = @ptrCast(entry);
    @memcpy(@as([*]u8, @ptrCast(to))[0..entry.reclen], bytes[0..entry.reclen]);
}

fn readdir_r(noalias dir: *Dir, noalias buf: *Dirent, noalias result: *?*Dirent) callconv(.c) c_int {
    const errno = std.c._errno();
    const before = errno.*;
    __lock(&dir.lock[0]);
    errno.* = 0;
    const entry = readdir(dir);
    const err = errno.*;
    if (err == 0) {
        errno.* = before;
        if (entry) |from| copyEntry(buf, from);
    }
    __unlock(&dir.lock[0]);
    if (err == 0) result.* = if (entry != null) buf else null;
    return err;
}

fn moveTo(dir: *Dir, off: i64) void {
    __lock(&dir.lock[0]);
    const place = lseek(dir.fd, off, 0);
    dir.tell = if (off == 0) 0 else place;
    dir.pos = 0;
    dir.end = 0;
    __unlock(&dir.lock[0]);
}

fn rewinddir(dir: *Dir) callconv(.c) void {
    moveTo(dir, 0);
}

fn seekdir(dir: *Dir, off: c_long) callconv(.c) void {
    moveTo(dir, off);
}

fn telldir(dir: *Dir) callconv(.c) c_long {
    return @truncate(dir.tell);
}

const Compare = *const fn (*const *const Dirent, *const *const Dirent) callconv(.c) c_int;

fn scandir(
    path: [*:0]const u8,
    result: *?[*]*Dirent,
    select: ?*const fn (*const Dirent) callconv(.c) c_int,
    compare: ?Compare,
) callconv(.c) c_int {
    const errno = std.c._errno();
    const before = errno.*;
    const dir = opendir(path) orelse return -1;

    var names: ?[*]*Dirent = null;
    var n: usize = 0;
    var room: usize = 0;
    // What fails leaves its error.
    while (true) {
        errno.* = 0;
        const entry = readdir(dir) orelse break;
        if (select) |wanted| if (wanted(entry) == 0) continue;
        if (n >= room) {
            const more = 2 * room + 1;
            if (more > std.math.maxInt(usize) / @sizeOf(*Dirent)) {
                sys.setErrno(.NOMEM);
                break;
            }
            names = @ptrCast(@alignCast(realloc(@ptrCast(names), more * @sizeOf(*Dirent)) orelse break));
            room = more;
        }
        const copy = malloc(entry.reclen) orelse break;
        copyEntry(copy, entry);
        names.?[n] = @ptrCast(@alignCast(copy));
        n += 1;
    }
    const err = errno.*;
    _ = closedir(dir);

    if (err != 0) {
        for (0..n) |i| free(names.?[i]);
        free(@ptrCast(names));
        errno.* = err;
        return -1;
    }
    errno.* = before;
    if (compare) |f| if (names) |all| qsort(@ptrCast(all), n, @sizeOf(*Dirent), @ptrCast(f));
    result.* = names;
    return @intCast(n);
}

fn alphasort(a: *const *const Dirent, b: *const *const Dirent) callconv(.c) c_int {
    return strcoll(a.*.nameZ(), b.*.nameZ());
}

fn versionsort(a: *const *const Dirent, b: *const *const Dirent) callconv(.c) c_int {
    return strverscmp(a.*.nameZ(), b.*.nameZ());
}

test "the layout that the system fills in" {
    try std.testing.expectEqual(19, @offsetOf(Dirent, "name"));
    try std.testing.expectEqual(0, @offsetOf(Dir, "buf") % 8);
}
