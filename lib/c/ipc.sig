//! musl's `ipc` folder: the message queues, semaphores and shared memory of System V.
//!
//! Some processors have one system call for all of it, `ipc`, and on most with 32 bits the system
//! gives the upper halves of times in fields apart, which these functions put together behind its
//! structure.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");

const symbol = @import("../c.sig").symbol;

const files = @import("stat.sig");
const sys = @import("sys/call.sig");
const call = sys.call;
const cancel = sys.cancel;
const has = sys.has;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&ftok, "ftok");

        symbol(&msgctl, "msgctl");
        symbol(&msgget, "msgget");
        symbol(&msgrcv, "msgrcv");
        symbol(&msgsnd, "msgsnd");

        symbol(&semctl, "semctl");
        symbol(&semget, "semget");
        symbol(&semop, "semop");
        symbol(&semtimedop, sys.timeName("semtimedop", "__semtimedop_time64"));

        symbol(&shmat, "shmat");
        symbol(&shmctl, "shmctl");
        symbol(&shmdt, "shmdt");
        symbol(&shmget, "shmget");
    }
}

const one_call = has("ipc");

/// The halves of times are apart.
const halved = sys.long32 and !sys.is_x32;
/// A bit in the commands that fill in a structure with such times. Programs of before the times
/// had 64 bits do not set it.
const time64: c_int = if (halved) 0x100 else 0;
/// A bit that the system wants in every command, for the structures with 32 bits for a user.
const ipc_64: c_int = if (arch.isAarch64() or arch.isLoongarch() or arch.isRiscv() or arch == .x86_64) 0 else 0x100;
/// The system has the mode in the other half of the number.
const swapped_mode = (arch.isArm() or arch == .m68k) and arch.endian() == .big;

const IPC_SET = 1;
const IPC_STAT = 2;
const IPC_INFO = 3;

/// The structures, where the functions have to look into them.
const Perm = if (arch.isPowerpc()) extern struct {
    _1: [5]c_int,
    mode: c_uint,
    _2: [2]c_int,
    _3: [2]c_longlong,
} else extern struct {
    _1: [5]c_int,
    mode: c_uint,
    _2: c_int,
    _3: [2]c_long,
};
const Halves = if (arch.isPowerpc() or (arch.isMips() and arch.endian() == .big))
    extern struct { high: c_ulong, low: c_ulong }
else
    extern struct { low: c_ulong, high: c_ulong };

fn join(low: c_ulong, high: c_ulong) c_longlong {
    return @bitCast((@as(u64, high) << 32) | low);
}

const Queue = extern struct {
    perm: Perm,
    times: [3]Halves,
    _: [3]c_ulong,
    _2: [2]c_int,
    _3: [2]c_ulong,
    joined: [3]c_longlong,

    fn finish(ds: *Queue) void {
        for (&ds.joined, ds.times) |*to, t| to.* = join(t.low, t.high);
    }
};

const Semaphores = if (arch.isMips()) extern struct {
    perm: Perm,
    low: [2]c_ulong,
    nsems: c_ulong,
    high: [2]c_ulong,
    joined: [2]c_longlong,

    fn finish(ds: *@This()) void {
        for (&ds.joined, ds.low, ds.high) |*to, low, high| to.* = join(low, high);
    }
} else extern struct {
    perm: Perm,
    times: [2]Halves,
    nsems: c_ulong,
    _: [2]c_long,
    joined: [2]c_longlong,

    fn finish(ds: *@This()) void {
        for (&ds.joined, ds.times) |*to, t| to.* = join(t.low, t.high);
    }
};

const Memory = if (arch.isMips()) extern struct {
    perm: Perm,
    segsz: usize,
    low: [3]c_ulong,
    _: [2]c_int,
    nattch: c_ulong,
    high: [3]c_ushort,
    _2: c_ushort,
    joined: [3]c_longlong,

    fn finish(ds: *@This()) void {
        for (&ds.joined, ds.low, ds.high) |*to, low, high| to.* = join(low, high);
    }
} else extern struct {
    perm: Perm,
    /// The size is here, but behind the times and a number on PowerPC.
    _: [if (arch.isPowerpc()) 0 else 1]usize,
    times: [3]Halves,
    _2: [if (arch.isPowerpc()) 2 else 0]usize,
    _3: [2]c_int,
    nattch: c_ulong,
    _4: [if (arch.isPowerpc()) 1 else 3]c_ulong,
    joined: [3]c_longlong,

    fn finish(ds: *@This()) void {
        for (&ds.joined, ds.times) |*to, t| to.* = join(t.low, t.high);
    }
};

/// The numbers of the functions in `ipc`.
const Op = struct {
    const semop = 1;
    const semget = 2;
    const semctl = 3;
    const semtimedop = 4;
    const msgsnd = 11;
    const msgrcv = 12;
    const msgget = 13;
    const msgctl = 14;
    const shmat = 21;
    const shmdt = 22;
    const shmget = 23;
    const shmctl = 24;
};

const Kind = enum {
    msg,
    sem,
    shm,

    fn Ds(comptime kind: Kind) type {
        return switch (kind) {
            .msg => Queue,
            .sem => Semaphores,
            .shm => Memory,
        };
    }

    /// MSG_STAT, MSG_STAT_ANY and their like.
    fn isStat(comptime kind: Kind, cmd: c_int) bool {
        const of_kind: [2]c_int = switch (kind) {
            .msg => .{ 11, 13 },
            .sem => .{ 18, 20 },
            .shm => .{ 13, 15 },
        };
        const plain = cmd & ~time64;
        return plain == IPC_STAT or plain == of_kind[0] or plain == of_kind[1];
    }

    fn control(comptime kind: Kind, id: c_int, num: c_int, cmd: c_int, arg: ?*anyopaque) isize {
        const command = (cmd & ~time64) | ipc_64;
        if (one_call) return switch (kind) {
            .msg => call(.ipc, .{ Op.msgctl, id, command, 0, arg, 0 }),
            .sem => call(.ipc, .{ Op.semctl, id, num, command, &arg }),
            .shm => call(.ipc, .{ Op.shmctl, id, command, 0, arg, 0 }),
        };
        return switch (kind) {
            .msg => call(.msgctl, .{ id, command, arg }),
            .sem => call(.semctl, .{ id, num, command, arg }),
            .shm => call(.shmctl, .{ id, command, arg }),
        };
    }
};

fn control(comptime kind: Kind, id: c_int, num: c_int, cmd: c_int, given: ?*anyopaque) c_int {
    if (!halved) return sys.int(kind.control(id, num, cmd, given));

    const Ds = kind.Ds();
    var out: Ds = undefined;
    const joins = cmd & time64 != 0;
    var arg = given;
    if (joins) {
        out = std.mem.zeroes(Ds);
        arg = &out;
    } else if (swapped_mode and cmd == IPC_SET) {
        out = pointed(Ds, given).*;
        out.perm.mode *%= 0x10000;
        arg = &out;
    }

    const r = kind.control(id, num, cmd, arg);
    if (r < 0) return sys.int(r);
    if (swapped_mode and kind.isStat(cmd)) pointed(Ds, arg).perm.mode >>= 16;
    if (joins) {
        out.finish();
        pointed(Ds, given).* = out;
    }
    return sys.int(r);
}

/// The argument, when it is known to be a structure and not the number for a semaphore.
fn pointed(comptime Ds: type, arg: ?*anyopaque) *Ds {
    return @ptrCast(@alignCast(arg.?));
}

fn ftok(path: [*:0]const u8, id: c_int) callconv(.c) c_int {
    var st: files.Stat = undefined;
    if (files.stat(path, &st) < 0) return -1;
    const ino: u32 = @truncate(st.ino);
    const dev: u32 = @truncate(st.dev);
    return @bitCast((ino & 0xffff) | ((dev & 0xff) << 16) | (@as(u32, @bitCast(id)) << 24));
}

// Messages.

fn msgctl(id: c_int, cmd: c_int, buf: ?*anyopaque) callconv(.c) c_int {
    return control(.msg, id, 0, cmd, buf);
}

fn msgget(key: c_int, flags: c_int) callconv(.c) c_int {
    if (one_call) return sys.int(call(.ipc, .{ Op.msgget, key, flags }));
    return sys.int(call(.msgget, .{ key, flags }));
}

/// A cancellation point, like `msgsnd`.
fn msgrcv(id: c_int, message: *anyopaque, len: usize, kind: c_long, flags: c_int) callconv(.c) isize {
    if (one_call) {
        const both: [2]c_long = .{ @bitCast(@intFromPtr(message)), kind };
        return sys.ret(cancel(.ipc, .{ Op.msgrcv, id, len, flags, &both }));
    }
    return sys.ret(cancel(.msgrcv, .{ id, message, len, kind, flags }));
}

fn msgsnd(id: c_int, message: *const anyopaque, len: usize, flags: c_int) callconv(.c) c_int {
    if (one_call) return sys.int(cancel(.ipc, .{ Op.msgsnd, id, len, flags, message }));
    return sys.int(cancel(.msgsnd, .{ id, message, len, flags }));
}

// Semaphores.

/// `union semun`, a number or a pointer, as a register has it.
inline fn readSemun(ap: *std.lang.VaList) ?*anyopaque {
    // Unions are passed by their address.
    if (arch.isPowerpc32()) return @cVaArg(ap, *const ?*anyopaque).*;
    if (sys.is_n32 and arch.endian() == .big) {
        // In the upper half of the register, as a structure in memory.
        const register: u64 = @bitCast(@cVaArg(ap, c_longlong));
        return @ptrFromInt(@as(usize, @truncate(register >> 32)));
    }
    return @cVaArg(ap, ?*anyopaque);
}

fn semctl(id: c_int, num: c_int, cmd: c_int, ...) callconv(.c) c_int {
    const GETALL = 13;
    const SETVAL = 16;
    const SETALL = 17;
    const SEM_INFO = 19;
    const has_arg = switch (cmd & ~time64) {
        SETVAL, GETALL, SETALL, SEM_INFO, IPC_SET, IPC_INFO => true,
        else => Kind.isStat(.sem, cmd),
    };
    var arg: ?*anyopaque = null;
    if (has_arg) {
        var ap = @cVaStart();
        arg = readSemun(&ap);
        @cVaEnd(&ap);
    }
    return control(.sem, id, num, cmd, arg);
}

fn semget(key: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    // The system has a wider number than C's structure.
    if (n > std.math.maxInt(c_ushort)) return sys.fail(.INVAL);
    if (one_call) return sys.int(call(.ipc, .{ Op.semget, key, n, flags }));
    return sys.int(call(.semget, .{ key, n, flags }));
}

const Sembuf = extern struct { num: c_ushort, op: c_short, flg: c_short };

fn semop(id: c_int, ops: [*]Sembuf, n: usize) callconv(.c) c_int {
    if (one_call) return sys.int(call(.ipc, .{ Op.semop, id, n, 0, ops }));
    return sys.int(call(.semop, .{ id, ops, n }));
}

fn semtimedop(id: c_int, ops: [*]Sembuf, n: usize, timeout: ?*const sys.Timespec) callconv(.c) c_int {
    if (!halved or !(one_call or has("semtimedop"))) {
        if (!one_call) {
            const number = comptime sys.first(&.{ "semtimedop_time64", "semtimedop" });
            return sys.int(call(number, .{ id, ops, n, timeout }));
        }
        // The system's function has five arguments on s390x, and takes the time from the fourth.
        const third = if (arch == .s390x) timeout else null;
        return sys.int(call(.ipc, .{ Op.semtimedop, id, n, third, ops, timeout }));
    }

    const time: [2]c_longlong = if (timeout) |t| .{ t.sec, t.nsec } else .{ 0, 0 };
    if (!sys.is32(time[0])) {
        const r = call(.semtimedop_time64, .{ id, ops, n, &time });
        if (r != sys.neg(.NOSYS)) return sys.int(r);
    }
    const narrow: [2]c_long = .{ sys.clamp32(time[0]), @truncate(time[1]) };
    const arg: ?*const [2]c_long = if (timeout != null) &narrow else null;
    if (one_call) return sys.int(call(.ipc, .{ Op.semtimedop, id, n, 0, ops, arg }));
    return sys.int(call(.semtimedop, .{ id, ops, n, arg }));
}

// Memory.

fn shmat(id: c_int, wanted: ?*const anyopaque, flags: c_int) callconv(.c) ?*anyopaque {
    if (one_call) {
        // The place comes in memory, because it can look like an error.
        var addr = wanted;
        const r = sys.ret(call(.ipc, .{ Op.shmat, id, flags, &addr, wanted }));
        if (r != 0) return @ptrFromInt(@as(usize, @bitCast(@as(isize, r))));
        return @constCast(addr);
    }
    const r = sys.ret(call(.shmat, .{ id, wanted, flags }));
    return @ptrFromInt(@as(usize, @bitCast(@as(isize, r))));
}

fn shmctl(id: c_int, cmd: c_int, buf: ?*anyopaque) callconv(.c) c_int {
    return control(.shm, id, 0, cmd, buf);
}

fn shmdt(addr: ?*const anyopaque) callconv(.c) c_int {
    if (one_call) return sys.int(call(.ipc, .{ Op.shmdt, 0, 0, 0, addr }));
    return sys.int(call(.shmdt, .{addr}));
}

fn shmget(key: c_int, size: usize, flags: c_int) callconv(.c) c_int {
    const len = if (size > std.math.maxInt(isize)) std.math.maxInt(usize) else size;
    if (one_call) return sys.int(call(.ipc, .{ Op.shmget, key, len, flags }));
    return sys.int(call(.shmget, .{ key, len, flags }));
}

test join {
    try std.testing.expectEqual(0x1_80000000, join(0x80000000, 1));
}
