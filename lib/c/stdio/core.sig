//! Streams on file descriptors: the standard ones, opening, closing, flushing, positions, buffers, locks.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const io = @import("impl.sig");
const FILE = io.FILE;
const Flag = io.Flag;
const off_t = io.off_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&standard_input, "__stdin_FILE");
        symbol(&standard_output, "__stdout_FILE");
        symbol(&standard_error, "__stderr_FILE");
        symbol(&input_pointer, "stdin");
        symbol(&output_pointer, "stdout");
        symbol(&error_pointer, "stderr");
        io.strong(&input_pointer, "__stdin_used");
        io.strong(&output_pointer, "__stdout_used");
        io.strong(&error_pointer, "__stderr_used");

        symbol(&descriptorClose, "__stdio_close");
        symbol(&descriptorRead, "__stdio_read");
        symbol(&descriptorSeek, "__stdio_seek");
        symbol(&descriptorWrite, "__stdio_write");
        symbol(&outputFirstWrite, "__stdout_write");

        symbol(&openListLock, "__ofl_lock");
        symbol(&openListUnlock, "__ofl_unlock");
        symbol(&openListAdd, "__ofl_add");
        io.strong(&open_list_lock_address, "__stdio_ofl_lockptr");
        io.strong(&flushAtExit, "__stdio_exit");
        symbol(&flushAtExit, "__stdio_exit_needed");

        symbol(&modeFlags, "__fmodeflags");
        symbol(&fdopen, "__fdopen");
        symbol(&fdopen, "fdopen");
        symbol(&fopen, "fopen");
        symbol(&freopen, "freopen");
        symbol(&fclose, "fclose");
        symbol(&openInPlace, "__fopen_rb_ca");
        symbol(&closeInPlace, "__fclose_ca");
        symbol(&fflush, "fflush");
        symbol(&fflush, "fflush_unlocked");

        symbol(&seekUnlocked, "__fseeko_unlocked");
        symbol(&fseeko, "__fseeko");
        symbol(&fseeko, "fseeko");
        symbol(&fseek, "fseek");
        symbol(&tellUnlocked, "__ftello_unlocked");
        symbol(&ftello, "__ftello");
        symbol(&ftello, "ftello");
        symbol(&ftell, "ftell");
        symbol(&fgetpos, "fgetpos");
        symbol(&fsetpos, "fsetpos");
        symbol(&rewind, "rewind");

        symbol(&setvbuf, "setvbuf");
        symbol(&setbuf, "setbuf");
        symbol(&setbuffer, "setbuffer");
        symbol(&setlinebuf, "setlinebuf");

        symbol(&clearerr, "clearerr");
        symbol(&clearerr, "clearerr_unlocked");
        symbol(&feof, "feof");
        symbol(&feof, "feof_unlocked");
        symbol(&feof, "_IO_feof_unlocked");
        symbol(&ferror, "ferror");
        symbol(&ferror, "ferror_unlocked");
        symbol(&ferror, "_IO_ferror_unlocked");
        symbol(&fileno, "fileno");
        symbol(&fileno, "fileno_unlocked");

        symbol(&flockfile, "flockfile");
        symbol(&ftrylockfile, "ftrylockfile");
        symbol(&funlockfile, "funlockfile");
        io.strong(&orphanLocks, "__do_orphaned_stdio_locks");
        symbol(&unlistLocked, "__unlist_locked_file");
        symbol(&listLocked, "__register_locked_file");

        symbol(&_flushlbf, "_flushlbf");
        symbol(&__fsetlocking, "__fsetlocking");
        symbol(&__fwriting, "__fwriting");
        symbol(&__freading, "__freading");
        symbol(&__freadable, "__freadable");
        symbol(&__fwritable, "__fwritable");
        symbol(&__flbf, "__flbf");
        symbol(&__fbufsize, "__fbufsize");
        symbol(&__fpending, "__fpending");
        symbol(&__fpurge, "__fpurge");
        symbol(&__fpurge, "fpurge");
        symbol(&__freadahead, "__freadahead");
        symbol(&__freadptr, "__freadptr");
        symbol(&__freadptrinc, "__freadptrinc");
        symbol(&__fseterr, "__fseterr");
    }
}

// The standard streams.

var input_buffer: [io.buffer_size + io.unget]u8 = undefined;
var output_buffer: [io.buffer_size + io.unget]u8 = undefined;
var error_buffer: [io.unget]u8 = undefined;

pub var standard_input: FILE = .{
    .buf = input_buffer[io.unget..],
    .buf_size = io.buffer_size,
    .fd = 0,
    .flags = Flag.permanent | Flag.no_write,
    .read = &descriptorRead,
    .seek = &descriptorSeek,
    .close = &descriptorClose,
    .lock = -1,
};
pub var standard_output: FILE = .{
    .buf = output_buffer[io.unget..],
    .buf_size = io.buffer_size,
    .fd = 1,
    .flags = Flag.permanent | Flag.no_read,
    .lbf = '\n',
    .write = &outputFirstWrite,
    .seek = &descriptorSeek,
    .close = &descriptorClose,
    .lock = -1,
};
pub var standard_error: FILE = .{
    .buf = @as([*]u8, &error_buffer) + io.unget,
    .buf_size = 0,
    .fd = 2,
    .flags = Flag.permanent | Flag.no_read,
    .lbf = io.eof,
    .write = &descriptorWrite,
    .seek = &descriptorSeek,
    .close = &descriptorClose,
    .lock = -1,
};
var input_pointer: *FILE = &standard_input;
var output_pointer: *FILE = &standard_output;
var error_pointer: *FILE = &standard_error;

// Streams on descriptors.

/// C's `struct iovec`, whose address may be null here.
const Part = extern struct {
    base: [*c]const u8,
    len: usize,
};

const CancelRequests = *const fn (c_int) callconv(.c) c_int;

/// Null in a program without asynchronous input and output.
fn cancelRequests() ?CancelRequests {
    return @extern(CancelRequests, .{ .name = "__aio_close", .linkage = .weak });
}

fn descriptorClose(f: *FILE) callconv(.c) c_int {
    const fd = if (cancelRequests()) |cancel| cancel(f.fd) else f.fd;
    return @intCast(io.result(linux.close(fd)));
}

pub fn descriptorSeek(f: *FILE, offset: off_t, whence: c_int) callconv(.c) off_t {
    return lseek(f.fd, offset, whence);
}

extern "c" fn lseek(c_int, off_t, c_int) off_t;

pub fn descriptorRead(f: *FILE, out: [*c]u8, len: usize) callconv(.c) usize {
    // The last wanted byte goes through the buffer, so that one call also fills that.
    const direct = len - @intFromBool(f.buf_size != 0);
    const parts = [2]Part{
        .{ .base = out, .len = direct },
        .{ .base = f.buf, .len = f.buf_size },
    };
    const n = io.result(if (direct != 0)
        linux.readv(f.fd, @ptrCast(&parts), 2)
    else
        linux.read(f.fd, f.buf, f.buf_size));
    if (n <= 0) {
        f.flags |= if (n != 0) Flag.failed else Flag.at_end;
        return 0;
    }
    const count: usize = @intCast(n);
    if (count <= direct) return count;
    f.rpos = f.buf;
    f.rend = f.buf + (count - direct);
    if (f.buf_size != 0) {
        out[len - 1] = f.rpos.*;
        f.rpos += 1;
    }
    return len;
}

pub fn descriptorWrite(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
    var parts = [2]Part{
        .{ .base = f.wbase, .len = f.pending() },
        .{ .base = bytes, .len = len },
    };
    var at: usize = 0;
    var left = parts[0].len + len;
    while (true) {
        const n = io.result(linux.writev(f.fd, @ptrCast(parts[at..].ptr), parts.len - at));
        if (n < 0) {
            f.leaveWriting();
            f.flags |= Flag.failed;
            return if (at == 0) 0 else len - parts[1].len;
        }
        var count: usize = @intCast(n);
        if (count == left) {
            f.wend = f.buf + f.buf_size;
            f.wpos = f.buf;
            f.wbase = f.buf;
            return len;
        }
        left -= count;
        if (at == 0 and count > parts[0].len) {
            count -= parts[0].len;
            at = 1;
        }
        parts[at].base += count;
        parts[at].len -= count;
    }
}

fn isTerminal(fd: c_int) bool {
    var size: linux.winsize = undefined;
    return linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&size)) == 0;
}

/// stdout finds out at its first write whether it flushes at each newline.
fn outputFirstWrite(f: *FILE, bytes: [*c]const u8, len: usize) callconv(.c) usize {
    f.write = &descriptorWrite;
    if ((f.flags & Flag.buffer_set) == 0 and !isTerminal(f.fd)) f.lbf = io.eof;
    return descriptorWrite(f, bytes, len);
}

// The list of open streams.

var open_list: ?*FILE = null;
var open_list_lock: c_int = 0;
/// For `fork`.
const open_list_lock_address: *c_int = &open_list_lock;

extern "c" fn __lock(*c_int) void;
extern "c" fn __unlock(*c_int) void;

pub fn openListLock() callconv(.c) *?*FILE {
    __lock(&open_list_lock);
    return &open_list;
}

pub fn openListUnlock() callconv(.c) void {
    __unlock(&open_list_lock);
}

pub fn openListAdd(f: *FILE) callconv(.c) *FILE {
    const head = openListLock();
    f.next = head.*;
    if (head.*) |first| first.prev = f;
    head.* = f;
    openListUnlock();
    return f;
}

fn finish(f: *FILE) void {
    // The lock is never given back: nothing may be written after this.
    _ = f.acquire();
    if (f.wpos != f.wbase) _ = f.write.?(f, null, 0);
    if (f.rpos != f.rend) _ = f.seek.?(f, -@as(off_t, @intCast(f.readable().len)), linux.SEEK.CUR);
}

fn flushAtExit() callconv(.c) void {
    var each = openListLock().*;
    while (each) |f| : (each = f.next) finish(f);
    finish(&standard_input);
    finish(&standard_output);
    finish(&standard_error);
}

// Opening and closing.

fn has(mode: [*:0]const u8, letter: u8) bool {
    return std.mem.findScalar(u8, std.mem.span(mode), letter) != null;
}

/// musl looks for the first letter in "rwa", which also finds the end of an empty string.
pub fn validMode(mode: [*:0]const u8) bool {
    return switch (mode[0]) {
        'r', 'w', 'a', 0 => true,
        else => blk: {
            io.fail(.INVAL);
            break :blk false;
        },
    };
}

/// What a stream opened with `mode` may not do.
pub fn restrictions(mode: [*:0]const u8) c_uint {
    if (has(mode, '+')) return 0;
    return if (mode[0] == 'r') Flag.no_write else Flag.no_read;
}

pub fn openFlags(mode: [*:0]const u8) linux.O {
    return .{
        .ACCMODE = if (has(mode, '+')) .RDWR else if (mode[0] == 'r') .RDONLY else .WRONLY,
        .EXCL = has(mode, 'x'),
        .CLOEXEC = has(mode, 'e'),
        .CREAT = mode[0] != 'r',
        .TRUNC = mode[0] == 'w',
        .APPEND = mode[0] == 'a',
    };
}

fn modeFlags(mode: [*:0]const u8) callconv(.c) c_int {
    return @bitCast(openFlags(mode));
}

/// -1 and `errno` on failure. Every file may be larger than 2 GB.
pub fn openFile(path: [*:0]const u8, flags: linux.O, permissions: linux.mode_t) c_int {
    var all = flags;
    if (@hasField(linux.O, "LARGEFILE")) all.LARGEFILE = true;
    return @intCast(io.result(linux.open(path, all, permissions)));
}

pub fn closeOnExec(fd: c_int) void {
    _ = linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC);
}

pub fn allocate(comptime T: type, extra: usize) ?*T {
    return @ptrCast(@alignCast(std.c.malloc(@sizeOf(T) + extra)));
}

pub fn fdopen(fd: c_int, mode: [*:0]const u8) callconv(.c) ?*FILE {
    if (!validMode(mode)) return null;
    const f = allocate(FILE, io.unget + io.buffer_size) orelse return null;
    f.* = .{
        .flags = restrictions(mode),
        .fd = fd,
        .buf = @as([*]u8, @ptrCast(f)) + @sizeOf(FILE) + io.unget,
        .buf_size = io.buffer_size,
        .lbf = io.eof,
        .read = &descriptorRead,
        .write = &descriptorWrite,
        .seek = &descriptorSeek,
        .close = &descriptorClose,
        .lock = if (io.isThreaded()) 0 else -1,
    };
    if (has(mode, 'e')) closeOnExec(fd);
    if (mode[0] == 'a') {
        const append: u32 = @bitCast(linux.O{ .APPEND = true });
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if ((flags & append) == 0) _ = linux.fcntl(fd, linux.F.SETFL, flags | append);
        f.flags |= Flag.append;
    }
    if ((f.flags & Flag.no_write) == 0 and isTerminal(fd)) f.lbf = '\n';
    return openListAdd(f);
}

pub fn fopen(noalias path: [*:0]const u8, noalias mode: [*:0]const u8) callconv(.c) ?*FILE {
    if (!validMode(mode)) return null;
    const flags = openFlags(mode);
    const fd = openFile(path, flags, 0o666);
    if (fd < 0) return null;
    if (flags.CLOEXEC) closeOnExec(fd);
    if (fdopen(fd, mode)) |f| return f;
    _ = linux.close(fd);
    return null;
}

extern "c" fn __dup3(c_int, c_int, c_int) c_int;

/// Opens a new stream, puts its parts into the old one and closes the new one. The lock is needed:
/// another thread may hold it, and then nothing may happen before it is released.
fn freopen(noalias path: ?[*:0]const u8, noalias mode: [*:0]const u8, noalias f: *FILE) callconv(.c) ?*FILE {
    const locked = f.acquire();
    _ = fflush(f);
    if (!replace(f, path, mode)) {
        _ = fclose(f);
        return null;
    }
    f.mode = 0;
    f.locale = null;
    f.release(locked);
    return f;
}

fn replace(f: *FILE, maybe_path: ?[*:0]const u8, mode: [*:0]const u8) bool {
    var flags = openFlags(mode);
    const path = maybe_path orelse {
        if (flags.CLOEXEC) closeOnExec(f.fd);
        flags.CREAT = false;
        flags.EXCL = false;
        flags.CLOEXEC = false;
        return io.result(linux.fcntl(f.fd, linux.F.SETFL, @as(u32, @bitCast(flags)))) >= 0;
    };
    const new = fopen(path, mode) orelse return false;
    defer _ = fclose(new);
    if (new.fd == f.fd) {
        new.fd = -1; // So that `fclose` does not close it.
    } else {
        const kept: linux.O = .{ .CLOEXEC = flags.CLOEXEC };
        if (__dup3(new.fd, f.fd, @bitCast(kept)) < 0) return false;
    }
    f.flags = (f.flags & Flag.permanent) | new.flags;
    f.read = new.read;
    f.write = new.write;
    f.seek = new.seek;
    f.close = new.close;
    return true;
}

pub fn fclose(f: *FILE) callconv(.c) c_int {
    const locked = f.acquire();
    const status = fflush(f) | f.close.?(f);
    f.release(locked);

    // The program may not use the stream any more, but it is still in the list of open streams, and in
    // the thread's list of locked ones if it was closed while locked. Whoever goes through those must
    // cope with closed streams, whose buffer pointers are all null.
    if ((f.flags & Flag.permanent) != 0) return status;

    unlistLocked(f);
    const head = openListLock();
    if (f.prev) |before| before.next = f.next;
    if (f.next) |after| after.prev = f.prev;
    if (head.* == f) head.* = f.next;
    openListUnlock();

    std.c.free(f.getln_buf);
    std.c.free(f);
    return status;
}

/// A stream for reading in memory of the caller, for use inside the library.
fn openInPlace(path: [*:0]const u8, f: *FILE, buf: [*]u8, len: usize) callconv(.c) ?*FILE {
    f.* = .{ .fd = openFile(path, .{ .CLOEXEC = true }, 0) };
    if (f.fd < 0) return null;
    closeOnExec(f.fd);
    f.flags = Flag.no_write | Flag.permanent;
    f.buf = buf + io.unget;
    f.buf_size = len - io.unget;
    f.read = &descriptorRead;
    f.seek = &descriptorSeek;
    f.close = &descriptorClose;
    f.lock = -1;
    return f;
}

fn closeInPlace(f: *FILE) callconv(.c) c_int {
    return f.close.?(f);
}

pub fn fflush(stream: ?*FILE) callconv(.c) c_int {
    const f = stream orelse {
        var status = fflush(&standard_output) | fflush(&standard_error);
        var each = openListLock().*;
        while (each) |one| : (each = one.next) {
            const locked = one.acquire();
            if (one.wpos != one.wbase) status |= fflush(one);
            one.release(locked);
        }
        openListUnlock();
        return status;
    };

    const locked = f.acquire();
    defer f.release(locked);
    if (f.wpos != f.wbase) {
        _ = f.write.?(f, null, 0);
        if (f.wpos == null) return io.eof;
    }
    // POSIX: the descriptor is where the program has read to.
    if (f.rpos != f.rend) _ = f.seek.?(f, -@as(off_t, @intCast(f.readable().len)), linux.SEEK.CUR);
    f.leaveWriting();
    f.leaveReading();
    return 0;
}

// Positions.

fn seekUnlocked(f: *FILE, offset: off_t, whence: c_int) callconv(.c) c_int {
    var target = offset;
    switch (whence) {
        linux.SEEK.SET, linux.SEEK.END => {},
        // What the buffer holds was read already.
        linux.SEEK.CUR => if (f.rend != null) {
            target -= @intCast(f.readable().len);
        },
        else => {
            io.fail(.INVAL);
            return -1;
        },
    }
    if (f.wpos != f.wbase) {
        _ = f.write.?(f, null, 0);
        if (f.wpos == null) return -1;
    }
    f.leaveWriting();
    if (f.seek.?(f, target, whence) < 0) return -1;
    f.leaveReading();
    f.flags &= ~@as(c_uint, Flag.at_end);
    return 0;
}

pub fn fseeko(f: *FILE, offset: off_t, whence: c_int) callconv(.c) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    return seekUnlocked(f, offset, whence);
}

fn fseek(f: *FILE, offset: c_long, whence: c_int) callconv(.c) c_int {
    return fseeko(f, offset, whence);
}

fn tellUnlocked(f: *FILE) callconv(.c) off_t {
    const appends = (f.flags & Flag.append) != 0 and f.wpos != f.wbase;
    const at = f.seek.?(f, 0, if (appends) linux.SEEK.END else linux.SEEK.CUR);
    if (at < 0) return at;
    if (f.rend != null) return at - @as(off_t, @intCast(f.readable().len));
    if (f.wbase != null) return at + @as(off_t, @intCast(f.pending()));
    return at;
}

fn ftello(f: *FILE) callconv(.c) off_t {
    const locked = f.acquire();
    defer f.release(locked);
    return tellUnlocked(f);
}

fn ftell(f: *FILE) callconv(.c) c_long {
    return std.math.cast(c_long, ftello(f)) orelse {
        io.fail(.OVERFLOW);
        return -1;
    };
}

/// C's `fpos_t`: 16 bytes, of which the first 8 are used.
const Position = extern union {
    offset: off_t,
    room: [16]u8,
    alignment: f64,
};

fn fgetpos(noalias f: *FILE, noalias position: *Position) callconv(.c) c_int {
    const at = ftello(f);
    if (at < 0) return -1;
    position.offset = at;
    return 0;
}

fn fsetpos(f: *FILE, position: *const Position) callconv(.c) c_int {
    return fseeko(f, position.offset, linux.SEEK.SET);
}

fn rewind(f: *FILE) callconv(.c) void {
    const locked = f.acquire();
    defer f.release(locked);
    _ = seekUnlocked(f, 0, linux.SEEK.SET);
    f.flags &= ~@as(c_uint, Flag.failed);
}

// Buffers.

const full_buffer = 0;
const line_buffer = 1;
const no_buffer = 2;

/// Only defined as the first operation on a stream, so no program can see that it takes no lock. It
/// never allocates; the buffer of the caller is used if it is large enough.
fn setvbuf(noalias f: *FILE, noalias buf: ?[*]u8, kind: c_int, size: usize) callconv(.c) c_int {
    f.lbf = io.eof;
    switch (kind) {
        no_buffer => f.buf_size = 0,
        full_buffer, line_buffer => {
            if (buf) |memory| if (size >= io.unget) {
                f.buf = memory + io.unget;
                f.buf_size = size - io.unget;
            };
            if (kind == line_buffer and f.buf_size != 0) f.lbf = '\n';
        },
        else => return -1,
    }
    f.flags |= Flag.buffer_set;
    return 0;
}

fn setbuffer(f: *FILE, buf: ?[*]u8, size: usize) callconv(.c) void {
    _ = setvbuf(f, buf, if (buf != null) full_buffer else no_buffer, size);
}

fn setbuf(noalias f: *FILE, noalias buf: ?[*]u8) callconv(.c) void {
    setbuffer(f, buf, io.buffer_size);
}

fn setlinebuf(f: *FILE) callconv(.c) void {
    _ = setvbuf(f, null, line_buffer, 0);
}

// State.

fn clearerr(f: *FILE) callconv(.c) void {
    const locked = f.acquire();
    defer f.release(locked);
    f.flags &= ~@as(c_uint, Flag.at_end | Flag.failed);
}

fn feof(f: *FILE) callconv(.c) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    return @intFromBool(f.atEnd());
}

fn ferror(f: *FILE) callconv(.c) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    return @intFromBool(f.hasFailed());
}

fn fileno(f: *FILE) callconv(.c) c_int {
    const locked = f.acquire();
    const fd = f.fd;
    f.release(locked);
    if (fd >= 0) return fd;
    io.fail(.BADF);
    return -1;
}

// Locks of the program.

fn flockfile(f: *FILE) callconv(.c) void {
    if (ftrylockfile(f) == 0) return;
    _ = io.lockfile(f);
    listLocked(f, io.thread());
}

fn ftrylockfile(f: *FILE) callconv(.c) c_int {
    const thread = io.thread();
    var owner = internal.a_load(&f.lock);
    if ((owner & ~@as(c_int, io.maybe_waiters)) == thread.tid) {
        if (f.lockcount == std.math.maxInt(c_long)) return -1;
        f.lockcount += 1;
        return 0;
    }
    if (owner < 0) {
        internal.a_set(&f.lock, 0);
        owner = 0;
    }
    if (owner != 0 or internal.a_cas(&f.lock, 0, thread.tid) != 0) return -1;
    listLocked(f, thread);
    return 0;
}

fn funlockfile(f: *FILE) callconv(.c) void {
    if (f.lockcount == 1) {
        unlistLocked(f);
        f.lockcount = 0;
        io.unlockfile(f);
    } else {
        f.lockcount -= 1;
    }
}

fn listLocked(f: *FILE, thread: internal.pthread_t) callconv(.c) void {
    f.lockcount = 1;
    f.prev_locked = null;
    f.next_locked = @ptrCast(@alignCast(thread.stdio_locks));
    if (f.next_locked) |after| after.prev_locked = f;
    thread.stdio_locks = f;
}

fn unlistLocked(f: *FILE) callconv(.c) void {
    if (f.lockcount == 0) return;
    if (f.next_locked) |after| after.prev_locked = f.prev_locked;
    if (f.prev_locked) |before| before.next_locked = f.next_locked else io.thread().stdio_locks = f.next_locked;
}

/// A thread ends: nobody can ever get the locks it still has.
fn orphanLocks() callconv(.c) void {
    var each: ?*FILE = @ptrCast(@alignCast(io.thread().stdio_locks));
    while (each) |f| : (each = f.next_locked) internal.a_store(&f.lock, io.maybe_waiters);
}

// <stdio_ext.h>

fn _flushlbf() callconv(.c) void {
    _ = fflush(null);
}

fn __fsetlocking(_: *FILE, _: c_int) callconv(.c) c_int {
    return 0;
}

fn __fwriting(f: *FILE) callconv(.c) c_int {
    return @intFromBool((f.flags & Flag.no_read) != 0 or f.wend != null);
}

fn __freading(f: *FILE) callconv(.c) c_int {
    return @intFromBool((f.flags & Flag.no_write) != 0 or f.rend != null);
}

fn __freadable(f: *FILE) callconv(.c) c_int {
    return @intFromBool((f.flags & Flag.no_read) == 0);
}

fn __fwritable(f: *FILE) callconv(.c) c_int {
    return @intFromBool((f.flags & Flag.no_write) == 0);
}

fn __flbf(f: *FILE) callconv(.c) c_int {
    return @intFromBool(f.lbf >= 0);
}

fn __fbufsize(f: *FILE) callconv(.c) usize {
    return f.buf_size;
}

fn __fpending(f: *FILE) callconv(.c) usize {
    return if (f.wend != null) f.pending() else 0;
}

fn __fpurge(f: *FILE) callconv(.c) c_int {
    f.leaveWriting();
    f.leaveReading();
    return 0;
}

fn __freadahead(f: *FILE) callconv(.c) usize {
    return if (f.rend != null) f.readable().len else 0;
}

fn __freadptr(f: *FILE, size: *usize) callconv(.c) ?[*]const u8 {
    if (f.rpos == f.rend) return null;
    size.* = f.readable().len;
    return f.rpos;
}

fn __freadptrinc(f: *FILE, count: usize) callconv(.c) void {
    f.rpos += count;
}

fn __fseterr(f: *FILE) callconv(.c) void {
    f.flags |= Flag.failed;
}
