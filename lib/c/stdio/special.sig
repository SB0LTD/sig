//! Streams that are no plain files: memory, functions of the program, processes, temporary files. And
//! the functions of <stdio.h> that take the name of a file.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const io = @import("impl.sig");
const core = @import("core.sig");
const chars = @import("chars.sig");
const randomName = @import("../temp.sig").randomName;
const FILE = io.FILE;
const Flag = io.Flag;
const off_t = io.off_t;
const wchar_t = io.wchar_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&fmemopen, "fmemopen");
        symbol(&open_memstream, "open_memstream");
        symbol(&open_wmemstream, "open_wmemstream");
        symbol(&fopencookie, "fopencookie");
        symbol(&popen, "popen");
        symbol(&pclose, "pclose");
        symbol(&tmpfile, "tmpfile");
        symbol(&tmpnam, "tmpnam");
        symbol(&tempnam, "tempnam");
        symbol(&remove, "remove");
        symbol(&rename, "rename");
        symbol(&perror, "perror");
    }
}

fn add(f: *FILE) *FILE {
    if (!io.isThreaded()) f.lock = -1;
    return core.openListAdd(f);
}

fn nothingToClose(_: *FILE) callconv(.c) c_int {
    return 0;
}

/// The new position in a stream in memory, which may be up to `limit`.
fn seekInMemory(offset: off_t, whence: c_int, at: usize, end: usize, limit: usize) ?usize {
    const base: off_t = @intCast(switch (whence) {
        linux.SEEK.SET => 0,
        linux.SEEK.CUR => at,
        linux.SEEK.END => end,
        else => {
            io.fail(.INVAL);
            return null;
        },
    });
    if (offset < -base or offset > @as(off_t, @intCast(limit)) - base) {
        io.fail(.INVAL);
        return null;
    }
    return @intCast(base + offset);
}

// A stream in the program's memory, of fixed size.

const Memory = extern struct {
    f: FILE,
    at: usize,
    len: usize,
    size: usize,
    memory: [*]u8,
    append: bool,
    buf: [io.unget + io.buffer_size]u8,

    fn of(f: *FILE) *Memory {
        return @alignCast(@fieldParentPtr("f", f));
    }

    fn seek(f: *FILE, offset: off_t, whence: c_int) callconv(.c) off_t {
        const m = of(f);
        m.at = seekInMemory(offset, whence, m.at, m.len, m.size) orelse return -1;
        return @intCast(m.at);
    }

    /// Copies what is there, at most `out`.
    fn take(m: *Memory, out: []u8) usize {
        const n = @min(out.len, m.len -| m.at);
        if (n != 0) @memcpy(out[0..n], m.memory[m.at..][0..n]);
        m.at += n;
        return n;
    }

    fn read(f: *FILE, out: [*c]u8, len: usize) callconv(.c) usize {
        const m = of(f);
        const n = m.take(out[0..len]);
        if (n < len) f.flags |= Flag.at_end;
        f.rpos = f.buf;
        f.rend = f.buf + m.take(f.buf[0..f.buf_size]);
        return n;
    }

    fn write(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
        const m = of(f);
        const before = f.pending();
        if (before != 0) {
            f.wpos = f.wbase;
            if (write(f, f.wbase, before) < before) return 0;
        }
        if (m.append) m.at = m.len;
        const n = @min(len, m.size - m.at);
        if (n != 0) @memcpy(m.memory[m.at..][0..n], bytes[0..n]);
        m.at += n;
        if (m.at > m.len) {
            m.len = m.at;
            if (m.len < m.size) {
                m.memory[m.len] = 0;
            } else if ((f.flags & Flag.no_read) != 0 and m.size != 0) {
                m.memory[m.size - 1] = 0;
            }
        }
        return n;
    }
};

fn fmemopen(noalias given: ?[*]u8, size: usize, noalias mode: [*:0]const u8) callconv(.c) ?*FILE {
    if (!core.validMode(mode)) return null;
    if (given == null and size > std.math.maxInt(isize)) {
        io.fail(.NOMEM);
        return null;
    }
    // Without memory of the program it is behind the stream.
    const m = core.allocate(Memory, if (given == null) size else 0) orelse return null;
    const memory = given orelse (@as([*]u8, @ptrCast(m)) + @sizeOf(Memory));
    if (given == null and size != 0) @memset(memory[0..size], 0);

    m.f = .{
        .flags = core.restrictions(mode),
        .fd = -1,
        .lbf = io.eof,
        .buf = @as([*]u8, &m.buf) + io.unget,
        .buf_size = io.buffer_size,
        .cookie = m,
        .read = &Memory.read,
        .write = &Memory.write,
        .seek = &Memory.seek,
        .close = &nothingToClose,
    };
    m.at = 0;
    m.len = 0;
    m.size = size;
    m.memory = memory;
    m.append = mode[0] == 'a';
    switch (mode[0]) {
        'r' => m.len = size,
        'a' => {
            m.len = if (size == 0) 0 else std.mem.findScalar(u8, memory[0..size], 0) orelse size;
            m.at = m.len;
        },
        else => if (m.f.flags == 0 and size != 0) {
            memory[0] = 0;
        },
    }
    return add(&m.f);
}

// A stream that writes to memory, which grows. `T` is `u8` or `wchar_t`.

fn Growing(comptime T: type) type {
    return extern struct {
        f: FILE,
        memory_out: *?[*]T,
        size_out: *usize,
        at: usize,
        memory: [*]T,
        len: usize,
        room: usize,
        state: chars.MbState,
        buf: [if (T == u8) io.buffer_size else 1]u8,

        const Stream = @This();
        const limit = std.math.maxInt(isize) / @sizeOf(T);

        fn of(f: *FILE) *Stream {
            return @alignCast(@fieldParentPtr("f", f));
        }

        fn seek(f: *FILE, offset: off_t, whence: c_int) callconv(.c) off_t {
            const s = of(f);
            s.at = seekInMemory(offset, whence, s.at, s.len, limit) orelse return -1;
            s.state = .{};
            return @intCast(s.at);
        }

        fn write(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
            const s = of(f);
            const before = f.pending();
            if (before != 0) {
                f.wpos = f.wbase;
                if (write(f, f.wbase, before) < before) return 0;
            }
            if (len + s.at >= s.room) {
                const room = (2 * s.room + 1) | (s.at + len + 1);
                if (room > limit) return 0;
                const memory: [*]T = @ptrCast(@alignCast(std.c.realloc(s.memory, room * @sizeOf(T)) orelse return 0));
                s.memory = memory;
                s.memory_out.* = memory;
                @memset(memory[s.room..room], 0);
                s.room = room;
            }
            if (T == u8) {
                if (len != 0) @memcpy(s.memory[s.at..][0..len], bytes[0..len]);
                s.at += len;
            } else {
                var source: [*c]const u8 = bytes;
                const n = mbsnrtowcs(s.memory + s.at, &source, len, s.room - s.at, &s.state);
                if (n == chars.invalid) return 0;
                s.at += n;
            }
            s.len = @max(s.len, s.at);
            s.size_out.* = s.at;
            return len;
        }

        fn open(memory_out: *?[*]T, size_out: *usize) ?*FILE {
            const s = core.allocate(Stream, 0) orelse return null;
            const memory: [*]T = @ptrCast(core.allocate(T, 0) orelse {
                std.c.free(s);
                return null;
            });
            memory[0] = 0;
            s.* = .{
                .f = .{
                    .flags = Flag.no_read,
                    .fd = -1,
                    .buf = &s.buf,
                    .buf_size = if (T == u8) io.buffer_size else 0,
                    .lbf = io.eof,
                    .cookie = s,
                    .write = &write,
                    .seek = &seek,
                    .close = &nothingToClose,
                    .mode = if (T == u8) -1 else 0,
                },
                .memory_out = memory_out,
                .size_out = size_out,
                .at = 0,
                .memory = memory,
                .len = 0,
                .room = 0,
                .state = .{},
                .buf = undefined,
            };
            memory_out.* = memory;
            size_out.* = 0;
            if (T != u8) {
                s.f.lock = -1;
                _ = chars.fwide(&s.f, 1);
                s.f.lock = 0;
            }
            return add(&s.f);
        }
    };
}

extern "c" fn mbsnrtowcs(?[*]wchar_t, *[*c]const u8, usize, usize, *chars.MbState) usize;

fn open_memstream(memory: *?[*]u8, size: *usize) callconv(.c) ?*FILE {
    return Growing(u8).open(memory, size);
}

fn open_wmemstream(memory: *?[*]wchar_t, size: *usize) callconv(.c) ?*FILE {
    return Growing(wchar_t).open(memory, size);
}

// A stream of the program's functions.

const CookieFunctions = extern struct {
    read: ?*const fn (?*anyopaque, [*c]u8, usize) callconv(.c) isize,
    write: ?*const fn (?*anyopaque, [*c]const u8, usize) callconv(.c) isize,
    seek: ?*const fn (?*anyopaque, *off_t, c_int) callconv(.c) c_int,
    close: ?*const fn (?*anyopaque) callconv(.c) c_int,
};

const Cookie = extern struct {
    f: FILE,
    given: ?*anyopaque,
    functions: CookieFunctions,
    buf: [io.unget + io.buffer_size]u8,

    fn of(f: *FILE) *Cookie {
        return @alignCast(@fieldParentPtr("f", f));
    }

    fn read(f: *FILE, out: [*c]u8, len: usize) callconv(.c) usize {
        const c = of(f);
        const through_buffer: usize = @intFromBool(f.buf_size != 0);
        const direct = len - through_buffer;
        const get = c.functions.read orelse return stop(f, 0, -1);

        var done: usize = 0;
        if (direct != 0) {
            const n = get(c.given, out, direct);
            if (n <= 0) return stop(f, 0, n);
            done = @intCast(n);
        }
        if (through_buffer == 0 or len - done > 1) return done;

        f.rpos = f.buf;
        const n = get(c.given, f.buf, f.buf_size);
        if (n <= 0) return stop(f, done, n);
        f.rend = f.buf + @as(usize, @intCast(n));
        out[done] = f.rpos.*;
        f.rpos += 1;
        return done + 1;
    }

    fn stop(f: *FILE, done: usize, status: isize) usize {
        f.flags |= if (status == 0) Flag.at_end else Flag.failed;
        f.rpos = f.buf;
        f.rend = f.buf;
        return done;
    }

    fn write(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
        const c = of(f);
        const before = f.pending();
        const give = c.functions.write orelse return len;
        if (before != 0) {
            f.wpos = f.wbase;
            if (write(f, f.wbase, before) < before) return 0;
        }
        const n = give(c.given, bytes, len);
        if (n >= 0) return @intCast(n);
        f.leaveWriting();
        f.flags |= Flag.failed;
        return 0;
    }

    fn seek(f: *FILE, offset: off_t, whence: c_int) callconv(.c) off_t {
        const c = of(f);
        if (whence < 0 or whence > 2) {
            io.fail(.INVAL);
            return -1;
        }
        const move = c.functions.seek orelse {
            io.fail(.OPNOTSUPP); // ENOTSUP is the same number.
            return -1;
        };
        var at = offset;
        const status = move(c.given, &at, whence);
        return if (status < 0) status else at;
    }

    fn close(f: *FILE) callconv(.c) c_int {
        const c = of(f);
        return if (c.functions.close) |end| end(c.given) else 0;
    }
};

fn fopencookie(given: ?*anyopaque, mode: [*:0]const u8, functions: CookieFunctions) callconv(.c) ?*FILE {
    if (!core.validMode(mode)) return null;
    const c = core.allocate(Cookie, 0) orelse return null;
    c.f = .{
        .flags = core.restrictions(mode),
        .fd = -1,
        .cookie = c,
        .buf = @as([*]u8, &c.buf) + io.unget,
        .buf_size = io.buffer_size,
        .lbf = io.eof,
        .read = &Cookie.read,
        .write = &Cookie.write,
        .seek = &Cookie.seek,
        .close = &Cookie.close,
    };
    c.given = given;
    c.functions = functions;
    return core.openListAdd(&c.f);
}

// Processes.

const SpawnActions = extern struct {
    pad: [2]c_int,
    actions: ?*anyopaque,
    pad_end: [16]c_int,
};
extern "c" fn posix_spawn_file_actions_init(*SpawnActions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(*SpawnActions) c_int;
extern "c" fn posix_spawn_file_actions_addclose(*SpawnActions, c_int) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(*SpawnActions, c_int, c_int) c_int;
extern "c" fn posix_spawn(*c_int, [*:0]const u8, *const SpawnActions, ?*const anyopaque, [*:null]const ?[*:0]const u8, ?[*:null]const ?[*:0]const u8) c_int;
extern "c" fn pipe2(*[2]c_int, c_int) c_int;
extern "c" var __environ: ?[*:null]const ?[*:0]const u8;

fn popen(command: [*:0]const u8, mode: [*:0]const u8) callconv(.c) ?*FILE {
    const ours: u1 = switch (mode[0]) {
        'r' => 0,
        'w' => 1,
        else => {
            io.fail(.INVAL);
            return null;
        },
    };
    const theirs = ours ^ 1;
    var ends: [2]c_int = undefined;
    if (pipe2(&ends, @bitCast(linux.O{ .CLOEXEC = true })) != 0) return null;
    const f = core.fdopen(ends[ours], mode) orelse {
        _ = linux.close(ends[0]);
        _ = linux.close(ends[1]);
        return null;
    };
    const code = spawnShell(f, command, ends[theirs], theirs);
    _ = linux.close(ends[theirs]);
    if (code != 0) {
        _ = core.fclose(f);
        internal.setErrno(code);
        return null;
    }
    if (std.mem.findScalar(u8, std.mem.span(mode), 'e') == null) _ = linux.fcntl(ends[ours], linux.F.SETFD, 0);
    return f;
}

/// Returns the number of an error, or 0.
fn spawnShell(f: *FILE, command: [*:0]const u8, end: c_int, target: c_int) c_int {
    const no_memory = internal.no(.NOMEM);
    var actions: SpawnActions = undefined;
    if (posix_spawn_file_actions_init(&actions) != 0) return no_memory;
    defer _ = posix_spawn_file_actions_destroy(&actions);

    // POSIX: the new process has none of the streams of former calls.
    var each = core.openListLock().*;
    defer core.openListUnlock();
    while (each) |other| : (each = other.next) {
        if (other.pipe_pid != 0 and posix_spawn_file_actions_addclose(&actions, other.fd) != 0) return no_memory;
    }
    if (posix_spawn_file_actions_adddup2(&actions, end, target) != 0) return no_memory;

    const arguments = [_:null]?[*:0]const u8{ "sh", "-c", command };
    var pid: c_int = undefined;
    const code = posix_spawn(&pid, "/bin/sh", &actions, null, &arguments, __environ);
    if (code == 0) f.pipe_pid = pid;
    return code;
}

fn pclose(f: *FILE) callconv(.c) c_int {
    const pid = f.pipe_pid;
    _ = core.fclose(f);
    var status: c_int = undefined;
    while (true) {
        const r: isize = if (@hasField(linux.SYS, "wait4"))
            internal.__syscall(.wait4, .{ pid, &status, 0, 0 })
        else
            internal.__emulate_wait4(pid, &status, 0, null, 0);
        if (r == internal.neg(.INTR)) continue;
        return if (r < 0) @intCast(internal.ret(r)) else status;
    }
}

// Temporary files.

const tries = 100;

fn tmpfile() callconv(.c) ?*FILE {
    var path = "/tmp/tmpfile_XXXXXX".*;
    for (0..tries) |_| {
        _ = randomName(path[path.len - 6 ..].ptr);
        const fd = core.openFile(&path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o600);
        if (fd < 0) continue;
        _ = linux.unlink(&path);
        const f = core.fdopen(fd, "w+");
        if (f == null) _ = linux.close(fd);
        return f;
    }
    return null;
}

/// Puts characters over the last 6 until no file has the name.
fn findFreeName(path: [:0]u8) bool {
    for (0..tries) |_| {
        _ = randomName(path[path.len - 6 ..].ptr);
        var ignored: [1]u8 = undefined;
        if (@as(isize, @bitCast(linux.readlink(path.ptr, &ignored, 1))) == internal.neg(.NOENT)) return true;
    }
    return false;
}

fn tmpnam(out: ?[*]u8) callconv(.c) ?[*]u8 {
    const static = struct {
        var name: [20]u8 = undefined;
    };
    var path = "/tmp/tmpnam_XXXXXX".*;
    if (!findFreeName(&path)) return null;
    const to = out orelse &static.name;
    @memcpy(to[0 .. path.len + 1], path[0 .. path.len + 1]);
    return to;
}

fn tempnam(maybe_dir: ?[*:0]const u8, maybe_prefix: ?[*:0]const u8) callconv(.c) ?[*]u8 {
    const dir = std.mem.span(maybe_dir orelse "/tmp");
    const prefix = std.mem.span(maybe_prefix orelse "temp");
    var path: [linux.PATH_MAX]u8 = undefined;
    const len = dir.len + 1 + prefix.len + 1 + 6;
    if (len >= path.len) {
        io.fail(.NAMETOOLONG);
        return null;
    }
    @memcpy(path[0..dir.len], dir);
    path[dir.len] = '/';
    @memcpy(path[dir.len + 1 ..][0..prefix.len], prefix);
    path[len - 7] = '_';
    path[len] = 0;
    if (!findFreeName(path[0..len :0])) return null;
    const copy: [*]u8 = @ptrCast(std.c.malloc(len + 1) orelse return null);
    @memcpy(copy[0 .. len + 1], path[0 .. len + 1]);
    return copy;
}

// Names of files.

fn remove(path: [*:0]const u8) callconv(.c) c_int {
    var rc = linux.unlink(path);
    if (@as(isize, @bitCast(rc)) == internal.neg(.ISDIR)) rc = linux.rmdir(path);
    return @intCast(io.result(rc));
}

fn rename(old: [*:0]const u8, new: [*:0]const u8) callconv(.c) c_int {
    return @intCast(io.result(linux.rename(old, new)));
}

extern "c" fn strerror(c_int) [*:0]const u8;

fn perror(message: ?[*:0]const u8) callconv(.c) void {
    const f = &core.standard_error;
    const text = strerror(internal.getErrno());
    const locked = f.acquire();
    defer f.release(locked);

    // It must not decide between bytes and wide characters for the stream.
    const locale = f.locale;
    const mode = f.mode;
    defer {
        f.mode = mode;
        f.locale = locale;
    }
    if (message) |words| if (words[0] != 0) {
        _ = chars.fputs(words, f);
        _ = chars.fputs(": ", f);
    };
    _ = chars.fputs(text, f);
    _ = f.put('\n');
}
