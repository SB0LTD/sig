const builtin = @import("builtin");

const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const errno = @import("../../c.sig").errno;

const sys = @import("call.sig");

/// Waits until no other thread is about to use the place of a mapping that goes away.
extern "c" fn __vm_wait() void;
extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn unlink([*:0]const u8) c_int;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&madviseLinux, "madvise");
        symbol(&madviseLinux, "__madvise");

        symbol(&mincoreLinux, "mincore");

        symbol(&mlockLinux, "mlock");
        symbol(&mlockallLinux, "mlockall");

        symbol(&mprotectLinux, "mprotect");
        symbol(&mprotectLinux, "__mprotect");

        symbol(&munlockLinux, "munlock");
        symbol(&munlockallLinux, "munlockall");

        symbol(&posix_madviseLinux, "posix_madvise");

        symbol(&mmap, "mmap");
        symbol(&mmap, "__mmap");
        symbol(&munmap, "munmap");
        symbol(&munmap, "__munmap");
        symbol(&mremap, "mremap");
        symbol(&mremap, "__mremap");
        symbol(&msync, "msync");

        symbol(&shm_open, "shm_open");
        symbol(&shm_unlink, "shm_unlink");
        symbol(&__shm_mapname, "__shm_mapname");
    }
}

fn madviseLinux(addr: *anyopaque, len: usize, advice: c_int) callconv(.c) c_int {
    return errno(std.os.linux.madvise(@ptrCast(addr), len, @bitCast(advice)));
}

fn mincoreLinux(addr: *anyopaque, len: usize, vec: [*]u8) callconv(.c) c_int {
    return errno(std.os.linux.mincore(@ptrCast(addr), len, vec));
}

fn mlockLinux(addr: *const anyopaque, len: usize) callconv(.c) c_int {
    return errno(std.os.linux.mlock(@ptrCast(addr), len));
}

fn mlockallLinux(flags: c_int) callconv(.c) c_int {
    return errno(std.os.linux.mlockall(@bitCast(flags)));
}

fn mprotectLinux(addr: *anyopaque, len: usize, prot: c_int) callconv(.c) c_int {
    const page_size = std.heap.pageSize();
    const start = std.mem.alignBackward(usize, @intFromPtr(addr), page_size);
    const aligned_len = std.mem.alignForward(usize, len, page_size);
    return errno(std.os.linux.mprotect(@ptrFromInt(start), aligned_len, @bitCast(prot)));
}

fn munlockLinux(addr: *const anyopaque, len: usize) callconv(.c) c_int {
    return errno(std.os.linux.munlock(@ptrCast(addr), len));
}

fn munlockallLinux() callconv(.c) c_int {
    return errno(std.os.linux.munlockall());
}

fn posix_madviseLinux(addr: *anyopaque, len: usize, advice: c_int) callconv(.c) c_int {
    if (advice == std.os.linux.MADV.DONTNEED) return 0;
    return @intCast(-@as(isize, @bitCast(std.os.linux.madvise(@ptrCast(addr), len, @bitCast(advice)))));
}

const failed: *anyopaque = @ptrFromInt(std.math.maxInt(usize));

pub fn mmap(start: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) callconv(.c) ?*anyopaque {
    // Pages of 4096 bytes are what the system counts in, where it does not count bytes.
    const in_pages = comptime sys.has("mmap2");
    const unit = 4096;
    const too_great: u64 = @as(u64, @bitCast(@as(i64, -0x2000))) << (@bitSizeOf(sys.Arg) - 1);
    if (@as(u64, @bitCast(off)) & (too_great | (unit - 1)) != 0) {
        sys.setErrno(.INVAL);
        return failed;
    }
    if (len >= std.math.maxInt(isize)) {
        sys.setErrno(.NOMEM);
        return failed;
    }
    const fixed = 0x10;
    const anonymous = if (builtin.cpu.arch.isMips()) 0x800 else 0x20;
    if (flags & fixed != 0) __vm_wait();

    var r = if (in_pages)
        sys.call(.mmap2, .{ start, len, prot, flags, fd, @as(u64, @bitCast(off)) / unit })
    else if (builtin.cpu.arch == .s390x) in_memory: {
        // From a time when system calls had up to five arguments.
        const args: [6]c_long = .{
            @bitCast(@intFromPtr(start)), @bitCast(len), prot, flags, fd, off,
        };
        break :in_memory sys.call(.mmap, .{&args});
    } else sys.call(.mmap, .{ start, len, prot, flags, fd, off });

    // The system says "not permitted" when there is no space above the lowest allowed address.
    if (r == sys.neg(.PERM) and start == null and flags & anonymous != 0 and flags & fixed == 0)
        r = sys.neg(.NOMEM);
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, sys.ret(r)))));
}

fn munmap(start: *anyopaque, len: usize) callconv(.c) c_int {
    __vm_wait();
    return sys.int(sys.call(.munmap, .{ start, len }));
}

fn mremap(old: ?*anyopaque, old_len: usize, new_len: usize, flags: c_int, ...) callconv(.c) ?*anyopaque {
    if (new_len >= std.math.maxInt(isize)) {
        sys.setErrno(.NOMEM);
        return failed;
    }
    var new: ?*anyopaque = null;
    const fixed = 2;
    if (flags & fixed != 0) {
        __vm_wait();
        var ap = @cVaStart();
        new = @cVaArg(&ap, ?*anyopaque);
        @cVaEnd(&ap);
    }
    const r = sys.ret(sys.call(.mremap, .{ old, old_len, new_len, flags, new }));
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, r))));
}

fn msync(start: *anyopaque, len: usize, flags: c_int) callconv(.c) c_int {
    return sys.int(sys.cancel(.msync, .{ start, len, flags }));
}

const shm_dir = "/dev/shm/";
const name_max = 255;
const ShmPath = [shm_dir.len + name_max + 1]u8;

fn __shm_mapname(name: [*:0]const u8, buf: *ShmPath) callconv(.c) ?[*:0]u8 {
    const plain = std.mem.trimStart(u8, std.mem.span(name), "/");
    if (plain.len == 0 or std.mem.findScalar(u8, plain, '/') != null or
        std.mem.eql(u8, plain, ".") or std.mem.eql(u8, plain, ".."))
    {
        sys.setErrno(.INVAL);
        return null;
    }
    if (plain.len > name_max) {
        sys.setErrno(.NAMETOOLONG);
        return null;
    }
    buf[0..shm_dir.len].* = shm_dir.*;
    @memcpy(buf[shm_dir.len..][0..plain.len], plain);
    buf[shm_dir.len + plain.len] = 0;
    return @ptrCast(buf);
}

/// Not a cancellation point, unlike `open`.
fn shm_open(name: [*:0]const u8, flags: c_int, mode: c_uint) callconv(.c) c_int {
    var buf: ShmPath = undefined;
    const path = __shm_mapname(name, &buf) orelse return -1;
    const disable = 1;
    var state: c_int = undefined;
    _ = pthread_setcancelstate(disable, &state);
    const fd = open(path, flags | sys.O.NOFOLLOW | sys.O.CLOEXEC | sys.O.NONBLOCK, mode);
    _ = pthread_setcancelstate(state, null);
    return fd;
}

fn shm_unlink(name: [*:0]const u8) callconv(.c) c_int {
    var buf: ShmPath = undefined;
    return unlink(__shm_mapname(name, &buf) orelse return -1);
}

test __shm_mapname {
    var buf: ShmPath = undefined;
    try std.testing.expectEqualStrings("/dev/shm/a.b", std.mem.span(__shm_mapname("//a.b", &buf).?));
    try std.testing.expectEqualStrings("/dev/shm/...", std.mem.span(__shm_mapname("...", &buf).?));
}
